import Foundation
import WebKit

/// Platforms where offline audio/video saving is unavailable; Watch Later may still save a page snapshot.
enum OfflineMediaCopyrightPolicy {
    static func restrictsAudioVideo(on url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        if YouTubeDarkMode.isYouTubeHost(host) { return true }
        if host == "vimeo.com" || host.hasSuffix(".vimeo.com") { return true }
        return false
    }

    /// Shown after adding Watch Later on copyright-restricted hosts.
    static let watchLaterNotice =
        "Due to copyright restrictions, only a page snapshot (text and images) can be saved — audio and video aren’t available offline."

    /// Shown when a user tries to save offline audio/video on those hosts.
    static let saveVideoBlockedNotice =
        "Due to copyright restrictions, audio and video can’t be saved for offline use on this site."
}

struct PageMediaCandidate: Equatable {
    let url: URL
    let mimeType: String?
    let statusID: String?
    let pageURL: String?
    let isHLS: Bool
    let rank: Int
    let discoveredAt: Date

    var suggestedFileName: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: discoveredAt)
        if let statusID, !statusID.isEmpty {
            return "video-\(statusID)-\(stamp).mp4"
        }
        return "video-\(stamp).mp4"
    }
}

/// Discovers downloadable page media via JS playback signals and network hints.
/// Site-agnostic: same rules for every host.
final class PageMediaProbe {
    static let handlerName = "mmPageMedia"

    /// Console filter: `[PageMedia]`. On in DEBUG; release via `defaults write … debug.pageMedia 1`.
    static var isLoggingEnabled: Bool {
        #if DEBUG
        true
        #else
        UserDefaults.standard.bool(forKey: "debug.pageMedia")
        #endif
    }

    static func log(_ event: String, _ fields: [String: Any] = [:]) {
        guard isLoggingEnabled else { return }
        var parts: [String] = ["[PageMedia]", event]
        for key in fields.keys.sorted() {
            guard let value = fields[key] else { continue }
            parts.append("\(key)=\(stringify(value))")
        }
        print(parts.joined(separator: " "))
    }

