import UIKit
import AVFoundation
import AVKit
import MediaPlayer
import WebKit

/// Custom floating player. Background playback stays on the audio session and does not open PiP.
@MainActor
final class CustomPipController: NSObject {
    static let shared = CustomPipController()

    enum Mode {
        case idle
        case custom
        case system
    }

    private(set) var mode: Mode = .idle

    private var player: AVPlayer?
    private var pipController: AVPictureInPictureController?
    private var floatingView: CustomPipFloatingView?
    private weak var hostView: UIView?
    private weak var webController: WebViewController?
    private var statusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var presentationSizeObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    /// width / height; default landscape 16:9 until the item reports a real size.
    private var videoAspect: CGFloat = 16.0 / 9.0
    private var playbackRate: Float = 1.0
    /// Shared with the playlist page. Both start on.
    private var shuffleOn = true
    private var playlistRepeatMode: CustomPipPlaylistPlayerViewController.RepeatMode = .all
    private var timeObserver: Any?
    private var isHandoffInProgress = false
    private var suppressForegroundRestore = false
    private var nowPlayingTitle = "Video"
    private var nowPlayingArtist: String?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var artworkJPEG: Data?
    private var artworkSourceURL: URL?
    private var artworkFailedURL: URL?
    private var artworkTask: URLSessionDataTask?
    /// Song title chosen from the playlist page. Wins over the web page title.
    private var playbackTitleOverride: String?
    /// Title of the video the built-in player resolved. The page title is often the playlist name.
    private var activeSongTitle: String?
    /// YouTube id of the item the built-in player is actually playing.
    private var activeVideoId: String?
    /// Set when playback started from an album, so the playlist stays that album.
    private var activeAlbumPlaylistId: String?
    private var playlistSwapGeneration = 0
    private var isSwappingPlaylistItem = false
    /// Kept after the page is minimized so shuffle, repeat, and the track list stay with the float.
    private var playlistController: CustomPipPlaylistPlayerViewController?
    private var streamURL: URL?
    private var streamHeaders: [String: String] = [:]

