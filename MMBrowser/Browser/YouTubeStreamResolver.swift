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

    /// YouTube album playlists use an `OLAK` list id and often have no `v=` on the tapped link.
    static func albumPlaylistId(from url: URL?) -> String? {
        guard let url, isYouTube(url) else { return nil }
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let list = comps.queryItems?.first(where: { $0.name == "list" })?.value
        else { return nil }
        let trimmed = list.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("OLAK"), trimmed.count >= 12 else { return nil }
        return trimmed
    }

    struct AlbumTrack: Equatable {
        let videoId: String
        var title: String
        var author: String
        var durationText: String
    }

    /// Songs that belong to this album, in album order. Does not include recommendations.
    static func albumTracks(playlistId: String) async -> [AlbumTrack] {
        let id = playlistId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.hasPrefix("OLAK"), id.count >= 12 else { return [] }
        if let cached = cachedAlbumTracks(for: id) { return cached }

        var tracks: [AlbumTrack] = []
        var seen = Set<String>()
        var continuation: String?
        var page = 0
        repeat {
            let payload: [String: Any]
            if let continuation {
                payload = ["context": albumBrowseContext(), "continuation": continuation]
            } else {
                payload = ["context": albumBrowseContext(), "browseId": "VL\(id)"]
            }
            guard let json = await postAlbumBrowse(payload) else { break }
            let parsed = parseAlbumBrowse(json, playlistId: id)
            for track in parsed.tracks where seen.insert(track.videoId).inserted {
                tracks.append(track)
                if tracks.count >= 100 { break }
            }
            let next = parsed.continuation
            if next == nil || next == continuation { break }
            continuation = next
            page += 1
        } while tracks.count < 100 && page < 4

        if !tracks.isEmpty {
            storeAlbumTracks(tracks, for: id)
        }
        return tracks
    }

    private static let albumBrowseClientVersion = "2.20261214.00.00"
    private static let albumTrackCacheLock = NSLock()
    private static var albumTrackCache: [String: (at: Date, tracks: [AlbumTrack])] = [:]
    private static let albumTrackTTL: TimeInterval = 10 * 60

    private static func albumBrowseContext() -> [String: Any] {
        [
            "client": [
                "clientName": "MWEB",
                "clientVersion": albumBrowseClientVersion,
                "hl": "en",
                "gl": "US",
            ] as [String: Any],
        ]
    }

    private static func postAlbumBrowse(_ payload: [String: Any]) async -> Any? {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"),
              let body = try? JSONSerialization.data(withJSONObject: payload)
        else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("https://m.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("2", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(albumBrowseClientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            return try JSONSerialization.jsonObject(with: data)
        } catch {
            return nil
        }
    }

    private static func parseAlbumBrowse(_ json: Any, playlistId: String) -> (tracks: [AlbumTrack], continuation: String?) {
        var tracks: [AlbumTrack] = []
        var seen = Set<String>()
        var continuation: String?
        func walk(_ node: Any) {
            if let array = node as? [Any] {
                for item in array { walk(item) }
                return
            }
            guard let dict = node as? [String: Any] else { return }
            if let lockup = dict["lockupViewModel"] as? [String: Any],
               let track = albumTrack(from: lockup, playlistId: playlistId),
               seen.insert(track.videoId).inserted {
                tracks.append(track)
            }
            if continuation == nil, let token = continuationToken(in: dict["continuationItemViewModel"]) {
                continuation = token
            }
            for (key, value) in dict where key != "lockupViewModel" && key != "continuationItemViewModel" {
                if value is [String: Any] || value is [Any] { walk(value) }
            }
        }
        walk(json)
        return (tracks, continuation)
    }

    private static func continuationToken(in node: Any?) -> String? {
        guard let node else { return nil }
        if let dict = node as? [String: Any] {
            if let token = dict["token"] as? String, token.count > 20 { return token }
            for value in dict.values {
                if let token = continuationToken(in: value) { return token }
            }
        } else if let array = node as? [Any] {
            for value in array {
                if let token = continuationToken(in: value) { return token }
            }
        }
        return nil
    }

    private static func albumTrack(from lockup: [String: Any], playlistId: String) -> AlbumTrack? {
        guard let videoId = watchVideoId(in: lockup, playlistId: playlistId) else { return nil }
        return AlbumTrack(
            videoId: videoId,
            title: lockupTitle(lockup),
            author: lockupAuthor(lockup),
            durationText: lockupDuration(lockup)
        )
    }

    private static func watchVideoId(in node: Any, playlistId: String) -> String? {
        var matched: String?
        func walk(_ node: Any) {
            if matched != nil { return }
            if let dict = node as? [String: Any] {
                if let watch = dict["watchEndpoint"] as? [String: Any],
                   let id = watch["videoId"] as? String,
                   id.count >= 6,
                   (watch["playlistId"] as? String) == playlistId {
                    matched = id
                    return
                }
                for value in dict.values { walk(value) }
            } else if let array = node as? [Any] {
                for value in array { walk(value) }
            }
        }
        walk(node)
        return matched
    }

    private static func lockupTitle(_ lockup: [String: Any]) -> String {
        guard let metadata = lockup["metadata"] as? [String: Any],
              let view = metadata["lockupMetadataViewModel"] as? [String: Any],
              let title = view["title"] as? [String: Any],
              let content = title["content"] as? String
        else { return "" }
        return content.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func lockupAuthor(_ lockup: [String: Any]) -> String {
        guard let metadata = lockup["metadata"] as? [String: Any],
              let view = metadata["lockupMetadataViewModel"] as? [String: Any],
              let meta = view["metadata"] as? [String: Any],
              let content = meta["contentMetadataViewModel"] as? [String: Any],
              let rows = content["metadataRows"] as? [Any],
              let first = rows.first as? [String: Any],
              let parts = first["metadataParts"] as? [Any],
              let part = parts.first as? [String: Any],
              let text = part["text"] as? [String: Any],
              let author = text["content"] as? String
        else { return "" }
        return author.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func lockupDuration(_ node: Any) -> String {
        if let dict = node as? [String: Any] {
            if let badge = dict["thumbnailBadgeViewModel"] as? [String: Any],
               let text = badge["text"] as? String {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.range(of: #"^\d{1,2}:\d{2}(?::\d{2})?$"#, options: .regularExpression) != nil {
                    return trimmed
                }
            }
            for value in dict.values {
                let found = lockupDuration(value)
                if !found.isEmpty { return found }
            }
        } else if let array = node as? [Any] {
            for value in array {
                let found = lockupDuration(value)
                if !found.isEmpty { return found }
            }
        }
        return ""
    }

    private static func cachedAlbumTracks(for playlistId: String) -> [AlbumTrack]? {
        albumTrackCacheLock.lock()
        defer { albumTrackCacheLock.unlock() }
        guard let hit = albumTrackCache[playlistId] else { return nil }
        if Date().timeIntervalSince(hit.at) > albumTrackTTL || hit.tracks.isEmpty {
            albumTrackCache[playlistId] = nil
            return nil
        }
        return hit.tracks
    }

    private static func storeAlbumTracks(_ tracks: [AlbumTrack], for playlistId: String) {
        albumTrackCacheLock.lock()
        albumTrackCache[playlistId] = (Date(), tracks)
        albumTrackCacheLock.unlock()
    }

    private static func isYouTube(_ url: URL) -> Bool {
        YouTubeDarkMode.isYouTube(url)
    }

    static func resolve(videoId: String) async throws -> Playback {
        try await resolve(videoId: videoId, forceRefresh: false)
    }

    /// `forceRefresh` ignores a still-valid cache and stores a new result.
    /// An in-flight resolve for the same id is reused instead of starting a second one.
    static func resolve(videoId: String, forceRefresh: Bool) async throws -> Playback {
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { throw ResolveError.emptyVideoId }

        if !forceRefresh, let cached = cachedPlayback(for: id) {
            return cached
        }

        let (ticket, isOwner) = claimInflight(for: id)
        if !isOwner {
            return try await ticket.task.value
        }

        do {
            let playback = try await ticket.task.value
            guard playback.preferredStreamURL() != nil else {
                finishInflight(id, ticket)
                throw ResolveError.noPlayableURL
            }
            storePlayback(playback, for: id)
            finishInflight(id, ticket)
            return playback
        } catch {
            finishInflight(id, ticket)
            throw error
        }
    }

    /// Resolves when there is no usable cache, or the cache expires sooner than `minimumRemaining`.
    /// Failures are ignored so a warm-up cannot interrupt the song that is already playing.
    static func resolveIfNeeded(videoId: String, minimumRemaining: TimeInterval) async {
        let id = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.count >= 6 else { return }
        let remaining = cacheRemaining(for: id)
        if let remaining, remaining >= minimumRemaining { return }
        do {
            _ = try await resolve(videoId: id, forceRefresh: remaining != nil)
        } catch {
            PipProbe.log("ytNative.prefetch.fail", ["id": id, "err": error.localizedDescription])
        }
    }

    /// Cached results with less than this left are treated as about to expire.
    static let aboutToExpireMargin: TimeInterval = 60

    private static let playbackCacheTTL: TimeInterval = 10 * 60
    private static let playbackCacheLock = NSLock()
    private static var playbackCache: [String: (playback: Playback, at: Date)] = [:]
    private static var inflight: [String: ResolveTicket] = [:]

    private final class ResolveTicket {
        let task: Task<Playback, Error>
        init(_ task: Task<Playback, Error>) { self.task = task }
    }

    private static func claimInflight(for id: String) -> (ResolveTicket, Bool) {
        playbackCacheLock.lock()
        if let existing = inflight[id] {
            playbackCacheLock.unlock()
            return (existing, false)
        }
        let ticket = ResolveTicket(Task { try await extract(videoId: id) })
        inflight[id] = ticket
        playbackCacheLock.unlock()
        return (ticket, true)
    }

    private static func finishInflight(_ id: String, _ ticket: ResolveTicket) {
        playbackCacheLock.lock()
        if inflight[id] === ticket {
            inflight[id] = nil
        }
        playbackCacheLock.unlock()
    }

    /// Seconds until the cached resolve expires. Nil when missing or already expired.
    private static func cacheRemaining(for videoId: String) -> TimeInterval? {
        playbackCacheLock.lock()
        defer { playbackCacheLock.unlock() }
        guard let hit = playbackCache[videoId] else { return nil }
        let remaining = playbackCacheTTL - Date().timeIntervalSince(hit.at)
        if remaining <= 0 || hit.playback.preferredStreamURL() == nil {
            playbackCache[videoId] = nil
            return nil
        }
        return remaining
    }

    /// Title captured when this video was resolved, if it is still cached and is not just the id.
    static func cachedTitle(for videoId: String) -> String? {
        let title = cachedPlayback(for: videoId)?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard title.count >= 1, title != videoId else { return nil }
        return title
    }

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
      if (window.__mmYTLinkPlayV4) return;
      window.__mmYTLinkPlayV4 = true;
      if (typeof window.__mmYTNativePlay !== 'boolean') window.__mmYTNativePlay = false;
      function youtubeURL(href) {
        try { return new URL(href, location.href); } catch (e) { return null; }
      }
      function isYouTubeHost(hostname) {
        var h = (hostname || '').toLowerCase();
        return h === 'youtu.be' || h === 'youtube.com' || h.slice(-12) === '.youtube.com'
          || h === 'youtube-nocookie.com' || h.slice(-21) === '.youtube-nocookie.com';
      }
      function videoIdFromURL(href) {
        try {
          var u = youtubeURL(href);
          if (!u) return null;
          var h = (u.hostname || '').toLowerCase();
          if (!isYouTubeHost(h)) return null;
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
      function albumListFromURL(href) {
        var u = youtubeURL(href);
        if (!u || !isYouTubeHost(u.hostname)) return null;
        var list = u.searchParams.get('list') || '';
        if (list.indexOf('OLAK') === 0 && list.length >= 12) return list;
        return null;
      }
      var lastClaim = 0;
      var lastKey = '';
      var MOVE_PX = 12;
      var gesture = { tracking: false, x: 0, y: 0, moved: false };
      function cancelTap(e) {
        e.preventDefault();
        try { e.stopImmediatePropagation(); } catch (err) { try { e.stopPropagation(); } catch (err2) {} }
      }
      function noteMove(x, y) {
        if (!gesture.tracking || gesture.moved) return;
        if (Math.abs(x - gesture.x) > MOVE_PX || Math.abs(y - gesture.y) > MOVE_PX) gesture.moved = true;
      }
      function linkTarget(e) {
        var path = e.composedPath ? e.composedPath() : [e.target];
        var href = null;
        var id = null;
        var album = null;
        for (var i = 0; i < path.length; i++) {
          var n = path[i];
          if (!n || n.nodeType !== 1) continue;
          if (n.tagName === 'A' && n.href) {
            if (!href) href = n.href;
            if (!album) album = albumListFromURL(n.href);
            if (!id) id = videoIdFromURL(n.href);
          }
          if (!id && n.getAttribute) {
            var dataId = n.getAttribute('data-video-id');
            if (dataId && dataId.length >= 6 && dataId.indexOf(',') === -1 && dataId.indexOf(' ') === -1) id = dataId;
          }
        }
        if (!id && href) id = videoIdFromURL(href);
        if (!album && href) album = albumListFromURL(href);
        if (!id && !album) return null;
        if (id && id === videoIdFromURL(location.href) && !album) return null;
        return { href: href, id: id, album: album };
      }
      function claimTap(e) {
        if (!window.__mmYTNativePlay) return;
        if (e.type === 'pointerdown') {
          if (!e.isTrusted || (e.button && e.button !== 0)) return;
          gesture.tracking = true;
          gesture.moved = false;
          gesture.x = e.clientX;
          gesture.y = e.clientY;
          return;
        }
        if (e.type === 'pointermove') {
          noteMove(e.clientX, e.clientY);
          return;
        }
        if (e.type === 'touchmove') {
          var t = e.touches && e.touches[0];
          if (t) noteMove(t.clientX, t.clientY);
          return;
        }
        if (e.type === 'pointercancel' || e.type === 'touchcancel') {
          gesture.moved = true;
          gesture.tracking = false;
          return;
        }
        if (!e.isTrusted) return;
        if (e.button && e.button !== 0) return;
        if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
        var scrolled = gesture.moved;
        var target = linkTarget(e);
        if (e.type === 'click') {
          gesture.tracking = false;
          gesture.moved = false;
        }
        if (!target) return;
        // A drag that ends on a song must not play or open that song.
        // preventDefault only on click so the scroll itself keeps its momentum.
        if (scrolled) {
          if (e.type === 'click') cancelTap(e);
          else {
            try { e.stopImmediatePropagation(); } catch (err4) { try { e.stopPropagation(); } catch (err5) {} }
          }
          return;
        }
        cancelTap(e);
        var id = target.id;
        var album = target.album;
        var href = target.href;
        var key = (album || '') + '|' + (id || '');
        var now = Date.now();
        if (key === lastKey && now - lastClaim < 800) return;
        lastKey = key;
        lastClaim = now;
        if (!href) {
          href = id
            ? ('https://www.youtube.com/watch?v=' + encodeURIComponent(id))
            : ('https://www.youtube.com/playlist?list=' + encodeURIComponent(album));
        }
        try {
          window.webkit.messageHandlers.mmYouTubeLinkPlay.postMessage({
            videoId: id || '',
            playlistId: album || '',
            href: href
          });
        } catch (err3) {}
      }
      document.addEventListener('pointerdown', claimTap, { capture: true, passive: true });
      document.addEventListener('pointermove', claimTap, { capture: true, passive: true });
      document.addEventListener('touchmove', claimTap, { capture: true, passive: true });
      document.addEventListener('pointercancel', claimTap, true);
      document.addEventListener('touchcancel', claimTap, true);
      document.addEventListener('pointerup', claimTap, true);
      document.addEventListener('touchend', claimTap, true);
      document.addEventListener('click', claimTap, true);
      window.addEventListener('scroll', function() {
        if (gesture.tracking) gesture.moved = true;
      }, true);
      // Album cards often navigate with history.pushState instead of a real link.
      function scrolledVideoNavigation(url) {
        if (!gesture.moved || !url) return false;
        var id = videoIdFromURL(String(url));
        return !!(id && id !== videoIdFromURL(location.href));
      }
      function claimAlbumNavigation(url) {
        if (!window.__mmYTNativePlay || !url) return false;
        var u = youtubeURL(String(url));
        if (!u || !isYouTubeHost(u.hostname)) return false;
        var list = u.searchParams.get('list') || '';
        if (list.indexOf('OLAK') !== 0 || list.length < 12) return false;
        if (gesture.moved) return true;
        var id = videoIdFromURL(u.href) || '';
        var here = youtubeURL(location.href);
        var hereList = here ? (here.searchParams.get('list') || '') : '';
        if (id && id === videoIdFromURL(location.href) && list === hereList) return false;
        var key = list + '|' + id;
        var now = Date.now();
        if (key === lastKey && now - lastClaim < 800) return true;
        lastKey = key;
        lastClaim = now;
        try {
          window.webkit.messageHandlers.mmYouTubeLinkPlay.postMessage({
            videoId: id,
            playlistId: list,
            href: u.href
          });
        } catch (err) {}
        return true;
      }
      var nativePush = history.pushState;
      var nativeReplace = history.replaceState;
      history.pushState = function(state, title, url) {
        if (url && (scrolledVideoNavigation(url) || claimAlbumNavigation(url))) return;
        return nativePush.apply(history, arguments);
      };
      history.replaceState = function(state, title, url) {
        if (url && (scrolledVideoNavigation(url) || claimAlbumNavigation(url))) return;
        return nativeReplace.apply(history, arguments);
      };
    })();
    """
}
