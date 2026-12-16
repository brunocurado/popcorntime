import Foundation

// "Play automático": rank every torrent known for a title and pick the one
// most likely to start fast and play well. Ported from the former web app's pick.ts
// with the same numbers, so the choices don't change with the new interface.

public struct Candidate: Hashable, Sendable {
    public var hash: String
    public var title: String
    public var quality: String
    public var seeds: Int
    /// human size, e.g. "1.85 GB"
    public var size: String
    public var source: String
    public var fileIdx: Int?
    public var fileName: String?
    /// people still downloading (they share too); from the live check
    public var leechers: Int?
    /// seeds/leechers were just asked from the trackers
    public var live: Bool

    public init(hash: String, title: String, quality: String, seeds: Int, size: String, source: String,
                fileIdx: Int? = nil, fileName: String? = nil, leechers: Int? = nil, live: Bool = false) {
        self.hash = hash; self.title = title; self.quality = quality; self.seeds = seeds; self.size = size
        self.source = source; self.fileIdx = fileIdx; self.fileName = fileName; self.leechers = leechers; self.live = live
    }

    public init(_ t: ExtraTorrent) {
        self.init(hash: t.hash, title: t.title, quality: t.quality, seeds: t.seeds, size: t.size,
                  source: t.source, fileIdx: t.fileIdx, fileName: t.fileName)
    }

    /// A YTS torrent of `movie` (YTS lists no release name: build one).
    public init(yts t: YtsTorrent, movieTitle: String) {
        self.init(hash: t.hash, title: "\(movieTitle) \(t.quality) \(t.type) x264", quality: t.quality,
                  seeds: t.seeds, size: t.size, source: "YTS")
    }
}

public struct EpisodeRef: Hashable, Sendable {
    public var season: Int
    public var episode: Int
    public init(season: Int, episode: Int) { self.season = season; self.episode = episode }
    public var tag: String { Pick.episodeTag(season, episode) }
}

/// One playable torrent: the chosen one or a reserve for a slow start.
public struct PlaySource: Hashable, Sendable {
    public var magnet: String
    public var hint: FileHint?
    /// what the player shows, e.g. "1080p · 376 seeds agora · 1.6 GB · Torrentio"
    public var label: String
    public init(magnet: String, hint: FileHint? = nil, label: String = "") {
        self.magnet = magnet; self.hint = hint; self.label = label
    }
}

/// Languages of India's film industries, as the catalogue codes them
/// (ISO 639-1): Hindi, Tamil, Telugu, Malayalam, Kannada, Bengali, Marathi,
/// Punjabi, Gujarati, Odia, Assamese, Bhojpuri.
public enum IndianCinema {
    public static let languages: Set<String> = ["hi", "ta", "te", "ml", "kn", "bn", "mr", "pa", "gu", "or", "as", "bh"]

    public static func includes(_ movie: YtsMovie) -> Bool {
        guard let code = movie.language?.lowercased() else { return false }
        return languages.contains(code)
    }
}

public enum Pick {
    /// Same cap the stream engine enforces per file.
    public static let cacheCapBytes: Double = 8 * 1024 * 1024 * 1024
    /// Comfortable sizes: an episode around 1 GB, a film ~2.5 GB.
    public static let episodeTargetBytes: Double = 1.1 * 1024 * 1024 * 1024
    public static let movieTargetBytes: Double = 2.5 * 1024 * 1024 * 1024
    /// How many top candidates get a live check (one tracker packet covers 70).
    public static let liveCheck = 15
    /// Never hold Play longer than this for the live check.
    public static let liveCheckSeconds: Double = 3
    /// Spare sources the player can switch to when the first one is slow.
    public static let reserves = 2
    /// Under this many seeds a source is a gamble. When none of the sources
    /// that would be played (the best and its reserves) reaches it, the sites
    /// are asked once more, patiently, before settling.
    public static let thinSeeds = 10

    public static func isThin(_ ranked: [Candidate]) -> Bool {
        ranked.prefix(1 + reserves).allSatisfy { $0.seeds < thinSeeds }
    }

    /// Two answers as one list, each torrent once (the first answer's entry stays).
    public static func merged(_ first: [Candidate], _ more: [Candidate]) -> [Candidate] {
        var seen = Set(first.map { $0.hash.lowercased() })
        return first + more.filter { seen.insert($0.hash.lowercased()).inserted }
    }

