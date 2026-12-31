#if os(iOS)
import Foundation

@MainActor
final class FilmDetailPresentationCache {
    struct Entry {
        let snapshot: FilmPlaybackSnapshot
        var resolvedHeroURL: URL?
        let storedAt: ContinuousClock.Instant
    }

    private struct Key: Hashable {
        let target: String
        let site: String
        let season: Int?
        let episode: Int?
    }

    private let clock = ContinuousClock()
    private let capacity = 24
    private let ttl = Duration.seconds(1800)
    private var entries: [Key: Entry] = [:]
    private var order: [Key] = []

    func lookup(for item: FilmItem) -> Entry? {
        let key = makeKey(item)
        guard let entry = entries[key] else { return nil }
        guard clock.now - entry.storedAt < ttl else {
            entries[key] = nil
            order.removeAll { $0 == key }
            return nil
        }
        order.removeAll { $0 == key }
        order.append(key)
        return entry
    }

    func store(snapshot: FilmPlaybackSnapshot, for item: FilmItem, resolvedHeroURL: URL?) {
        let key = makeKey(item)
        entries[key] = Entry(snapshot: snapshot, resolvedHeroURL: resolvedHeroURL, storedAt: clock.now)
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > capacity {
            entries[order.removeFirst()] = nil
        }
    }

    func updateResolvedHeroURL(_ url: URL?, for item: FilmItem) {
        let key = makeKey(item)
        guard let entry = entries[key] else { return }
        entries[key] = Entry(snapshot: entry.snapshot, resolvedHeroURL: url, storedAt: entry.storedAt)
    }

    func invalidate(for item: FilmItem) {
        let key = makeKey(item)
        entries[key] = nil
        order.removeAll { $0 == key }
    }

    func clear() { entries.removeAll(); order.removeAll() }

    private func makeKey(_ item: FilmItem) -> Key {
        let entry = item.entry
        let site = entry?.siteEntry.map { "\($0.sourceKey)|\($0.detailId.display)" } ?? ""
        return Key(target: entry?.targetId ?? "\(item.sourceID):\(item.id)", site: site,
                   season: entry?.season, episode: entry?.episode)
    }
}
#endif
