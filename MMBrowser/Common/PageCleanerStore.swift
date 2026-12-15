import Foundation
import UIKit

enum PageCleanerAction: String, Codable, Equatable {
    case hide
    case editText
}

struct PageCleanerRule: Codable, Equatable {
    let id: UUID
    var host: String
    /// `nil` = domain-wide; otherwise exact URL (fragment stripped).
    var urlString: String?
    var selector: String
    var label: String
    var createdAt: Date
    /// JPEG filename under `PageCleanerStore.previewsDirectory`, if captured.
    var previewFileName: String?
    /// Default `.hide` for rules saved before edit-text support.
    var action: PageCleanerAction
    /// Replacement string when `action == .editText`.
    var replacementText: String?
    /// `nil` keeps the rule until the user removes it.
    var expiresAt: Date?

    var isURLScoped: Bool { urlString != nil }

    /// Remaining lifetime for the rules list. `nil` when the rule does not expire.
    func remainingLifetimeText(now: Date = Date()) -> String? {
        guard let expiresAt else { return nil }
        let seconds = expiresAt.timeIntervalSince(now)
        if seconds <= 0 { return "Expired" }
        let hours = max(1, Int(ceil(seconds / 3600)))
        if hours < 24 {
            return hours == 1 ? "1 hour left" : "\(hours) hours left"
        }
        let days = max(1, Int(ceil(Double(hours) / 24.0)))
        return days == 1 ? "1 day left" : "\(days) days left"
    }

    var previewImage: UIImage? {
        guard let previewFileName else { return nil }
        let url = PageCleanerStore.previewsDirectory.appendingPathComponent(previewFileName)
        return UIImage(contentsOfFile: url.path)
    }

    enum CodingKeys: String, CodingKey {
        case id, host, urlString, selector, label, createdAt, previewFileName, action, replacementText, expiresAt
    }

    init(
        id: UUID = UUID(),
        host: String,
        urlString: String?,
        selector: String,
        label: String,
        createdAt: Date = Date(),
        previewFileName: String? = nil,
        action: PageCleanerAction = .hide,
        replacementText: String? = nil,
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.host = host
        self.urlString = urlString
        self.selector = selector
        self.label = label
        self.createdAt = createdAt
        self.previewFileName = previewFileName
        self.action = action
        self.replacementText = replacementText
        self.expiresAt = expiresAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        host = try c.decode(String.self, forKey: .host)
        urlString = try c.decodeIfPresent(String.self, forKey: .urlString)
        selector = try c.decode(String.self, forKey: .selector)
        label = try c.decode(String.self, forKey: .label)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        previewFileName = try c.decodeIfPresent(String.self, forKey: .previewFileName)
        action = try c.decodeIfPresent(PageCleanerAction.self, forKey: .action) ?? .hide
        replacementText = try c.decodeIfPresent(String.self, forKey: .replacementText)
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(host, forKey: .host)
        try c.encodeIfPresent(urlString, forKey: .urlString)
        try c.encode(selector, forKey: .selector)
        try c.encode(label, forKey: .label)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(previewFileName, forKey: .previewFileName)
        try c.encode(action, forKey: .action)
        try c.encodeIfPresent(replacementText, forKey: .replacementText)
        try c.encodeIfPresent(expiresAt, forKey: .expiresAt)
    }
}

enum WebEditorLifetime {
    static let presetHours = [1, 6, 12, 24, 72, 168]

    static func chipTitle(hours: Int?) -> String {
        guard let hours, hours > 0 else { return "Always" }
        if hours == 1 { return "1h" }
        if hours == 72 { return "3d" }
        if hours == 168 { return "7d" }
        if hours % 24 == 0 { return "\(hours / 24)d" }
        return "\(hours)h"
    }

    /// Phrase used in save toasts, such as "24 hours" or "3 days".
    static func phrase(hours: Int?) -> String? {
        guard let hours, hours > 0 else { return nil }
        if hours == 1 { return "1 hour" }
        if hours % 24 == 0 {
            let days = hours / 24
            return days == 1 ? "1 day" : "\(days) days"
        }
        return "\(hours) hours"
    }

    static func expiryDate(hours: Int?, from now: Date = Date()) -> Date? {
        guard let hours, hours > 0 else { return nil }
        return now.addingTimeInterval(TimeInterval(hours) * 3600)
    }
}

final class PageCleanerStore {
    static let shared = PageCleanerStore()

    private let key = "mmbrowser.pagecleaner.rules"
    private let defaults = UserDefaults.standard
    private(set) var items: [PageCleanerRule] = []
    private var expiryTimer: Timer?

    static var previewsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("PageCleanerPreviews", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private init() {
        load()
        purgeExpired()
        scheduleExpiryTimer()
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.purgeExpired()
        }
    }

    static func canonicalURLString(_ url: URL) -> String {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.fragment = nil
        return comps?.string ?? url.absoluteString
    }

