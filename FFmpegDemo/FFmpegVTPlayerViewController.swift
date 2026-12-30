import UIKit
import AVFoundation

/// 播放页面只负责布局、手势和状态显示。
final class FFmpegVTPlayerViewController: UIViewController {
    var urlString: String?
    private let player = FFmpegVTPlayer()
    private var isScrubbing = false

    /// 播放/暂停按钮
    private lazy var playPauseButton: UIButton = {
        let btn = UIButton(type: .system)
        btn.setTitle("暂停", for: .normal)
        btn.setTitleColor(.white, for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        btn.backgroundColor = UIColor(white: 0, alpha: 0.5)
        btn.layer.cornerRadius = 22
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.addTarget(self, action: #selector(playPauseTapped), for: .touchUpInside)
        return btn
    }()

    /// 进度条：可拖动 seek（拖动中只更新时间文本，松手后跳转）
    private lazy var progressSlider: UISlider = {
        let slider = UISlider()
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor(white: 1, alpha: 0.3)
        slider.isUserInteractionEnabled = true
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.addTarget(self, action: #selector(sliderTouchDown), for: .touchDown)
        slider.addTarget(self, action: #selector(sliderValueChanged), for: .valueChanged)
        slider.addTarget(self, action: #selector(sliderTouchUp),
                         for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return slider
    }()

    private lazy var currentTimeLabel: UILabel = {
        let label = UILabel()
        label.text = "00:00"
        label.textColor = .white
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    private lazy var durationLabel: UILabel = {
        let label = UILabel()
        label.text = "--:--"
        label.textColor = UIColor(white: 1, alpha: 0.7)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupLayer()
        // 先添加播放按钮，进度条约束要引用它的 topAnchor，必须在同一父视图后才能激活
        setupPlayPauseButton()
        setupProgressUI()
        progressSlider.isEnabled = false
        player.onStateChanged = { [weak self] state in self?.show(state) }
        player.onProgress = { [weak self] position, duration in
            self?.updateProgress(position: position, duration: duration)
        }
        player.open(urlString ?? "")
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        player.stop()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        player.displayLayer.frame = view.bounds
    }
}

// MARK: - 渲染层设置
private extension FFmpegVTPlayerViewController {
    func setupLayer() {
        player.displayLayer.frame = view.bounds
        player.displayLayer.videoGravity = .resizeAspect
        player.displayLayer.backgroundColor = UIColor.black.cgColor
        view.layer.addSublayer(player.displayLayer)
    }
}

// MARK: - 播放/暂停按钮
private extension FFmpegVTPlayerViewController {

    func setupPlayPauseButton() {
        view.addSubview(playPauseButton)
        NSLayoutConstraint.activate([
            playPauseButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            playPauseButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -20),
            playPauseButton.widthAnchor.constraint(equalToConstant: 88),
            playPauseButton.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    @objc func playPauseTapped() {
        switch player.state {
        case .openFailed, .readFailed: player.retry()
        case .ended: player.play()
        case .retrying, .idle: break
        default:
            if player.isPaused { player.play() } else { player.pause() }
        }
        show(player.state)
    }

    func show(_ state: FFmpegVTPlayer.State) {
        playPauseButton.isEnabled = state != .retrying && state != .idle
        progressSlider.isEnabled = player.duration > 0 && state != .retrying && state != .openFailed
        let title: String
        switch state {
        case .ended: title = "重播"
        case .openFailed, .readFailed: title = "重试"
        case .retrying: title = "重连中"
        default: title = player.isPaused ? "播放" : "暂停"
        }
        playPauseButton.setTitle(title, for: .normal)
    }
}

private extension FFmpegVTPlayerViewController {

    func setupProgressUI() {
        view.addSubview(progressSlider)
        view.addSubview(currentTimeLabel)
        view.addSubview(durationLabel)
        NSLayoutConstraint.activate([
            // 进度条在播放/暂停按钮上方
            progressSlider.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            progressSlider.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            progressSlider.bottomAnchor.constraint(equalTo: playPauseButton.topAnchor, constant: -12),
            // 当前时间 / 总时长在进度条上方两侧
            currentTimeLabel.leadingAnchor.constraint(equalTo: progressSlider.leadingAnchor),
            currentTimeLabel.bottomAnchor.constraint(equalTo: progressSlider.topAnchor, constant: -6),
            durationLabel.trailingAnchor.constraint(equalTo: progressSlider.trailingAnchor),
            durationLabel.bottomAnchor.constraint(equalTo: currentTimeLabel.bottomAnchor)
        ])
    }

    /// 拖动期间保留用户选择的位置。
    func updateProgress(position: Double, duration: Double) {
        guard !isScrubbing else { return }
        progressSlider.maximumValue = duration > 0 ? Float(duration) : 1
        durationLabel.text = duration > 0 ? Self.timeString(duration) : "--:--"
        progressSlider.value = Float(position)
        currentTimeLabel.text = Self.timeString(position)
    }

    static func timeString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Seek（进度条拖动）
private extension FFmpegVTPlayerViewController {

    @objc func sliderTouchDown() {
        isScrubbing = true
    }

    /// 拖动中只更新时间文本，不立即跳转，避免频繁 seek
    @objc func sliderValueChanged() {
        currentTimeLabel.text = Self.timeString(Double(progressSlider.value))
    }

    /// 松手后跳转，暂停时保留预览。
    @objc func sliderTouchUp() {
        guard isScrubbing else { return }
        isScrubbing = false
        let target = Double(progressSlider.value)
        currentTimeLabel.text = Self.timeString(target)
        player.seek(to: target)
    }
}
