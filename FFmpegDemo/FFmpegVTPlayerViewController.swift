import UIKit
import AVFoundation
import VideoToolbox
import AudioToolbox

/// FFmpeg 的 AVERROR_EOF 是 C 宏（FFERRTAG('E','O','F',' ')），Swift 中不可见，这里给出等价值
private let ffmpegEOFError: Int32 = -541_478_725

/// Packet 队列容量上限：约 300 个包（30fps 约 10 秒），队列满时 demux 线程阻塞背压
private let kMaxPacketQueueSize = 300
private let kAudioChannels = 2
private let kAudioSampleRate = 44100.0

/// 由 Playback.condition 保护。入队时接管 packet，出队时交给解码器释放。
private final class PacketRing {
    typealias Packet = UnsafeMutablePointer<AVPacket>
    private var slots = [Packet?](repeating: nil, count: kMaxPacketQueueSize)
    private var durations = [Double](repeating: 0, count: kMaxPacketQueueSize)
    private var head = 0
    private(set) var count = 0
    private(set) var seconds = 0.0
    private(set) var bytes = 0
    var isEmpty: Bool { count == 0 }
    var full: Bool { count == slots.count || bytes >= 32 * 1024 * 1024 || seconds >= 10 }

    func append(_ packet: Packet, duration: Double) {
        precondition(count < slots.count)
        let index = (head + count) % slots.count
        slots[index] = packet
        durations[index] = duration
        seconds += duration
        bytes += Int(packet.pointee.size)
        count += 1
    }

    func pop() -> Packet? {
        guard let packet = slots[head] else { return nil }
        slots[head] = nil
        count -= 1
        seconds = count == 0 ? 0 : max(0, seconds - durations[head])
        bytes -= Int(packet.pointee.size)
        head = (head + 1) % slots.count
        return packet
    }

    deinit {
        for i in slots.indices where slots[i] != nil { av_packet_free(&slots[i]) }
    }
}

/// 立体声 S16。按连续时间段记录 PTS，避免把时间戳跳变两侧的 PCM 放进同一输出块。
private final class PCMBuffer {
    private let capacity: Int
    private let storage: UnsafeMutablePointer<UInt8>

    init(capacity: Int = 256 * 1024) {
        precondition(capacity > 0 && capacity % 4 == 0)
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
    }

    private var head = 0
    private var spans: [(pts: Double, bytes: Int)] = []
    private(set) var count = 0
    var remaining: Int { capacity - count }
    var isEmpty: Bool { count == 0 }

    func append(_ source: UnsafePointer<UInt8>, bytes: Int, pts: Double) {
        precondition(bytes > 0 && bytes <= remaining && bytes % 4 == 0)
        let tail = (head + count) % capacity
        let first = min(bytes, capacity - tail)
        storage.advanced(by: tail).update(from: source, count: first)
        if bytes > first { storage.update(from: source.advanced(by: first), count: bytes - first) }
        if let last = spans.last, abs(last.pts + Double(last.bytes / 4) / kAudioSampleRate - pts) < 0.0001 {
            spans[spans.count - 1].bytes += bytes
        } else {
            spans.append((pts, bytes))
        }
        count += bytes
    }

    func read(into destination: UnsafeMutablePointer<UInt8>, limit: Int) -> (Int, Double)? {
        guard let span = spans.first else { return nil }
        let bytes = min(limit, span.bytes)
        let first = min(bytes, capacity - head)
        destination.update(from: storage.advanced(by: head), count: first)
        if bytes > first { destination.advanced(by: first).update(from: storage, count: bytes - first) }
        head = (head + bytes) % capacity
        count -= bytes
        if bytes == span.bytes { spans.removeFirst() }
        else {
            spans[0].bytes -= bytes
            spans[0].pts += Double(bytes / 4) / kAudioSampleRate
        }
        return (bytes, span.pts)
    }

    deinit { storage.deallocate() }
}

/// 每次成功跳转或重连都创建独立的时间线。包、解码线程、音频输出和主线程送显
/// 共用同一个对象标识。旧时间线退出前，demux 不会释放流或重用解码器。
private final class Playback {
    let condition = NSCondition()
    let decoders = DispatchGroup()
    let target: Double?
    let start: Double
    var cancelled = false
    var seeking = false
    var paused = false
    var preview = false
    var eof = false
    var readFailed = false
    var buffering = true
    var videoEnded = false
    var audioEnded = false
    var audioDecoded = false
    var pendingFrames = 0
    var videoPTS: Double?
    var wakeAudio: (() -> Void)?
    let videoPackets = PacketRing()
    let audioPackets = PacketRing()
    let pcm = PCMBuffer()
    private var didStart = false

    // 首播、跳转和再次缓冲使用不同的时间水位。任一队列触顶必须放行消费者。
    func updateBuffering() {
        guard buffering else { return }
        let goal = didStart ? 1.5 : (target == nil ? 0.5 : 0.3)
        if videoPackets.full || audioPackets.full || (preview && !videoPackets.isEmpty) ||
            max(videoPackets.seconds, audioPackets.seconds) >= goal {
            didStart = true
            buffering = false
            wakeAudio?()
        }
    }

