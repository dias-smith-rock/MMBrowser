import UIKit
import AVFoundation
import MediaPlayer
import SnapKit

/// Glassmorphism floating mini-player matching the product mock.
final class CustomPipFloatingView: UIView {
    var onClose: (() -> Void)?
    var onReturnToPage: (() -> Void)?
    var onTogglePlay: (() -> Void)?
    var onSeekBy: ((TimeInterval) -> Void)?
    var onSeekToFraction: ((Double) -> Void)?
    var onFullscreen: (() -> Void)?
    var onPlaybackRate: ((Float) -> Void)?
    var onShuffle: ((Bool) -> Void)?
    var onRepeat: (() -> Void)?
    /// `nil` turns the sleep timer off; otherwise duration in seconds.
    var onSleepTimer: ((TimeInterval?) -> Void)?
    var onDockChanged: ((Bool) -> Void)?

    private let playerContainer = PlayerContainerView()
    var playerLayer: AVPlayerLayer { playerContainer.playerLayer }
    /// Frosted rim behind the video — separates the float from the page underneath.
    private let edgeFrost = EdgeFrostView()
    private let dimView = UIView()
    private let overlay = UIView()

    private let closeButton = GlassCircleButton(symbol: "xmark", pointSize: 12)
    private let returnButton = GlassCircleButton(symbol: "rectangle.on.rectangle", pointSize: 12)
    private let shuffleButton = GlassCircleButton(symbol: "shuffle", pointSize: 12, diameter: 28)
    private let repeatButton = GlassCircleButton(symbol: "repeat", pointSize: 12, diameter: 28)
    private let volumeTrack = GlassPillView()
    private let volumeFill = UIView()
    private let volumeIcon = UIImageView()
    private let hiddenVolumeView = MPVolumeView(frame: .zero)

    private let rewindButton = GlassCircleButton(symbol: "gobackward.10", pointSize: 16)
    private let playButton = GlassCircleButton(symbol: "pause.fill", pointSize: 20, diameter: 56)
    private let forwardButton = GlassCircleButton(symbol: "goforward.10", pointSize: 16)
    private let speedButton = GlassSpeedButton()
    private let sleepButton = GlassSleepButton()
    private var sleepTimerEndsAt: Date?

    private let progressPill = GlassPillView()
    private let progressFill = UIView()
    private let elapsedLabel = UILabel()
    private let remainingLabel = UILabel()
    private let fullscreenButton = GlassCircleButton(symbol: "arrow.up.left.and.arrow.down.right", pointSize: 12)

    private let edgeTab = UIButton(type: .system)

    private var panStart = CGPoint.zero
    private var dockPanStart = CGPoint.zero
    private var isScrubbing = false
    private var controlsVisible = true
    private var hideWorkItem: DispatchWorkItem?
    /// Compact float is too narrow for mid-side chrome beside ±10s / play.
    private var sideChromeStyle: SideChromeStyle = .compact
    private var transportChromeStyle: TransportChromeStyle?

    private enum SideChromeStyle { case compact, roomy }
    private enum TransportChromeStyle { case narrow, wide }
    private lazy var dockTabPan = UIPanGestureRecognizer(target: self, action: #selector(dockTabPanned(_:)))
    private var volumeObservation: NSKeyValueObservation?
    private var isUpdatingVolumeUI = false
    private(set) var isDocked = false
    private var dockSide: DockSide = .trailing
    private var restoredFrame: CGRect = .zero
    /// width / height from the current video (updated by controller).
    var videoAspect: CGFloat = 16.0 / 9.0
    /// Compact vs full-width float. Portrait video is always `.small`.
    private(set) var windowSize: CustomPipController.FloatingWindowSize = .small

    private enum DockSide { case leading, trailing }

    private let mediaClip = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Must stay unclipped so `edgeFrost` (UIVisualEffectView) can sample the page.
        backgroundColor = .clear
        isOpaque = false
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.18
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 4)

        mediaClip.backgroundColor = .black
        mediaClip.clipsToBounds = true
        mediaClip.layer.cornerRadius = 16
        mediaClip.isUserInteractionEnabled = false

        playerContainer.backgroundColor = .black
        playerLayer.videoGravity = .resizeAspectFill

        dimView.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        dimView.isUserInteractionEnabled = false

        overlay.backgroundColor = .clear
        overlay.isOpaque = false

