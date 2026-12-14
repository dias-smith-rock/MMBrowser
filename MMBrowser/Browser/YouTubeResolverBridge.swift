import Foundation
import WebKit

/// Runs the bundled `resolution.js` inside `bridge-ios.html`.
/// The script asks native code to perform HTTP, then returns deciphered formats.
@MainActor
final class YouTubeResolverBridge: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = YouTubeResolverBridge()

    private var webView: WKWebView?
    private var isReady = false
    private var isPreparing = false
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []
    private var pendingResults: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var bridgeLocked = false
    private var bridgeWaiters: [CheckedContinuation<Void, Never>] = []
    private let invokeTimeoutSeconds: TimeInterval = 35

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    func playback(videoId: String) async throws -> YouTubeStreamResolver.Playback {
        await acquireBridge()
        defer { releaseBridge() }
        try await ensureReady()
        let envelope = try await invoke(videoId: videoId)
        return try map(envelope: envelope, fallbackVideoId: videoId)
    }

    // MARK: - Bridge page

    private func ensureReady() async throws {
        if isReady { return }
        if !isPreparing {
            isPreparing = true
            Task { @MainActor in
                do {
                    try self.loadBridge()
                } catch {
                    self.fail(error.localizedDescription)
                }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                if !self.isReady {
                    self.fail("resolver page timed out")
                }
            }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if isReady {
                cont.resume()
            } else {
                readyWaiters.append(cont)
            }
        }
    }

    private func loadBridge() throws {
        guard let page = Bundle.main.url(forResource: "bridge-ios", withExtension: "html"),
              Bundle.main.url(forResource: "resolution", withExtension: "js") != nil
        else {
            throw YouTubeStreamResolver.ResolveError.noPlayableURL
        }
        let config = WKWebViewConfiguration()
        let preferences = WKWebpagePreferences()
        preferences.allowsContentJavaScript = true
        config.defaultWebpagePreferences = preferences
        config.userContentController.add(self, name: "AndroidBridge")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        webView = view
        view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
    }

    private func markReady() {
        isReady = true
        isPreparing = false
        let waiters = readyWaiters
        readyWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func fail(_ message: String) {
        isPreparing = false
        isReady = false
        let error = YouTubeStreamResolver.ResolveError.unplayable(message)
        let waiters = readyWaiters
        readyWaiters.removeAll()
        waiters.forEach { $0.resume(throwing: error) }
        for (_, cont) in pendingResults {
            cont.resume(throwing: error)
        }
        pendingResults.removeAll()
        PipProbe.log("ytNative.resolve.bridge", ["ok": false, "reason": message])
    }

    private func invoke(videoId: String) async throws -> [String: Any] {
        let uid = UUID().uuidString
        let envelope: [String: Any] = [
            "uid": uid,
            "event": 0,
            "source": 0,
            "data": ["url": "https://www.youtube.com/watch?v=\(videoId)"],
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: envelope)
        guard let payload = String(data: payloadData, encoding: .utf8) else {
            throw YouTubeStreamResolver.ResolveError.noPlayableURL
        }
        PipProbe.log("ytNative.resolve.bridge", ["video": videoId, "phase": "start"])
        do {
            return try await withThrowingTaskGroup(of: [String: Any].self) { group in
                group.addTask { @MainActor in
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: Any], Error>) in
                            self.pendingResults[uid] = cont
                            let quoted = Self.jsonQuoted(payload)
                            let script =
                                "(function(){try{var bridge=window.resolver||window.extractor;" +
                                "if(!bridge||typeof bridge.postMessageToJSBridge!=='function'){throw new Error('resolver not installed');}" +
                                "bridge.postMessageToJSBridge(\(quoted));}" +
                                "catch(e){var native=window.AndroidBridge;" +
                                "var report=native&&(native.onResolverError||native.onExtractorError);" +
                                "if(report){report(String(e));}}})()"
                            self.webView?.evaluateJavaScript(script, completionHandler: nil)
                        }
                    } onCancel: {
                        Task { @MainActor in
                            if let cont = self.pendingResults.removeValue(forKey: uid) {
                                cont.resume(throwing: CancellationError())
                            }
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(self.invokeTimeoutSeconds * 1_000_000_000))
                    throw YouTubeStreamResolver.ResolveError.network
                }
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
        } catch {
            if let cont = pendingResults.removeValue(forKey: uid) {
                cont.resume(throwing: error)
            }
            throw error
        }
    }

    // MARK: - Messages

    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        Task { @MainActor in
            guard let body = message.body as? [String: Any],
                  let method = body["method"] as? String
            else { return }
            switch method {
            case "onResolverReady", "onExtractorReady":
                self.markReady()
            case "onResolverError", "onExtractorError":
                self.fail(body["message"] as? String ?? "resolver error")
            case "requestWithCallback":
                await self.handleHTTP(body)
            case "sendMessageToNative":
                self.handleResult(body["message"] as? String ?? "")
            case "queryUserInfo":
                await self.finishCallback(body["callbackId"] as? String ?? "", body: "{}", success: true)
            case "queryFIRRemoteConfigThen":
                await self.finishCallback(body["callbackId"] as? String ?? "", body: "", success: true)
            default:
                break
            }
        }
    }

    private func handleResult(_ messageJSON: String) {
        guard let data = messageJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let uid = object["uid"] as? String,
              let cont = pendingResults.removeValue(forKey: uid)
        else { return }
        cont.resume(returning: object)
    }

    private func handleHTTP(_ body: [String: Any]) async {
        let callbackId = body["callbackId"] as? String ?? ""
        let urlString = body["url"] as? String ?? ""
        let method = (body["httpMethod"] as? String) ?? "GET"
        let headers = Self.parseHeaders(body["headers"] as? String ?? "{}")
        let payload = body["body"] as? String ?? ""
        guard let url = URL(string: urlString) else {
            await finishCallback(callbackId, body: "", success: false, errCode: -1, errMsg: "Invalid URL")
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 25
        for (key, value) in headers {
            if key.caseInsensitiveCompare("Accept-Encoding") == .orderedSame { continue }
            request.setValue(value, forHTTPHeaderField: key)
        }
        if method.uppercased() == "POST", !payload.isEmpty {
            request.httpBody = Data(payload.utf8)
        }
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            let text = String(data: data, encoding: .utf8) ?? ""
            let ok = (200..<300).contains(status)
            await finishCallback(
                callbackId,
                body: text,
                success: ok,
                errCode: status,
                errMsg: ok ? "" : "HTTP \(status)"
            )
        } catch {
            await finishCallback(callbackId, body: "", success: false, errCode: -1, errMsg: error.localizedDescription)
        }
    }

    private func finishCallback(
        _ callbackId: String,
        body: String,
        success: Bool,
        errCode: Int = 0,
        errMsg: String = ""
    ) async {
        guard let webView, !callbackId.isEmpty else { return }
        let stored = await deposit(callbackId: callbackId, body: body)
        let ok = success && stored
        let script =
            "window.AndroidBridge_invokeCallback(" +
            "\(Self.jsonQuoted(callbackId)),\(ok ? "true" : "false"),null," +
            "\(ok ? errCode : -1),\(Self.jsonQuoted(ok ? errMsg : "Failed to deliver response")));"
        do {
            _ = try await webView.evaluateJavaScript(script)
        } catch {
            _ = try? await webView.evaluateJavaScript(
                "window.AndroidBridge_invokeCallback(\(Self.jsonQuoted(callbackId)),false,null,-1,\(Self.jsonQuoted(error.localizedDescription)));"
            )
        }
    }

    private func deposit(callbackId: String, body: String) async -> Bool {
        guard let webView else { return false }
        let idLit = Self.jsonQuoted(callbackId)
        do {
            _ = try await webView.evaluateJavaScript("window.__requestResults[\(idLit)]='';")
            let chunkSize = 60_000
            var start = body.startIndex
            while start < body.endIndex {
                let end = body.index(start, offsetBy: chunkSize, limitedBy: body.endIndex) ?? body.endIndex
                let chunk = String(body[start..<end])
                _ = try await webView.evaluateJavaScript(
                    "window.__requestResults[\(idLit)]+=\(Self.jsonQuoted(chunk));"
                )
                start = end
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - Result

    private func map(
        envelope: [String: Any],
        fallbackVideoId: String
    ) throws -> YouTubeStreamResolver.Playback {
        guard let data = envelope["data"] as? [String: Any] else {
            throw YouTubeStreamResolver.ResolveError.noPlayableURL
        }
        let topError = (data["errorMsg"] as? String)?.nilIfEmpty
        if (data["success"] as? Bool) == false {
            throw YouTubeStreamResolver.ResolveError.unplayable(topError ?? "extract failed")
        }
        guard let payload = data["data"] as? [String: Any] else {
            throw YouTubeStreamResolver.ResolveError.unplayable(topError ?? "extract failed")
        }
        guard let music = payload["music"] as? [String: Any] else {
            let message = (payload["errorMsg"] as? String)?.nilIfEmpty ?? topError ?? "extract failed"
            throw YouTubeStreamResolver.ResolveError.unplayable(message)
        }
        let raw = music["formats"] as? [[String: Any]] ?? []
        var formats: [YouTubeStreamResolver.StreamFormat] = []
        var hls: URL?
        for item in raw {
            guard let urlString = (item["url"] as? String)?.nilIfEmpty,
                  let url = URL(string: urlString)
            else { continue }
            if urlString.lowercased().contains(".m3u8") {
                if hls == nil { hls = url }
                continue
            }
            let mime = (item["type"] as? String) ?? (item["mimeType"] as? String) ?? ""
            let itag = intValue(item["itag"]) ?? 0
            var flags = streamFlags(mime: mime, item: item)
            if [18, 22, 37].contains(itag) {
                flags = (true, true)
            }
            formats.append(
                YouTubeStreamResolver.StreamFormat(
                    itag: itag,
                    url: url,
                    mimeType: mime,
                    width: intValue(item["width"]) ?? 0,
                    height: intValue(item["height"]) ?? 0,
                    hasAudio: flags.audio,
                    hasVideo: flags.video
                )
            )
        }
        guard !formats.isEmpty || hls != nil else {
            throw YouTubeStreamResolver.ResolveError.noPlayableURL
        }
        let videoId = (music["videoId"] as? String)?.nilIfEmpty ?? fallbackVideoId
        let title = (music["title"] as? String)?.nilIfEmpty ?? videoId
        PipProbe.log(
            "ytNative.resolve.bridge",
            ["video": videoId, "ok": true, "formats": formats.count, "hls": hls != nil]
        )
        return YouTubeStreamResolver.Playback(
            videoId: videoId,
            title: title,
            formats: formats,
            hlsManifestURL: hls
        )
    }

    private func streamFlags(mime: String, item: [String: Any]) -> (audio: Bool, video: Bool) {
        let acodec = (item["acodec"] as? String) ?? ""
        let vcodec = (item["vcodec"] as? String) ?? ""
        let names = codecNames(mime) + [acodec, vcodec]
        func matches(_ prefixes: [String]) -> Bool {
            names.contains { name in
                let head = name.split(separator: ".").first.map(String.init)?.lowercased() ?? ""
                return prefixes.contains { head.hasPrefix($0) }
            }
        }
        let audio = matches(["mp4a", "opus", "vorbis", "mp3", "aac", "ac-3", "ec-3", "eac3"])
            || mime.contains("audio/")
        let video = matches(["avc", "vp9", "vp8", "hev", "h264", "h263", "av01", "mp4v", "theora"])
            || mime.contains("video/")
        return (audio, video)
    }

    private func codecNames(_ mime: String) -> [String] {
        guard let range = mime.range(of: "codecs=\"") else { return [] }
        let rest = mime[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return [] }
        return String(rest[..<end])
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private func intValue(_ any: Any?) -> Int? {
        switch any {
        case let value as Int: return value
        case let number as NSNumber: return number.intValue
        case let text as String: return Int(text)
        default: return nil
        }
    }

    // MARK: - Lock

    private func acquireBridge() async {
        if !bridgeLocked {
            bridgeLocked = true
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            bridgeWaiters.append(cont)
        }
    }

    private func releaseBridge() {
        if bridgeWaiters.isEmpty {
            bridgeLocked = false
        } else {
            bridgeWaiters.removeFirst().resume()
        }
    }

    private static func parseHeaders(_ json: String) -> [String: String] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        var headers: [String: String] = [:]
        for (key, value) in object {
            headers[key] = "\(value)"
        }
        return headers
    }

    private static func jsonQuoted(_ string: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [string]),
              let wrapped = String(data: data, encoding: .utf8),
              wrapped.count >= 2
        else { return "\"\"" }
        return String(wrapped.dropFirst().dropLast())
    }

    nonisolated func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        Task { @MainActor in
            if !self.isReady {
                self.fail(error.localizedDescription)
            }
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            self.webView = nil
            self.fail("resolver page stopped")
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
