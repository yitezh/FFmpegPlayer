import Foundation
import AVFoundation

/// 组装样本在解码队列完成，图层操作只在主线程执行。
@MainActor
final class VideoRenderer {
    // 发布后不再写入样本或其像素缓冲区，只有主线程将它送显。
    private struct RenderFrame: @unchecked Sendable {
        let sample: CMSampleBuffer
    }

    let displayLayer = AVSampleBufferDisplayLayer()

    nonisolated func reset(for session: Playback) {
        DispatchQueue.main.async { [weak self] in
            guard !session.locked({ session.cancelled }) else { return }
            self?.displayLayer.sampleBufferRenderer.flush()
        }
    }

    func clear() {
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true) {}
    }

    nonisolated func enqueueSampleBuffer(pixelBuffer: CVPixelBuffer, presentationTime: CMTime,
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
        let frame = RenderFrame(sample: sb)
        let preview = session.locked { session.preview }
        let submit: @MainActor () -> Bool = { [weak self] in
            guard let self, session.locked({
                !session.cancelled && !session.seeking && (!session.paused || session.preview)
            }) else { return false }
            let renderer = self.displayLayer.sampleBufferRenderer
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
            }
            guard renderer.isReadyForMoreMediaData else { return false }
            renderer.enqueue(frame.sample)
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
                if DispatchQueue.main.sync(execute: { submit() }) { return }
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
}