    static func matches(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    public static func parseSize(_ size: String) -> Double? {
        let s = size.trimmingCharacters(in: .whitespaces)
        guard let re = try? NSRegularExpression(pattern: #"^([\d.,]+)\s*([KMGT]?i?B)$"#, options: .caseInsensitive),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let nr = Range(m.range(at: 1), in: s), let ur = Range(m.range(at: 2), in: s),
              let n = Double(s[nr].replacingOccurrences(of: ",", with: "."))
        else { return nil }
        let unit = s[ur].uppercased().replacingOccurrences(of: "I", with: "")
        let mult: Double
        switch unit {
        case "B": mult = 1
        case "KB": mult = 1024
        case "MB": mult = 1024 * 1024
        case "GB": mult = 1024 * 1024 * 1024
        case "TB": mult = 1024 * 1024 * 1024 * 1024
        default: return nil
        }
        return n * mult
    }

    static let lowQuality = #"\b(cam|camrip|hdcam|hd-?ts|ts|telesync|tc|telecine|scr|screener|dvdscr|workprint)\b"#

    static func qualityScore(_ c: Candidate) -> Double? {
        let q = "\(c.quality) \(c.title)".lowercased()
        if matches(#"\b3d\b"#, q) { return nil }
        if matches(#"2160p|\b4k\b|\buhd\b"#, q) { return 1.6 }
        if q.contains("1080p") { return 3 }
        if q.contains("720p") { return 2.2 }
        if matches(#"480p|\bsd\b"#, q) { return 1 }
        return 1.5
    }

    /// A torrent holding several seasons ("Complete Series", "S01-S04",
    /// "Season 1 to 4", "Stagione 01-04", "Сезон: 1-4").
    static let severalSeasons = #"complete\s+series|\bs\d{1,2}\s*[-–]\s*s?\d{1,2}\b|seasons?\s*\d{1,2}\s*(to|[-–])\s*\d{1,2}|stagion[ei]\s*\d{1,2}\s*[-–]\s*\d{1,2}|сезон[ыа]?:?\s*\d{1,2}\s*[-–]\s*\d{1,2}|\bintegrale?\b"#

    /// What being a pack costs an episode's source. A torrent's pieces are
    /// sized for the whole torrent, and the player needs whole pieces at both
    /// ends of the file before the first frame. Measured on 15-Dec-2026: a
    /// complete-series pack had 32 MB pieces (64 MB before the picture, 70 s);
    /// a season pack 8 MB; single-episode torrents have 1-2 MB.
    public static let seasonPackPenalty = 1.0
    public static let seriesPackPenalty = 3.0

    /// The 40 hex characters that name a torrent, from its magnet link.
    public static func infoHash(_ magnet: String) -> String? {
        guard let r = magnet.range(of: #"btih:[0-9a-fA-F]{40}"#, options: .regularExpression) else { return nil }
        return String(magnet[r].dropFirst(5)).lowercased()
    }

    /// The sources of the next episode, in the order to fetch it ahead: the
    /// best one that is not the torrent now playing goes first (a season pack
    /// holds the next episode too, and the engine fetches one file per
    /// torrent). Nil when the torrent playing is all there is.
    public static func aheadOrder(_ sources: [PlaySource], playing: String) -> [PlaySource]? {
        let now = playing.lowercased()
        guard let first = sources.first(where: { infoHash($0.magnet) != now }) else { return nil }
        return [first] + sources.filter { $0 != first }
    }

    public static func episodeTag(_ season: Int, _ episode: Int) -> String {
        String(format: "S%02dE%02d", season, episode)
    }

    /// Score a torrent; `nil` when it must never be auto-picked.
    public static func score(_ c: Candidate, episode: EpisodeRef? = nil) -> Double? {
        if c.seeds < 1 { return nil }
        let text = "\(c.title) \(c.fileName ?? "")"
        if matches(lowQuality, text) || matches(#"\bremux\b"#, text) { return nil }
        let bytes = parseSize(c.size)
        if let bytes, bytes > cacheCapBytes { return nil }
        guard let q = qualityScore(c) else { return nil }

        var score = q * 2 + log2(Double(c.seeds) + 1) * 1.2
        // leechers share what they have: more of them, faster start
        if let l = c.leechers, l > 0 { score += log2(Double(l) + 1) * 0.4 }
        if c.seeds < 3 { score -= 2 }
        if matches(#"x264|h\.?264|\bavc\b"#, text) { score += 0.6 }
        if matches(#"x265|hevc|h\.?265"#, text) { score += 0.3 }
        // Dolby Vision without an HDR10 base shows purple/green on normal screens
        if matches(#"\bdv\b|dolby.?vision"#, text), !matches("hdr", text) { score -= 1.5 }
        // YTS: small files, and its API caps seeds at 100
        if c.source == "YTS" { score += 2 }
        if let bytes {
            // smaller wins: every extra "target" of size costs a lot
            let ratio = bytes / (episode != nil ? episodeTargetBytes : movieTargetBytes)
            score += ratio <= 1 ? 0.8 : -(ratio - 1) * 4
        } else {
            score -= 0.5
        }
        if let episode {
            let own = text.uppercased().replacingOccurrences(of: #"\s+"#, with: ".", options: .regularExpression)
            if own.contains(episode.tag) { score += 0.5 }
            else if c.fileName == nil, c.fileIdx == nil { return nil } // pack without a file hint
            let torrent = c.title.uppercased().replacingOccurrences(of: #"\s+"#, with: ".", options: .regularExpression)
            if !torrent.contains(episode.tag) {
                score -= matches(severalSeasons, c.title) ? seriesPackPenalty : seasonPackPenalty
            }
        }
        return score
    }

    public static func rank(_ list: [Candidate], episode: EpisodeRef? = nil) -> [Candidate] {
        list.enumerated()
            .compactMap { i, c in score(c, episode: episode).map { (i, c, $0) } }
            .sorted { a, b in a.2 != b.2 ? a.2 > b.2 : a.0 < b.0 } // stable
            .map(\.1)
    }

    public static func best(_ list: [Candidate], episode: EpisodeRef? = nil) -> Candidate? {
        rank(list, episode: episode).first
    }

    /// Replace published seed counts with what the trackers say right now.
    public static func withHealth(_ list: [Candidate], _ health: [TorrentHealth]) -> [Candidate] {
        let by = Dictionary(health.filter { $0.trackers > 0 }.map { ($0.hash.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        return list.map { c in
            guard let h = by[c.hash.lowercased()] else { return c }
            var c = c
            c.seeds = h.seeds; c.leechers = h.leechers; c.live = true
            return c
        }
    }

    /// Best first, using live tracker numbers for the top candidates. If the
    /// check fails or is slow, falls back to the published counts.
    public static func rankLive(_ list: [Candidate], episode: EpisodeRef? = nil,
                                timeout: Double = liveCheckSeconds,
                                check: @escaping @Sendable ([String]) async throws -> [TorrentHealth]) async -> [Candidate] {
        let ranked = rank(list, episode: episode)
        let top = Array(ranked.prefix(liveCheck))
        if top.isEmpty { return ranked }
        let hashes = top.map(\.hash)
        let health: [TorrentHealth] = await withTaskGroup(of: [TorrentHealth]?.self) { group in
            group.addTask { try? await check(hashes) }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? []
        }
        if health.isEmpty { return ranked }
        return rank(withHealth(top, health), episode: episode) + ranked.dropFirst(liveCheck)
    }

    public static func label(_ c: Candidate) -> String {
        let seeds = "\(c.seeds) seeds\(c.live ? " agora" : "")"
        return [c.quality.isEmpty ? "?" : c.quality, seeds, c.size.isEmpty ? "?" : c.size, c.source].joined(separator: " · ")
    }

    /// Magnets for the best candidate and its reserves (best first).
    public static func playSources(_ ranked: [Candidate], episode: EpisodeRef? = nil,
                                   magnet: (String, String) async throws -> String) async -> [PlaySource] {
        var out: [PlaySource] = []
        for c in ranked.prefix(1 + reserves) {
            guard let m = try? await magnet(c.hash, c.title) else { continue } // no magnet: skipped
            out.append(PlaySource(
                magnet: m,
                hint: FileHint(fileIdx: c.fileIdx, fileName: c.fileName, season: episode?.season, episode: episode?.episode),
                label: label(c)))
        }
        return out
    }
}
