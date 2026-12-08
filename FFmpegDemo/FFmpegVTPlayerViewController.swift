import UIKit
import AVFoundation
import VideoToolbox
import AudioToolbox

/// FFmpeg 的 AVERROR_EOF 是 C 宏（FFERRTAG('E','O','F',' ')），Swift 中不可见，这里给出等价值
private let ffmpegEOFError: Int32 = -541_478_725

/// Packet 队列容量上限：约 300 个包（30fps 约 10 秒），队列满时 demux 线程阻塞背压
private let kMaxPacketQueueSize = 300

// MARK: - 诊断日志
/// 播放器诊断日志：全局递增序号 + 启动以来的毫秒时间戳，便于用户复现后按
/// “第几次 seek / 哪一段” 对齐排查。序号在一次进程内单调递增。
private let vtLogLock = NSLock()
private var vtLogSeq = 0
private let vtLogStart = CFAbsoluteTimeGetCurrent()

private func vtlog(_ tag: String, _ message: @autoclosure () -> String) {
    vtLogLock.lock()
    vtLogSeq += 1
    let seq = vtLogSeq
    vtLogLock.unlock()
    let ms = (CFAbsoluteTimeGetCurrent() - vtLogStart) * 1000
    print(String(format: "[VT #%05d +%8.0fms][%@] %@", seq, ms, tag, message()))
}

/// FFmpeg + VideoToolbox 硬解 + AudioQueue 音频播放的视频播放器
///
/// 整体架构：三线程模型
/// ┌─────────────┐     ┌──────────────────┐     ┌─────────────────────────┐
/// │  demuxQueue  │────▶│ videoPacketQueue  │────▶│   videoDecodeQueue      │
/// │  (读包线程)   │     └──────────────────┘     │  (视频解码 + 同步 + 送显) │
/// │              │     ┌──────────────────┐     └─────────────────────────┘
/// │              │────▶│ audioPacketQueue  │────▶┌─────────────────────────┐
/// └─────────────┘     └──────────────────┘     │   audioDecodeQueue      │
///                                               │  (音频解码 + 重采样)     │
///                                               └──────────┬──────────────┘
///                                                          ▼
///                                               ┌─────────────────────────┐
///                                               │   AudioQueue 回调       │
///                                               │  (消费 PCM + 推进时钟)   │
///                                               └─────────────────────────┘
///
/// 音视频同步策略：以音频时钟为主时钟
/// - 音频解码第一帧时设置时钟基准（audioPTSSec）
/// - AudioQueue 回调每消费一段 PCM 数据，按采样数推进 audioPTSSec
/// - 视频帧根据自身 PTS 与音频时钟的差值决定：等待 / 立即送显 / 丢帧
/// - 音频断流时（delay >= 0.5s）视频不等待，直接送显
/// - 无音频流时 fallback 到墙钟同步
///
/// HLS 处理：
/// - 自动解析 master playlist，选择最低码率 variant，避免 FFmpeg 同时下载所有 variant
/// - 预缓冲 + 缓冲状态机，网络不稳定时暂停等数据，攒够再恢复播放
class FFmpegVTPlayerViewController: UIViewController {

    /// 外部传入的视频 URL（支持 HLS m3u8、HTTP mp4 等）
    var urlString: String!

    /// 视频渲染层，利用系统 GPU 渲染管线显示 CMSampleBuffer
    private let displayLayer = AVSampleBufferDisplayLayer()

    // MARK: - 三条工作线程
    private let demuxQueue = DispatchQueue(label: "ffmpeg.demux.queue")       // 读包（demux）
    private let videoDecodeQueue = DispatchQueue(label: "ffmpeg.video.decode.queue") // 视频解码
    private let audioDecodeQueue = DispatchQueue(label: "ffmpeg.audio.decode.queue") // 音频解码

    // MARK: - FFmpeg 视频相关
    private var formatCtx: UnsafeMutablePointer<AVFormatContext>?  // 封装格式上下文（管理输入流）
    private var codecCtx: UnsafeMutablePointer<AVCodecContext>?    // 视频解码器上下文
    private var videoStreamIndex: Int32 = -1                       // 视频流在 formatCtx 中的索引
    private var videoStream: UnsafeMutablePointer<AVStream>?       // 视频流指针（用于获取 time_base）
    private var hwDeviceCtx: UnsafeMutablePointer<AVBufferRef>?    // VideoToolbox 硬件设备上下文
    private var swsCtx: OpaquePointer?                             // 软解时的像素格式转换上下文（YUV→NV12）

    // MARK: - FFmpeg 音频相关
    private var audioCodecCtx: UnsafeMutablePointer<AVCodecContext>?  // 音频解码器上下文
    private var audioStreamIndex: Int32 = -1                         // 音频流索引
    private var audioStream: UnsafeMutablePointer<AVStream>?         // 音频流指针
    private var swrCtx: OpaquePointer?                               // 音频重采样上下文（原始格式→S16/44100/stereo）

    // MARK: - AudioQueue 播放
    private var audioQueue: AudioQueueRef?                // AudioQueue 实例
    private var audioBuffers: [AudioQueueBufferRef?] = [] // AudioQueue 的循环缓冲区（3个）
    private var audioDataLock = NSLock()                   // 保护 audioPCMData 的锁
    private var audioPCMData = Data()                      // PCM 数据缓冲区，音频解码线程写入，AudioQueue 回调消费

    // MARK: - 音频主时钟（Audio Master Clock）
    /// 音视频同步的核心：以音频实际播放进度作为时间基准
    /// - audioPTSSec: 当前音频播放到的时间点（秒），由 AudioQueue 回调推进
    /// - audioPTSWallTime: 上次更新 audioPTSSec 时的墙钟时间
    /// - getAudioClockSec() = audioPTSSec + (当前墙钟 - audioPTSWallTime)，实现亚帧精度插值
    private var audioClockLock = NSLock()
    private var audioPTSSec: Double = 0
    private var audioPTSWallTime: CFAbsoluteTime = 0
    private var audioClockReady = false  // 音频时钟是否已初始化（第一帧音频解码后设为 true）

    // MARK: - 无音频流时的墙钟 fallback
    private var playbackStartTime: CFAbsoluteTime = 0  // 第一帧视频送显时的墙钟
    private var firstVideoPTSSec: Double = -1           // 第一帧视频的 PTS（秒）

    // MARK: - 播放状态
    private var isPlaying = true          // 控制所有循环退出
    private var isBuffering = false       // 缓冲状态机：true 时暂停播放等数据

    // MARK: - 播放/暂停控制
    private var isPaused = false                        // 暂停标记（与 isPlaying 的线程退出语义分离）
    private let pauseLock = NSLock()                    // 保护 isPaused 的跨线程读写
    private var pauseStartWall: CFAbsoluteTime = 0      // 暂停开始的墙钟时间（恢复时补偿同步基准）

    // MARK: - Seek
    private let seekLock = NSLock()
    private var pendingSeekSec: Double?     // 待执行的跳转位置（0 起点秒），由 demux 线程消费
    private var pendingSeekSerial = 0       // 与 pendingSeekSec 配套的 seek 序号（受 seekLock 保护）
    private var seekSerial = 0              // 主线程递增的 seek 序号
    private var isScrubbing = false         // 进度条拖动中（仅主线程读写）
    private var seekPreviewPending = false  // 暂停时 seek 需要先解出一帧预览（受 pauseLock 保护）

    // MARK: - 诊断
    private var lastStatusLogTime: CFAbsoluteTime = 0  // 心跳日志限频（主线程）
    private var lastSilenceLogTime: CFAbsoluteTime = 0 // 静音填充日志限频（AudioQueue 回调线程）
    private var demuxPacketCount = 0                   // demux 已读包数（仅诊断）
    private var demuxStateCode: Int32 = 0              // 0 idle / 1 reading / 2 backoff / 3 reconnect（仅诊断）

