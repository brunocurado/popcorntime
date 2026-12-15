import Foundation

/// A torrent's files on disk, as the engine reports them.
public struct KeptFile: Decodable, Hashable, Sendable {
    /// the torrent's info-hash
    public var id: String
    public var name: String
    public var size: Double
    /// bytes really taken on disk
    public var onDisk: Double
    /// a torrent of the running session is using it
    public var active: Bool

    public init(id: String, name: String = "", size: Double = 0, onDisk: Double, active: Bool = false) {
        self.id = id; self.name = name; self.size = size; self.onDisk = onDisk; self.active = active
    }
}

/// What a kept torrent is: which title it belongs to and how to open it again.
public struct CacheEntry: Codable, Hashable, Sendable {
    /// library key: `movie:tt…` or `ep:tt…:s:e`
    public var key: String
    /// the torrent's info-hash
    public var id: String
    public var magnet: String
    public var hint: FileHint?
    /// the source, as the player names it
    public var label: String
    /// what Settings shows
    public var title: String
    /// last time it was played or fetched (ms since 1970)
    public var used: Double

    public init(key: String, id: String, magnet: String, hint: FileHint? = nil, label: String = "", title: String = "", used: Double) {
        self.key = key; self.id = id; self.magnet = magnet; self.hint = hint; self.label = label; self.title = title; self.used = used
    }
}

/// The app's own record of what is kept and why, beside the engine's files.
public struct CacheIndex: Codable, Equatable, Sendable {
    /// newest first
    public var entries: [CacheEntry] = []
    /// how much disk the kept films may take, in GB (0: keep nothing)
    public var limitGB: Double = CacheIndex.defaultLimitGB

    public static let defaultLimitGB: Double = 10
    /// Sources remembered per title: the one in use and the one before it
    /// (a source that dried up may come back).
    public static let perTitle = 2

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = (try? c.decode([CacheEntry].self, forKey: .entries)) ?? []
        limitGB = (try? c.decode(Double.self, forKey: .limitGB)) ?? Self.defaultLimitGB
    }

    public var limitBytes: Double { limitGB * 1_073_741_824 }

    /// Newest first.
    public func entries(for key: String) -> [CacheEntry] {
        entries.filter { $0.key == key }
    }

    /// Remember (or refresh) a torrent played for a title.
    public mutating func touch(_ e: CacheEntry) {
        entries.removeAll { $0.key == e.key && $0.id == e.id }
        entries.insert(e, at: 0)
        var seen: [String: Int] = [:]
        entries.removeAll { entry in
            seen[entry.key, default: 0] += 1
            return seen[entry.key]! > Self.perTitle
        }
    }

    public mutating func drop(ids: Set<String>) {
        entries.removeAll { ids.contains($0.id) }
    }
}

public enum CachePolicy {
    /// Untouched for this long: it goes, seen or not.
    public static let maxAgeDays: Double = 30

    /// Which kept torrents to delete now, in order.
    /// - what is in use (`protected`, or active in the engine) always stays
    /// - a torrent the app has no record of goes (an abandoned source)
    /// - a torrent whose every title is seen goes
    /// - a torrent untouched for `maxAgeDays` goes
    /// - then, above the limit, the least recently used go first
    public static func toDelete(kept: [KeptFile], index: CacheIndex, watched: (String) -> Bool,
                                protected: Set<String>, now: Double) -> [String] {
        var out: [String] = []
        var staying: [(file: KeptFile, used: Double)] = []
        let maxAge = maxAgeDays * 86_400_000
        for file in kept {
            if protected.contains(file.id) || file.active { continue }
            let mine = index.entries.filter { $0.id == file.id }
            let used = mine.map(\.used).max() ?? 0
            if index.limitGB <= 0 || mine.isEmpty || mine.allSatisfy({ watched($0.key) }) || now - used > maxAge {
                out.append(file.id)
            } else {
                staying.append((file, used))
            }
        }
        // what is in use counts towards the limit, though it cannot go
        var total = kept.filter { !out.contains($0.id) }.reduce(0) { $0 + $1.onDisk }
        for (file, _) in staying.sorted(by: { $0.used < $1.used }) where total > index.limitBytes {
            out.append(file.id)
            total -= file.onDisk
        }
        return out
    }
}

public enum CacheFile {
    public static func load(_ url: URL) -> CacheIndex {
        guard let data = try? Data(contentsOf: url), let index = try? JSONDecoder().decode(CacheIndex.self, from: data) else { return CacheIndex() }
        return index
    }

    public static func save(_ index: CacheIndex, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(index).write(to: url, options: .atomic)
    }
}
