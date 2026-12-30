import Foundation

/// FFmpeg 的 AVERROR_EOF 是 C 宏（FFERRTAG('E','O','F',' ')），Swift 中不可见，这里给出等价值
nonisolated let ffmpegEOFError: Int32 = -541_478_725

nonisolated enum FrameDecoder {
    /// EOF 时发送空包，取出解码器内延迟输出的 B 帧和音频帧。
    static func decode(_ session: Playback, video: Bool, context: UnsafeMutablePointer<AVCodecContext>,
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
}