    var audioPosition: Double?
    var pauseVersion = 0
    var audioUpdatedAt = 0.0

    // 在 condition 锁内调用。音轨结束或断流时，进度跟随已送显的视频帧。
    var position: Double {
        if let audioPosition, !audioEnded, ProcessInfo.processInfo.systemUptime - audioUpdatedAt < 0.35 {
            return audioPosition
        }
        return videoPTS ?? audioPosition ?? target ?? start
    }

    init(start: Double, target: Double?) {
        self.start = start
        self.target = target
    }

    func locked<T>(_ body: () -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }

    func cancel() {
        locked {
            cancelled = true
            condition.broadcast()
        }
    }

    func next(video: Bool) -> UnsafeMutablePointer<AVPacket>? {
        locked {
            while !cancelled {
                if !seeking && !buffering && (!paused || preview) {
                    if video ? !videoPackets.isEmpty : !audioPackets.isEmpty {
                        defer { condition.broadcast() }
                        return (video ? videoPackets : audioPackets).pop()
                    }
                    if eof { return nil }
                    // 视频饥饿时暂停音频，任一队列达到水位或 EOF 都能解除缓冲。
                    if video && !preview && !audioPackets.full && audioPackets.seconds < 1.5 {
                        buffering = true
                        pauseVersion += 1
                    }
                }
                condition.wait()
            }
            return nil
        }
    }

    func appendPCM(_ data: UnsafePointer<UInt8>, bytes: Int, pts: Double) {
        locked {
            var offset = 0
            while offset < bytes && !cancelled && !audioEnded {
                if pcm.remaining == 0 { condition.wait(); continue }
                let size = min(bytes - offset, pcm.remaining)
                pcm.append(data.advanced(by: offset), bytes: size,
                           pts: pts + Double(offset / 4) / kAudioSampleRate)
                offset += size
            }
        }
    }
}

/// FFmpeg + VideoToolbox 硬解 + AudioQueue 音频播放的视频播放器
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

    // control 仅保护控制请求和当前时间线。持有 Playback.condition 时不获取 control。
    private let control = NSCondition()
    private let workers = DispatchGroup()
    // 仅在主线程访问，旧页面异步退出时不能停掉新页面的音频。
    private static weak var audioOwner: FFmpegVTPlayerViewController?
    private var current: Playback?
    private var stopped = false
    private var paused = false
    private var pendingSeek: Double?
    private var reading = false
    private var interruptedRead = false
    private var retryRequested = false
    // 主线程统一决定按钮行为，播放意图 paused 独立于加载/失败状态。
    private enum Action { case toggle, replay, reopen, reconnect, retrying }
    private var action: Action = .toggle
    private var playlistTask: URLSessionDataTask?
    private var resolvedURLString: String?
    private var mediaStartSec = 0.0
    private var pixelPool: CVPixelBufferPool?
    private var swsFormat: (Int32, Int32, Int32)?
    private var isScrubbing = false
    private var durationSec = 0.0
    private var progressTimer: Timer?
    private var audioOutput: AudioOutput? // 只由 demux 创建和销毁
    private var hasAudio = false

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

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        displayLayer.frame = view.bounds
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

    private func showAction(_ next: Action) {
        action = next
        playPauseButton.isEnabled = next != .retrying
        progressSlider.isEnabled = durationSec > 0 && next != .retrying && next != .reopen
        let title: String
        switch next {
        case .toggle: title = paused ? "播放" : "暂停"
        case .replay: title = "重播"
        case .reopen, .reconnect: title = "重试"
        case .retrying: title = "重连中"
        }
        playPauseButton.setTitle(title, for: .normal)
    }

    func togglePlayPause() {
        switch action {
        case .retrying: return
        case .reopen:
            showAction(.toggle)
            startPlay()
            return
        case .reconnect:
            showAction(.retrying)
            control.lock()
            retryRequested = true
            control.broadcast()
            control.unlock()
            return
        case .replay:
            seek(to: 0)
            if !paused { return }
        case .toggle: break
        }
        control.lock()
        paused.toggle()
        let nowPaused = paused
        current?.lockedPause(nowPaused)
        control.unlock()
        showAction(.toggle)
    }
}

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
        guard !isScrubbing else { return }
        control.lock()
        let session = current
        let pending = pendingSeek != nil
        control.unlock()
        guard !pending, let session else { return }
        let (pos, finished, frozen, failed) = session.locked {
            (session.position,
             session.videoEnded && session.pendingFrames == 0 && session.audioEnded, session.seeking, session.readFailed)
        }
        guard !frozen else { return }
        let position = finished && !failed && durationSec > 0 ? durationSec : max(0, pos - session.start)
        progressSlider.value = Float(position)
        currentTimeLabel.text = Self.timeString(position)
        if finished && action == .toggle {
            showAction(failed || durationSec <= 0 ? .reconnect : .replay)
        }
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
        guard durationSec > 0 else { return }
        showAction(.toggle)
        control.lock()
        pendingSeek = min(max(seconds, 0), durationSec)
        current?.lockedSeek(true)
        control.broadcast()
        control.unlock()
    }
}

