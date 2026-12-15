import Foundation

struct PlaybackHistoryItem: Codable, Equatable {
    let id: UUID
    var containerID: UUID
    var title: String
    var urlString: String
    var videoId: String?
    var artist: String?
    var date: Date

    var url: URL? { URL(string: urlString) }

    var subtitle: String {
        let artist = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !artist.isEmpty { return artist }
        return url?.host ?? urlString
    }
}

/// Videos and songs started in the built-in player, newest first, scoped per Space.
final class PlaybackHistoryStore {
    static let shared = PlaybackHistoryStore()

    private let key = "mmbrowser.playbackHistory.items.v1"
    private let defaults = UserDefaults.standard
    private(set) var items: [PlaybackHistoryItem] = []
    private let perContainerLimit = 300

    private init() {
        load()
    }

    func items(containerID: UUID) -> [PlaybackHistoryItem] {
        items.filter { $0.containerID == containerID }
    }

    /// Days newest first. Items inside a day stay newest first.
    func sectionsByDay(containerID: UUID, calendar: Calendar = .current) -> [(day: Date, items: [PlaybackHistoryItem])] {
        var buckets: [Date: [PlaybackHistoryItem]] = [:]
        for item in items(containerID: containerID) {
            let day = calendar.startOfDay(for: item.date)
            buckets[day, default: []].append(item)
        }
        return buckets.keys.sorted(by: >).map { day in
            (day, buckets[day] ?? [])
        }
    }

    /// Replaying the same video moves that row to the top and refreshes its title.
    func record(
        containerID: UUID,
        title: String,
        url: URL,
        videoId: String?,
        artist: String?
    ) {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else { return }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedTitle.count > 1 else { return }
        let resolved = ContainerScope.resolveContainerID(containerID)
        let trimmedId = videoId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let identity = trimmedId.count >= 6 ? trimmedId : url.absoluteString
        let trimmedArtist = artist?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if let index = items.firstIndex(where: { item in
            guard item.containerID == resolved else { return false }
            if let existing = item.videoId, existing.count >= 6, existing == identity { return true }
            return item.urlString == url.absoluteString
        }) {
            var existing = items.remove(at: index)
            existing.date = Date()
            existing.title = trimmedTitle
            existing.urlString = url.absoluteString
            if trimmedId.count >= 6 { existing.videoId = trimmedId }
            if !trimmedArtist.isEmpty { existing.artist = trimmedArtist }
            items.insert(existing, at: 0)
        } else {
            items.insert(
                PlaybackHistoryItem(
                    id: UUID(),
                    containerID: resolved,
                    title: trimmedTitle,
                    urlString: url.absoluteString,
                    videoId: trimmedId.count >= 6 ? trimmedId : nil,
                    artist: trimmedArtist.isEmpty ? nil : trimmedArtist,
                    date: Date()
                ),
                at: 0
            )
        }
        trim(containerID: resolved)
        save()
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        save()
    }

    func clear() {
        items = []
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
              let saved = try? JSONDecoder().decode([PlaybackHistoryItem].self, from: data)
        else { return }
        items = saved
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: key)
    }
}