        configureChrome()
        layoutChrome()
        setupGestures()
        setupVolume()
        scheduleHideControls()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        volumeObservation?.invalidate()
        hideWorkItem?.cancel()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !isDocked {
            restoredFrame = frame
            layer.shadowPath = UIBezierPath(
                roundedRect: bounds,
                cornerRadius: EdgeFrostView.outerRadius
            ).cgPath
        } else {
            layer.shadowPath = nil
            layer.shadowOpacity = 0
        }
        if !isDocked, layer.shadowOpacity < 0.01 {
            layer.shadowOpacity = 0.18
        }
        updateSideChromeLayoutIfNeeded()
        updateTransportChromeLayoutIfNeeded()
    }

    func attach(player: AVPlayer) {
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspectFill
    }

    func setPlaying(_ playing: Bool) {
        playButton.setSymbol(playing ? "pause.fill" : "play.fill", pointSize: 20)
    }

    func updateProgress(current: Double, duration: Double) {
        guard !isScrubbing, duration > 0.5, duration.isFinite else { return }
        let fraction = min(max(current / duration, 0), 1)
        let trackWidth = max(progressPill.bounds.width - 88, 1)
        progressFill.snp.updateConstraints { make in
            make.width.equalTo(trackWidth * fraction)
        }
        elapsedLabel.text = Self.formatTime(current)
        remainingLabel.text = "-\(Self.formatTime(max(duration - current, 0)))"
    }

    func undockIfNeeded() {
        guard isDocked else { return }
        expandFromDock(animated: true)
    }

    /// Keep the edge tab on-screen after a fold / Split View resize.
    func clampDockedFrame(in superview: UIView) {
        guard isDocked else { return }
        let tab = CGSize(width: DockTabStyle.width, height: DockTabStyle.height)
        var frame = CGRect(origin: .zero, size: tab)
        frame.origin.y = min(
            max(self.frame.midY - tab.height / 2, superview.safeAreaInsets.top + 8),
            superview.bounds.height - tab.height - superview.safeAreaInsets.bottom - 8
        )
        frame.origin.x = dockSide == .leading
            ? 0
            : superview.bounds.width - tab.width
        self.frame = frame
    }

    func setShuffleOn(_ on: Bool) {
        shuffleButton.setOn(on)
    }

    func setRepeatMode(_ mode: CustomPipPlaylistPlayerViewController.RepeatMode) {
        repeatButton.setSymbol(mode == .one ? "repeat.1" : "repeat", pointSize: 12)
        repeatButton.setOn(mode != .off)
        switch mode {
        case .off: repeatButton.accessibilityLabel = "Repeat off"
        case .all: repeatButton.accessibilityLabel = "Repeat all"
        case .one: repeatButton.accessibilityLabel = "Repeat one"
        }
    }

    func setDisplayedPlaybackRate(_ rate: Float) {
        speedButton.setRate(rate, notify: false)
    }

    func setSleepTimerEndDate(_ endsAt: Date?) {
        sleepTimerEndsAt = endsAt
        let remaining = PipSleepTimer.remaining(until: endsAt)
        sleepButton.setActive(remaining != nil)
        sleepButton.accessibilityLabel = remaining.map {
            "Sleep timer, \(PipSleepTimer.remainingLabel(for: $0))"
        } ?? "Sleep timer"
    }

    // MARK: - Setup

    private func configureChrome() {
        closeButton.accessibilityLabel = "Close".l10n
        returnButton.accessibilityLabel = "Playlist"
        shuffleButton.accessibilityLabel = "Shuffle".l10n
        repeatButton.accessibilityLabel = "Repeat all"
        rewindButton.accessibilityLabel = "Back 10 seconds"
        forwardButton.accessibilityLabel = "Forward 10 seconds"
        playButton.accessibilityLabel = "Play or pause"
        speedButton.accessibilityLabel = "Playback speed"
        sleepButton.accessibilityLabel = "Sleep timer"
        fullscreenButton.accessibilityLabel = "Full screen"

        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)
        returnButton.addTarget(self, action: #selector(returnTapped), for: .touchUpInside)
        shuffleButton.addTarget(self, action: #selector(shuffleTapped), for: .touchUpInside)
        repeatButton.addTarget(self, action: #selector(repeatTapped), for: .touchUpInside)
        shuffleButton.setOn(true)
        repeatButton.setOn(true)
        rewindButton.addTarget(self, action: #selector(rewindTapped), for: .touchUpInside)
        forwardButton.addTarget(self, action: #selector(forwardTapped), for: .touchUpInside)
        playButton.addTarget(self, action: #selector(playTapped), for: .touchUpInside)
        fullscreenButton.addTarget(self, action: #selector(fullscreenTapped), for: .touchUpInside)
        speedButton.onRateSelected = { [weak self] rate in
            self?.bumpControls()
            self?.onPlaybackRate?(rate)
        }
        sleepButton.configure(
            remainingProvider: { [weak self] in PipSleepTimer.remaining(until: self?.sleepTimerEndsAt) },
            handler: makeSleepTimerHandler()
        )

        volumeFill.backgroundColor = UIColor.white.withAlphaComponent(0.92)
        volumeFill.layer.cornerRadius = 3
        volumeIcon.image = UIImage(
            systemName: "speaker.wave.2.fill",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        )?.withRenderingMode(.alwaysTemplate)
        volumeIcon.tintColor = .white
        volumeIcon.contentMode = .scaleAspectFit

        progressFill.backgroundColor = UIColor.white.withAlphaComponent(0.95)
        progressFill.layer.cornerRadius = 2

        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        elapsedLabel.textColor = .white
        remainingLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        remainingLabel.textColor = .white
        elapsedLabel.text = "0:00"
        remainingLabel.text = "-0:00"

        hiddenVolumeView.isHidden = true
        hiddenVolumeView.alpha = 0.01
        hiddenVolumeView.showsRouteButton = false

        edgeTab.isHidden = true
        edgeTab.backgroundColor = DockTabStyle.fill
        edgeTab.layer.cornerRadius = DockTabStyle.cornerRadius
        edgeTab.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        edgeTab.tintColor = UIColor(white: 0.78, alpha: 1)
        edgeTab.accessibilityLabel = "Restore player"
        edgeTab.addTarget(self, action: #selector(edgeTabTapped), for: .touchUpInside)
        // Pan lives on the tab itself — the button otherwise eats touches and blocks drag.
        dockTabPan.cancelsTouchesInView = true
        edgeTab.addGestureRecognizer(dockTabPan)
        applyDockTabIcon(side: .trailing)
    }

    private func layoutChrome() {
        // Frost sits behind the video; a small inset lets the blurred rim show.
        addSubview(edgeFrost)
        addSubview(mediaClip)
        mediaClip.addSubview(playerContainer)
        mediaClip.addSubview(dimView)
        addSubview(overlay)
        addSubview(hiddenVolumeView)
        addSubview(edgeTab)

        overlay.addSubview(closeButton)
        overlay.addSubview(shuffleButton)
        overlay.addSubview(repeatButton)
        overlay.addSubview(volumeTrack)
        volumeTrack.addSubview(volumeFill)
        volumeTrack.addSubview(volumeIcon)
        overlay.addSubview(returnButton)

        overlay.addSubview(rewindButton)
        overlay.addSubview(playButton)
        overlay.addSubview(forwardButton)
        overlay.addSubview(speedButton)
        overlay.addSubview(sleepButton)

        overlay.addSubview(progressPill)
        progressPill.addSubview(elapsedLabel)
        progressPill.addSubview(progressFill)
        progressPill.addSubview(remainingLabel)
        overlay.addSubview(fullscreenButton)

        edgeFrost.snp.makeConstraints { $0.edges.equalToSuperview() }
        mediaClip.snp.makeConstraints { $0.edges.equalToSuperview().inset(EdgeFrostView.rimWidth) }
        playerContainer.snp.makeConstraints { $0.edges.equalToSuperview() }
        dimView.snp.makeConstraints { $0.edges.equalToSuperview() }
        overlay.snp.makeConstraints { $0.edges.equalTo(mediaClip) }
        hiddenVolumeView.snp.makeConstraints { make in
            make.leading.equalToSuperview().offset(-1000)
            make.size.equalTo(CGSize(width: 1, height: 1))
        }

        closeButton.snp.makeConstraints { make in
            make.leading.top.equalToSuperview().inset(10)
        }
        returnButton.snp.makeConstraints { make in
            make.trailing.top.equalToSuperview().inset(10)
        }
        shuffleButton.snp.makeConstraints { make in
            make.centerY.equalTo(closeButton)
            make.trailing.equalTo(overlay.snp.centerX).offset(-6)
        }
        repeatButton.snp.makeConstraints { make in
            make.centerY.equalTo(closeButton)
            make.leading.equalTo(overlay.snp.centerX).offset(6)
        }
        volumeTrack.snp.makeConstraints { make in
            make.centerY.equalTo(closeButton)
            make.centerX.equalToSuperview()
            make.height.equalTo(22)
            make.width.equalTo(72)
        }
        volumeIcon.snp.makeConstraints { make in
            make.trailing.equalToSuperview().inset(8)
            make.centerY.equalToSuperview()
            make.size.equalTo(12)
        }
        volumeFill.snp.makeConstraints { make in
            make.leading.equalToSuperview().inset(8)
            make.centerY.equalToSuperview()
            make.height.equalTo(4)
            make.width.equalTo(40)
        }

        playButton.snp.makeConstraints { make in
            make.center.equalToSuperview()
        }
        rewindButton.snp.makeConstraints { make in
            make.centerY.equalTo(playButton)
            make.trailing.equalTo(playButton.snp.leading).offset(-18)
        }
        forwardButton.snp.makeConstraints { make in
            make.centerY.equalTo(playButton)
            make.leading.equalTo(playButton.snp.trailing).offset(18)
        }

        fullscreenButton.snp.makeConstraints { make in
            make.trailing.bottom.equalToSuperview().inset(10)
        }
        applySideChromeLayout(style: .compact)
        elapsedLabel.snp.makeConstraints { make in
            make.leading.equalToSuperview().inset(10)
            make.centerY.equalToSuperview()
        }
        remainingLabel.snp.makeConstraints { make in
            make.trailing.equalToSuperview().inset(10)
            make.centerY.equalToSuperview()
        }
        progressFill.snp.makeConstraints { make in
            make.leading.equalTo(elapsedLabel.snp.trailing).offset(8)
            make.centerY.equalToSuperview()
            make.height.equalTo(3)
            make.width.equalTo(20)
        }

        edgeTab.snp.makeConstraints { $0.edges.equalToSuperview() }
    }

    private func updateTransportChromeLayoutIfNeeded() {
        let style: TransportChromeStyle = bounds.width < 260 ? .narrow : .wide
        guard style != transportChromeStyle else { return }
        transportChromeStyle = style
        volumeTrack.isHidden = style == .narrow
        switch style {
        case .narrow:
            shuffleButton.snp.remakeConstraints { make in
                make.centerY.equalTo(closeButton)
                make.trailing.equalTo(overlay.snp.centerX).offset(-6)
            }
            repeatButton.snp.remakeConstraints { make in
                make.centerY.equalTo(closeButton)
                make.leading.equalTo(overlay.snp.centerX).offset(6)
            }
        case .wide:
            shuffleButton.snp.remakeConstraints { make in
                make.centerY.equalTo(closeButton)
                make.leading.equalTo(closeButton.snp.trailing).offset(8)
            }
            repeatButton.snp.remakeConstraints { make in
                make.centerY.equalTo(closeButton)
                make.trailing.equalTo(returnButton.snp.leading).offset(-8)
            }
        }
    }

    private func applyDockTabIcon(side: DockSide) {
        let name = side == .leading ? "chevron.right" : "chevron.left"
        edgeTab.setImage(
            UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)),
            for: .normal
        )
    }

    private func preferredSideChromeStyle() -> SideChromeStyle {
        // Small float max width is 300; mid-side speed/sleep collide with ±10s there.
        // Roomy mid-side layout is for the large landscape float only.
        if windowSize == .large, bounds.width >= 320 {
            return .roomy
        }
        return .compact
    }

    private func updateSideChromeLayoutIfNeeded() {
        let style = preferredSideChromeStyle()
        guard style != sideChromeStyle else { return }
        sideChromeStyle = style
        applySideChromeLayout(style: style)
    }

    private func applySideChromeLayout(style: SideChromeStyle) {
        switch style {
        case .compact:
            // Keep mid row for transport only; park speed / sleep on the bottom chrome.
            speedButton.snp.remakeConstraints { make in
                make.leading.equalToSuperview().inset(10)
                make.centerY.equalTo(fullscreenButton)
            }
            sleepButton.snp.remakeConstraints { make in
                make.trailing.equalToSuperview().inset(10)
                make.bottom.equalTo(fullscreenButton.snp.top).offset(-8)
            }
            progressPill.snp.remakeConstraints { make in
                make.leading.equalTo(speedButton.snp.trailing).offset(8)
                make.trailing.equalTo(fullscreenButton.snp.leading).offset(-8)
                make.centerY.equalTo(fullscreenButton)
                make.height.equalTo(22)
            }
        case .roomy:
            speedButton.snp.remakeConstraints { make in
                make.leading.equalToSuperview().inset(10)
                make.centerY.equalToSuperview()
            }
            sleepButton.snp.remakeConstraints { make in
                make.trailing.equalToSuperview().inset(10)
                make.centerY.equalToSuperview()
            }
            progressPill.snp.remakeConstraints { make in
                make.leading.equalToSuperview().inset(10)
                make.trailing.equalTo(fullscreenButton.snp.leading).offset(-8)
                make.centerY.equalTo(fullscreenButton)
                make.height.equalTo(22)
            }
        }
    }

    private func setupGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(contentTapped))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        addGestureRecognizer(tap)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(contentDoubleTapped))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        addGestureRecognizer(doubleTap)
        // Single-tap chrome toggle waits so double-tap can win.
        tap.require(toFail: doubleTap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        pan.delegate = self
        addGestureRecognizer(pan)

        let volumePan = UIPanGestureRecognizer(target: self, action: #selector(volumePanned(_:)))
        volumeTrack.addGestureRecognizer(volumePan)
        volumeTrack.isUserInteractionEnabled = true

        let progressPan = UIPanGestureRecognizer(target: self, action: #selector(progressPanned(_:)))
        progressPill.addGestureRecognizer(progressPan)
        let progressTap = UITapGestureRecognizer(target: self, action: #selector(progressTapped(_:)))
        progressPill.addGestureRecognizer(progressTap)
        progressPill.isUserInteractionEnabled = true
    }

    private func setupVolume() {
        let session = AVAudioSession.sharedInstance()
        applyVolumeUI(session.outputVolume)
        volumeObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let value = change.newValue else { return }
            DispatchQueue.main.async {
                self?.applyVolumeUI(value)
            }
        }
    }

    // MARK: - Controls visibility

    private func setControlsVisible(_ visible: Bool, animated: Bool) {
        controlsVisible = visible
        let apply = {
            self.overlay.isHidden = !visible
            self.dimView.isHidden = !visible
            self.overlay.alpha = visible ? 1 : 0
            self.dimView.alpha = visible ? 1 : 0
        }
        if animated {
            if visible {
                overlay.isHidden = false
                dimView.isHidden = false
                overlay.alpha = 0
                dimView.alpha = 0
            }
            UIView.animate(withDuration: 0.2, animations: {
                self.overlay.alpha = visible ? 1 : 0
                self.dimView.alpha = visible ? 1 : 0
            }, completion: { _ in
                if !visible {
                    self.overlay.isHidden = true
                    self.dimView.isHidden = true
                }
            })
        } else {
            apply()
        }
        if visible { scheduleHideControls() }
    }

    private func scheduleHideControls() {
        hideWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.setControlsVisible(false, animated: true)
        }
        hideWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
    }

    private func bumpControls() {
        // Keep overlay up while interacting — never toggle off mid-tap.
        hideWorkItem?.cancel()
        if controlsVisible {
            overlay.isHidden = false
            overlay.alpha = 1
            dimView.isHidden = false
            dimView.alpha = 1
            scheduleHideControls()
        } else {
            setControlsVisible(true, animated: true)
        }
    }

    // MARK: - Actions

    @objc private func contentTapped() {
        guard !isDocked else {
            expandFromDock(animated: true)
            return
        }
        setControlsVisible(!controlsVisible, animated: true)
    }

    @objc private func contentDoubleTapped() {
        guard !isDocked else { return }
        // Portrait video has no large window.
        guard videoAspect >= 1 else { return }
        let next: CustomPipController.FloatingWindowSize = windowSize == .small ? .large : .small
        setWindowSize(next, animated: true)
    }

    func setWindowSize(_ size: CustomPipController.FloatingWindowSize, animated: Bool) {
        let resolved: CustomPipController.FloatingWindowSize = videoAspect < 1 ? .small : size
        let sizeChanged = resolved != windowSize
        windowSize = resolved
        guard sizeChanged || animated else { return }
        applyWindowSize(animated: animated && (sizeChanged || videoAspect >= 1))
    }

    /// Apply persisted size/frame without rewriting the remembered layout.
    func applyRememberedLayout(size: CustomPipController.FloatingWindowSize, frame: CGRect) {
        windowSize = videoAspect < 1 ? .small : size
        self.frame = frame
        layoutIfNeeded()
    }

    func applyWindowSize(animated: Bool) {
        guard let superview, !isDocked else { return }
        if videoAspect < 1 { windowSize = .small }
        let next = CustomPipController.preferredFloatingFrame(
            aspect: videoAspect,
            in: superview,
            size: windowSize,
            preservingCenter: center
        )
        let apply = {
            self.frame = next
            self.layoutIfNeeded()
        }
        let finish = { [weak self] in
            self?.rememberLayoutIfNeeded()
        }
        if animated {
            UIView.animate(
                withDuration: 0.42,
                delay: 0,
                usingSpringWithDamping: 0.86,
                initialSpringVelocity: 0.4,
                options: [.beginFromCurrentState, .allowUserInteraction],
                animations: apply,
                completion: { _ in finish() }
            )
        } else {
            apply()
            finish()
        }
        bumpControls()
    }

    private func rememberLayoutIfNeeded() {
        guard let superview, !isDocked else { return }
        // Portrait chrome is always small — don't overwrite a landscape large preference.
        let sizeToStore: CustomPipController.FloatingWindowSize? = videoAspect < 1 ? nil : windowSize
        CustomPipController.rememberFloatingLayout(
            frame: frame,
            size: sizeToStore,
            in: superview
        )
    }

    @objc private func closeTapped() {
        bumpControls()
        onClose?()
    }

    @objc private func returnTapped() {
        bumpControls()
        onReturnToPage?()
    }

    @objc private func shuffleTapped() {
        bumpControls()
        onShuffle?(!shuffleButton.isOn)
    }

    @objc private func repeatTapped() {
        bumpControls()
        onRepeat?()
    }

    @objc private func playTapped() {
        bumpControls()
        onTogglePlay?()
    }

    @objc private func rewindTapped() {
        bumpControls()
        onSeekBy?(-10)
    }

    @objc private func forwardTapped() {
        bumpControls()
        onSeekBy?(10)
    }

    @objc private func fullscreenTapped() {
        bumpControls()
        onFullscreen?()
    }

    private func makeSleepTimerHandler() -> GlassSleepButton.Handler {
        { [weak self] action in
            guard let self else { return }
            self.bumpControls()
            switch action {
            case .off:
                self.onSleepTimer?(nil)
            case .preset(let minutes):
                self.onSleepTimer?(TimeInterval(minutes * 60))
            case .custom:
                DispatchQueue.main.async { self.presentCustomSleepTimer() }
            }
        }
    }

    private func presentCustomSleepTimer() {
        guard let presenter = nearestViewController() else { return }
        let alert = UIAlertController(
            title: "Custom Sleep Timer",
            message: "Enter minutes until playback pauses.",
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.keyboardType = .numberPad
            field.placeholder = "Minutes"
            field.textAlignment = .center
        }
        alert.addAction(UIAlertAction(title: "Cancel".l10n, style: .cancel))
        alert.addAction(UIAlertAction(title: "Start", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let raw = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let minutes = Int(raw), minutes > 0 else { return }
            let clamped = min(minutes, PipSleepTimer.maxCustomMinutes)
            self.onSleepTimer?(TimeInterval(clamped * 60))
        })
        presenter.present(alert, animated: true)
    }

    private func nearestViewController() -> UIViewController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let vc = current as? UIViewController { return vc }
            responder = current.next
        }
        return window?.rootViewController
    }

    @objc private func edgeTabTapped() {
        expandFromDock(animated: true)
    }

    // MARK: - Drag / dock

    @objc private func dockTabPanned(_ gesture: UIPanGestureRecognizer) {
        guard isDocked, let superview else { return }
        let translation = gesture.translation(in: superview)
        let velocity = gesture.velocity(in: superview)
        let halfH = DockTabStyle.height / 2
        let top = halfH + superview.safeAreaInsets.top + 4
        let bottom = superview.bounds.height - halfH - superview.safeAreaInsets.bottom - 4

        switch gesture.state {
        case .began:
            dockPanStart = center
        case .changed:
            let y = min(max(dockPanStart.y + translation.y, top), bottom)
            // Follow finger horizontally while dragging so user can pull inward or cross sides.
            var x = dockPanStart.x + translation.x
            x = min(max(x, DockTabStyle.width / 2), superview.bounds.width - DockTabStyle.width / 2)
            center = CGPoint(x: x, y: y)
        case .ended, .cancelled:
            let y = min(max(center.y, top), bottom)

            // Strong inward fling restores the player.
            let inward = (dockSide == .leading && (velocity.x > 650 || translation.x > 56))
                || (dockSide == .trailing && (velocity.x < -650 || translation.x < -56))
            if inward {
                expandFromDock(animated: true)
                return
            }

            // Snap to nearer screen edge (allows dragging to the opposite side).
            let preferLeading = center.x < superview.bounds.midX
            let newSide: DockSide = preferLeading ? .leading : .trailing
            if newSide != dockSide {
                dockSide = newSide
                applyDockTabIcon(side: newSide)
                switch newSide {
                case .leading:
                    edgeTab.layer.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
                case .trailing:
                    edgeTab.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
                }
            }
            let snapX = newSide == .leading
                ? DockTabStyle.width / 2
                : superview.bounds.width - DockTabStyle.width / 2
            UIView.animate(withDuration: 0.22, delay: 0, options: .curveEaseOut) {
                self.center = CGPoint(x: snapX, y: y)
            }
        default:
            break
        }
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        guard let superview, !isDocked else { return }
        let translation = gesture.translation(in: superview)
        let velocity = gesture.velocity(in: superview)

        // Don't drag when interacting with progress.
        let loc = gesture.location(in: self)
        if progressPill.frame.insetBy(dx: -4, dy: -6).contains(loc), gesture.state == .began {
            return
        }

        switch gesture.state {
        case .began:
            panStart = center
            bumpControls()
        case .changed:
            var next = CGPoint(x: panStart.x + translation.x, y: panStart.y + translation.y)
            let halfH = bounds.height / 2
            let top = halfH + superview.safeAreaInsets.top + 4
            let bottom = superview.bounds.height - halfH - superview.safeAreaInsets.bottom - 4
            next.y = min(max(next.y, top), bottom)
            // Allow X past edges so user can fling to dock.
            center = next
        case .ended, .cancelled:
            maybeDock(velocityX: velocity.x, in: superview)
        default:
            break
        }
    }

    private func maybeDock(velocityX: CGFloat, in superview: UIView) {
        let midX = superview.bounds.midX
        let leadingThreshold = bounds.width * 0.35
        let trailingThreshold = superview.bounds.width - bounds.width * 0.35
        let flingLeading = velocityX < -800
        let flingTrailing = velocityX > 800
        let nearLeading = frame.maxX < leadingThreshold || center.x < midX * 0.45
        let nearTrailing = frame.minX > trailingThreshold || center.x > superview.bounds.width * 0.78

        if flingLeading || (nearLeading && velocityX <= 0) {
            collapseToDock(side: .leading, in: superview)
            return
        }
        if flingTrailing || (nearTrailing && velocityX >= 0) {
            collapseToDock(side: .trailing, in: superview)
            return
        }

        // Snap inside safe bounds.
        var frame = self.frame
        let inset: CGFloat = 8
        frame.origin.x = min(max(frame.origin.x, inset), superview.bounds.width - frame.width - inset)
        frame.origin.y = min(
            max(frame.origin.y, superview.safeAreaInsets.top + inset),
            superview.bounds.height - frame.height - superview.safeAreaInsets.bottom - inset
        )
        UIView.animate(withDuration: 0.25, delay: 0, options: .curveEaseOut) {
            self.frame = frame
        } completion: { [weak self] _ in
            self?.rememberLayoutIfNeeded()
        }
        restoredFrame = frame
        rememberLayoutIfNeeded()
    }

    private func collapseToDock(side: DockSide, in superview: UIView) {
        restoredFrame = frame
        // Persist the pre-dock float position/size for the next open.
        let sizeToStore: CustomPipController.FloatingWindowSize? = videoAspect < 1 ? nil : windowSize
        CustomPipController.rememberFloatingLayout(
            frame: frame,
            size: sizeToStore,
            in: superview
        )
        dockSide = side
        isDocked = true
        setControlsVisible(false, animated: true)

        // Fixed dock handle — never inherits player width/height.
        let tab = CGSize(width: DockTabStyle.width, height: DockTabStyle.height)
        var docked = CGRect(origin: .zero, size: tab)
        let midY = frame.midY
        docked.origin.y = min(
            max(midY - tab.height / 2, superview.safeAreaInsets.top + 8),
            superview.bounds.height - tab.height - superview.safeAreaInsets.bottom - 8
        )
        switch side {
        case .leading:
            docked.origin.x = 0
            edgeTab.layer.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        case .trailing:
            docked.origin.x = superview.bounds.width - tab.width
            edgeTab.layer.maskedCorners = [.layerMinXMinYCorner, .layerMinXMaxYCorner]
        }
        applyDockTabIcon(side: side)
        edgeTab.backgroundColor = DockTabStyle.fill
        edgeTab.layer.cornerRadius = DockTabStyle.cornerRadius
        edgeTab.snp.remakeConstraints { $0.edges.equalToSuperview() }
        // Morph: keep video visible, fade it out while the tab fades in.
        edgeTab.isHidden = false
        edgeTab.alpha = 0
        mediaClip.isHidden = false
        mediaClip.alpha = 1
        // Don't fade UIVisualEffectView — hide rim without alpha.
        edgeFrost.isHidden = true
        overlay.isHidden = true

        UIView.animate(
            withDuration: 0.48,
            delay: 0,
            usingSpringWithDamping: 0.84,
            initialSpringVelocity: 0.35,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.frame = docked
            self.layoutIfNeeded()
            self.mediaClip.alpha = 0
            self.dimView.alpha = 0
            self.edgeTab.alpha = 1
            self.layer.shadowOpacity = 0
        } completion: { finished in
            guard finished || self.isDocked else { return }
            self.mediaClip.isHidden = true
            self.mediaClip.alpha = 1
            self.dimView.isHidden = true
            self.onDockChanged?(true)
        }
    }

    private func expandFromDock(animated: Bool) {
        guard isDocked, let superview else { return }
        isDocked = false
        // Restore using current small/large mode; keep Y near the dock tab.
        var target = CustomPipController.preferredFloatingFrame(
            aspect: videoAspect,
            in: superview,
            size: windowSize,
            preservingCenter: CGPoint(x: superview.bounds.midX, y: frame.midY)
        )
        if restoredFrame.width > 10, restoredFrame.height > 10, windowSize == .small {
            // Prefer last small-window position when returning from dock.
            target = restoredFrame
            let preferY = frame.midY - target.height / 2
            let inset: CGFloat = 8
            target.origin.x = min(max(target.origin.x, inset), superview.bounds.width - target.width - inset)
            target.origin.y = min(
                max(preferY, superview.safeAreaInsets.top + inset),
                superview.bounds.height - target.height - superview.safeAreaInsets.bottom - inset
            )
        }

        let rememberAfterExpand = { [weak self] in
            self?.rememberLayoutIfNeeded()
        }

        // Reveal video under the tab, then grow out from the edge.
        mediaClip.isHidden = false
        mediaClip.alpha = 0
        edgeFrost.isHidden = false
        dimView.isHidden = false
        dimView.alpha = 0
        overlay.isHidden = false
        overlay.alpha = 0
        edgeTab.isHidden = false
        edgeTab.alpha = 1

        let apply = {
            self.frame = target
            self.layoutIfNeeded()
            self.mediaClip.alpha = 1
            self.dimView.alpha = 1
            self.overlay.alpha = 1
            self.edgeTab.alpha = 0
            self.layer.shadowOpacity = 0.18
        }
        if animated {
            UIView.animate(
                withDuration: 0.5,
                delay: 0,
                usingSpringWithDamping: 0.82,
                initialSpringVelocity: 0.45,
                options: [.allowUserInteraction, .beginFromCurrentState],
                animations: apply
            ) { finished in
                rememberAfterExpand()
                guard finished || !self.isDocked else { return }
                self.edgeTab.isHidden = true
                self.edgeTab.alpha = 1
                self.controlsVisible = true
                self.scheduleHideControls()
                self.onDockChanged?(false)
            }
        } else {
            apply()
            edgeTab.isHidden = true
            edgeTab.alpha = 1
            controlsVisible = true
            scheduleHideControls()
            onDockChanged?(false)
            rememberAfterExpand()
        }
    }

    // MARK: - Volume / progress gestures

    @objc private func volumePanned(_ gesture: UIPanGestureRecognizer) {
        bumpControls()
        let x = gesture.location(in: volumeTrack).x
        let usable = max(volumeTrack.bounds.width - 36, 1)
        let fraction = min(max((x - 8) / usable, 0), 1)
        setSystemVolume(Float(fraction))
        applyVolumeUI(Float(fraction))
    }

    @objc private func progressPanned(_ gesture: UIPanGestureRecognizer) {
        bumpControls()
        let fraction = progressFraction(at: gesture.location(in: progressPill))
        switch gesture.state {
        case .began:
            isScrubbing = true
        case .changed:
            applyProgressFill(fraction)
        case .ended, .cancelled:
            isScrubbing = false
            onSeekToFraction?(fraction)
        default:
            break
        }
    }

    @objc private func progressTapped(_ gesture: UITapGestureRecognizer) {
        bumpControls()
        let fraction = progressFraction(at: gesture.location(in: progressPill))
        applyProgressFill(fraction)
        onSeekToFraction?(fraction)
    }

    private func progressFraction(at point: CGPoint) -> Double {
        let leading = elapsedLabel.frame.maxX + 8
        let trailing = remainingLabel.frame.minX - 8
        let width = max(trailing - leading, 1)
        return min(max(Double((point.x - leading) / width), 0), 1)
    }

    private func applyProgressFill(_ fraction: Double) {
        let trackWidth = max(progressPill.bounds.width - 88, 1)
        progressFill.snp.updateConstraints { make in
            make.width.equalTo(trackWidth * fraction)
        }
        layoutIfNeeded()
    }

    private func applyVolumeUI(_ value: Float) {
        guard !isUpdatingVolumeUI else { return }
        let usable = max(volumeTrack.bounds.width - 36, 1)
        let width = max(CGFloat(value) * usable, 4)
        volumeFill.snp.updateConstraints { make in
            make.width.equalTo(width)
        }
        let symbol: String
        if value < 0.01 { symbol = "speaker.slash.fill" }
        else if value < 0.4 { symbol = "speaker.wave.1.fill" }
        else { symbol = "speaker.wave.2.fill" }
        volumeIcon.image = UIImage(
            systemName: symbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        )?.withRenderingMode(.alwaysTemplate)
        volumeIcon.tintColor = .white
    }

    private func setSystemVolume(_ value: Float) {
        isUpdatingVolumeUI = true
        defer { isUpdatingVolumeUI = false }
        // Drive the private slider inside MPVolumeView.
        for view in hiddenVolumeView.subviews {
            if let slider = view as? UISlider {
                slider.value = value
                return
            }
        }
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = max(Int(seconds.rounded(.down)), 0)
        let m = total / 60
        let s = total % 60
        return String(format: "%d:%02d", m, s)
    }
}

extension CustomPipFloatingView: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        // Don't toggle chrome when tapping buttons / sliders.
        if gestureRecognizer is UITapGestureRecognizer {
            var view: UIView? = touch.view
            while let current = view {
                if current is UIControl { return false }
                if current === volumeTrack || current === progressPill { return false }
                if current === overlay && touch.view !== overlay && touch.view !== dimView {
                    // Touches on chrome subviews of overlay are handled above.
                }
                view = current.superview
                if current === self { break }
            }
        }

        guard gestureRecognizer is UIPanGestureRecognizer else { return true }
        let point = touch.location(in: self)
        // Progress scrubber owns its own pan — exclude from window drag.
        if progressPill.frame.insetBy(dx: -6, dy: -8).contains(point) { return false }
        if volumeTrack.frame.insetBy(dx: -4, dy: -4).contains(point) { return false }
        if touch.view is UIControl { return false }
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }
}

