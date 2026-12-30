import Foundation
import AVFoundation

/// 由读包线程创建、重置和释放。运行期间只有视频解码队列访问编解码上下文。
nonisolated final class FFmpegVideoDecoder {
    private var codecCtx: UnsafeMutablePointer<AVCodecContext>?    // 视频解码器上下文
    private var hwDeviceCtx: UnsafeMutablePointer<AVBufferRef>?    // VideoToolbox 硬件设备上下文
    private var swsCtx: OpaquePointer?                             // 软解时的像素格式转换上下文（YUV→NV12）
    private var pixelPool: CVPixelBufferPool?
    private var swsFormat: (Int32, Int32, Int32)?

    deinit {
        if let sws = swsCtx { sws_freeContext(sws); swsCtx = nil }
        avcodec_free_context(&codecCtx)
        if hwDeviceCtx != nil { av_buffer_unref(&self.hwDeviceCtx) }
    }

    func flush() {
        if let codecCtx { avcodec_flush_buffers(codecCtx) }
    }

    init?(_ stream: UnsafeMutablePointer<AVStream>) {
        guard configure(stream) else { return nil }
    }

    private func configure(_ stream: UnsafeMutablePointer<AVStream>) -> Bool {
        let codecId = stream.pointee.codecpar.pointee.codec_id
        // 根据流的 codec_id 自动查找解码器（不硬编码 H.264，兼容所有编码格式）
        guard let codec = avcodec_find_decoder(codecId) else {
            print("❌ no video decoder")
            return false
        }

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

    func run(_ session: Playback, timeBase: Double, renderer: VideoRenderer) {
        guard let ctx = codecCtx else { return }
        var clock = VideoClock()
        var estimatedPTS: Double?
        var format: CMVideoFormatDescription?
        FrameDecoder.decode(session, video: true, context: ctx) { frm in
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
            renderer.enqueueSampleBuffer(pixelBuffer: pixelBuffer, presentationTime: CMTime(seconds: pts, preferredTimescale: 600),
                                session: session, format: &format)
        }
        session.locked { session.videoEnded = true }
    }

    /// 直接写入像素缓冲区，两个平面分别使用 CoreVideo 提供的行跨度。
    private func softDecodeToPixelBuffer(frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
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
}