    /// The file the floating player is actually playing, for Watch Later.
    var cacheablePlayback: (url: URL, title: String, headers: [String: String])? {
        guard mode != .idle, let streamURL, PageMediaProbe.isMuxedContainerURL(streamURL) else { return nil }
        return (streamURL, nowPlayingTitle, streamHeaders)
    }
    /// Local master playlist with X's audio-only rendition removed.
    private var rewrittenPlaylistURL: URL?
    private var didUserCloseSystemPip = false
    private weak var fullscreenController: CustomPipFullscreenViewController?
    /// Completes with `true` only after the item is ready; `false` triggers legacy WK PiP.
    private var pendingStartCompletion: ((Bool) -> Void)?
    private var didReportStartResult = false
    private var readyTimeoutWorkItem: DispatchWorkItem?
    private var sleepTimerEndsAt: Date?
    private var sleepTimerWorkItem: DispatchWorkItem?
    /// Ignores page `userPlay` dismiss while handing YouTube playback to the native player.
    private var suppressPageUserPlayDismissUntil: Date?
    /// Bumps on a real stop so a late cookie callback cannot reopen the float after the user closed it.
    private var startGeneration = 0
    private var dockGuide: FloatingPlayerDockGuideView?
    /// Bumps whenever a scheduled guide should be dropped.
    private var dockGuideAttempt = 0

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(mySongsDidChange),
            name: .mySongsDidChange,
            object: nil
        )
    }

    @objc private func mySongsDidChange() {
        refreshFloatingMySongButton()
    }

    /// Returns `true` when a custom-player attempt is in progress (result via `completion`).
    /// Returns `false` immediately when custom PiP is not applicable — caller should use legacy WK PiP.
    @discardableResult
    func startFromUserAction(
        web: WebViewController,
        hostView: UIView,
        completion: ((Bool) -> Void)? = nil
    ) -> Bool {
        // Synchronous rejects: return false and do not invoke `completion` (callers fall back).
        // X native handoff may run with picture-in-picture setting off.
        let allowWithoutPipSetting = AppSettings.xNativePlayerEnabled
            && XSiteProbe.isXHost(web.webView?.url?.host?.lowercased() ?? "")
        guard AppSettings.pictureInPictureEnabled || allowWithoutPipSetting else { return false }
        guard let candidate = web.pipStreamCandidate else { return false }
        let xPlaylist = PageMediaProbe.isPlayableXPlaylist(candidate.url)
        guard PageMediaProbe.isMuxedContainerURL(candidate.url) || xPlaylist else {
            PipProbe.log("customPip.skip", [
                "why": "notMuxed",
                "stream": candidate.url.absoluteString
            ])
            return false
        }
        // YouTube / googlevideo streams are not reliably playable in AVPlayer — use system PiP.
        guard Self.canUseCustomPlayer(pageURL: web.webView?.url, streamURL: candidate.url) else {
            PipProbe.log("customPip.skip", [
                "why": "unsupportedHost",
                "page": web.webView?.url?.host ?? "?",
                "stream": candidate.url.host ?? "?"
            ])
            return false
        }

        suppressPageUserPlayDismissUntil = Date().addingTimeInterval(4)
        stop(reason: "restart")
        startGeneration += 1
        let generation = startGeneration
        hostView.window?.endEditing(true)
        self.hostView = hostView
        self.webController = web
        self.nowPlayingTitle = Self.playbackTitle(preferred: web.webView?.title, pageURL: web.webView?.url)
        self.streamURL = candidate.url
        self.streamHeaders = [:]
        self.didUserCloseSystemPip = false
        self.pendingStartCompletion = completion
        self.didReportStartResult = false

        MediaPlaybackSupport.configureAudioSessionIfNeeded(forceReactivate: true)
        MediaPlaybackSupport.pauseMediaIfNeeded(in: web.webView, owner: web)

        let pageURL = web.webView?.url?.absoluteString
        let headers = DownloadManager.defaultExtraHeaders(for: candidate.url, pageURL: pageURL)
        let store = web.webView?.configuration.websiteDataStore.httpCookieStore

        let begin: ([HTTPCookie]) -> Void = { [weak self] cookies in
            guard let self, self.startGeneration == generation else {
                completion?(false)
                return
            }
            var allHeaders = headers
            if !cookies.isEmpty {
                for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) {
                    allHeaders[k] = v
                }
            }
            self.streamHeaders = allHeaders
            self.startPlayer(url: candidate.url, headers: allHeaders, hostView: hostView)
            PipSession.claim(web)
        }

        if let store {
            store.getAllCookies { all in
                let matched = DownloadManager.cookies(
                    for: candidate.url,
                    from: all,
                    pageURL: pageURL
                )
                DispatchQueue.main.async { begin(matched) }
            }
        } else {
            begin([])
        }
        return true
    }

    /// Starts custom AVPlayer from a pre-resolved YouTube (or other) stream URL.
    /// Online-only: does not download or cache. Allows googlevideo / HLS for this path only.
    @discardableResult
    func startResolvedStream(
        url: URL,
        title: String?,
        headers: [String: String],
        web: WebViewController,
        hostView: UIView,
        videoId: String? = nil,
        albumPlaylistId: String? = nil,
        showsPlaybackPage: Bool = false,
        completion: ((Bool) -> Void)? = nil
    ) -> Bool {
        guard AppSettings.youtubeNativePlayerEnabled || AppSettings.pictureInPictureEnabled else {
            completion?(false)
            return false
        }
        guard PageMediaProbe.isMuxedContainerURL(url) else {
            PipProbe.log("customPip.skip", ["why": "notMuxed", "stream": url.absoluteString])
            return false
        }

        suppressPageUserPlayDismissUntil = Date().addingTimeInterval(4)
        stop(reason: "restart")
        hostView.window?.endEditing(true)
        self.hostView = hostView
        self.webController = web
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.nowPlayingTitle = Self.playbackTitle(
            preferred: (trimmed?.isEmpty == false ? trimmed : nil) ?? web.webView?.title,
            pageURL: web.webView?.url
        )
        self.streamURL = url
        self.streamHeaders = headers
        let trimmedId = videoId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedId.count >= 6 {
            self.activeVideoId = trimmedId
        } else {
            self.activeVideoId = YouTubeStreamResolver.videoId(from: web.webView?.url)
        }
        self.playbackTitleOverride = nil
        let album = albumPlaylistId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.activeAlbumPlaylistId = album.hasPrefix("OLAK") ? album : nil
        let song = trimmed ?? ""
        if !song.isEmpty, song != self.activeVideoId, song != "Video", !Self.looksLikeMediaAddress(song) {
            self.activeSongTitle = song
        } else {
            self.activeSongTitle = nil
        }
        self.didUserCloseSystemPip = false
        self.pendingStartCompletion = completion
        self.didReportStartResult = false

        MediaPlaybackSupport.configureAudioSessionIfNeeded(forceReactivate: true)
        MediaPlaybackSupport.pauseMediaIfNeeded(in: web.webView, owner: web)

        startPlayer(url: url, headers: headers, hostView: hostView)
        if showsPlaybackPage {
            presentPlaylistPlayer()
        }
        PipSession.claim(web)
        PipProbe.log("customPip.resolved.start", [
            "host": url.host ?? "?",
            "page": web.webView?.url?.host ?? "?"
        ])
        return true
    }

    /// Custom AVPlayer PiP cannot play YouTube's protected / DASH googlevideo URLs
    /// discovered via PageMediaProbe — those still fall back to system PiP.
    private static func canUseCustomPlayer(pageURL: URL?, streamURL: URL) -> Bool {
        if YouTubeDarkMode.isYouTube(pageURL) { return false }
        let host = streamURL.host?.lowercased() ?? ""
        if host.contains("googlevideo.com") { return false }
        if host.contains("youtube.com") || host.contains("youtube-nocookie.com") { return false }
        if host == "youtu.be" { return false }
        return true
    }

    var isActive: Bool { mode != .idle }

    /// True when the float is already playing this twimg (or other) media id.
    func streamMatches(mediaID: String) -> Bool {
        guard mode != .idle, let streamURL, !mediaID.isEmpty else { return false }
        return PageMediaProbe.url(streamURL, matchesMediaID: mediaID)
    }

    /// Fold / Split View resized the host — keep the float / dock tab inside the new bounds.
    func relayoutForHostBoundsChange() {
        guard mode == .custom || mode == .system,
              let hostView,
              let floatingView
        else { return }
        if floatingView.isDocked {
            floatingView.clampDockedFrame(in: hostView)
            return
        }
        let next = Self.preferredFloatingFrame(
            aspect: videoAspect,
            in: hostView,
            size: floatingView.windowSize,
            preservingCenter: floatingView.center
        )
        guard next != floatingView.frame else { return }
        floatingView.frame = next
        floatingView.layoutIfNeeded()
        let sizeToStore: FloatingWindowSize? = videoAspect < 1 ? nil : floatingView.windowSize
        Self.rememberFloatingLayout(frame: next, size: sizeToStore, in: hostView)
    }

    /// A new document clears the page flag. Put it back on every open page while the float is up.
    func restoreCustomPlayerPageFlag(for web: WebViewController) {
        guard mode != .idle else { return }
        web.webView?.evaluateJavaScript(Self.customPlayerActiveJS(true), completionHandler: nil)
    }

    /// Tells every open page that the floating player owns playback, so autoplay must not dismiss it.
    private func syncCustomPlayerActiveFlag(_ active: Bool) {
        let js = Self.customPlayerActiveJS(active)
        let views = liveWebViews()
        if views.isEmpty {
            webController?.webView?.evaluateJavaScript(js, completionHandler: nil)
            return
        }
        for webView in views {
            webView.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func liveWebViews() -> [WKWebView] {
        if let browser = hostView?.window?.rootViewController as? BrowserViewController {
            let views = browser.tabManager.liveWebViews
            if !views.isEmpty { return views }
        }
        if let webView = webController?.webView { return [webView] }
        return []
    }

    private static func customPlayerActiveJS(_ active: Bool) -> String {
        if !active { return "window.__mmCustomPlayerActive = false;" }
        return """
        window.__mmCustomPlayerActive = true;
        try {
          var nodes = document.querySelectorAll('video,audio');
          for (var i = 0; i < nodes.length; i++) {
            if (!nodes[i].paused) nodes[i].pause();
          }
        } catch (e) {}
        """
    }

    /// User tapped play on a webpage — leave custom float so inline media can take over.
    func dismissForPageUserPlay(from web: WebViewController) {
        if let until = suppressPageUserPlayDismissUntil, until > Date() {
            PipProbe.log("customPip.pageUserPlay.suppressed", [
                "host": web.webView?.url?.host ?? "?"
            ])
            return
        }
        guard mode != .idle else { return }
        let samePage = webController === web
        PipProbe.log("customPip.pageUserPlay", [
            "samePage": samePage,
            "host": web.webView?.url?.host ?? "?"
        ])
        suppressForegroundRestore = true
        stop(reason: samePage ? "pageUserPlay" : "otherTabUserPlay")
    }

    func stop(reason: String) {
        dismissFloatingDockGuide()
        PipProbe.log("customPip.stop", ["reason": reason, "mode": "\(mode)"])
        syncCustomPlayerActiveFlag(false)
        readyTimeoutWorkItem?.cancel()
        readyTimeoutWorkItem = nil
        clearSleepTimer(notifyUI: false, analyticsAction: nil)
        // If still waiting on start, treat as failure so callers can fall back to legacy PiP.
        if pendingStartCompletion != nil, !didReportStartResult, reason != "restart" {
            reportStartResult(false, reason: reason)
        }
        pendingStartCompletion = nil
        clearNowPlaying()
        removeTimeObserver()
        endObserver.map { NotificationCenter.default.removeObserver($0) }
        endObserver = nil
        statusObservation = nil
        rateObservation = nil
        presentationSizeObservation = nil
        videoAspect = 16.0 / 9.0
        playbackRate = 1.0
        shuffleOn = true
        playlistRepeatMode = .all
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        pipController = nil
        if fullscreenController != nil {
            fullscreenController?.dismiss(animated: false)
            fullscreenController = nil
        }
        playlistSwapGeneration += 1
        isSwappingPlaylistItem = false
        activeVideoId = nil
        activeAlbumPlaylistId = nil
        activeSongTitle = nil
        playbackTitleOverride = nil
        if let page = playlistController {
            playlistController = nil
            page.onDismiss = nil
            page.dismiss(animated: false)
        }
        artworkTask?.cancel()
        artworkTask = nil
        artworkSourceURL = nil
        artworkFailedURL = nil
        artworkJPEG = nil
        nowPlayingArtwork = nil
        nowPlayingArtist = nil
        player?.pause()
        player = nil
        if let file = rewrittenPlaylistURL {
            rewrittenPlaylistURL = nil
            try? FileManager.default.removeItem(at: file)
        }
        floatingView?.removeFromSuperview()
        floatingView = nil
        mode = .idle
        isHandoffInProgress = false
        streamURL = nil
        streamHeaders = [:]
        if reason != "restart" {
            startGeneration += 1
        }
        if reason == "userClose" {
            webController?.suppressXNativeAutoHandoffAfterUserClose()
        }
        if let web = webController {
            PipSession.releaseIfOwner(web)
        }
        webController = nil
        hostView = nil
    }

    // MARK: - Player

    private func startPlayer(url: URL, headers: [String: String], hostView: UIView) {
        guard XHLSPlayablePlaylist.shouldRewrite(url) else {
            guard PageMediaProbe.isMuxedContainerURL(url) else {
                self.abortUnlessCombined(reason: "notCombined")
                return
            }
            startPlayerNow(url: url, headers: headers, hostView: hostView)
            return
        }
        let generation = startGeneration
        let expectedStream = url
        Task { [weak self] in
            let rewritten = await XHLSPlayablePlaylist.rewrittenFile(for: url, headers: headers)
            await MainActor.run {
                guard let self else { return }
                guard self.startGeneration == generation, self.streamURL == expectedStream else {
                    if let rewritten {
                        try? FileManager.default.removeItem(at: rewritten)
                    }
                    return
                }
                guard let rewritten else {
                    self.abortUnlessCombined(reason: "notCombined")
                    return
                }
                self.rewrittenPlaylistURL = rewritten
                var playHeaders = headers
                if playHeaders["User-Agent"] == nil {
                    playHeaders["User-Agent"] = XHLSPlayablePlaylist.userAgent
                }
                self.startPlayerNow(url: rewritten, headers: playHeaders, hostView: hostView)
            }
        }
    }

    /// Split or unconfirmed streams stay out of the built-in player. The caller opens system PiP.
    private func abortUnlessCombined(reason: String) {
        PipProbe.log("customPip.skip", ["why": reason, "stream": streamURL?.absoluteString ?? ""])
        let waiting = pendingStartCompletion != nil && !didReportStartResult
        reportStartResult(false, reason: reason)
        if mode != .idle || waiting {
            stop(reason: reason)
        }
    }

    private func startPlayerNow(url: URL, headers: [String: String], hostView: UIView) {
        let options: [String: Any] = headers.isEmpty
            ? [:]
            : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        applyTitleMetadata(to: item)
        recordPlaybackHistory()
        let player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        self.player = player

        let floating = CustomPipFloatingView()
        floating.attach(player: player)
        floating.onClose = { [weak self] in
            self?.suppressForegroundRestore = true
            self?.stop(reason: "userClose")
        }
        floating.onReturnToPage = { [weak self] in
            self?.presentPlaylistPlayer()
        }
        floating.onTogglePlay = { [weak self] in
            self?.togglePlay()
        }
        floating.onSeekBy = { [weak self] delta in
            self?.seekBy(delta)
        }
        floating.onSeekToFraction = { [weak self] fraction in
            self?.seekToFraction(fraction)
        }
        floating.onFullscreen = { [weak self] in
            self?.presentFullscreen()
        }
        floating.onPlaybackRate = { [weak self] rate in
            self?.setPlaybackRate(rate)
        }
        floating.onShuffle = { [weak self] on in
            self?.setShuffleOn(on)
        }
        floating.onRepeat = { [weak self] in
            self?.cycleRepeatMode()
        }
        floating.setShuffleOn(shuffleOn)
        floating.setRepeatMode(playlistRepeatMode)
        floating.onMySong = { [weak self] in
            self?.toggleFloatingMySong()
        }
        refreshFloatingMySongButton()
        hostView.addSubview(floating)
        let restored = Self.restoredFloatingFrame(aspect: videoAspect, in: hostView)
        floating.videoAspect = videoAspect
        floating.applyRememberedLayout(size: restored.size, frame: restored.frame)
        floatingView = floating
        hostView.bringSubviewToFront(floating)
        scheduleFloatingDockGuide()

        configureSystemPip(playerLayer: floating.playerLayer)
        observePlayer(player)
        observeItemStatus(item)
        observePresentationSize(item)
        addTimeObserver()
        playAtCurrentRate()
        mode = .custom
        updateNowPlaying(isPlaying: true)
        preparePlaylistSession()
        remoteCommandsEnabled(true)
        syncCustomPlayerActiveFlag(true)
        PipProbe.log("customPip.start", [
            "host": streamURL?.host ?? url.host ?? "?",
            "hls": (streamURL ?? url).absoluteString.lowercased().contains(".m3u8"),
            "rewritten": rewrittenPlaylistURL != nil
        ])
        scheduleReadyTimeout()
    }

    /// Plays the edge-hide animation the first time the floating player is actually visible.
    private func scheduleFloatingDockGuide() {
        guard !AppSettings.didShowFloatingDockGuide, dockGuide == nil else { return }
        dockGuideAttempt += 1
        let attempt = dockGuideAttempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self, self.dockGuideAttempt == attempt else { return }
            self.presentFloatingDockGuideIfNeeded()
        }
    }

    private func presentFloatingDockGuideIfNeeded() {
        guard !AppSettings.didShowFloatingDockGuide, dockGuide == nil else { return }
        guard fullscreenController == nil else { return }
        if playlistController?.presentingViewController != nil || playlistController?.view.window != nil {
            return
        }
        guard let host = hostView, let floating = floatingView else { return }
        guard !floating.isHidden, floating.window != nil, !floating.isDocked else { return }
        guard floating.bounds.width > 40, floating.bounds.height > 40 else { return }
        AppSettings.didShowFloatingDockGuide = true
        let guide = FloatingPlayerDockGuideView(player: floating)
        dockGuide = guide
        guide.frame = host.bounds
        guide.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(guide)
        host.bringSubviewToFront(guide)
        guide.start { [weak self] in
            self?.dockGuide = nil
        }
    }

    private func dismissFloatingDockGuide() {
        dockGuideAttempt += 1
        dockGuide?.dismiss(animated: false)
        dockGuide = nil
    }

    private func observeItemStatus(_ item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                self?.handleItemStatus(item.status, error: item.error)
            }
        }
    }

    private func handleItemStatus(_ status: AVPlayerItem.Status, error: Error?) {
        switch status {
        case .readyToPlay:
            let swapping = isSwappingPlaylistItem
            if swapping {
                isSwappingPlaylistItem = false
                playlistController?.setResolving(false)
            }
            reportStartResult(true, reason: "ready")
            updateNowPlaying(isPlaying: (player?.rate ?? 0) > 0.01)
            if !swapping, activeAlbumPlaylistId != nil {
                presentPlaylistPlayer()
            }
        case .failed:
            if isSwappingPlaylistItem {
                isSwappingPlaylistItem = false
                playlistController?.setResolving(false)
                playlistController?.noteTrackUnavailable(stillPlaying: activeVideoId)
                return
            }
            PipProbe.log("customPip.itemFailed", [
                "error": error?.localizedDescription ?? "unknown",
                "host": streamURL?.host ?? "?"
            ])
            failCustomAndFallback(reason: "itemFailed")
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    private func scheduleReadyTimeout() {
        readyTimeoutWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.didReportStartResult else { return }
            let rate = self.player?.rate ?? 0
            if rate > 0.01 {
                self.reportStartResult(true, reason: "timeoutPlaying")
                return
            }
            PipProbe.log("customPip.readyTimeout", ["host": self.streamURL?.host ?? "?"])
            self.failCustomAndFallback(reason: "readyTimeout")
        }
        readyTimeoutWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: work)
    }

    private func failCustomAndFallback(reason: String) {
        reportStartResult(false, reason: reason)
        // Tear down the broken custom session; completion already handed off to legacy.
        if mode != .idle {
            stop(reason: reason)
        }
    }

    private func reportStartResult(_ ok: Bool, reason: String) {
        guard !didReportStartResult else { return }
        didReportStartResult = true
        readyTimeoutWorkItem?.cancel()
        readyTimeoutWorkItem = nil
        let cb = pendingStartCompletion
        pendingStartCompletion = nil
        PipProbe.log("customPip.startResult", ["ok": ok, "reason": reason])
        if ok {
            let pageHost = AppAnalytics.privacyHost(webController?.webView?.url)
            let host = pageHost == "unknown" ? AppAnalytics.privacyHost(streamURL) : pageHost
            AppAnalytics.logPipEnter(source: "custom", host: host)
            NotificationCenter.default.post(name: .featureDiscoveryMediaStarted, object: nil)
        }
        cb?(ok)
    }

    private func observePresentationSize(_ item: AVPlayerItem) {
        presentationSizeObservation = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] item, _ in
            let size = item.presentationSize
            guard size.width > 1, size.height > 1 else { return }
            Task { @MainActor in
                self?.applyVideoSize(size)
            }
        }
    }

    private func applyVideoSize(_ size: CGSize) {
        let aspect = size.width / size.height
        guard aspect.isFinite, aspect > 0.05, aspect < 20 else { return }
        let changed = abs(aspect - videoAspect) > 0.02
        videoAspect = aspect
        floatingView?.videoAspect = aspect
        // Portrait has no large window — drop back to small if needed.
        if aspect < 1 {
            floatingView?.setWindowSize(.small, animated: changed)
        } else if changed, let floatingView, !floatingView.isDocked {
            floatingView.applyWindowSize(animated: true)
        }
        PipProbe.log("customPip.aspect", [
            "w": Int(size.width),
            "h": Int(size.height),
            "portrait": aspect < 1
        ])
    }

    enum FloatingWindowSize: String {
        case small
        case large
    }

    // MARK: - Remembered float layout (persists across sessions)

    private static let rememberedSizeKey = "media.customPip.windowSize"
    private static let rememberedCenterXKey = "media.customPip.centerXNorm"
    private static let rememberedCenterYKey = "media.customPip.centerYNorm"

    static var rememberedWindowSize: FloatingWindowSize {
        get {
            let raw = UserDefaults.standard.string(forKey: rememberedSizeKey) ?? ""
            return FloatingWindowSize(rawValue: raw) ?? .small
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: rememberedSizeKey) }
    }

    /// Normalized center (0…1) in the last host bounds; nil until the user moves/resizes once.
    static var rememberedCenterNorm: CGPoint? {
        get {
            let d = UserDefaults.standard
            guard d.object(forKey: rememberedCenterXKey) != nil,
                  d.object(forKey: rememberedCenterYKey) != nil
            else { return nil }
            return CGPoint(
                x: d.double(forKey: rememberedCenterXKey),
                y: d.double(forKey: rememberedCenterYKey)
            )
        }
        set {
            let d = UserDefaults.standard
            if let newValue {
                d.set(Double(newValue.x), forKey: rememberedCenterXKey)
                d.set(Double(newValue.y), forKey: rememberedCenterYKey)
            } else {
                d.removeObject(forKey: rememberedCenterXKey)
                d.removeObject(forKey: rememberedCenterYKey)
            }
        }
    }

    static func rememberFloatingLayout(
        frame: CGRect,
        size windowSize: FloatingWindowSize?,
        in hostView: UIView
    ) {
        guard hostView.bounds.width > 1, hostView.bounds.height > 1 else { return }
        if let windowSize {
            rememberedWindowSize = windowSize
        }
        rememberedCenterNorm = CGPoint(
            x: frame.midX / hostView.bounds.width,
            y: frame.midY / hostView.bounds.height
        )
    }

    static func restoredFloatingFrame(aspect: CGFloat, in hostView: UIView) -> (frame: CGRect, size: FloatingWindowSize) {
        let size = rememberedWindowSize
        let center: CGPoint?
        if let norm = rememberedCenterNorm {
            center = CGPoint(
                x: norm.x * hostView.bounds.width,
                y: norm.y * hostView.bounds.height
            )
        } else {
            center = nil
        }
        let frame = preferredFloatingFrame(
            aspect: aspect,
            in: hostView,
            size: size,
            preservingCenter: center
        )
        return (frame, size)
    }

    /// Small: compact PiP. Large (landscape only): width = screen − side margins.
    static func preferredFloatingFrame(
        aspect: CGFloat,
        in hostView: UIView,
        size windowSize: FloatingWindowSize = .small,
        preservingCenter: CGPoint? = nil
    ) -> CGRect {
        let safe = hostView.safeAreaInsets
        let inset: CGFloat = 12
        let maxH = hostView.bounds.height - safe.top - safe.bottom - 96
        let resolvedSize: FloatingWindowSize = (aspect < 1) ? .small : windowSize

        let size: CGSize
        switch resolvedSize {
        case .large:
            // Full width minus margins; height follows aspect, capped to safe area.
            var w = hostView.bounds.width - inset * 2
            var h = w / max(aspect, 0.05)
            if h > maxH {
                h = maxH
                w = h * aspect
            }
            size = CGSize(width: w, height: h)
        case .small:
            let maxW = min(hostView.bounds.width - inset * 2, 300)
            let smallMaxH = min(maxH, aspect < 1 ? 420 : 220)
            if aspect >= 1 {
                var w = maxW
                var h = w / aspect
                if h > smallMaxH {
                    h = smallMaxH
                    w = h * aspect
                }
                size = CGSize(width: w, height: h)
            } else {
                let portraitMaxW = min(hostView.bounds.width - inset * 2, 200)
                var w = portraitMaxW
                var h = w / aspect
                if h > smallMaxH {
                    h = smallMaxH
                    w = h * aspect
                }
                size = CGSize(width: w, height: h)
            }
        }

        let minX = inset
        let maxX = hostView.bounds.width - size.width - inset
        let minY = safe.top + inset
        let maxY = hostView.bounds.height - size.height - safe.bottom - 88

        let origin: CGPoint
        if let center = preservingCenter {
            var x = center.x - size.width / 2
            var y = center.y - size.height / 2
            x = min(max(x, minX), max(maxX, minX))
            y = min(max(y, minY), max(maxY, minY))
            origin = CGPoint(x: x, y: y)
        } else if resolvedSize == .large {
            // Center large window horizontally; keep near bottom like small default.
            origin = CGPoint(
                x: (hostView.bounds.width - size.width) / 2,
                y: max(maxY, minY)
            )
        } else {
            origin = CGPoint(
                x: max(maxX, minX),
                y: max(maxY, minY)
            )
        }
        return CGRect(origin: origin, size: size)
    }

    private func configureSystemPip(playerLayer: AVPlayerLayer) {
        guard PlatformSupport.supportsSystemPictureInPicture else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {}
        let controller = AVPictureInPictureController(playerLayer: playerLayer)
        controller?.delegate = self
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        pipController = controller
    }

    private func observePlayer(_ player: AVPlayer) {
        rateObservation = player.observe(\.rate, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                self?.floatingView?.setPlaying(player.rate > 0.01)
                self?.updateNowPlaying(isPlaying: player.rate > 0.01)
            }
        }
        bindEndObserver(to: player.currentItem)
    }

    private func bindEndObserver(to item: AVPlayerItem?) {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        guard let item else { return }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleItemEnded()
            }
        }
    }

    private func togglePlay() {
        guard let player else { return }
        if player.rate > 0.01 {
            player.pause()
        } else {
            playAtCurrentRate()
        }
    }

    private func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        guard let player else { return }
        if #available(iOS 16.0, *) {
            player.defaultRate = rate
        }
        if player.rate > 0.01 {
            player.rate = rate
        }
        updateNowPlaying(isPlaying: player.rate > 0.01)
        floatingView?.setDisplayedPlaybackRate(rate)
        playlistController?.applyTransport(shuffle: shuffleOn, repeatMode: playlistRepeatMode, rate: rate)
    }

    private func setShuffleOn(_ on: Bool) {
        shuffleOn = on
        floatingView?.setShuffleOn(on)
        playlistController?.applyTransport(shuffle: on, repeatMode: playlistRepeatMode, rate: playbackRate)
    }

    private func cycleRepeatMode() {
        switch playlistRepeatMode {
        case .off: playlistRepeatMode = .all
        case .all: playlistRepeatMode = .one
        case .one: playlistRepeatMode = .off
        }
        floatingView?.setRepeatMode(playlistRepeatMode)
        playlistController?.applyTransport(shuffle: shuffleOn, repeatMode: playlistRepeatMode, rate: playbackRate)
    }

    private func playAtCurrentRate() {
        guard let player else { return }
        if #available(iOS 16.0, *) {
            player.defaultRate = playbackRate
        }
        player.play()
        if abs(player.rate - playbackRate) > 0.01 {
            player.rate = playbackRate
        }
    }

    // MARK: - Sleep Timer

    /// `nil` clears the timer; otherwise schedules pause after `duration` seconds.
    private func setSleepTimer(duration: TimeInterval?) {
        if let duration, duration > 0 {
            clearSleepTimer(notifyUI: false, analyticsAction: nil)
            sleepTimerEndsAt = Date().addingTimeInterval(duration)
            let work = DispatchWorkItem { [weak self] in
                self?.fireSleepTimer()
            }
            sleepTimerWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
            refreshSleepTimerUI()
            let minutes = Int((duration / 60).rounded())
            AppAnalytics.logSleepTimer(action: "set", minutes: minutes, host: AppAnalytics.privacyHost(streamURL))
        } else {
            let hadTimer = sleepTimerEndsAt != nil
            clearSleepTimer(notifyUI: true, analyticsAction: hadTimer ? "off" : nil)
        }
    }

    private func fireSleepTimer() {
        clearSleepTimer(notifyUI: false, analyticsAction: nil)
        player?.pause()
        floatingView?.setPlaying(false)
        updateNowPlaying(isPlaying: false)
        refreshSleepTimerUI()
        AppAnalytics.logSleepTimer(action: "fired", minutes: nil, host: AppAnalytics.privacyHost(streamURL))
    }

    private func clearSleepTimer(notifyUI: Bool, analyticsAction: String?) {
        sleepTimerWorkItem?.cancel()
        sleepTimerWorkItem = nil
        sleepTimerEndsAt = nil
        if let analyticsAction {
            AppAnalytics.logSleepTimer(
                action: analyticsAction,
                minutes: nil,
                host: AppAnalytics.privacyHost(streamURL)
            )
        }
        if notifyUI {
            refreshSleepTimerUI()
        }
    }

    private func refreshSleepTimerUI() {
        playlistController?.setSleepTimerEndDate(sleepTimerEndsAt)
        fullscreenController?.setSleepTimerEndDate(sleepTimerEndsAt)
    }

    private func isYouTubePlaybackPage() -> Bool {
        let host = webController?.webView?.url?.host?.lowercased() ?? ""
        if host.contains("youtube") || host == "youtu.be" || host.contains("youtube-nocookie") {
            return true
        }
        // Playback continues after the tab leaves YouTube; the stream host still identifies it.
        let streamHost = streamURL?.host?.lowercased() ?? ""
        return streamHost.contains("googlevideo")
    }

    private func refreshFloatingMySongButton() {
        guard let floating = floatingView else { return }
        guard let web = webController,
              let videoId = activeVideoId, videoId.count >= 6,
              isYouTubePlaybackPage()
        else {
            floating.setMySong(saved: false, visible: false)
            return
        }
        let saved = web.savesLibraryHistory
            && MySongsStore.shared.contains(containerID: web.libraryContainerID, videoId: videoId)
        floating.setMySong(saved: saved, visible: true)
    }

    private func mySongPresenter() -> UIViewController? {
        if let web = webController, web.view.window != nil { return web }
        return webController
    }

    private func toggleFloatingMySong() {
        guard let web = webController else { return }
        guard web.savesLibraryHistory else {
            if let presenter = mySongPresenter() {
                Toast.show("Not available in Private Browsing", from: presenter)
            }
            return
        }
        guard let videoId = activeVideoId, videoId.count >= 6, isYouTubePlaybackPage(),
              let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)") else { return }
        refreshPlaybackTitle()
        let containerID = web.libraryContainerID
        let title = nowPlayingTitle
        let artist = nowPlayingArtist
        let thumbnail = currentArtworkURL()
        if MySongsStore.shared.contains(containerID: containerID, videoId: videoId) {
            applyFloatingMySongToggle(
                containerID: containerID,
                title: title,
                url: url,
                videoId: videoId,
                artist: artist,
                thumbnail: thumbnail
            )
            return
        }
        guard let presenter = mySongPresenter() else { return }
        PremiumCoordinator.ensureCanSaveToMySongs(from: presenter) { [weak self] in
            self?.applyFloatingMySongToggle(
                containerID: containerID,
                title: title,
                url: url,
                videoId: videoId,
                artist: artist,
                thumbnail: thumbnail
            )
        }
    }

    private func applyFloatingMySongToggle(
        containerID: UUID,
        title: String,
        url: URL,
        videoId: String,
        artist: String?,
        thumbnail: URL?
    ) {
        let saved = MySongsStore.shared.toggle(
            containerID: containerID,
            title: title,
            url: url,
            videoId: videoId,
            artist: artist,
            thumbnailURL: thumbnail
        )
        refreshFloatingMySongButton()
        if let presenter = mySongPresenter() {
            Toast.show(saved ? "Added to My songs" : "Removed from My songs", from: presenter)
        }
    }

    private func seekBy(_ delta: TimeInterval) {
        let next = max(0, currentSeconds() + delta)
        let duration = player?.currentItem?.duration.seconds ?? .infinity
        let clamped = duration.isFinite ? min(next, max(duration - 0.05, 0)) : next
        seek(to: clamped) { [weak self] in
            self?.playAtCurrentRate()
        }
    }

    private func seekToFraction(_ fraction: Double) {
        let duration = player?.currentItem?.duration.seconds ?? 0
        guard duration.isFinite, duration > 0 else { return }
        seek(to: duration * min(max(fraction, 0), 1)) { [weak self] in
            self?.playAtCurrentRate()
        }
    }

    private func presentPlaylistPlayer() {
        dismissFloatingDockGuide()
        guard fullscreenController == nil else { return }
        guard let player, let host = hostView?.window?.rootViewController else { return }
        if let page = playlistController, page.presentingViewController != nil || page.view.window != nil {
            return
        }
        floatingView?.undockIfNeeded()
        floatingView?.isHidden = true
        floatingView?.playerLayer.player = nil
        if let page = playlistController {
            page.applyTransport(shuffle: shuffleOn, repeatMode: playlistRepeatMode, rate: playbackRate)
            present(page, from: host)
            return
        }
        guard let page = makePlaylistController(player: player) else { return }
        playlistController = page
        present(page, from: host)
    }

    /// Builds the playlist session and loads its tracks without showing the page.
    private func preparePlaylistSession() {
        guard playlistController == nil, let player else { return }
        guard let page = makePlaylistController(player: player) else { return }
        playlistController = page
        page.loadViewIfNeeded()
    }

    /// Opens the playback page over the floating window.
    func presentPlaybackPage() {
        presentPlaylistPlayer()
    }

    /// Replaces the open playlist with this album's songs. Page scrapes include other videos.
    func useAlbumPlaylist(_ playlistId: String) {
        let id = playlistId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.hasPrefix("OLAK") else { return }
        activeAlbumPlaylistId = id
        playlistController?.showAlbumPlaylist(id)
    }

    private func makePlaylistController(player: AVPlayer) -> CustomPipPlaylistPlayerViewController? {
        let page = CustomPipPlaylistPlayerViewController(
            player: player,
            title: nowPlayingTitle,
            currentSongTitle: activeSongTitle,
            currentVideoId: activeVideoId ?? YouTubeStreamResolver.videoId(from: webController?.webView?.url),
            playbackRate: playbackRate,
            shuffleOn: shuffleOn,
            repeatMode: playlistRepeatMode,
            webView: webController?.webView,
            albumPlaylistId: activeAlbumPlaylistId,
            accentColor: currentSpaceAccentColor(),
            libraryContainerID: webController?.libraryContainerID,
            savesToMySongs: webController?.savesLibraryHistory ?? false
        )
        page.onTogglePlay = { [weak self] in
            self?.togglePlay()
        }
        page.onSeekBy = { [weak self] delta in
            self?.seekBy(delta)
        }
        page.onSeekToFraction = { [weak self] fraction in
            self?.seekToFraction(fraction)
        }
        page.onPlaybackRate = { [weak self] rate in
            self?.setPlaybackRate(rate)
        }
        page.onShuffleChange = { [weak self] on in
            self?.setShuffleOn(on)
        }
        page.onRepeatCycle = { [weak self] in
            self?.cycleRepeatMode()
        }
        page.onFullscreen = { [weak self] in
            guard let self, self.fullscreenController == nil else { return }
            self.presentFullscreen()
        }
        page.onSleepTimer = { [weak self] seconds in
            self?.setSleepTimer(duration: seconds)
        }
        page.setSleepTimerEndDate(sleepTimerEndsAt)
        page.onReplay = { [weak self] in
            self?.seek(to: 0) { [weak self] in
                self?.playAtCurrentRate()
            }
        }
        page.onPlayTrack = { [weak self] track in
            self?.playPlaylistTrack(track)
        }
        page.onNowPlayingSnapshotChange = { [weak self] in
            guard let self else { return }
            self.updateNowPlaying(isPlaying: (self.player?.rate ?? 0) > 0.01)
        }
        page.onDismiss = { [weak self] in
            guard let self else { return }
            guard self.mode != .idle, let player = self.player else { return }
            self.floatingView?.playerLayer.player = player
            self.floatingView?.isHidden = false
            if let hostView = self.hostView, let floating = self.floatingView {
                hostView.bringSubviewToFront(floating)
            }
            if let layer = self.floatingView?.playerLayer {
                self.configureSystemPip(playerLayer: layer)
            }
            self.scheduleFloatingDockGuide()
        }
        return page
    }

    private func present(_ page: UIViewController, from host: UIViewController) {
        var presenter = host
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        presenter.present(page, animated: true)
    }

    private func playPlaylistTrack(_ track: CustomPipPlaylistPlayerViewController.Track) {
        playlistSwapGeneration += 1
        let generation = playlistSwapGeneration
        let fallbackTitle = track.title
        Task { @MainActor in
            do {
                let playback = try await YouTubeStreamResolver.resolve(videoId: track.videoId)
                guard generation == self.playlistSwapGeneration, self.player != nil else { return }
                guard let url = playback.preferredStreamURL() else {
                    self.playlistController?.noteTrackUnavailable(stillPlaying: self.activeVideoId)
                    return
                }
                let resolved = playback.title.trimmingCharacters(in: .whitespacesAndNewlines)
                self.replacePlayerItem(
                    url: url,
                    title: resolved.isEmpty ? fallbackTitle : resolved,
                    videoId: track.videoId
                )
            } catch {
                guard generation == self.playlistSwapGeneration else { return }
                self.playlistController?.noteTrackUnavailable(stillPlaying: self.activeVideoId)
            }
        }
    }

    private func replacePlayerItem(url: URL, title: String, videoId: String) {
        guard let player else { return }
        let headers = YouTubeStreamResolver.streamPlaybackHeaders
        let options: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        playbackTitleOverride = title
        activeSongTitle = title
        nowPlayingTitle = title
        applyTitleMetadata(to: item)
        streamURL = url
        streamHeaders = headers
        activeVideoId = videoId
        isSwappingPlaylistItem = true
        bindEndObserver(to: item)
        observeItemStatus(item)
        observePresentationSize(item)
        player.replaceCurrentItem(with: item)
        playAtCurrentRate()
        updateNowPlaying(isPlaying: true)
        recordPlaybackHistory()
    }

    private func recordPlaybackHistory() {
        guard let web = webController, web.savesLibraryHistory else { return }
        refreshPlaybackTitle()
        let title = nowPlayingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = playbackHistoryURL() else { return }
        PlaybackHistoryStore.shared.record(
            containerID: web.libraryContainerID,
            title: title,
            url: url,
            videoId: activeVideoId,
            artist: nowPlayingArtist
        )
    }

    private func playbackHistoryURL() -> URL? {
        if let id = activeVideoId, id.count >= 6 {
            let host = webController?.webView?.url?.host?.lowercased() ?? ""
            if host.contains("youtube") || host == "youtu.be" || host.contains("youtube-nocookie") {
                return URL(string: "https://www.youtube.com/watch?v=\(id)")
            }
        }
        guard let page = webController?.webView?.url else { return nil }
        let scheme = page.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return nil }
        return page
    }

    private func presentFullscreen() {
        dismissFloatingDockGuide()
        guard let player else { return }
        guard let presenter = fullscreenPresenter() else { return }
        floatingView?.undockIfNeeded()
        floatingView?.isHidden = true
        // One layer at a time, so the fullscreen page actually shows the picture.
        floatingView?.playerLayer.player = nil
        playlistController?.setVideoLayerAttached(false)
        let fromPlaylist = presenter === playlistController
        let full = CustomPipFullscreenViewController(
            player: player,
            prefersLandscape: videoAspect >= 1,
            openInPortrait: fromPlaylist && !PlatformSupport.isMacInterface,
            playbackRate: playbackRate
        )
        full.onTogglePlay = { [weak self] in self?.togglePlay() }
        full.onSeekBy = { [weak self] d in self?.seekBy(d) }
        full.onSeekToFraction = { [weak self] f in self?.seekToFraction(f) }
        full.onPlaybackRate = { [weak self] rate in
            self?.setPlaybackRate(rate)
            self?.floatingView?.setDisplayedPlaybackRate(rate)
        }
        full.onSleepTimer = { [weak self] seconds in
            self?.setSleepTimer(duration: seconds)
        }
        full.setSleepTimerEndDate(sleepTimerEndsAt)
        full.onDismiss = { [weak self] in
            guard let self else { return }
            self.fullscreenController = nil
            if self.playlistController?.presentingViewController != nil
                || self.playlistController?.view.window != nil {
                self.playlistController?.setVideoLayerAttached(true)
                self.floatingView?.isHidden = true
                self.floatingView?.playerLayer.player = nil
            } else {
                self.floatingView?.playerLayer.player = self.player
                self.floatingView?.isHidden = false
                if let hostView = self.hostView, let floating = self.floatingView {
                    hostView.bringSubviewToFront(floating)
                }
                if let layer = self.floatingView?.playerLayer {
                    self.configureSystemPip(playerLayer: layer)
                }
                self.scheduleFloatingDockGuide()
            }
            // Ensure browser returns to portrait after landscape fullscreen.
            if self.videoAspect >= 1 {
                self.requestPortraitOrientation()
            }
        }
        fullscreenController = full
        presenter.present(full, animated: true)
    }

    private func currentSpaceAccentColor() -> UIColor {
        if let browser = hostView?.window?.rootViewController as? BrowserViewController {
            return browser.currentSpaceAccentColor()
        }
        return AccountColor.color(at: 0)
    }

    /// Playlist page is already covering the browser, so fullscreen has to be presented from that page.
    private func fullscreenPresenter() -> UIViewController? {
        if let playlist = playlistController, playlist.view.window != nil, playlist.presentedViewController == nil {
            return playlist
        }
        guard var presenter = hostView?.window?.rootViewController else { return nil }
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        return presenter
    }

    private func requestPortraitOrientation() {
        guard let scene = hostView?.window?.windowScene
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }
        hostView?.window?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
    }

    private func currentSeconds() -> Double {
        guard let t = player?.currentTime(), t.isNumeric, !t.seconds.isNaN else { return 0 }
        return max(0, t.seconds)
    }

    private func durationSeconds() -> Double {
        guard let d = player?.currentItem?.duration, d.isNumeric, !d.seconds.isNaN else { return 0 }
        return max(0, d.seconds)
    }

    private func seek(to seconds: Double, completion: (() -> Void)? = nil) {
        guard let player else {
            completion?()
            return
        }
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 0.25, preferredTimescale: 600)) { _ in
            DispatchQueue.main.async {
                self.updateNowPlaying(isPlaying: (self.player?.rate ?? 0) > 0.01)
                completion?()
            }
        }
    }

    private func addTimeObserver() {
        removeTimeObserver()
        guard let player else { return }
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            guard let self else { return }
            let current = self.currentSeconds()
            let duration = self.durationSeconds()
            self.floatingView?.updateProgress(current: current, duration: duration)
            self.playlistController?.notePlaybackProgress(current: current, duration: duration)
        }
    }

    private func removeTimeObserver() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
    }

    // MARK: - Lifecycle handoff

    @objc private func appDidEnterBackground() {
        guard mode == .custom, !isHandoffInProgress else { return }
        let playing = (player?.rate ?? 0) > 0.01
        PipProbe.log("customPip.background.keepAudio", ["playing": playing])
        if playing {
            playAtCurrentRate()
        }
        updateNowPlaying(isPlaying: playing)
    }

    @objc private func appWillEnterForeground() {
        // Prefer become-active for restore (after animations).
    }

    @objc private func appDidBecomeActive() {
        guard mode == .system || (mode == .custom && pipController?.isPictureInPictureActive == true) else { return }
        if didUserCloseSystemPip || suppressForegroundRestore {
            suppressForegroundRestore = false
            if didUserCloseSystemPip {
                stop(reason: "systemPipClosed")
            }
            return
        }
        restoreCustomFromSystemPiP()
    }

    private func handoffToSystemPiP() {
        guard let pipController, pipController.isPictureInPicturePossible else {
            // Keep AVPlayer playing in background via audio session; no visual PiP.
            PipProbe.log("customPip.handoff.skip", ["why": "pipNotPossible"])
            updateNowPlaying(isPlaying: (player?.rate ?? 0) > 0)
            return
        }
        isHandoffInProgress = true
        let seconds = currentSeconds()
        if let item = player?.currentItem {
            applyTitleMetadata(to: item)
        }
        PipProbe.log("customPip.handoff.toSystem", ["t": String(format: "%.2f", seconds)])
        floatingView?.undockIfNeeded()
        floatingView?.isHidden = true
        pipController.startPictureInPicture()
        // Ensure playback continues.
        player?.play()
        mode = .system
        updateNowPlaying(isPlaying: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.isHandoffInProgress = false
        }
    }

    private func restoreCustomFromSystemPiP() {
        guard !isHandoffInProgress else { return }
        isHandoffInProgress = true
        let seconds = currentSeconds()
        PipProbe.log("customPip.handoff.toCustom", ["t": String(format: "%.2f", seconds)])
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        floatingView?.isHidden = false
        if let hostView, let floatingView {
            hostView.bringSubviewToFront(floatingView)
        }
        scheduleFloatingDockGuide()
        seek(to: seconds) { [weak self] in
            self?.playAtCurrentRate()
            self?.mode = .custom
            self?.floatingView?.setPlaying(true)
            self?.updateNowPlaying(isPlaying: true)
            self?.isHandoffInProgress = false
        }
    }

    // MARK: - Sticky

    private func handleItemEnded() {
        if playlistController?.handlePlaybackEnded() == true {
            return
        }
        // Repeat stays on after leaving the playlist page, including a single video.
        if playlistRepeatMode != .off {
            seek(to: 0) { [weak self] in
                self?.playAtCurrentRate()
            }
            return
        }
        floatingView?.setPlaying(false)
        updateNowPlaying(isPlaying: false)
        guard AppSettings.stickyPictureInPicture, let web = webController else {
            return
        }
        PipProbe.log("customPip.ended.sticky", ["host": streamURL?.host ?? "?"])
        // Ask page sticky path to advance; then try custom again, else legacy.
        MediaPlaybackSupport.applyStickyPrefer(in: web.webView, prefer: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self, weak web] in
            guard let self, let web else { return }
            if let next = web.pipStreamCandidate, next.url != self.streamURL {
                let host = self.hostView
                self.stop(reason: "stickyNext")
                if let host {
                    _ = self.startFromUserAction(web: web, hostView: host, completion: nil)
                }
            } else {
                // Fall back to legacy sticky PiP on the page.
                let host = self.hostView
                self.stop(reason: "stickyLegacy")
                web.enterPictureInPictureFromUserAction(showFailureToast: false, completion: nil)
                _ = host
            }
        }
    }

    // MARK: - Now Playing

    private func remoteCommandsEnabled(_ on: Bool) {
        let center = MPRemoteCommandCenter.shared()
        let commands: [MPRemoteCommand] = [
            center.playCommand,
            center.pauseCommand,
            center.togglePlayPauseCommand,
            center.changePlaybackPositionCommand,
            center.skipForwardCommand,
            center.skipBackwardCommand,
            center.nextTrackCommand,
            center.previousTrackCommand
        ]
        commands.forEach {
            $0.removeTarget(nil)
            $0.isEnabled = on
        }
        guard on else {
            UIApplication.shared.endReceivingRemoteControlEvents()
            return
        }
        UIApplication.shared.beginReceivingRemoteControlEvents()
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.preferredIntervals = [10]
        center.playCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.playAtCurrentRate() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.player?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.togglePlay() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let seconds = event.positionTime
            DispatchQueue.main.async { self?.seek(to: seconds) }
            return .success
        }
        center.skipForwardCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.seekBy(10) }
            return .success
        }
        center.skipBackwardCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.seekBy(-10) }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.remoteNextTrack() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            DispatchQueue.main.async { self?.remotePreviousTrack() }
            return .success
        }
    }

    /// Headphone double-press: next song, or the current song again when repeat is on.
    private func remoteNextTrack() {
        preparePlaylistSession()
        if playlistController?.skipToNextTrack() == true { return }
        guard playlistRepeatMode != .off else { return }
        seek(to: 0) { [weak self] in
            self?.playAtCurrentRate()
        }
    }

    /// Headphone triple-press always goes to the previous song.
    private func remotePreviousTrack() {
        preparePlaylistSession()
        _ = playlistController?.skipToPreviousTrack()
    }

    /// Title and cover shown in Control Center, the lock screen, and system PiP.
    private func applyTitleMetadata(to item: AVPlayerItem) {
        refreshPlaybackTitle()
        var metadata: [AVMetadataItem] = [Self.titleMetadataItem(nowPlayingTitle)]
        if let artworkJPEG {
            metadata.append(Self.artworkMetadataItem(artworkJPEG))
        }
        item.externalMetadata = metadata
    }

    /// The system controller shows the song that is playing, not the page or playlist name.
    private func refreshPlaybackTitle() {
        let id = activeVideoId ?? ""
        let snapshot = playlistController?.nowPlayingSnapshot()
        nowPlayingArtist = snapshot?.artist
        let candidates = [
            snapshot?.title,
            playbackTitleOverride,
            activeSongTitle,
            id.count >= 6 ? YouTubeStreamResolver.cachedTitle(for: id) : nil
        ]
        for raw in candidates {
            let title = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if Self.isSongTitle(title, videoId: id) {
                nowPlayingTitle = title
                return
            }
        }
        let page = webController?.webView?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if Self.isSongTitle(page, videoId: id) {
            nowPlayingTitle = page
            return
        }
        if !Self.isSongTitle(nowPlayingTitle, videoId: id) || Self.looksLikeMediaAddress(nowPlayingTitle) {
            nowPlayingTitle = Self.siteName(for: webController?.webView?.url) ?? "Video"
        }
    }

    private static func isSongTitle(_ title: String, videoId: String) -> Bool {
        let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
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
        return !looksLikeMediaAddress(cleaned)
    }

    private static func playbackTitle(preferred: String?, pageURL: URL?) -> String {
        let trimmed = preferred?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty, !looksLikeMediaAddress(trimmed) { return trimmed }
        return siteName(for: pageURL) ?? "Video"
    }

    private static func looksLikeMediaAddress(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("://") { return true }
        if lower.hasSuffix(".mp4") || lower.hasSuffix(".m3u8") || lower.hasSuffix(".webm") || lower.hasSuffix(".mov") {
            return true
        }
        if text.contains(" ") { return false }
        if lower.contains("fbcdn") || lower.contains("twimg") || lower.contains("googlevideo") { return true }
        return false
    }

    private static func siteName(for url: URL?) -> String? {
        let host = url?.host?.lowercased() ?? ""
        if host.contains("youtube") || host == "youtu.be" { return "YouTube" }
        if host == "x.com" || host.hasSuffix(".x.com") || host.contains("twitter.com") { return "X" }
        if host.contains("facebook") || host == "fb.watch" || host.hasSuffix(".fb.com") { return "Facebook" }
        return nil
    }

    private func updateNowPlaying(isPlaying: Bool) {
        refreshPlaybackTitle()
        refreshArtworkIfNeeded()
        refreshFloatingMySongButton()
        publishNowPlaying(isPlaying: isPlaying)
    }

    private func publishNowPlaying(isPlaying: Bool) {
        let rate = isPlaying ? Double(playbackRate) : 0
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: nowPlayingTitle,
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(playbackRate),
            MPNowPlayingInfoPropertyMediaType: NSNumber(value: MPNowPlayingInfoMediaType.video.rawValue),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentSeconds()
        ]
        let artist = nowPlayingArtist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !artist.isEmpty, artist.caseInsensitiveCompare(nowPlayingTitle) != .orderedSame, artist.lowercased() != "youtube" {
            info[MPMediaItemPropertyArtist] = artist
        } else if let site = Self.siteName(for: webController?.webView?.url), site != nowPlayingTitle {
            info[MPMediaItemPropertyArtist] = site
        }
        if let nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        }
        if let item = player?.currentItem {
            let duration = item.duration
            if duration.isNumeric, !duration.seconds.isNaN, duration.seconds > 0 {
                info[MPMediaItemPropertyPlaybackDuration] = duration.seconds
            }
        }
        let center = MPNowPlayingInfoCenter.default()
        center.playbackState = isPlaying ? .playing : .paused
        center.nowPlayingInfo = info
    }

    private func currentArtworkURL() -> URL? {
        if let url = playlistController?.nowPlayingSnapshot().artworkURL { return url }
        guard let id = activeVideoId, id.count >= 6 else { return nil }
        let host = webController?.webView?.url?.host?.lowercased() ?? ""
        guard host.contains("youtube") || host == "youtu.be" else { return nil }
        return URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
    }

    private func refreshArtworkIfNeeded() {
        guard let url = currentArtworkURL(), artworkFailedURL != url else { return }
        if artworkSourceURL == url, nowPlayingArtwork != nil { return }
        if artworkTask != nil, artworkSourceURL == url { return }
        artworkTask?.cancel()
        nowPlayingArtwork = nil
        artworkJPEG = nil
        artworkSourceURL = url
        let videoId = activeVideoId
        artworkTask = URLSession.shared.dataTask(with: url) { [weak self] data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 200
            let image = data.flatMap { UIImage(data: $0) }
            DispatchQueue.main.async {
                guard let self, self.artworkSourceURL == url, self.activeVideoId == videoId else { return }
                self.artworkTask = nil
                guard status < 400, let image, image.size.width > 1, let jpeg = image.jpegData(compressionQuality: 0.85) else {
                    self.artworkFailedURL = url
                    self.artworkSourceURL = nil
                    return
                }
                self.artworkJPEG = jpeg
                self.nowPlayingArtwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                if let item = self.player?.currentItem {
                    self.applyTitleMetadata(to: item)
                }
                self.publishNowPlaying(isPlaying: (self.player?.rate ?? 0) > 0.01)
            }
        }
        artworkTask?.resume()
    }

    private static func titleMetadataItem(_ title: String) -> AVMutableMetadataItem {
        let metadata = AVMutableMetadataItem()
        metadata.identifier = .commonIdentifierTitle
        metadata.value = title as NSString
        metadata.extendedLanguageTag = "und"
        return metadata
    }

    private static func artworkMetadataItem(_ jpeg: Data) -> AVMutableMetadataItem {
        let metadata = AVMutableMetadataItem()
        metadata.identifier = .commonIdentifierArtwork
        metadata.value = jpeg as NSData
        metadata.dataType = kCMMetadataBaseDataType_JPEG as String
        metadata.extendedLanguageTag = "und"
        return metadata
    }

    private func clearNowPlaying() {
        remoteCommandsEnabled(false)
        let center = MPNowPlayingInfoCenter.default()
        center.playbackState = .stopped
        center.nowPlayingInfo = nil
    }
}