// MARK: - Dock tab (fixed size)

private enum DockTabStyle {
    static let width: CGFloat = 22
    static let height: CGFloat = 56
    static let cornerRadius: CGFloat = 11
    static let fill = UIColor(white: 0.22, alpha: 1)
}

// MARK: - Edge frost rim

/// Rounded frosted plate behind the video. Video is inset so a thin blurred rim
/// samples the webpage and separates the float from page content.
private final class EdgeFrostView: UIView {
    static let rimWidth: CGFloat = 1.5
    static let outerRadius: CGFloat = 18

    private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        // Round only the effect view — never mask this wrapper (breaks blur).
        blurView.layer.cornerRadius = Self.outerRadius
        blurView.clipsToBounds = true
        blurView.contentView.backgroundColor = UIColor.white.withAlphaComponent(0.04)
        addSubview(blurView)
        blurView.snp.makeConstraints { $0.edges.equalToSuperview() }
    }

    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Player layer host

/// Backing layer is `AVPlayerLayer` so video always matches view bounds
/// (manual `frame = bounds` breaks after `AVPictureInPictureController` attaches).
private final class PlayerContainerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspectFill
    }

    required init?(coder: NSCoder) { fatalError() }
}

// MARK: - Chrome helpers

private enum PipChromeStyle {
    static let fill = UIColor.white.withAlphaComponent(0.35)
}