    /// 播放/暂停按钮
    private lazy var playPauseButton: UIButton = {
        let btn = UIButton(type: .system)
        btn.setTitle("暂停", for: .normal)
        btn.setTitleColor(.white, for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        btn.backgroundColor = UIColor(white: 0, alpha: 0.5)
        btn.layer.cornerRadius = 22
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.addTarget(self, action: #selector(playPauseTapped), for: .touchUpInside)
        return btn
    }()

    // MARK: - 进度条 / 时间显示
    private var durationSec: Double = 0                 // 总时长（秒），0 表示未知
    private var mediaStartSec: Double = 0               // 流起始 PTS（秒），用于把 PTS 归一化成 0 起点
    private var lastVideoPTSSec: Double = -1            // 最近解码视频帧的 PTS（无音频时钟时用于显示进度）
    private var progressTimer: Timer?

    /// 进度条：可拖动 seek（拖动中只更新时间文本，松手后跳转）
    private lazy var progressSlider: UISlider = {
        let slider = UISlider()
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor(white: 1, alpha: 0.3)
        slider.isUserInteractionEnabled = true
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.addTarget(self, action: #selector(sliderTouchDown), for: .touchDown)
        slider.addTarget(self, action: #selector(sliderValueChanged), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderTouchUp),
                         for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return slider
    }()

    private lazy var currentTimeLabel: UILabel = {
        let label = UILabel()
        label.text = "00:00"
        label.textColor = .white
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    private lazy var durationLabel: UILabel = {
        let label = UILabel()
        label.text = "--:--"
        label.textColor = UIColor(white: 1, alpha: 0.7)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    // MARK: - 线程退出信号（stopPlay 等待所有线程安全退出后再释放资源）
    private let demuxDone = DispatchSemaphore(value: 0)
    private let videoDone = DispatchSemaphore(value: 0)
    private let audioDone = DispatchSemaphore(value: 0)

    // MARK: - 线程安全的 Packet 队列
    /// demux 线程写入，视频/音频解码线程消费
    /// 内部用 NSCondition 实现阻塞等待：队列空时 dequeue 阻塞，队列满时 enqueue 阻塞背压
    private var videoPacketQueue = PacketQueue(name: "video", maxCount: kMaxPacketQueueSize, dropWhenFull: false)
    private var audioPacketQueue = PacketQueue(name: "audio", maxCount: kMaxPacketQueueSize, dropWhenFull: true)

    // MARK: - 音频输出参数
    private let kAudioSampleRate: Float64 = 44100  // 输出采样率
    private let kAudioChannels: UInt32 = 2         // 输出声道数（stereo）
    private let kAudioBufferSize: UInt32 = 16384   // 每个 AudioQueue buffer 的字节数（约 93ms，3 个约 280ms）
    private let kAudioBufferCount = 3              // AudioQueue buffer 数量（三缓冲）

    // MARK: - Demux 重连 / 缓冲阈值
    private var resolvedURLString: String?                                       // 实际使用的 variant URL（重连复用）
    private var retiredFormatContexts: [UnsafeMutablePointer<AVFormatContext>] = [] // 重连后延迟释放的旧上下文
    private let decodeFlushLock = NSLock()                                       // 保护解码器 flush / 重建标记
    private var videoNeedsFlush = false                                          // 重连后视频解码器需 flush
    private var audioNeedsFlush = false                                          // 重连后音频解码器需 flush
    private var videoNeedsRebuild = false                                        // 重连后流参数变化，视频解码器需重建
    private var audioNeedsRebuild = false                                        // 重连后流参数变化，音频解码器需重建
    private let maxReconnectAttempts = 5                                         // 连续重连次数上限（读到包即重置）
    private var bufferLowPackets = 30                                            // 进入缓冲阈值：约 1 秒
    private var bufferHighPackets = 90                                           // 退出缓冲阈值：约 3 秒

    // MARK: - 阻塞 I/O 中断（stopPlay / 重连时让 av_read_frame 等尽快返回）
    private let interruptLock = NSLock()
    private var interruptIO = false       // true 表示正在停止，AVIOInterruptCB 返回 1 中断阻塞 I/O
    private var demuxStarted = false      // startPlay 是否已投递 demux 任务（stopPlay 等待用）

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupLayer()
        // 先添加播放按钮，进度条约束要引用它的 topAnchor，必须在同一父视图后才能激活
        setupPlayPauseButton()
        setupProgressUI()
        startProgressTimer()
        startPlay()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopPlay()
    }
}

// MARK: - 线程安全的 Packet 队列
/// 生产者-消费者模型：demux 线程 enqueue，解码线程 dequeue
/// - 队列空：dequeue 阻塞等待，直到有数据或 markFinished
/// - 队列满：视频阻塞背压；音频丢弃最旧包（见 enqueue 注释，避免循环等待死锁）
/// - 出队用 head 索引递进 + 批量压缩，均摊 O(1)（避免 removeFirst 的 O(n) 搬移）
private class PacketQueue {
    private var packets: [UnsafeMutablePointer<AVPacket>] = []
    private var head = 0                  // packets[0..<head] 是已出队待压缩的前缀
    private let maxCount: Int
    private let name: String              // 诊断用队列名（video/audio）
    private let dropWhenFull: Bool        // 满时丢最旧包（音频）而不是阻塞生产者
    private let lock = NSCondition()
    private var finished = false          // 标记生产者已结束，不会再有新数据
    private var lastDropLogTime: CFAbsoluteTime = 0

    init(name: String, maxCount: Int, dropWhenFull: Bool) {
        self.name = name
        self.maxCount = maxCount
        self.dropWhenFull = dropWhenFull
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return packets.count - head
    }

    /// 入队：clone 一份 packet（因为 demux 线程会 unref 原始 packet）
    /// - dropWhenFull=true（音频）：队列满时丢最旧的包。音频解码会被 PCM 背压卡住，
    ///   若这里阻塞，demux 会连视频一起停读，形成“视频等缓冲 ← demux 卡在 audio 队列”
    ///   的循环等待死锁（seek 后必现）
    /// - dropWhenFull=false（视频）：队列满时正常阻塞背压。视频包不能丢：丢包会让 h264
    ///   缺少参考帧（Missing reference picture），解码器只能偶尔吐出关键帧，画面看起来停住
    func enqueue(_ packet: UnsafeMutablePointer<AVPacket>) {
        lock.lock()
        var dropped = false
        if dropWhenFull {
            if packets.count - head >= maxCount && !finished {
                var oldest: UnsafeMutablePointer<AVPacket>? = packets[head]
                av_packet_free(&oldest)
                head += 1
                dropped = true
            }
        } else {
            while packets.count - head >= maxCount && !finished {
                lock.wait()   // 消费者取走数据 / flush / markFinished 时被唤醒
            }
        }
        guard !finished else {
            lock.unlock()
            return
        }
        let clone = av_packet_alloc()!
        av_packet_ref(clone, packet)
        packets.append(clone)
        // 已出队前缀足够大时一次性压缩，均摊 O(1)
        if head > 64 && head * 2 >= packets.count {
            packets.removeFirst(head)
            head = 0
        }
        let newCount = packets.count - head
        lock.signal()  // 唤醒等待中的 dequeue / waitUntilCount
        lock.unlock()
        if dropped {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastDropLogTime > 1.0 {
                lastDropLogTime = now
                vtlog("queue", "\(name) full(\(maxCount)) -> dropped oldest, count=\(newCount)")
            }
        }
    }

    /// 出队：队列空时阻塞等待，直到有数据或 markFinished
    /// 返回 nil 表示队列已结束，消费者应退出循环
    func dequeue() -> UnsafeMutablePointer<AVPacket>? {
        lock.lock()
        var waitStart: CFAbsoluteTime = 0
        while packets.count == head && !finished {
            if waitStart == 0 { waitStart = CFAbsoluteTimeGetCurrent() }
            lock.wait()
        }
        guard packets.count > head else {
            lock.unlock()
            if waitStart != 0, CFAbsoluteTimeGetCurrent() - waitStart > 0.2 {
                vtlog("queue", "\(name) dequeue wait ended: finished, blocked \(Int((CFAbsoluteTimeGetCurrent() - waitStart) * 1000))ms")
            }
            return nil
        }
        if waitStart != 0 {
            let blocked = CFAbsoluteTimeGetCurrent() - waitStart
            if blocked > 0.2 { vtlog("queue", "\(name) dequeue blocked \(Int(blocked * 1000))ms (starvation)") }
        }
        let pkt = packets[head]
        head += 1
        // 已出队前缀足够大时一次性压缩，均摊 O(1)
        if head > 64 && head * 2 >= packets.count {
            packets.removeFirst(head)
            head = 0
        }
        lock.signal()  // 唤醒可能因背压等待的 enqueue
        lock.unlock()
        return pkt
    }

    /// 等待队列中至少有 target 个包（缓冲状态机用，替代 10ms 轮询）
    /// 返回 false 表示等待期间队列已结束
    func waitUntilCount(atLeast target: Int) -> Bool {
        lock.lock()
        let start = CFAbsoluteTimeGetCurrent()
        let initial = packets.count - head
        if initial < target {
            vtlog("buffer", "\(name) wait for \(target), now=\(initial)")
        }
        while packets.count - head < target && !finished {
            lock.wait()
        }
        let reached = packets.count - head >= target
        let waited = CFAbsoluteTimeGetCurrent() - start
        let now = packets.count - head
        lock.unlock()
        if initial < target || !reached {
            vtlog("buffer", "\(name) wait done reached=\(reached) count=\(now) after \(Int(waited * 1000))ms")
        }
        return reached
    }

    /// 标记生产者已结束，唤醒所有等待的消费者与生产者
    func markFinished() {
        lock.lock()
        finished = true
        lock.broadcast()
        lock.unlock()
        vtlog("queue", "\(name) markFinished, count=\(count)")
    }

    /// 清空队列并释放所有 packet 内存
    func flush() {
        lock.lock()
        let dropped = packets.count - head
        for i in head..<packets.count {
            var p: UnsafeMutablePointer<AVPacket>? = packets[i]
            av_packet_free(&p)
        }
        packets.removeAll()
        head = 0
        lock.broadcast()  // 唤醒可能阻塞在背压上的 enqueue
        lock.unlock()
        if dropped > 0 { vtlog("queue", "\(name) flushed \(dropped) packets") }
    }
}

// MARK: - 渲染层设置
private extension FFmpegVTPlayerViewController {
    func setupLayer() {
        displayLayer.frame = view.bounds
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        view.layer.addSublayer(displayLayer)
    }

    /// 丢弃送显层里排队/已解码的旧时间线帧（保留当前画面）
    /// seek / 重连等时间线不连续点必须调用：否则 backward seek 后旧 PTS 的帧会让
    /// displayLayer 认为新帧落在“过去”，画面可能永久不再更新
    func flushDisplayLayer(reason: String) {
        if #available(iOS 18.0, *) {
            let renderer = displayLayer.sampleBufferRenderer
            vtlog("render", "flush(\(reason)) status=\(renderer.status.rawValue) requiresFlush=\(renderer.requiresFlushToResumeDecoding) ready=\(renderer.isReadyForMoreMediaData)")
            renderer.flush(removingDisplayedImage: false) { }
        } else {
            vtlog("render", "flush(\(reason)) status=\(displayLayer.status.rawValue) requiresFlush=\(displayLayer.requiresFlushToResumeDecoding) ready=\(displayLayer.isReadyForMoreMediaData)")
            displayLayer.flush()
        }
    }
}

// MARK: - 播放/暂停按钮
private extension FFmpegVTPlayerViewController {

    func setupPlayPauseButton() {
        view.addSubview(playPauseButton)
        NSLayoutConstraint.activate([
            playPauseButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            playPauseButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
            playPauseButton.widthAnchor.constraint(equalToConstant: 88),
            playPauseButton.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    @objc func playPauseTapped() {
        togglePlayPause()
    }

    /// 切换播放/暂停
    /// 暂停时：冻结音频主时钟并暂停 AudioQueue（否则静音 buffer 仍会推进时钟）
    /// 恢复时：重置墙钟插值基准，避免暂停时长被算进音视频同步
    func togglePlayPause() {
        pauseLock.lock()
        isPaused.toggle()
        let nowPaused = isPaused
        pauseLock.unlock()

        if nowPaused {
            // 把墙钟插值出的进度固化进 audioPTSSec，暂停期间音频时钟保持不变
            audioClockLock.lock()
            audioPTSSec += CFAbsoluteTimeGetCurrent() - audioPTSWallTime
            audioPTSWallTime = CFAbsoluteTimeGetCurrent()
            audioClockLock.unlock()
            pauseStartWall = CFAbsoluteTimeGetCurrent()
            if let aq = audioQueue {
                AudioQueuePause(aq)
                vtlog("audio", "AudioQueuePause (user pause)")
            }
        } else {
            audioClockLock.lock()
            audioPTSWallTime = CFAbsoluteTimeGetCurrent()
            audioClockLock.unlock()
            // 无音频流时的墙钟同步：把暂停时长从基准时间中扣除
            if firstVideoPTSSec >= 0 {
                playbackStartTime += CFAbsoluteTimeGetCurrent() - pauseStartWall
            }
            // 缓冲期间不恢复音频，等视频线程攒够数据后统一恢复（音画同停同播）
            if !isBuffering, let aq = audioQueue {
                AudioQueueStart(aq, nil)
                vtlog("audio", "AudioQueueStart (user resume)")
            } else {
                vtlog("audio", "user resume skipped audio start (buffering=\(isBuffering) audioQueue=\(audioQueue != nil))")
            }
        }
        playPauseButton.setTitle(nowPaused ? "播放" : "暂停", for: .normal)
    }

    /// 解码/读包线程中的暂停等待：暂停时原地轮询，恢复或停止后返回
    /// 暂停状态下的 seek 需要先解出一帧预览画面，此时视为不暂停
    func waitIfPaused() {
        while isPlaying {
            pauseLock.lock()
            let paused = isPaused
            let preview = seekPreviewPending
            pauseLock.unlock()
            if !paused || preview { return }
            usleep(10_000) // 10ms
        }
    }
}

// MARK: - 进度条 / 时间显示
private extension FFmpegVTPlayerViewController {

    func setupProgressUI() {
        view.addSubview(progressSlider)
        view.addSubview(currentTimeLabel)
        view.addSubview(durationLabel)
        NSLayoutConstraint.activate([
            // 进度条在播放/暂停按钮上方
            progressSlider.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            progressSlider.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            progressSlider.bottomAnchor.constraint(equalTo: playPauseButton.topAnchor, constant: -12),
            // 当前时间 / 总时长在进度条上方两侧
            currentTimeLabel.leadingAnchor.constraint(equalTo: progressSlider.leadingAnchor),
            currentTimeLabel.bottomAnchor.constraint(equalTo: progressSlider.topAnchor, constant: -6),
            durationLabel.trailingAnchor.constraint(equalTo: progressSlider.trailingAnchor),
            durationLabel.bottomAnchor.constraint(equalTo: currentTimeLabel.bottomAnchor)
        ])
    }

    /// 打开输入后刷新总时长显示（demux 线程 → 主线程）
    func refreshDurationUI() {
        if durationSec > 0 {
            progressSlider.maximumValue = Float(durationSec)
            durationLabel.text = Self.timeString(durationSec)
        } else {
            progressSlider.maximumValue = 1
            durationLabel.text = "--:--"
        }
    }

    func startProgressTimer() {
        progressTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.progressTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        progressTimer = timer
    }

    /// 定时刷新进度条和当前时间（拖动中不覆盖用户拖动的位置）
    func progressTick() {
        logPlaybackStatusIfNeeded()

        pauseLock.lock()
        let paused = isPaused
        pauseLock.unlock()
        guard !paused, !isScrubbing, durationSec > 0 else { return }

        let position = min(max(currentPlaybackPosition(), 0), durationSec)
        progressSlider.value = Float(position)
        currentTimeLabel.text = Self.timeString(position)
    }

    /// 每 2 秒输出一条心跳状态，用于判断是哪一环卡住（主线程 / demux / 解码线程 / AudioQueue）
    func logPlaybackStatusIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastStatusLogTime >= 2.0 else { return }
        lastStatusLogTime = now

        pauseLock.lock()
        let paused = isPaused
        let preview = seekPreviewPending
        pauseLock.unlock()

        audioClockLock.lock()
        let ready = audioClockReady
        let pos = audioPTSSec
        audioClockLock.unlock()

        seekLock.lock()
        let pending = pendingSeekSec
        let pendingSerial = pendingSeekSerial
        seekLock.unlock()

        decodeFlushLock.lock()
        let vFlush = videoNeedsFlush, aFlush = audioNeedsFlush
        let vRebuild = videoNeedsRebuild, aRebuild = audioNeedsRebuild
        decodeFlushLock.unlock()

        let vq = videoPacketQueue.count
        let aqCount = audioPacketQueue.count
        let pcm: Int
        audioDataLock.lock()
        pcm = audioPCMData.count
        audioDataLock.unlock()

        vtlog("status", "playing=\(isPlaying) paused=\(paused) preview=\(preview) buffering=\(isBuffering) demuxState=\(demuxStateCode) demuxPkts=\(demuxPacketCount) vQ=\(vq) aQ=\(aqCount) pcm=\(pcm)B seekPending=\(pending != nil ? pendingSerial : 0) vFlush=\(vFlush) aFlush=\(aFlush) vRebuild=\(vRebuild) aRebuild=\(aRebuild) audioClockReady=\(ready) audioClock=\(String(format: "%.2f", pos)) lastVPTS=\(String(format: "%.2f", lastVideoPTSSec)) aq=\(audioQueue != nil)")
    }

    /// 当前播放位置（秒，0 起点）
    /// 优先用音频主时钟；无音频流时用最近解码视频帧的 PTS
    func currentPlaybackPosition() -> Double {
        audioClockLock.lock()
        let ready = audioClockReady
        let audioPos = audioPTSSec + (CFAbsoluteTimeGetCurrent() - audioPTSWallTime)
        audioClockLock.unlock()
        if ready { return audioPos - mediaStartSec }
        if lastVideoPTSSec >= 0 { return lastVideoPTSSec - mediaStartSec }
        return 0
    }

    static func timeString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Seek（进度条拖动）
private extension FFmpegVTPlayerViewController {

    @objc func sliderTouchDown() {
        isScrubbing = true
    }

    /// 拖动中只更新时间文本，不立即跳转，避免频繁 seek
    @objc func sliderValueChanged() {
        currentTimeLabel.text = Self.timeString(Double(progressSlider.value))
    }

    /// 松手后跳转并继续播放
    @objc func sliderTouchUp() {
        guard isScrubbing else { return }
        isScrubbing = false
        let target = Double(progressSlider.value)
        currentTimeLabel.text = Self.timeString(target)
        seek(to: target)
    }

    /// 请求跳转到指定位置（0 起点秒）
    /// 实际 seek 由 demux 线程执行，避免与阻塞中的 av_read_frame 并发操作同一个 AVFormatContext
    func seek(to seconds: Double) {
        var target = max(seconds, 0)
        if durationSec > 0 { target = min(target, durationSec) }

        seekSerial += 1
        let serial = seekSerial
        pauseLock.lock()
        let paused = isPaused
        pauseLock.unlock()
        vtlog("seek", "#\(serial) request target=\(String(format: "%.3f", target))s duration=\(String(format: "%.1f", durationSec)) paused=\(paused) vQ=\(videoPacketQueue.count) aQ=\(audioPacketQueue.count) demuxPkts=\(demuxPacketCount)")

        // 立即更新进度显示，避免松手后进度条回跳。
        // 音频时钟只在 demux 线程真正 apply 时重置：提前改会让还在播旧音频的这段时间
        // 里所有视频帧都命中丢帧分支（旧时钟已跳到新位置）
        lastVideoPTSSec = mediaStartSec + target

        // 记录请求；暂停状态下需要先解出一帧预览，否则画面停在旧帧
        seekLock.lock()
        pendingSeekSec = target
        pendingSeekSerial = serial
        seekLock.unlock()
        pauseLock.lock()
        if isPaused { seekPreviewPending = true }
        pauseLock.unlock()

        // 丢弃旧数据，并唤醒可能阻塞在队列背压上的 demux 线程
        videoPacketQueue.flush()
        audioPacketQueue.flush()
        vtlog("seek", "#\(serial) request queued, old packets flushed")
    }

    /// demux 线程：执行挂起的 seek
    /// 返回值：本次实际执行的 seek 序号（无请求时返回 nil），供调用方记录落点
    @discardableResult
    func applyPendingSeekIfNeeded() -> Int? {
        seekLock.lock()
        let target = pendingSeekSec
        let serial = pendingSeekSerial
        pendingSeekSec = nil
        seekLock.unlock()
        guard let target else { return nil }
        // 重连中暂时无法 seek，保留请求等上下文恢复后执行
        guard let fmt = formatCtx else {
            seekLock.lock()
            pendingSeekSec = target
            pendingSeekSerial = serial
            seekLock.unlock()
            vtlog("seek", "#\(serial) deferred: formatCtx is nil (reconnecting)")
            return nil
        }

        let startPos = mediaStartSec + target
        let seekPTS = Int64(startPos * Double(AV_TIME_BASE))
        vtlog("seek", "#\(serial) apply target=\(String(format: "%.3f", target))s start=\(String(format: "%.3f", mediaStartSec))s seekPTS=\(seekPTS) flag=AVSEEK_FLAG_BACKWARD")
        let ret = av_seek_frame(fmt, -1, seekPTS, AVSEEK_FLAG_BACKWARD)
        vtlog("seek", "#\(serial) av_seek_frame ret=\(ret)")

        // 丢弃 seek 前的旧包、旧 PCM，避免新位置先播出旧内容
        videoPacketQueue.flush()
        audioPacketQueue.flush()
        resetAudioForSeek()

        // 送显层可能还排着旧时间线的帧，flush 后从关键帧重新起播。
        // 放主线程执行，与后续送显的 main.async 保持 FIFO 顺序（flush 一定先于新帧入队）
        DispatchQueue.main.async { [weak self] in
            self?.flushDisplayLayer(reason: "seek#\(serial)")
        }

        // 重置音视频同步基准
        lastVideoPTSSec = startPos
        firstVideoPTSSec = -1
        playbackStartTime = CFAbsoluteTimeGetCurrent()
        audioClockLock.lock()
        audioPTSSec = startPos
        audioPTSWallTime = CFAbsoluteTimeGetCurrent()
        audioClockReady = false   // seek 是不连续点，需要重新建立音频时钟基准
        audioClockLock.unlock()

        // 让解码线程清掉解码器内部残留帧
        decodeFlushLock.lock()
        videoNeedsFlush = true
        audioNeedsFlush = true
        videoNeedsRebuild = false
        audioNeedsRebuild = false
        decodeFlushLock.unlock()
        vtlog("seek", "#\(serial) sync reset: vPTS=\(String(format: "%.3f", startPos)) audioPTS=\(String(format: "%.3f", startPos)) ready=false; set videoNeedsFlush/audioNeedsFlush")

        return serial
    }

    /// seek 时清空 AudioQueue 中尚未播完的旧音频并重新入队静音 buffer
    func resetAudioForSeek() {
        let hasQueue = audioQueue != nil
        vtlog("audio", "seek reset: audioQueue=\(hasQueue) paused=\(isPaused) buffering=\(isBuffering)")
        guard let aq = audioQueue else { return }
        AudioQueuePause(aq)
        AudioQueueReset(aq)

        audioDataLock.lock()
        let pcmBefore = audioPCMData.count
        audioPCMData.removeAll()
        audioDataLock.unlock()
        vtlog("audio", "AudioQueue reset, dropped \(pcmBefore) bytes PCM, refill silence")

        // AudioQueueReset 后需要重新填充并入队，否则不会再有播放回调
        for buf in audioBuffers {
            if let b = buf { fillAudioBuffer(aq, b) }
        }

        pauseLock.lock()
        let paused = isPaused
        pauseLock.unlock()
        // 缓冲中保持暂停，等视频线程攒够数据后统一恢复（音画同停同播）
        if !paused && !isBuffering && isPlaying {
            AudioQueueStart(aq, nil)
            vtlog("audio", "AudioQueueStart after seek")
        } else {
            vtlog("audio", "AudioQueue stays paused after seek (paused=\(paused) buffering=\(isBuffering) playing=\(isPlaying))")
        }
    }
}

// MARK: - 播放控制
private extension FFmpegVTPlayerViewController {

    /// 启动播放流程
    /// 1. 主线程配置 AVAudioSession（必须在主线程）
    /// 2. demux 线程：打开输入 → 设置音频输出 → 预缓冲 → 启动视频/音频解码线程 → 进入 demux 循环
    func startPlay() {
        // AVAudioSession 必须在主线程配置，否则 AudioQueue 会报 err=-19431
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            print("❌ AVAudioSession setup failed: \(error)")
        }

        // 新一次播放开始：清除上次停止留下的中断标记
        interruptLock.lock()
        interruptIO = false
        interruptLock.unlock()
        demuxStarted = true
        vtlog("lifecycle", "startPlay begin url=\(urlString ?? "nil")")

        demuxQueue.async { [weak self] in
            guard let self else { return }
            // 打开失败（URL 错误 / 被停止中断）就不再启动任何线程和预缓冲
            guard self.openInput() else {
                print("❌ openInput failed, abort playback")
                self.demuxDone.signal()
                self.videoDone.signal()
                self.audioDone.signal()
                return
            }
            self.setupAudioOutput()

            // 预缓冲：先读一批数据到队列，避免开播就断流
            self.prebuffer()

            // 启动视频解码线程
            self.videoDecodeQueue.async { [weak self] in
                vtlog("lifecycle", "video decode thread start")
                self?.videoDecodeLoop()
                vtlog("lifecycle", "video decode thread exit")
                self?.videoDone.signal()
            }
            // 启动音频解码线程
            self.audioDecodeQueue.async { [weak self] in
                vtlog("lifecycle", "audio decode thread start")
                self?.audioDecodeLoop()
                vtlog("lifecycle", "audio decode thread exit")
                self?.audioDone.signal()
            }
            // 当前线程继续做 demux（持续读包分发）
            self.demuxLoop()
            vtlog("lifecycle", "demux thread exit")
            self.demuxDone.signal()
        }
    }

    /// 停止播放并释放所有资源
    /// 关键：必须等待所有工作线程退出后再释放 FFmpeg 资源，否则会 EXC_BAD_ACCESS
    func stopPlay() {
        vtlog("lifecycle", "stopPlay begin, demuxPkts=\(demuxPacketCount) vQ=\(videoPacketQueue.count) aQ=\(audioPacketQueue.count)")
        // 1. 先置中断标记：阻塞在网络 I/O 上的 av_read_frame / avformat_open_input 会立即返回
        interruptLock.lock()
        interruptIO = true
        interruptLock.unlock()

        // 2. 通知所有循环退出
        isPlaying = false
        pauseLock.lock()
        isPaused = false
        pauseLock.unlock()
        progressTimer?.invalidate()
        progressTimer = nil
        videoPacketQueue.markFinished()
        audioPacketQueue.markFinished()

        // 3. 立即停掉音频输出：不能等线程退出后再停，否则等 semaphore 的这段时间声音还在播
        if let aq = audioQueue {
            AudioQueueStop(aq, true)
            vtlog("audio", "AudioQueueStop (stopPlay)")
        }

        // 4. 等待三个工作线程安全退出（共享 3 秒截止时间，防止主线程被长时间卡住）
        var allExited = true
        if demuxStarted {
            let deadline = DispatchTime.now() + .seconds(3)
            if demuxDone.wait(timeout: deadline) == .timedOut { allExited = false; vtlog("lifecycle", "demux thread did NOT exit in 3s") }
            if videoDone.wait(timeout: deadline) == .timedOut { allExited = false; vtlog("lifecycle", "video thread did NOT exit in 3s") }
            if audioDone.wait(timeout: deadline) == .timedOut { allExited = false; vtlog("lifecycle", "audio thread did NOT exit in 3s") }
        }
        vtlog("lifecycle", "stopPlay threads allExited=\(allExited)")

        // 5. 清理渲染层
        if #available(iOS 18.0, *) {
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true) {  }
        } else {
            displayLayer.flushAndRemoveImage()
        }

        // 6. 回收 AudioQueue（第 3 步已停止播放，这里等线程退出后只释放 buffer 与实例）
        if let aq = audioQueue {
            for buf in audioBuffers {
                if let b = buf { AudioQueueFreeBuffer(aq, b) }
            }
            AudioQueueDispose(aq, true)
            audioQueue = nil
            audioBuffers.removeAll()
        }

        // 7. 清空 packet 队列
        videoPacketQueue.flush()
        audioPacketQueue.flush()

        // 8. 释放 FFmpeg 资源
        // 线程都在超时内退出 → 同步释放；否则说明仍有线程在用，等它们真正退出后再释放，
        // 绝不能在这里无条件 close/free（会 use-after-free）
        if allExited {
            releaseFFmpegResources()
        } else {
            print("⚠️ stopPlay: 工作线程未在超时内退出，改为延迟释放 FFmpeg 资源")
            demuxQueue.async { [self] in
                demuxDone.wait()
                videoDone.wait()
                audioDone.wait()
                releaseFFmpegResources()
            }
        }
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    /// 释放 FFmpeg 资源（顺序重要：先释放编解码器，再释放格式上下文）
    /// 调用前提：所有工作线程已确认退出
    func releaseFFmpegResources() {
        if swrCtx != nil { swr_free(&self.swrCtx) }
        if let sws = swsCtx { sws_freeContext(sws); swsCtx = nil }
        if audioCodecCtx != nil { avcodec_free_context(&self.audioCodecCtx) }
        if codecCtx != nil { avcodec_free_context(&self.codecCtx) }
        if formatCtx != nil { avformat_close_input(&self.formatCtx) }
        // 重连时延迟释放的旧上下文（解码线程已退出，可以安全释放）
        for oldCtx in retiredFormatContexts {
            var ctx: UnsafeMutablePointer<AVFormatContext>? = oldCtx
            avformat_close_input(&ctx)
        }
        retiredFormatContexts.removeAll()
        if hwDeviceCtx != nil { av_buffer_unref(&self.hwDeviceCtx) }
        avformat_network_deinit()
    }
}

// MARK: - AudioQueue 回调与音频输出

/// AudioQueue 的 C 回调函数（不能是实例方法）
/// 当一个 buffer 播放完毕后被系统调用，需要填充新数据并重新入队
private func audioQueueOutputCallback(
    inUserData: UnsafeMutableRawPointer?,
    inAQ: AudioQueueRef,
    inBuffer: AudioQueueBufferRef
) {
    guard let userData = inUserData else { return }
    // 通过 Unmanaged 指针恢复 VC 实例（setupAudioOutput 时传入的 selfPtr）
    let vc = Unmanaged<FFmpegVTPlayerViewController>.fromOpaque(userData).takeUnretainedValue()
    vc.fillAudioBuffer(inAQ, inBuffer)
}

private extension FFmpegVTPlayerViewController {

    /// 创建 AudioQueue 并启动音频播放
    /// 输出格式：S16 interleaved / 44100Hz / stereo（4 bytes per frame）
    /// 回调不绑定 RunLoop（传 nil），由 AudioQueue 内部线程触发，避免受主线程卡顿影响
    func setupAudioOutput() {
        guard audioStreamIndex >= 0 else { return }

        // S16 interleaved: 2 channels × 16bit = 4 bytes per frame
        var format = AudioStreamBasicDescription(
            mSampleRate: kAudioSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: kAudioChannels, mBitsPerChannel: 16, mReserved: 0
        )

        // 传递 self 指针给回调函数（passUnretained 不增加引用计数）
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = AudioQueueNewOutput(
            &format, audioQueueOutputCallback, selfPtr,
            nil,                                     // RunLoop 为 nil：回调走 AudioQueue 内部线程
            nil,                                     // RunLoopMode 随之传 nil
            0,
            &audioQueue
        )
        guard status == noErr, let aq = audioQueue else {
            print("❌ AudioQueue create failed: \(status)")
            return
        }

        // 分配 3 个循环 buffer，初始填充静音并入队
        audioBuffers = [AudioQueueBufferRef?](repeating: nil, count: kAudioBufferCount)
        for i in 0..<kAudioBufferCount {
            AudioQueueAllocateBuffer(aq, kAudioBufferSize, &audioBuffers[i])
            if let buf = audioBuffers[i] {
                buf.pointee.mAudioDataByteSize = 0
                fillAudioBuffer(aq, buf)
            }
        }
        AudioQueueStart(aq, nil)
        vtlog("audio", "AudioQueue created, started, buffers=\(kAudioBufferCount)×\(kAudioBufferSize)B")
    }

    /// 填充 AudioQueue buffer
    /// 这是音频时钟推进的核心位置：
    /// - 有 PCM 数据时：拷贝数据到 buffer，按消费的采样数推进 audioPTSSec
    /// - 无 PCM 数据时：填充静音，只刷新 audioPTSWallTime（防止时钟差值累积导致跳变）
    /// - 用回调传入的 aq 入队，而不是读 self.audioQueue，避免与 stopPlay 置空产生竞争
    func fillAudioBuffer(_ aq: AudioQueueRef, _ buffer: AudioQueueBufferRef) {
        let needed = Int(kAudioBufferSize)
        var bytesConsumed = 0

        audioDataLock.lock()
        let available = min(needed, audioPCMData.count)
        if available > 0 {
            _ = audioPCMData.withUnsafeBytes { rawPtr in
                memcpy(buffer.pointee.mAudioData, rawPtr.baseAddress!, available)
            }
            buffer.pointee.mAudioDataByteSize = UInt32(available)
            audioPCMData.removeFirst(available)
            bytesConsumed = available
        } else {
            // 无数据时填静音，防止 AudioQueue 饥饿报错
            memset(buffer.pointee.mAudioData, 0, needed)
            buffer.pointee.mAudioDataByteSize = UInt32(needed)
        }
        let pcmLeft = audioPCMData.count
        audioDataLock.unlock()

        // 更新音频时钟
        audioClockLock.lock()
        var consumedSec = 0.0
        if bytesConsumed > 0 {
            // 消费了 bytesConsumed 字节 = bytesConsumed / (2channels × 2bytes) 个采样
            consumedSec = Double(bytesConsumed) / (Double(kAudioChannels) * 2.0) / kAudioSampleRate
            audioPTSSec += consumedSec
        }
        // 关键：无论是否有数据，都刷新墙钟时间
        // 否则静音期间 getAudioClockSec() = audioPTSSec + (很大的墙钟差) → 时钟暴涨
        audioPTSWallTime = CFAbsoluteTimeGetCurrent()
        let clockNow = audioPTSSec
        audioClockLock.unlock()

        if bytesConsumed > 0 {
            vtlog("audio", "clock += \(String(format: "%.3f", consumedSec))s -> \(String(format: "%.3f", clockNow))s, pcmLeft=\(pcmLeft)")
        } else {
            // 静音填充限频日志，避免刷屏
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastSilenceLogTime > 1.0 {
                lastSilenceLogTime = now
                vtlog("audio", "silence fill (no PCM): clock=\(String(format: "%.3f", clockNow))s")
            }
        }

        AudioQueueEnqueueBuffer(aq, buffer, 0, nil)
    }

    /// 将解码后的 PCM 数据写入缓冲区
    /// 带背压控制：缓冲区超过 256KB 时阻塞等待，防止内存无限增长
    func enqueueAudioPCM(_ data: Data) {
        var waitStart: CFAbsoluteTime = 0
        while isPlaying {
            audioDataLock.lock()
            let size = audioPCMData.count
            audioDataLock.unlock()
            if size < 256 * 1024 {
                if waitStart != 0 {
                    vtlog("audio", "PCM backpressure released after \(Int((CFAbsoluteTimeGetCurrent() - waitStart) * 1000))ms, size=\(size)")
                }
                break
            }
            if waitStart == 0 {
                waitStart = CFAbsoluteTimeGetCurrent()
                vtlog("audio", "PCM backpressure: buffer=\(size) bytes, audio decode blocked")
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        audioDataLock.lock()
        audioPCMData.append(data)
        audioDataLock.unlock()
    }

    /// 缓冲状态机与音频联动：
    /// - 进入缓冲：暂停 AudioQueue，音画同停（否则音频继续走、视频停滞，恢复后大量丢帧）
    /// - 退出缓冲：重置墙钟插值基准，避免缓冲期间的墙钟差被计入音频时钟
    func setAudioBuffering(_ buffering: Bool) {
        audioClockLock.lock()
        audioPTSWallTime = CFAbsoluteTimeGetCurrent()
        audioClockLock.unlock()

        guard let aq = audioQueue else { return }
        if buffering {
            AudioQueuePause(aq)
            vtlog("audio", "AudioQueuePause (buffering)")
        } else {
            pauseLock.lock()
            let paused = isPaused
            pauseLock.unlock()
            if !paused && isPlaying {
                AudioQueueStart(aq, nil)
                vtlog("audio", "AudioQueueStart (buffer exit)")
            } else {
                vtlog("audio", "buffer exit but not starting (paused=\(paused) playing=\(isPlaying))")
            }
        }
    }

    /// 获取当前音频时钟（秒）
    /// 通过墙钟插值实现亚帧精度：audioPTSSec 是上次 fillAudioBuffer 时的值，
    /// 加上自那以后经过的墙钟时间，得到"现在"的音频播放位置
    func getAudioClockSec() -> Double {
        audioClockLock.lock()
        let clock = audioPTSSec + (CFAbsoluteTimeGetCurrent() - audioPTSWallTime)
        audioClockLock.unlock()
        return clock
    }
}

// MARK: - FFmpeg 打开输入 / Demux / 预缓冲
private extension FFmpegVTPlayerViewController {

    /// 打开输入流并初始化视频/音频解码器
    /// 返回 false 表示打开或初始化失败，调用方不应继续启动线程
    /// 流程：
    /// 1. 如果是 HLS master playlist，先解析选择一个 variant 子 playlist
    /// 2. avformat_open_input 打开输入
    /// 3. avformat_find_stream_info 探测流信息
    /// 4. 遍历 streams 找到视频流和音频流
    /// 5. 初始化视频解码器（优先 VideoToolbox 硬解，不支持时软解）
    /// 6. 初始化音频解码器 + SwrContext 重采样
    func openInput() -> Bool {
        avformat_network_init()

        // HLS 优化：解析 master playlist，选择单个 variant，避免 FFmpeg 同时下载所有 variant
        let actualURL = resolveHLSVariantURL(urlString) ?? urlString!
        resolvedURLString = actualURL   // 重连时直接复用，避免再次拉 master playlist

        guard let allocCtx = avformat_alloc_context() else { return false }
        formatCtx = allocCtx
        // 安装中断回调：stopPlay / 重连时可以打断阻塞中的网络 I/O
        installInterruptCallback(allocCtx)
        // 限制探测参数，加速 HLS 打开（默认值太大会导致等待很久）
        allocCtx.pointee.probesize = 512_000           // 最多探测 512KB 数据
        allocCtx.pointee.max_analyze_duration = 2_000_000 // 最多分析 2 秒

        var opts: OpaquePointer?
        av_dict_set(&opts, "timeout", "10000000", 0)      // TCP 连接超时 10 秒（微秒）
        av_dict_set(&opts, "rw_timeout", "10000000", 0)    // 读写超时 10 秒

        guard avformat_open_input(&formatCtx, actualURL, nil, &opts) >= 0 else {
            print("❌ open input failed"); av_dict_free(&opts); return false
        }
        av_dict_free(&opts)

        guard let openedCtx = formatCtx,
              avformat_find_stream_info(openedCtx, nil) >= 0 else {
            print("❌ find stream info failed"); return false
        }

        print("ℹ️ nb_streams=\(formatCtx!.pointee.nb_streams)")

        // 遍历所有 stream，找第一个视频流和第一个音频流
        for i in 0..<formatCtx!.pointee.nb_streams {
            let stream = formatCtx!.pointee.streams[Int(i)]!
            let codecType = stream.pointee.codecpar.pointee.codec_type
            if codecType == AVMEDIA_TYPE_VIDEO && videoStreamIndex < 0 {
                videoStreamIndex = Int32(i); videoStream = stream
            } else if codecType == AVMEDIA_TYPE_AUDIO && audioStreamIndex < 0 {
                audioStreamIndex = Int32(i); audioStream = stream
            }
        }

        print("ℹ️ video=\(videoStreamIndex), audio=\(audioStreamIndex)")

        // ---- 缓冲阈值按秒换算成包数 ----
        // HLS 的 TS 流基本是一帧一个 packet，用帧率把"秒"折算成队列里的包数
        var fps = 30.0
        if let vs = videoStream {
            let fr = vs.pointee.avg_frame_rate
            if fr.num > 0 && fr.den > 0 { fps = Double(fr.num) / Double(fr.den) }
        }
        if !(fps.isFinite && fps > 1 && fps < 120) { fps = 30 }
        bufferLowPackets = max(2, Int(1.0 * fps))          // 队列不足 1 秒 → 进入缓冲
        bufferHighPackets = max(bufferLowPackets + 1, Int(3.0 * fps))  // 攒到 3 秒 → 恢复播放
        print("ℹ️ fps=\(fps), buffer low/high packets=\(bufferLowPackets)/\(bufferHighPackets)")

        // ---- 计算总时长与流起始时间 ----
        // formatCtx.duration 单位为 AV_TIME_BASE（微秒）；stream 的 duration 需要用 time_base 换算
        mediaStartSec = formatCtx!.pointee.start_time > 0
            ? Double(formatCtx!.pointee.start_time) / Double(AV_TIME_BASE) : 0
        var totalSec = formatCtx!.pointee.duration > 0
            ? Double(formatCtx!.pointee.duration) / Double(AV_TIME_BASE) : 0
        if totalSec <= 0, let vs = videoStream, vs.pointee.duration > 0 {
            totalSec = Double(vs.pointee.duration) * av_q2d(vs.pointee.time_base)
        }
        durationSec = totalSec
        print("ℹ️ duration=\(totalSec)s, start=\(mediaStartSec)s")
        DispatchQueue.main.async { [weak self] in
            self?.refreshDurationUI()
        }

        // ---- 视频解码器初始化 ----
        if let vs = videoStream, !setupVideoDecoder(vs) {
            return false
        }

        // ---- 音频解码器初始化 ----
        if let as_ = audioStream, !setupAudioDecoder(as_) {
            return false
        }

        return true
    }

    /// 初始化 / 重建视频解码器（openInput 与重连共用）
    /// 已存在的解码器和软解转换上下文会先释放，保证重复调用安全
    func setupVideoDecoder(_ stream: UnsafeMutablePointer<AVStream>) -> Bool {
        let codecId = stream.pointee.codecpar.pointee.codec_id
        // 根据流的 codec_id 自动查找解码器（不硬编码 H.264，兼容所有编码格式）
        guard let codec = avcodec_find_decoder(codecId) else {
            print("❌ no video decoder")
            return false
        }

        if codecCtx != nil { avcodec_free_context(&codecCtx) }
        if let sws = swsCtx { sws_freeContext(sws); swsCtx = nil }

        codecCtx = avcodec_alloc_context3(codec)
        guard let ctx = codecCtx,
              avcodec_parameters_to_context(ctx, stream.pointee.codecpar) >= 0 else {
            avcodec_free_context(&codecCtx)
            return false
        }

        // VideoToolbox 硬解仅支持 H.264 和 H.265
        if codecId == AV_CODEC_ID_H264 || codecId == AV_CODEC_ID_HEVC {
            var deviceCtx: UnsafeMutablePointer<AVBufferRef>?
            if av_hwdevice_ctx_create(&deviceCtx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0 {
                if hwDeviceCtx != nil { av_buffer_unref(&hwDeviceCtx) }
                hwDeviceCtx = deviceCtx
                ctx.pointee.hw_device_ctx = av_buffer_ref(hwDeviceCtx)
            }
            // get_format 回调：告诉 FFmpeg 优先选择 VideoToolbox 像素格式
            ctx.pointee.get_format = { _, pixFmtsOpt in
                guard let pixFmts = pixFmtsOpt else { return AV_PIX_FMT_NONE }
                var p = pixFmts
                while p.pointee != AV_PIX_FMT_NONE {
                    if p.pointee == AV_PIX_FMT_VIDEOTOOLBOX { return p.pointee }
                    p = p.advanced(by: 1)
                }
                return pixFmts.pointee  // fallback 到第一个支持的格式（软解）
            }
        }
        guard avcodec_open2(ctx, codec, nil) >= 0 else {
            print("❌ open video codec failed")
            avcodec_free_context(&codecCtx)
            return false
        }
        return true
    }

    /// 初始化 / 重建音频解码器 + 重采样上下文（openInput 与重连共用）
    func setupAudioDecoder(_ stream: UnsafeMutablePointer<AVStream>) -> Bool {
        let codecId = stream.pointee.codecpar.pointee.codec_id
        guard let codec = avcodec_find_decoder(codecId) else {
            print("❌ no audio decoder")
            return false
        }

        if audioCodecCtx != nil { avcodec_free_context(&audioCodecCtx) }
        if swrCtx != nil { swr_free(&swrCtx) }

        audioCodecCtx = avcodec_alloc_context3(codec)
        guard let ctx = audioCodecCtx,
              avcodec_parameters_to_context(ctx, stream.pointee.codecpar) >= 0,
              avcodec_open2(ctx, codec, nil) >= 0 else {
            print("❌ open audio codec failed")
            avcodec_free_context(&audioCodecCtx)
            return false
        }
        // 设置重采样：将音频原始格式转换为 S16/44100/stereo
        setupSwrContext(ctx)
        return true
    }

    /// 给 formatCtx 安装 AVIOInterruptCB
    /// stopPlay / 重连把 interruptIO 置为 true 后，阻塞中的 avformat_open_input、
    /// av_read_frame、avformat_find_stream_info 会尽快返回，避免线程卡死在网络 I/O 上
    func installInterruptCallback(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        ctx.pointee.interrupt_callback = AVIOInterruptCB(
            callback: { opaque in
                guard let opaque else { return 0 }
                let vc = Unmanaged<FFmpegVTPlayerViewController>.fromOpaque(opaque).takeUnretainedValue()
                vc.interruptLock.lock()
                defer { vc.interruptLock.unlock() }
                return vc.interruptIO ? 1 : 0
            },
            opaque: Unmanaged.passUnretained(self).toOpaque()
        )
    }

    /// 解析 HLS master playlist，选择一个 variant 子 playlist URL
    /// 目的：FFmpeg 打开 master playlist 时会同时下载所有 variant 的 TS 分片，
    /// 导致带宽浪费和大量超时。手动选择一个 variant 后直接传子 playlist URL 给 FFmpeg，
    /// 它就只会下载这一路。
    func resolveHLSVariantURL(_ urlStr: String) -> String? {
        guard urlStr.lowercased().contains(".m3u8"),
              let url = URL(string: urlStr) else { return nil }

        // 同步下载 master playlist 文本
        let semaphore = DispatchSemaphore(value: 0)
        var playlistContent: String?
        let task = URLSession.shared.dataTask(with: url) { data, _, _ in
            if let data = data { playlistContent = String(data: data, encoding: .utf8) }
            semaphore.signal()
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 10)

        guard let content = playlistContent else { return nil }
        // 如果没有 #EXT-X-STREAM-INF，说明不是 master playlist，直接用原 URL
        guard content.contains("#EXT-X-STREAM-INF") else { return nil }

        // 解析所有 variant 的带宽和 URL
        var variants: [(bandwidth: Int, url: String)] = []
        let lines = content.components(separatedBy: .newlines)

        for (i, line) in lines.enumerated() {
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                var bandwidth = 0
                if let range = line.range(of: "BANDWIDTH=") {
                    let start = range.upperBound
                    let rest = line[start...]
                    let numStr = rest.prefix(while: { $0.isNumber })
                    bandwidth = Int(numStr) ?? 0
                }
                if i + 1 < lines.count {
                    let variantURL = lines[i + 1].trimmingCharacters(in: .whitespaces)
                    if !variantURL.isEmpty && !variantURL.hasPrefix("#") {
                        var resolvedURL: String
                        if variantURL.hasPrefix("http") {
                            resolvedURL = variantURL
                        } else {
                            // 相对路径转绝对路径
                            let baseURL = url.deletingLastPathComponent()
                            resolvedURL = baseURL.appendingPathComponent(variantURL).absoluteString
                        }
                        variants.append((bandwidth: bandwidth, url: resolvedURL))
                    }
                }
            }
        }

        guard !variants.isEmpty else { return nil }

        // 选最低码率，优先保证流畅（移动网络/跨境场景）
        variants.sort { $0.bandwidth < $1.bandwidth }
        let selected = variants[0]

        print("ℹ️ HLS: \(variants.count) variants, selected bandwidth=\(selected.bandwidth), url=\(selected.url)")
        return selected.url
    }

    /// 配置音频重采样上下文
    /// 将音频流的原始格式（可能是 float/planar/各种采样率）统一转换为 S16/44100/stereo
    func setupSwrContext(_ actx: UnsafeMutablePointer<AVCodecContext>) {
        var outChLayout = AVChannelLayout()
        av_channel_layout_default(&outChLayout, Int32(kAudioChannels))
        var inChLayout = actx.pointee.ch_layout
        var swr: OpaquePointer?
        swr_alloc_set_opts2(&swr, &outChLayout, AV_SAMPLE_FMT_S16, Int32(kAudioSampleRate),
                            &inChLayout, actx.pointee.sample_fmt, actx.pointee.sample_rate, 0, nil)
        if let swr = swr, swr_init(swr) >= 0 { swrCtx = swr }
    }

    /// Demux 线程主循环：持续从输入流读取 packet，按 stream_index 分发到对应队列
    /// av_read_frame 是阻塞调用，HLS 场景下会等待 TS 分片下载完成
    ///
    /// 错误处理：
    /// - 只有 EOF 或主动停止才结束循环并 markFinished
    /// - 读包失败先退避重试，连续失败 3 次后重连（重新打开输入并 seek 回上次位置）
    func demuxLoop() {
        var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        guard let pkt = packet else { return }
        var retryCount = 0
        var reconnectAttempts = 0
        var pendingLandingLogSerial = 0   // seek 后等待记录第一个视频包的落点

        while isPlaying {
            waitIfPaused()

            // 处理进度条拖动产生的 seek 请求（必须在读包之前执行）
            if let appliedSerial = applyPendingSeekIfNeeded() {
                pendingLandingLogSerial = appliedSerial
            }

            // 上一次重连失败：退避后继续尝试重连
            guard let fmt = formatCtx else {
                if reconnectAttempts >= maxReconnectAttempts {
                    print("❌ 重连次数达到上限，结束播放")
                    break
                }
                vtlog("demux", "formatCtx nil, reconnect attempt \(reconnectAttempts + 1)")
                if !demuxBackoff(attempt: retryCount + 1) { break }
                retryCount += 1
                reconnectAttempts += 1
                _ = reconnectInput()
                continue
            }

            demuxStateCode = 1
            let ret = av_read_frame(fmt, pkt)
            if ret >= 0 {
                retryCount = 0
                reconnectAttempts = 0   // 成功读到包即重置重连计数
                demuxPacketCount += 1
                if pkt.pointee.stream_index == videoStreamIndex {
                    if pendingLandingLogSerial != 0 {
                        let pts = pkt.pointee.pts
                        let tb = videoStream?.pointee.time_base
                        let sec = (pts == Int64(bitPattern: 0x8000000000000000) || tb == nil)
                            ? -1 : Double(pts) * av_q2d(tb!)
                        vtlog("seek", "#\(pendingLandingLogSerial) first video packet: pts=\(String(format: "%.3f", sec))s key=\((pkt.pointee.flags & 0x0001) != 0)")
                        pendingLandingLogSerial = 0
                    }
                    videoPacketQueue.enqueue(pkt)
                } else if pkt.pointee.stream_index == audioStreamIndex {
                    audioPacketQueue.enqueue(pkt)
                }
                av_packet_unref(pkt)
                continue
            }

            // 正常播放结束
            if ret == ffmpegEOFError {
                vtlog("demux", "EOF after \(demuxPacketCount) packets")
                break
            }

            // 读包失败（分片下载失败 / 网络超时等）：不直接退出，先重试再重连
            vtlog("demux", "read error \(ret), retry=\(retryCount + 1), packets=\(demuxPacketCount)")
            if !isPlaying { break }
            if retryCount + 1 >= 3 {
                retryCount = 0
                if reconnectAttempts >= maxReconnectAttempts {
                    print("❌ 重连次数达到上限，结束播放")
                    break
                }
                reconnectAttempts += 1
                vtlog("demux", "reconnecting (\(reconnectAttempts)/\(maxReconnectAttempts))")
                if !reconnectInput() {
                    if !demuxBackoff(attempt: 1) { break }
                }
            } else {
                retryCount += 1
                demuxStateCode = 2
                if !demuxBackoff(attempt: retryCount) { break }
            }
        }

        demuxStateCode = 0
        // 只有 EOF / 主动停止才通知消费者队列已结束
        videoPacketQueue.markFinished()
        audioPacketQueue.markFinished()
        av_packet_free(&packet)
    }

    /// demux 失败退避等待（0.5s 起步、翻倍、最多 4s），期间响应停止
    /// 返回 false 表示已停止，调用方应退出循环
    func demuxBackoff(attempt: Int) -> Bool {
        let seconds = min(0.5 * pow(2.0, Double(max(attempt - 1, 0))), 4.0)
        vtlog("demux", "backoff \(String(format: "%.1f", seconds))s")
        let deadline = CFAbsoluteTimeGetCurrent() + seconds
        while isPlaying && CFAbsoluteTimeGetCurrent() < deadline {
            usleep(50_000) // 50ms
        }
        return isPlaying
    }

    /// 重连：重新打开输入并 seek 回上次播放位置
    /// 若流参数不变则复用解码器（由解码线程自行 flush）；参数变化时由解码线程重建
    ///
    /// 注意：旧 formatCtx 不立即释放，因为解码线程可能正持有它的 stream 指针
    /// （读取 time_base），统一延迟到 stopPlay 再释放，避免 use-after-free
    func reconnectInput() -> Bool {
        guard let playURL = resolvedURLString else { return false }

        // 记录重连前的播放位置（0 起点秒数）
        var resumeSec = lastVideoPTSSec >= 0 ? lastVideoPTSSec - mediaStartSec : 0
        if lastVideoPTSSec < 0 {
            audioClockLock.lock()
            resumeSec = audioPTSSec - mediaStartSec
            audioClockLock.unlock()
        }
        if resumeSec < 0 { resumeSec = 0 }
        if durationSec > 0 { resumeSec = min(resumeSec, max(durationSec - 0.5, 0)) }

        // 新建上下文，打开成功后再替换，失败时保留旧上下文继续重试
        var newCtx: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        guard let fmt = newCtx else { return false }
        // 同样安装中断回调，停止时能打断重连的 open / find_stream_info
        installInterruptCallback(fmt)
        fmt.pointee.probesize = 512_000
        fmt.pointee.max_analyze_duration = 2_000_000

        var opts: OpaquePointer?
        av_dict_set(&opts, "timeout", "10000000", 0)
        av_dict_set(&opts, "rw_timeout", "10000000", 0)
        let openRet = avformat_open_input(&newCtx, playURL, nil, &opts)
        av_dict_free(&opts)
        guard openRet >= 0, let newFmt = newCtx,
              avformat_find_stream_info(newFmt, nil) >= 0 else {
            print("❌ reconnect: open input failed")
            avformat_close_input(&newCtx)   // open 失败时 newCtx 已被置空，close 对 nil 安全
            return false
        }

        // 重新定位音视频流（是否重建解码器由参数比较决定）
        var newVideoStream: UnsafeMutablePointer<AVStream>?
        var newAudioStream: UnsafeMutablePointer<AVStream>?
        var newVideoIndex: Int32 = -1
        var newAudioIndex: Int32 = -1
        for i in 0..<newFmt.pointee.nb_streams {
            let stream = newFmt.pointee.streams[Int(i)]!
            let type = stream.pointee.codecpar.pointee.codec_type
            if type == AVMEDIA_TYPE_VIDEO && newVideoIndex < 0 {
                newVideoIndex = Int32(i); newVideoStream = stream
            } else if type == AVMEDIA_TYPE_AUDIO && newAudioIndex < 0 {
                newAudioIndex = Int32(i); newAudioStream = stream
            }
        }
        guard newVideoStream != nil else {
            avformat_close_input(&newCtx)
            print("❌ reconnect: no video stream")
            return false
        }

        // 校验新旧流参数：HLS 切档时分辨率 / 编码 / 采样率可能变化，变化则必须重建解码器
        let videoChanged = codecParametersDiffer(old: videoStream?.pointee.codecpar,
                                                 new: newVideoStream?.pointee.codecpar)
        let audioChanged = newAudioStream.map {
            codecParametersDiffer(old: audioStream?.pointee.codecpar, new: $0.pointee.codecpar)
        } ?? false

        // 跳回上次播放位置（0 起点，FFmpeg 内部会处理 start_time）
        let seekRet = av_seek_frame(newFmt, -1, Int64(resumeSec * Double(AV_TIME_BASE)), AVSEEK_FLAG_BACKWARD)
        if seekRet < 0 { print("⚠️ reconnect seek failed: \(seekRet)") }

        // 切换流信息与新的 formatCtx
        videoStreamIndex = newVideoIndex
        audioStreamIndex = newAudioIndex
        videoStream = newVideoStream
        audioStream = newAudioStream
        if let old = formatCtx { retiredFormatContexts.append(old) }
        formatCtx = newFmt

        // 丢弃旧数据并重置同步基准
        videoPacketQueue.flush()
        audioPacketQueue.flush()
        audioDataLock.lock()
        audioPCMData.removeAll()
        audioDataLock.unlock()

        lastVideoPTSSec = mediaStartSec + resumeSec
        firstVideoPTSSec = -1
        playbackStartTime = CFAbsoluteTimeGetCurrent()
        audioClockLock.lock()
        audioPTSSec = mediaStartSec + resumeSec
        audioPTSWallTime = CFAbsoluteTimeGetCurrent()
        audioClockReady = false   // 重连是不连续点，需要重新建立时钟基准
        audioClockLock.unlock()

        // 通知解码线程：参数变化则重建解码器，否则只 flush 解码器缓冲
        decodeFlushLock.lock()
        videoNeedsRebuild = videoChanged
        videoNeedsFlush = !videoChanged
        audioNeedsRebuild = audioChanged
        audioNeedsFlush = !audioChanged
        decodeFlushLock.unlock()
        vtlog("reconnect", "flags set: videoChanged=\(videoChanged) audioChanged=\(audioChanged) videoNeedsFlush=\(!videoChanged) audioNeedsFlush=\(!audioChanged)")

        print("🔁 reconnected, resume=\(resumeSec)s, rebuild video=\(videoChanged) audio=\(audioChanged)")
        return true
    }

    /// 比较两路流的解码参数，判断解码器是否必须重建
    func codecParametersDiffer(old: UnsafeMutablePointer<AVCodecParameters>?,
                               new: UnsafeMutablePointer<AVCodecParameters>?) -> Bool {
        switch (old, new) {
        case (nil, nil):
            return false
        case let (o?, n?):
            if o.pointee.codec_id != n.pointee.codec_id { return true }
            if o.pointee.codec_type != n.pointee.codec_type { return true }
            if o.pointee.width != n.pointee.width || o.pointee.height != n.pointee.height { return true }
            if o.pointee.sample_rate != n.pointee.sample_rate { return true }
            if o.pointee.ch_layout.nb_channels != n.pointee.ch_layout.nb_channels { return true }
            if o.pointee.extradata_size != n.pointee.extradata_size { return true }
            if o.pointee.extradata_size > 0 {
                guard let oe = o.pointee.extradata, let ne = n.pointee.extradata else { return true }
                if memcmp(oe, ne, Int(o.pointee.extradata_size)) != 0 { return true }
            }
            return false
        default:
            return true
        }
    }

    /// 视频解码线程：取走“重建解码器”标记
    func takeVideoRebuild() -> Bool {
        decodeFlushLock.lock()
        let flag = videoNeedsRebuild
        videoNeedsRebuild = false
        decodeFlushLock.unlock()
        if flag { vtlog("flush", "video decode thread consumed rebuild flag") }
        return flag
    }

    /// 音频解码线程：取走“重建解码器”标记
    func takeAudioRebuild() -> Bool {
        decodeFlushLock.lock()
        let flag = audioNeedsRebuild
        audioNeedsRebuild = false
        decodeFlushLock.unlock()
        if flag { vtlog("flush", "audio decode thread consumed rebuild flag") }
        return flag
    }

    /// 视频解码线程：取走 flush 标记
    func takeVideoFlush() -> Bool {
        decodeFlushLock.lock()
        let flag = videoNeedsFlush
        videoNeedsFlush = false
        decodeFlushLock.unlock()
        if flag { vtlog("flush", "video decode thread consumed flush flag") }
        return flag
    }

    /// 音频解码线程：取走 flush 标记
    func takeAudioFlush() -> Bool {
        decodeFlushLock.lock()
        let flag = audioNeedsFlush
        audioNeedsFlush = false
        decodeFlushLock.unlock()
        if flag { vtlog("flush", "audio decode thread consumed flush flag") }
        return flag
    }

    /// 视频 flush / 重建是否尚未被解码线程消费
    /// seek 或重连后，解码线程手里可能还握着 seek 前的旧 packet；
    /// 在 flush 被消费前解出的帧必须丢弃，否则旧 PTS 画面会送进 displayLayer 让时间线错乱
    func videoFlushPending() -> Bool {
        decodeFlushLock.lock()
        defer { decodeFlushLock.unlock() }
        return videoNeedsFlush || videoNeedsRebuild
    }

    /// 音频 flush / 重建是否尚未被解码线程消费（用于丢弃旧 packet 解出的 PCM）
    func audioFlushPending() -> Bool {
        decodeFlushLock.lock()
        defer { decodeFlushLock.unlock() }
        return audioNeedsFlush || audioNeedsRebuild
    }

    /// 预缓冲：开始播放前先读取一批 packet 到队列
    /// 避免开播就断流导致卡顿，类似浏览器的 "buffering..." 阶段
    func prebuffer() {
        var packet: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        guard let pkt = packet else { return }
        let targetPackets = 120  // 目标缓冲约 4 秒的视频数据
        var count = 0
        while isPlaying && count < targetPackets && av_read_frame(formatCtx, pkt) >= 0 {
            if pkt.pointee.stream_index == videoStreamIndex {
                videoPacketQueue.enqueue(pkt)
                count += 1
            } else if pkt.pointee.stream_index == audioStreamIndex {
                audioPacketQueue.enqueue(pkt)
            }
            av_packet_unref(pkt)
        }
        av_packet_free(&packet)
        print("ℹ️ prebuffered \(count) video packets, vQ=\(videoPacketQueue.count) aQ=\(audioPacketQueue.count)")
    }
}

// MARK: - 视频解码线程
private extension FFmpegVTPlayerViewController {

    /// 视频解码主循环
    /// 职责：从 videoPacketQueue 取包 → 解码 → 音视频同步 → 送显
    ///
    /// 缓冲状态机：
    /// - 正常播放 → 队列不足 1 秒（bufferLowPackets）→ 进入缓冲（暂停视频，等数据）
    /// - 缓冲中 → 队列攒到 3 秒（bufferHighPackets）→ 恢复播放
    ///
    /// 同步策略：
    /// - 有音频时钟：delay = vPTS - audioClock
    ///   - delay > 3ms 且 < 500ms → usleep 等待
    ///   - delay >= 500ms → 音频断流，不等待直接送显
    ///   - delay < -50ms → 视频落后，丢帧追赶
    /// - 无音频时钟：用墙钟 fallback
    func videoDecodeLoop() {
        var frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        guard let frm = frame else { return }
        var lastClockResetLog: CFAbsoluteTime = 0
        var behindDropStreak = 0

        while true {
            waitIfPaused()
            guard let dequeuedPkt = videoPacketQueue.dequeue() else { break }
            var pkt: UnsafeMutablePointer<AVPacket>? = dequeuedPkt
            guard let vStream = videoStream else {
                av_packet_free(&pkt)
                continue
            }
            // 重连后解码器状态失效：参数变化则在本线程重建（避免跨线程操作解码器），否则只 flush
            if takeVideoRebuild() {
                guard setupVideoDecoder(vStream) else {
                    print("❌ video decoder rebuild failed, dropping packet")
                    av_packet_free(&pkt)
                    continue
                }
            } else if takeVideoFlush() {
                if let ctx = codecCtx { avcodec_flush_buffers(ctx) }
            }
            guard let ctx = codecCtx else {
                av_packet_free(&pkt)
                continue
            }
            let videoSendRet = avcodec_send_packet(ctx, pkt)
            if videoSendRet < 0 {
                vtlog("video", "send_packet failed: \(videoSendRet)")
            }
            while avcodec_receive_frame(ctx, frm) == 0 {
                // ---- 帧 PTS（日志与同步共用）----
                let pts = frm.pointee.best_effort_timestamp
                let timeBase = vStream.pointee.time_base
                let ptsSec = (pts == Int64(bitPattern: 0x8000000000000000)) ? 0 : Double(pts) * av_q2d(timeBase)

                // seek/重连的 flush 还没被消费：这一帧可能来自 seek 前的旧 packet，
                // 直接丢弃（尤其 backward seek，旧 PTS 会让 displayLayer 时间线错乱）
                if videoFlushPending() {
                    vtlog("video", "drop pts=\(String(format: "%.3f", ptsSec))s reason=flushPending")
                    continue
                }

                // ---- 获取 CVPixelBuffer ----
                var pixelBuffer: CVPixelBuffer?

                if frm.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
                    // 硬解路径：VideoToolbox 解码后直接输出 CVPixelBuffer（在 data.3 中）
                    guard let ptr = frm.pointee.data.3 else {
                        vtlog("video", "drop pts=\(String(format: "%.3f", ptsSec))s reason=noPixelBuffer")
                        continue
                    }
                    pixelBuffer = Unmanaged<CVPixelBuffer>.fromOpaque(ptr).takeUnretainedValue()
                } else {
                    // 软解路径：YUV 数据通过 sws_scale 转 NV12，再拷贝到 CVPixelBuffer
                    pixelBuffer = softDecodeToPixelBuffer(frame: frm, codecCtx: ctx)
                }
                guard let pb = pixelBuffer else {
                    vtlog("video", "drop pts=\(String(format: "%.3f", ptsSec))s reason=softDecodeNil")
                    continue
                }

                let presentationTime = CMTime(seconds: ptsSec, preferredTimescale: 600)
                lastVideoPTSSec = ptsSec  // 无音频时钟时进度条按视频 PTS 显示

                // ---- 缓冲状态机（阈值按秒换算成包数，条件变量等待，不再 10ms 轮询） ----
                let vqCount = videoPacketQueue.count
                if isPlaying && !isBuffering && vqCount < bufferLowPackets {
                    // 数据不足 1 秒：进入缓冲，音画同停
                    isBuffering = true
                    vtlog("buffer", "enter: vq=\(vqCount) < low=\(bufferLowPackets)")
                    setAudioBuffering(true)
                    // 音频时钟由 AudioQueue 持续推进，不能中途 rebase，否则恢复后会大量丢帧；
                    // 这里只重置无音频流时的墙钟 fallback 基准
                    firstVideoPTSSec = -1
                }
                if isBuffering {
                    // 等待队列积累到 3 秒左右的数据（队列结束会立即返回，由下次 dequeue 退出）
                    let reached = videoPacketQueue.waitUntilCount(atLeast: bufferHighPackets)
                    // 恢复播放：重置墙钟 fallback 基准并恢复音频
                    isBuffering = false
                    firstVideoPTSSec = ptsSec
                    playbackStartTime = CFAbsoluteTimeGetCurrent()
                    vtlog("buffer", "exit: reached=\(reached) vq=\(videoPacketQueue.count) high=\(bufferHighPackets)")
                    setAudioBuffering(false)

                    // 等待期间可能发生 seek / 重连：这一帧已经过期，重新检查 flush 标记
                    // （日志中 seek 前解出的 17.9s 旧帧就是在这里被送显，把音频时钟带偏了 242 秒）
                    if videoFlushPending() {
                        vtlog("video", "drop pts=\(String(format: "%.3f", ptsSec))s reason=flushPending(after buffer wait)")
                        continue
                    }
                }

                // ---- 音视频同步 ----
                if audioClockReady {
                    var delay = ptsSec - getAudioClockSec()

                    if delay > 0.003 {
                        // 视频超前音频：分片等待并实时重读音频时钟。
                        // 不能因为“超前超过 0.5s 就立即送显”（旧逻辑）：seek 后视频队列里
                        // 有 2~3 秒已解码帧，会以几十倍速冲进 displayLayer，
                        // 大部分帧被 notReady 丢掉，看起来就是画面停住、时间还在走
                        while delay > 0.003 && isPlaying {
                            waitIfPaused()
                            usleep(UInt32(min(delay, 0.05) * 1_000_000))
                            delay = ptsSec - getAudioClockSec()
                            if !audioClockReady { break }
                        }
                    } else if delay < -0.05 {
                        if delay < -1.0 {
                            // 时钟基准异常（seek/重连不连续点、或旧音频帧污染了时钟）：
                            // 重建音频主时钟并改用墙钟同步，避免所有帧都命中丢帧分支导致画面永久停住
                            audioClockLock.lock()
                            audioClockReady = false
                            audioPTSWallTime = CFAbsoluteTimeGetCurrent()
                            audioClockLock.unlock()
                            firstVideoPTSSec = ptsSec
                            playbackStartTime = CFAbsoluteTimeGetCurrent()
                            let now = CFAbsoluteTimeGetCurrent()
                            if now - lastClockResetLog > 1.0 {
                                lastClockResetLog = now
                                vtlog("sync", "video behind \(String(format: "%.3f", delay))s, reset audio clock")
                            }
                        } else {
                            // 视频落后音频超过 50ms：丢帧追赶（限频打日志，避免刷屏）
                            behindDropStreak += 1
                            if behindDropStreak <= 5 || behindDropStreak % 50 == 0 {
                                vtlog("video", "drop pts=\(String(format: "%.3f", ptsSec))s reason=behind delay=\(String(format: "%.3f", delay))s streak=\(behindDropStreak)")
                            }
                            continue
                        }
                    }
                    // delay ≥ 0.5 也走上面的分片等待，不再直接送显
                } else {
                    // 音频时钟未就绪（无音频流或缓冲恢复后）：用墙钟同步
                    if firstVideoPTSSec < 0 {
                        firstVideoPTSSec = ptsSec
                        playbackStartTime = CFAbsoluteTimeGetCurrent()
                    }
                    var delay = (ptsSec - firstVideoPTSSec) - (CFAbsoluteTimeGetCurrent() - playbackStartTime)
                    if delay > 2.0 {
                        // 基准过旧（暂停 / seek 不连续点）：重新锚定，避免一次性冲帧
                        firstVideoPTSSec = ptsSec
                        playbackStartTime = CFAbsoluteTimeGetCurrent()
                        delay = 0
                    }
                    while delay > 0.003 && isPlaying {
                        waitIfPaused()
                        usleep(UInt32(min(delay, 0.05) * 1_000_000))
                        delay = (ptsSec - firstVideoPTSSec) - (CFAbsoluteTimeGetCurrent() - playbackStartTime)
                    }
                }
                behindDropStreak = 0

                // ---- 送显 ----
                vtlog("video", "display pts=\(String(format: "%.3f", ptsSec))s clockReady=\(audioClockReady) aq=\(audioQueue != nil)")
                enqueueSampleBuffer(pixelBuffer: pb, presentationTime: presentationTime)

                // 暂停状态下 seek：送出预览帧后重新进入暂停
                pauseLock.lock()
                let wasPreview = seekPreviewPending
                seekPreviewPending = false
                pauseLock.unlock()
                if wasPreview { vtlog("seek", "preview frame sent, video thread returns to paused") }
            }
            av_packet_free(&pkt)
        }
        av_frame_free(&frame)
    }

    /// 将 CVPixelBuffer 包装成 CMSampleBuffer 并送入 displayLayer 渲染
    func enqueueSampleBuffer(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        var formatDesc: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &formatDesc)
        guard let desc = formatDesc else { return }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: presentationTime,
                                        decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: desc,
            sampleTiming: &timing, sampleBufferOut: &sampleBuffer)

        if let sb = sampleBuffer {
            let ptsText = String(format: "%.3f", presentationTime.seconds)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if #available(iOS 18.0, *) {
                    let renderer = self.displayLayer.sampleBufferRenderer
                    // 进入 failed / 需要 flush 后 isReadyForMoreMediaData 会一直为 false，
                    // 不主动 flush 画面就会永久停住（音频仍在播）
                    if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                        vtlog("render", "status=failed/requiresFlush at pts=\(ptsText)s, flush")
                        renderer.flush(removingDisplayedImage: false) { }
                    }
                    if renderer.isReadyForMoreMediaData {
                        renderer.enqueue(sb)
                    } else {
                        vtlog("render", "drop pts=\(ptsText)s reason=notReady status=\(renderer.status.rawValue)")
                    }
                } else {
                    if self.displayLayer.status == .failed || self.displayLayer.requiresFlushToResumeDecoding {
                        vtlog("render", "status=failed/requiresFlush at pts=\(ptsText)s, flush")
                        self.displayLayer.flush()
                    }
                    if self.displayLayer.isReadyForMoreMediaData {
                        self.displayLayer.enqueue(sb)
                    } else {
                        vtlog("render", "drop pts=\(ptsText)s reason=notReady status=\(self.displayLayer.status.rawValue)")
                    }
                }
            }
        }
    }

    /// 软解 fallback：将 FFmpeg 解码的 YUV 帧转换为 CVPixelBuffer
    /// 流程：sws_scale(YUV→NV12) → CVPixelBufferCreate → memcpy 拷贝 Y/UV 平面
    func softDecodeToPixelBuffer(frame: UnsafeMutablePointer<AVFrame>,
                                  codecCtx: UnsafeMutablePointer<AVCodecContext>) -> CVPixelBuffer? {
        let w = Int(codecCtx.pointee.width), h = Int(codecCtx.pointee.height)

        // 懒初始化 SwsContext（整个播放过程只创建一次）
        if swsCtx == nil {
            swsCtx = sws_getContext(Int32(w), Int32(h), codecCtx.pointee.pix_fmt,
                                    Int32(w), Int32(h), AV_PIX_FMT_NV12, SWS_BILINEAR, nil, nil, nil)
        }
        guard let sws = swsCtx else { return nil }

        // 分配 NV12 输出 buffer（Y 平面 + UV 交错平面）
        let bufY = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h)
        let bufUV = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h / 2)
        defer { bufY.deallocate(); bufUV.deallocate() }

