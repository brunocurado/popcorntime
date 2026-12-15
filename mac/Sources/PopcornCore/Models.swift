import Foundation

// What the engine answers (crates/popcorntime-engine). Keys arrive in
// snake_case and are decoded with `.convertFromSnakeCase`.

public struct YtsEnvelope<T: Decodable & Sendable>: Decodable, Sendable {
    public let status: String
    public let statusMessage: String?
    public let data: T
}

public struct YtsMovieListData: Decodable, Sendable {
    public let movieCount: Int
    public let pageNumber: Int
    public let movies: [YtsMovie]
}

public struct YtsMovieDetailsData: Decodable, Sendable {
    public let movie: YtsMovie
}

public struct YtsTorrent: Decodable, Hashable, Sendable {
    public var hash: String
    public var quality: String
    public var type: String
    public var videoCodec: String
    public var seeds: Int
    public var peers: Int
    public var size: String
    public var sizeBytes: Double

    public init(hash: String, quality: String, type: String = "", videoCodec: String = "", seeds: Int = 0, peers: Int = 0, size: String = "", sizeBytes: Double = 0) {
        self.hash = hash; self.quality = quality; self.type = type; self.videoCodec = videoCodec
        self.seeds = seeds; self.peers = peers; self.size = size; self.sizeBytes = sizeBytes
    }
}

public struct YtsCast: Decodable, Hashable, Sendable {
    public var name: String
    public var characterName: String
    public var urlSmallImage: String
}

public struct YtsMovie: Decodable, Hashable, Identifiable, Sendable {
    public var id: Int
    public var imdbCode: String
    public var title: String
    public var titleLong: String
    public var year: Int
    public var rating: Double
    public var runtime: Int
    public var genres: [String]
    public var summary: String
    public var descriptionFull: String
    public var descriptionIntro: String
    public var synopsis: String
    public var ytTrailerCode: String
    public var mpaRating: String
    /// ISO 639-1 code of the film's spoken language ("en", "hi"…), when the catalogue says
    public var language: String?
    public var backgroundImage: String
    public var backgroundImageOriginal: String
    public var smallCoverImage: String
    public var mediumCoverImage: String
    public var largeCoverImage: String
    public var torrents: [YtsTorrent]
    public var likeCount: Int
    public var downloadCount: Int
    public var mediumScreenshotImage1: String
    public var mediumScreenshotImage2: String
    public var mediumScreenshotImage3: String
    public var largeScreenshotImage1: String
    public var largeScreenshotImage2: String
    public var largeScreenshotImage3: String
    public var cast: [YtsCast]

    /// Best first: the big cover is sharp on a retina grid, the others are the fallback.
    public var covers: [String] { [largeCoverImage, mediumCoverImage, smallCoverImage].filter { !$0.isEmpty } }
    /// Wide picture for the film's page, sharpest first. The catalogue's own
    /// is 896 px wide (its "original" is the same file): stretched across a
    /// retina window it is a blur. The picture the series pages use exists
    /// for films too, by IMDb id, at 1920×1080; then a still of the film
    /// (1280 px); the catalogue's last.
    public var backdrops: [String] {
        let wide = imdbCode.isEmpty ? "" : "https://images.metahub.space/background/medium/\(imdbCode)/img"
        return [wide, largeScreenshotImage1, backgroundImageOriginal, backgroundImage].filter { !$0.isEmpty }
    }
    public var screenshots: [String] {
        zip([largeScreenshotImage1, largeScreenshotImage2, largeScreenshotImage3],
            [mediumScreenshotImage1, mediumScreenshotImage2, mediumScreenshotImage3])
            .map { $0.isEmpty ? $1 : $0 }.filter { !$0.isEmpty }
    }
    /// Many fresh uploads ship an empty synopsis; the description usually has the text.
    public var plot: String {
        [synopsis, descriptionFull, descriptionIntro, summary].first { !$0.isEmpty } ?? ""
    }
    public var displayTitle: String { titleLong.isEmpty ? title : titleLong }