/// Translucent pill track (no blur).
private final class GlassPillView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = PipChromeStyle.fill
        clipsToBounds = true
        layer.cornerRadius = 11
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Circular sleep-timer control — tap opens duration menu.
private final class GlassSleepButton: UIButton {
    enum Action {
        case off
        case preset(minutes: Int)
        case custom
    }

    typealias Handler = (Action) -> Void
    private let diameter: CGFloat

    init(diameter: CGFloat = 40) {
        self.diameter = diameter
        super.init(frame: .zero)
        isOpaque = false
        var config = UIButton.Configuration.plain()
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        config.baseForegroundColor = .white
        configuration = config
        backgroundColor = PipChromeStyle.fill
        clipsToBounds = true
        layer.cornerRadius = diameter / 2
        tintColor = .white
        // Keep a true circle — title/image must not stretch width.
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.required, for: .vertical)
        snp.makeConstraints { make in
            make.width.height.equalTo(diameter)
        }
        showsMenuAsPrimaryAction = true
        setActive(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    func setActive(_ active: Bool) {
        let name = active ? "moon.zzz.fill" : "moon.zzz"
        // Fit moon.zzz inside the circle with padding from contentInsets.
        let pointSize = max(15, diameter * 0.40)
        var config = configuration ?? .plain()
        config.image = UIImage(
            systemName: name,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        )
        config.baseForegroundColor = .white
        configuration = config
    }

    func configure(remainingProvider: @escaping () -> TimeInterval?, handler: @escaping Handler) {
        menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { completion in
                completion(Self.makeActions(remaining: remainingProvider(), handler: handler))
            }
        ])
    }

    private static func makeActions(remaining: TimeInterval?, handler: @escaping Handler) -> [UIMenuElement] {
        var items: [UIMenuElement] = []
        if let remaining {
            items.append(UIAction(
                title: "Turn Off · \(PipSleepTimer.remainingLabel(for: remaining))",
                attributes: .destructive
            ) { _ in handler(.off) })
        }
        for preset in PipSleepTimer.presets {
            items.append(UIAction(title: preset.title) { _ in
                handler(.preset(minutes: preset.minutes))
            })
        }
        items.append(UIAction(title: "Custom…") { _ in handler(.custom) })
        return items
    }
}

