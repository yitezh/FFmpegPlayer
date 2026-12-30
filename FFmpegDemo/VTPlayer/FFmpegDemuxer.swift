import Foundation

/// 一个输入对应一个读包任务。命令通过 control 交接，AVFormatContext 只在 demuxQueue 使用。
nonisolated final class FFmpegDemuxer: @unchecked Sendable {
    struct Snapshot {
        let duration: Double
        let position: Double
        let phase: FFmpegVTPlayer.State
    }

    private let renderer: VideoRenderer
    private var videoDecoder: FFmpegVideoDecoder?
    private var audioDecoder: FFmpegAudioDecoder?
    private var duration = 0.0
    private var openFailed = false
    private var retrying = false

    // MARK: - 三条工作线程
    private let demuxQueue = DispatchQueue(label: "ffmpeg.demux.queue")       // 读包（demux）
    private let videoDecodeQueue = DispatchQueue(label: "ffmpeg.video.decode.queue") // 视频解码
    private let audioDecodeQueue = DispatchQueue(label: "ffmpeg.audio.decode.queue") // 音频解码

    private var input: FFmpegInput?

    // control 仅保护控制请求和当前时间线。持有 Playback.condition 时不获取 control。
    private let control = NSCondition()
    private let workers = DispatchGroup()
    private var current: Playback?
    private var stopped = false
    private var paused = false
    private var pendingSeek: Double?
    private var reading = false
    private var interruptedRead = false
    private var retryRequested = false
    private var playlistTask: URLSessionDataTask?
    private var resolvedURLString: String?
    private var audioOutput: AudioOutput? // 只由 demux 创建和销毁
    private var hasAudio = false

    init(renderer: VideoRenderer) {
        self.renderer = renderer
    }

    func snapshot() -> Snapshot {
        control.lock()
        defer { control.unlock() }
        guard let session = current else {
            return Snapshot(duration: duration, position: 0, phase: openFailed ? .openFailed : .opening)
        }
        return session.locked {
            let phase: FFmpegVTPlayer.State
            if retrying { phase = .retrying }
            else if pendingSeek != nil || session.seeking { phase = .seeking }
            else if session.videoEnded && session.pendingFrames == 0 && session.audioEnded {
                phase = session.readFailed || duration <= 0 ? .readFailed : .ended
            } else if paused { phase = .paused }
            else if session.buffering { phase = .buffering }
            else { phase = .playing }
            let position = phase == .ended ? duration : max(0, session.position - session.start)
            return Snapshot(duration: duration, position: position, phase: phase)
        }
    }

    func setPaused(_ value: Bool) {
        control.lock()
        paused = value
        current?.lockedPause(value)
        control.unlock()
    }

    func seek(to seconds: Double) {
        control.lock()
        defer { control.unlock() }
        guard !stopped, duration > 0, seconds.isFinite, !retrying else { return }
        pendingSeek = min(max(seconds, 0), duration)
        current?.lockedSeek(true)
        control.broadcast()
    }

    func retry() {
        control.lock()
        defer { control.unlock() }
        guard !stopped, !retrying else { return }
        retrying = true
        retryRequested = true
        control.broadcast()
    }

    func start(_ url: String) {
        demuxQueue.async(group: workers) { [self] in
            avformat_network_init()
            defer {
                finishTimeline()
                videoDecoder = nil
                audioDecoder = nil
                input = nil
                avformat_network_deinit()
            }
            guard openInput(url), !stopping else {
                control.lock()
                openFailed = true
                control.unlock()
                return
            }
            demuxLoop()
        }
    }

    func stop(completion: @escaping @MainActor () -> Void) {
        control.lock()
        guard !stopped else { control.unlock(); return }
        stopped = true
        let task = playlistTask
        current?.cancel()
        control.broadcast()
        control.unlock()
        task?.cancel()
        workers.notify(queue: .main) { MainActor.assumeIsolated { completion() } }
    }
}

