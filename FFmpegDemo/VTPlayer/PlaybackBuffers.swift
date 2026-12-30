import Foundation

/// Packet 队列容量上限：约 300 个包（30fps 约 10 秒），队列满时 demux 线程阻塞背压
nonisolated private let kMaxPacketQueueSize = 300
nonisolated let kAudioChannels = 2
nonisolated let kAudioSampleRate = 44100.0

/// 由 Playback.condition 保护。入队时接管 packet，出队时交给解码器释放。
nonisolated final class PacketRing {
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
nonisolated final class PCMBuffer {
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
