import Foundation

/// 音频断流、静音轨结束或时间戳跳变时按单调时钟送显。暂停和 Seek 可唤醒等待。
nonisolated struct VideoClock {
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
