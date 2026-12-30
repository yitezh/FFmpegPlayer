import Foundation

import AudioToolbox

/// 所有 AudioQueue 操作（含回调）在同一串行队列上。用设备采样时间映射到
/// 已提交 PCM 的 PTS，避免把尚未播放的三块缓冲区计入播放进度。
nonisolated final class AudioOutput: @unchecked Sendable {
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
