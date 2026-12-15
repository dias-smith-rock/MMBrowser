import UIKit
import AVFoundation
import WebKit
import SnapKit

/// Built-in playback page: the current video on top, transport controls, then the playlist.
final class CustomPipPlaylistPlayerViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    struct Track: Equatable {
        let videoId: String
        var title: String
        var author: String
        var durationText: String
        var thumbnailURL: URL?
    }

    enum RepeatMode {
        case off
        case all
        case one
    }

    var onDismiss: (() -> Void)?
    var onTogglePlay: (() -> Void)?
    var onReplay: (() -> Void)?
    var onPlayTrack: ((Track) -> Void)?
    var onSeekBy: ((TimeInterval) -> Void)?
    var onSeekToFraction: ((Double) -> Void)?
    var onPlaybackRate: ((Float) -> Void)?
    var onShuffleChange: ((Bool) -> Void)?
    var onRepeatCycle: (() -> Void)?
    var onFullscreen: (() -> Void)?
    /// `nil` turns the sleep timer off; otherwise duration in seconds.
    var onSleepTimer: ((TimeInterval?) -> Void)?
    /// Current song title or cover changed. The system Now Playing info reads this.
    var onNowPlayingSnapshotChange: (() -> Void)?

    private let player: AVPlayer
    private let initialTitle: String
    private let currentSongTitle: String?
    private weak var sourceWebView: WKWebView?
    /// When set, the list is this album only and the current page is not scraped.
    private let albumPlaylistId: String?
    private let playerLayer = AVPlayerLayer()
    private let videoContainer = UIView()
    private let minimizeButton = UIButton(type: .system)
    private let videoOverlay = UIView()
    private let speedButton = UIButton(type: .system)
    private let sleepButton = UIButton(type: .system)
    private var sleepTimerEndsAt: Date?
    private let fullscreenButton = UIButton(type: .system)
    private let rewind10Button = UIButton(type: .system)
    private let overlayPreviousButton = UIButton(type: .system)
    private let overlayPlayButton = UIButton(type: .system)
    private let overlayNextButton = UIButton(type: .system)
    private let forward30Button = UIButton(type: .system)
    private let elapsedLabel = UILabel()
    private let durationLabel = UILabel()
    private let progressSlider = ThinProgressSlider()
    private let titleLabel = UILabel()
    private let moreButton = UIButton(type: .system)
    private let shuffleButton = UIButton(type: .custom)
    private let previousButton = UIButton(type: .custom)
    private let playButton = UIButton(type: .custom)
    private let nextButton = UIButton(type: .custom)
    private let repeatButton = UIButton(type: .custom)
    private let countLabel = UILabel()
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let resolvingIndicator = UIActivityIndicatorView(style: .medium)

    private var tracks: [Track] = []
    private var currentVideoId: String?
    private var shuffleOn: Bool
    private var repeatMode: RepeatMode
    private var history: [String] = []
    /// Next song chosen for this track, so prefetch and autoplay use the same id.
    private var plannedNextId: String?
    private var warmedNextId: String?
    private var refreshedNextId: String?
    private var playbackRate: Float
    private let accentColor: UIColor
    private let libraryContainerID: UUID?
    private let savesToMySongs: Bool
    private var rateObservation: NSKeyValueObservation?
    private var didNotifyDismiss = false
    private var overlayVisible = false
    private var isScrubbing = false
    private var knownDuration: TimeInterval = 0
    private var overlayHideWork: DispatchWorkItem?
    /// The list was reloaded and still needs to bring the current song fully on screen.
    private var needsScrollToCurrent = false
    private static let speedRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    private static let accent = UIColor(red: 0.98, green: 0.45, blue: 0.09, alpha: 1)

    init(
        player: AVPlayer,
        title: String,
        currentSongTitle: String?,
        currentVideoId: String?,
        playbackRate: Float,
        shuffleOn: Bool = true,
        repeatMode: RepeatMode = .all,
        webView: WKWebView?,
        albumPlaylistId: String? = nil,
        accentColor: UIColor,
        libraryContainerID: UUID?,
        savesToMySongs: Bool
    ) {
        self.player = player
        self.initialTitle = title
        self.currentSongTitle = currentSongTitle
        self.currentVideoId = currentVideoId
        self.playbackRate = playbackRate
        self.shuffleOn = shuffleOn
        self.repeatMode = repeatMode
        self.sourceWebView = webView
        self.albumPlaylistId = albumPlaylistId
        self.accentColor = accentColor
        self.libraryContainerID = libraryContainerID
        self.savesToMySongs = savesToMySongs
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .coverVertical
    }

    required init?(coder: NSCoder) { fatalError() }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override var shouldAutorotate: Bool { false }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        PlatformSupport.isMacInterface ? .all : .portrait
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        playerLayer.player = player
        didNotifyDismiss = false
        refreshSavedMetadata()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureVideo()
        configureHeader()
        configureTransport()
        configureList()
        installFallbackTrack()
        observeRate()
        if let albumPlaylistId {
            loadAlbumPlaylist(albumPlaylistId)
        } else {
            loadPlaylist()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(mySongsDidChange),
            name: .mySongsDidChange,
            object: nil
        )
    }

    @objc private func mySongsDidChange() {
        refreshSavedMetadata()
        tableView.reloadData()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        playerLayer.frame = videoContainer.bounds
        let bottom = view.safeAreaInsets.bottom
        if tableView.contentInset.bottom != bottom {
            tableView.contentInset.bottom = bottom
        }
        scrollToCurrentIfPossible()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isBeingDismissed || isMovingFromParent else { return }
        playerLayer.player = nil
        rateObservation = nil
        guard !didNotifyDismiss else { return }
        didNotifyDismiss = true
        onDismiss?()
    }

    /// Called when the current item reaches the end. Always consumes the event while this page is up.
    func handlePlaybackEnded() -> Bool {
        if repeatMode == .one {
            onReplay?()
            return true
        }
        guard let track = upcomingTrack() else { return true }
        play(track)
        return true
    }

    /// Warm the next song after 10 seconds, and refresh it in the final 30 seconds when the cache is stale.
    func notePlaybackProgress(current: TimeInterval, duration: TimeInterval) {
        if duration.isFinite, duration > 0 {
            knownDuration = duration
        }
        if !isScrubbing {
            updateScrubber(current: current, duration: knownDuration)
        }
        guard repeatMode != .one, current.isFinite, current >= 0 else { return }
        let inFinalWindow = duration.isFinite && duration > 0 && duration - current <= 30
        guard current >= 10 || inFinalWindow else { return }
        guard let nextId = selectUpcoming(commit: true)?.videoId,
              nextId.count >= 6,
              nextId != currentVideoId
        else { return }

        if current >= 10, warmedNextId != nextId {
            warmedNextId = nextId
            warmNext(nextId, minimumRemaining: 0)
        }
        if inFinalWindow {
            if refreshedNextId != nextId {
                refreshedNextId = nextId
                warmNext(nextId, minimumRemaining: YouTubeStreamResolver.aboutToExpireMargin)
            }
        } else if refreshedNextId == nextId {
            refreshedNextId = nil
        }
    }

    private func warmNext(_ videoId: String, minimumRemaining: TimeInterval) {
        Task {
            await YouTubeStreamResolver.resolveIfNeeded(videoId: videoId, minimumRemaining: minimumRemaining)
        }
    }

    private func resetNextPlan() {
        plannedNextId = nil
        warmedNextId = nil
        refreshedNextId = nil
    }

    func setResolving(_ resolving: Bool) {
        if resolving {
            resolvingIndicator.startAnimating()
        } else {
            resolvingIndicator.stopAnimating()
        }
        playButton.alpha = resolving ? 0.45 : 1
    }

    func noteTrackUnavailable(stillPlaying videoId: String?) {
        setResolving(false)
        currentVideoId = videoId
        tableView.reloadData()
        refreshTransport()
        Toast.show("This song can't be played in the built-in player.".l10n, from: self)
    }

    // MARK: - Layout

    private func configureVideo() {
        videoContainer.backgroundColor = .black
        videoContainer.clipsToBounds = true
        view.addSubview(videoContainer)
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspectFill
        playerLayer.backgroundColor = UIColor.black.cgColor
        videoContainer.layer.addSublayer(playerLayer)

        let videoTap = UITapGestureRecognizer(target: self, action: #selector(showOverlayTapped))
        videoContainer.addGestureRecognizer(videoTap)
        configureVideoOverlay()

        videoContainer.snp.makeConstraints { make in
            make.top.equalTo(view.safeAreaLayoutGuide)
            make.leading.trailing.equalToSuperview()
            make.height.equalTo(videoContainer.snp.width).multipliedBy(9.0 / 16.0)
        }
    }

    private func configureVideoOverlay() {
        videoOverlay.isHidden = true
        videoOverlay.alpha = 0
        videoContainer.addSubview(videoOverlay)
        videoOverlay.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }

        let dim = UIView()
        dim.backgroundColor = UIColor.black.withAlphaComponent(0.42)
        dim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(hideOverlayTapped)))
        videoOverlay.addSubview(dim)
        dim.snp.makeConstraints { make in
            make.edges.equalToSuperview()
        }

        styleOverlayIcon(minimizeButton, symbol: "chevron.down", pointSize: 12, action: #selector(minimizeTapped))
        minimizeButton.accessibilityLabel = "Minimize".l10n
        styleOverlayIcon(fullscreenButton, symbol: "arrow.up.left.and.arrow.down.right", pointSize: 11, action: #selector(fullscreenTapped))
        fullscreenButton.accessibilityLabel = "Full screen".l10n
        styleOverlayIcon(rewind10Button, symbol: "gobackward.10", pointSize: 13, action: #selector(rewind10Tapped))
        rewind10Button.accessibilityLabel = "Back 10 seconds".l10n
        styleOverlayIcon(overlayPreviousButton, symbol: "backward.end.fill", pointSize: 12, action: #selector(overlayPreviousTapped))
        overlayPreviousButton.accessibilityLabel = "Previous".l10n
        styleOverlayIcon(overlayPlayButton, symbol: "play.fill", pointSize: 15, action: #selector(overlayPlayTapped))
        overlayPlayButton.accessibilityLabel = "Play".l10n
        styleOverlayIcon(overlayNextButton, symbol: "forward.end.fill", pointSize: 12, action: #selector(overlayNextTapped))
        overlayNextButton.accessibilityLabel = "Next".l10n
        styleOverlayIcon(forward30Button, symbol: "goforward.30", pointSize: 13, action: #selector(forward30Tapped))
        forward30Button.accessibilityLabel = "Forward 30 seconds".l10n

        var speedConfig = UIButton.Configuration.plain()
        speedConfig.baseForegroundColor = .white
        speedConfig.background.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        speedConfig.background.cornerRadius = 12
        speedConfig.contentInsets = NSDirectionalEdgeInsets(top: 3, leading: 7, bottom: 3, trailing: 7)
        speedConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = .systemFont(ofSize: 12, weight: .bold)
            return outgoing
        }
        speedButton.configuration = speedConfig
        speedButton.accessibilityLabel = "Playback speed".l10n
        speedButton.showsMenuAsPrimaryAction = true
        speedButton.menu = makeSpeedMenu()
        applySpeedTitle()
        speedButton.addTarget(self, action: #selector(overlayInteracted), for: .touchDown)
        configureSleepButton()

        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        elapsedLabel.textColor = .white
        durationLabel.textColor = .white
        elapsedLabel.text = "0:00"
        durationLabel.text = "0:00"
        progressSlider.minimumTrackTintColor = .white
        progressSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.35)
        progressSlider.minimumValue = 0
        progressSlider.maximumValue = 1
        let dot = Self.progressDot(diameter: 8)
        progressSlider.setThumbImage(dot, for: .normal)
        progressSlider.setThumbImage(Self.progressDot(diameter: 10), for: .highlighted)
        progressSlider.addTarget(self, action: #selector(scrubBegan), for: .touchDown)
        progressSlider.addTarget(self, action: #selector(scrubChanged), for: .valueChanged)
        progressSlider.addTarget(self, action: #selector(scrubEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        let transport = UIStackView(arrangedSubviews: [
            rewind10Button, overlayPreviousButton, overlayPlayButton, overlayNextButton, forward30Button
        ])
        transport.axis = .horizontal
        transport.alignment = .center
        transport.spacing = 8
        transport.distribution = .fill

        [sleepButton, speedButton, fullscreenButton, transport, elapsedLabel, progressSlider, durationLabel].forEach {
            videoOverlay.addSubview($0)
        }
        videoContainer.addSubview(minimizeButton)

        minimizeButton.snp.makeConstraints { make in
            make.top.leading.equalToSuperview().inset(8)
            make.width.height.equalTo(26)
        }
        fullscreenButton.snp.makeConstraints { make in
            make.centerY.equalTo(minimizeButton)
            make.trailing.equalToSuperview().inset(8)
            make.width.height.equalTo(26)
        }
        speedButton.snp.makeConstraints { make in
            make.centerY.equalTo(minimizeButton)
            make.trailing.equalTo(fullscreenButton.snp.leading).offset(-6)
            make.height.equalTo(24)
        }
        sleepButton.snp.makeConstraints { make in
            make.centerY.equalTo(speedButton)
            make.trailing.equalTo(speedButton.snp.leading).offset(-6)
            make.width.height.equalTo(26)
        }
        [rewind10Button, overlayPreviousButton, overlayNextButton, forward30Button].forEach { button in
            button.snp.makeConstraints { make in
                make.width.height.equalTo(26)
            }
        }
        overlayPlayButton.layer.cornerRadius = 15
        overlayPlayButton.snp.makeConstraints { make in
            make.width.height.equalTo(30)
        }
        transport.snp.makeConstraints { make in
            make.center.equalToSuperview()
        }
        elapsedLabel.snp.makeConstraints { make in
            make.leading.equalToSuperview().inset(10)
            make.bottom.equalToSuperview().inset(8)
        }
        durationLabel.snp.makeConstraints { make in
            make.trailing.equalToSuperview().inset(10)
            make.centerY.equalTo(elapsedLabel)
        }
        progressSlider.snp.makeConstraints { make in
            make.leading.equalTo(elapsedLabel.snp.trailing).offset(8)
            make.trailing.equalTo(durationLabel.snp.leading).offset(-8)
            make.centerY.equalTo(elapsedLabel)
        }
        applyOverlayPlayIcon(playing: player.rate > 0.01)
    }

    private func styleOverlayIcon(_ button: UIButton, symbol: String, pointSize: CGFloat, action: Selector) {
        button.tintColor = .white
        button.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        button.layer.cornerRadius = 13
        button.clipsToBounds = true
        let config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        button.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
        button.addTarget(self, action: action, for: .touchUpInside)
    }

    private static func progressDot(diameter: CGFloat) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: diameter, height: diameter))
        return renderer.image { _ in
            UIColor.white.setFill()
            UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: diameter, height: diameter)).fill()
        }
    }

    private func configureHeader() {
        titleLabel.text = preferredHeaderTitle()
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 18, weight: .semibold)
        titleLabel.numberOfLines = 2
        view.addSubview(titleLabel)

        moreButton.addTarget(self, action: #selector(headerHeartTapped), for: .touchUpInside)
        view.addSubview(moreButton)
        refreshHeaderHeart()

        titleLabel.snp.makeConstraints { make in
            make.top.equalTo(videoContainer.snp.bottom).offset(16)
            make.leading.equalToSuperview().inset(16)
            make.trailing.equalTo(moreButton.snp.leading).offset(-8)
        }
        moreButton.snp.makeConstraints { make in
            make.centerY.equalTo(titleLabel.snp.top).offset(12)
            make.trailing.equalToSuperview().inset(12)
            make.width.height.equalTo(36)
        }
    }

    private func configureTransport() {
        configureIconButton(shuffleButton, symbol: "shuffle", pointSize: 22, color: .white, action: #selector(shuffleTapped))
        configureIconButton(previousButton, symbol: "backward.end.fill", pointSize: 22, color: .white, action: #selector(previousTapped))
        configureIconButton(nextButton, symbol: "forward.end.fill", pointSize: 22, color: .white, action: #selector(nextTapped))
        configureIconButton(repeatButton, symbol: "repeat", pointSize: 22, color: .white, action: #selector(repeatTapped))
        shuffleButton.accessibilityLabel = "Shuffle".l10n
        previousButton.accessibilityLabel = "Previous".l10n
        nextButton.accessibilityLabel = "Next".l10n
        repeatButton.accessibilityLabel = "Repeat".l10n

        playButton.backgroundColor = .white
        playButton.layer.cornerRadius = 32
        playButton.accessibilityLabel = "Play".l10n
        playButton.addTarget(self, action: #selector(playTapped), for: .touchUpInside)
        applyPlayIcon(playing: player.rate > 0.01)

        resolvingIndicator.color = .black
        resolvingIndicator.hidesWhenStopped = true
        playButton.addSubview(resolvingIndicator)

        let stack = UIStackView(arrangedSubviews: [shuffleButton, previousButton, playButton, nextButton, repeatButton])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.distribution = .equalSpacing
        view.addSubview(stack)

        playButton.snp.makeConstraints { make in
            make.width.height.equalTo(64)
        }
        resolvingIndicator.snp.makeConstraints { make in
            make.center.equalToSuperview()
        }
        stack.snp.makeConstraints { make in
            make.top.equalTo(titleLabel.snp.bottom).offset(18)
            make.leading.trailing.equalToSuperview().inset(28)
            make.height.equalTo(64)
        }
    }

    private func configureList() {
        countLabel.textColor = UIColor.white.withAlphaComponent(0.92)
        countLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        view.addSubview(countLabel)

        tableView.backgroundColor = .black
        tableView.separatorStyle = .none
        tableView.indicatorStyle = .white
        tableView.rowHeight = 84
        // The list starts under the song count, so the status-bar inset must not shift the first row.
        tableView.contentInsetAdjustmentBehavior = .never
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(PlaylistTrackCell.self, forCellReuseIdentifier: PlaylistTrackCell.reuseID)
        view.addSubview(tableView)

        countLabel.snp.makeConstraints { make in
            make.top.equalTo(playButton.snp.bottom).offset(22)
            make.leading.equalToSuperview().inset(16)
            make.trailing.equalToSuperview().inset(16)
        }
        tableView.snp.makeConstraints { make in
            make.top.equalTo(countLabel.snp.bottom).offset(8)
            make.leading.trailing.bottom.equalToSuperview()
        }
    }

    private func configureIconButton(_ button: UIButton, symbol: String, pointSize: CGFloat, color: UIColor, action: Selector) {
        let config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        button.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
        button.tintColor = color
        button.addTarget(self, action: action, for: .touchUpInside)
    }

    private func applyPlayIcon(playing: Bool) {
        let symbol = playing ? "pause.fill" : "play.fill"
        let config = UIImage.SymbolConfiguration(pointSize: 24, weight: .bold)
        playButton.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
        playButton.tintColor = .black
        playButton.accessibilityLabel = (playing ? "Pause" : "Play").l10n
        applyOverlayPlayIcon(playing: playing)
        if overlayVisible {
            if playing {
                scheduleOverlayHide()
            } else {
                cancelOverlayHide()
            }
        }
    }

    private func applyOverlayPlayIcon(playing: Bool) {
        let symbol = playing ? "pause.fill" : "play.fill"
        let config = UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)
        overlayPlayButton.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
        overlayPlayButton.accessibilityLabel = (playing ? "Pause" : "Play").l10n
    }

    @objc private func showOverlayTapped() {
        setOverlayVisible(true)
    }

    @objc private func hideOverlayTapped() {
        setOverlayVisible(false)
    }

    @objc private func overlayInteracted() {
        scheduleOverlayHide()
    }

    @objc private func rewind10Tapped() {
        onSeekBy?(-10)
        scheduleOverlayHide()
    }

    @objc private func forward30Tapped() {
        onSeekBy?(30)
        scheduleOverlayHide()
    }

    @objc private func overlayPreviousTapped() {
        previousTapped()
        scheduleOverlayHide()
    }

    @objc private func overlayNextTapped() {
        nextTapped()
        scheduleOverlayHide()
    }

    @objc private func overlayPlayTapped() {
        onTogglePlay?()
        scheduleOverlayHide()
    }

    @objc private func fullscreenTapped() {
        setOverlayVisible(false)
        onFullscreen?()
    }

    /// The fullscreen player needs the only attached layer. Hand it back when that player closes.
    func setVideoLayerAttached(_ attached: Bool) {
        playerLayer.player = attached ? player : nil
    }

    @objc private func scrubBegan() {
        isScrubbing = true
        cancelOverlayHide()
    }

    @objc private func scrubChanged() {
        let duration = knownDuration
        let current = duration * Double(progressSlider.value)
        elapsedLabel.text = Self.formatClock(current)
        durationLabel.text = Self.formatClock(duration)
    }

    @objc private func scrubEnded() {
        isScrubbing = false
        onSeekToFraction?(Double(progressSlider.value))
        scheduleOverlayHide()
    }

    private func setOverlayVisible(_ visible: Bool) {
        overlayVisible = visible
        if visible {
            videoOverlay.isHidden = false
            updateScrubber(current: player.currentTime().seconds, duration: knownDuration)
            applyOverlayPlayIcon(playing: player.rate > 0.01)
        }
        UIView.animate(withDuration: 0.2, animations: {
            self.videoOverlay.alpha = visible ? 1 : 0
        }, completion: { [weak self] _ in
            guard let self else { return }
            self.videoOverlay.isHidden = !self.overlayVisible
        })
        if visible, player.rate > 0.01 {
            scheduleOverlayHide()
        } else {
            cancelOverlayHide()
        }
    }

    private func scheduleOverlayHide() {
        guard overlayVisible, player.rate > 0.01 else { return }
        cancelOverlayHide()
        let work = DispatchWorkItem { [weak self] in
            self?.setOverlayVisible(false)
        }
        overlayHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    private func cancelOverlayHide() {
        overlayHideWork?.cancel()
        overlayHideWork = nil
    }

    private func updateScrubber(current: TimeInterval, duration: TimeInterval) {
        let safeCurrent = current.isFinite && current > 0 ? current : 0
        let safeDuration = duration.isFinite && duration > 0 ? duration : 0
        elapsedLabel.text = Self.formatClock(safeCurrent)
        durationLabel.text = Self.formatClock(safeDuration)
        progressSlider.value = safeDuration > 0 ? Float(min(max(safeCurrent / safeDuration, 0), 1)) : 0
    }

    private static func formatClock(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    private func makeSpeedMenu() -> UIMenu {
        let actions = Self.speedRates.map { rate -> UIAction in
            UIAction(
                title: Self.speedLabel(for: rate),
                state: abs(rate - playbackRate) < 0.01 ? .on : .off
            ) { [weak self] _ in
                self?.selectRate(rate)
            }
        }
        return UIMenu(title: "Playback Speed".l10n, options: .singleSelection, children: actions)
    }

    private func selectRate(_ rate: Float) {
        playbackRate = rate
        applySpeedTitle()
        speedButton.menu = makeSpeedMenu()
        onPlaybackRate?(rate)
        scheduleOverlayHide()
    }

    private func applySpeedTitle() {
        var config = speedButton.configuration ?? .plain()
        config.title = Self.speedLabel(for: playbackRate)
        speedButton.configuration = config
    }

    func setSleepTimerEndDate(_ endsAt: Date?) {
        sleepTimerEndsAt = endsAt
        applySleepButtonIcon()
    }

    private func configureSleepButton() {
        sleepButton.tintColor = .white
        sleepButton.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        sleepButton.layer.cornerRadius = 13
        sleepButton.clipsToBounds = true
        sleepButton.accessibilityLabel = "Sleep timer"
        sleepButton.showsMenuAsPrimaryAction = true
        sleepButton.menu = makeSleepTimerMenu()
        sleepButton.addTarget(self, action: #selector(overlayInteracted), for: .touchDown)
        applySleepButtonIcon()
    }

    private func applySleepButtonIcon() {
        let active = PipSleepTimer.remaining(until: sleepTimerEndsAt) != nil
        let symbol = active ? "moon.zzz.fill" : "moon.zzz"
        let config = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        sleepButton.setImage(UIImage(systemName: symbol, withConfiguration: config), for: .normal)
        if let remaining = PipSleepTimer.remaining(until: sleepTimerEndsAt) {
            sleepButton.accessibilityLabel = "Sleep timer, \(PipSleepTimer.remainingLabel(for: remaining))"
        } else {
            sleepButton.accessibilityLabel = "Sleep timer"
        }
    }

    private func makeSleepTimerMenu() -> UIMenu {
        UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                completion(self?.makeSleepTimerActions() ?? [])
            }
        ])
    }

    private func makeSleepTimerActions() -> [UIMenuElement] {
        var items: [UIMenuElement] = []
        if let remaining = PipSleepTimer.remaining(until: sleepTimerEndsAt) {
            items.append(UIAction(
                title: "Turn Off · \(PipSleepTimer.remainingLabel(for: remaining))",
                attributes: .destructive
            ) { [weak self] _ in
                self?.onSleepTimer?(nil)
                self?.scheduleOverlayHide()
            })
        }
        for preset in PipSleepTimer.presets {
            items.append(UIAction(title: preset.title) { [weak self] _ in
                self?.onSleepTimer?(TimeInterval(preset.minutes * 60))
                self?.scheduleOverlayHide()
            })
        }
        items.append(UIAction(title: "Custom…") { [weak self] _ in
            DispatchQueue.main.async { self?.presentCustomSleepTimer() }
        })
        return items
    }

    private func presentCustomSleepTimer() {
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
        alert.addAction(UIAlertAction(title: "Cancel".l10n, style: .cancel) { [weak self] _ in
            self?.scheduleOverlayHide()
        })
        alert.addAction(UIAlertAction(title: "Start", style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            let raw = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let minutes = Int(raw), minutes > 0 {
                let clamped = min(minutes, PipSleepTimer.maxCustomMinutes)
                self.onSleepTimer?(TimeInterval(clamped * 60))
            }
            self.scheduleOverlayHide()
        })
        present(alert, animated: true)
    }

    private static func speedLabel(for rate: Float) -> String {
        let tenths = Double(rate) * 10
        if abs(tenths - tenths.rounded()) < 0.01 {
            return String(format: "%.1fx", rate)
        }
        return String(format: "%.2fx", rate)
    }

    private func observeRate() {
        rateObservation = player.observe(\.rate, options: [.initial, .new]) { [weak self] player, _ in
            let playing = player.rate > 0.01
            DispatchQueue.main.async {
                self?.applyPlayIcon(playing: playing)
            }
        }
    }

    // MARK: - Playlist data

    private func installFallbackTrack() {
        if let id = currentVideoId, id.count >= 6 {
            tracks = [fallbackTrack(id: id)]
        } else if !initialTitle.isEmpty {
            tracks = [Track(videoId: "", title: initialTitle, author: "", durationText: "", thumbnailURL: nil)]
        }
        applyCount()
        refreshNowPlayingTitle()
        tableView.reloadData()
        refreshTransport()
    }

    private func fallbackTrack(id: String) -> Track {
        applyingSavedMetadata(Track(
            videoId: id,
            title: titleForTrack(videoId: id, scraped: ""),
            author: "",
            durationText: "",
            thumbnailURL: URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
        ))
    }

    /// Title, artist, and cover edited in My songs replace the values scraped from YouTube.
    private func savedSong(for videoId: String) -> MySongItem? {
        guard savesToMySongs, let libraryContainerID else { return nil }
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.count >= 6 else { return nil }
        return MySongsStore.shared.items(containerID: libraryContainerID).first { $0.videoId == id }
    }

    private func applyingSavedMetadata(_ track: Track) -> Track {
        guard let saved = savedSong(for: track.videoId) else { return track }
        var updated = track
        let title = Self.clean(saved.title)
        if Self.isSongTitle(title, videoId: track.videoId) {
            updated.title = title
        }
        updated.author = Self.clean(saved.artist ?? "")
        if let thumbnail = saved.thumbnailURL, Self.thumbnailIsLoadable(thumbnail) {
            updated.thumbnailURL = thumbnail
        }
        return updated
    }

    /// A missing custom cover must not wipe the YouTube poster.
    private static func thumbnailIsLoadable(_ url: URL) -> Bool {
        if url.isFileURL {
            return FileManager.default.fileExists(atPath: url.path)
        }
        let scheme = url.scheme?.lowercased() ?? ""
        return scheme == "https" || scheme == "http"
    }

    private func refreshSavedMetadata() {
        let next = tracks.map(applyingSavedMetadata)
        guard next != tracks else {
            refreshNowPlayingTitle()
            return
        }
        tracks = next
        tableView.reloadData()
        refreshNowPlayingTitle()
    }

    /// The playing row uses the resolved song title. Playlist labels such as "YouTube 合辑" are not song names.
    private func titleForTrack(videoId: String, scraped: String, playingTitle: String? = nil) -> String {
        let scrapedTitle = Self.clean(scraped)
        let cached = YouTubeStreamResolver.cachedTitle(for: videoId).map(Self.clean) ?? ""
        let details = Self.clean(playingTitle ?? "")
        let resolved = Self.clean(currentSongTitle ?? "")
        let candidates = videoId == currentVideoId
            ? [resolved, cached, details, scrapedTitle]
            : [scrapedTitle, cached, details]
        for candidate in candidates where Self.isSongTitle(candidate, videoId: videoId) {
            return candidate
        }
        return "Video".l10n
    }

    private static func isSongTitle(_ title: String, videoId: String) -> Bool {
        let cleaned = clean(title)
        guard cleaned.count > 1 else { return false }
        if cleaned == videoId || cleaned == "Video" { return false }
        let lower = cleaned.lowercased()
        if lower == "youtube" || lower == "mix" || lower == "playlist" || lower == "album" { return false }
        if cleaned == "合辑" || cleaned == "播放列表" { return false }
        if lower.hasPrefix("youtube") {
            let rest = lower.dropFirst("youtube".count).trimmingCharacters(in: .whitespaces)
            if rest.isEmpty || rest == "mix" || rest == "playlist" || rest == "album" || rest == "合辑" || rest == "播放列表" {
                return false
            }
        }
        if lower.hasSuffix(" - youtube") { return false }
        return true
    }

    /// Shows this album's songs and drops anything scraped from the surrounding page.
    func showAlbumPlaylist(_ playlistId: String) {
        loadAlbumPlaylist(playlistId)
    }

    private var albumLoadId: String?

    private func loadAlbumPlaylist(_ playlistId: String) {
        albumLoadId = playlistId
        Task { @MainActor [weak self] in
            let rows = await YouTubeStreamResolver.albumTracks(playlistId: playlistId)
            guard let self, self.albumLoadId == playlistId, !rows.isEmpty else { return }
            self.applyAlbumTracks(rows)
        }
    }

    private func applyAlbumTracks(_ rows: [YouTubeStreamResolver.AlbumTrack]) {
        var parsed: [Track] = []
        var seen = Set<String>()
        for row in rows {
            let id = row.videoId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard id.count >= 6, seen.insert(id).inserted else { continue }
            parsed.append(applyingSavedMetadata(Track(
                videoId: id,
                title: titleForTrack(videoId: id, scraped: row.title),
                author: Self.clean(row.author),
                durationText: Self.durationText(row.durationText),
                thumbnailURL: Self.youtubePosterURL(for: id)
            )))
            if parsed.count >= 100 { break }
        }
        guard !parsed.isEmpty else { return }
        tracks = parsed
        resetNextPlan()
        applyCount()
        refreshNowPlayingTitle()
        tableView.reloadData()
        refreshTransport()
        scrollToCurrent()
    }

    private func loadPlaylist() {
        guard let sourceWebView else { return }
        sourceWebView.evaluateJavaScript(Self.extractJS) { [weak self] result, _ in
            DispatchQueue.main.async {
                self?.applyExtracted(result)
            }
        }
    }

    private func applyExtracted(_ result: Any?) {
        let body = result as? [String: Any]
        let rawItems = body?["items"] as? [[String: Any]] ?? []
        let playingTitle = Self.clean((body?["currentTitle"] as? String) ?? "")
        let playingId = (body?["currentVideoId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if currentVideoId == nil, playingId.count >= 6 {
            currentVideoId = playingId
        }
        var parsed: [Track] = []
        var seen = Set<String>()
        for raw in rawItems {
            guard let id = (raw["videoId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  id.count >= 6,
                  seen.insert(id).inserted
            else { continue }
            let scraped = Self.clean((raw["title"] as? String) ?? "")
            let detailsTitle = (id == playingId) ? playingTitle : ""
            let author = Self.clean((raw["author"] as? String) ?? "")
            let duration = Self.durationText(raw["duration"] as? String)
            let thumb = Self.thumbnailURL(explicit: raw["thumbnail"] as? String, videoId: id)
            parsed.append(applyingSavedMetadata(Track(
                videoId: id,
                title: titleForTrack(videoId: id, scraped: scraped, playingTitle: detailsTitle),
                author: author,
                durationText: duration,
                thumbnailURL: thumb
            )))
            if parsed.count >= 80 { break }
        }
        if let id = currentVideoId, id.count >= 6, !parsed.contains(where: { $0.videoId == id }) {
            parsed.insert(fallbackTrack(id: id), at: 0)
        }
        if !parsed.isEmpty {
            tracks = parsed
            resetNextPlan()
        }
        applyCount()
        refreshNowPlayingTitle()
        tableView.reloadData()
        refreshTransport()
        scrollToCurrent()
    }

    /// The line under the video is the song that is playing, not the page or playlist name.
    private func refreshNowPlayingTitle() {
        titleLabel.text = preferredHeaderTitle()
        refreshHeaderHeart()
        onNowPlayingSnapshotChange?()
    }

    private func refreshHeaderHeart() {
        let saved = currentTrack().map(isSaved) ?? false
        let symbol = saved ? "heart.fill" : "heart"
        moreButton.tintColor = saved
            ? UIColor(red: 0.93, green: 0.18, blue: 0.29, alpha: 1)
            : UIColor.white.withAlphaComponent(0.7)
        moreButton.accessibilityLabel = saved ? "Remove from My songs" : "Add to My songs"
        moreButton.setImage(
            UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)),
            for: .normal
        )
    }

    private func currentTrack() -> Track? {
        guard let id = currentVideoId, id.count >= 6 else { return nil }
        return tracks.first(where: { $0.videoId == id })
    }

    @objc private func headerHeartTapped() {
        guard let track = currentTrack() else { return }
        toggleMySong(track, cell: nil)
    }

    func nowPlayingSnapshot() -> (title: String, artist: String, artworkURL: URL?) {
        let id = currentVideoId ?? ""
        let track = tracks.first(where: { $0.videoId == id })
        let artwork = track?.thumbnailURL ?? Self.youtubePosterURL(for: id)
        let artist = track?.author ?? ""
        return (preferredHeaderTitle(), artist, artwork)
    }

    fileprivate static func youtubePosterURL(for videoId: String) -> URL? {
        guard videoId.count >= 6 else { return nil }
        return URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }

    private func preferredHeaderTitle() -> String {
        let id = currentVideoId ?? ""
        if let track = tracks.first(where: { $0.videoId == id }), Self.isSongTitle(track.title, videoId: id) {
            return track.title
        }
        if let song = currentSongTitle, Self.isSongTitle(song, videoId: id) {
            return song
        }
        if let cached = YouTubeStreamResolver.cachedTitle(for: id), Self.isSongTitle(cached, videoId: id) {
            return cached
        }
        return ""
    }

    private func applyCount() {
        countLabel.text = tracks.count == 1
            ? "1 Song".l10n
            : AppL10n.format("%d Songs", tracks.count)
    }

    private func scrollToCurrent() {
        needsScrollToCurrent = true
        scrollToCurrentIfPossible()
    }

    /// Keeps the current song fully on screen. Centering the first song before layout clips it.
    private func scrollToCurrentIfPossible() {
        guard needsScrollToCurrent,
              let index = currentIndex,
              index < tableView.numberOfRows(inSection: 0)
        else { return }
        tableView.layoutIfNeeded()
        guard tableView.bounds.height > 1 else { return }
        let inset = tableView.adjustedContentInset
        let rowRect = tableView.rectForRow(at: IndexPath(row: index, section: 0))
        guard rowRect.height > 0 else { return }
        let visibleHeight = tableView.bounds.height - inset.top - inset.bottom
        guard visibleHeight > 1 else { return }
        var visibleTop = rowRect.midY - visibleHeight / 2
        visibleTop = min(visibleTop, rowRect.minY)
        visibleTop = max(0, visibleTop)
        let maxVisibleTop = max(0, tableView.contentSize.height - visibleHeight)
        visibleTop = min(visibleTop, maxVisibleTop)
        tableView.setContentOffset(CGPoint(x: 0, y: visibleTop - inset.top), animated: false)
        needsScrollToCurrent = false
    }

    private static func clean(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func durationText(_ raw: String?) -> String {
        let text = clean(raw ?? "")
        guard let range = text.range(of: #"\d{1,2}:\d{2}(?::\d{2})?"#, options: .regularExpression) else { return "" }
        return String(text[range])
    }

    private static func thumbnailURL(explicit: String?, videoId: String) -> URL? {
        let trimmed = explicit?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.hasPrefix("http"), let url = URL(string: trimmed) { return url }
        return URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }

    // MARK: - Transport

    private var currentIndex: Int? {
        guard let currentVideoId, !currentVideoId.isEmpty else { return nil }
        return tracks.firstIndex { $0.videoId == currentVideoId }
    }

    private func upcomingTrack() -> Track? {
        selectUpcoming(commit: true)
    }

    /// `commit` keeps the chosen id so a later prefetch and autoplay resolve the same song.
    private func selectUpcoming(commit: Bool) -> Track? {
        if let plannedNextId,
           plannedNextId != currentVideoId,
           let planned = tracks.first(where: { $0.videoId == plannedNextId }) {
            return planned
        }
        guard !tracks.isEmpty else { return nil }
        let picked: Track?
        if shuffleOn {
            let pool = tracks.filter { $0.videoId != currentVideoId && $0.videoId.count >= 6 }
            if let next = pool.randomElement() {
                picked = next
            } else if repeatMode != .off {
                picked = tracks.first { $0.videoId.count >= 6 }
            } else {
                picked = nil
            }
        } else if let idx = currentIndex {
            if idx + 1 < tracks.count {
                picked = tracks[idx + 1]
            } else if repeatMode == .all {
                picked = tracks.first { $0.videoId.count >= 6 }
            } else {
                picked = nil
            }
        } else {
            picked = tracks.first { $0.videoId.count >= 6 && $0.videoId != currentVideoId }
        }
        if commit {
            plannedNextId = picked?.videoId
        }
        return picked
    }

    private func canGoPrevious() -> Bool {
        if shuffleOn { return history.contains { $0.count >= 6 } }
        if let idx = currentIndex, idx > 0 { return true }
        return repeatMode == .all && tracks.contains { $0.videoId.count >= 6 && $0.videoId != currentVideoId }
    }

    private func canGoNext() -> Bool {
        selectUpcoming(commit: false) != nil
    }

    private func refreshTransport() {
        shuffleButton.tintColor = shuffleOn ? Self.accent : .white
        let repeatSymbol = repeatMode == .one ? "repeat.1" : "repeat"
        let config = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
        repeatButton.setImage(UIImage(systemName: repeatSymbol, withConfiguration: config), for: .normal)
        repeatButton.tintColor = repeatMode == .off ? .white : Self.accent
        previousButton.isEnabled = canGoPrevious()
        nextButton.isEnabled = canGoNext()
        previousButton.alpha = previousButton.isEnabled ? 1 : 0.35
        nextButton.alpha = nextButton.isEnabled ? 1 : 0.35
    }

    private func play(_ track: Track, recordHistory: Bool = true) {
        guard track.videoId.count >= 6 else { return }
        if track.videoId == currentVideoId {
            // Already playing this song — keep the current position.
            if player.timeControlStatus == .paused {
                onReplay?()
            }
            return
        }
        if recordHistory, let currentVideoId, currentVideoId.count >= 6 {
            history.append(currentVideoId)
        }
        resetNextPlan()
        currentVideoId = track.videoId
        refreshNowPlayingTitle()
        tableView.reloadData()
        refreshTransport()
        setResolving(true)
        onPlayTrack?(track)
    }

    @objc private func minimizeTapped() {
        dismiss(animated: true)
    }

    @objc private func playTapped() {
        onTogglePlay?()
    }

    /// Float and this page share one shuffle, repeat, and speed setting.
    func applyTransport(shuffle: Bool, repeatMode: RepeatMode, rate: Float) {
        let changed = shuffleOn != shuffle || self.repeatMode != repeatMode
        shuffleOn = shuffle
        self.repeatMode = repeatMode
        if changed { resetNextPlan() }
        if abs(playbackRate - rate) > 0.01 {
            playbackRate = rate
            applySpeedTitle()
            speedButton.menu = makeSpeedMenu()
        }
        refreshTransport()
    }

    @objc private func shuffleTapped() {
        onShuffleChange?(!shuffleOn)
    }

    @objc private func repeatTapped() {
        onRepeatCycle?()
    }

    /// Headphone triple-press and the previous button. False when this song stays put.
    @discardableResult
    func skipToPreviousTrack() -> Bool {
        let before = currentVideoId
        previousTapped()
        return currentVideoId != before
    }

    /// Headphone double-press and the next button. False when there is no other song.
    @discardableResult
    func skipToNextTrack() -> Bool {
        guard let track = upcomingTrack(), track.videoId != currentVideoId else { return false }
        play(track)
        return true
    }

    @objc private func previousTapped() {
        if shuffleOn {
            while let last = history.popLast() {
                guard last.count >= 6, let track = tracks.first(where: { $0.videoId == last }) else { continue }
                play(track, recordHistory: false)
                return
            }
            return
        }
        guard let idx = currentIndex else { return }
        if idx > 0 {
            play(tracks[idx - 1])
            return
        }
        if repeatMode == .all, let last = tracks.last(where: { $0.videoId.count >= 6 }) {
            play(last)
        }
    }

    @objc private func nextTapped() {
        _ = skipToNextTrack()
    }

    // MARK: - Table

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        tracks.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: PlaylistTrackCell.reuseID, for: indexPath) as! PlaylistTrackCell
        let track = tracks[indexPath.row]
        cell.configure(
            track: track,
            isCurrent: track.videoId == currentVideoId && !track.videoId.isEmpty,
            highlight: accentColor,
            saved: isSaved(track)
        )
        cell.onHeart = { [weak self, weak cell] in
            guard let self, let cell else { return }
            self.toggleMySong(track, cell: cell)
        }
        return cell
    }

    private func isSaved(_ track: Track) -> Bool {
        guard savesToMySongs, let libraryContainerID else { return false }
        return MySongsStore.shared.contains(containerID: libraryContainerID, videoId: track.videoId)
    }

    private func toggleMySong(_ track: Track, cell: PlaylistTrackCell?) {
        guard savesToMySongs, libraryContainerID != nil else {
            Toast.show("Not available in Private Browsing", from: self)
            return
        }
        guard track.videoId.count >= 6,
              let url = URL(string: "https://www.youtube.com/watch?v=\(track.videoId)") else { return }
        if isSaved(track) {
            applyMySongToggle(track, url: url, cell: cell)
            return
        }
        PremiumCoordinator.ensureCanSaveToMySongs(from: self) { [weak self] in
            guard let self else { return }
            self.applyMySongToggle(track, url: url, cell: cell)
        }
    }

    private func applyMySongToggle(_ track: Track, url: URL, cell: PlaylistTrackCell?) {
        guard let libraryContainerID else { return }
        let saved = MySongsStore.shared.toggle(
            containerID: libraryContainerID,
            title: track.title,
            url: url,
            videoId: track.videoId,
            artist: track.author,
            thumbnailURL: track.thumbnailURL
        )
        cell?.setSaved(saved)
        if track.videoId == currentVideoId {
            refreshHeaderHeart()
            if cell == nil {
                tableView.reloadData()
            }
        }
        Toast.show(saved ? "Added to My songs" : "Removed from My songs", from: self)
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        play(tracks[indexPath.row])
    }

    private static let extractJS = """
    (function() {
      function runsText(node) {
        if (!node) return '';
        if (typeof node === 'string') return node;
        if (node.simpleText) return String(node.simpleText);
        if (node.runs && node.runs.length) {
          return node.runs.map(function(r) { return r.text || ''; }).join('');
        }
        if (node.content) return String(node.content);
        var access = node.accessibility && node.accessibility.accessibilityData && node.accessibility.accessibilityData.label;
        if (access) return String(access);
        return '';
      }
      function videoIdOf(renderer) {
        if (!renderer) return '';
        if (renderer.videoId && String(renderer.videoId).length >= 6) return String(renderer.videoId);
        var watch = renderer.navigationEndpoint && renderer.navigationEndpoint.watchEndpoint;
        if (watch && watch.videoId && String(watch.videoId).length >= 6) return String(watch.videoId);
        return '';
      }
      function clockFromSeconds(value) {
        var n = parseInt(value, 10);
        if (!n || n < 1) return '';
        var hours = Math.floor(n / 3600);
        var minutes = Math.floor((n % 3600) / 60);
        var seconds = n % 60;
        function pad(part) { return part < 10 ? '0' + part : String(part); }
        if (hours > 0) return hours + ':' + pad(minutes) + ':' + pad(seconds);
        return minutes + ':' + pad(seconds);
      }
      function thumbURL(thumb) {
        var list = thumb && thumb.thumbnails;
        if (!list || !list.length) return '';
        var last = list[list.length - 1];
        return (last && last.url) || '';
      }
      function add(out, seen, renderer) {
        var id = videoIdOf(renderer);
        if (!renderer || id.length < 6) return;
        var title = runsText(renderer.title) || runsText(renderer.headline);
        var author = runsText(renderer.shortBylineText || renderer.longBylineText || renderer.ownerText);
        var duration = runsText(renderer.lengthText || renderer.length) || clockFromSeconds(renderer.lengthSeconds);
        var thumbnail = thumbURL(renderer.thumbnail);
        if (seen[id]) {
          for (var i = 0; i < out.length; i++) {
            if (out[i].videoId !== id) continue;
            if (!out[i].title && title) out[i].title = title;
            if (!out[i].author && author) out[i].author = author;
            if (!out[i].duration && duration) out[i].duration = duration;
            if (!out[i].thumbnail && thumbnail) out[i].thumbnail = thumbnail;
          }
          return;
        }
        seen[id] = 1;
        out.push({
          videoId: id,
          title: title,
          author: author,
          duration: duration,
          thumbnail: thumbnail
        });
      }
      var out = [];
      var seen = {};
      var playlistTitle = '';
      var currentTitle = '';
      var currentVideoId = '';
      var seenNodes = 0;
      function notePlayer(node) {
        var details = node && node.videoDetails;
        if (!details) return;
        if (!currentTitle && details.title) currentTitle = String(details.title);
        if (!currentVideoId && details.videoId) currentVideoId = String(details.videoId);
      }
      try { notePlayer(window.ytInitialPlayerResponse); } catch (ePlayer) {}
      function walk(node, depth, playlistOnly) {
        if (!node || depth > 18 || out.length >= 80 || seenNodes > 30000) return;
        seenNodes++;
        if (Array.isArray(node)) {
          for (var i = 0; i < node.length; i++) walk(node[i], depth + 1, playlistOnly);
          return;
        }
        if (typeof node !== 'object') return;
        if (playlistOnly) {
          add(out, seen, node.playlistVideoRenderer);
          add(out, seen, node.playlistPanelVideoRenderer);
        } else {
          add(out, seen, node.playlistVideoRenderer);
          add(out, seen, node.playlistPanelVideoRenderer);
          add(out, seen, node.compactVideoRenderer);
          add(out, seen, node.videoRenderer);
          add(out, seen, node.gridVideoRenderer);
        }
        if (!playlistTitle && node.playlistMetadataRenderer) {
          playlistTitle = runsText(node.playlistMetadataRenderer.title);
        }
        var keys = Object.keys(node);
        for (var k = 0; k < keys.length; k++) {
          var key = keys[k];
          if (key === 'responseContext' || key === 'frameworkUpdates' || key === 'playbackTracking' || key === 'captions' || key === 'storyboards' || key === 'annotations') continue;
          var child = node[key];
          if (child && typeof child === 'object') walk(child, depth + 1, playlistOnly);
        }
      }
      try { if (window.ytInitialData) walk(window.ytInitialData, 0, true); } catch (e) {}
      if (out.length < 2) {
        out = [];
        seen = {};
        seenNodes = 0;
        try { if (window.ytInitialData) walk(window.ytInitialData, 0, false); } catch (e2) {}
      }
      function idFromHref(href) {
        try {
          var u = new URL(href, location.href);
          var v = u.searchParams.get('v');
          if (v && v.length >= 6) return v;
          var parts = (u.pathname || '').split('/');
          var shortsIndex = parts.indexOf('shorts');
          if (shortsIndex >= 0 && parts[shortsIndex + 1] && parts[shortsIndex + 1].length >= 6) {
            return parts[shortsIndex + 1];
          }
        } catch (e3) {}
        return null;
      }
      if (out.length < 2) {
        var rows = document.querySelectorAll('ytm-playlist-video-renderer, ytm-playlist-panel-video-renderer, ytm-video-with-context-renderer, a[href*="list="]');
        rows.forEach(function(row) {
          if (out.length >= 80) return;
          var a = row.matches && row.matches('a') ? row : row.querySelector('a[href*="v="], a[href*="/shorts/"]');
          if (!a) return;
          var id = idFromHref(a.getAttribute('href') || '');
          if (!id || seen[id]) return;
          seen[id] = 1;
          var headline = row.querySelector('h3, h4, .compact-media-item-headline, .media-item-headline, .ytm-playlist-video-renderer-title');
          var title = headline ? (headline.textContent || '').replace(/\\s+/g, ' ').trim() : '';
          if (!title) {
            title = (a.getAttribute('aria-label') || row.getAttribute('aria-label') || a.getAttribute('title') || '').trim();
          }
          var byline = row.querySelector('.compact-media-item-byline, .media-item-byline, .ytm-badge-and-byline-item-byline');
          var badge = row.querySelector('ytm-thumbnail-overlay-time-status-renderer, .thumbnail-overlay-time-status');
          var img = row.querySelector('img');
          out.push({
            videoId: id,
            title: title,
            author: byline ? (byline.textContent || '').trim() : '',
            duration: badge ? (badge.textContent || '').trim() : '',
            thumbnail: img ? (img.currentSrc || img.src || '') : ''
          });
        });
      }
      if (!playlistTitle) {
        var header = document.querySelector('ytm-playlist-header-renderer h1, ytm-playlist-header-renderer h2, .playlist-header-title');
        if (header) playlistTitle = (header.textContent || '').trim();
      }
      return { title: playlistTitle, currentTitle: currentTitle, currentVideoId: currentVideoId, items: out };
    })();
    """
}

private final class PlaylistTrackCell: UITableViewCell {
    static let reuseID = "PlaylistTrackCell"
    var onHeart: (() -> Void)?
    private static let heartRed = UIColor(red: 0.93, green: 0.18, blue: 0.29, alpha: 1)

    private let thumbView = UIImageView()
    private let durationLabel = UILabel()
    private let nameLabel = UILabel()
    private let authorLabel = UILabel()
    private let moreButton = UIButton(type: .system)
    private var thumbnailURL: URL?
    private static let imageCache = NSCache<NSURL, UIImage>()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .black
        contentView.backgroundColor = .black
        selectionStyle = .none

        thumbView.contentMode = .scaleAspectFill
        thumbView.clipsToBounds = true
        thumbView.layer.cornerRadius = 6
        thumbView.backgroundColor = UIColor(white: 0.15, alpha: 1)
        contentView.addSubview(thumbView)

        durationLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        durationLabel.textColor = .white
        durationLabel.backgroundColor = UIColor.black.withAlphaComponent(0.72)
        durationLabel.textAlignment = .center
        durationLabel.layer.cornerRadius = 3
        durationLabel.clipsToBounds = true
        thumbView.addSubview(durationLabel)

        nameLabel.textColor = .white
        nameLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        nameLabel.numberOfLines = 2
        contentView.addSubview(nameLabel)

        authorLabel.textColor = UIColor.white.withAlphaComponent(0.55)
        authorLabel.font = .systemFont(ofSize: 13, weight: .regular)
        authorLabel.numberOfLines = 1
        contentView.addSubview(authorLabel)

        moreButton.tintColor = UIColor.white.withAlphaComponent(0.7)
        moreButton.accessibilityLabel = "Add to My songs"
        moreButton.setImage(
            UIImage(systemName: "heart", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
            for: .normal
        )
        moreButton.addTarget(self, action: #selector(heartTapped), for: .touchUpInside)
        contentView.addSubview(moreButton)

        thumbView.snp.makeConstraints { make in
            make.leading.equalToSuperview().inset(16)
            make.centerY.equalToSuperview()
            make.width.equalTo(112)
            make.height.equalTo(64)
        }
        durationLabel.snp.makeConstraints { make in
            make.trailing.bottom.equalToSuperview().inset(4)
            make.height.equalTo(16)
            make.width.greaterThanOrEqualTo(36)
        }
        moreButton.snp.makeConstraints { make in
            make.trailing.equalToSuperview().inset(8)
            make.centerY.equalToSuperview()
            make.width.height.equalTo(36)
        }
        nameLabel.snp.makeConstraints { make in
            make.leading.equalTo(thumbView.snp.trailing).offset(12)
            make.trailing.equalTo(moreButton.snp.leading).offset(-4)
            make.top.equalTo(thumbView).offset(2)
        }
        authorLabel.snp.makeConstraints { make in
            make.leading.trailing.equalTo(nameLabel)
            make.top.equalTo(nameLabel.snp.bottom).offset(3)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailURL = nil
        thumbView.image = nil
        onHeart = nil
    }

    func configure(track: CustomPipPlaylistPlayerViewController.Track, isCurrent: Bool, highlight: UIColor, saved: Bool) {
        nameLabel.text = track.title
        authorLabel.text = track.author
        authorLabel.isHidden = track.author.isEmpty
        durationLabel.text = track.durationText.isEmpty ? nil : " \(track.durationText) "
        durationLabel.isHidden = track.durationText.isEmpty
        contentView.backgroundColor = isCurrent ? UIColor(white: 0.14, alpha: 1) : .black
        nameLabel.textColor = isCurrent ? highlight : .white
        setSaved(saved)
        let poster = CustomPipPlaylistPlayerViewController.youtubePosterURL(for: track.videoId)
        loadThumbnail(track.thumbnailURL, fallback: poster)
    }

    func setSaved(_ saved: Bool) {
        let symbol = saved ? "heart.fill" : "heart"
        moreButton.tintColor = saved ? Self.heartRed : UIColor.white.withAlphaComponent(0.7)
        moreButton.accessibilityLabel = saved ? "Remove from My songs" : "Add to My songs"
        moreButton.setImage(
            UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)),
            for: .normal
        )
    }

    private func loadThumbnail(_ url: URL?, fallback: URL?) {
        let primary = url ?? fallback
        thumbnailURL = primary
        thumbView.image = nil
        guard let primary else { return }
        if let image = Self.cachedOrFileImage(primary) {
            thumbView.image = image
            return
        }
        Self.fetchImage(primary) { [weak self] image in
            guard let self, self.thumbnailURL == primary else { return }
            if let image {
                self.thumbView.image = image
                return
            }
            guard let fallback, fallback != primary else { return }
            self.thumbnailURL = fallback
            if let fileImage = Self.cachedOrFileImage(fallback) {
                self.thumbView.image = fileImage
                return
            }
            Self.fetchImage(fallback) { [weak self] image in
                guard let self, self.thumbnailURL == fallback, let image else { return }
                self.thumbView.image = image
            }
        }
    }

    private static func cachedOrFileImage(_ url: URL) -> UIImage? {
        if let cached = imageCache.object(forKey: url as NSURL) { return cached }
        guard url.isFileURL, let image = UIImage(contentsOfFile: url.path) else { return nil }
        imageCache.setObject(image, forKey: url as NSURL)
        return image
    }

    private static func fetchImage(_ url: URL, completion: @escaping (UIImage?) -> Void) {
        URLSession.shared.dataTask(with: url) { data, _, _ in
            let image = data.flatMap { UIImage(data: $0) }
            if let image {
                imageCache.setObject(image, forKey: url as NSURL)
            }
            DispatchQueue.main.async {
                completion(image)
            }
        }.resume()
    }

    @objc private func heartTapped() {
        onHeart?()
    }
}

private final class ThinProgressSlider: UISlider {
    override func trackRect(forBounds bounds: CGRect) -> CGRect {
        let rect = super.trackRect(forBounds: bounds)
        return CGRect(x: rect.minX, y: rect.midY - 1, width: rect.width, height: 2)
    }
}