extension CustomPipController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            self.mode = .system
            self.floatingView?.isHidden = true
            PipProbe.log("customPip.system.started", [:])
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(
        _ pictureInPictureController: AVPictureInPictureController
    ) {
        Task { @MainActor in
            PipProbe.log("customPip.system.stopped", [
                "handoff": self.isHandoffInProgress,
                "appState": UIApplication.shared.applicationState.rawValue
            ])
            if UIApplication.shared.applicationState != .active, !self.isHandoffInProgress {
                // User closed system PiP while in background.
                self.didUserCloseSystemPip = true
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor in
            PipProbe.log("customPip.system.fail", ["error": error.localizedDescription])
            self.floatingView?.isHidden = false
            self.scheduleFloatingDockGuide()
            self.mode = .custom
            self.player?.play()
            self.isHandoffInProgress = false
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor in
            self.restoreCustomFromSystemPiP()
            completionHandler(true)
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

/// X master playlists list an audio-only rendition first. AVPlayer stays on it,
/// so the clock moves and the picture stays black. Drop that rendition and keep
/// the audio group attached to the video variants.
private enum XHLSPlayablePlaylist {
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    static func shouldRewrite(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        guard host.contains("twimg.com") else { return false }
        let full = url.absoluteString.lowercased()
        return url.path.lowercased().hasSuffix(".m3u8") || full.contains(".m3u8")
    }

    static func rewrittenFile(for url: URL, headers: [String: String]) async -> URL? {
        let sibling = masterSibling(of: url)
        if let sibling, let file = await fetchAndRewrite(sibling, headers: headers) {
            return file
        }
        return await fetchAndRewrite(url, headers: headers)
    }

    /// `/pl/mp4a/<bitrate>/file.m3u8` → `/pl/file.m3u8`.
    private static func masterSibling(of url: URL) -> URL? {
        let parts = url.path.split(separator: "/").map(String.init)
        let markers = ["mp4a", "avc1", "hvc1", "hev1", "vp09", "av01"]
        guard let idx = parts.firstIndex(where: { markers.contains($0.lowercased()) }),
              idx + 1 < parts.count - 1 else { return nil }
        var kept = parts
        kept.removeSubrange(idx...idx + 1)
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.path = "/" + kept.joined(separator: "/")
        return components.url
    }

    private static func fetchAndRewrite(_ url: URL, headers: [String: String]) async -> URL? {
        var request = URLRequest(url: url, timeoutInterval: 8)
        for (key, value) in headers where !value.isEmpty {
            request.setValue(value, forHTTPHeaderField: key)
        }
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8),
                  let rewritten = rewriteMaster(text, base: url) else { return nil }
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("x-hls-\(UUID().uuidString).m3u8")
            try rewritten.write(to: file, atomically: true, encoding: .utf8)
            PipProbe.log("xHls.rewrite", ["host": url.host ?? "?", "ok": true])
            return file
        } catch {
            PipProbe.log("xHls.rewrite", ["host": url.host ?? "?", "ok": false])
            return nil
        }
    }

    private static func rewriteMaster(_ text: String, base: URL) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        guard lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) else { return nil }
        var output: [String] = []
        var keptVideo = false
        var hasAudio = false
        var index = 0
        while index < lines.count {
            let line = lines[index]
            if line.isEmpty {
                index += 1
                continue
            }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                var next = index + 1
                while next < lines.count, lines[next].isEmpty { next += 1 }
                guard next < lines.count, !lines[next].hasPrefix("#") else {
                    output.append(line)
                    index += 1
                    continue
                }
                let absolute = absolutize(lines[next], base: base)
                if isAudioOnlyVariant(inf: line, uri: absolute) {
                    // Leave the separate audio rendition out so AVPlayer does not stay on it.
                } else {
                    output.append(line)
                    output.append(absolute)
                    keptVideo = true
                    if variantCarriesAudio(inf: line) { hasAudio = true }
                }
                index = next + 1
                continue
            }
            if line.hasPrefix("#EXT-X-MEDIA:") {
                let rewritten = rewriteMediaURI(line, base: base)
                output.append(rewritten)
                if rewritten.uppercased().contains("TYPE=AUDIO") { hasAudio = true }
            } else {
                output.append(line)
            }
            index += 1
        }
        guard keptVideo, hasAudio else { return nil }
        return output.joined(separator: "\n") + "\n"
    }

    /// A video variant whose CODECS already include an audio codec is a combined rendition.
    private static func variantCarriesAudio(inf: String) -> Bool {
        guard let codecs = attribute(inf, named: "CODECS")?.lowercased() else { return false }
        let videoMarkers = ["avc1", "hvc1", "hev1", "vp09", "vp9", "av01", "dvh1"]
        guard videoMarkers.contains(where: { codecs.contains($0) }) else { return false }
        let audioMarkers = ["mp4a", "opus", "ac-3", "ec-3"]
        return audioMarkers.contains(where: { codecs.contains($0) })
    }

    private static func isAudioOnlyVariant(inf: String, uri: String) -> Bool {
        let lowerURI = uri.lowercased()
        let pathIsAudio = (lowerURI.contains("/mp4a/") || lowerURI.contains("/aud/"))
            && !lowerURI.contains("avc1")
            && !lowerURI.contains("hvc1")
            && !lowerURI.contains("hev1")
            && !lowerURI.contains("vp09")
            && !lowerURI.contains("av01")
        if pathIsAudio { return true }
        guard let codecs = attribute(inf, named: "CODECS")?.lowercased() else { return false }
        let videoMarkers = ["avc1", "hvc1", "hev1", "vp09", "vp9", "av01", "dvh1"]
        if videoMarkers.contains(where: { codecs.contains($0) }) { return false }
        return codecs.contains("mp4a") || codecs.contains("opus")
            || codecs.contains("ac-3") || codecs.contains("ec-3")
    }

    private static func rewriteMediaURI(_ line: String, base: URL) -> String {
        guard let raw = attribute(line, named: "URI") else { return line }
        let absolute = absolutize(raw, base: base)
        return line.replacingOccurrences(of: "URI=\"\(raw)\"", with: "URI=\"\(absolute)\"")
    }

    private static func attribute(_ line: String, named name: String) -> String? {
        let key = name + "=\""
        guard let start = line.range(of: key) else { return nil }
        let rest = line[start.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    private static func absolutize(_ raw: String, base: URL) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed) else { return trimmed }
        if parsed.scheme != nil { return parsed.absoluteString }
        return URL(string: trimmed, relativeTo: base)?.absoluteURL.absoluteString ?? trimmed
    }
}

/// Shared sleep-timer presets and labels for the playback page and fullscreen chrome.
enum PipSleepTimer {
    static let presets: [(title: String, minutes: Int)] = [
        ("10 Minutes", 10),
        ("15 Minutes", 15),
        ("30 Minutes", 30),
        ("45 Minutes", 45),
        ("1 Hour", 60)
    ]

    static let maxCustomMinutes = 12 * 60

    static func remaining(until endsAt: Date?) -> TimeInterval? {
        guard let endsAt else { return nil }
        let left = endsAt.timeIntervalSinceNow
        return left > 0.05 ? left : nil
    }

    static func remainingLabel(for seconds: TimeInterval) -> String {
        let total = max(Int(seconds.rounded(.up)), 1)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d left", hours, minutes, secs)
        }
        if minutes > 0 {
            return String(format: "%d:%02d left", minutes, secs)
        }
        return String(format: "%d sec left", secs)
    }
}