/// Circular speed control — tap opens rate menu.
private final class GlassSpeedButton: UIButton {
    static let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    var onRateSelected: ((Float) -> Void)?
    private var currentRate: Float = 1.0
    private let diameter: CGFloat

    init(diameter: CGFloat = 40) {
        self.diameter = diameter
        super.init(frame: .zero)
        isOpaque = false
        var config = UIButton.Configuration.plain()
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
        config.baseForegroundColor = .white
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .systemFont(ofSize: 11, weight: .bold)
            out.foregroundColor = .white
            return out
        }
        configuration = config
        backgroundColor = PipChromeStyle.fill
        clipsToBounds = true
        layer.cornerRadius = diameter / 2
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setContentHuggingPriority(.required, for: .vertical)
        snp.makeConstraints { make in
            make.width.height.equalTo(diameter)
        }
        showsMenuAsPrimaryAction = true
        setRate(1.0, notify: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Re-assert circle if Auto Layout briefly changes bounds.
        layer.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    func setRate(_ rate: Float, notify: Bool) {
        currentRate = rate
        var config = configuration ?? .plain()
        config.title = Self.label(for: rate)
        config.baseForegroundColor = .white
        configuration = config
        menu = makeMenu()
        if notify { onRateSelected?(rate) }
    }

    private func makeMenu() -> UIMenu {
        let actions = Self.rates.map { rate -> UIAction in
            let selected = abs(rate - currentRate) < 0.01
            return UIAction(
                title: Self.label(for: rate),
                state: selected ? .on : .off
            ) { [weak self] _ in
                self?.setRate(rate, notify: true)
            }
        }
        return UIMenu(title: "Playback Speed", options: .singleSelection, children: actions)
    }

    static func label(for rate: Float) -> String {
        // 1.0x / 2.0x style for one-decimal rates; keep 0.75x / 1.25x at two decimals.
        let tenths = Double(rate) * 10
        if abs(tenths - tenths.rounded()) < 0.01 {
            return String(format: "%.1fx", rate)
        }
        return String(format: "%.2fx", rate)
    }
}

/// Circular translucent control (no blur).
private final class GlassCircleButton: UIControl {
    private let iconView = UIImageView()
    private var pointSize: CGFloat
    private var showsOnState = false
    private static let onTint = UIColor(red: 0.98, green: 0.45, blue: 0.09, alpha: 1)