private extension Playback {
    func lockedPause(_ value: Bool) {
        locked {
            paused = value
            if !paused { preview = false }
            pauseVersion += 1
            wakeAudio?()
            condition.broadcast()
        }
    }

    func lockedSeek(_ value: Bool) {
        locked {
            seeking = value
            pauseVersion += 1
            wakeAudio?()
            condition.broadcast()
        }
    }
}

private extension FFmpegVTPlayerViewController {
    var stopping: Bool {
        control.lock()
        defer { control.unlock() }
        return stopped
    }

    func startPlay() {
        progressSlider.isEnabled = false
        guard let url = urlString, !url.isEmpty else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
            Self.audioOwner = self
        } catch {
            print("❌ AVAudioSession setup failed: \(error)")
        }

        demuxQueue.async(group: workers) { [self] in
            avformat_network_init()
            defer {
                finishTimeline()
                freeDecoders()
                avformat_close_input(&formatCtx)
                avformat_network_deinit()
            }
            guard openInput(url), !stopping else {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.stopping else { return }
                    self.showAction(.reopen)
                }
                return
            }
            demuxLoop()
        }
    }

    func stopPlay() {
        control.lock()
        guard !stopped else { control.unlock(); return }
        stopped = true
        let task = playlistTask
        current?.cancel()
        control.broadcast()
        control.unlock()
        task?.cancel()
        progressTimer?.invalidate()
        progressTimer = nil
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true) {}
        // 让最后一个控制器引用在主线程释放，主线程无需等待网络或解码退出。
        workers.notify(queue: .main) { [self] in
            guard Self.audioOwner === self else { return }
            Self.audioOwner = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func finishTimeline() {
        control.lock()
        let old = current
        current = nil
        control.unlock()
        old?.cancel()
        old?.decoders.wait()
        audioOutput?.stop()
        audioOutput = nil
    }

    func freeDecoders() {
        if swrCtx != nil { swr_free(&self.swrCtx) }
        if let sws = swsCtx { sws_freeContext(sws); swsCtx = nil }
        if audioCodecCtx != nil { avcodec_free_context(&self.audioCodecCtx) }
        if codecCtx != nil { avcodec_free_context(&self.codecCtx) }
        if hwDeviceCtx != nil { av_buffer_unref(&self.hwDeviceCtx) }

        swsFormat = nil
        pixelPool = nil
    }

    func startTimeline(target: Double?) -> Playback {
        let session = Playback(start: mediaStartSec, target: target)
        control.lock()
        current = session
        session.paused = paused
        session.preview = paused && target != nil
        session.seeking = pendingSeek != nil
        session.cancelled = stopped
        session.videoEnded = codecCtx == nil
        session.audioEnded = audioCodecCtx == nil
        control.unlock()
        DispatchQueue.main.async { [weak self] in
            self?.displayLayer.sampleBufferRenderer.flush()
        }
        if audioCodecCtx != nil && swrCtx != nil {
            audioOutput = AudioOutput(session)
            hasAudio = audioOutput?.start() == true
            if !hasAudio { session.locked { session.audioEnded = true } }
        } else {
            hasAudio = false
            session.locked { session.audioEnded = true }
        }
        if hasAudio, let stream = audioStream {
            let timeBase = av_q2d(stream.pointee.time_base)
            audioDecodeQueue.async(group: session.decoders) { [self] in
                audioDecodeLoop(session, timeBase: timeBase)
            }
        }
        if codecCtx != nil, let stream = videoStream {
            let timeBase = av_q2d(stream.pointee.time_base)
            videoDecodeQueue.async(group: session.decoders) { [self] in
                videoDecodeLoop(session, timeBase: timeBase)
            }
        }
        return session
    }
}

// MARK: - AudioQueue
/// 所有 AudioQueue 操作（含回调）在同一串行队列上。用设备采样时间映射到
/// 已提交 PCM 的 PTS，避免把尚未播放的三块缓冲区计入播放进度。
private final class AudioOutput {
    private let session: Playback
    private let queue = DispatchQueue(label: "ffmpeg.audio.output")
    private var aq: AudioQueueRef?
    private var timer: DispatchSourceTimer?
    private var available: [AudioQueueBufferRef] = []
    private var running = false
    private var nextSample = 0.0
    private var segments: [(sample: Double, pts: Double, length: Double)] = []
    private let rate = kAudioSampleRate
    private let size: UInt32 = 8192
    private var bufferCount = 0
    private var drainedAt: TimeInterval?
    private var idle = false

    init(_ session: Playback) { self.session = session }

