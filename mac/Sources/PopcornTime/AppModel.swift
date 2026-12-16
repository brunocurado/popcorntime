import AppKit
import Observation
import PopcornCore
import SwiftUI

enum CatalogTab: Hashable {
    case movies, series
}

enum Route: Hashable {
    case movie(YtsMovie)
    case series(SeriesSummary)
}

/// Everything the player needs to start a title.
struct PlayRequest {
    /// library key: `movie:tt…` or `ep:tt…:s:e`
    var key: String
    var kind: WatchKind
    /// best first; the others are reserves for a slow start
    var sources: [PlaySource]
    /// what the player's title shows
    var title: String
    var subtitle: String = ""
    var imdb: String
    var poster: String?
    var showTitle: String?
    var season: Int?
    var episode: Int?
    var episodeTitle: String?
    /// resume position in seconds
    var startAt: Double = 0
    /// the source was chosen by hand (it is only left when it dies)
    var manual = false
}

/// A new episode of a show being followed, for its shelf.
struct FreshEpisode: Identifiable, Hashable {
    var show: SeriesSummary
    /// the first one not seen
    var episode: Episode
    /// how many more came out after it
    var more: Int
    var id: String { show.id }
}

// MARK: - library

/// The library on screen: every change is written to its file.
@MainActor @Observable
final class LibraryStore {
    private(set) var state: LibraryState
    /// titles brought over from the old app on this launch (0 = none)
    private(set) var imported = 0
    private let url: URL
    private let writer = DispatchQueue(label: "popcorntime.library", qos: .utility)

    init(url: URL, importLegacy: Bool) {
        self.url = url
        if let saved = LibraryFile.load(url) {
            state = saved
        } else if importLegacy, let old = LegacyImport.find(), !old.isEmpty {
            state = old
            imported = old.progress.count + old.watchlist.count
            try? LibraryFile.save(old, to: url)
        } else {
            state = LibraryState()
        }
    }

    func update(_ change: (inout LibraryState) -> Void) {
        var next = state
        change(&next)
        guard next != state else { return }
        state = next
        let (snapshot, url) = (next, url)
        writer.async { try? LibraryFile.save(snapshot, to: url) }
    }

    /// For the app's last moments: wait for the file to be on disk.
    func flush() {
        writer.sync {}
    }

    func toggleFavorite(_ t: SavedTitle) { update { $0.toggleFavorite(t, now: Clock.nowMs()) } }
    func toggleWatchlist(_ t: SavedTitle) { update { $0.toggleWatchlist(t, now: Clock.nowMs()) } }
    func setWatched(_ key: String, _ seen: Bool) { update { $0.setWatched(key, seen) } }
}

// MARK: - catalogues

struct SortOption: Hashable {
    let value: String
    let label: String
    let order: String
}

/// Films (YTS). The list, the filters and the place in it stay alive while
/// the app runs: switching to Séries and back changes nothing.
@MainActor @Observable
final class MoviesModel {
    // the YTS API ignores sort_by=seeds/peers, so only sorts it honours are offered
    static let sorts = [
        SortOption(value: "download_count", label: "Populares", order: "desc"),
        SortOption(value: "like_count", label: "Mais gostados", order: "desc"),
        SortOption(value: "rating", label: "Melhor classificação", order: "desc"),
        SortOption(value: "date_added", label: "Acabados de chegar", order: "desc"),
        SortOption(value: "year", label: "Mais recentes", order: "desc"),
        SortOption(value: "title", label: "Título A–Z", order: "asc"),
    ]
    static let qualities = ["", "720p", "1080p", "1080p.x265", "2160p"]

    var query = ""
    var sort = sorts[0]
    var quality = ""
    var genre = ""
    /// Leave India's cinema out of the lists (a search by name still finds it).
    var hideIndian = UserDefaults.standard.object(forKey: "pt.hideIndian") as? Bool ?? true {
        didSet { UserDefaults.standard.set(hideIndian, forKey: "pt.hideIndian") }
    }
    private(set) var items: [YtsMovie] = []
    /// films left out of the list on screen by `hideIndian`
    private(set) var hidden = 0
    /// films received from the catalogue for the list on screen, shown or not
    private var received = 0
    private(set) var total = 0
    private(set) var loading = false
    private(set) var error: String?
    private var page = 0
    private var generation = 0
    private let engine: EngineClient

    init(engine: EngineClient) { self.engine = engine }

    struct Filters: Hashable {
        var query, sort, quality, genre: String
        var hideIndian = false
    }