    init(symbol: String, pointSize: CGFloat, diameter: CGFloat = 32) {
        self.pointSize = pointSize
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = PipChromeStyle.fill
        clipsToBounds = true
        layer.cornerRadius = diameter / 2

        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .white
        iconView.isUserInteractionEnabled = false

        addSubview(iconView)
        iconView.snp.makeConstraints { make in
            make.center.equalToSuperview()
            make.width.height.equalTo(diameter * 0.46)
        }
        snp.makeConstraints { $0.size.equalTo(diameter) }
        setSymbol(symbol, pointSize: pointSize)

        addTarget(self, action: #selector(touchDown), for: .touchDown)
        addTarget(self, action: #selector(touchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
    }

    required init?(coder: NSCoder) { fatalError() }

    func setSymbol(_ name: String, pointSize: CGFloat = 16) {
        self.pointSize = pointSize
        let config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .bold)
        iconView.image = UIImage(systemName: name, withConfiguration: config)?
            .withRenderingMode(.alwaysTemplate)
        iconView.tintColor = showsOnState ? Self.onTint : .white
    }

    var isOn: Bool { showsOnState }

    func setOn(_ on: Bool) {
        showsOnState = on
        iconView.tintColor = on ? Self.onTint : .white
    }

    @objc private func touchDown() {
        iconView.alpha = 0.65
    }

    @objc private func touchUp() {
        iconView.alpha = 1
    }
}
