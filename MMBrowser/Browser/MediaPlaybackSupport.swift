import AVFoundation
import UIKit
import WebKit

/// Background audio + Picture-in-Picture helpers for cleaner video browsing.
enum MediaPlaybackSupport {
    static let pipHandlerName = "mmMediaPip"

    /// Activates `.playback` only when the browser is about to play or keep media alive.
    /// Do not call on app launch or WebView creation — that interrupts other apps' audio.
    static func configureAudioSessionIfNeeded(forceReactivate: Bool = false) {
        guard AppSettings.backgroundAudioEnabled || AppSettings.pictureInPictureEnabled else { return }
        let session = AVAudioSession.sharedInstance()
        // Re-calling setActive while system PiP is playing causes a one-frame audio glitch
        // as the app backgrounds. Skip when the session is already in .playback.
        if !forceReactivate, session.category == .playback {
            return
        }
        do {
            // Avoid `.allowAirPlay` here — with `.playback` + `.default` it can return OSStatus -50.
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true, options: [])
        } catch {
            // Retry without mode if the first combination is rejected on some iOS builds.
            do {
                try session.setCategory(.playback)
                try session.setActive(true)
            } catch {
                print("[MediaPlayback] audio session: \(error.localizedDescription)")
            }
        }
    }

    static func apply(to configuration: WKWebViewConfiguration) {
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = AppSettings.pictureInPictureEnabled
        if #available(iOS 15.0, *) {
            // Prefer HTML5 media without forcing user gesture on mute-friendly sites.
            configuration.mediaTypesRequiringUserActionForPlayback = []
        }
        // Media user script is installed on demand for likely video hosts (see WebViewController)
        // so non-video pages skip the large document-start payload.
    }

    /// Full PiP / background-audio bridge. Install before loading a media host document.
    static var mediaUserScript: WKUserScript {
        WKUserScript(source: mediaScriptSource, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }

    /// Raw bridge source for document-start install and runtime re-injection after SPA navigations.
    static var mediaScriptSource: String { makeMediaScriptSource() }

    static func shouldInstallScript(for url: URL?) -> Bool {
        isLikelyMediaHost(url)
    }

    /// Hosts where the heavy media/PiP document-start script is worth installing.
    /// Sourced from US Similarweb Top 100 (May 2026) sites with native/embedded video pages,
    /// plus common streamers and existing international video hosts.
    static let mediaHostSuffixes: [String] = [
        // YouTube
        "youtube.com", "youtu.be", "youtube-nocookie.com",
        // Social / short video (US Top 100 + peers)
        "x.com", "twitter.com",
        // Note: facebook.com / fb.com / messenger omitted — heavy document-start PiP bridge
        // caused first-load cancel+reload white screens; install on demand when a video plays.
        "instagram.com",
        "tiktok.com", "reddit.com", "linkedin.com", "pinterest.com",
        "discord.com", "threads.net",
        // Subscription / live streaming
        "netflix.com", "twitch.tv", "hulu.com", "disneyplus.com",
        "max.com", "hbomax.com", "peacocktv.com", "primevideo.com",
        "paramountplus.com", "apple.com", // TV+ / product trailers on apple.com
        "tv.apple.com", "spotify.com", "kick.com", "rumble.com",
        "tubi.tv", "pluto.tv", "crunchyroll.com", "vimeo.com", "dailymotion.com",
        // Sports / entertainment video
        "espn.com", "mlb.com", "nba.com", "nfl.com", "nhl.com",
        "imdb.com", "fandom.com", "roblox.com",
        // News with HTML5 video players (US Top 100)
        "cnn.com", "foxnews.com", "nytimes.com", "bbc.com", "bbc.co.uk",
        "msn.com", "yahoo.com", "aol.com", "people.com", "weather.com",
        "nbcnews.com", "abcnews.go.com", "cbsnews.com", "usatoday.com",
        "washingtonpost.com", "theguardian.com",
        // Commerce with frequent product / Prime video
        "amazon.com",
        // China / regional video (kept for multi-market users)
        "bilibili.com", "bilibili.tv", "b23.tv",
        "iqiyi.com", "youku.com", "douyin.com"
    ]

    static func isLikelyMediaHost(_ url: URL?) -> Bool {
        isLikelyMediaHost(url?.host)
    }

    static func isLikelyMediaHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased(), !host.isEmpty else { return false }
        if YouTubeDarkMode.isYouTubeHost(host) { return true }
        return mediaHostSuffixes.contains { host == $0 || host.hasSuffix(".\($0)") }
    }

    /// Shared with the injected script so runtime gating matches install policy.
    private static var mediaHostGateJS: String {
        let json = (try? JSONSerialization.data(withJSONObject: mediaHostSuffixes, options: []))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        return """
        function __mmIsLikelyMediaHost(hostname) {
          var h = (hostname || '').toLowerCase();
          if (!h) return false;
          if (h === 'youtu.be' || h.indexOf('youtube.com') !== -1 || h.indexOf('youtube-nocookie.com') !== -1) return true;
          var keys = \(json);
          for (var i = 0; i < keys.length; i++) {
            var k = keys[i];
            if (h === k || (h.length > k.length && h.slice(-(k.length + 1)) === '.' + k)) return true;
          }
          return false;
        }
        """
    }

    /// Re-assert playback after the app backgrounds (YouTube Music pauses on visibilitychange).
    /// When system PiP is already healthy, do a single no-op check — repeated play()/audio-session
    /// activation is what causes the double stutter as the app suspends.
    static func keepBackgroundMediaAlive(in webView: WKWebView?) {
        guard let webView else { return }
        guard AppSettings.backgroundAudioEnabled || AppSettings.stickyPictureInPicture else { return }
        configureAudioSessionIfNeeded()
        webView.evaluateJavaScript(keepBackgroundAliveJS) { result, _ in
            let status = (result as? String) ?? ""
            if status == "healthy" { return }
            // YTM / non-PiP pages often pause again shortly after the first resume.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                webView.evaluateJavaScript(keepBackgroundAliveJS, completionHandler: nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) {
                webView.evaluateJavaScript(keepBackgroundAliveJS, completionHandler: nil)
            }
        }
    }

    /// Call after in-app UI or snapshot work that may interrupt HTML5 video.
    /// Skips while Picture in Picture owns the video so returning to the app does not reclaim it.
    static func resumeMediaIfNeeded(in webView: WKWebView?) {
        guard let webView else { return }
        webView.evaluateJavaScript(resumeJS, completionHandler: nil)
    }

    /// Pause inline HTML5 media when a tab is no longer selected.
    /// Skips active PiP. Background Audio keep-alive is for *app* background (same tab),
    /// not for tab switches — except continuous music hosts (YouTube Music).
    static func pauseMediaIfNeeded(in webView: WKWebView?, owner: WebViewController? = nil) {
        guard let webView else { return }
        if let owner {
            if owner.isPictureInPictureActive || PipSession.isOwner(owner) { return }
            // Short-form / feed video must stop on tab leave; only music hosts keep playing.
            if AppSettings.backgroundAudioEnabled, YouTubeDarkMode.isYouTubeMusic(webView.url) { return }
        }
        webView.evaluateJavaScript(pauseInactiveTabJS, completionHandler: nil)
    }

    /// Clear the tab-deselected suppress flag when this web page is shown again.
    static func noteTabBecameActive(in webView: WKWebView?) {
        guard let webView else { return }
        webView.evaluateJavaScript("try { window.__mmTabInactive = false; } catch (e) {}", completionHandler: nil)
    }

    /// Reinforce PiP after the host app becomes active (YouTube otherwise reclaiming inline).
    static func reinforcePictureInPictureIfNeeded(in webView: WKWebView?) {
        guard let webView, AppSettings.pictureInPictureEnabled else { return }
        webView.evaluateJavaScript(reinforcePipJS, completionHandler: nil)
    }

    /// Enter PiP for the best matching video (menu / native floating button).
    /// Completion receives `(ok, detail)` where `detail` is a short failure/stage string for toasts.
    static func enterPictureInPicture(
        in webView: WKWebView?,
        completion: ((Bool) -> Void)? = nil
    ) {
        enterPictureInPicture(in: webView, detailedCompletion: { ok, _ in
            completion?(ok)
        })
    }

    static func enterPictureInPicture(
        in webView: WKWebView?,
        detailedCompletion: ((Bool, String) -> Void)? = nil
    ) {
        guard let webView, AppSettings.pictureInPictureEnabled else {
            let reason = webView == nil ? "nilWebView" : "pipDisabled"
            PipProbe.log("enter.native.skip", [
                "reason": reason,
                "sticky": AppSettings.stickyPictureInPicture
            ])
            detailedCompletion?(false, reason)
            return
        }
        let host = webView.url?.host ?? "?"
        let allowsPiP: Bool = {
            if #available(iOS 14.0, *) {
                return webView.configuration.allowsPictureInPictureMediaPlayback
            }
            return true
        }()
        PipProbe.log("enter.native.begin", [
            "host": host,
            "url": webView.url?.absoluteString ?? "",
            "sticky": AppSettings.stickyPictureInPicture,
            "isMusic": YouTubeDarkMode.isYouTubeMusic(webView.url),
            "allowsPiP": allowsPiP
        ])
        configureAudioSessionIfNeeded()
        PipProbe.requestTabDump(reason: "enter.native.begin")
        probePageState(in: webView, reason: "enter.beforeBridge")
        ensureBridgeReady(in: webView) { reinjected in
            PipProbe.log("enter.bridge.ready", [
                "host": host,
                "reinjected": reinjected
            ])
            probePageState(in: webView, reason: "enter.afterBridge")
            webView.evaluateJavaScript(enterPipJS) { result, error in
                var ok = false
                var detail = "unknown"
                if let error {
                    detail = "jsError:\(error.localizedDescription)"
                    PipProbe.log("enter.native.jsError", [
                        "host": host,
                        "error": error.localizedDescription
                    ])
                } else if let dict = result as? [String: Any] {
                    ok = (dict["ok"] as? Bool) ?? false
                    let stage = dict["stage"] as? String ?? "?"
                    let inPip = dict["inPip"] as? Bool ?? false
                    detail = ok ? (inPip ? "ok.inPip" : "ok.claimed") : "fail.\(stage)"
                    PipProbe.log("enter.native.result", [
                        "host": host,
                        "ok": ok,
                        "stage": stage,
                        "inPip": inPip,
                        "keepAlive": dict["keepAlive"] as? String ?? "",
                        "snapshot": dict["snapshot"] as Any,
                        "snapshotAfter": dict["snapshotAfter"] as Any,
                        "error": dict["error"] as? String ?? ""
                    ])
                } else if let flag = result as? Bool {
                    ok = flag
                    detail = flag ? "ok.bool" : "fail.bool"
                    PipProbe.log("enter.native.done", [
                        "host": host,
                        "ok": ok,
                        "legacyBool": true
                    ])
                } else {
                    detail = "badResult:\(String(describing: result))"
                    PipProbe.log("enter.native.badResult", [
                        "host": host,
                        "result": "\(result ?? "nil")"
                    ])
                }
                // Follow-up: async PiP latch often completes after the sync return.
                // Also abort unsupported webkit PiP that latches late (Simulator freeze).
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    let watchdog = """
                    (function(){
                      try {
                        if (typeof window.__mmAbortZombiePip !== 'function') return 'noAbort';
                        var vids = document.querySelectorAll('video');
                        for (var i = 0; i < vids.length; i++) {
                          var v = vids[i];
                          var support = null;
                          try {
                            if (typeof v.webkitSupportsPresentationMode === 'function') {
                              support = !!v.webkitSupportsPresentationMode('picture-in-picture');
                            }
                          } catch (e) {}
                          var inPip = false;
                          try {
                            inPip = v.webkitPresentationMode === 'picture-in-picture'
                              || document.pictureInPictureElement === v;
                          } catch (e2) {}
                          if (inPip && support === false) {
                            window.__mmAbortZombiePip('nativeWatchdog', v);
                            return 'aborted';
                          }
                        }
                        return 'ok';
                      } catch (e) { return 'err:' + String(e); }
                    })();
                    """
                    webView.evaluateJavaScript(watchdog) { result, _ in
                        PipProbe.log("enter.zombieWatchdog", [
                            "host": host,
                            "result": "\(result ?? "nil")"
                        ])
                        probePageState(in: webView, reason: "enter.after450ms")
                    }
                }
                detailedCompletion?(ok, detail)
            }
        }
    }

    /// Re-inject the media bridge when SPA navigations left a stub (`skipped`) or never installed it.
    /// Completion reports whether a reinject was performed.
    static func ensureBridgeReady(in webView: WKWebView, completion: ((Bool) -> Void)? = nil) {
        // Bump when PiP bridge behavior changes so open tabs pick up the fix.
        let expectedScriptVersion = 6
        let probe = """
        (function(){
          try {
            return {
              keepAlive: window.__mmMediaKeepAlive === true,
              skipped: window.__mmMediaKeepAlive === 'skipped',
              keepAliveRaw: String(window.__mmMediaKeepAlive),
              hasEnter: typeof window.__mmEnterPiP === 'function',
              scriptVersion: window.__mmMediaScriptVersion || 0,
              suppressed: !!window.__mmPipSuppressed,
              prefer: !!window.__mmPreferPip,
              videoCount: document.querySelectorAll('video').length
            };
          } catch (e) {
            return { keepAlive: false, skipped: false, hasEnter: false, scriptVersion: 0, error: String(e) };
          }
        })();
        """
        webView.evaluateJavaScript(probe) { result, error in
            if let error {
                PipProbe.log("enter.bridge.probeError", [
                    "host": webView.url?.host ?? "?",
                    "error": error.localizedDescription
                ])
            }
            let dict = result as? [String: Any]
            let keepAlive = (dict?["keepAlive"] as? Bool) ?? false
            let skipped = (dict?["skipped"] as? Bool) ?? false
            let hasEnter = (dict?["hasEnter"] as? Bool) ?? false
            let scriptVersion = (dict?["scriptVersion"] as? Int)
                ?? (dict?["scriptVersion"] as? Double).map { Int($0) }
                ?? 0
            let versionOK = scriptVersion >= expectedScriptVersion
            PipProbe.log("enter.bridge.probe", [
                "host": webView.url?.host ?? "?",
                "keepAlive": keepAlive,
                "skipped": skipped,
                "keepAliveRaw": dict?["keepAliveRaw"] as? String ?? "",
                "hasEnter": hasEnter,
                "scriptVersion": scriptVersion,
                "versionOK": versionOK,
                "suppressed": dict?["suppressed"] as? Bool ?? false,
                "prefer": dict?["prefer"] as? Bool ?? false,
                "videoCount": dict?["videoCount"] as? Int ?? -1,
                "error": dict?["error"] as? String ?? ""
            ])
            if keepAlive, hasEnter, versionOK {
                completion?(false)
                return
            }
            PipProbe.log("enter.bridge.reinject", [
                "host": webView.url?.host ?? "?",
                "skipped": skipped,
                "hasEnter": hasEnter,
                "scriptVersion": scriptVersion
            ])
            let reinject = """
            (function(){
              try {
                window.__mmPreferPip = true;
                window.__mmMediaKeepAlive = undefined;
                window.__mmMediaScriptVersion = 0;
                // Unwrap prior hooks so the new bridge can reinstall freeze-safe guards.
                var proto = HTMLVideoElement.prototype;
                if (proto && proto.__mmSetPresentationMode) {
                  proto.webkitSetPresentationMode = proto.__mmSetPresentationMode;
                  try { delete proto.__mmSetPresentationMode; } catch (e1) {
                    proto.__mmSetPresentationMode = undefined;
                  }
                }
                if (document.__mmExitPictureInPicture) {
                  document.exitPictureInPicture = document.__mmExitPictureInPicture;
                  try { delete document.__mmExitPictureInPicture; } catch (e2) {
                    document.__mmExitPictureInPicture = undefined;
                  }
                }
              } catch (e) {}
            })();
            """ + mediaScriptSource
            webView.evaluateJavaScript(reinject) { _, reinjectError in
                PipProbe.log("enter.bridge.reinject.done", [
                    "host": webView.url?.host ?? "?",
                    "error": reinjectError?.localizedDescription ?? ""
                ])
                completion?(true)
            }
        }
    }

    /// Snapshot page PiP state into console (async).
    static func probePageState(in webView: WKWebView?, reason: String) {
        guard PipProbe.isEnabled, let webView else { return }
        webView.evaluateJavaScript(pageProbeJS) { result, error in
            if let error {
                PipProbe.log("page.probe.error", ["reason": reason, "error": error.localizedDescription])
                return
            }
            if let dict = result as? [String: Any] {
                PipProbe.log("page.probe", ["reason": reason].merging(dict) { _, new in new })
            } else {
                PipProbe.log("page.probe.raw", ["reason": reason, "result": "\(result ?? "nil")"])
            }
        }
    }

    /// Seed page-level prefer flag after navigation (document scripts reset `window` state).
    static func seedStickyPrefer(in webView: WKWebView?) {
        guard let webView, AppSettings.pictureInPictureEnabled, AppSettings.stickyPictureInPicture else { return }
        webView.evaluateJavaScript("window.__mmPreferPip = true;", completionHandler: nil)
    }

    /// After a new page loads, restore sticky PiP intent and try to enter when a video exists.
    static func restoreStickyPictureInPictureIfNeeded(in webView: WKWebView?, completion: ((Bool) -> Void)? = nil) {
        guard let webView, AppSettings.pictureInPictureEnabled, AppSettings.stickyPictureInPicture else {
            completion?(false)
            return
        }
        webView.evaluateJavaScript("window.__mmPreferPip = true; true;") { _, _ in
            webView.evaluateJavaScript(enterPipJS) { result, _ in
                let ok: Bool
                if let dict = result as? [String: Any] {
                    ok = (dict["ok"] as? Bool) ?? false
                } else {
                    ok = (result as? Bool) ?? false
                }
                if !ok {
                    reinforcePictureInPictureIfNeeded(in: webView)
                }
                completion?(ok)
            }
        }
    }

    /// Sync sticky PiP intent into the page (survives full document loads via AppSettings).
    static func applyStickyPrefer(in webView: WKWebView?, prefer: Bool) {
        guard let webView else { return }
        let value = prefer ? "true" : "false"
        webView.evaluateJavaScript("window.__mmPreferPip = \(value);", completionHandler: nil)
    }

    /// Clear sticky intent and exit system PiP (used when another tab takes audio focus).
    static func releasePictureInPicture(in webView: WKWebView?) {
        guard let webView else { return }
        webView.evaluateJavaScript(releasePipJS, completionHandler: nil)
    }

    private static let releasePipJS = """
    (function() {
      try {
        // Block reclaim while system PiP teardown is still in flight.
        window.__mmPipSuppressed = true;
        window.__mmPreferPip = false;
        if (typeof window.__mmClearPreferPip === 'function') window.__mmClearPreferPip();
        document.querySelectorAll('video').forEach(function(v) {
          try { v.dataset.mmWantPip = '0'; } catch (e) {}
          try { v.dataset.mmWantPlay = '0'; } catch (e) {}
          try {
            if (v.webkitPresentationMode === 'picture-in-picture') {
              var raw = HTMLVideoElement.prototype.__mmSetPresentationMode;
              if (raw) raw.call(v, 'inline');
              else if (v.webkitSetPresentationMode) v.webkitSetPresentationMode('inline');
            }
          } catch (e) {}
          try {
            if (document.pictureInPictureElement === v && document.exitPictureInPicture) {
              document.exitPictureInPicture();
            }
          } catch (e) {}
          try {
            if (!v.paused && !v.ended) v.pause();
          } catch (e) {}
        });
        // Keep suppress long enough that scan/presentation churn cannot re-claim audio.
        setTimeout(function() {
          try {
            if (typeof window.__mmAnyInPiP === 'function' && window.__mmAnyInPiP()) {
              document.querySelectorAll('video').forEach(function(v) {
                try {
                  var raw = HTMLVideoElement.prototype.__mmSetPresentationMode;
                  if (raw && v.webkitPresentationMode === 'picture-in-picture') raw.call(v, 'inline');
                } catch (e) {}
              });
            }
          } catch (e) {}
        }, 200);
        setTimeout(function() { window.__mmPipSuppressed = false; }, 2500);
      } catch (e) {}
    })();
    """

    /// Returns a structured result for native `[PipProbe]` logging (not just a Bool).
    private static let enterPipJS = """
    (function() {
      try {
        window.__mmPipSuppressed = false;
        var keep = window.__mmMediaKeepAlive;
        var snap = (typeof window.__mmPipEnterSnapshot === 'function')
          ? window.__mmPipEnterSnapshot()
          : null;
        function mmMarkedViewportVideo(root) {
          if (!root) return null;
          try {
            var vids = root.querySelectorAll('video[data-mm-viewport-pip="1"]');
            for (var i = 0; i < vids.length; i++) if (vids[i]) return vids[i];
          } catch (e) {}
          try {
            var all = root.querySelectorAll('*');
            var limit = Math.min(all.length, 1500);
            for (var j = 0; j < limit; j++) {
              if (all[j].shadowRoot) {
                var hit = mmMarkedViewportVideo(all[j].shadowRoot);
                if (hit) return hit;
              }
            }
          } catch (e2) {}
          return null;
        }
        var viewportVideo = mmMarkedViewportVideo(document);
        if (viewportVideo) {
          try { viewportVideo.play(); } catch (ePlay) {}
          var support = null;
          try {
            if (typeof viewportVideo.webkitSupportsPresentationMode === 'function') {
              support = !!viewportVideo.webkitSupportsPresentationMode('picture-in-picture');
            }
          } catch (eSup) {}
          var claimed = false;
          try {
            if (support !== false && viewportVideo.webkitSetPresentationMode) {
              viewportVideo.webkitSetPresentationMode('picture-in-picture');
              claimed = true;
            } else if (viewportVideo.requestPictureInPicture) {
              viewportVideo.requestPictureInPicture();
              claimed = true;
            }
          } catch (eMark) {}
          var inPipMarked = false;
          try {
            inPipMarked = viewportVideo.webkitPresentationMode === 'picture-in-picture'
              || document.pictureInPictureElement === viewportVideo;
          } catch (eMode) {}
          return {
            ok: !!(claimed || inPipMarked),
            stage: (claimed || inPipMarked) ? 'viewport' : 'viewportFail',
            inPip: inPipMarked,
            keepAlive: String(keep),
            snapshot: snap
          };
        }
        if (typeof window.__mmEnterPiP !== 'function') {
          return {
            ok: false,
            stage: 'noEnterFn',
            keepAlive: String(keep),
            snapshot: snap
          };
        }
        var ok = !!window.__mmEnterPiP('native');
        var inPip = !!(window.__mmAnyInPiP && window.__mmAnyInPiP());
        // Final safety: never leave the page in unsupported webkit PiP (UI freeze).
        if (inPip && typeof window.__mmAbortZombiePip === 'function') {
          try {
            var vids = document.querySelectorAll('video');
            for (var i = 0; i < vids.length; i++) {
              var v = vids[i];
              var support = null;
              try {
                if (typeof v.webkitSupportsPresentationMode === 'function') {
                  support = !!v.webkitSupportsPresentationMode('picture-in-picture');
                }
              } catch (e) {}
              var mode = '';
              try { mode = v.webkitPresentationMode || ''; } catch (e2) {}
              if (support === false && (mode === 'picture-in-picture'
                  || document.pictureInPictureElement === v)) {
                window.__mmAbortZombiePip('enterPipJS', v);
                ok = false;
                inPip = false;
                break;
              }
            }
          } catch (e3) {}
        }
        var snapAfter = (typeof window.__mmPipEnterSnapshot === 'function')
          ? window.__mmPipEnterSnapshot()
          : null;
        return {
          ok: ok,
          stage: ok ? 'enter' : (inPip ? 'enter' : 'unsupportedOrFail'),
          inPip: inPip,
          keepAlive: String(keep),
          snapshot: snap,
          snapshotAfter: snapAfter
        };
      } catch (e) {
        return { ok: false, stage: 'exception', error: String(e) };
      }
    })();
    """

    private static let pageProbeJS = """
    (function() {
      try {
        var vids = (typeof window.__mmPipVideoSnapshot === 'function')
          ? window.__mmPipVideoSnapshot()
          : [];
        var snap = (typeof window.__mmPipEnterSnapshot === 'function')
          ? window.__mmPipEnterSnapshot()
          : null;
        return {
          host: location.hostname || '',
          path: (location.pathname || '').slice(0, 80),
          prefer: !!window.__mmPreferPip,
          inPip: !!(window.__mmAnyInPiP && window.__mmAnyInPiP()),
          keepAlive: String(window.__mmMediaKeepAlive),
          hasEnter: typeof window.__mmEnterPiP === 'function',
          suppressed: !!window.__mmPipSuppressed,
          bgAudio: !!window.__mmBackgroundAudio,
          videoCount: vids.length,
          videos: vids,
          snapshot: snap
        };
      } catch (e) {
        return { error: String(e) };
      }
    })();
    """

    private static let reinforcePipJS = """
    (function() {
      try {
        if (typeof window.__mmStickyPipBackgroundTick === 'function') {
          return window.__mmStickyPipBackgroundTick('reinforce');
        }
        var prefer = !!window.__mmPreferPip;
        var inPip = (typeof window.__mmAnyInPiP === 'function') && window.__mmAnyInPiP();
        if (!prefer && !inPip) return 'idle';
        // Healthy PiP playback — do not poke play()/presentationMode (causes play↔pause thrash).
        if (inPip && typeof window.__mmPipPlaybackHealthy === 'function' && window.__mmPipPlaybackHealthy()) {
          return 'healthy';
        }
        if (!inPip && typeof window.__mmTryReenterOrClear === 'function') {
          window.__mmTryReenterOrClear('reinforce');
          return 'reenter';
        }
        return 'noop';
      } catch (e) { return 'err'; }
    })();
    """

    private static let resumeJS = """
    (function() {
      try {
        // Deselected tab — never revive after an explicit tab-leave pause.
        if (window.__mmTabInactive === true) return;
        if (typeof window.__mmAnyInPiP === 'function' && window.__mmAnyInPiP()) return;
        if (typeof window.__mmResumeMedia === 'function') { window.__mmResumeMedia(); return; }
        document.querySelectorAll('video').forEach(function(v) {
          if (v.webkitPresentationMode === 'picture-in-picture') return;
          if (document.pictureInPictureElement === v) return;
          if (v.paused && !v.ended && v.currentTime > 0) {
            var p = v.play();
            if (p && p.catch) p.catch(function(){});
          }
        });
      } catch (e) {}
    })();
    """

    /// Pause non-PiP media when the hosting tab is deselected (not App background).
    /// Sets `__mmTabInactive` so visibility/pause keep-alive handlers do not force-resume.
    private static let pauseInactiveTabJS = """
    (function() {
      try {
        if (typeof window.__mmAnyInPiP === 'function' && window.__mmAnyInPiP()) return 'pip';
        if (typeof window.__mmPipPlaybackHealthy === 'function' && window.__mmPipPlaybackHealthy()) return 'pip-healthy';
        // Continuous music may keep playing across tabs when Background Audio is on.
        try {
          var h = (location.hostname || '').toLowerCase();
          if (window.__mmBackgroundAudio === true
              && (h === 'music.youtube.com' || h.indexOf('music.youtube.com') !== -1)) {
            return 'music';
          }
        } catch (e) {}
        window.__mmTabInactive = true;
        var n = 0;
        document.querySelectorAll('video, audio').forEach(function(v) {
          try {
            if (v.webkitPresentationMode === 'picture-in-picture') return;
            if (document.pictureInPictureElement === v) return;
            try { v.dataset.mmWantPlay = '0'; } catch (e2) {}
            if (v.paused || v.ended) return;
            v.pause();
            n += 1;
          } catch (e) {}
        });
        return 'paused:' + n;
      } catch (e) { return 'err'; }
    })();
    """

    private static let keepBackgroundAliveJS = """
    (function() {
      try {
        // Deselected tab — do not revive after an explicit tab-leave pause.
        if (window.__mmTabInactive === true) return 'inactive';
        window.__mmBackgroundAudio = true;
        // Already in system PiP and playing — leave the AV pipeline alone.
        if (typeof window.__mmPipPlaybackHealthy === 'function' && window.__mmPipPlaybackHealthy()) {
          return 'healthy';
        }
        if (typeof window.__mmStickyPipBackgroundTick === 'function') {
          return window.__mmStickyPipBackgroundTick('keepalive');
        }
        if (typeof window.__mmKeepBackgroundMedia === 'function') {
          window.__mmKeepBackgroundMedia();
          return 'legacy';
        }
        document.querySelectorAll('video').forEach(function(v) {
          if (v.ended) return;
          if (v.webkitPresentationMode === 'picture-in-picture') return;
          if (!v.paused || v.dataset.mmWantPlay === '1' || v.currentTime > 0.05) {
            v.dataset.mmWantPlay = '1';
            if (v.paused) {
              var p = v.play();
              if (p && p.catch) p.catch(function(){});
            }
          }
        });
        return 'fallback';
      } catch (e) { return 'err'; }
    })();
    """

    /// Soft keep-alive + PiP state bridge.
    /// YouTube listens for `webkitpresentationmodechanged` / `visibilitychange` and forces
    /// inline playback (Premium upsell). We capture those events first, notify native, then
    /// stop propagation so the site cannot dismiss system PiP when the app returns.
    private static func makeMediaScriptSource() -> String {
        let bgFlag = AppSettings.backgroundAudioEnabled ? "true" : "false"
        return """
        (function() {
          // Full bridge already live — keep it. Allow re-entry after a prior 'skipped' stub.
          if (window.__mmMediaKeepAlive === true) return;
          if (window.__mmMediaKeepAlive === 'skipped') {
            try { window.__mmMediaKeepAlive = undefined; } catch (e) {}
          }
          \(mediaHostGateJS)
          var onMediaHost = __mmIsLikelyMediaHost(location.hostname);
          var preferPip = !!window.__mmPreferPip;

          // Non-target pages: skip the heavy bridge (script may remain installed after a prior media visit).
          if (!onMediaHost && !preferPip) {
            window.__mmMediaKeepAlive = 'skipped';
            window.__mmAnyInPiP = function() { return false; };
            window.__mmPipPlaybackHealthy = function() { return false; };
            try { delete window.__mmPipChipState; } catch (e) { window.__mmPipChipState = undefined; }
            window.__mmEnterPiP = function() { return false; };
            window.__mmTryReenterOrClear = function() {};
            window.__mmStickyPipBackgroundTick = function() { return 'skipped'; };
            return;
          }

          window.__mmMediaKeepAlive = true;
          window.__mmMediaScriptVersion = 8;
          window.__mmBackgroundAudio = \(bgFlag);
          if (typeof window.__mmTabInactive === 'undefined') window.__mmTabInactive = false;

          // Subframes: light probe only on media hosts — full PiP stack runs in the top frame.
          try {
            if (window.top && window.top !== window) {
              if (!onMediaHost && !preferPip) return;
              function postTop(msg) {
                try { window.top.postMessage({ __mmMedia: true, msg: msg }, '*'); } catch (e) {}
              }
              function hasVideo() {
                try { return document.querySelector('video') != null; } catch (e) { return false; }
              }
              setInterval(function() {
                if (document.visibilityState === 'hidden') return;
                if (hasVideo()) postTop('video');
              }, 2000);
              return;
            }
          } catch (e) {}

          // Sticky user/system intent to stay in PiP across YouTube "next video" swaps.
          if (typeof window.__mmPreferPip === 'undefined') window.__mmPreferPip = false;
          if (typeof window.__mmPipEnteredAt === 'undefined') window.__mmPipEnteredAt = 0;
          var reenterToken = 0;
          var reenterTimer = null;
          var playRetryToken = 0;
          // Snapshot taken on PiP leave — used to tell "user closed PiP" from "next video swap".
          var pipLeftAt = 0;
          var pipLeftVideo = null;
          var pipLeftSrc = '';
          var pipLeftTime = 0;
          var lastPipLeaveHandledAt = 0;

          var lastPostedActive = null;
          var lastPostedPrefer = null;
          if (typeof window.__mmPipSuppressed === 'undefined') window.__mmPipSuppressed = false;

          function postPip(active) {
            try {
              // Never claim active unless the page is actually in system PiP.
              // False active:true made every sticky tab fight for AVAudioSession.
              if (window.__mmPipSuppressed) {
                active = false;
                window.__mmPreferPip = false;
              }
              var reallyActive = !window.__mmPipSuppressed && anyInPiP();
              var nextActive = !!active && reallyActive;
              var prefer = !!window.__mmPreferPip && !window.__mmPipSuppressed;
              if (lastPostedActive === nextActive && lastPostedPrefer === prefer) return;
              lastPostedActive = nextActive;
              lastPostedPrefer = prefer;
              if (window.webkit && webkit.messageHandlers && webkit.messageHandlers.mmMediaPip) {
                webkit.messageHandlers.mmMediaPip.postMessage({
                  active: nextActive,
                  prefer: prefer
                });
              }
            } catch (e) {}
          }

          function postUserPlay() {
            try {
              if (window.webkit && webkit.messageHandlers && webkit.messageHandlers.mmMediaPip) {
                webkit.messageHandlers.mmMediaPip.postMessage({ userPlay: true });
              }
            } catch (e) {}
          }

          function retryPlayAfterTakeover(v) {
            if (!v) return;
            var token = ++playRetryToken;
            var attempt = 0;
            function tick() {
              try {
                if (token !== playRetryToken || !v || v.ended || !v.paused) return;
                var p = v.play();
                if (p && p.catch) p.catch(function(){});
              } catch (e) {}
              attempt += 1;
              if (attempt < 2) setTimeout(tick, 450);
            }
            setTimeout(tick, 180);
          }

          function notePipLeft(v) {
            pipLeftAt = Date.now();
            pipLeftVideo = (v && v.tagName === 'VIDEO') ? v : null;
            pipLeftSrc = videoSrc(pipLeftVideo);
            try { pipLeftTime = pipLeftVideo ? (pipLeftVideo.currentTime || 0) : 0; } catch (e) { pipLeftTime = 0; }
          }

          /// Decide sticky reenter vs honor user close.
          /// Reenter only when the clip ended / next-track handoff is in progress.
          /// Closing PiP while the same clip still plays (in or outside the app) clears prefer.
          function handlePipLeave(v) {
            var leaveV = v && v.tagName === 'VIDEO' ? v : null;
            // Duplicate leave events (webkitpresentationmodechanged + leavepictureinpicture,
            // or a delayed leave after a failed reclaim claim) must not restart the scheduler.
            if (lastPipLeaveHandledAt && (Date.now() - lastPipLeaveHandledAt) < 480) {
              postDiag('presentation.leave.dedupe', {
                age: Date.now() - lastPipLeaveHandledAt,
                video: videoProbe(leaveV)
              });
              return;
            }
            lastPipLeaveHandledAt = Date.now();
            notePipLeft(leaveV);
            var ended = false;
            try { ended = !!(leaveV && leaveV.ended); } catch (e) {}
            var advancing = !!(window.__mmPipAdvanceUntil && Date.now() < window.__mmPipAdvanceUntil);
            var enterAge = window.__mmPipEnteredAt ? (Date.now() - window.__mmPipEnteredAt) : 999999;
            var stillPlaying = false;
            try { stillPlaying = !!(leaveV && !leaveV.paused && !leaveV.ended); } catch (e) {}
            postDiag('presentation.leave', {
              ended: ended,
              advancing: advancing,
              visible: document.visibilityState,
              enterAge: enterAge,
              stillPlaying: stillPlaying,
              video: videoProbe(leaveV)
            });
            if (ended || advancing) {
              // Next-video handoff — keep sticky intent and try again shortly.
              postPip(false);
              schedulePipReenter(leaveV);
              return;
            }
            // Never reclaim unsupported / zombie webkit PiP — that freezes interaction.
            if (leaveV && videoSupportsPip(leaveV) === false) {
              postDiag('presentation.leave.unsupported', {
                enterAge: enterAge,
                video: videoProbe(leaveV)
              });
              abortZombiePip('leaveUnsupported', leaveV);
              return;
            }
            // Site kicks are blocked via setPresentationMode / exitPictureInPicture hooks.
            // Any remaining leave while the clip still plays is a user close (PiP X button
            // or Springboard). Honor it — do not reclaim.
            postDiag('presentation.leave.userDismiss', {
              enterAge: enterAge,
              stillPlaying: stillPlaying,
              visible: document.visibilityState,
              video: videoProbe(leaveV)
            });
            // Suppress long enough that scan / play / keepPipPlaying cannot pop PiP again.
            window.__mmPipSuppressReenterUntil = Date.now() + 2500;
            clearPreferPip();
            setTimeout(function() {
              var cur = pickVideo() || leaveV;
              var nowEnded = false;
              try { nowEnded = !!(cur && cur.ended); } catch (e) {}
              var nowAdvancing = !!(window.__mmPipAdvanceUntil && Date.now() < window.__mmPipAdvanceUntil);
              if (!(nowEnded || nowAdvancing)) return;
              window.__mmPreferPip = true;
              window.__mmPipSuppressReenterUntil = 0;
              postPip(false);
              schedulePipReenter(cur);
            }, 320);
          }

          /// Same continuous clip still playing inline shortly after leave → user closed PiP.
          function looksLikeUserDismiss() {
            if (!pipLeftAt) return false;
            var age = Date.now() - pipLeftAt;
            // Ignore only tiny WebKit glitches; 200ms was too wide and let the first
            // reenter tick (120ms) reclaim PiP after a manual close.
            if (age < 40 || age > 4500) return false;
            if (anyInPiP()) return false;
            // Clip finished → next-video handoff, not a user dismiss.
            try {
              if (pipLeftVideo && pipLeftVideo.ended) return false;
            } catch (e) {}
            if (window.__mmPipAdvanceUntil && Date.now() < window.__mmPipAdvanceUntil) return false;
            var v = pickVideo();
            if (!v || v.ended) return false;
            var src = videoSrc(v);
            var t = 0;
            try { t = v.currentTime || 0; } catch (e) {}
            var sameEl = !!(pipLeftVideo && v === pipLeftVideo);
            var sameSrc = !!(src && pipLeftSrc && src === pipLeftSrc);
            // Time keeps advancing (or stays near leave point) — not a fresh track start.
            var continuous = (t + 0.35 >= pipLeftTime) && (t < pipLeftTime + 6);
            var freshStart = t < 1.2 && pipLeftTime > 2.5;
            if (freshStart) return false;
            if (isYouTubeMusic() && (Date.now() - lastTrackChangeAt) < 5000) return false;
            return (sameEl || sameSrc) && continuous;
          }

          function tryReenterOrClear(reason) {
            if (window.__mmPipSuppressed) return;
            if (window.__mmPipSuppressReenterUntil && Date.now() < window.__mmPipSuppressReenterUntil) return;
            // Music has no usable HTML PiP surface.
            if (isYouTubeMusic()) return;
            if (!window.__mmPreferPip || anyInPiP()) return;
            if (looksLikeUserDismiss()) {
              postDiag('prefer.userDismiss', { reason: String(reason || ''), video: videoProbe(pickVideo()) });
              clearPreferPip();
              return;
            }
            enterPiP(reason);
          }
          window.__mmTryReenterOrClear = tryReenterOrClear;

          function postDiag(event, extra) {
            try {
              var payload = {
                diag: true,
                event: String(event || 'event'),
                host: (location.hostname || ''),
                isMusic: isYouTubeMusic(),
                prefer: !!window.__mmPreferPip,
                inPip: anyInPiP()
              };
              if (extra && typeof extra === 'object') {
                for (var k in extra) {
                  if (Object.prototype.hasOwnProperty.call(extra, k)) payload[k] = extra[k];
                }
              }
              if (window.webkit && webkit.messageHandlers && webkit.messageHandlers.mmMediaPip) {
                webkit.messageHandlers.mmMediaPip.postMessage(payload);
              }
            } catch (e) {}
          }

          function videoProbe(v) {
            if (!v) return null;
            var mode = '';
            var support = null;
            try { mode = v.webkitPresentationMode || ''; } catch (e) { mode = '?'; }
            try {
              support = (typeof v.webkitSupportsPresentationMode === 'function')
                ? !!v.webkitSupportsPresentationMode('picture-in-picture')
                : null;
            } catch (e) { support = null; }
            return {
              paused: !!v.paused,
              ended: !!v.ended,
              t: Math.round((v.currentTime || 0) * 10) / 10,
              rs: v.readyState || 0,
              vw: v.videoWidth || 0,
              vh: v.videoHeight || 0,
              cw: v.clientWidth || 0,
              ch: v.clientHeight || 0,
              mode: mode,
              support: support,
              srcLen: (videoSrc(v) || '').length,
              wantPip: v.dataset ? v.dataset.mmWantPip : '',
              wantPlay: v.dataset ? v.dataset.mmWantPlay : ''
            };
          }
          window.__mmPipVideoSnapshot = function() {
            try {
              return collectVideos(document, []).slice(0, 6).map(videoProbe);
            } catch (e) { return []; }
          };

          /// Compact snapshot for native enter diagnostics (menu / chip).
          window.__mmPipEnterSnapshot = function() {
            try {
              var vids = collectVideos(document, []);
              var playing = 0, visible = 0, paused = 0;
              for (var i = 0; i < vids.length; i++) {
                var v = vids[i];
                if (!v) continue;
                try {
                  if (isVideoInViewport(v)) visible++;
                  if (!v.paused && !v.ended) playing++;
                  else if (v.paused) paused++;
                } catch (e) {}
              }
              var best = (typeof pickVideoForEnter === 'function')
                ? pickVideoForEnter()
                : (typeof pickVideo === 'function' ? pickVideo() : null);
              return {
                videoCount: vids.length,
                playing: playing,
                visible: visible,
                paused: paused,
                suppressed: !!window.__mmPipSuppressed,
                prefer: !!window.__mmPreferPip,
                keepAlive: String(window.__mmMediaKeepAlive),
                hasEnter: typeof window.__mmEnterPiP === 'function',
                best: best ? videoProbe(best) : null
              };
            } catch (e) {
              return { error: String(e) };
            }
          };

          function isInPiP(v) {
            try {
              if (!v) return false;
              if (document.pictureInPictureElement === v) return true;
              if (v.webkitPresentationMode === 'picture-in-picture') return true;
            } catch (e) {}
            return false;
          }

          /// Actually presenting in system PiP (do not include sticky intent).
          function anyInPiP() {
            try {
              if (document.pictureInPictureElement) return true;
              var vids = document.querySelectorAll('video');
              for (var i = 0; i < vids.length; i++) {
                if (isInPiP(vids[i])) return true;
              }
            } catch (e) {}
            return false;
          }
          window.__mmAnyInPiP = anyInPiP;

          function wantsPip() {
            try {
              return !!window.__mmPreferPip
                || !!document.querySelector('video[data-mm-want-pip="1"]')
                || anyInPiP();
            } catch (e) { return false; }
          }

          function isYouTubeMusic() {
            try {
              var h = (location.hostname || '').toLowerCase();
              return h === 'music.youtube.com' || h.indexOf('music.youtube.com') !== -1;
            } catch (e) { return false; }
          }

          /// Keep media alive across app background (YTM pauses on visibilitychange).
          function wantsKeepAlive() {
            try {
              if (!window.__mmBackgroundAudio) return false;
              if (isYouTubeMusic()) return true;
              return !!document.querySelector('video[data-mm-want-play="1"]');
            } catch (e) { return false; }
          }
          window.__mmWantsKeepAlive = wantsKeepAlive;

          // System PiP scrubber pauses while dragging; forcing play() cancels the seek.
          if (typeof window.__mmPipUserSeekUntil === 'undefined') window.__mmPipUserSeekUntil = 0;

          function notePipSeeking(v) {
            if (!v || !isInPiP(v)) return;
            window.__mmPipUserSeekUntil = Date.now() + 2500;
          }

          function isPipSeeking(v) {
            try {
              if (v && v.seeking) return true;
            } catch (e) {}
            return !!(window.__mmPipUserSeekUntil && Date.now() < window.__mmPipUserSeekUntil);
          }

          /// Skip forced play while the element is still buffering — otherwise pause
          /// handlers fight WebKit/YouTube stalls and audio stutters (play↔pause loop).
          function canForcePlay(v) {
            try {
              if (!v || v.ended) return false;
              // PiP chrome owns seek/pause — never fight an in-progress scrub.
              if (isPipSeeking(v)) return false;
              // HAVE_CURRENT_DATA (2): enough to decode a frame; below that play() often fails/stalls.
              if ((v.readyState || 0) < 2) return false;
            } catch (e) { return false; }
            return true;
          }

          function isLikelyBufferingPause(v) {
            try {
              // Only suppress while the page is foreground and not already in system PiP.
              // Background / real PiP still need aggressive resume (YTM visibility pauses).
              if (document.visibilityState !== 'visible') return false;
              if (isInPiP(v)) return false;
              var rs = v.readyState || 0;
              // HAVE_FUTURE_DATA (3)+ usually means a deliberate pause, not a stall.
              if (rs < 3) return true;
              if (v.networkState === 2) return true; // NETWORK_LOADING
            } catch (e) {}
            return false;
          }

          function pipPlaybackHealthy() {
            try {
              if (!anyInPiP()) return false;
              var v = pickVideo();
              return !!(v && isInPiP(v) && !v.paused && !v.ended);
            } catch (e) { return false; }
          }
          window.__mmPipPlaybackHealthy = pipPlaybackHealthy;

          function forceResumePlaying() {
            try {
              // Inactive (deselected) tab — never revive short-form / feed video.
              if (window.__mmTabInactive) return;
              // Never fight a healthy PiP session — repeated play() causes audible thrash.
              if (pipPlaybackHealthy()) return;
              document.querySelectorAll('video').forEach(function(v) {
                if (v.ended) return;
                if (isInPiP(v) && !v.paused) return;
                // Leave PiP transport alone while the user scrubs / pauses from PiP chrome.
                if (isInPiP(v) && isPipSeeking(v)) return;
                if (v.dataset.mmWantPlay !== '1' && v.paused && v.currentTime < 0.05) return;
                v.dataset.mmWantPlay = '1';
                if (v.paused && canForcePlay(v)) {
                  var p = v.play();
                  if (p && p.catch) p.catch(function(){});
                }
              });
            } catch (e) {}
          }
          window.__mmKeepBackgroundMedia = function() {
            if (pipPlaybackHealthy()) return;
            forceResumePlaying();
            // One delayed retry only (was 3) — enough for visibility pause, not a thrash loop.
            setTimeout(function() {
              if (!pipPlaybackHealthy()) forceResumePlaying();
            }, 400);
          };

          /// Native background timer entry: only act when PiP needs help (ended / left / stuck).
          window.__mmStickyPipBackgroundTick = function(reason) {
            try {
              if (isYouTubeMusic()) return 'music';
              if (!window.__mmPreferPip && !anyInPiP()) return 'idle';
              if (pipPlaybackHealthy()) return 'healthy';
              var v = pickVideo();
              if (anyInPiP() && v && v.ended) {
                window.__mmPipAdvanceUntil = Date.now() + 15000;
                forceLeaveHtmlPip(v);
                tryAdvanceYouTubeNext();
                schedulePipReenter(v);
                return 'advance';
              }
              if (anyInPiP() && v && v.paused && !v.ended) {
                // System PiP chrome owns play/pause/seek — do not fight scrubbing.
                if (isPipSeeking(v)) return 'pip-seeking';
                if (document.visibilityState === 'hidden') return 'pip-paused-bg';
                // Foreground + paused in PiP: user likely hit pause or is scrubbing.
                return 'pip-paused-fg';
              }
              if (!anyInPiP() && window.__mmPreferPip) {
                if (v && v.ended) tryAdvanceYouTubeNext();
                tryReenterOrClear(String(reason || 'bgTick'));
                return 'reenter';
              }
              return 'noop';
            } catch (e) { return 'err'; }
          };

          function clearPreferPip() {
            postDiag('prefer.clear', { videos: window.__mmPipVideoSnapshot ? window.__mmPipVideoSnapshot() : [] });
            window.__mmPreferPip = false;
            window.__mmPipEnteredAt = 0;
            reenterToken += 1;
            if (reenterTimer) { try { clearTimeout(reenterTimer); } catch (e) {} reenterTimer = null; }
            pipLeftAt = 0;
            pipLeftVideo = null;
            pipLeftSrc = '';
            pipLeftTime = 0;
            lastPipLeaveHandledAt = 0;
            lastPostedActive = null;
            lastPostedPrefer = null;
            try {
              document.querySelectorAll('video').forEach(function(v) {
                try { v.dataset.mmWantPip = '0'; } catch (e) {}
              });
            } catch (e) {}
            postPip(false);
          }
          window.__mmClearPreferPip = clearPreferPip;

          function videoSrc(v) {
            try { return (v && (v.currentSrc || v.src)) || ''; } catch (e) { return ''; }
          }

          // YouTube Music reuses the same <video> / MSE blob URL across songs (URL bar unchanged).
          var mediaEpoch = 0;
          var lastTrackChangeAt = 0;

          function noteTrackChange(reason) {
            mediaEpoch += 1;
            lastTrackChangeAt = Date.now();
            postDiag('track.change', { reason: String(reason || ''), epoch: mediaEpoch, title: ytMusicPlayerTitle() });
            // Music: no PiP — only clear ghost HTML presentation mode.
            if (isYouTubeMusic()) {
              exitInvisibleMusicHtmlPip();
              return;
            }
            if (window.__mmPipSuppressed || !window.__mmPreferPip) return;
            var v = pickVideo();
            if (anyInPiP()) {
              // Already in PiP — do not re-call setPresentationMode (play↔pause thrash).
              if (v && v.ended) {
                window.__mmPipAdvanceUntil = Date.now() + 15000;
                forceLeaveHtmlPip(v);
                tryAdvanceYouTubeNext();
                schedulePipReenter(v);
                return;
              }
              postPip(true);
              return;
            }
            // loadstart/emptied during the first buffer are not a "next track" — defer
            // sticky re-enter until the element can actually play without thrashing.
            if (v && isLikelyBufferingPause(v)) {
              postDiag('track.defer', { reason: String(reason || ''), video: videoProbe(v) });
              return;
            }
            postDiag('track.reenter', { reason: String(reason || '') });
            schedulePipReenter(v);
          }

          function ytMusicPlayerTitle() {
            try {
              var el = document.querySelector(
                'ytmusic-player-bar .title, .ytmusic-player-bar .title, .title.style-scope.ytmusic-player-bar'
              );
              return el ? String(el.textContent || '').trim() : '';
            } catch (e) { return ''; }
          }

          function tryAdvanceYouTubeNext() {
            if (!isYouTubeFamily() || isYouTubeMusic()) return false;
            try {
              var selectors = [
                '.ytp-next-button:not([disabled])',
                '.ytp-chrome-controls .ytp-next-button',
                'button.ytp-next-button'
              ];
              for (var i = 0; i < selectors.length; i++) {
                var btn = document.querySelector(selectors[i]);
                if (!btn) continue;
                btn.click();
                postDiag('advance.next.click', {});
                return true;
              }
            } catch (e) {}
            return false;
          }

          function forceLeaveHtmlPip(v) {
            try {
              if (v) v.dataset.mmWantPip = '0';
              var raw = HTMLVideoElement.prototype.__mmSetPresentationMode;
              if (v && raw && isInPiP(v)) raw.call(v, 'inline');
              if (document.pictureInPictureElement) {
                var exitPip = document.__mmExitPictureInPicture || document.exitPictureInPicture;
                if (exitPip) exitPip.call(document);
              }
            } catch (e) {}
          }

          /// After PiP drops (next video / element swap), re-enter with a single exponential scheduler.
          function schedulePipReenter(previousVideo) {
            if (!window.__mmPreferPip || isYouTubeMusic()) return;
            if (window.__mmPipSuppressReenterUntil && Date.now() < window.__mmPipSuppressReenterUntil) return;
            var token = ++reenterToken;
            if (reenterTimer) { try { clearTimeout(reenterTimer); } catch (e) {} reenterTimer = null; }
            var prevSrc = videoSrc(previousVideo);
            var prevEnded = false;
            try { prevEnded = !!(previousVideo && previousVideo.ended); } catch (e) {}
            var advancing = !!(window.__mmPipAdvanceUntil && Date.now() < window.__mmPipAdvanceUntil);
            var maxAttempts = (prevEnded || advancing) ? 4 : 3;
            var attempt = 0;
            var delay = (prevEnded || advancing) ? 280 : 160;

            function tick() {
              reenterTimer = null;
              if (token !== reenterToken || !window.__mmPreferPip) return;
              if (window.__mmPipSuppressReenterUntil && Date.now() < window.__mmPipSuppressReenterUntil) return;
              var stuck = pickVideo();
              if (anyInPiP() && stuck && stuck.ended) {
                postDiag('reenter.forceLeaveEnded', { idx: attempt, video: videoProbe(stuck) });
                forceLeaveHtmlPip(stuck);
                tryAdvanceYouTubeNext();
              } else if (anyInPiP()) {
                postPip(true);
                return;
              }
              if (looksLikeUserDismiss()) {
                postDiag('prefer.userDismiss', { reason: 'reenterTick', idx: attempt });
                clearPreferPip();
                return;
              }
              var v = pickVideo();
              if (!v) {
                if (attempt >= 1) tryAdvanceYouTubeNext();
              } else if (v.ended) {
                if (attempt >= 0) tryAdvanceYouTubeNext();
              } else {
                var src = videoSrc(v);
                var sameClip = previousVideo
                  && v === previousVideo
                  && src
                  && src === prevSrc
                  && !v.ended;
                // Same clip still playing after leave → user closed PiP; never reclaim it.
                if (sameClip && !prevEnded) {
                  postDiag('prefer.userDismiss', { reason: 'sameClip', idx: attempt });
                  clearPreferPip();
                  return;
                }
                enterPiP(prevEnded ? 'ended.next:' + attempt : 'reenter:' + attempt);
                if (anyInPiP()) return;
              }
              attempt += 1;
              if (attempt >= maxAttempts) return;
              delay = Math.min(Math.round(delay * 1.9), 4000);
              reenterTimer = setTimeout(tick, delay);
            }
            reenterTimer = setTimeout(tick, delay);
          }

          function unlockVideo(v) {
            if (!v) return;
            try { v.disablePictureInPicture = false; } catch (e) {}
            try {
              if (v.hasAttribute('disablePictureInPicture')) v.removeAttribute('disablePictureInPicture');
            } catch (e) {}
          }

          // Block site JS (YouTube / X) from forcing the player back to inline while PiP should stay.
          try {
            var proto = HTMLVideoElement.prototype;
            if (proto.webkitSetPresentationMode && !proto.__mmSetPresentationMode) {
              var originalSet = proto.webkitSetPresentationMode;
              proto.__mmSetPresentationMode = originalSet;
              proto.webkitSetPresentationMode = function(mode) {
                try {
                  if (mode === 'inline' && (window.__mmPreferPip || (this.dataset && this.dataset.mmWantPip === '1'))) {
                    // Allow leave when the clip ended / next-video handoff is in progress.
                    if (this.ended || (window.__mmPipAdvanceUntil && Date.now() < window.__mmPipAdvanceUntil)) {
                      return originalSet.call(this, mode);
                    }
                    // Unsupported webkit PiP is a freeze risk — never trap the page in it.
                    if (videoSupportsPip(this) === false) {
                      try {
                        window.__mmPreferPip = false;
                        if (this.dataset) this.dataset.mmWantPip = '0';
                      } catch (err) {}
                      return originalSet.call(this, mode);
                    }
                    // User tapped the PiP window (or app icon) to return — must allow inline
                    // or the page stays non-interactive under a half-detached player.
                    if (window.__mmAllowInlineRestoreUntil && Date.now() < window.__mmAllowInlineRestoreUntil) {
                      try {
                        window.__mmPreferPip = false;
                        reenterToken += 1;
                        if (this.dataset) {
                          this.dataset.mmWantPip = '0';
                        }
                      } catch (err) {}
                      return originalSet.call(this, mode);
                    }
                    // User closed PiP (X) — leave grace / already-cleared prefer must not be blocked.
                    if (window.__mmPipSuppressReenterUntil && Date.now() < window.__mmPipSuppressReenterUntil) {
                      return originalSet.call(this, mode);
                    }
                    postDiag('presentation.blockInline', {
                      mode: mode,
                      video: videoProbe(this)
                    });
                    return;
                  }
                } catch (e) {}
                return originalSet.call(this, mode);
              };
            }
            try {
              Object.defineProperty(proto, 'disablePictureInPicture', {
                configurable: true,
                get: function() { return false; },
                set: function() {}
              });
            } catch (e) {}
          } catch (e) {}

          // X often exits via the standard PiP API rather than webkitSetPresentationMode.
          try {
            if (document.exitPictureInPicture && !document.__mmExitPictureInPicture) {
              var originalExitPip = document.exitPictureInPicture.bind(document);
              document.__mmExitPictureInPicture = originalExitPip;
              document.exitPictureInPicture = function() {
                try {
                  if (window.__mmPreferPip && !window.__mmPipSuppressed) {
                    if (!(window.__mmPipAdvanceUntil && Date.now() < window.__mmPipAdvanceUntil)
                        && !(window.__mmAllowInlineRestoreUntil && Date.now() < window.__mmAllowInlineRestoreUntil)
                        && !(window.__mmPipSuppressReenterUntil && Date.now() < window.__mmPipSuppressReenterUntil)) {
                      postDiag('presentation.blockExitPip', {});
                      return Promise.resolve();
                    }
                  }
                } catch (e) {}
                return originalExitPip();
              };
            }
          } catch (e) {}

          function markPlayingState() {
            try {
              document.querySelectorAll('video').forEach(function(v) {
                if (!v.paused && !v.ended) v.dataset.mmWantPlay = '1';
              });
            } catch (e) {}
          }

          function resumeVideos() {
            if (window.__mmTabInactive) return;
            if (wantsPip()) {
              keepPipPlaying();
              return;
            }
            if (wantsKeepAlive() && document.visibilityState === 'hidden') {
              forceResumePlaying();
              return;
            }
            try {
              document.querySelectorAll('video').forEach(function(v) {
                if (isInPiP(v) || v.dataset.mmWantPip === '1') return;
                if (v.dataset.mmWantPlay !== '1') return;
                if (v.paused && !v.ended) {
                  var p = v.play();
                  if (p && p.catch) p.catch(function(){});
                }
              });
            } catch (e) {}
          }

          function keepPipPlaying() {
            try {
              if (window.__mmPipSuppressed || isYouTubeMusic()) return;
              // Stable PiP playback — do not schedule reenter / spam play().
              if (pipPlaybackHealthy()) return;
              var candidate = pickVideo();
              if (window.__mmPreferPip && candidate && candidate.ended && isInPiP(candidate)) {
                window.__mmPipAdvanceUntil = Date.now() + 15000;
                forceLeaveHtmlPip(candidate);
                tryAdvanceYouTubeNext();
                schedulePipReenter(candidate);
                return;
              }
              if (anyInPiP() && candidate && candidate.paused && !candidate.ended) {
                // Do not auto-play over PiP scrubber / pause controls.
                if (isPipSeeking(candidate)) return;
                if (document.visibilityState === 'visible') return;
                candidate.dataset.mmWantPlay = '1';
                if (canForcePlay(candidate)) {
                  var rp = candidate.play();
                  if (rp && rp.catch) rp.catch(function(){});
                }
                return;
              }
              if (window.__mmPreferPip && !anyInPiP()) {
                if (looksLikeUserDismiss()) {
                  clearPreferPip();
                  return;
                }
                // Do not schedule re-enter / play kicks during initial buffer stalls.
                if (candidate && isLikelyBufferingPause(candidate)) return;
                if (candidate && candidate.ended) {
                  tryAdvanceYouTubeNext();
                  schedulePipReenter(candidate);
                  return;
                }
                schedulePipReenter(candidate);
              }
              document.querySelectorAll('video').forEach(function(v) {
                if (!window.__mmPreferPip && v.dataset.mmWantPip !== '1' && !isInPiP(v)) return;
                if (isInPiP(v) && !v.paused) return;
                // PiP chrome owns pause/seek while the floating window is up.
                if (isInPiP(v) && (isPipSeeking(v) || document.visibilityState === 'visible')) return;
                if (window.__mmPreferPip || isInPiP(v)) v.dataset.mmWantPip = '1';
                if (v.paused && !v.ended && canForcePlay(v) && !isLikelyBufferingPause(v)) {
                  var p = v.play();
                  if (p && p.catch) p.catch(function(){});
                }
              });
            } catch (e) {}
          }

          window.__mmResumeMedia = function() {
            if (window.__mmTabInactive) return;
            if (wantsPip()) {
              keepPipPlaying();
              return;
            }
            markPlayingState();
            try {
              document.querySelectorAll('video').forEach(function(v) {
                if (isInPiP(v) || v.ended) return;
                if (v.dataset.mmWantPlay === '1' || v.currentTime > 0.25) {
                  v.dataset.mmWantPlay = '1';
                  if (v.paused && canForcePlay(v) && !isLikelyBufferingPause(v)) {
                    var p = v.play();
                    if (p && p.catch) p.catch(function(){});
                  }
                }
              });
            } catch (e) {}
          };

          function bindVideo(v) {
            if (!v || v.dataset.mmPipBound === '1') return;
            v.dataset.mmPipBound = '1';
            unlockVideo(v);
            if (isInPiP(v)) {
              v.dataset.mmWantPip = '1';
              postPip(true);
            }
          }

          function isYouTubeFamily() {
            try {
              var h = (location.hostname || '').toLowerCase();
              return h === 'youtu.be'
                || h.indexOf('youtube.com') !== -1
                || h.indexOf('youtube-nocookie.com') !== -1
                || h.indexOf('music.youtube.com') !== -1;
            } catch (e) { return false; }
          }

          function collectVideos(root, out) {
            if (!root) return out;
            try {
              root.querySelectorAll('video').forEach(function(v) { out.push(v); });
            } catch (e) {}
            // Limit shadow walks — full querySelectorAll('*') is too expensive on large SPAs.
            try {
              var hosts = root.querySelectorAll(
                '[class*="player"],[id*="player"],[class*="video"],[data-testid*="video"],[data-testid*="Video"],yt-hover-card,ytd-player,video-stream'
              );
              var limit = Math.min(hosts.length, 60);
              for (var i = 0; i < limit; i++) {
                var sr = hosts[i].shadowRoot;
                if (sr) {
                  try { sr.querySelectorAll('video').forEach(function(v) { out.push(v); }); } catch (e2) {}
                }
              }
            } catch (e) {}
            return out;
          }

          /// True when the video's layout box meaningfully intersects the visual viewport.
          /// Already-in-PiP counts as eligible even if the inline element is off-screen.
          function isVideoInViewport(v) {
            if (!v) return false;
            try {
              if (isInPiP(v)) return true;
              var r = v.getBoundingClientRect();
              var vw = (window.visualViewport && window.visualViewport.width) || window.innerWidth
                || document.documentElement.clientWidth || 0;
              var vh = (window.visualViewport && window.visualViewport.height) || window.innerHeight
                || document.documentElement.clientHeight || 0;
              var ox = (window.visualViewport && window.visualViewport.offsetLeft) || 0;
              var oy = (window.visualViewport && window.visualViewport.offsetTop) || 0;
              if (vw < 1 || vh < 1) return false;
              if (r.width < 16 || r.height < 16) return false;
              var left = Math.max(r.left, ox);
              var top = Math.max(r.top, oy);
              var right = Math.min(r.right, ox + vw);
              var bottom = Math.min(r.bottom, oy + vh);
              var iw = right - left;
              var ih = bottom - top;
              if (iw < 16 || ih < 16) return false;
              var area = r.width * r.height;
              var visible = iw * ih;
              if (area < 1) return false;
              // Require a meaningful on-screen portion (filters feed/list thumbs).
              if (visible / area < 0.2 && visible < 96 * 96) return false;
              var style = window.getComputedStyle(v);
              if (!style) return true;
              if (style.display === 'none' || style.visibility === 'hidden') return false;
              if (parseFloat(style.opacity || '1') === 0) return false;
              return true;
            } catch (e) { return false; }
          }
          window.__mmIsVideoInViewport = isVideoInViewport;

          function visibleIntersectionArea(v) {
            try {
              var r = v.getBoundingClientRect();
              var vw = (window.visualViewport && window.visualViewport.width) || window.innerWidth || 0;
              var vh = (window.visualViewport && window.visualViewport.height) || window.innerHeight || 0;
              var ox = (window.visualViewport && window.visualViewport.offsetLeft) || 0;
              var oy = (window.visualViewport && window.visualViewport.offsetTop) || 0;
              var iw = Math.min(r.right, ox + vw) - Math.max(r.left, ox);
              var ih = Math.min(r.bottom, oy + vh) - Math.max(r.top, oy);
              if (iw < 1 || ih < 1) return 0;
              return iw * ih;
            } catch (e) { return 0; }
          }

          function pickVideo() {
            var vids = collectVideos(document, []);
            if (!vids.length) return null;
            vids.sort(function(a, b) {
              function score(v) {
                var inPip = isInPiP(v) ? 10000 : 0;
                var visible = isVideoInViewport(v) ? 3000 : 0;
                var playing = (!v.paused && !v.ended ? 2000 : 0);
                var marked = (v.getAttribute && v.getAttribute('data-mm-viewport-pip') === '1') ? 20000 : 0;
                return inPip + marked + visible + playing
                  + Math.min(visibleIntersectionArea(v) / 80, 12000)
                  + ((v.readyState || 0) * 20)
                  + Math.min(v.videoWidth || 0, 800)
                  + (v.currentTime > 0 ? 50 : 0)
                  + Math.min((v.clientWidth || 0) * (v.clientHeight || 0) / 100, 500);
              }
              return score(b) - score(a);
            });
            // Multi-<video> pages: only target on-screen (or already-PiP) clips.
            for (var i = 0; i < vids.length; i++) {
              if (isInPiP(vids[i]) || isVideoInViewport(vids[i])) return vids[i];
            }
            return null;
          }
          window.__mmPickVisibleVideo = pickVideo;

          function videoHasVisibleSize(v) {
            if (!v) return false;
            try {
              var vw = v.videoWidth || 0;
              var vh = v.videoHeight || 0;
              var cw = v.clientWidth || 0;
              var ch = v.clientHeight || 0;
              return (vw >= 16 && vh >= 16) || (cw >= 16 && ch >= 16);
            } catch (e) { return false; }
          }

          /// YTM HTML <video> is often 0×0 — webkit PiP can latch with no window. Exit it.
          function exitInvisibleMusicHtmlPip() {
            if (!isYouTubeMusic()) return false;
            var exited = false;
            try {
              document.querySelectorAll('video').forEach(function(v) {
                if (!isInPiP(v) || videoHasVisibleSize(v)) return;
                try {
                  var raw = HTMLVideoElement.prototype.__mmSetPresentationMode;
                  if (raw) raw.call(v, 'inline');
                  else if (v.webkitSetPresentationMode) v.webkitSetPresentationMode('inline');
                  exited = true;
                } catch (e) {}
                try { v.dataset.mmWantPip = '0'; } catch (e) {}
              });
            } catch (e) {}
            if (exited) {
              postDiag('music.exitInvisibleHtmlPip', {});
              clearPreferPip();
            }
            return exited;
          }

          function prepareVideoForPiP(v) {
            if (!v) return;
            unlockVideo(v);
            bindVideo(v);
            v.dataset.mmWantPip = '1';
            v.dataset.mmWantPlay = '1';
            try {
              v.setAttribute('playsinline', '');
              v.setAttribute('webkit-playsinline', '');
              v.playsInline = true;
            } catch (e) {}
          }

          function videoSupportsPip(v) {
            if (!v) return null;
            try {
              if (typeof v.webkitSupportsPresentationMode === 'function') {
                return !!v.webkitSupportsPresentationMode('picture-in-picture');
              }
            } catch (e) {}
            return null;
          }

          /// Half-detached webkit PiP (common when support=false / Simulator) freezes the
          /// whole app — including native chrome. Always tear it down; never reclaim it.
          function abortZombiePip(why, v) {
            postDiag('zombie.abort', { why: String(why || ''), video: videoProbe(v || pickVideo()) });
            window.__mmAllowInlineRestoreUntil = Date.now() + 2500;
            window.__mmPipSuppressReenterUntil = Date.now() + 2500;
            try {
              var vids = collectVideos(document, []);
              if (v && vids.indexOf(v) < 0) vids.push(v);
              vids.forEach(function(vid) {
                if (!vid) return;
                try { vid.dataset.mmWantPip = '0'; } catch (e) {}
                try {
                  var raw = HTMLVideoElement.prototype.__mmSetPresentationMode;
                  if (raw && isInPiP(vid)) raw.call(vid, 'inline');
                  else if (vid.webkitSetPresentationMode && isInPiP(vid)) {
                    vid.webkitSetPresentationMode('inline');
                  }
                } catch (e) {}
              });
              if (document.pictureInPictureElement) {
                var exitPip = document.__mmExitPictureInPicture || document.exitPictureInPicture;
                if (exitPip) {
                  try { exitPip.call(document); } catch (e) {}
                }
              }
            } catch (e) {}
            clearPreferPip();
            postPip(false);
          }
          window.__mmAbortZombiePip = abortZombiePip;

          /// Must stay synchronous when called from a tap — awaiting play() drops the user-gesture token.
          function requestPiPOnVideo(v) {
            if (!v) {
              postDiag('request.fail', { why: 'nilVideo' });
              return false;
            }
            prepareVideoForPiP(v);
            var support = videoSupportsPip(v);
            // Forcing webkitSetPresentationMode while support=false creates a zombie PiP
            // layer that swallows all touches (page + native toolbar). Refuse that path.
            if (support === false) {
              var pathUnsupported = '';
              var errUnsupported = '';
              try {
                if (v.requestPictureInPicture) {
                  var reqU = v.requestPictureInPicture();
                  if (reqU && reqU.catch) reqU.catch(function(e2) {
                    postDiag('request.pipApi.reject', { error: String(e2) });
                  });
                  pathUnsupported = 'requestPictureInPicture';
                }
              } catch (e) { errUnsupported = String(e); }
              var modeU = '';
              try { modeU = v.webkitPresentationMode || ''; } catch (e) { modeU = '?'; }
              postDiag('request.pip', {
                path: pathUnsupported || 'none',
                support: false,
                modeAfter: modeU,
                inPip: anyInPiP(),
                error: errUnsupported || 'unsupported',
                video: videoProbe(v)
              });
              if (anyInPiP() || modeU === 'picture-in-picture') {
                abortZombiePip('unsupportedClaim', v);
              }
              return false;
            }
            var path = '';
            var err = '';
            try {
              var raw = HTMLVideoElement.prototype.__mmSetPresentationMode;
              if (raw) {
                raw.call(v, 'picture-in-picture');
                path = 'rawSetPresentationMode';
              }
            } catch (e) { err = String(e); }
            if (!path) {
              try {
                if (typeof v.webkitSetPresentationMode === 'function') {
                  v.webkitSetPresentationMode('picture-in-picture');
                  path = 'webkitSetPresentationMode';
                }
              } catch (e) { err = String(e); }
            }
            var modeAfter = '';
            try { modeAfter = v.webkitPresentationMode || ''; } catch (e) { modeAfter = '?'; }
            if ((!path || modeAfter !== 'picture-in-picture') && !anyInPiP()) {
              try {
                if (v.requestPictureInPicture) {
                  var req = v.requestPictureInPicture();
                  if (req && req.catch) req.catch(function(e2) {
                    postDiag('request.pipApi.reject', { error: String(e2) });
                  });
                  path = path ? (path + '+requestPictureInPicture') : 'requestPictureInPicture';
                }
              } catch (e) { err = String(e); }
            }
            try { modeAfter = v.webkitPresentationMode || modeAfter; } catch (e) {}
            postDiag('request.pip', {
              path: path || 'none',
              support: support,
              modeAfter: modeAfter,
              inPip: anyInPiP(),
              error: err,
              video: videoProbe(v)
            });
            return !!path;
          }

          function pickVideoForEnter() {
            try {
              var pool = collectVideos(document, []);
              for (var m = 0; m < pool.length; m++) {
                if (pool[m] && pool[m].getAttribute && pool[m].getAttribute('data-mm-viewport-pip') === '1') {
                  return pool[m];
                }
              }
            } catch (eMark) {}
            var preferred = pickVideo();
            if (preferred) return preferred;
            // Explicit user enter (menu / chip): fall back to any playing / buffered clip,
            // even when viewport heuristics miss SPA players (X / TikTok overlays).
            var vids = collectVideos(document, []);
            var playing = null;
            var buffered = null;
            for (var i = 0; i < vids.length; i++) {
              var cand = vids[i];
              if (!cand) continue;
              try {
                if (!cand.paused && !cand.ended) { playing = cand; break; }
                if (!buffered && (cand.currentTime > 0.05 || (cand.readyState || 0) >= 2)) buffered = cand;
              } catch (e) {}
            }
            return playing || buffered || (vids.length ? vids[0] : null);
          }

          function enterPiP(reason) {
            var why = reason || 'direct';
            if (window.__mmPipSuppressed) {
              postDiag('enter.fail', { reason: why, why: 'suppressed' });
              return false;
            }
            if (window.__mmPipSuppressReenterUntil && Date.now() < window.__mmPipSuppressReenterUntil) {
              postDiag('enter.fail', { reason: why, why: 'userLeaveGrace' });
              return false;
            }
            // YTM has no usable HTML video / PiP surface.
            if (isYouTubeMusic()) {
              exitInvisibleMusicHtmlPip();
              return false;
            }
            var v = (why === 'native' || why === 'menu' || why === 'chip')
              ? pickVideoForEnter()
              : pickVideo();
            if (!v) {
              postDiag('enter.fail', { reason: why, why: 'noVideo', videoCount: collectVideos(document, []).length });
              return false;
            }
            if (v.ended) {
              postDiag('enter.fail', { reason: why, why: 'ended', video: videoProbe(v) });
              tryAdvanceYouTubeNext();
              return false;
            }
            if (videoSupportsPip(v) === false) {
              postDiag('enter.fail', { reason: why, why: 'unsupported', video: videoProbe(v) });
              // Still attempt standard API once; requestPiPOnVideo aborts any zombie claim.
              requestPiPOnVideo(v);
              clearPreferPip();
              return false;
            }
            window.__mmPreferPip = true;
            // Kick play without awaiting — keeps tap gesture valid for PiP below.
            try {
              if (v.paused) {
                var p = v.play();
                if (p && p.catch) p.catch(function(){});
              }
            } catch (e) {}

            prepareVideoForPiP(v);
            try { void v.offsetWidth; } catch (e) {}

            var claimed = requestPiPOnVideo(v);
            var inPipNow = anyInPiP();
            if (inPipNow && videoSupportsPip(v) === false) {
              abortZombiePip('enterUnsupported', v);
              return false;
            }
            // Only stamp enteredAt once WebKit actually reports PiP — a bare claim often
            // leaves modeAfter=inline and would reset the reclaim grace window on thrash.
            if (inPipNow) {
              window.__mmPipEnteredAt = Date.now();
            }
            postDiag('enter.attempt', {
              reason: why,
              claimed: claimed,
              inPipNow: inPipNow,
              video: videoProbe(v)
            });
            postPip(true);
            setTimeout(function() {
              if (!window.__mmPreferPip) return;
              var cur = pickVideo() || v;
              if (anyInPiP()) {
                if (videoSupportsPip(cur) === false) {
                  abortZombiePip('enterResultUnsupported', cur);
                  return;
                }
                window.__mmPipEnteredAt = Date.now();
                postDiag('enter.result', {
                  reason: why,
                  inPip: true,
                  prefer: true,
                  video: videoProbe(cur)
                });
                return;
              }
              postDiag('enter.retry', { reason: why });
              var v2 = cur;
              prepareVideoForPiP(v2);
              requestPiPOnVideo(v2);
              setTimeout(function() {
                var ok = anyInPiP();
                var v3 = pickVideo() || v2;
                if (ok && videoSupportsPip(v3) === false) {
                  abortZombiePip('enterRetryUnsupported', v3);
                  return;
                }
                if (ok) window.__mmPipEnteredAt = Date.now();
                postDiag('enter.result', {
                  reason: why,
                  inPip: ok,
                  prefer: !!window.__mmPreferPip,
                  video: videoProbe(v3)
                });
              }, 240);
            }, 280);
            return inPipNow || claimed;
          }
          window.__mmEnterPiP = enterPiP;

          function anyVideoPlaying() {
            try {
              var vids = collectVideos(document, []);
              for (var i = 0; i < vids.length; i++) {
                var v = vids[i];
                if (!v) continue;
                if (isInPiP(v)) return true;
                if (!isVideoInViewport(v)) continue;
                if (!v.paused && !v.ended) return true;
              }
            } catch (e) {}
            return false;
          }

          function isAdVideo(v) {
            try {
              var src = String(v.currentSrc || v.src || '').toLowerCase();
              if (/doubleclick|googlesyndication|adserver|exoclick|juicyads|trafficjunky|popads|\\/ads\\//.test(src)) return true;
              var player = v.closest && v.closest('#movie_player, .html5-video-player');
              if (player && player.classList && player.classList.contains('ad-showing')) return true;
              var node = v;
              for (var d = 0; d < 10 && node && node !== document.body; d++) {
                if (node.getAttribute && (node.getAttribute('data-mm-fb-sponsored') === '1'
                    || node.getAttribute('data-ad') || node.getAttribute('data-ad-slot')
                    || node.getAttribute('data-google-query-id'))) return true;
                var id = String(node.id || '').toLowerCase();
                var cls = '';
                try { cls = String((node.className && node.className.baseVal) || node.className || '').toLowerCase(); } catch (e1) {}
                var blob = id + ' ' + cls;
                if (/(advert|advertisement|sponsored|video-ads|ad-slot|ad-overlay|ad-container|ima-ad|ad-showing|ytp-ad)/.test(blob)) return true;
                if (/(^|[^a-z0-9])(ad|ads)([^a-z0-9]|$)/.test(id) || /(^|[^a-z0-9])(ad|ads)([^a-z0-9]|$)/.test(cls)) return true;
                node = node.parentElement;
              }
            } catch (e2) {}
            return false;
          }
          function shownVideoArea(v) {
            if (!v || isAdVideo(v)) return 0;
            try {
              if (v.closest && v.closest('[hidden], ytd-thumbnail, ytd-video-preview, ytd-compact-video-renderer, ytd-grid-video-renderer, ytd-rich-grid-media, ytd-reel-item-renderer, ytd-playlist-panel-video-renderer')) return 0;
            } catch (e0) {}
            try {
              var s = window.getComputedStyle(v);
              if (!s || s.display === 'none' || s.visibility === 'hidden' || parseFloat(s.opacity || '1') === 0) return 0;
            } catch (e1) {}
            var r = v.getBoundingClientRect();
            if (r.width < 64 || r.height < 48) return 0;
            return r.width * r.height;
          }
          // One primary player stays 1 even after thumbnails, previews, and hidden
          // <video> nodes gain a decoded size. Similar-sized players still add up.
          function contentVideoCount(vids) {
            var areas = [];
            var limit = Math.min(vids.length, 80);
            for (var i = 0; i < limit; i++) {
              var area = shownVideoArea(vids[i]);
              if (area) areas.push(area);
            }
            if (!areas.length) return 0;
            var maxA = 0;
            for (var j = 0; j < areas.length; j++) if (areas[j] > maxA) maxA = areas[j];
            var floor = maxA * 0.45;
            var n = 0;
            for (var k = 0; k < areas.length; k++) if (areas[k] >= floor) n++;
            return n;
          }

          /// Shared chip / poll state — only viewport-visible (or PiP) videos count.
          window.__mmPipChipState = function() {
            try {
              var vids = collectVideos(document, []);
              var content = contentVideoCount(vids);
              var visible = 0;
              var paused = 0;
              var bestReady = -1;
              var bestT = -1;
              for (var i = 0; i < vids.length; i++) {
                var v = vids[i];
                if (isInPiP(v)) {
                  return {
                    state: 'pip', count: vids.length, content: content, visible: visible + 1,
                    paused: paused, ready: v.readyState|0, t: v.currentTime||0
                  };
                }
                if (!isVideoInViewport(v)) continue;
                visible++;
                bestReady = Math.max(bestReady, v.readyState|0);
                if (typeof v.currentTime === 'number') bestT = Math.max(bestT, v.currentTime);
                if (!v.paused && !v.ended) {
                  return {
                    state: 'playing', count: vids.length, content: content, visible: visible,
                    paused: paused, ready: v.readyState|0, t: v.currentTime||0
                  };
                }
                if (v.paused) paused++;
              }
              return {
                state: visible ? 'idle' : 'none',
                count: vids.length,
                content: content,
                visible: visible,
                paused: paused,
                ready: bestReady,
                t: bestT
              };
            } catch (e) {
              return { state: 'none', count: 0, visible: 0, paused: 0, ready: -1, t: -1, err: String(e) };
            }
          };

          function postVideoReady() {
            try {
              var v = pickVideo();
              var playing = anyVideoPlaying();
              var ready = !!(v && (
                playing
                || v.currentTime > 0.05
                || v.readyState >= 2
                || (isYouTubeFamily() && !!v)
              ));
              // Debounce "not playing" — multi-video pages (e.g. CNN) fire pause on
              // idle clips while another video is still playing, which flickered the chip.
              if (!playing) {
                if (window.__mmVideoReadyHideTimer) return;
                window.__mmVideoReadyHideTimer = setTimeout(function() {
                  window.__mmVideoReadyHideTimer = null;
                  try {
                    var stillPlaying = anyVideoPlaying();
                    var vv = pickVideo();
                    var stillReady = !!(stillPlaying || (vv && (vv.currentTime > 0.05 || vv.readyState >= 2 || (isYouTubeFamily() && !!vv))));
                    if (window.__mmLastVideoPlaying === stillPlaying && window.__mmLastVideoReady === stillReady) return;
                    window.__mmLastVideoPlaying = stillPlaying;
                    window.__mmLastVideoReady = stillReady;
                    if (window.webkit && webkit.messageHandlers && webkit.messageHandlers.mmMediaPip) {
                      webkit.messageHandlers.mmMediaPip.postMessage({
                        videoReady: stillReady,
                        videoPlaying: stillPlaying
                      });
                    }
                  } catch (e2) {}
                }, 700);
                return;
              }
              if (window.__mmVideoReadyHideTimer) {
                clearTimeout(window.__mmVideoReadyHideTimer);
                window.__mmVideoReadyHideTimer = null;
              }
              if (window.__mmLastVideoPlaying === playing && window.__mmLastVideoReady === ready) return;
              window.__mmLastVideoPlaying = playing;
              window.__mmLastVideoReady = ready;
              if (window.webkit && webkit.messageHandlers && webkit.messageHandlers.mmMediaPip) {
                webkit.messageHandlers.mmMediaPip.postMessage({
                  videoReady: ready,
                  videoPlaying: playing
                });
              }
            } catch (e) {}
          }

          function removeLegacyPipChip() {
            try {
              var btn = document.getElementById('mm-pip-chip');
              if (btn) btn.remove();
            } catch (e) {}
          }

          function scanVideos() {
            try {
              collectVideos(document, []).forEach(bindVideo);
              removeLegacyPipChip();
              // Music: no PiP — exit ghost HTML presentation mode if any.
              if (isYouTubeMusic()) {
                exitInvisibleMusicHtmlPip();
              }
              if (window.__mmPipSuppressed) {
                if (anyInPiP()) postPip(false);
              } else if (window.__mmPreferPip) {
                var v = pickVideo();
                if (v && v.ended && isInPiP(v)) {
                  window.__mmPipAdvanceUntil = Date.now() + 15000;
                  forceLeaveHtmlPip(v);
                  tryAdvanceYouTubeNext();
                  schedulePipReenter(v);
                } else if (anyInPiP()) {
                  postPip(true);
                } else if (v && !v.ended) {
                  tryReenterOrClear('scan.prefer');
                } else if (v && v.ended) {
                  tryAdvanceYouTubeNext();
                  schedulePipReenter(v);
                }
              } else if (anyInPiP()) {
                postPip(true);
              }
              postVideoReady();
            } catch (e) {}
          }

          // YTM / MSE: track changes rarely navigate; watch media lifecycle + player title.
          ['emptied', 'loadstart', 'loadedmetadata', 'loadeddata', 'durationchange'].forEach(function(type) {
            document.addEventListener(type, function(e) {
              var v = e.target;
              if (!v || v.tagName !== 'VIDEO') return;
              noteTrackChange(type);
            }, true);
          });

          document.addEventListener('playing', function(e) {
            var v = e.target;
            if (!v || v.tagName !== 'VIDEO') return;
            postVideoReady();
            if (isYouTubeMusic()) {
              exitInvisibleMusicHtmlPip();
              return;
            }
            if (!window.__mmPreferPip) return;
            if (anyInPiP()) return;
            // New decode pipeline after song tap — restore PiP (not after user closed PiP).
            schedulePipReenter(v);
          }, true);

          ['pause', 'ended', 'emptied'].forEach(function(type) {
            document.addEventListener(type, function(e) {
              var v = e.target;
              if (!v || v.tagName !== 'VIDEO') return;
              postVideoReady();
            }, true);
          });

          // Capture at document BEFORE YouTube's listeners. Stopping propagation is what
          // unlocks PiP on YouTube and stops it from dismissing PiP when the app returns.
          document.addEventListener('webkitpresentationmodechanged', function(e) {
            var v = e.target;
            if (v && v.tagName === 'VIDEO') {
              unlockVideo(v);
              if (isInPiP(v)) {
                // Music 0×0 / invisible video: HTML PiP has no window — force inline.
                if (isYouTubeMusic() && !videoHasVisibleSize(v)) {
                  exitInvisibleMusicHtmlPip();
                  try { e.stopImmediatePropagation(); } catch (err) {
                    try { e.stopPropagation(); } catch (err2) {}
                  }
                  return;
                }
                // Simulator / unsupported element: webkit mode latches without a real PiP
                // window and freezes the whole UI — abort immediately.
                if (videoSupportsPip(v) === false) {
                  abortZombiePip('presentationUnsupported', v);
                  try { e.stopImmediatePropagation(); } catch (err) {
                    try { e.stopPropagation(); } catch (err2) {}
                  }
                  return;
                }
                if (window.__mmPipSuppressed) {
                  // Another tab took audio — finish tearing down instead of reclaiming.
                  try {
                    var raw = HTMLVideoElement.prototype.__mmSetPresentationMode;
                    if (raw) raw.call(v, 'inline');
                  } catch (err) {}
                  postPip(false);
                } else {
                  pipLeftAt = 0;
                  window.__mmPreferPip = true;
                  window.__mmPipEnteredAt = Date.now();
                  v.dataset.mmWantPip = '1';
                  v.dataset.mmWantPlay = '1';
                  postPip(true);
                }
              } else if (window.__mmPreferPip && !window.__mmPipSuppressed) {
                handlePipLeave(v);
              } else {
                postDiag('presentation.leave', { keepPrefer: false, video: videoProbe(v) });
                v.dataset.mmWantPip = '0';
                postPip(anyInPiP());
              }
            } else if (window.__mmPreferPip) {
              handlePipLeave(null);
            } else {
              postPip(anyInPiP());
            }
            try { e.stopImmediatePropagation(); } catch (err) {
              try { e.stopPropagation(); } catch (err2) {}
            }
          }, true);

          document.addEventListener('enterpictureinpicture', function(e) {
            var v = e.target;
            if (window.__mmPipSuppressed) {
              try {
                if (document.exitPictureInPicture) document.exitPictureInPicture();
              } catch (err) {}
              postPip(false);
              try { e.stopImmediatePropagation(); } catch (err2) { try { e.stopPropagation(); } catch (e3) {} }
              return;
            }
            pipLeftAt = 0;
            window.__mmPreferPip = true;
            window.__mmPipEnteredAt = Date.now();
            if (v && v.tagName === 'VIDEO') {
              v.dataset.mmWantPip = '1';
              v.dataset.mmWantPlay = '1';
            }
            postPip(true);
            try { e.stopImmediatePropagation(); } catch (err) { try { e.stopPropagation(); } catch (e2) {} }
          }, true);

          document.addEventListener('leavepictureinpicture', function(e) {
            var v = e.target;
            if (window.__mmPreferPip) {
              handlePipLeave(v && v.tagName === 'VIDEO' ? v : null);
            } else {
              if (v && v.tagName === 'VIDEO') v.dataset.mmWantPip = '0';
              postPip(anyInPiP());
            }
          }, true);

          function tickMedia() {
            if (document.visibilityState === 'hidden' && !anyInPiP() && !window.__mmPreferPip) return;
            markPlayingState();
            scanVideos();
          }
          setInterval(tickMedia, 1200);
          scanVideos();
          markPlayingState();

          try {
            var moTimer = null;
            var mo = new MutationObserver(function() {
              if (moTimer) return;
              moTimer = setTimeout(function() {
                moTimer = null;
                if (document.visibilityState === 'hidden' && !anyInPiP()) return;
                scanVideos();
              }, 280);
            });
            mo.observe(document.documentElement || document, { childList: true, subtree: true });
          } catch (e) {}

          var mediaGestureAt = 0;
          var mediaGestureMoved = false;
          var mediaGestureX = 0;
          var mediaGestureY = 0;
          var mediaGestureVideo = null;
          var lastTapAt = 0;
          var lastTapVideo = null;
          var playConfirmToken = 0;
          function playerVideoFromNode(node) {
            var el = node && node.nodeType === 1 ? node : null;
            var depth = 0;
            while (el && el !== document.body && depth < 8) {
              if (el.tagName === 'VIDEO') return el;
              var cls = typeof el.className === 'string' ? el.className : '';
              if (el.id === 'movie_player' || cls.indexOf('html5-video-player') >= 0) {
                try { return el.querySelector('video'); } catch (err) { return null; }
              }
              var videos = null;
              try { videos = el.querySelectorAll('video'); } catch (err2) {}
              if (videos && videos.length === 1) return videos[0];
              if (videos && videos.length > 1) return null;
              el = el.parentElement;
              depth += 1;
            }
            return null;
          }
          function noteMediaGestureStart(x, y, target) {
            mediaGestureAt = Date.now();
            mediaGestureMoved = false;
            mediaGestureX = x || 0;
            mediaGestureY = y || 0;
            mediaGestureVideo = playerVideoFromNode(target);
          }
          function noteMediaGestureMove(x, y) {
            if (!mediaGestureAt) return;
            if (Math.abs((x || 0) - mediaGestureX) > 12 || Math.abs((y || 0) - mediaGestureY) > 12) {
              mediaGestureMoved = true;
            }
          }
          function recentMediaTap() {
            return mediaGestureAt > 0 && !mediaGestureMoved && (Date.now() - mediaGestureAt) < 1000;
          }
          function confirmedVideoTap(v) {
            return !!(v && lastTapVideo === v && (Date.now() - lastTapAt) < 800);
          }
          document.addEventListener('pointerdown', function(e) {
            if (!e.isTrusted) return;
            noteMediaGestureStart(e.clientX, e.clientY, e.target);
          }, true);
          document.addEventListener('pointermove', function(e) {
            noteMediaGestureMove(e.clientX, e.clientY);
          }, true);
          document.addEventListener('pointerup', function(e) {
            if (!e.isTrusted || !mediaGestureAt) return;
            if (!mediaGestureMoved && (Date.now() - mediaGestureAt) < 500 && mediaGestureVideo) {
              lastTapAt = Date.now();
              lastTapVideo = mediaGestureVideo;
            }
            mediaGestureVideo = null;
          }, true);
          document.addEventListener('pointercancel', function() {
            mediaGestureMoved = true;
            mediaGestureVideo = null;
          }, true);

          document.addEventListener('play', function(e) {
            var v = e.target;
            if (v && v.tagName === 'VIDEO') {
              bindVideo(v);
              v.dataset.mmWantPlay = '1';
              if (isYouTubeMusic()) {
                exitInvisibleMusicHtmlPip();
              }
              // Site autoplay (YouTube previews, up-next) fires a trusted play event.
              // While the floating player is up, only a finished tap on this video may dismiss it.
              if (window.__mmCustomPlayerActive) {
                var gesturePending = mediaGestureVideo === v && !mediaGestureMoved && (Date.now() - mediaGestureAt) < 700;
                if (gesturePending) {
                  var token = ++playConfirmToken;
                  var video = v;
                  var settled = false;
                  function finishTap() {
                    if (settled || token !== playConfirmToken) return;
                    settled = true;
                    var tap = !mediaGestureMoved && mediaGestureAt && (Date.now() - mediaGestureAt) < 700 && document.visibilityState === 'visible';
                    if (!tap) {
                      try { video.pause(); } catch (err) {}
                      return;
                    }
                    postUserPlay();
                    retryPlayAfterTakeover(video);
                  }
                  function onUp() {
                    document.removeEventListener('pointerup', onUp, true);
                    document.removeEventListener('pointercancel', onCancel, true);
                    setTimeout(finishTap, 0);
                  }
                  function onCancel() {
                    document.removeEventListener('pointerup', onUp, true);
                    document.removeEventListener('pointercancel', onCancel, true);
                    mediaGestureMoved = true;
                    setTimeout(finishTap, 0);
                  }
                  document.addEventListener('pointerup', onUp, true);
                  document.addEventListener('pointercancel', onCancel, true);
                  setTimeout(finishTap, 700);
                  return;
                }
                if (!confirmedVideoTap(v) || document.visibilityState !== 'visible') {
                  try { v.pause(); } catch (err) {}
                  return;
                }
                postUserPlay();
                retryPlayAfterTakeover(v);
                return;
              }
              var tapped = e.isTrusted && recentMediaTap();
              // A real tap lets native release the floating player so inline video can take over.
              if (tapped && document.visibilityState === 'visible') {
                postUserPlay();
                // First tap often loses the AVAudioSession race while the other tab exits PiP.
                retryPlayAfterTakeover(v);
              }
              // Music has no PiP reenter path.
              if (isYouTubeMusic()) return;
              if (window.__mmPreferPip && !isInPiP(v)) {
                schedulePipReenter(v);
              }
            }
          }, true);

          document.addEventListener('ended', function(e) {
            var v = e.target;
            if (!v || v.tagName !== 'VIDEO') return;
            if (!window.__mmPreferPip || isYouTubeMusic()) return;
            // Natural end while sticky: leave PiP, advance playlist, re-enter on next item.
            window.__mmPipAdvanceUntil = Date.now() + 12000;
            postDiag('ended.next', { video: videoProbe(v), hidden: document.visibilityState === 'hidden' });
            forceLeaveHtmlPip(v);
            tryAdvanceYouTubeNext();
            schedulePipReenter(v);
          }, true);

          // YouTube SPA next / related navigation.
          document.addEventListener('yt-navigate-finish', function() {
            if (!window.__mmPreferPip) return;
            setTimeout(function() { tryReenterOrClear('yt-navigate-finish'); }, 350);
          }, true);

          document.addEventListener('seeking', function(e) {
            var v = e.target;
            if (!v || v.tagName !== 'VIDEO') return;
            notePipSeeking(v);
          }, true);
          document.addEventListener('seeked', function(e) {
            var v = e.target;
            if (!v || v.tagName !== 'VIDEO') return;
            // Keep a short grace so play() does not fire mid-scrub release.
            if (isInPiP(v)) window.__mmPipUserSeekUntil = Date.now() + 800;
          }, true);

          document.addEventListener('pause', function(e) {
            var v = e.target;
            if (!v || v.tagName !== 'VIDEO') return;
            if (window.__mmPipSuppressed) return;
            // Initial load / stall: WebKit pauses while readyState is low. Forcing play()
            // here (especially with sticky PiP prefer) causes audible play↔pause thrashing.
            if (isLikelyBufferingPause(v)) return;
            if (isInPiP(v)) {
              // System PiP chrome owns transport (scrub / pause / play). Never force play()
              // here — that cancels progress-bar dragging and pause taps.
              if (isPipSeeking(v) || v.seeking) {
                notePipSeeking(v);
              }
              return;
            }
            if (v.dataset.mmWantPip === '1' || wantsPip()) {
              setTimeout(keepPipPlaying, 350);
              return;
            }
            // Only auto-resume when the page is already hidden (app background / lock).
            // While visible, allow the user to pause normally.
            // Tab deselected: do not fight our explicit pause.
            if (window.__mmTabInactive) return;
            if (document.visibilityState === 'hidden' && (wantsKeepAlive() || v.dataset.mmWantPlay === '1')) {
              setTimeout(function() {
                if (window.__mmTabInactive) return;
                if (!pipPlaybackHealthy()) forceResumePlaying();
              }, 400);
              return;
            }
            if (document.visibilityState === 'visible') {
              v.dataset.mmWantPlay = '0';
            }
          }, true);

          document.addEventListener('visibilitychange', function(e) {
            // Inactive tab: never force-resume (app-background keep-alive is for the selected tab).
            if (window.__mmTabInactive) return;
            var keep = wantsPip() || wantsKeepAlive();
            if (document.visibilityState === 'visible') {
              // Returning to the app (from background or by tapping the PiP window).
              // Briefly allow presentationMode → inline so the page is interactive again.
              window.__mmAllowInlineRestoreUntil = Date.now() + 3000;
              resumeVideos();
              return;
            }
            if (keep && document.visibilityState === 'hidden') {
              try { e.stopImmediatePropagation(); } catch (err) { try { e.stopPropagation(); } catch (e2) {} }
              if (anyInPiP()) {
                // System PiP owns playback — do nothing (no play(), no post spam).
                if (!pipPlaybackHealthy()) {
                  markPlayingState();
                  postPip(true);
                }
                return;
              }
              markPlayingState();
              forceResumePlaying();
              setTimeout(function() {
                if (window.__mmTabInactive) return;
                if (!anyInPiP()) forceResumePlaying();
              }, 400);
              return;
            }
            if (!anyInPiP()) {
              markPlayingState();
              resumeVideos();
            }
          }, true);

          // pagehide / pageshow are also used by some players when the app backgrounds.
          window.addEventListener('pagehide', function(e) {
            if (window.__mmTabInactive) return;
            if (!wantsPip() && !wantsKeepAlive()) return;
            if (anyInPiP()) return;
            try { e.stopImmediatePropagation(); } catch (err) {}
            markPlayingState();
            forceResumePlaying();
          }, true);
          window.addEventListener('pageshow', function(e) {
            if (window.__mmTabInactive) return;
            if (!wantsPip() && !wantsKeepAlive()) return;
            // Never block page lifecycle while the user is looking at the page.
            if (document.visibilityState === 'visible') {
              window.__mmAllowInlineRestoreUntil = Date.now() + 3000;
              if (anyInPiP()) postPip(true);
              return;
            }
            try { e.stopImmediatePropagation(); } catch (err) {}
            if (anyInPiP()) {
              postPip(true);
              return;
            }
            forceResumePlaying();
            keepPipPlaying();
          }, true);

          document.addEventListener('freeze', function() {
            if (window.__mmTabInactive) return;
            if (!wantsKeepAlive() && !wantsPip()) return;
            if (anyInPiP()) return;
            forceResumePlaying();
          }, true);
        })();
        """
    }
}