    var filters: Filters {
        let q = query.trimmingCharacters(in: .whitespaces)
        // asked for by name: shown whatever its language
        return Filters(query: q, sort: sort.value, quality: quality, genre: genre, hideIndian: hideIndian && q.isEmpty)
    }
    var hasMore: Bool { received < total }
    /// A page can be mostly hidden films: keep asking until this many are new on screen.
    private static let enoughPerLoad = 18
    private static let pagesPerLoad = 6

    /// the filters the list on screen was asked with (nil: nothing asked yet)
    private(set) var asked: Filters?

    func reload() async {
        generation += 1
        page = 0
        asked = filters
        await load(reset: true)
    }

    func loadMore() async {
        guard !loading, hasMore else { return }
        await load(reset: false)
    }

    private func load(reset: Bool) async {
        let gen = generation
        let f = filters
        loading = true
        error = nil
        defer { if gen == generation { loading = false } }
        do {
            var added = 0
            var first = reset
            for _ in 0..<Self.pagesPerLoad {
                let data = try await engine.listMovies(page: page + 1, query: f.query, sortBy: f.sort, orderBy: sort.order, quality: f.quality, genre: f.genre)
                guard gen == generation else { return }
                page += 1
                total = data.movieCount
                if first {
                    items = []
                    hidden = 0
                    received = 0
                    first = false
                }
                received += data.movies.count
                let wanted = f.hideIndian ? data.movies.filter { !IndianCinema.includes($0) } : data.movies
                hidden += data.movies.count - wanted.count
                let seen = Set(items.map(\.id))
                let fresh = wanted.filter { !seen.contains($0.id) }
                items += fresh
                added += fresh.count
                if data.movies.isEmpty { total = received }
                if added >= Self.enoughPerLoad || !hasMore { break }
            }
        } catch is CancellationError {
        } catch {
            guard gen == generation else { return }
            self.error = error.localizedDescription
        }
    }
}

/// Series (Cinemeta), 50 per page.
@MainActor @Observable
final class SeriesModel {
    static let pageSize = 50

    var query = ""
    var genre = ""
    private(set) var items: [SeriesSummary] = []
    private(set) var hasMore = true
    private(set) var loading = false
    private(set) var loadedOnce = false
    private(set) var error: String?
    private var generation = 0
    private let engine: EngineClient

    init(engine: EngineClient) { self.engine = engine }

    struct Filters: Hashable {
        var query, genre: String
    }

    var filters: Filters { Filters(query: query.trimmingCharacters(in: .whitespaces), genre: genre) }

    /// the filters the list on screen was asked with (nil: nothing asked yet)
    private(set) var asked: Filters?

    func reload() async {
        generation += 1
        asked = filters
        await load(reset: true)
    }

    func loadMore() async {
        guard !loading, hasMore else { return }
        await load(reset: false)
    }

    private func load(reset: Bool) async {
        let gen = generation
        let f = filters
        loading = true
        error = nil
        defer { if gen == generation { loading = false } }
        do {
            let found = try await engine.seriesCatalog(genre: f.genre, search: f.query, skip: reset ? 0 : items.count)
            guard gen == generation else { return }
            loadedOnce = true
            if reset {
                items = found
            } else {
                let seen = Set(items.map(\.id))
                items += found.filter { !seen.contains($0.id) }
            }
            // a search answers with one short page; listings come in pages of 50
            hasMore = f.query.isEmpty && found.count >= Self.pageSize
        } catch is CancellationError {
        } catch {
            guard gen == generation else { return }
            self.error = error.localizedDescription
        }
    }
}

// MARK: - the app

@MainActor @Observable
final class AppModel {
    let engine: EngineClient
    let library: LibraryStore
    let cache: CacheStore
    let movies: MoviesModel
    let series: SeriesModel

    var tab = CatalogTab.movies
    var path: [Route] = []
    var player: PlayerModel?
    /// a short line shown at the bottom for a few seconds
    var notice: String?
    /// "A procurar a melhor fonte…" while a title started from a row is being resolved
    var resolving: String?
    /// episode lists of shows opened this session (to roll on to the next one)
    var shows: [String: SeriesDetail] = [:]
    /// the next episode, being fetched while the current one plays
    var ahead: AheadTitle?
    /// the fast torrent engine did not come up: films download on the slow
    /// fallback until it is repaired (said on screen, with the command)
    var slowEngine = false
    /// self-test only: sources for a title, instead of searching the internet
    var fixedSources: [String: [PlaySource]] = [:]
    private var noticeTask: Task<Void, Never>?