    func start() -> Bool {
        queue.sync {
            var format = AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
            let status = AudioQueueNewOutputWithDispatchQueue(&aq, &format, 0, queue) {
                [weak self] output, buffer in
                guard let self, self.aq == output else { return }
                self.available.append(buffer)
                self.pump()
            }
            guard status == noErr, let aq else { return false }
            for _ in 0..<3 {
                var buffer: AudioQueueBufferRef?
                if AudioQueueAllocateBuffer(aq, size, &buffer) == noErr, let buffer {
                    available.append(buffer)
                }
            }
            bufferCount = available.count
            guard bufferCount > 0 else { return false }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            session.locked {
                session.wakeAudio = { [weak self] in
                    self?.queue.async { [weak self] in self?.pump() }
                }
            }
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.pump() }
            self.timer = timer
            timer.resume()
            return true
        }
    }

    private func pump() {
        guard let aq else { return }
        let frozen = session.locked {
            session.cancelled || session.paused || session.seeking || session.buffering
        }
        if idle != frozen {
            idle = frozen
            if idle { timer?.schedule(deadline: .distantFuture) }
            else { timer?.schedule(deadline: .now() + .milliseconds(10),
                                   repeating: .milliseconds(10), leeway: .milliseconds(1)) }
        }
        if frozen {
            if running { AudioQueuePause(aq); running = false }
            return
        }

        while let buffer = available.last {
            let chunk: (Int, Double)? = session.locked {
                guard !session.cancelled, !session.seeking, !session.paused,
                      !session.buffering, !session.pcm.isEmpty else { return nil }
                let destination = buffer.pointee.mAudioData.assumingMemoryBound(to: UInt8.self)
                defer { session.condition.broadcast() }
                return session.pcm.read(into: destination, limit: Int(size))
            }
            guard let (count, pts) = chunk else { break }
            buffer.pointee.mAudioDataByteSize = UInt32(count)
            var actual = AudioTimeStamp()
            let result = AudioQueueEnqueueBufferWithParameters(aq, buffer, 0, nil, 0, 0,
                                                               0, nil, nil, &actual)
            guard result == noErr else { fail(result); return }
            available.removeLast()
            let sample = actual.mFlags.contains(.sampleTimeValid) ? actual.mSampleTime : nextSample
            let length = Double(count / 4)
            drainedAt = nil
            if segments.count >= 32 { segments.removeFirst() }
            segments.append((sample, pts, length))
            nextSample = sample + length
        }
        var timestamp = AudioTimeStamp()
        let validTime = running && AudioQueueGetCurrentTime(aq, nil, &timestamp, nil) == noErr &&
            timestamp.mFlags.contains(.sampleTimeValid)
        if validTime {
            let sample = timestamp.mSampleTime
            while segments.count > 1 && segments[1].sample <= sample { segments.removeFirst() }
            if let segment = segments.first, sample >= segment.sample {
                let position = segment.pts + min(sample - segment.sample, segment.length) / rate
                session.locked {
                    if session.audioPosition != position {
                        session.audioUpdatedAt = ProcessInfo.processInfo.systemUptime
                        session.audioPosition = position
                    }
                }
            }
        }
        if available.count == bufferCount {
            // 回调表示缓冲区可重用，设备可能还在播放最后一段采样。
            if running && (!validTime || timestamp.mSampleTime < nextSample) {
                let now = ProcessInfo.processInfo.systemUptime
                if drainedAt == nil { drainedAt = now }
                if now - (drainedAt ?? now) < 0.25 { return }
            }
            if running { AudioQueuePause(aq); running = false }
            session.locked {
                if session.audioDecoded && session.pcm.isEmpty {
                    session.audioEnded = true
                    timer?.cancel()
                }
            }
            return
        }
        if !running {
            let status = AudioQueueStart(aq, nil)
            guard status == noErr else { fail(status); return }
            running = true
        }
    }

    private func fail(_ status: OSStatus) {
        print("AudioQueue error: \(status)")
        timer?.cancel()
        session.locked {
            session.audioEnded = true
            session.condition.broadcast()
        }
    }

    func stop() {
        let output = queue.sync { () -> AudioQueueRef? in
            timer?.cancel()
            defer { aq = nil }
            return aq
        }
        if let output {
            AudioQueueStop(output, true)
            AudioQueueDispose(output, true)
        }
    }
}

// MARK: - FFmpeg 打开输入 / Demux / 预缓冲
private extension FFmpegVTPlayerViewController {

