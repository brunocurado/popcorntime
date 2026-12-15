import Foundation

// The local library: where you stopped ("Continuar a ver"), what you have
// seen, favourites and the "Ver depois" list. One JSON file on this Mac;
// nothing leaves it. Field names match what the old web app kept, so its
// library is read as it is.

public enum WatchKind: String, Codable, Sendable {
    case movie, episode
}

public enum TitleKind: String, Codable, Sendable {
    case movie, series
}

public struct ProgressEntry: Codable, Hashable, Sendable, Identifiable {
    public var key: String
    public var kind: WatchKind
    public var imdb: String
    public var title: String
    public var poster: String?
    public var showTitle: String?
    public var season: Int?
    public var episode: Int?
    public var episodeTitle: String?
    /// what was playing: the fallback when today's sources can't be found
    public var magnet: String
    public var hint: FileHint?
    public var position: Double
    public var duration: Double
    /// milliseconds since 1970 (as the web app wrote it)
    public var updatedAt: Double

    public var id: String { key }

    public init(key: String, kind: WatchKind, imdb: String, title: String, poster: String? = nil,
                showTitle: String? = nil, season: Int? = nil, episode: Int? = nil, episodeTitle: String? = nil,
                magnet: String, hint: FileHint? = nil, position: Double, duration: Double, updatedAt: Double = 0) {
        self.key = key; self.kind = kind; self.imdb = imdb; self.title = title; self.poster = poster
        self.showTitle = showTitle; self.season = season; self.episode = episode; self.episodeTitle = episodeTitle
        self.magnet = magnet; self.hint = hint; self.position = position; self.duration = duration; self.updatedAt = updatedAt
    }
}

/// A film or a series kept in a list (favourites, "Ver depois").
public struct SavedTitle: Codable, Hashable, Sendable, Identifiable {
    public var kind: TitleKind
    public var imdb: String
    public var title: String
    public var poster: String?
    public var year: String?
    public var addedAt: Double

    public var id: String { imdb }

    public init(kind: TitleKind, imdb: String, title: String, poster: String? = nil, year: String? = nil, addedAt: Double = 0) {
        self.kind = kind; self.imdb = imdb; self.title = title; self.poster = poster; self.year = year; self.addedAt = addedAt
    }
}

public struct LibraryState: Codable, Equatable, Sendable {
    public var progress: [String: ProgressEntry] = [:]
    public var watchlist: [SavedTitle] = []
    public var favorites: [SavedTitle] = []
    /// marked by hand: `true` seen, `false` not seen (beats the automatic 92 %)
    public var watched: [String: Bool] = [:]