private extension FFmpegDemuxer {
    var stopping: Bool {
        control.lock()
        defer { control.unlock() }
        return stopped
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

    func startTimeline(target: Double?) -> Playback {
        let session = Playback(start: input?.start ?? 0, target: target)
        control.lock()
        current = session
        session.paused = paused
        session.preview = paused && target != nil
        session.seeking = pendingSeek != nil
        session.cancelled = stopped
        session.videoEnded = videoDecoder == nil
        session.audioEnded = audioDecoder == nil
        control.unlock()
        renderer.reset(for: session)
        if audioDecoder != nil {
            audioOutput = AudioOutput(session)
            hasAudio = audioOutput?.start() == true
            if !hasAudio { session.locked { session.audioEnded = true } }
        } else {
            hasAudio = false
            session.locked { session.audioEnded = true }
        }
        if hasAudio, let stream = input?.audio {
            let timeBase = av_q2d(stream.pointee.time_base)
            audioDecodeQueue.async(group: session.decoders) { [self] in
                audioDecoder?.run(session, timeBase: timeBase)
            }
        }
        if videoDecoder != nil, let stream = input?.video {
            let timeBase = av_q2d(stream.pointee.time_base)
            videoDecodeQueue.async(group: session.decoders) { [self] in
                videoDecoder?.run(session, timeBase: timeBase, renderer: renderer)
            }
        }
        return session
    }
}

// MARK: - FFmpeg 打开输入 / Demux / 预缓冲
private extension FFmpegDemuxer {

    func openInput(_ url: String) -> Bool {
        let resolved = resolveHLSVariantURL(url) ?? url
        guard !stopping, let source = FFmpegInput(resolved, configure: installInterruptCallback) else {
            return false
        }
        resolvedURLString = resolved
        return activate(source)
    }

    // 先验证新输入可解码，再停止旧时间线。打开失败时旧输入依然可用。
    func activate(_ source: FFmpegInput) -> Bool {
        let video = source.video.flatMap(FFmpegVideoDecoder.init)
        if source.video != nil && video == nil { return false }
        let audio = source.audio.flatMap(FFmpegAudioDecoder.init)
        guard !stopping, video != nil || audio != nil else { return false }
        finishTimeline()
        videoDecoder = video
        audioDecoder = audio
        input = source
        control.lock()
        duration = source.duration
        control.unlock()
        return true
    }

    /// 给 formatCtx 安装 AVIOInterruptCB
    /// 停止时，阻塞中的 avformat_open_input、
    /// av_read_frame、avformat_find_stream_info 会尽快返回，避免线程卡死在网络 I/O 上
    func installInterruptCallback(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        ctx.pointee.interrupt_callback = AVIOInterruptCB(
            callback: { opaque in
                guard let opaque else { return 0 }
                let demuxer = Unmanaged<FFmpegDemuxer>.fromOpaque(opaque).takeUnretainedValue()

                demuxer.control.lock()
                defer { demuxer.control.unlock() }
                if demuxer.stopped { return 1 }
                // 只中断读包。不能让尚未处理的请求中断 av_seek_frame 或重新打开输入。
                if demuxer.reading && demuxer.pendingSeek != nil {
                    demuxer.interruptedRead = true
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
            guard !stopping, let input else { break }
            let fmt = input.context
            if retry {
                if let replacement = reconnectInput(session) {
                    session = replacement
                    failures = 0
                    needsReopen = false
                }
                control.lock()
                retrying = false
                control.unlock()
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
                var destination = input.start + initial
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
                    destination = input.start + newer
                }
                guard let landed, !stopping else { continue }
                finishTimeline()
                av_packet_unref(pkt)
                held = false
                failures = 0
                videoDecoder?.flush()
                if audioDecoder?.flush() == false { audioDecoder = nil }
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
            let video = pkt.pointee.stream_index == input.video?.pointee.index
            let audio = hasAudio && pkt.pointee.stream_index == input.audio?.pointee.index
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
                    let stream = video ? input.video : input.audio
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
        guard let url = resolvedURLString, !stopping,
              let source = FFmpegInput(url, configure: installInterruptCallback) else { return nil }
        let resume = seekTo ?? session.locked {
            max(0, session.position - session.start)
        }
        var target: Double?
        if seekTo != nil || source.duration > 0 {
            let position = source.start + resume
            guard av_seek_frame(source.context, -1, Int64(position * Double(AV_TIME_BASE)),
                                AVSEEK_FLAG_BACKWARD) >= 0 else { return nil }
            target = position
        }
        guard activate(source) else { return nil }
        return startTimeline(target: target)
    }
}