    func openInput(_ url: String) -> Bool {
        videoStream = nil
        audioStream = nil
        videoStreamIndex = -1
        audioStreamIndex = -1
        let actualURL = resolveHLSVariantURL(url) ?? url
        guard !stopping else { return false }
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
        mediaStartSec = formatCtx!.pointee.start_time != Int64.min
            ? Double(formatCtx!.pointee.start_time) / Double(AV_TIME_BASE) : 0
        var totalSec = formatCtx!.pointee.duration > 0
            ? Double(formatCtx!.pointee.duration) / Double(AV_TIME_BASE) : 0
        if totalSec <= 0, let vs = videoStream, vs.pointee.duration > 0 {
            totalSec = Double(vs.pointee.duration) * av_q2d(vs.pointee.time_base)
        }

        let duration = totalSec
        DispatchQueue.main.async { [weak self] in
            self?.durationSec = duration
            self?.progressSlider.isEnabled = duration > 0
            self?.refreshDurationUI()
        }
        guard videoStream != nil || audioStream != nil else { return false }
        // ---- 视频解码器初始化 ----
        if let vs = videoStream, !setupVideoDecoder(vs) {
            return false
        }

        // ---- 音频解码器初始化 ----
        if let stream = audioStream, !setupAudioDecoder(stream) {
            avcodec_free_context(&audioCodecCtx)
            guard codecCtx != nil else { return false }
            print("[VT] 音频解码不可用，继续播放视频")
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
        return swrCtx != nil
    }

    /// 给 formatCtx 安装 AVIOInterruptCB
    /// 停止时，阻塞中的 avformat_open_input、
    /// av_read_frame、avformat_find_stream_info 会尽快返回，避免线程卡死在网络 I/O 上
    func installInterruptCallback(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        ctx.pointee.interrupt_callback = AVIOInterruptCB(
            callback: { opaque in
                guard let opaque else { return 0 }
                let vc = Unmanaged<FFmpegVTPlayerViewController>.fromOpaque(opaque).takeUnretainedValue()

                vc.control.lock()
                defer { vc.control.unlock() }
                if vc.stopped { return 1 }
                // 只中断读包。不能让尚未处理的请求中断 av_seek_frame 或重新打开输入。
                if vc.reading && vc.pendingSeek != nil {
                    vc.interruptedRead = true
                    return 1
                }
                return 0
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

        let semaphore = DispatchSemaphore(value: 0)
        final class Playlist: @unchecked Sendable {
            var text: String?
            var base: URL?
        }
        let playlist = Playlist()
        let task = URLSession.shared.dataTask(with: url) { data, response, _ in
            if let data { playlist.text = String(data: data, encoding: .utf8) }
            playlist.base = response?.url
            semaphore.signal()
        }
        control.lock()
        guard !stopped else { control.unlock(); return nil }
        playlistTask = task
        control.unlock()
        task.resume()
        let result = semaphore.wait(timeout: .now() + 10)
        control.lock()
        playlistTask = nil
        control.unlock()
        guard result == .success else { task.cancel(); return nil }
        guard let content = playlist.text else { return nil }
        // 独立音轨需要保留 master 中的 EXT-X-MEDIA 关联信息。
        if content.range(of: #"#EXT-X-MEDIA:[^\r\n]*TYPE=AUDIO"#, options: .regularExpression) != nil { return nil }
        guard content.contains("#EXT-X-STREAM-INF") else { return nil }

        // 解析所有 variant 的带宽和 URL
        var variants: [(bandwidth: Int, url: String)] = []
        let lines = content.split(whereSeparator: { $0.isNewline }).map(String.init)

        for (i, line) in lines.enumerated() {
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                var bandwidth = 0
                if let range = line.range(of: #"[:,]BANDWIDTH="#, options: .regularExpression) {
                    let start = range.upperBound
                    let rest = line[start...]
                    let numStr = rest.prefix(while: { $0.isNumber })
                    bandwidth = Int(numStr) ?? 0
                }
                if i + 1 < lines.count {
                    let variantURL = lines[i + 1].trimmingCharacters(in: .whitespaces)
                    if !variantURL.isEmpty && !variantURL.hasPrefix("#") {

                        if let resolved = URL(string: variantURL, relativeTo: playlist.base ?? url) {
                            variants.append((bandwidth: bandwidth, url: resolved.absoluteString))
                        }
                    }
                }
            }
        }

        guard !variants.isEmpty else { return nil }

        // 选最低码率，优先保证流畅（移动网络/跨境场景）
        variants.sort { $0.bandwidth < $1.bandwidth }
        let selected = variants[0]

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

        av_channel_layout_uninit(&outChLayout)
        if let context = swr, swr_init(context) >= 0 { swrCtx = context }
        else { swr_free(&swr) }
    }

    // MARK: - 读包、跳转和重连
    func demuxLoop() {
        var session = startTimeline(target: nil)
        var packet = av_packet_alloc()
        guard let pkt = packet else { return }
        defer { av_packet_free(&packet) }
        var held = false
        var needsReopen = false
        var failures = 0
        while !stopping {
            control.lock()
            while !stopped && !retryRequested && pendingSeek == nil && session.locked({ session.eof }) {
                control.wait()
            }
            let retry = retryRequested
            retryRequested = false
            let request = pendingSeek
            if !retry { pendingSeek = nil }
            control.unlock()
            guard !stopping, let fmt = formatCtx else { break }
            if retry {
                if let replacement = reconnectInput(session) {
                    session = replacement
                    failures = 0
                    needsReopen = false
                }
                let failed = session.locked { session.readFailed }
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.stopping else { return }
                    self.showAction(failed ? .reconnect : .toggle)
                }
                continue
            }
            if let initial = request {
                // 中断过的 AVIO 可能保留错误状态。优先用新输入定位，失败再尝试原输入。
                if needsReopen {
                    needsReopen = false
                    if let replacement = reconnectInput(session, seekTo: initial) {
                        session = replacement
                        failures = 0
                        av_packet_unref(pkt)
                        held = false
                        continue
                    }
                }
                var destination = mediaStartSec + initial
                var landed: Double?
                while !stopping {
                    let result = av_seek_frame(fmt, -1, Int64(destination * Double(AV_TIME_BASE)),
                                               AVSEEK_FLAG_BACKWARD)
                    if result >= 0 { landed = destination }
                    else { print("[VT] Seek failed: \(result)") }
                    control.lock()
                    let newer = pendingSeek
                    pendingSeek = nil
                    if newer == nil && landed == nil { session.lockedSeek(false) }
                    control.unlock()
                    guard let newer else { break }
                    destination = mediaStartSec + newer
                }
                guard let landed, !stopping else { continue }
                finishTimeline()
                av_packet_unref(pkt)
                held = false
                failures = 0
                if let ctx = codecCtx { avcodec_flush_buffers(ctx) }
                if let ctx = audioCodecCtx {
                    avcodec_flush_buffers(ctx)
                    swr_free(&swrCtx)
                    setupSwrContext(ctx)
                }
                session = startTimeline(target: landed)
                continue
            }

            if !held {
                control.lock()
                reading = true
                interruptedRead = false
                control.unlock()
                let result = av_read_frame(fmt, pkt)
                control.lock()
                reading = false
                needsReopen = interruptedRead && result < 0
                control.unlock()
                if needsReopen { continue }
                if result < 0 {
                    guard !stopping else { break }
                    if result != ffmpegEOFError && failures < 7 {
                        failures += 1
                        control.lock()
                        if !stopped && pendingSeek == nil {
                            _ = control.wait(until: Date(timeIntervalSinceNow: min(4, 0.25 * pow(2, Double(failures)))))
                        }
                        let retry = !stopped && pendingSeek == nil
                        control.unlock()
                        if retry && failures >= 3, let replacement = reconnectInput(session) {
                            session = replacement
                        }
                        continue
                    }
                    print("[VT] demux ended: \(result)")
                    // EOF 只排空本次解码。保留 demux 和 formatCtx，等待用户再次跳转。
                    session.locked {
                        session.readFailed = result != ffmpegEOFError
                        session.eof = true
                        session.buffering = false
                        session.wakeAudio?()
                        session.condition.broadcast()
                    }
                    continue
                }
                failures = 0
                held = true
            }
            let video = pkt.pointee.stream_index == videoStreamIndex
            let audio = hasAudio && pkt.pointee.stream_index == audioStreamIndex
            if video || audio {
                session.condition.lock()
                let packets = video ? session.videoPackets : session.audioPackets
                while !session.cancelled && !session.seeking && packets.full {
                    session.condition.wait()
                }
                // 保留尚未入队的包，跳转失败时继续使用。
                if session.seeking || session.cancelled {
                    session.condition.unlock()
                    continue
                }
                if let clone = av_packet_clone(pkt) {
                    let stream = video ? videoStream : audioStream
                    let timeBase = stream.map { av_q2d($0.pointee.time_base) } ?? 0
                    let duration = Double(pkt.pointee.duration) * timeBase
                    let fps = stream.map { av_q2d($0.pointee.avg_frame_rate) } ?? 0
                    let fallback = video ? (fps > 0 && fps.isFinite ? 1 / fps : 1 / 30.0) : 0.02
                    packets.append(clone, duration: duration > 0 && duration.isFinite ? duration : fallback)
                    session.updateBuffering()
                }
                session.condition.broadcast()
                session.condition.unlock()
            }
            av_packet_unref(pkt)
            held = false
        }
    }

    func reconnectInput(_ session: Playback, seekTo: Double? = nil) -> Playback? {
        guard let playURL = resolvedURLString else { return nil }
        var newCtx: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        guard let fmt = newCtx else { return nil }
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
            return nil
        }

        // 重新定位音视频流，旧解码线程退出后再重建解码器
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
        guard newVideoStream != nil || newAudioStream != nil else {
            avformat_close_input(&newCtx)
            print("❌ reconnect: no media streams")
            return nil
        }

        let start = newFmt.pointee.start_time == Int64.min ? 0 :
            Double(newFmt.pointee.start_time) / Double(AV_TIME_BASE)
        let resume = seekTo ?? session.locked {
            max(0, session.position - session.start)
        }
        var target: Double?
        if seekTo != nil || newFmt.pointee.duration > 0 {
            guard av_seek_frame(newFmt, -1, Int64((start + resume) * Double(AV_TIME_BASE)),
                                AVSEEK_FLAG_BACKWARD) >= 0 else {
                avformat_close_input(&newCtx)
                return nil
            }
            target = start + resume
        }
        // 先等旧解码线程放弃 AVStream，再关闭旧输入，避免累积旧连接。
        finishTimeline()
        freeDecoders()
        avformat_close_input(&formatCtx)
        mediaStartSec = start
        videoStreamIndex = newVideoIndex
        audioStreamIndex = newAudioIndex
        videoStream = newVideoStream
        audioStream = newAudioStream

        formatCtx = newFmt
        if let stream = videoStream, !setupVideoDecoder(stream) {
            videoStreamIndex = -1
        }
        if let stream = audioStream, !setupAudioDecoder(stream) {
            avcodec_free_context(&audioCodecCtx)
        }
        let next = startTimeline(target: target)
        if codecCtx == nil && !hasAudio {
            next.locked { next.readFailed = true; next.eof = true }
        }
        return next
    }
}

// MARK: - 解码
private extension FFmpegVTPlayerViewController {
    /// EOF 时发送空包，取出解码器内延迟输出的 B 帧和音频帧。
    func decode(_ session: Playback, video: Bool, context: UnsafeMutablePointer<AVCodecContext>,
                consume: (UnsafeMutablePointer<AVFrame>) -> Void) {
        var frame = av_frame_alloc()
        guard let frm = frame else { return }
        defer { av_frame_free(&frame) }
        while true {
            var packet = session.next(video: video)
            defer { av_packet_free(&packet) }
            if session.locked({ session.cancelled }) { return }
            // EAGAIN 表示当前包尚未被接收。先排出帧，再重送同一个包。
            while true {
                let sent = avcodec_send_packet(context, packet)
                if sent < 0 && sent != -EAGAIN {
                    if sent != ffmpegEOFError { print("[VT] send packet failed: \(sent)") }
                    break
                }
                var received = false
                while true {
                    let result = avcodec_receive_frame(context, frm)
                    if result != 0 {
                        if result != -EAGAIN && result != ffmpegEOFError {
                            print("[VT] receive frame failed: \(result)")
                        }
                        break
                    }
                    received = true
                    if session.locked({ session.cancelled }) { return }
                    consume(frm)
                    av_frame_unref(frm)
                }
                if sent != -EAGAIN || !received { break }
            }
            if packet == nil { return }
        }
    }

