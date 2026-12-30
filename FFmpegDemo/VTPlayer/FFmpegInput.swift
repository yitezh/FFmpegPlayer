import Foundation

/// 只在读包队列创建和释放。AVStream 借用输入上下文的存储，不能脱离输入单独持有。
nonisolated final class FFmpegInput {
    let context: UnsafeMutablePointer<AVFormatContext>
    let video: UnsafeMutablePointer<AVStream>?
    let audio: UnsafeMutablePointer<AVStream>?
    let start: Double
    let duration: Double

    init?(_ url: String, configure: (UnsafeMutablePointer<AVFormatContext>) -> Void) {
        var input = avformat_alloc_context()
        guard let allocated = input else { return nil }
        configure(allocated)
        allocated.pointee.probesize = 512_000
        allocated.pointee.max_analyze_duration = 2_000_000

        var options: OpaquePointer?
        av_dict_set(&options, "timeout", "10000000", 0)
        av_dict_set(&options, "rw_timeout", "10000000", 0)
        defer { av_dict_free(&options) }
        guard avformat_open_input(&input, url, nil, &options) >= 0, let opened = input,
              avformat_find_stream_info(opened, nil) >= 0 else {
            avformat_close_input(&input)
            return nil
        }

        let info = opened.pointee
        var firstVideo: UnsafeMutablePointer<AVStream>?
        var firstAudio: UnsafeMutablePointer<AVStream>?
        for index in 0..<Int(info.nb_streams) {
            guard let stream = info.streams[index] else { continue }
            let type = stream.pointee.codecpar.pointee.codec_type
            if type == AVMEDIA_TYPE_VIDEO && firstVideo == nil { firstVideo = stream }
            if type == AVMEDIA_TYPE_AUDIO && firstAudio == nil { firstAudio = stream }
        }
        guard firstVideo != nil || firstAudio != nil else {
            avformat_close_input(&input)
            return nil
        }

        context = opened
        video = firstVideo
        audio = firstAudio
        start = info.start_time == Int64.min ? 0 : Double(info.start_time) / Double(AV_TIME_BASE)
        var seconds = Double(info.duration) / Double(AV_TIME_BASE)
        if seconds <= 0, let stream = firstVideo ?? firstAudio, stream.pointee.duration > 0 {
            seconds = Double(stream.pointee.duration) * av_q2d(stream.pointee.time_base)
        }
        duration = seconds.isFinite ? max(0, seconds) : 0
    }

    deinit {
        var input: UnsafeMutablePointer<AVFormatContext>? = context
        avformat_close_input(&input)
    }
}