        let dstData: [UnsafeMutablePointer<UInt8>?] = [bufY, bufUV, nil, nil]
        let dstLine: [Int32] = [Int32(w), Int32(w), 0, 0]

        // FFmpeg frame 的 data 是 tuple，需要转成数组
        let srcData: [UnsafePointer<UInt8>?] = [
            frame.pointee.data.0.map { UnsafePointer($0) },
            frame.pointee.data.1.map { UnsafePointer($0) },
            frame.pointee.data.2.map { UnsafePointer($0) },
            frame.pointee.data.3.map { UnsafePointer($0) }
        ]
        let srcLine: [Int32] = [frame.pointee.linesize.0, frame.pointee.linesize.1,
                                 frame.pointee.linesize.2, frame.pointee.linesize.3]
        sws_scale(sws, srcData, srcLine, 0, Int32(h), dstData, dstLine)

        // 创建 CVPixelBuffer 并拷贝 NV12 数据
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, attrs as CFDictionary, &pb)
        guard let pixelBuffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let yDest = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
           let uvDest = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
            memcpy(yDest, bufY, w * h)
            memcpy(uvDest, bufUV, w * h / 2)
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        return pixelBuffer
    }
}

// MARK: - 音频解码线程
private extension FFmpegVTPlayerViewController {

