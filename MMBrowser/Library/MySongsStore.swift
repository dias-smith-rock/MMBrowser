import Foundation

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

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        save()
    }

    func clear(containerID: UUID) {
        let resolved = ContainerScope.resolveContainerID(containerID)
        items.removeAll { $0.containerID == resolved }
        save()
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
    }
}