    func videoDecodeLoop(_ session: Playback, timeBase: Double) {
        guard let ctx = codecCtx else { return }
        var clock = VideoClock()
        var estimatedPTS: Double?
        var format: CMVideoFormatDescription?
        decode(session, video: true, context: ctx) { frm in
            let timestamp = frm.pointee.best_effort_timestamp
            let pts = timestamp == Int64.min ? (estimatedPTS ?? session.target ?? session.start)
                : Double(timestamp) * timeBase
            let duration = Double(frm.pointee.pkt_duration) * timeBase
            estimatedPTS = pts + (duration > 0 && duration < 1 ? duration : 1.0 / 30)
            // 后退查找只定位关键帧。先解码到目标时间，避免把前一组画面当成预览。
            if let target = session.target, pts + 0.001 < target { return }
            guard clock.wait(for: pts, session: session, duration: duration) else { return }
            let pixelBuffer: CVPixelBuffer?
            if frm.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
                guard let ptr = frm.pointee.data.3 else { return }
                pixelBuffer = Unmanaged<CVPixelBuffer>.fromOpaque(ptr).takeUnretainedValue()
            } else {
                pixelBuffer = softDecodeToPixelBuffer(frame: frm)
            }
            guard let pixelBuffer else { return }
            enqueueSampleBuffer(pixelBuffer: pixelBuffer, presentationTime: CMTime(seconds: pts, preferredTimescale: 600),
                                session: session, format: &format)
        }
        session.locked { session.videoEnded = true }
    }

