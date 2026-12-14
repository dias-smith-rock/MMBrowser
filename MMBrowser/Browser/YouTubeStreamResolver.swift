import Foundation
import WebKit

/// Resolves a YouTube videoId to an AVPlayer-friendly progressive URL (online only).
/// Playback comes from the bundled `resolution.js` bridge (`bridge-ios.html`).
enum YouTubeStreamResolver {
    struct StreamFormat: Sendable, Equatable {
        let itag: Int
        let url: URL
        let mimeType: String
        let width: Int
        let height: Int
        let hasAudio: Bool
        let hasVideo: Bool

        var isMuxed: Bool { hasAudio && hasVideo }

        var isLikelyMP4: Bool {
            let lower = mimeType.lowercased()
            return lower.contains("mp4") || lower.contains("m4a") || lower.contains("mpeg")
        }
    }

    struct Playback: Sendable, Equatable {
        let videoId: String
        let title: String
        let formats: [StreamFormat]
        let hlsManifestURL: URL?

        func preferredStreamURL(preferVideo: Bool = true) -> URL? {
            if preferVideo {
                for itag in preferredVideoItags {
                    if let hit = formats.first(where: { $0.itag == itag && $0.isMuxed }) {
                        return hit.url
                    }
                }
                if let muxedMP4 = formats
                    .filter({ $0.isMuxed && $0.isLikelyMP4 })
                    .max(by: { $0.height < $1.height })
                {
                    return muxedMP4.url
                }
                if let muxed = formats.filter(\.isMuxed).max(by: { $0.height < $1.height }) {
                    return muxed.url
                }
                // Split HLS is not a single audio+video file. The floating player must not use it.
                return nil
            }
            return formats.first(where: { $0.hasAudio && !$0.hasVideo })?.url
        }
    }

    enum ResolveError: Error, LocalizedError {
        case emptyVideoId
        case unplayable(String)
        case noPlayableURL
        case network

        var errorDescription: String? {
            switch self {
            case .emptyVideoId: return "Empty video id"
            case .unplayable(let reason): return reason
            case .noPlayableURL: return "No playable stream URL"
            case .network: return "Network error"
            }
        }
    }

    /// Headers for AVURLAsset when playing googlevideo / HLS CDN URLs.
    static let streamPlaybackHeaders: [String: String] = [
        "User-Agent": streamUserAgent,
        "Referer": "https://www.youtube.com/",
        "Origin": "https://www.youtube.com",
    ]

    private static let preferredVideoItags = [18, 22, 37]
    private static let streamUserAgent =
        "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"

    // MARK: - Public

    static func videoId(from url: URL?) -> String? {
        guard let url else { return nil }
        let host = url.host?.lowercased() ?? ""
        guard YouTubeDarkMode.isYouTubeHost(host) else { return nil }

        if host == "youtu.be" {
            let id = url.pathComponents.first(where: { $0 != "/" }) ?? url.lastPathComponent
            let trimmed = id.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return trimmed.count >= 6 ? trimmed : nil
        }

        let path = url.path
        if path.lowercased().hasPrefix("/shorts/") {
            let id = url.pathComponents.last?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
            if id.count >= 6, id.lowercased() != "shorts" { return id }
        }
        if path.lowercased().hasPrefix("/embed/") || path.lowercased().hasPrefix("/live/") {
            let id = url.pathComponents.last?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
            if id.count >= 6 { return id }
        }
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let v = comps.queryItems?.first(where: { $0.name == "v" })?.value,
           v.count >= 6
        {
            return v
        }
        return PageMediaProbe.videoID(fromPageURL: url.absoluteString)
    }

    static func resolve(videoId: String) async throws -> Playback {
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw ResolveError.emptyVideoId }

        if let cached = cachedPlayback(for: id) {
            return cached
        }