    static func fileProbeSummary(at url: URL) -> [String: Any] {
        var fields: [String: Any] = [
            "path": url.lastPathComponent,
            "exists": FileManager.default.fileExists(atPath: url.path)
        ]
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value else {
            fields["size"] = -1
            return fields
        }
        fields["size"] = size
        if let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            let prefix = handle.readData(ofLength: 32)
            fields["headHex"] = prefix.map { String(format: "%02x", $0) }.joined()
            if prefix.count >= 8 {
                let ftyp = prefix.subdata(in: 4..<8)
                fields["ftyp"] = String(data: ftyp, encoding: .ascii) ?? "?"
            }
            if let text = String(data: prefix.prefix(24), encoding: .utf8) {
                let cleaned = text.replacingOccurrences(of: "\n", with: " ")
                fields["headText"] = String(cleaned.prefix(24))
            }
        }
        return fields
    }

    private static func stringify(_ value: Any) -> String {
        switch value {
        case let s as String:
            if s.count > 160 { return String(s.prefix(140)) + "…(\(s.count))" }
            return s
        case let u as URL:
            return stringify(u.absoluteString)
        case let b as Bool:
            return b ? "1" : "0"
        case let n as NSNumber:
            return n.stringValue
        case let a as [Any]:
            return "[\(a.count)]"
        case let d as [String: Any]:
            return "{\(d.count)}"
        default:
            return String(describing: value)
        }
    }

    private(set) var isArmed = false
    private(set) var statusID: String?
    private(set) var pageURL: String?
    private(set) var preferredMediaID: String?
    private(set) var pinnedPlaybackURL: URL?
    private var candidates: [PageMediaCandidate] = []
    private var offeredKeys = Set<String>()
    private var savedIdentityKeys = Set<String>()
    private var lastOfferAt: Date?

    var bestCandidate: PageMediaCandidate? {
        bestOfflineCandidate
    }

    /// Candidates for the tweet/watch item currently in view. Other posts' streams stay out.
    private var playbackCandidates: [PageMediaCandidate] {
        guard let statusID, !statusID.isEmpty else { return candidates }
        return candidates.filter { $0.statusID == statusID }
    }

    /// Prefer the URL the player is using; otherwise prefer HLS masters over preview MP4s.
    var bestOfflineCandidate: PageMediaCandidate? {
        let pool = playbackCandidates
        if let pinned = pinnedPlaybackURL,
           matchesVisibleMedia(pinned),
           !Self.isJunkOfflineURL(pinned),
           !Self.isLikelyPreviewURL(pinned),
           !Self.isAudioOnlyStreamURL(pinned) {
            if let match = pool.first(where: { Self.dedupeKey(for: $0.url) == Self.dedupeKey(for: pinned) }) {
                return match
            }
            // A pin from another post must not override the video on this page.
            guard statusID == nil || statusID?.isEmpty == true else { /* fall through */ 
                return rankedBest(in: pool)
            }
            let isHLS = pinned.pathExtension.lowercased() == "m3u8"
                || pinned.absoluteString.lowercased().contains(".m3u8")
            return PageMediaCandidate(
                url: pinned,
                mimeType: isHLS ? "application/vnd.apple.mpegurl" : "video/mp4",
                statusID: statusID,
                pageURL: pageURL,
                isHLS: isHLS,
                rank: 10_000,
                discoveredAt: Date()
            )
        }
        return rankedBest(in: pool)
    }

    /// When the viewport video has a media id, never fall back to another asset.
    private func matchesVisibleMedia(_ url: URL) -> Bool {
        guard let preferred = preferredMediaID, !preferred.isEmpty else { return true }
        return Self.url(url, matchesMediaID: preferred)
    }

    private func rankedBest(in pool: [PageMediaCandidate]) -> PageMediaCandidate? {
        let visiblePool = pool.filter { matchesVisibleMedia($0.url) }
        guard !visiblePool.isEmpty else { return nil }
        let progressive = visiblePool
            .filter { !$0.isHLS && !Self.isCMAFFragmentURL($0.url) && !Self.isJunkOfflineURL($0.url) }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
                return lhs.discoveredAt > rhs.discoveredAt
            }
            .first
        let hlsPool = visiblePool.filter {
            $0.isHLS && !Self.isJunkOfflineURL($0.url) && !Self.isAudioOnlyStreamURL($0.url)
        }
        let hls: PageMediaCandidate? = {
            let masters = hlsPool.filter { Self.isHLSMasterURL($0.url) }
            let ranked = masters.isEmpty ? hlsPool : masters
            return ranked.sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
                return lhs.discoveredAt > rhs.discoveredAt
            }.first
        }()
        // Many players expose a low-quality progressive preview while the real stream is HLS.
        if let hls {
            if progressive == nil || Self.isLikelyPreviewURL(progressive!.url) || Self.isHLSMasterURL(hls.url) {
                return hls
            }
            if hls.rank >= (progressive?.rank ?? 0) {
                return hls
            }
        }
        return progressive ?? hls
            ?? visiblePool.sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
                return lhs.discoveredAt > rhs.discoveredAt
            }.first
    }

    /// Generic preview / trailer / thumb MP4 heuristics (capability-based, no site tables).
    static func isLikelyPreviewURL(_ url: URL) -> Bool {
        let full = url.absoluteString.lowercased()
        let path = url.path.lowercased()
        if full.contains("preview") || full.contains("trailer") { return true }
        if path.contains("/preview/") || path.contains("/trailer/") || path.contains("/thumb/") { return true }
        // Very low ladder rungs are almost always preview clips, not the main asset.
        if full.contains("144p") || full.contains("240p") { return true }
        if full.contains("thumb") && (full.contains(".mp4") || full.contains(".webm")) { return true }
        // Tiny bitrate tokens often mark preview renditions.
        if full.contains("_150k") || full.contains("_250k") { return true }
        if full.contains("_360k") && (full.contains("360p") || full.contains("thumb") || full.contains("preview")) {
            return true
        }
        return false
    }

    var bestProgressiveCandidate: PageMediaCandidate? {
        playbackCandidates
            .filter { !$0.isHLS && !Self.isCMAFFragmentURL($0.url) && !Self.isJunkOfflineURL($0.url) }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
                return lhs.discoveredAt > rhs.discoveredAt
            }
            .first
    }

    var bestHLSCandidate: PageMediaCandidate? {
        let hls = playbackCandidates.filter {
            $0.isHLS && !Self.isJunkOfflineURL($0.url) && !Self.isAudioOnlyStreamURL($0.url)
                && matchesVisibleMedia($0.url)
        }
        let masters = hls.filter { Self.isHLSMasterURL($0.url) }
        let pool = masters.isEmpty ? hls : masters
        return pool.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
            return lhs.discoveredAt > rhs.discoveredAt
        }.first
    }

    func noteCurrentSrc(_ currentSrc: String?) {
        guard let currentSrc, let url = URL(string: currentSrc),
              Self.isHTTPURL(url), !Self.isJunkOfflineURL(url) else { return }
        if let preferred = preferredMediaID, !preferred.isEmpty, !Self.url(url, matchesMediaID: preferred) {
            return
        }
        // Never pin preview/trailer MP4s as the "real" stream.
        if Self.isLikelyPreviewURL(url) {
            _ = noteMediaURL(url, mimeType: nil)
            return
        }
        pinnedPlaybackURL = url
        if let mediaID = Self.mediaID(from: url) {
            preferredMediaID = mediaID
        }
        _ = noteMediaURL(url, mimeType: nil)
    }

    /// Generic junk filter (ads, previews, player libs) — host patterns only for known ad infra.
    static func isJunkOfflineURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        let full = url.absoluteString.lowercased()
        let ext = url.pathExtension.lowercased()
        if isLikelyPreviewURL(url) { return true }
        // Ad / tracker host shapes (not content-site allowlists).
        if host.contains("ads.") || host.hasPrefix("ads") || host.contains("doubleclick")
            || host.contains("googlesyndication") || host.contains("adnxs.") {
            return true
        }
        if path.contains("/ads/") || path.contains("/ad/") || full.contains("advert") { return true }
        if ext == "js" || path.contains("/www-static/") || path.contains("/lib/hls/") { return true }
        return false
    }

    static func url(_ url: URL, matchesMediaID mediaID: String) -> Bool {
        if let id = self.mediaID(from: url) { return id == mediaID }
        return url.absoluteString.contains(mediaID)
    }

    static func mediaID(from url: URL) -> String? {
        let path = url.path
        let markers = [
            "ext_tw_video_thumb/", "amplify_video_thumb/", "tweet_video_thumb/",
            "ext_tw_video/", "amplify_video/", "tweet_video/"
        ]
        for marker in markers {
            guard let range = path.range(of: marker) else { continue }
            let digits = path[range.upperBound...].prefix { $0.isNumber }
            if digits.count >= 8 { return String(digits) }
        }
        let parts = url.path.split(separator: "/").map(String.init)
        for part in parts {
            let base = part.replacingOccurrences(of: ".mp4", with: "")
                .replacingOccurrences(of: ".m3u8", with: "")
            let tokens = base.split(separator: "_").map(String.init)
            guard tokens.count >= 2,
                  let last = tokens.last,
                  last.count >= 7, last.allSatisfy(\.isNumber) else { continue }
            let looksQuality = tokens.contains {
                $0.uppercased().hasSuffix("P") || $0.uppercased().hasSuffix("K")
            }
            if looksQuality { return last }
        }
        for (i, part) in parts.enumerated() where part == "videos" {
            if i + 3 < parts.count,
               parts[i + 1].count == 6, parts[i + 1].allSatisfy(\.isNumber),
               parts[i + 2].count <= 2, parts[i + 2].allSatisfy(\.isNumber),
               parts[i + 3].count >= 7, parts[i + 3].allSatisfy(\.isNumber) {
                return parts[i + 3]
            }
            if i + 4 < parts.count,
               parts[i + 1].count == 4, parts[i + 1].allSatisfy(\.isNumber),
               parts[i + 4].count >= 7, parts[i + 4].allSatisfy(\.isNumber) {
                return parts[i + 4]
            }
        }
        return nil
    }

    /// A single file that carries both audio and video. Split HLS (separate audio and video playlists) is not muxed.
    static func isMuxedContainerURL(_ url: URL) -> Bool {
        if isAudioOnlyStreamURL(url) { return false }
        let path = url.path.lowercased()
        let full = url.absoluteString.lowercased()
        if path.hasSuffix(".m3u8") || full.contains(".m3u8") || full.contains("mpegurl") { return false }
        if path.hasSuffix(".m4s") || path.hasSuffix(".ts") { return false }
        if path.contains("/aud/") || path.contains("/mp4a/") { return false }
        if ["mp4", "webm", "mov"].contains(url.pathExtension.lowercased()) { return true }
        if full.contains(".mp4") || full.contains(".webm") || full.contains(".mov") { return true }
        if full.contains("mime=video/mp4") || full.contains("mime=video%2fmp4") { return true }
        if full.contains("mime=video/webm") || full.contains("mime=video%2fwebm") { return true }
        return false
    }

    /// One file that actually carries both audio and video. Byte-range DASH pieces and audio-only files do not.
    static func isCombinedPlaybackFile(_ url: URL) -> Bool {
        guard isMuxedContainerURL(url) else { return false }
        let full = url.absoluteString.lowercased()
        if full.contains("bytestart=") || full.contains("byteend=") { return false }
        if full.contains("mime=audio") || full.contains("mime%3daudio") { return false }
        if full.contains("codecs=opus") && !full.contains("avc") && !full.contains("hvc") && !full.contains("vp9") {
            return false
        }
        return true
    }

    /// Progressive file when one exists; otherwise an X master playlist the floating player can rewrite.
    var bestFloatingCandidate: PageMediaCandidate? {
        if let muxed = bestMuxedCandidate { return muxed }
        return playbackCandidates
            .filter {
                Self.isPlayableXPlaylist($0.url)
                    && matchesVisibleMedia($0.url)
                    && !Self.isJunkOfflineURL($0.url)
            }
            .sorted { lhs, rhs in
                let lhsRank = Self.xPlaylistPreference(lhs.url)
                let rhsRank = Self.xPlaylistPreference(rhs.url)
                if lhsRank != rhsRank { return lhsRank > rhsRank }
                if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
                return lhs.discoveredAt > rhs.discoveredAt
            }
            .first
    }

    /// Twimg HLS the built-in player can start from: a master, or a variant whose master sibling can be derived.
    static func isPlayableXPlaylist(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        guard host.contains("twimg.com") else { return false }
        let path = url.path.lowercased()
        let full = url.absoluteString.lowercased()
        guard path.hasSuffix(".m3u8") || full.contains(".m3u8") else { return false }
        if path.contains("/pl/mp4a/") || path.contains("/pl/avc1/")
            || path.contains("/pl/hvc1/") || path.contains("/pl/hev1/") {
            return true
        }
        return isHLSMasterURL(url)
    }

    private static func xPlaylistPreference(_ url: URL) -> Int {
        if isHLSMasterURL(url) { return 3 }
        let path = url.path.lowercased()
        if path.contains("/pl/avc1/") || path.contains("/pl/hvc1/") || path.contains("/pl/hev1/") { return 2 }
        return 1
    }

    /// Best single-file audio+video URL for the floating player. Split streams stay out.
    var bestMuxedCandidate: PageMediaCandidate? {
        playbackCandidates
            .filter {
                Self.isMuxedContainerURL($0.url)
                    && matchesVisibleMedia($0.url)
                    && !Self.isJunkOfflineURL($0.url)
                    && !Self.isLikelyPreviewURL($0.url)
            }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
                return lhs.discoveredAt > rhs.discoveredAt
            }
            .first
    }

    /// X audio renditions (`/pl/mp4a/`, `/aud/`) have a timeline and no picture.
    static func isAudioOnlyStreamURL(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if path.contains("/aud/") { return true }
        let audioDir = path.contains("/mp4a/") || path.contains("/audio/")
        let videoDir = path.contains("/avc1/") || path.contains("/hvc1/") || path.contains("/hev1/")
        return audioDir && !videoDir
    }

    static func isHLSMasterURL(_ url: URL) -> Bool {
        let full = url.absoluteString.lowercased()
        let path = url.path.lowercased()
        if full.contains("master.m3u8") || path.hasSuffix("/master.m3u8") { return true }
        if path.contains("/pl/") && path.hasSuffix(".m3u8")
            && !path.contains("/pl/avc1/") && !path.contains("/pl/mp4a/") {
            return true
        }
        return false
    }

    static func isHLSMediaPlaylistURL(_ url: URL) -> Bool {
        let full = url.absoluteString.lowercased()
        let path = url.path.lowercased()
        guard path.hasSuffix(".m3u8") || full.contains(".m3u8") else { return false }
        if isHLSMasterURL(url) { return false }
        return full.contains("index-") || path.contains("/pl/avc1/") || path.contains("/pl/mp4a/")
    }

    static func isCMAFFragmentURL(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if path.contains("/vid/avc1/") || path.contains("/aud/mp4a/") { return true }
        if path.contains("/aud/") && path.hasSuffix(".mp4") { return true }
        return false
    }

    func reset() {
        isArmed = false
        statusID = nil
        pageURL = nil
        preferredMediaID = nil
        pinnedPlaybackURL = nil
        candidates.removeAll()
    }

    func clearSessionOffers() {
        offeredKeys.removeAll()
        savedIdentityKeys.removeAll()
        lastOfferAt = nil
    }

    /// Capability-based: any http(s) page can use the offline media pipeline.
    static func isEligiblePage(_ url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Referer/Origin from the page the user is viewing (never a hardcoded site table).
    static func downloadRefererOrigin(for mediaURL: URL, pageURL: String? = nil) -> (referer: String, origin: String) {
        if let page = pageURL, let pageURL = URL(string: page),
           let scheme = pageURL.scheme, let host = pageURL.host {
            return ("\(scheme)://\(host)/", "\(scheme)://\(host)")
        }
        if let scheme = mediaURL.scheme, let host = mediaURL.host {
            return ("\(scheme)://\(host)/", "\(scheme)://\(host)")
        }
        return ("", "")
    }

    /// Cookie hosts derived from media URL + optional page URL (no site allowlists).
    static func relatedCookieHosts(for mediaURL: URL, pageURL: String? = nil) -> [String] {
        var related: [String] = []
        func addHost(_ raw: String?) {
            guard var host = raw?.lowercased(), !host.isEmpty else { return }
            related.append(host)
            if host.hasPrefix("www.") {
                host.removeFirst(4)
                related.append(host)
            }
            // Include apex (last two labels) for CDN/session cookie matching.
            let parts = host.split(separator: ".").map(String.init)
            if parts.count >= 2 {
                related.append(parts.suffix(2).joined(separator: "."))
            }
        }
        addHost(mediaURL.host)
        if let page = pageURL {
            addHost(URL(string: page)?.host)
        }
        return Array(Set(related))
    }

    func notePageContext(pageURL: String?, statusID: String?) {
        if let pageURL, !pageURL.isEmpty {
            let prevPage = self.pageURL
            self.pageURL = pageURL
            if let prevPage, !prevPage.isEmpty,
               Self.videoID(fromPageURL: prevPage) != Self.videoID(fromPageURL: pageURL) {
                preferredMediaID = nil
                pinnedPlaybackURL = nil
                candidates.removeAll()
            }
        }
        let trimmedID = statusID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedID = (trimmedID?.isEmpty == false ? trimmedID : nil)
            ?? Self.videoID(fromPageURL: pageURL)
        if let resolvedID, !resolvedID.isEmpty {
            if self.statusID != resolvedID {
                pinnedPlaybackURL = nil
                preferredMediaID = nil
                candidates.removeAll { candidate in
                    guard let id = candidate.statusID, !id.isEmpty else { return true }
                    return id != resolvedID
                }
            }
            self.statusID = resolvedID
        }
    }

    /// Viewport video changed. Drop streams that belong to a different asset.
    func noteVisibleMediaID(_ mediaID: String?) {
        let trimmed = mediaID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, !trimmed.isEmpty else { return }
        guard preferredMediaID != trimmed else { return }
        preferredMediaID = trimmed
        if let pinned = pinnedPlaybackURL, !Self.url(pinned, matchesMediaID: trimmed) {
            pinnedPlaybackURL = nil
        }
        candidates.removeAll { !Self.url($0.url, matchesMediaID: trimmed) }
    }

    @discardableResult
    func notePlaying(pageURL: String?, statusID: String?, currentSrc: String?) -> Bool {
        isArmed = true
        notePageContext(pageURL: pageURL, statusID: statusID)
        noteCurrentSrc(currentSrc)
        Self.log("probe.playing", [
            "statusID": self.statusID ?? "",
            "page": pageURL ?? "",
            "currentSrc": currentSrc ?? "",
            "mediaID": preferredMediaID ?? "",
            "pinned": pinnedPlaybackURL?.absoluteString ?? "",
            "candidatesBefore": candidates.count
        ])
        return true
    }

    /// Stable id from common watch-page URL shapes (path / query), any host.
    static func videoID(fromPageURL pageURL: String?) -> String? {
        guard let pageURL, let url = URL(string: pageURL) else { return nil }
        let href = url.absoluteString
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = comps.queryItems {
            let idKeys: Set<String> = ["v", "id", "vid", "video_id", "videoId", "watch"]
            if let match = items.first(where: { idKeys.contains($0.name) }),
               let value = match.value, !value.isEmpty, value.count >= 3 {
                return value
            }
        }
        // /status/123, /watch/abc, /video/123, /video123, /video-abc, /v/abc, /embed/abc
        let patterns = [
            #"/status/([0-9]+)"#,
            #"/watch/([a-zA-Z0-9_-]+)"#,
            #"/embed/([a-zA-Z0-9_-]+)"#,
            #"/v/([a-zA-Z0-9_-]+)"#,
            #"/videos?/([a-zA-Z0-9_-]+)"#,
            #"/video-([a-zA-Z0-9]+)"#,
            #"/video([0-9]{5,})"#
        ]
        for pattern in patterns {
            if let m = href.range(of: pattern, options: .regularExpression) {
                let s = String(href[m])
                if let id = s.split(separator: "/").last.map(String.init)?
                    .replacingOccurrences(of: "video-", with: "")
                    .replacingOccurrences(of: "video", with: ""),
                   !id.isEmpty {
                    return id
                }
            }
        }
        return nil
    }

    @discardableResult
    func noteMediaURL(_ url: URL, mimeType: String?) -> PageMediaCandidate? {
        guard Self.isHTTPURL(url) else { return nil }
        if Self.isJunkOfflineURL(url) {
            Self.log("probe.skipJunk", ["url": url.absoluteString])
            return nil
        }
        let mime = (mimeType ?? "").lowercased()
        let mimeOK = mime.hasPrefix("video/") || mime.contains("mpegurl") || mime.isEmpty
        let likely = Self.isLikelyMediaURL(url)
        let mimeLooksVideo = mime.hasPrefix("video/") || mime.contains("mpegurl")
        guard likely || (mimeLooksVideo && mimeOK) else { return nil }

        let isHLS = url.pathExtension.lowercased() == "m3u8"
            || mime.contains("mpegurl")
            || url.absoluteString.lowercased().contains(".m3u8")
        let ext = url.pathExtension.lowercased()
        if ["m4s", "ts", "jpg", "jpeg", "png", "webp", "gif"].contains(ext) { return nil }
        if !isHLS, Self.isCMAFFragmentURL(url) {
            Self.log("probe.skipCMAF", ["url": url.absoluteString])
            return nil
        }

        let mediaID = Self.mediaID(from: url)
        let rank = Self.rank(
            url: url,
            mimeType: mimeType,
            isHLS: isHLS,
            preferredMediaID: preferredMediaID
        )
        let key = Self.dedupeKey(for: url)
        if let existing = candidates.firstIndex(where: { Self.dedupeKey(for: $0.url) == key }) {
            if rank >= candidates[existing].rank {
                let updated = PageMediaCandidate(
                    url: url,
                    mimeType: mimeType ?? candidates[existing].mimeType,
                    statusID: statusID ?? candidates[existing].statusID,
                    pageURL: pageURL ?? candidates[existing].pageURL,
                    isHLS: isHLS,
                    rank: rank,
                    discoveredAt: Date()
                )
                candidates[existing] = updated
                return updated
            }
            return candidates[existing]
        }

        let candidate = PageMediaCandidate(
            url: url,
            mimeType: mimeType,
            statusID: statusID,
            pageURL: pageURL,
            isHLS: isHLS,
            rank: rank,
            discoveredAt: Date()
        )
        candidates.append(candidate)
        if candidates.count > 24 {
            candidates.sort { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
                return lhs.discoveredAt > rhs.discoveredAt
            }
            candidates = Array(candidates.prefix(24))
        }
        Self.log("probe.candidate", [
            "hls": isHLS,
            "rank": candidate.rank,
            "mediaID": mediaID ?? "",
            "preferred": preferredMediaID ?? "",
            "mime": mimeType ?? "",
            "url": url.absoluteString,
            "total": candidates.count,
            "best": bestCandidate?.url.absoluteString ?? ""
        ])
        return candidate
    }

    func candidateForOffer(allowHLS: Bool = true, force: Bool = false) -> PageMediaCandidate? {
        guard isArmed else {
            Self.log("offer.skip", ["why": "notArmed", "candidates": candidates.count])
            return nil
        }
        guard let candidate = allowHLS ? bestCandidate : bestProgressiveCandidate else {
            Self.log("offer.skip", ["why": "noCandidate", "candidates": candidates.count, "allowHLS": allowHLS])
            return nil
        }
        if candidate.isHLS, !allowHLS { return nil }
        if isAlreadySavedOrDownloading(candidate) {
            markOffered(candidate)
            Self.log("offer.skip", [
                "why": "alreadySavedOrDownloading",
                "url": candidate.url.absoluteString,
                "statusID": candidate.statusID ?? ""
            ])
            return nil
        }
        let key = Self.dedupeKey(for: candidate.url)
        if !force, offeredKeys.contains(key) {
            Self.log("offer.skip", ["why": "alreadyOffered", "url": candidate.url.absoluteString])
            return nil
        }
        if !force, let lastOfferAt, Date().timeIntervalSince(lastOfferAt) < 2.5 {
            Self.log("offer.skip", ["why": "throttled"])
            return nil
        }
        return candidate
    }

    func markOffered(_ candidate: PageMediaCandidate) {
        offeredKeys.insert(Self.dedupeKey(for: candidate.url))
        lastOfferAt = Date()
        Self.log("probe.offer", [
            "hls": candidate.isHLS,
            "rank": candidate.rank,
            "file": candidate.suggestedFileName,
            "url": candidate.url.absoluteString
        ])
    }

    func markDownloadStarted(_ candidate: PageMediaCandidate) {
        markOffered(candidate)
        for key in identityKeys(for: candidate) {
            savedIdentityKeys.insert(key)
        }
    }

    func isAlreadySavedOrDownloading(_ candidate: PageMediaCandidate) -> Bool {
        if identityKeys(for: candidate).contains(where: { savedIdentityKeys.contains($0) }) {
            return true
        }
        return DownloadManager.shared.hasActiveOrCompletedOfflineVideo(matching: candidate)
    }

    private func identityKeys(for candidate: PageMediaCandidate) -> [String] {
        var keys: [String] = ["url:" + Self.dedupeKey(for: candidate.url)]
        if let mediaID = Self.mediaID(from: candidate.url), !mediaID.isEmpty {
            keys.append("media:" + mediaID)
        }
        let pageID = Self.videoID(fromPageURL: candidate.pageURL) ?? candidate.statusID
        if let pageID, !pageID.isEmpty {
            keys.append("page:" + pageID.lowercased())
        }
        return keys
    }

    private static func isHTTPURL(_ url: URL) -> Bool {
        let scheme = (url.scheme ?? "").lowercased()
        return scheme == "http" || scheme == "https"
    }

    static func urlDedupeKey(for url: URL) -> String {
        dedupeKey(for: url)
    }

    private static func dedupeKey(for url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.fragment = nil
        return (components?.string ?? url.absoluteString).lowercased()
    }

    /// True when the URL looks like progressive video or HLS (any host).
    static func isLikelyMediaURL(_ url: URL) -> Bool {
        if isJunkOfflineURL(url) { return false }
        let path = url.path.lowercased()
        let full = url.absoluteString.lowercased()
        let host = url.host?.lowercased() ?? ""
        let ext = url.pathExtension.lowercased()
        if ["mp4", "m3u8", "webm", "mov"].contains(ext) { return true }
        if full.contains(".mp4") || full.contains(".m3u8") || full.contains(".webm") { return true }
        if path.contains("/hls/") || full.contains("master.m3u8") || path.hasSuffix(".m3u8") { return true }
        // X/Twitter CDN: progressive + HLS masters often omit a clean path extension.
        if host.contains("twimg.com") || host.contains("video.twimg.com") {
            if path.contains("/ext_tw_video/")
                || path.contains("/amplify_video/")
                || path.contains("/tweet_video/")
                || path.contains("/pu/vid/")
                || path.contains("/pl/")
            {
                return true
            }
        }
        // Path tokens that usually mean a playable stream (not a site allowlist).
        if path.contains("/video/") || path.contains("/videos/") || path.contains("/media/")
            || path.contains("/stream/") || path.contains("/play/") {
            if full.contains(".mp4") || full.contains(".m3u8") || full.contains("mpegurl") {
                return true
            }
        }
        if ["m4s", "ts"].contains(ext) { return false }
        return false
    }

    private static func rank(
        url: URL,
        mimeType: String?,
        isHLS: Bool,
        preferredMediaID: String? = nil
    ) -> Int {
        var score = 0
        let path = url.path.lowercased()
        let full = url.absoluteString.lowercased()
        if isHLS {
            if path.contains("/pl/mp4a/") {
                score += 10
            } else if path.contains("/pl/avc1/") {
                score += 60
            } else if path.contains("/pl/") {
                score += 120
            } else if isHLSMasterURL(url) || full.hasSuffix("hls.m3u8") {
                score += 220
            } else if isHLSMediaPlaylistURL(url) {
                score += 90
            } else if path.contains("/hls/") {
                score += 150
            } else {
                score += 40
            }
            if path.contains("1080") || path.contains("1920") || full.contains("1080") { score += 30 }
            else if path.contains("720") || path.contains("1280") || full.contains("720") { score += 20 }
            else if full.contains("480") { score += 8 }
        } else {
            score += 100
            if full.contains("_high") || full.contains("/high/") { score += 35 }
            if full.contains("_low") || full.contains("/low/") || full.contains("240p") { score -= 20 }
            if path.contains("1080") || path.contains("1920") || full.contains("1080") { score += 30 }
            else if path.contains("720") || path.contains("1280") || full.contains("720") { score += 20 }
            if (mimeType ?? "").lowercased().contains("mp4") { score += 10 }
            if url.pathExtension.lowercased() == "mp4" { score += 25 }
            if isLikelyPreviewURL(url) { score -= 400 }
        }
        if let preferred = preferredMediaID, !preferred.isEmpty, mediaID(from: url) == preferred {
            score += 250
        }
        return score
    }

    // MARK: - JS

    static var userScript: WKUserScript {
        WKUserScript(source: scriptSource, injectionTime: .atDocumentEnd, forMainFrameOnly: false)
    }

    static var scriptSourceForEvaluation: String { scriptSource }

    private static let scriptSource = #"""
(function() {
  var scheme = (location.protocol || '').toLowerCase();
  if (scheme !== 'http:' && scheme !== 'https:') return;
  try {
    var __mh = (location.hostname || '').toLowerCase();
    if (__mh === 'facebook.com' || __mh.indexOf('.facebook.com') !== -1
        || __mh === 'fb.com' || __mh.indexOf('.fb.com') !== -1
        || __mh === 'fb.watch' || __mh.indexOf('messenger.com') !== -1) {
      return;
    }
  } catch (eMeta) {}
  if (window.__mmPageMediaInstalled) return;
  window.__mmPageMediaInstalled = true;

  function post(payload) {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mmPageMedia) {
        window.webkit.messageHandlers.mmPageMedia.postMessage(payload);
      }
    } catch (e) {}
  }

  function videoIDFromHref(href) {
    try {
      var s = String(href || '');
      var q = s.match(/[?&](?:v|id|vid|video_id|videoId|watch)=([a-zA-Z0-9_-]{3,})/i);
      if (q) return q[1];
      var patterns = [
        /\/status\/(\d+)/,
        /\/watch\/([a-zA-Z0-9_-]+)/,
        /\/embed\/([a-zA-Z0-9_-]+)/,
        /\/v\/([a-zA-Z0-9_-]+)/,
        /\/videos?\/([a-zA-Z0-9_-]+)/,
        /\/video-([a-zA-Z0-9]+)/,
        /\/video(\d{5,})/
      ];
      for (var i = 0; i < patterns.length; i++) {
        var m = s.match(patterns[i]);
        if (m) return m[1];
      }
    } catch (e) {}
    return null;
  }

  function isXPage() {
    var h = (location.hostname || '').toLowerCase();
    return h === 'x.com' || h.slice(-6) === '.x.com'
      || h === 'twitter.com' || h.slice(-12) === '.twitter.com';
  }

  function tweetRoot(video) {
    try {
      if (!video || !video.closest) return null;
      return video.closest('[data-testid="quoteTweet"]')
        || video.closest('[data-testid="tweet"]')
        || video.closest('article');
    } catch (e) { return null; }
  }

  function scopedTweetHTML(video) {
    var root = tweetRoot(video);
    if (!root) return '';
    try {
      var clone = root.cloneNode(true);
      var nested = clone.querySelectorAll('article, [data-testid="tweet"], [data-testid="quoteTweet"]');
      for (var i = 0; i < nested.length; i++) {
        if (nested[i] !== clone) nested[i].remove();
      }
      return String(clone.innerHTML || '');
    } catch (e) { return ''; }
  }

  function collectTwMediaIDs(text, into) {
    var re = /(?:ext_tw_video_thumb|amplify_video_thumb|tweet_video_thumb|ext_tw_video|amplify_video|tweet_video)\/(\d{8,})/g;
    var m;
    while ((m = re.exec(String(text || '')))) {
      if (!into.seen[m[1]]) {
        into.seen[m[1]] = 1;
        into.ids.push(m[1]);
      }
    }
  }

  function visibleMediaIDs(video) {
    var into = { seen: {}, ids: [] };
    if (!video) return into.ids;
    function addNode(node) {
      if (!node || node.nodeType !== 1) return;
      collectTwMediaIDs(node.getAttribute && (node.getAttribute('poster') || node.getAttribute('style') || ''), into);
      try { collectTwMediaIDs(window.getComputedStyle(node).backgroundImage, into); } catch (e) {}
    }
    addNode(video);
    var node = video.parentElement;
    for (var d = 0; d < 6 && node && node !== document.body && !into.ids.length; d++) {
      addNode(node);
      try {
        var imgs = node.querySelectorAll ? node.querySelectorAll('img') : [];
        var n = Math.min(imgs.length, 6);
        for (var i = 0; i < n && !into.ids.length; i++) {
          collectTwMediaIDs(imgs[i].currentSrc || imgs[i].src || '', into);
        }
      } catch (e2) {}
      node = node.parentElement;
    }
    if (!into.ids.length) collectTwMediaIDs(scopedTweetHTML(video), into);
    return into.ids;
  }

  function nearestStatusID(video) {
    try {
      var root = tweetRoot(video);
      if (root) {
        var links = root.querySelectorAll('a[href*="/status/"]');
        for (var i = 0; i < links.length; i++) {
          var link = links[i];
          var owner = link.closest && (link.closest('[data-testid="quoteTweet"]')
            || link.closest('[data-testid="tweet"]')
            || link.closest('article'));
          if (owner && owner !== root) continue;
          if (!link.querySelector('time')) continue;
          var fromTime = videoIDFromHref(link.href);
          if (fromTime) return fromTime;
        }
      }
    } catch (e) {}
    return videoIDFromHref(location.href);
  }

  function noteNavigationEpoch() {
    window.__mmMediaEpoch = (window.performance && performance.now) ? performance.now() : Date.now();
  }
  if (!window.__mmMediaEpochHooked) {
    window.__mmMediaEpochHooked = true;
    noteNavigationEpoch();
    try {
      var _push = history.pushState;
      var _replace = history.replaceState;
      history.pushState = function() {
        var result = _push.apply(this, arguments);
        noteNavigationEpoch();
        return result;
      };
      history.replaceState = function() {
        var result = _replace.apply(this, arguments);
        noteNavigationEpoch();
        return result;
      };
    } catch (eHist) {}
    window.addEventListener('popstate', noteNavigationEpoch);
  }

  function httpSrc(video) {
    try {
      var src = video.currentSrc || video.src || '';
      if (/^https?:/i.test(src)) return src;
      var sources = video.querySelectorAll && video.querySelectorAll('source[src]');
      if (sources) {
        for (var i = 0; i < sources.length; i++) {
          var s = sources[i].getAttribute('src') || '';
          if (/^https?:/i.test(s)) return s;
        }
      }
    } catch (e) {}
    return null;
  }

  function isMediaName(name) {
    var lower = String(name || '').toLowerCase();
    if (!lower || lower.indexOf('http') !== 0) return false;
    // Skip ads / trackers / player libs (capability junk, not site tables).
    if (lower.indexOf('doubleclick') !== -1 || lower.indexOf('googlesyndication') !== -1
        || lower.indexOf('/ads/') !== -1 || lower.indexOf('adnxs.') !== -1) return false;
    if (lower.indexOf('preview') !== -1 || lower.indexOf('trailer') !== -1) {
      if (lower.indexOf('.mp4') !== -1 || lower.indexOf('.webm') !== -1) return false;
    }
    if (lower.indexOf('.js') !== -1 || lower.indexOf('/www-static/') !== -1 || lower.indexOf('/lib/hls/') !== -1) return false;
    if (lower.indexOf('.mp4') !== -1 || lower.indexOf('.m3u8') !== -1
        || lower.indexOf('.webm') !== -1 || lower.indexOf('/hls/') !== -1
        || lower.indexOf('master.m3u8') !== -1) {
      return true;
    }
    // X/Twitter CDN paths (extension sometimes buried in query).
    if (lower.indexOf('twimg.com') !== -1) {
      if (lower.indexOf('/ext_tw_video/') !== -1 || lower.indexOf('/amplify_video/') !== -1
          || lower.indexOf('/tweet_video/') !== -1 || lower.indexOf('/pu/vid/') !== -1
          || lower.indexOf('/pl/') !== -1) {
        return true;
      }
    }
    return false;
  }

  function scrapeMediaHTML(html, push, limit) {
    if (!html) return;
    var re = /https?:\/\/[^"'\\\s<>]+(?:\.m3u8|\.mp4|\.webm)[^"'\\\s<>]*/gi;
    var m;
    while ((m = re.exec(html)) && limit() ) push(m[0]);
    var tw = /https?:\/\/[^"'\\\s<>]*twimg\.com\/[^"'\\\s<>]*(?:ext_tw_video|amplify_video|tweet_video)[^"'\\\s<>]*/gi;
    while ((m = tw.exec(html)) && limit()) push(m[0]);
    var keys = [
      /"videoUrl"\s*:\s*"(https?:[^"]+)"/gi,
      /"contentUrl"\s*:\s*"(https?:[^"]+)"/gi,
      /"hlsUrl"\s*:\s*"(https?:[^"]+)"/gi,
      /"playback_url"\s*:\s*"(https?:[^"]+)"/gi,
      /"playbackUrl"\s*:\s*"(https?:[^"]+)"/gi,
      /"src"\s*:\s*"(https?:[^"]+\.m3u8[^"]*)"/gi
    ];
    for (var k = 0; k < keys.length; k++) {
      var km;
      while ((km = keys[k].exec(html)) && limit()) push(km[1]);
    }
  }

  function collectResourceCandidates(video, mediaIDs) {
    var out = [];
    var seen = {};
    function belongs(u) {
      if (!mediaIDs || !mediaIDs.length) return !isXPage();
      for (var n = 0; n < mediaIDs.length; n++) {
        if (u.indexOf(mediaIDs[n]) !== -1) return true;
      }
      return false;
    }
    function push(u) {
      if (!u) return;
      u = String(u).replace(/\\u002F/g, '/').replace(/\\\//g, '/').replace(/&amp;/g, '&');
      if (!u || seen[u] || !isMediaName(u) || !belongs(u)) return;
      seen[u] = 1;
      out.push(u);
    }
    function underLimit() { return out.length < 20; }
    var html = scopedTweetHTML(video);
    if (html) {
      try { scrapeMediaHTML(html, push, underLimit); } catch (e2) {}
    }
    // Only streams requested after the latest in-page navigation, and only this video's asset.
    try {
      var entries = performance.getEntriesByType('resource') || [];
      var epoch = window.__mmMediaEpoch || 0;
      for (var i = entries.length - 1; i >= 0 && underLimit(); i--) {
        var entry = entries[i];
        if (epoch && entry.startTime < epoch - 200) break;
        push(entry.name);
      }
    } catch (e3) {}
    if (!tweetRoot(video) && out.length === 0 && !isXPage()) {
      try {
        scrapeMediaHTML(String(document.documentElement && document.documentElement.innerHTML || ''), push, underLimit);
      } catch (e4) {}
    }
    return out.slice(-20);
  }

  function visiblePlayingVideo() {
    var best = null;
    var bestArea = 0;
    try {
      var vids = document.querySelectorAll('video');
      for (var i = 0; i < vids.length; i++) {
        var v = vids[i];
        if (!v || v.paused || v.ended) continue;
        var r = v.getBoundingClientRect();
        var w = Math.max(0, Math.min(r.right, window.innerWidth) - Math.max(r.left, 0));
        var h = Math.max(0, Math.min(r.bottom, window.innerHeight) - Math.max(r.top, 0));
        var area = w * h;
        if (area > bestArea) { bestArea = area; best = v; }
      }
    } catch (e) {}
    return best;
  }

  function visibleVideo() {
    var playing = visiblePlayingVideo();
    if (playing) return playing;
    var best = null;
    var bestArea = 0;
    try {
      var vids = document.querySelectorAll('video');
      for (var i = 0; i < vids.length; i++) {
        var v = vids[i];
        if (!v) continue;
        var r = v.getBoundingClientRect();
        var w = Math.max(0, Math.min(r.right, window.innerWidth) - Math.max(r.left, 0));
        var h = Math.max(0, Math.min(r.bottom, window.innerHeight) - Math.max(r.top, 0));
        var area = w * h;
        if (area > bestArea) { bestArea = area; best = v; }
      }
    } catch (e) {}
    return bestArea > 800 ? best : null;
  }

  function firstVideo() {
    try {
      var vids = document.querySelectorAll('video');
      for (var i = 0; i < vids.length; i++) {
        if (vids[i]) return vids[i];
      }
    } catch (e) {}
    return null;
  }

  function report(eventName, video, extra) {
    var v = video || visibleVideo();
    if (!v) return;
    var mediaIDs = visibleMediaIDs(v);
    var resources = collectResourceCandidates(v, mediaIDs);
    var payload = {
      event: eventName || 'playing',
      pageURL: String(location.href || ''),
      statusID: nearestStatusID(v),
      mediaID: mediaIDs.length ? mediaIDs[0] : null,
      currentSrc: httpSrc(v),
      width: v.videoWidth || 0,
      height: v.videoHeight || 0,
      fullscreen: 0,
      resources: resources
    };
    if (extra) {
      for (var k in extra) {
        if (Object.prototype.hasOwnProperty.call(extra, k)) payload[k] = extra[k];
      }
    }
    post(payload);
  }

  window.__mmVisibleMedia = function() {
    var marked = null;
    try {
      var nodes = document.querySelectorAll('video[data-mm-viewport-pip="1"]');
      if (nodes && nodes.length) marked = nodes[0];
    } catch (eMark) {}
    var shown = marked || visiblePlayingVideo() || visibleVideo();
    if (!shown) return null;
    var ids = visibleMediaIDs(shown);
    return {
      mediaID: ids.length ? ids[0] : null,
      statusID: nearestStatusID(shown),
      pageURL: String(location.href || ''),
      currentSrc: httpSrc(shown),
      resources: collectResourceCandidates(shown, ids)
    };
  };

  function bindVideo(video) {
    if (!video || video.__mmPageMediaBound) return;
    video.__mmPageMediaBound = true;
    ['play', 'playing', 'loadeddata'].forEach(function(evt) {
      video.addEventListener(evt, function() {
        var shown = visiblePlayingVideo() || visibleVideo();
        if (shown && shown !== video) return;
        report('playing', video);
      }, true);
    });
  }

  function scan() {
    try {
      document.querySelectorAll('video').forEach(bindVideo);
    } catch (e) {}
  }

  scan();
  try {
    var mo = new MutationObserver(function() { scan(); });
    mo.observe(document.documentElement || document, { childList: true, subtree: true });
  } catch (e) {}

  document.addEventListener('click', function() {
    setTimeout(function() {
      scan();
      var shown = visibleVideo();
      if (shown) report('playing', shown);
    }, 300);
    setTimeout(function() {
      var shown = visibleVideo();
      if (shown) report('playing', shown);
    }, 1200);
  }, true);

  setTimeout(function() {
    var shown = visibleVideo();
    if (shown) report('resources', shown);
  }, 800);
  setTimeout(function() {
    var shown = visibleVideo();
    if (shown) report('resources', shown);
  }, 2500);

  setInterval(function() {
    try {
      var v = visiblePlayingVideo();
      if (v) report('playing', v);
    } catch (e) {}
  }, 1500);
})();
"""#
}
