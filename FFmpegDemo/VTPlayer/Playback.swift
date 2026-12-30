import Foundation

/// 每次成功跳转或重连都创建独立的时间线。包、解码线程、音频输出和主线程送显
/// 共用同一个对象标识。旧时间线退出前，demux 不会释放流或重用解码器。
/// 跨队列共享的可变状态均在 condition 内访问，初始值在发布前写入。
nonisolated final class Playback: @unchecked Sendable {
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
