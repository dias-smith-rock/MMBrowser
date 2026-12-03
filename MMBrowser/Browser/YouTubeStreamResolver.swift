import Foundation
import WebKit

/// Resolves a YouTube videoId to an AVPlayer-friendly progressive/HLS URL (online only).
/// Ported from YTLite's ANDROID Innertube fast path — no nsig / signatureCipher / poToken.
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

    private static let androidClientVersion = "20.10.38"
    private static let defaultSignatureTimestamp = 20_646
    private static let preferredVideoItags = [18, 22, 37]
    private static let fastPathDeadlineSeconds: TimeInterval = 6
    private static let streamUserAgent =
        "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36"
    private static let androidPackageUAPrefix = "com.google.android.youtube/"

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

        let playback: Playback
        if let fast = await extractFast(videoId: id),
           fast.preferredStreamURL() != nil
        {
            playback = fast
        } else {
            playback = try await extractWithWatchPageFallback(videoId: id)
        }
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

    // MARK: - ANDROID fast path

    private static func extractFast(videoId: String) async -> Playback? {
        await withTaskGroup(of: Playback?.self) { group in
            group.addTask {
                await extractViaAndroidPlayer(
                    videoId: videoId,
                    signatureTimestamp: defaultSignatureTimestamp,
                    clientVersion: androidClientVersion,
                    requestTimeout: fastPathDeadlineSeconds
                )
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(fastPathDeadlineSeconds * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func extractWithWatchPageFallback(videoId: String) async throws -> Playback {
        var signatureTimestamp = defaultSignatureTimestamp
        var lastError: Error = ResolveError.noPlayableURL
        let pages = [
            "https://www.youtube.com/watch?v=\(videoId)",
            "https://m.youtube.com/watch?v=\(videoId)",
        ]
        for pageURL in pages {
            do {
                let html = try await fetchHTML(pageURL)
                if let sts = extractSignatureTimestamp(from: html) {
                    signatureTimestamp = sts
                }
                if let android = await extractViaAndroidPlayer(
                    videoId: videoId,
                    signatureTimestamp: signatureTimestamp,
                    clientVersion: androidClientVersion,
                    requestTimeout: nil
                ), android.preferredStreamURL() != nil {
                    return android
                }
                if let player = extractPlayerResponseJSON(from: html) {
                    let mapped = try mapPlayerResponse(player, fallbackVideoId: videoId)
                    if mapped.preferredStreamURL() != nil { return mapped }
                }
            } catch {
                lastError = error
            }
        }

        if let android = await extractViaAndroidPlayer(
            videoId: videoId,
            signatureTimestamp: signatureTimestamp,
            clientVersion: androidClientVersion,
            requestTimeout: nil
        ), android.preferredStreamURL() != nil {
            return android
        }

        throw lastError
    }

    private static func extractViaAndroidPlayer(
        videoId: String,
        signatureTimestamp: Int,
        clientVersion: String,
        requestTimeout: TimeInterval?
    ) async -> Playback? {
        let androidUA = "\(androidPackageUAPrefix)\(clientVersion) (Linux; U; Android 11) gzip"
        let body: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "ANDROID",
                    "clientVersion": clientVersion,
                    "androidSdkVersion": 30,
                    "userAgent": androidUA,
                    "osName": "Android",
                    "osVersion": "11",
                    "hl": "en",
                    "timeZone": "UTC",
                    "utcOffsetMinutes": 0,
                ],
            ],
            "videoId": videoId,
            "playbackContext": [
                "contentPlaybackContext": [
                    "html5Preference": "HTML5_PREF_WANTS",
                    "signatureTimestamp": signatureTimestamp,
                ],
            ],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }

        var request = URLRequest(
            url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!
        )
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(androidUA, forHTTPHeaderField: "User-Agent")
        request.setValue("3", forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
        if let requestTimeout {
            request.timeoutInterval = requestTimeout
        }

        do {
            let (respData, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let player = try JSONSerialization.jsonObject(with: respData) as? [String: Any]
            else { return nil }
            let mapped = try mapPlayerResponse(player, fallbackVideoId: videoId)
            guard mapped.formats.contains(where: \.isMuxed) || mapped.hlsManifestURL != nil else {
                return nil
            }
            return mapped
        } catch {
            return nil
        }
    }

    // MARK: - Watch HTML helpers

    private static func fetchHTML(_ urlString: String) async throws -> String {
        guard let url = URL(string: urlString) else { throw ResolveError.network }
        var request = URLRequest(url: url)
        request.setValue(streamUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue(
            "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            forHTTPHeaderField: "Accept"
        )
        request.timeoutInterval = 12
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8), !html.isEmpty
        else { throw ResolveError.network }
        return html
    }

    private static func extractSignatureTimestamp(from html: String) -> Int? {
        let patterns = [
            #"\"STS\"\s*:\s*(\d+)"#,
            #"signatureTimestamp[=:]\s*(\d+)"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(
                      in: html,
                      range: NSRange(html.startIndex..., in: html)
                  ),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: html),
                  let value = Int(html[range])
            else { continue }
            return value
        }
        return nil
    }

    private static func extractPlayerResponseJSON(from html: String) -> [String: Any]? {
        let marker = "ytInitialPlayerResponse"
        var searchStart = html.startIndex
        while let markerRange = html.range(of: marker, range: searchStart..<html.endIndex) {
            var after = html[markerRange.upperBound...]
            after = after.drop(while: { $0.isWhitespace || $0 == "=" || $0 == "\n" || $0 == "\r" })
            if after.hasPrefix("null") {
                searchStart = markerRange.upperBound
                continue
            }
            guard after.first == "{" else {
                searchStart = markerRange.upperBound
                continue
            }
            if let jsonText = extractBalancedObject(from: html, startingAt: after.startIndex),
               let data = jsonText.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               obj["videoDetails"] != nil || obj["streamingData"] != nil
            {
                return obj
            }
            searchStart = markerRange.upperBound
        }
        return nil
    }

    private static func extractBalancedObject(from text: String, startingAt start: String.Index) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var i = start
        while i < text.endIndex {
            let ch = text[i]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                switch ch {
                case "\"":
                    inString = true
                case "{":
                    depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        return String(text[start...i])
                    }
                default:
                    break
                }
            }
            i = text.index(after: i)
        }
        return nil
    }

    private static func mapPlayerResponse(
        _ player: [String: Any],
        fallbackVideoId: String
    ) throws -> Playback {
        let status = ((player["playabilityStatus"] as? [String: Any])?["status"] as? String)?
            .uppercased() ?? ""
        guard status == "OK" || status.isEmpty else {
            let reason = ((player["playabilityStatus"] as? [String: Any])?["reason"] as? String)
            throw ResolveError.unplayable(reason ?? status.lowercased())
        }

        let streaming = player["streamingData"] as? [String: Any] ?? [:]
        let hlsManifestURL = (streaming["hlsManifestUrl"] as? String)?
            .ytUnescaped
            .nilIfEmpty
            .flatMap(URL.init(string:))

        let progressive = streaming["formats"] as? [[String: Any]] ?? []
        let adaptive = streaming["adaptiveFormats"] as? [[String: Any]] ?? []
        let formats: [StreamFormat] = (progressive + adaptive).compactMap { item in
            guard let urlString = (item["url"] as? String)?.nilIfEmpty,
                  let url = URL(string: urlString.ytUnescaped)
            else { return nil }
            let mime = (item["mimeType"] as? String) ?? (item["type"] as? String) ?? ""
            let codecs = mimeCodecs(mime)
            let hasAudio = codecs.contains(where: {
                $0.hasPrefix("mp4a") || $0.hasPrefix("opus") || $0.hasPrefix("aac")
            })
                || mime.contains("audio/")
                || item["audioQuality"] != nil
                || item["audioSampleRate"] != nil
            let hasVideo = codecs.contains(where: {
                $0.hasPrefix("avc") || $0.hasPrefix("vp9") || $0.hasPrefix("av01") || $0.hasPrefix("hev")
            })
                || mime.contains("video/")
                || ((item["width"] as? Int) ?? 0) > 0
                || ((item["height"] as? Int) ?? 0) > 0
            return StreamFormat(
                itag: intValue(item["itag"]) ?? 0,
                url: url,
                mimeType: mime,
                width: intValue(item["width"]) ?? 0,
                height: intValue(item["height"]) ?? 0,
                hasAudio: hasAudio,
                hasVideo: hasVideo
            )
        }

        guard !formats.isEmpty || hlsManifestURL != nil else {
            throw ResolveError.noPlayableURL
        }

        let details = player["videoDetails"] as? [String: Any] ?? [:]
        let videoId = (details["videoId"] as? String)?.nilIfEmpty ?? fallbackVideoId
        let title = (details["title"] as? String)?.nilIfEmpty ?? videoId

        return Playback(
            videoId: videoId,
            title: title,
            formats: formats,
            hlsManifestURL: hlsManifestURL
        )
    }

    private static func mimeCodecs(_ mime: String) -> [String] {
        guard let range = mime.range(of: "codecs=\"") else { return [] }
        let rest = mime[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return [] }
        return String(rest[..<end])
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func intValue(_ any: Any?) -> Int? {
        switch any {
        case let i as Int: return i
        case let n as NSNumber: return n.intValue
        case let s as String: return Int(s)
        default: return nil
        }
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

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }

    var ytUnescaped: String {
        replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "\\/", with: "/")
    }
}