        let playback = try await extract(videoId: id)
        guard playback.preferredStreamURL() != nil else { throw ResolveError.noPlayableURL }
        storePlayback(playback, for: id)
        return playback
    }

    private static let playbackCacheTTL: TimeInterval = 10 * 60
    private static let playbackCacheLock = NSLock()
    private static var playbackCache: [String: (playback: Playback, at: Date)] = [:]

    private static func cachedPlayback(for videoId: String) -> Playback? {
        playbackCacheLock.lock()
        defer { playbackCacheLock.unlock() }
        guard let hit = playbackCache[videoId] else { return nil }
        if Date().timeIntervalSince(hit.at) > playbackCacheTTL || hit.playback.preferredStreamURL() == nil {
            playbackCache[videoId] = nil
            return nil
        }
        return hit.playback
    }

    private static func storePlayback(_ playback: Playback, for videoId: String) {
        guard playback.preferredStreamURL() != nil else { return }
        playbackCacheLock.lock()
        playbackCache[videoId] = (playback, Date())
        playbackCacheLock.unlock()
    }

    private static func extract(videoId: String) async throws -> Playback {
        try await YouTubeResolverBridge.shared.playback(videoId: videoId)
    }
}

/// Captures a tap on a YouTube song/video link so native code can resolve it
/// before the watch page opens.
enum YouTubeLinkPlayback {
    static let handlerName = "mmYouTubeLinkPlay"

    static var userScript: WKUserScript {
        WKUserScript(
            source: scriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }

    /// Safe to evaluate into an already-loaded YouTube document.
    static var scriptSourceForEvaluation: String { scriptSource }

    private static let scriptSource = """
    (function(){
      if (window.__mmYTLinkPlayInstalled) return;
      window.__mmYTLinkPlayInstalled = true;
      if (typeof window.__mmYTNativePlay !== 'boolean') window.__mmYTNativePlay = false;
      function videoIdFromURL(href) {
        try {
          var u = new URL(href, location.href);
          var h = (u.hostname || '').toLowerCase();
          var yt = h === 'youtu.be' || h === 'youtube.com' || h.slice(-12) === '.youtube.com'
            || h === 'youtube-nocookie.com' || h.slice(-21) === '.youtube-nocookie.com';
          if (!yt) return null;
          if (h === 'youtu.be') {
            var parts = (u.pathname || '').split('/').filter(Boolean);
            var id = parts[0] || '';
            return id.length >= 6 ? id : null;
          }
          var path = u.pathname || '';
          var lower = path.toLowerCase();
          if (lower.indexOf('/shorts/') === 0 || lower.indexOf('/embed/') === 0 || lower.indexOf('/live/') === 0) {
            var segs = path.split('/').filter(Boolean);
            var last = segs[segs.length - 1] || '';
            var lastLower = last.toLowerCase();
            if (last.length >= 6 && lastLower !== 'shorts' && lastLower !== 'embed' && lastLower !== 'live') return last;
          }
          var v = u.searchParams.get('v');
          if (v && v.length >= 6) return v;
          return null;
        } catch (e) { return null; }
      }
      document.addEventListener('click', function(e) {
        if (!window.__mmYTNativePlay) return;
        if (!e.isTrusted || e.button !== 0) return;
        if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
        var path = e.composedPath ? e.composedPath() : [e.target];
        var href = null;
        var id = null;
        for (var i = 0; i < path.length; i++) {
          var n = path[i];
          if (!n || n.nodeType !== 1) continue;
          if (!href && n.tagName === 'A' && n.href) href = n.href;
          if (!id && n.getAttribute) {
            var dataId = n.getAttribute('data-video-id');
            if (dataId && dataId.length >= 6 && dataId.indexOf(',') === -1 && dataId.indexOf(' ') === -1) id = dataId;
          }
          if (href && id) break;
        }
        if (!id && href) id = videoIdFromURL(href);
        if (!id) return;
        if (id === videoIdFromURL(location.href)) return;
        if (!href) href = 'https://www.youtube.com/watch?v=' + encodeURIComponent(id);
        e.preventDefault();
        try { e.stopImmediatePropagation(); } catch (err) { try { e.stopPropagation(); } catch (err2) {} }
        try {
          window.webkit.messageHandlers.mmYouTubeLinkPlay.postMessage({ videoId: id, href: href });
        } catch (err3) {}
      }, true);
    })();
    """
}