    func enqueueSampleBuffer(pixelBuffer: CVPixelBuffer, presentationTime: CMTime,
                             session: Playback, format: inout CMVideoFormatDescription?) {
        if format.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: pixelBuffer) }) != true {
            format = nil
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format
            ) == noErr else { return }
        }
        guard let desc = format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: presentationTime,
                                        decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: desc,
            sampleTiming: &timing, sampleBufferOut: &sampleBuffer)

        guard let sb = sampleBuffer else { return }
        let preview = session.locked { session.preview }
        let submit: () -> Bool = { [weak self] in
            guard let self, session.locked({
                !session.cancelled && !session.seeking && (!session.paused || session.preview)
            }) else { return false }
            let renderer = self.displayLayer.sampleBufferRenderer
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
            }
            guard renderer.isReadyForMoreMediaData else { return false }
            renderer.enqueue(sb)
            session.locked {
                session.videoPTS = presentationTime.seconds
                if preview { session.preview = false }
            }
            return true
        }
        if preview {
            // 仅在视频解码队列等待预览提交，主线程从不等待解码器。
            // 同一帧短暂重试，超时后保留预览请求，允许后续帧继续尝试。
            for _ in 0..<20 {
                if DispatchQueue.main.sync(execute: submit) { return }
                let retry = session.locked {
                    guard !session.cancelled, !session.seeking, session.preview else { return false }
                    _ = session.condition.wait(until: Date(timeIntervalSinceNow: 0.016))
                    return true
                }
                if !retry { return }
            }
        } else {
            // 主线程繁忙时限制在途帧数，避免大量 PixelBuffer 被异步闭包持有。
            let accepted = session.locked {
                guard !session.cancelled, !session.seeking, session.pendingFrames < 3 else { return false }
                session.pendingFrames += 1
                return true
            }
            guard accepted else { return }
            DispatchQueue.main.async {
                defer { session.locked { session.pendingFrames -= 1 } }
                _ = submit()
            }
        }
    }

    /// 直接写入像素缓冲区，两个平面分别使用 CoreVideo 提供的行跨度。
    func softDecodeToPixelBuffer(frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let value = frame.pointee
        let w = Int(value.width), h = Int(value.height)
        guard w > 0, h > 0 else { return nil }
        let key = (value.width, value.height, value.format)
        if swsFormat == nil || swsFormat! != key {
            if let swsCtx { sws_freeContext(swsCtx) }
            swsCtx = sws_getContext(value.width, value.height, AVPixelFormat(rawValue: value.format),
                                    value.width, value.height, AV_PIX_FMT_NV12, SWS_BILINEAR, nil, nil, nil)
            swsFormat = swsCtx == nil ? nil : key
            pixelPool = nil
        }
        guard let sws = swsCtx else { return nil }
        let srcData: [UnsafePointer<UInt8>?] = [
            frame.pointee.data.0.map { UnsafePointer($0) },
            frame.pointee.data.1.map { UnsafePointer($0) },
            frame.pointee.data.2.map { UnsafePointer($0) },
            frame.pointee.data.3.map { UnsafePointer($0) }
        ]
        let srcLine: [Int32] = [frame.pointee.linesize.0, frame.pointee.linesize.1,
                                 frame.pointee.linesize.2, frame.pointee.linesize.3]

        if pixelPool == nil {
            let attrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pixelPool) == kCVReturnSuccess
                else { return nil }
        }
        var pb: CVPixelBuffer?
        guard let pixelPool,
              CVPixelBufferPoolCreatePixelBuffer(nil, pixelPool, &pb) == kCVReturnSuccess, let pb,
              CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return nil }
        let dst: [UnsafeMutablePointer<UInt8>?] = [y.assumingMemoryBound(to: UInt8.self),
                                                  uv.assumingMemoryBound(to: UInt8.self), nil, nil]
        let stride = [Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 0)),
                      Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 1)), 0, 0]
        return sws_scale(sws, srcData, srcLine, 0, value.height, dst, stride) == value.height ? pb : nil
    }

    func audioDecodeLoop(_ session: Playback, timeBase: Double) {
        defer { session.locked { session.audioDecoded = true } }
        guard let ctx = audioCodecCtx, let swr = swrCtx else { return }
        var nextPTS: Double?
        var buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 8192)
        var allocated = 8192
        defer { buffer.deallocate() }
        func convert(_ frame: UnsafeMutablePointer<AVFrame>?) {
            let samples = frame?.pointee.nb_samples ?? 0
            let capacity = swr_get_out_samples(swr, samples)
            guard capacity > 0 else { return }
            if Int(capacity) * 4 > allocated {
                buffer.deallocate()
                allocated = Int(capacity) * 4
                buffer = .allocate(capacity: allocated)
            }
            var output: UnsafeMutablePointer<UInt8>? = buffer
            let input = frame.flatMap { UnsafeMutableRawPointer($0.pointee.extended_data) }?
                .assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
            let count = swr_convert(swr, &output, capacity, input, samples)
            guard count > 0 else { return }
            let pts = nextPTS ?? session.target ?? session.start
            nextPTS = pts + Double(count) / kAudioSampleRate
            let skip = Int(min(Double(count), max(0, ((session.target ?? pts) - pts) * kAudioSampleRate).rounded()))
            guard skip < count else { return }
            session.appendPCM(buffer.advanced(by: skip * 4), bytes: (Int(count) - skip) * 4,
                              pts: pts + Double(skip) / kAudioSampleRate)
        }
        decode(session, video: false, context: ctx) { frame in
            let timestamp = frame.pointee.best_effort_timestamp
            if timestamp != Int64.min {
                let pts = Double(timestamp) * timeBase
                if nextPTS == nil || abs(pts - nextPTS!) > 0.1 { nextPTS = pts }
            }
            convert(frame)
        }
        if !session.locked({ session.cancelled }) { convert(nil) }
    }
}

