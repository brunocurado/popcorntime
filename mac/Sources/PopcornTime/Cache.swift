import Foundation
import Observation
import PopcornCore

/// One line per thing the app decided (a source left, a film opened, a
/// subtitle shifted), in `~/Library/Logs/<app>/app.<date>.log`, beside the
/// engine's own log: what really happened on an evening can be read back.
/// Never a magnet or a full info-hash: the first 8 characters name a torrent.
enum AppLog {
    private static let queue = DispatchQueue(label: "popcorntime.applog", qos: .utility)
    nonisolated(unsafe) private static var pruned = false

    static func short(_ id: String?) -> String { String((id ?? "").prefix(8)) }

    static func write(_ what: String, _ fields: KeyValuePairs<String, Any> = [:]) {
        let now = Date()
        let rest = fields.map { "\($0.key)=\(text($0.value))" }.joined(separator: " ")
        let dir = AppPaths.logs
        queue.async {
            let day = DateFormatter()
            day.dateFormat = "yyyy-MM-dd"
            let clock = DateFormatter()
            clock.dateFormat = "HH:mm:ss.SSS"
            let line = "\(clock.string(from: now)) \(what)\(rest.isEmpty ? "" : " " + rest)\n"
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("app.\(day.string(from: now)).log")
            if let h = try? FileHandle(forWritingTo: file) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: file)
            }
            if !pruned {
                pruned = true
                let mine = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                    .filter { $0.hasPrefix("app.") && $0.hasSuffix(".log") }.sorted()
                for old in mine.dropLast(14) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(old)) }
            }
        }
    }

    private static func text(_ v: Any) -> String {
        switch v {
        case let d as Double: return d == d.rounded() && abs(d) < 1e12 ? String(Int(d)) : String(format: "%.2f", d)
        case let s as String: return s.contains(" ") ? "\"\(s)\"" : s
        default: return "\(v)"
        }
    }
}

/// The next episode, being fetched while the current one plays.
struct AheadTitle {
    /// library key of the episode
    var key: String
    /// its torrent
    var id: String
    var request: PlayRequest
}

/// What stays on disk between sessions: the films the engine kept, the app's
/// record of which title each belongs to, and the rules for letting go.
@MainActor @Observable
final class CacheStore {
    private(set) var index: CacheIndex
    /// the engine's view of the disk (nil: not asked yet)
    private(set) var kept: [KeptFile]?
    /// torrents that must not be deleted now (playing, fetched ahead)
    @ObservationIgnored var inUse: () -> Set<String> = { [] }

    private let url: URL
    private let engine: EngineClient
    private let library: LibraryStore
    private let writer = DispatchQueue(label: "popcorntime.cache", qos: .utility)
    @ObservationIgnored private var tidying = false
    @ObservationIgnored private var again = false

    init(url: URL, engine: EngineClient, library: LibraryStore) {
        self.url = url
        self.engine = engine
        self.library = library
        index = CacheFile.load(url)
    }

    /// Films are kept at all (a limit of 0 means the old way: gone on close).
    var keeps: Bool { index.limitGB > 0 }
    var limitGB: Double { index.limitGB }
    var usedBytes: Double { (kept ?? []).reduce(0) { $0 + $1.onDisk } }
    var count: Int { (kept ?? []).count }

    private func save() {
        let (snapshot, url) = (index, url)
        writer.async { try? CacheFile.save(snapshot, to: url) }
    }

    /// For the app's last moments.
    func flush() { writer.sync {} }

    func setLimit(_ gb: Double) {
        let v = max(0, gb.rounded())
        guard v != index.limitGB else { return }
        index.limitGB = v
        save()
        AppLog.write("cache-limit", ["gb": v])
        tidySoon()
    }

    /// A torrent was opened for a title: remember how to open it again.
    func record(_ r: PlayRequest, source: PlaySource, id: String) {
        guard !id.isEmpty else { return }
        index.touch(CacheEntry(key: r.key, id: id, magnet: source.magnet, hint: source.hint, label: source.label,
                               title: r.subtitle.isEmpty ? r.title : "\(r.title) · \(r.subtitle)", used: Clock.nowMs()))
        save()
    }

    /// The kept torrent to open for a title, newest first, when its files are there.
    func best(for key: String) -> CacheEntry? {
        guard keeps, let kept else { return nil }
        let there = Set(kept.filter { $0.onDisk > 0 }.map(\.id))
        return index.entries(for: key).first { there.contains($0.id) }
    }

    func tidySoon() {
        Task { await self.tidy() }
    }

    /// Ask the engine what is on disk and delete what the rules say.
    func tidy() async {
        if tidying { again = true; return }
        tidying = true
        defer { tidying = false }
        repeat {
            again = false
            guard let listed = try? await engine.cacheList() else { return }
            let protected = inUse()
            let lib = library.state
            let ids = CachePolicy.toDelete(kept: listed, index: index, watched: { lib.isWatched($0) },
                                           protected: protected, now: Clock.nowMs())
            if !ids.isEmpty {
                let freed = listed.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.onDisk }
                await engine.cacheRemove(ids)
                AppLog.write("cache-tidy", ["deleted": ids.count, "mb": (freed / 1_048_576).rounded(), "ids": ids.map(AppLog.short).joined(separator: ",")])
            }
            let now = (try? await engine.cacheList()) ?? listed.filter { !ids.contains($0.id) }
            kept = now
            // forget records of files that are gone (deleted here or by hand)
            let there = Set(now.map(\.id)).union(protected)
            let gone = Set(index.entries.map(\.id)).subtracting(there)
            if !gone.isEmpty {
                index.drop(ids: gone)
                save()
            }
        } while again
    }

    /// The button: everything kept goes, except what is playing right now.
    func clear() async {
        let before = usedBytes
        await engine.cacheClear()
        let now = (try? await engine.cacheList()) ?? []
        kept = now
        let there = Set(now.map(\.id))
        index.drop(ids: Set(index.entries.map(\.id)).subtracting(there))
        save()
        SubtitleShelf.clear()
        AppLog.write("cache-clear", ["mb": ((before - usedBytes) / 1_048_576).rounded(), "left": now.count])
    }
}

/// The subtitle chosen for a title, with the shift measured for it, kept with
/// the film: coming back to an episode shows it at once, with no search, no
/// download and no five minutes of listening to line it up again.
struct KeptSubtitle: Codable, Equatable {
    /// track id ("" = none was wanted)
    var id: String
    var lang: String
    var label: String
    var url: String
    var vtt: String?
    /// shift measured against the film's own speech…
    var auto: Double
    /// …on this torrent (another release runs seconds apart)
    var torrent: String
    /// the viewer's own nudge
    var manual: Double
}

enum SubtitleShelf {
    static var dir: URL { AppPaths.support.appendingPathComponent("legendas") }

    private static func file(_ key: String) -> URL {
        dir.appendingPathComponent(key.replacingOccurrences(of: ":", with: "_").replacingOccurrences(of: "/", with: "_") + ".json")
    }

    static func load(_ key: String) -> KeptSubtitle? {
        guard let data = try? Data(contentsOf: file(key)) else { return nil }
        return try? JSONDecoder().decode(KeptSubtitle.self, from: data)
    }

    static func save(_ s: KeptSubtitle, for key: String) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(s) { try? data.write(to: file(key), options: .atomic) }
    }

    static func remove(_ key: String) {
        try? FileManager.default.removeItem(at: file(key))
    }

    static func clear() {
        try? FileManager.default.removeItem(at: dir)
    }
}