    func rules(matching url: URL) -> [PageCleanerRule] {
        purgeExpired()
        guard let host = url.host?.lowercased() else { return [] }
        let canon = Self.canonicalURLString(url)
        return items.filter { rule in
            guard rule.host.lowercased() == host else { return false }
            if let scoped = rule.urlString {
                return scoped == canon
            }
            return true
        }
    }

    /// Groups rules by host, hosts sorted A→Z, rules newest first.
    func groupedByHost() -> [(host: String, rules: [PageCleanerRule])] {
        purgeExpired()
        let map = Dictionary(grouping: items, by: { $0.host.lowercased() })
        return map.keys.sorted().map { host in
            let rules = (map[host] ?? []).sorted { $0.createdAt > $1.createdAt }
            return (host: host, rules: rules)
        }
    }

    @discardableResult
    func add(
        host: String,
        urlString: String?,
        selector: String,
        label: String,
        action: PageCleanerAction = .hide,
        replacementText: String? = nil,
        previewImage: UIImage? = nil,
        lifetimeHours: Int? = nil
    ) -> PageCleanerRule? {
        let normalizedHost = host.lowercased()
        let trimmedSelector = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedHost.isEmpty, !trimmedSelector.isEmpty else { return nil }
        let expiresAt = WebEditorLifetime.expiryDate(hours: lifetimeHours)

        if let index = items.firstIndex(where: {
            $0.host.lowercased() == normalizedHost
                && $0.urlString == urlString
                && $0.selector == trimmedSelector
                && $0.action == action
        }) {
            // Same element again: refresh the text and restart the lifetime.
            if action == .editText {
                items[index].replacementText = replacementText
                items[index].label = label.isEmpty ? trimmedSelector : label
            }
            items[index].createdAt = Date()
            items[index].expiresAt = expiresAt
            let updated = items.remove(at: index)
            items.insert(updated, at: 0)
            save()
            return items[0]
        }

        let id = UUID()
        let previewFileName = Self.savePreview(previewImage, id: id)
        let rule = PageCleanerRule(
            id: id,
            host: normalizedHost,
            urlString: urlString,
            selector: trimmedSelector,
            label: label.isEmpty ? trimmedSelector : label,
            createdAt: Date(),
            previewFileName: previewFileName,
            action: action,
            replacementText: replacementText,
            expiresAt: expiresAt
        )
        items.insert(rule, at: 0)
        save()
        return rule
    }

    func remove(id: UUID) {
        remove(ids: [id])
    }

    func remove(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let removed = items.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        removed.forEach { Self.deletePreview($0.previewFileName) }
        items.removeAll { ids.contains($0.id) }
        save()
    }

    func removeAll(host: String) {
        let normalized = host.lowercased()
        let removed = items.filter { $0.host.lowercased() == normalized }
        guard !removed.isEmpty else { return }
        removed.forEach { Self.deletePreview($0.previewFileName) }
        items.removeAll { $0.host.lowercased() == normalized }
        save()
    }

    /// Removes every rule that currently applies to `url` (page-scoped + domain-wide).
    @discardableResult
    func removeRules(matching url: URL) -> Int {
        let victims = rules(matching: url)
        guard !victims.isEmpty else { return 0 }
        let ids = Set(victims.map(\.id))
        victims.forEach { Self.deletePreview($0.previewFileName) }
        items.removeAll { ids.contains($0.id) }
        save()
        return victims.count
    }

    /// Drops saved rules for `url` whose selector is in `selectors`.
    /// Used when a stored hide rule now matches the page shell.
    @discardableResult
    func remove(matching url: URL, selectors: Set<String>) -> Int {
        let wanted = Set(selectors.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return 0 }
        let victims = rules(matching: url).filter { wanted.contains($0.selector) }
        guard !victims.isEmpty else { return 0 }
        let ids = Set(victims.map(\.id))
        victims.forEach { Self.deletePreview($0.previewFileName) }
        items.removeAll { ids.contains($0.id) }
        save()
        return victims.count
    }

    func removeAll() {
        guard !items.isEmpty else { return }
        items.forEach { Self.deletePreview($0.previewFileName) }
        items.removeAll()
        save()
    }

    /// Drops rules whose chosen lifetime has ended.
    private func purgeExpired() {
        let now = Date()
        let expired = items.filter { rule in
            guard let expiresAt = rule.expiresAt else { return false }
            return expiresAt <= now
        }
        guard !expired.isEmpty else { return }
        let ids = Set(expired.map(\.id))
        expired.forEach { Self.deletePreview($0.previewFileName) }
        items.removeAll { ids.contains($0.id) }
        save()
    }

    /// Arms a one-shot timer for the soonest expiry so the rule is deleted on time.
    private func scheduleExpiryTimer() {
        let arm = { [weak self] in
            guard let self else { return }
            self.expiryTimer?.invalidate()
            self.expiryTimer = nil
            guard let next = self.items.compactMap(\.expiresAt).min() else { return }
            let delay = max(next.timeIntervalSinceNow, 0.3)
            let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
                self?.purgeExpired()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.expiryTimer = timer
        }
        if Thread.isMainThread {
            arm()
        } else {
            DispatchQueue.main.async(execute: arm)
        }
    }