/// 音频断流、静音轨结束或时间戳跳变时按单调时钟送显。暂停和 Seek 可唤醒等待。
private struct VideoClock {
    private var anchor: Double?
    private var version = -1
    private var lastAudio: Double?
    private var changedAt = 0.0

    mutating func wait(for pts: Double, session: Playback, duration: Double = 0) -> Bool {
        session.condition.lock()
        defer { session.condition.unlock() }
        while !session.cancelled {
            if session.seeking || session.buffering || (session.paused && !session.preview) {
                session.condition.wait()
                continue
            }
            if session.preview { return true }
            let now = ProcessInfo.processInfo.systemUptime
            if version != session.pauseVersion {
                version = session.pauseVersion
                anchor = nil
                lastAudio = nil
                changedAt = now
            }
            if session.audioPosition != lastAudio {
                lastAudio = session.audioPosition
                changedAt = now
            }
            var delay: Double
            if !session.audioEnded && now - changedAt < 0.35,
               let audio = lastAudio, abs(pts - audio) < 1 {
                delay = pts - audio
                anchor = now - audio
                let tolerance = duration > 0 ? min(0.12, max(0.04, duration * 2)) : 0.08
                if delay < -tolerance { return false }
            } else if !session.audioEnded && lastAudio == nil && now - changedAt < 0.15 {
                delay = 0.01
            } else {
                if anchor == nil || abs(pts + anchor! - now) > 1 { anchor = now - pts }
                delay = pts + anchor! - now
            }
            if delay <= 0.003 { return true }
            _ = session.condition.wait(until: Date(timeIntervalSinceNow: min(delay, 0.02)))
        }
        return false
    }
}