    init() {
        var env: [String: String] = [:]
        if AppPaths.sandbox != nil { env["PT_NO_KEYCHAIN"] = "1" } // tests: no Keychain prompt
        engine = EngineClient(paths: .init(binary: AppPaths.engineBinary, cache: AppPaths.cache, logs: AppPaths.logs, environment: env))
        library = LibraryStore(url: AppPaths.library, importLegacy: AppPaths.sandbox == nil || ProcessInfo.processInfo.environment["PT_IMPORT_LEGACY"] != nil)
        cache = CacheStore(url: AppPaths.support.appendingPathComponent("cache.json"), engine: engine, library: library)
        movies = MoviesModel(engine: engine)
        series = SeriesModel(engine: engine)
        cache.inUse = { [weak self] in
            Set([self?.player?.info?.key, self?.ahead?.id].compactMap { $0 }.filter { !$0.isEmpty })
        }
        if library.imported > 0 {
            say("Trouxe a tua biblioteca da app antiga: \(library.imported) títulos.", seconds: 8)
        }
    }

    func say(_ text: String, seconds: Double = 4) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { notice = nil }
        }
    }

    func shutdown() {
        player?.close()
        library.flush()
        cache.flush()
        engine.stopNow() // the engine drops the torrent on its way out; the files stay
    }

    /// The source already on this Mac for a title: it plays at once, with no
    /// search (and with no internet, when the film is all there).
    private func keptSource(_ key: String) -> PlaySource? {
        cache.best(for: key).map { PlaySource(magnet: $0.magnet, hint: $0.hint, label: $0.label.isEmpty ? "guardado no Mac" : $0.label) }
    }

    // MARK: finding what to play

    func candidates(movie: YtsMovie, extras: [ExtraTorrent]) -> [Candidate] {
        let yts = movie.torrents.map { Candidate(yts: $0, movieTitle: movie.title) }
        let known = Set(yts.map { $0.hash.lowercased() })
        return yts + extras.filter { !known.contains($0.hash.lowercased()) }.map(Candidate.init)
    }

    private func checkHealth() -> @Sendable ([String]) async throws -> [TorrentHealth] {
        let engine = engine
        return { try await engine.health($0) }
    }

    /// A thin first answer — nothing playable with ten live seeds — usually
    /// means the engine answered before its slower sites did (it stops waiting
    /// at 2.5 s once anything is in). Ask once more, this time waiting for them.
    private func secondLook(_ ranked: [Candidate], episode ref: EpisodeRef? = nil, title: String,
                            again: () async -> [Candidate]) async -> [Candidate] {
        // PT_SECOND_LOOK: the self-test asks for it on a healthy title, to see the whole path at work
        guard Pick.isThin(ranked) || ProcessInfo.processInfo.environment["PT_SECOND_LOOK"] != nil else { return ranked }
        let asked = Date()
        let more = await again()
        let all = Pick.merged(ranked, more)
        let better = all.count > ranked.count ? await Pick.rankLive(all, episode: ref, check: checkHealth()) : ranked
        AppLog.write("sources-second-look", ["title": title, "had": ranked.count, "best_seeds": ranked.first?.seeds ?? 0,
                                               "now": better.count, "best_now": better.first?.seeds ?? 0,
                                               "took_s": Date().timeIntervalSince(asked)])
        return better
    }

    /// The best torrent for a film right now, plus two reserves.
    func request(movie: YtsMovie, ranked: [Candidate]? = nil, extras: [ExtraTorrent]? = nil) async throws -> PlayRequest {
        if let kept = keptSource(LibraryState.movieKey(movie.imdbCode)) {
            return request(movie: movie, sources: [kept])
        }
        var list: [Candidate]
        if let ranked {
            list = ranked
        } else {
            var more = extras
            if more == nil, !movie.imdbCode.isEmpty {
                more = try? await engine.movieSources(imdb: movie.imdbCode, title: movie.title, year: movie.year)
            }
            list = await Pick.rankLive(candidates(movie: movie, extras: more ?? []), check: checkHealth())
        }
        list = await secondLook(list, title: LibraryState.movieKey(movie.imdbCode)) {
            guard !movie.imdbCode.isEmpty else { return [] }
            let again = (try? await self.engine.movieSources(imdb: movie.imdbCode, title: movie.title, year: movie.year, patient: true)) ?? []
            return self.candidates(movie: movie, extras: again)
        }
        let engine = engine
        let sources = await Pick.playSources(list) { try await engine.magnet(hash: $0, name: $1) }
        guard !sources.isEmpty else { throw EngineError("Ainda sem fontes com seeds para este filme. Tenta daqui a pouco.") }
        return request(movie: movie, sources: sources)
    }

    func request(movie: YtsMovie, sources: [PlaySource]) -> PlayRequest {
        let key = LibraryState.movieKey(movie.imdbCode)
        return PlayRequest(key: key, kind: .movie, sources: sources, title: movie.title,
                           subtitle: movie.year > 0 ? String(movie.year) : "", imdb: movie.imdbCode,
                           poster: movie.covers.first, startAt: library.state.resumePosition(key))
    }

    /// The best torrent for an episode right now, plus two reserves.
    func request(show: SeriesSummary, episode ep: Episode) async throws -> PlayRequest {
        let key = LibraryState.episodeKey(show.id, ep.season, ep.episode)
        if let fixed = fixedSources[key] { return request(show: show, episode: ep, sources: fixed) }
        if let kept = keptSource(key) {
            return request(show: show, episode: ep, sources: [kept])
        }
        let ref = EpisodeRef(season: ep.season, episode: ep.episode)
        let found = try await engine.episodeSources(imdb: show.id, show: show.name, season: ep.season, episode: ep.episode)
        // published seed counts can be days old: ask the trackers (~1 s)
        let first = await Pick.rankLive(found.map(Candidate.init), episode: ref, check: checkHealth())
        let ranked = await secondLook(first, episode: ref, title: key) {
            ((try? await self.engine.episodeSources(imdb: show.id, show: show.name, season: ep.season, episode: ep.episode, patient: true)) ?? []).map(Candidate.init)
        }
        let engine = engine
        let sources = await Pick.playSources(ranked, episode: ref) { try await engine.magnet(hash: $0, name: $1) }
        guard !sources.isEmpty else { throw EngineError("Sem fontes com seeds para \(ref.tag).") }
        return request(show: show, episode: ep, sources: sources)
    }

    func request(show: SeriesSummary, episode ep: Episode, sources: [PlaySource]) -> PlayRequest {
        let key = LibraryState.episodeKey(show.id, ep.season, ep.episode)
        let tag = Pick.episodeTag(ep.season, ep.episode)
        return PlayRequest(key: key, kind: .episode, sources: sources, title: show.name,
                           subtitle: ep.title.isEmpty ? tag : "\(tag) · \(ep.title)", imdb: show.id,
                           poster: show.poster.isEmpty ? nil : show.poster, showTitle: show.name,
                           season: ep.season, episode: ep.episode, episodeTitle: ep.title,
                           startAt: library.state.resumePosition(key))
    }

    /// Fresh sources for what is playing, for when its own ran out: searched
    /// again now, ranked with live seeds, without the ones already tried.
    func moreSources(for r: PlayRequest, excluding tried: Set<String>) async -> [PlaySource] {
        var found: [Candidate] = []
        var ref: EpisodeRef?
        if r.kind == .episode, let s = r.season, let e = r.episode {
            ref = EpisodeRef(season: s, episode: e)
            found = ((try? await engine.episodeSources(imdb: r.imdb, show: r.showTitle ?? r.title, season: s, episode: e)) ?? []).map(Candidate.init)
        } else if let movie = try? await engine.movie(imdb: r.imdb) {
            let extras = (try? await engine.movieSources(imdb: r.imdb, title: movie.title, year: movie.year)) ?? []
            found = candidates(movie: movie, extras: extras)
        } else {
            found = ((try? await engine.movieSources(imdb: r.imdb, title: r.title, year: Int(r.subtitle) ?? 0)) ?? []).map(Candidate.init)
        }
        found.removeAll { tried.contains($0.hash.lowercased()) }
        let ranked = await Pick.rankLive(found, episode: ref, check: checkHealth())
        let engine = engine
        return await Pick.playSources(ranked, episode: ref) { try await engine.magnet(hash: $0, name: $1) }
    }

    /// "Continuar a ver": pick again with today's sources (smaller files, live
    /// seeds) instead of trusting the torrent saved weeks ago; that one is
    /// the fallback when nothing better is found.
    func resume(_ p: ProgressEntry) {
        guard resolving == nil else { return }
        resolving = "A procurar a melhor fonte…"
        let saved = PlaySource(magnet: p.magnet, hint: p.hint, label: "fonte guardada")
        Task {
            defer { resolving = nil }
            var req: PlayRequest
            if p.kind == .episode, let s = p.season, let e = p.episode {
                let show = SeriesSummary(id: p.imdb, name: p.showTitle ?? p.title, poster: p.poster ?? "")
                let ep = Episode(season: s, episode: e, title: p.episodeTitle ?? "")
                if shows[p.imdb] == nil {
                    // so "next episode" works after resuming from the row
                    Task { if let d = try? await engine.seriesMeta(imdb: p.imdb) { shows[p.imdb] = d } }
                }
                req = (try? await request(show: show, episode: ep)) ?? request(show: show, episode: ep, sources: [saved])
            } else {
                var movie = try? await engine.movie(imdb: p.imdb)
                if movie == nil {
                    // gone from YTS: play what was saved
                    req = PlayRequest(key: p.key, kind: .movie, sources: [saved], title: p.title, imdb: p.imdb, poster: p.poster)
                } else {
                    movie!.title = movie!.title.isEmpty ? p.title : movie!.title
                    req = (try? await request(movie: movie!)) ?? request(movie: movie!, sources: [saved])
                }
            }
            if !req.sources.contains(where: { $0.magnet == saved.magnet }) { req.sources.append(saved) }
            req.startAt = library.state.resumePosition(p.key)
            play(req)
        }
    }

    // MARK: new episodes

    /// Fetch the episode lists of the shows being followed (a dozen at most),
    /// so the shelf of new episodes has something to read. Once per launch.
    func loadFollowedShows() async {
        let ids = library.state.followedShows(now: Clock.nowMs()).prefix(12)
        var fetched = 0
        for id in ids where shows[id] == nil {
            if let d = try? await engine.seriesMeta(imdb: id) {
                shows[id] = d
                fetched += 1
            }
        }
        AppLog.write("new-episodes", ["followed": ids.count, "fetched": fetched, "with_new": newEpisodes().count])
    }

    /// What came out, of the shows being followed, since each was last
    /// watched. Read from the library as it is now: marking one seen takes it off.
    func newEpisodes() -> [FreshEpisode] {
        let now = Clock.nowMs()
        let lib = library.state
        return lib.followedShows(now: now).compactMap { id in
            guard let show = shows[id] else { return nil }
            let new = lib.newEpisodes(imdb: id, episodes: show.episodes, now: now)
            return new.first.map { FreshEpisode(show: show.summary, episode: $0, more: new.count - 1) }
        }
    }

    /// Play an episode from a shelf: the best source is looked for first.
    func play(show: SeriesSummary, episode: Episode) {
        guard resolving == nil else { return }
        resolving = "A procurar a melhor fonte…"
        Task {
            defer { resolving = nil }
            do {
                play(try await request(show: show, episode: episode))
            } catch {
                say(error.localizedDescription)
            }
        }
    }

    // MARK: playing

    func play(_ request: PlayRequest) {
        if let player {
            player.replace(request)
        } else {
            setToolbar(visible: false)
            withAnimation(.easeInOut(duration: 0.25)) {
                player = PlayerModel(request: request, app: self)
            }
        }
    }

    /// The catalogue's toolbar belongs to the window, above everything drawn
    /// in it: while a film plays it is taken away, so the picture has the
    /// whole window.
    private func setToolbar(visible: Bool) {
        mainWindow?.toolbar?.isVisible = visible
    }

    var mainWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.contains("main") == true }
            ?? NSApp.windows.first { $0.toolbar != nil && $0.isVisible }
    }

    /// Open a title kept in a list (favourites, "Ver depois").
    func open(_ t: SavedTitle) {
        switch t.kind {
        case .series:
            path.append(.series(SeriesSummary(id: t.imdb, name: t.title, poster: t.poster ?? "", year: t.year ?? "")))
        case .movie:
            Task {
                if let movie = try? await engine.movie(imdb: t.imdb) {
                    path.append(.movie(movie))
                } else {
                    say("Esse filme já não está no YTS.")
                }
            }
        }
    }

    func closePlayer() {
        guard let p = player else { return }
        p.close()
        setToolbar(visible: true)
        withAnimation(.easeInOut(duration: 0.25)) { player = nil }
    }

    /// The aired episode after the one playing, when its show is known.
    func nextEpisode(after request: PlayRequest) -> (show: SeriesDetail, episode: Episode)? {
        guard request.kind == .episode, let s = request.season, let e = request.episode,
              let show = shows[request.imdb] else { return nil }
        let next = show.episodes.first { $0.season > 0 && ($0.season > s || ($0.season == s && $0.episode > e)) }
        guard let next, Fmt.aired(next.released) else { return nil }
        return (show, next)
    }
}