    /// Under this many seconds it isn't worth resuming.
    public static let resumeMinSeconds: Double = 60
    /// Past this share of the runtime a title counts as watched.
    public static let watchedRatio = 0.92

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        progress = try c.decodeIfPresent([String: ProgressEntry].self, forKey: .progress) ?? [:]
        watchlist = try c.decodeIfPresent([SavedTitle].self, forKey: .watchlist) ?? []
        favorites = try c.decodeIfPresent([SavedTitle].self, forKey: .favorites) ?? []
        watched = try c.decodeIfPresent([String: Bool].self, forKey: .watched) ?? [:]
    }

    public static func movieKey(_ imdb: String) -> String { "movie:\(imdb)" }
    public static func episodeKey(_ imdb: String, _ season: Int, _ episode: Int) -> String { "ep:\(imdb):\(season):\(episode)" }

    // MARK: seen / where to resume

    static func playedThrough(_ p: ProgressEntry?) -> Bool {
        guard let p else { return false }
        return p.duration > 0 && p.position >= p.duration * watchedRatio
    }

    /// Seen: marked by hand, or played past 92 %.
    public func isWatched(_ key: String) -> Bool {
        watched[key] ?? Self.playedThrough(progress[key])
    }

    /// Position worth resuming from, else 0.
    public func resumePosition(_ key: String) -> Double {
        guard let p = progress[key], !isWatched(key), p.position >= Self.resumeMinSeconds else { return 0 }
        return p.position
    }

    /// 0…1 of the title played (for the bar under a thumbnail).
    public func fraction(_ key: String) -> Double {
        guard let p = progress[key], p.duration > 0 else { return 0 }
        return min(1, max(0, p.position / p.duration))
    }

    public mutating func saveProgress(_ entry: ProgressEntry, now: Double) {
        guard entry.position.isFinite, entry.position >= 0 else { return }
        var e = entry
        e.updatedAt = now
        progress[e.key] = e
        // watching again past the mark clears a "not seen" set by hand
        if watched[e.key] == false, Self.playedThrough(e) { watched[e.key] = nil }
    }

    /// Mark seen / not seen by hand. "Not seen" also forgets where it stopped,
    /// so it starts from the beginning and leaves "Continuar a ver".
    public mutating func setWatched(_ key: String, _ seen: Bool) {
        if seen {
            watched[key] = true
        } else {
            progress[key] = nil
            watched[key] = false
        }
    }

    public mutating func setWatched(imdb: String, episodes: [EpisodeRef], _ seen: Bool) {
        for e in episodes { setWatched(Self.episodeKey(imdb, e.season, e.episode), seen) }
    }

    /// Take a title out of "Continuar a ver" without calling it seen.
    public mutating func forgetProgress(_ key: String) {
        progress[key] = nil
    }

    /// In-progress titles, newest first; one entry per show for episodes.
    public func continueWatching(_ kind: WatchKind? = nil) -> [ProgressEntry] {
        var seenShows = Set<String>()
        return progress.values
            .filter { kind == nil || $0.kind == kind }
            .filter { resumePosition($0.key) > 0 }
            .sorted { $0.updatedAt > $1.updatedAt }
            .filter { p in
                guard p.kind == .episode else { return true }
                return seenShows.insert(p.imdb).inserted
            }
            .prefix(20).map { $0 }
    }

    /// Most recently watched episode of a show (to reopen on its season).
    public func lastEpisode(_ imdb: String) -> ProgressEntry? {
        progress.values.filter { $0.kind == .episode && $0.imdb == imdb }.max { $0.updatedAt < $1.updatedAt }
    }

    /// First episode not seen yet, in airing order (specials skipped).
    public func nextUnwatched(_ imdb: String, in episodes: [Episode]) -> Episode? {
        episodes.first { $0.season > 0 && !isWatched(Self.episodeKey(imdb, $0.season, $0.episode)) }
    }

    // MARK: new episodes

    /// How long after the last episode watched a show still counts as followed.
    public static let followedForDays: Double = 120
    /// With nothing watched yet (a favourite just added), "new" means this recent.
    public static let newWithinDays: Double = 30

    /// Shows to look at for new episodes: favourites, "Ver depois", and the
    /// ones watched lately. Most recently touched first.
    public func followedShows(now: Double) -> [String] {
        var when: [String: Double] = [:]
        for t in favorites + watchlist where t.kind == .series { when[t.imdb] = max(when[t.imdb] ?? 0, t.addedAt) }
        let recent = now - Self.followedForDays * 86_400_000
        for p in progress.values where p.kind == .episode && p.updatedAt >= recent {
            when[p.imdb] = max(when[p.imdb] ?? 0, p.updatedAt)
        }
        return when.sorted { $0.value > $1.value }.map(\.key)
    }

    /// Episodes of a show that came out since it was last watched (or lately,
    /// when none was), not seen yet, in airing order. Catching up on an old
    /// show brings nothing here: its episodes are older than the last sitting.
    public func newEpisodes(imdb: String, episodes: [Episode], now: Double) -> [Episode] {
        let last = lastEpisode(imdb)
        let since = last?.updatedAt ?? (now - Self.newWithinDays * 86_400_000)
        return episodes.filter { ep in
            guard ep.season > 0, let out = EpisodeDate.ms(ep.released), out <= now, out > since else { return false }
            if let s = last?.season, let e = last?.episode, (ep.season, ep.episode) <= (s, e) { return false }
            return !isWatched(Self.episodeKey(imdb, ep.season, ep.episode))
        }
        .sorted { ($0.season, $0.episode) < ($1.season, $1.episode) }
    }

    // MARK: lists

    public func inWatchlist(_ imdb: String) -> Bool { watchlist.contains { $0.imdb == imdb } }
    public func isFavorite(_ imdb: String) -> Bool { favorites.contains { $0.imdb == imdb } }

    static func toggle(_ list: inout [SavedTitle], _ item: SavedTitle, now: Double) {
        if list.contains(where: { $0.imdb == item.imdb }) {
            list.removeAll { $0.imdb == item.imdb }
        } else {
            var i = item
            i.addedAt = now
            list.insert(i, at: 0)
        }
    }

    public mutating func toggleWatchlist(_ item: SavedTitle, now: Double) { Self.toggle(&watchlist, item, now: now) }
    public mutating func toggleFavorite(_ item: SavedTitle, now: Double) { Self.toggle(&favorites, item, now: now) }

    public var isEmpty: Bool { progress.isEmpty && watchlist.isEmpty && favorites.isEmpty && watched.isEmpty }
}

public enum EpisodeDate {
    /// "2026-12-14T02:00:00.000Z" → milliseconds since 1970 (nil when empty or unreadable).
    public static func ms(_ iso: String) -> Double? {
        guard !iso.isEmpty else { return nil }
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let d = precise.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return nil }
        return d.timeIntervalSince1970 * 1000
    }
}

public enum Clock {
    /// 754 → "12:34", 3725 → "1:02:05"
    public static func format(_ seconds: Double) -> String {
        let s = Int(max(0, seconds.isFinite ? seconds : 0))
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    public static func nowMs() -> Double { Date().timeIntervalSince1970 * 1000 }
}

/// Reads and writes the library file (atomic, so a crash never leaves half a file).
public enum LibraryFile {
    public static func load(_ url: URL) -> LibraryState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LibraryState.self, from: data)
    }

    public static func save(_ state: LibraryState, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(state).write(to: url, options: .atomic)
    }
}