    /// Details laid over the list item, so no field goes back to empty once
    /// details arrive: an empty details value keeps the list value.
    public func merged(with d: YtsMovie?) -> YtsMovie {
        guard let d else { return self }
        var m = self
        func s(_ a: String, _ b: String) -> String { a.isEmpty ? b : a }
        func n(_ a: Int, _ b: Int) -> Int { a == 0 ? b : a }
        m.imdbCode = s(d.imdbCode, imdbCode)
        m.title = s(d.title, title)
        m.titleLong = s(d.titleLong, titleLong)
        m.year = n(d.year, year)
        m.rating = d.rating == 0 ? rating : d.rating
        m.runtime = n(d.runtime, runtime)
        m.genres = d.genres.isEmpty ? genres : d.genres
        m.summary = s(d.summary, summary)
        m.descriptionFull = s(d.descriptionFull, descriptionFull)
        m.descriptionIntro = s(d.descriptionIntro, descriptionIntro)
        m.synopsis = s(d.synopsis, synopsis)
        m.ytTrailerCode = s(d.ytTrailerCode, ytTrailerCode)
        m.mpaRating = s(d.mpaRating, mpaRating)
        m.backgroundImage = s(d.backgroundImage, backgroundImage)
        m.backgroundImageOriginal = s(d.backgroundImageOriginal, backgroundImageOriginal)
        m.smallCoverImage = s(d.smallCoverImage, smallCoverImage)
        m.mediumCoverImage = s(d.mediumCoverImage, mediumCoverImage)
        m.largeCoverImage = s(d.largeCoverImage, largeCoverImage)
        m.torrents = d.torrents.isEmpty ? torrents : d.torrents
        m.likeCount = n(d.likeCount, likeCount)
        m.downloadCount = n(d.downloadCount, downloadCount)
        m.mediumScreenshotImage1 = s(d.mediumScreenshotImage1, mediumScreenshotImage1)
        m.mediumScreenshotImage2 = s(d.mediumScreenshotImage2, mediumScreenshotImage2)
        m.mediumScreenshotImage3 = s(d.mediumScreenshotImage3, mediumScreenshotImage3)
        m.largeScreenshotImage1 = s(d.largeScreenshotImage1, largeScreenshotImage1)
        m.largeScreenshotImage2 = s(d.largeScreenshotImage2, largeScreenshotImage2)
        m.largeScreenshotImage3 = s(d.largeScreenshotImage3, largeScreenshotImage3)
        m.cast = d.cast.isEmpty ? cast : d.cast
        return m
    }
}

/// One torrent from a non-YTS source.
public struct ExtraTorrent: Decodable, Hashable, Sendable {
    public var source: String
    public var title: String
    public var hash: String
    public var quality: String
    public var seeds: Int
    public var size: String
    public var fileIdx: Int?
    public var fileName: String?
}

/// Seeders/leechers asked from the trackers right now.
public struct TorrentHealth: Decodable, Hashable, Sendable {
    public var hash: String
    public var seeds: Int
    public var leechers: Int
    /// trackers that answered (0 = unknown, not necessarily dead)
    public var trackers: Int

    public init(hash: String, seeds: Int, leechers: Int, trackers: Int) {
        self.hash = hash; self.seeds = seeds; self.leechers = leechers; self.trackers = trackers
    }
}

public struct SeriesSummary: Decodable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var poster: String
    public var year: String
    public var rating: String

    public init(id: String, name: String, poster: String = "", year: String = "", rating: String = "") {
        self.id = id; self.name = name; self.poster = poster; self.year = year; self.rating = rating
    }
}

public struct Episode: Decodable, Hashable, Sendable {
    public var season: Int
    public var episode: Int
    public var title: String
    public var overview: String
    public var thumbnail: String
    /// ISO date, empty when unknown
    public var released: String

