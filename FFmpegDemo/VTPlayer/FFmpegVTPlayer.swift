import Foundation
import AVFoundation

/// 供页面复用的播放入口。所有控制和回调均在主线程，输入与解码由后台任务负责。
@MainActor
final class FFmpegVTPlayer {
    nonisolated enum State: Equatable, Sendable {
        case idle, opening, buffering, playing, paused, seeking, retrying, ended, openFailed, readFailed
    }

    var onStateChanged: ((State) -> Void)?
    var onProgress: ((_ position: Double, _ duration: Double) -> Void)?
    var displayLayer: AVSampleBufferDisplayLayer { renderer.displayLayer }
    private(set) var state: State = .idle
    private(set) var isPaused = false
    private(set) var duration = 0.0
    private var urlString: String?
    private var demuxer: FFmpegDemuxer?
    private let renderer = VideoRenderer()
    private var timer: Timer?
    private static weak var audioOwner: FFmpegDemuxer?

    /// 打开新来源并自动播放。每次打开都新建任务，旧任务的退出不会关闭新任务的音频。
    func open(_ url: String) {
        stop()
        guard !url.isEmpty else { transition(to: .openFailed); return }
        urlString = url
        let worker = FFmpegDemuxer(renderer: renderer)
        demuxer = worker
        Self.audioOwner = worker
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback)
            try session.setActive(true)
        } catch {
            print("❌ AVAudioSession setup failed: \(error)")
        }

        worker.start(url)
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        transition(to: .opening)
    }

    func play() {
        guard let demuxer else { return }
        if state == .ended { demuxer.seek(to: 0) }
        isPaused = false
        demuxer.setPaused(false)
        refresh()
    }

    func pause() {
        guard let demuxer else { return }
        isPaused = true
        demuxer.setPaused(true)
        refresh()
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, duration > 0, let demuxer else { return }
        demuxer.seek(to: seconds)
        refresh()
    }

    func retry() {
        switch state {
        case .openFailed:
            if let urlString { open(urlString) }
        case .readFailed:
            demuxer?.retry()
            refresh()
        default: break
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        if let worker = demuxer {
            worker.stop {
                guard Self.audioOwner === worker else { return }
                Self.audioOwner = nil
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            renderer.clear()
        }
        demuxer = nil
        urlString = nil
        duration = 0
        isPaused = false
        transition(to: .idle)
    }

    isolated deinit {
        onStateChanged = nil
        stop()
    }

    private func refresh() {
        guard let worker = demuxer else { return }
        let snapshot = worker.snapshot()
        duration = snapshot.duration
        transition(to: snapshot.phase)
        guard demuxer === worker, snapshot.phase != .seeking, snapshot.phase != .opening else { return }
        onProgress?(snapshot.position, duration)
    }

    private func transition(to next: State) {
        guard state != next else { return }
        state = next
        onStateChanged?(next)
    }
}