    /// 音频解码主循环
    /// 职责：从 audioPacketQueue 取包 → 解码 → SwrContext 重采样 → 写入 PCM 缓冲区
    ///
    /// 音频时钟初始化：
    /// - 只在第一帧设置 audioPTSSec 基准值（用帧的 PTS）
    /// - 之后完全由 fillAudioBuffer 的消费速率推进时钟
    /// - 不能每帧都重置，否则解码速度快于播放速度时时钟会跳变
    func audioDecodeLoop() {
        var frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        guard let frm = frame else { return }
        while true {
            waitIfPaused()
            guard let dequeuedPkt = audioPacketQueue.dequeue() else { break }
            var pkt: UnsafeMutablePointer<AVPacket>? = dequeuedPkt
            guard let aStream = audioStream else {
                av_packet_free(&pkt)
                continue
            }
            // 重连后解码器状态失效：参数变化则在本线程重建，否则只 flush
            if takeAudioRebuild() {
                guard setupAudioDecoder(aStream) else {
                    print("❌ audio decoder rebuild failed, dropping packet")
                    av_packet_free(&pkt)
                    continue
                }
            } else if takeAudioFlush() {
                if let ctx = audioCodecCtx { avcodec_flush_buffers(ctx) }
            }
            guard let ctx = audioCodecCtx, let swr = swrCtx else {
                av_packet_free(&pkt)
                continue
            }
            let audioSendRet = avcodec_send_packet(ctx, pkt)
            if audioSendRet < 0 {
                vtlog("audio", "send_packet failed: \(audioSendRet)")
            }
            while avcodec_receive_frame(ctx, frm) == 0 {
                // seek/重连的 flush 还没被消费：这一帧可能来自旧 packet，
                // 既不能用来建立音频时钟，也不能写进 PCM 播放
                if audioFlushPending() {
                    let flushPts = frm.pointee.best_effort_timestamp
                    let flushSec = flushPts == Int64(bitPattern: 0x8000000000000000) ? -1 : Double(flushPts) * av_q2d(aStream.pointee.time_base)
                    vtlog("audio", "drop frame pts=\(String(format: "%.3f", flushSec))s reason=flushPending")
                    continue
                }

                // 只在第一帧（audioClockReady == false）时设置时钟基准
                // 之后由 AudioQueue 回调的 fillAudioBuffer 按消费速率推进
                if !audioClockReady {
                    let pts = frm.pointee.best_effort_timestamp
                    let timeBase = aStream.pointee.time_base
                    if pts != Int64(bitPattern: 0x8000000000000000) {
                        let frameSec = Double(pts) * av_q2d(timeBase)
                        // 解码线程领先于实际播放：扣掉 PCM 缓冲区里尚未播完的时长。
                        // 否则缓冲/暂停后重建的时钟会比实际听到的位置超前（日志里 seek 后
                        // 时钟建到 261.5s，而实际播到 260.1s，导致视频大量丢帧）
                        audioDataLock.lock()
                        let backlog = Double(audioPCMData.count) / (Double(kAudioChannels) * 2.0) / kAudioSampleRate
                        audioDataLock.unlock()
                        let anchor = frameSec - backlog
                        audioClockLock.lock()
                        audioPTSSec = anchor
                        audioPTSWallTime = CFAbsoluteTimeGetCurrent()
                        audioClockReady = true
                        audioClockLock.unlock()
                        vtlog("audio", "clock established at \(String(format: "%.3f", anchor))s (frame=\(String(format: "%.3f", frameSec))s, backlog=\(String(format: "%.3f", backlog))s)")
                    }
                }

                // 计算重采样后的输出采样数
                let outSamples = swr_get_out_samples(swr, frm.pointee.nb_samples)
                guard outSamples > 0 else { continue }

                // 分配输出 buffer：S16 stereo = 2 channels × 2 bytes per sample
                let outBufSize = Int(outSamples) * Int(kAudioChannels) * 2
                let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: outBufSize)
                defer { outBuf.deallocate() }

                // swr_convert：将解码后的音频帧重采样为 S16/44100/stereo
                // 输入指针类型转换：extended_data 是 UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>
                // swr_convert 需要 UnsafeMutablePointer<UnsafePointer<UInt8>?>，通过 assumingMemoryBound 转换
                var outPtr: UnsafeMutablePointer<UInt8>? = outBuf
                let inPtr = UnsafeMutableRawPointer(frm.pointee.extended_data)!
                    .assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
                let converted = withUnsafeMutablePointer(to: &outPtr) { pp in
                    swr_convert(swr, pp, outSamples, inPtr, frm.pointee.nb_samples)
                }
                if converted > 0 {
                    let bytes = Int(converted) * Int(kAudioChannels) * 2
                    // 写入 PCM 缓冲区，带背压控制（超过 256KB 会阻塞等待）
                    enqueueAudioPCM(Data(bytes: outBuf, count: bytes))
                }
            }
            av_packet_free(&pkt)
        }
        av_frame_free(&frame)
    }
}