    public init(season: Int, episode: Int, title: String = "", overview: String = "", thumbnail: String = "", released: String = "") {
        self.season = season; self.episode = episode; self.title = title
        self.overview = overview; self.thumbnail = thumbnail; self.released = released
    }
}

public struct SeriesDetail: Decodable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var poster: String
    public var background: String
    public var description: String
    public var year: String
    public var rating: String
    public var runtime: String
    public var genres: [String]
    /// YouTube id, empty when none
    public var trailer: String
    public var episodes: [Episode]

    public var summary: SeriesSummary { SeriesSummary(id: id, name: name, poster: poster, year: year, rating: rating) }
    /// Seasons in order, specials (0) last.
    public var seasons: [Int] {
        Array(Set(episodes.map(\.season))).sorted { a, b in a == 0 ? false : (b == 0 ? true : a < b) }
    }
}

/// Which file to stream inside a multi-file torrent. Keys stay as the old
/// app saved them (`file_idx`, `file_name`), so its library still reads.
public struct FileHint: Codable, Hashable, Sendable {
    public var fileIdx: Int?
    public var fileName: String?
    public var season: Int?
    public var episode: Int?

    enum CodingKeys: String, CodingKey {
        case fileIdx = "file_idx", fileName = "file_name", season, episode
    }

    public init(fileIdx: Int? = nil, fileName: String? = nil, season: Int? = nil, episode: Int? = nil) {
        self.fileIdx = fileIdx; self.fileName = fileName; self.season = season; self.episode = episode
    }

    public var json: [String: Any] {
        var d: [String: Any] = [:]
        if let fileIdx { d["file_idx"] = fileIdx }
        if let fileName { d["file_name"] = fileName }
        if let season { d["season"] = season }
        if let episode { d["episode"] = episode }
        return d
    }
}

public struct StreamInfo: Decodable, Sendable {
    public var torrentId: Int
    public var fileIndex: Int
    public var fileName: String
    public var fileSize: Double
    /// the file over HTTP (Range-capable): what mpv, VLC and the sync read
    public var url: String
    public var engine: String
    /// the torrent's info-hash: names its kept files ("" when the engine keeps none)
    public var key: String?
    /// bytes per piece (0 or nil when unknown)
    public var pieceBytes: Double?
}

/// A torrent being fetched ahead of time (the next episode).
public struct Ahead: Decodable, Sendable {
    public var key: String
    public var fileName: String
    public var fileSize: Double
}

public struct StreamStatus: Decodable, Sendable {
    public var state: String
    public var progressBytes: Double
    public var totalBytes: Double
    public var downloadMbps: Double
    public var peers: Int
    /// only the two ends of the file are wanted yet: the speed says nothing
    public var starting: Bool?

    public var complete: Bool { totalBytes > 0 && progressBytes >= totalBytes }
}

public struct SubtitleTrack: Decodable, Hashable, Identifiable, Sendable {
    public var id: String
    public var lang: String
    public var label: String
    public var url: String

    public init(id: String, lang: String, label: String, url: String) {
        self.id = id; self.lang = lang; self.label = label; self.url = url
    }
}

public struct SubtitlesAnswer: Decodable, Sendable {
    public var tracks: [SubtitleTrack]
    /// the file's own fingerprint went with the request
    public var hashed: Bool
}

public struct SubtitleFit: Decodable, Sendable {
    public var offset: Double
    public var confidence: Double
    /// the shift to apply (nil: the fit isn't clear, or already in sync)
    public var shift: Double?
}

public struct TranslationProgress: Decodable, Sendable {
    public var done: Int
    public var total: Int
    /// film position (s) covered from the start point without a gap
    public var readyUntil: Double
    public var vtt: String
    public var finished: Bool
    public var error: String?
}

public struct OpenSubtitlesStatus: Decodable, Sendable {
    public var configured: Bool
    public var username: String?
    public var remaining: Int?
}

public struct EnginePing: Decodable, Sendable {
    public var ok: Bool
    public var version: String
    public var translation: Bool
    public var engine: String?
}
