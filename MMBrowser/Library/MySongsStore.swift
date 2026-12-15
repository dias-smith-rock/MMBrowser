import UIKit

struct MySongItem: Codable, Equatable {
    let id: UUID
    var containerID: UUID
    var title: String
    var urlString: String
    var videoId: String
    var artist: String?
    var thumbnailURLString: String?
    var date: Date

    var url: URL? { URL(string: urlString) }
    var thumbnailURL: URL? {
        guard let thumbnailURLString else { return nil }
        return URL(string: thumbnailURLString)
    }

    var subtitle: String {
        let artist = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !artist.isEmpty { return artist }
        return url?.host ?? urlString
    }
}

/// Songs saved from the built-in playlist, newest first, scoped per Space.
final class MySongsStore {
    static let shared = MySongsStore()

    private let key = "mmbrowser.mySongs.items.v1"
    private let defaults = UserDefaults.standard
    private(set) var items: [MySongItem] = []
    private let perContainerLimit = 300

    private init() {
        load()
    }

    func items(containerID: UUID) -> [MySongItem] {
        let resolved = ContainerScope.resolveContainerID(containerID)
        return items.filter { $0.containerID == resolved }
    }

    /// Adds the My songs warning when this Space still has saved songs.
    func appendingDeletionNotice(_ message: String, containerID: UUID) -> String {
        let count = items(containerID: containerID).count
        guard count > 0 else { return message }
        let noun = count == 1 ? "song" : "songs"
        return message + " \(count) \(noun) in My songs will also be deleted."
    }

    func contains(containerID: UUID, videoId: String) -> Bool {
        let resolved = ContainerScope.resolveContainerID(containerID)
        let identity = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard identity.count >= 6 else { return false }
        return items.contains { $0.containerID == resolved && $0.videoId == identity }
    }

    /// Returns whether the song is saved after the tap.
    @discardableResult
    func toggle(
        containerID: UUID,
        title: String,
        url: URL,
        videoId: String,
        artist: String?,
        thumbnailURL: URL?
    ) -> Bool {
        let resolved = ContainerScope.resolveContainerID(containerID)
        let identity = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard identity.count >= 6 else { return false }
        if let index = items.firstIndex(where: { $0.containerID == resolved && $0.videoId == identity }) {
            items.remove(at: index)
            save()
            return false
        }
        guard PremiumStore.canSaveToMySongsSync else { return false }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        items.insert(
            MySongItem(
                id: UUID(),
                containerID: resolved,
                title: trimmedTitle.count > 1 ? trimmedTitle : identity,
                urlString: url.absoluteString,
                videoId: identity,
                artist: trimmedArtist.isEmpty ? nil : trimmedArtist,
                thumbnailURLString: thumbnailURL?.absoluteString,
                date: Date()
            ),
            at: 0
        )
        trim(containerID: resolved)
        save()
        return true
    }

    func update(id: UUID, title: String, artist: String, coverImage: UIImage?) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        var item = items[index]
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.count > 1 {
            item.title = trimmedTitle
        }
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        item.artist = trimmedArtist.isEmpty ? nil : trimmedArtist
        if let coverImage, let data = Self.jpegData(from: coverImage) {
            let file = Self.coverFileURL(for: item.id)
            try? FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if let previous = item.thumbnailURL, previous.isFileURL {
                try? FileManager.default.removeItem(at: previous)
            }
            try? data.write(to: file, options: .atomic)
            item.thumbnailURLString = file.absoluteString
        }
        items[index] = item
        save()
    }

    func moveToFront(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: index)
        items.insert(item, at: 0)
        save()
    }

    func moveToBack(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: index)
        items.append(item)
        save()
    }

    func remove(id: UUID) {
        if let item = items.first(where: { $0.id == id }) {
            removeCoverFile(for: item)
        }
        items.removeAll { $0.id == id }
        save()
    }

    func clear(containerID: UUID) {
        let resolved = ContainerScope.resolveContainerID(containerID)
        items.filter { $0.containerID == resolved }.forEach(removeCoverFile)
        items.removeAll { $0.containerID == resolved }
        save()
    }

    private func removeCoverFile(for item: MySongItem) {
        guard let url = item.thumbnailURL, url.isFileURL else { return }
        guard url.lastPathComponent.contains(item.id.uuidString) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func coverFileURL(for id: UUID) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MySongCovers", isDirectory: true)
        return base.appendingPathComponent("\(id.uuidString)-\(Int(Date().timeIntervalSince1970)).jpg")
    }

    private static func jpegData(from image: UIImage) -> Data? {
        let maxSide: CGFloat = 720
        let size = image.size
        guard size.width > 1, size.height > 1 else { return nil }
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        let renderer = UIGraphicsImageRenderer(size: target)
        let scaled = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return scaled.jpegData(compressionQuality: 0.85)
    }

    private func trim(containerID: UUID) {
        var count = 0
        items = items.filter { item in
            guard item.containerID == containerID else { return true }
            count += 1
            return count <= perContainerLimit
        }
    }

    private func load() {
        guard let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode([MySongItem].self, from: data)
        else { return }
        items = saved
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: key)
        NotificationCenter.default.post(name: .mySongsDidChange, object: nil)
    }
}

extension Notification.Name {
    static let mySongsDidChange = Notification.Name("mmbrowser.mySongsDidChange")
}
