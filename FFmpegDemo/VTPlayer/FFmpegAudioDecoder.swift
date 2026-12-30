import Foundation

/// 解码器和重采样器共享生命周期。Seek 后重置重采样器，丢弃上一时间线的延迟样本。
nonisolated final class FFmpegAudioDecoder {
    private var audioCodecCtx: UnsafeMutablePointer<AVCodecContext>?  // 音频解码器上下文
    private var swrCtx: OpaquePointer?                               // 音频重采样上下文（原始格式→S16/44100/stereo）

    deinit {
        if swrCtx != nil { swr_free(&self.swrCtx) }
        avcodec_free_context(&audioCodecCtx)
    }

    init?(_ stream: UnsafeMutablePointer<AVStream>) {
        guard configure(stream) else { return nil }
    }

    func flush() -> Bool {
        guard let ctx = audioCodecCtx else { return false }
        avcodec_flush_buffers(ctx)
        swr_free(&swrCtx)
        setupSwrContext(ctx)
        return swrCtx != nil
    }

    private func configure(_ stream: UnsafeMutablePointer<AVStream>) -> Bool {
        let codecId = stream.pointee.codecpar.pointee.codec_id
        guard let codec = avcodec_find_decoder(codecId) else {
            print("❌ no audio decoder")
            return false
        }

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

    /// 配置音频重采样上下文
    /// 将音频流的原始格式（可能是 float/planar/各种采样率）统一转换为 S16/44100/stereo
    private func setupSwrContext(_ actx: UnsafeMutablePointer<AVCodecContext>) {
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

    func run(_ session: Playback, timeBase: Double) {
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
        FrameDecoder.decode(session, video: false, context: ctx) { frame in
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