    private func load() {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([PageCleanerRule].self, from: data) else { return }
        items = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: key)
        }
        scheduleExpiryTimer()
        NotificationCenter.default.post(name: .pageCleanerRulesChanged, object: nil)
    }

    @discardableResult
    static func savePreview(_ image: UIImage?, id: UUID) -> String? {
        guard let image,
              let data = image.jpegData(compressionQuality: 0.72) else { return nil }
        let name = id.uuidString + ".jpg"
        let url = previewsDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            return name
        } catch {
            return nil
        }
    }

    static func deletePreview(_ fileName: String?) {
        guard let fileName, !fileName.isEmpty else { return }
        let url = previewsDirectory.appendingPathComponent(fileName)
        try? FileManager.default.removeItem(at: url)
    }
}

enum PageCleanerPreviewBuilder {
    /// Full viewport snapshot with the cleaned element highlighted (no crop).
    static func makePreview(snapshot: UIImage, normalizedRect: CGRect) -> UIImage? {
        let imageSize = snapshot.size
        guard imageSize.width > 1, imageSize.height > 1 else { return nil }

        var norm = normalizedRect
        if norm.width <= 0 || norm.height <= 0 {
            norm = CGRect(x: 0.35, y: 0.35, width: 0.3, height: 0.12)
        }
        norm.origin.x = min(max(norm.origin.x, 0), 1)
        norm.origin.y = min(max(norm.origin.y, 0), 1)
        norm.size.width = min(max(norm.size.width, 0.02), 1 - norm.origin.x)
        norm.size.height = min(max(norm.size.height, 0.02), 1 - norm.origin.y)

        let element = CGRect(
            x: norm.origin.x * imageSize.width,
            y: norm.origin.y * imageSize.height,
            width: norm.size.width * imageSize.width,
            height: norm.size.height * imageSize.height
        )
        let mark = element.insetBy(dx: -2, dy: -2)
            .intersection(CGRect(origin: .zero, size: imageSize))

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = snapshot.scale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: imageSize, format: format)
        return renderer.image { ctx in
            let cg = ctx.cgContext
            snapshot.draw(at: .zero)

            guard !mark.isNull, mark.width > 0, mark.height > 0 else { return }

            cg.setFillColor(UIColor.systemRed.withAlphaComponent(0.28).cgColor)
            cg.fill(mark)

            cg.setStrokeColor(UIColor.systemRed.cgColor)
            cg.setLineWidth(3)
            cg.stroke(mark)

            let tick: CGFloat = 10
            cg.setLineWidth(3.5)
            cg.setLineCap(.round)
            let corners: [(CGPoint, CGPoint, CGPoint)] = [
                (CGPoint(x: mark.minX, y: mark.minY + tick), CGPoint(x: mark.minX, y: mark.minY), CGPoint(x: mark.minX + tick, y: mark.minY)),
                (CGPoint(x: mark.maxX - tick, y: mark.minY), CGPoint(x: mark.maxX, y: mark.minY), CGPoint(x: mark.maxX, y: mark.minY + tick)),
                (CGPoint(x: mark.minX, y: mark.maxY - tick), CGPoint(x: mark.minX, y: mark.maxY), CGPoint(x: mark.minX + tick, y: mark.maxY)),
                (CGPoint(x: mark.maxX - tick, y: mark.maxY), CGPoint(x: mark.maxX, y: mark.maxY), CGPoint(x: mark.maxX, y: mark.maxY - tick))
            ]
            for (a, b, c) in corners {
                cg.move(to: a)
                cg.addLine(to: b)
                cg.addLine(to: c)
            }
            cg.strokePath()

            let badge = "Hidden"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: UIColor.white
            ]
            let textSize = (badge as NSString).size(withAttributes: attrs)
            let badgeRect = CGRect(
                x: max(4, mark.minX),
                y: max(4, mark.minY - textSize.height - 8),
                width: textSize.width + 10,
                height: textSize.height + 6
            )
            let badgePath = UIBezierPath(roundedRect: badgeRect, cornerRadius: 4)
            UIColor.systemRed.setFill()
            badgePath.fill()
            (badge as NSString).draw(
                in: CGRect(
                    x: badgeRect.minX + 5,
                    y: badgeRect.minY + 3,
                    width: textSize.width,
                    height: textSize.height
                ),
                withAttributes: attrs
            )
        }
    }

    static func normalizedRect(from body: [String: Any]) -> CGRect? {
        guard let rect = body["rect"] as? [String: Any] else { return nil }
        func num(_ key: String) -> CGFloat? {
            if let v = rect[key] as? CGFloat { return v }
            if let v = rect[key] as? Double { return CGFloat(v) }
            if let v = rect[key] as? NSNumber { return CGFloat(truncating: v) }
            return nil
        }
        guard let x = num("x"), let y = num("y"), let w = num("w"), let h = num("h") else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

extension Notification.Name {
    static let pageCleanerRulesChanged = Notification.Name("mmbrowser.pagecleaner.changed")
}
