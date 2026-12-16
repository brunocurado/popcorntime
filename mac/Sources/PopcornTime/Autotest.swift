import AppKit
import PopcornCore
import SwiftUI

/// The app testing itself, for whoever builds it: with `PT_AUTOTEST` set it
/// walks a scenario, writes what it measured to `PT_REPORT` (JSON) and quits.
/// Run with `PT_DATA_DIR` (a scratch folder, so the real library is never
/// touched), `PT_BG=1` (no Dock icon, never comes to the front) and, for
/// playback, `PT_MUTE=1`.
///
///   PT_AUTOTEST=ui    PT_OPEN=movie|series|none  PT_HOLD=<s>   the catalogue, then a page, held for a capture
///   PT_AUTOTEST=play  PT_MAGNET=<magnet> PT_IMDB=<tt…> PT_HOLD=<s>   a real stream through the player
///
/// On a swarm of one (tools/auditoria/prova_app.py seeds the torrents on
/// 127.0.0.1, so no internet is used):
///   PT_AUTOTEST=cache  PT_MAGNET=…                 leave half-way, come back with the seed gone
///   PT_AUTOTEST=dead   PT_MAGNET=… PT_MAGNET2=…    the source dries up mid-film: the reserve takes over
///   PT_AUTOTEST=next   PT_MAGNET=… PT_MAGNET2=…    the next episode is fetched ahead and opens at once
///   PT_AUTOTEST=settings PT_HOLD=<s>               the Settings window, for a capture
@MainActor
enum Autotest {
    static var env: [String: String] { ProcessInfo.processInfo.environment }
    static var report: [String: Any] = [:]
    static var marks: [[String: Any]] = []
    static let t0 = Date()

    static func runIfAsked() {
        guard let scenario = env["PT_AUTOTEST"] else { return }
        Task { @MainActor in
            // behind everything else, so it never covers what is on screen
            if env["PT_BG"] != nil {
                for w in NSApp.windows where w.isVisible { w.orderBack(nil) }
            }
            switch scenario {
            case "ui": await ui()
            case "play": await play()
            case "cache": await cache()
            case "dead": await dead()
            case "next": await next()
            case "settings": await settings()
            case "episode": await episode()
            default: report["error"] = "unknown scenario \(scenario)"
            }
            finish()
        }
    }

    static func elapsed() -> Double { (Date().timeIntervalSince(t0) * 100).rounded() / 100 }

    static func mark(_ name: String, _ more: [String: Any] = [:]) {
        var m: [String: Any] = ["t": elapsed(), "what": name]
        for (k, v) in more { m[k] = v }
        marks.append(m)
        write()
    }

    static func write() {
        guard let path = env["PT_REPORT"] else { return }
        var r = report
        r["marks"] = marks
        r["elapsed"] = elapsed()
        if let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.frame.width > 300 }) {
            r["window"] = w.windowNumber
            r["frame"] = [w.frame.origin.x, w.frame.origin.y, w.frame.width, w.frame.height]
        }
        r["pid"] = ProcessInfo.processInfo.processIdentifier
        r["frontmost"] = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        if let data = try? JSONSerialization.data(withJSONObject: r, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    static func finish() {
        report["done"] = true
        write()
        NSApp.terminate(nil)
    }

    static func wait(_ seconds: Double, until done: @MainActor () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return done()
    }

    /// Ask the script that runs the test for a picture of the window now.
    static func shot(_ name: String) async {
        guard env["PT_SHOTS"] != nil else { return }
        let visible = appModel.mainWindow?.occlusionState.contains(.visible) ?? false
        mark("shot", ["name": name, "windowVisible": visible])
        try? await Task.sleep(for: .seconds(2.5))
    }

    static func hold() async {
        let seconds = Double(env["PT_HOLD"] ?? "") ?? 0
        if seconds > 0 {
            mark("holding", ["seconds": seconds])
            try? await Task.sleep(for: .seconds(seconds))
        }
    }

    // MARK: scenarios on a swarm of one

    static func mb(_ bytes: Double?) -> Double { (((bytes ?? 0) / 1_048_576) * 10).rounded() / 10 }

    static func since(_ t: Date) -> Double { (Date().timeIntervalSince(t) * 100).rounded() / 100 }

    /// Ask the script that seeds the torrents to stop seed `which` ("1" or "2").
    static func askSeedToStop(_ which: String) async {
        mark("seed-stop-please", ["seed": which])
        try? await Task.sleep(for: .seconds(2.5))
    }

    static func subtitleFile() -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("pt-autotest-\(ProcessInfo.processInfo.processIdentifier).srt")
        var srt = ""
        for i in 0..<400 {
            let s = i * 3
            srt += "\(i + 1)\n\(stamp(s)) --> \(stamp(s + 2))\nLegenda de teste \(i + 1)\n\n"
        }
        try? srt.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    /// Leave a film half-way, come back with nobody seeding: it must open from
    /// what stayed on disk, at the same second, with the same subtitle.
    static func cache() async {
        let app = appModel
        guard let magnet = env["PT_MAGNET"] else { report["error"] = "PT_MAGNET missing"; return }
        let key = LibraryState.movieKey("tt0000001")
        func request(_ source: PlaySource) -> PlayRequest {
            PlayRequest(key: key, kind: .movie, sources: [source], title: "Teste de cache", imdb: "tt0000001",
                        startAt: app.library.state.resumePosition(key))
        }
        mark("limit", ["gb": app.cache.limitGB, "keeps": app.cache.keeps])
        var t = Date()
        app.play(request(PlaySource(magnet: magnet, label: "enxame local")))
        guard let p = app.player else { report["error"] = "no player"; return }
        let started = await wait(90) { p.started || p.error != nil }
        mark("first-visit", ["started": started && p.started, "error": p.error ?? "", "open_s": since(t), "engine": p.info?.engine ?? "",
                             "torrent": AppLog.short(p.info?.key), "duration": p.duration])
        guard p.started else { return }
        let srt = subtitleFile()
        p.useFile(srt)
        p.nudge(0.5)
        p.nudge(0.5)
        p.seek(to: 70)
        // enough film ahead on disk for the second visit to have something to play
        let there = await wait(60) { p.time >= 73 && !p.buffering && p.cacheSeconds >= 15 }
        let torrent = p.info?.key ?? ""
        let total = p.status?.totalBytes ?? 0
        mark("leaving", ["reached": there, "at": p.time, "ahead_s": p.cacheSeconds, "mb": mb(p.status?.progressBytes), "of_mb": mb(total),
                         "subtitle": p.subId, "nudge": p.offset])
        app.closePlayer()
        let kept = await wait(15) { app.cache.kept?.contains { $0.id == torrent && $0.onDisk > 0 } == true }
        app.library.flush()
        mark("closed-first", ["kept": kept, "titles": app.cache.count, "on_disk_mb": mb(app.cache.usedBytes),
                              "saved_position": app.library.state.resumePosition(key), "player_gone": app.player == nil])
        await askSeedToStop("1")
        // back again, through the door every Play button uses
        let source = app.cache.best(for: key).map { PlaySource(magnet: $0.magnet, hint: $0.hint, label: $0.label) }
        mark("kept-source", ["found": source != nil])
        guard let source else { return }
        t = Date()
        app.play(request(source))
        guard let p2 = app.player else { report["error"] = "no player the second time"; return }
        let again = await wait(45) { p2.started || p2.error != nil }
        _ = await wait(5) { p2.status != nil }
        mark("second-visit", ["started": again && p2.started, "error": p2.error ?? "", "open_s": since(t), "resumed_at": p2.time,
                              "subtitle": p2.subId, "nudge": p2.offset, "subtitle_text": p2.subText != nil,
                              "peers": p2.status?.peers ?? -1, "mb": mb(p2.status?.progressBytes), "mpv": p2.diagnostics()])
        let a = p2.time
        try? await Task.sleep(for: .seconds(4))
        mark("second-playing", ["advanced": p2.time - a, "buffering": p2.buffering, "frames": p2.mpv?.framesDrawn ?? -1])
        await shot("cache-de-volta")
        app.closePlayer()
        try? await Task.sleep(for: .seconds(2))
        // a limit of zero keeps nothing; the button clears the subtitles too
        app.cache.setLimit(0)
        let emptied = await wait(15) { app.cache.kept?.isEmpty == true }
        mark("limit-zero", ["emptied": emptied, "titles": app.cache.count])
        app.cache.setLimit(10)
        await app.cache.clear()
        mark("cleared", ["titles": app.cache.count, "subtitle_kept": SubtitleShelf.load(key) != nil])
        try? FileManager.default.removeItem(at: srt)
    }

    /// The source dries up while the film plays: the reserve takes over at
    /// the same second.
    static func dead() async {
        let app = appModel
        guard let a = env["PT_MAGNET"], let b = env["PT_MAGNET2"] else { report["error"] = "PT_MAGNET / PT_MAGNET2 missing"; return }
        let key = LibraryState.movieKey("tt0000003")
        app.play(PlayRequest(key: key, kind: .movie, sources: [PlaySource(magnet: a, label: "fonte A"), PlaySource(magnet: b, label: "fonte B")],
                             title: "Teste de fonte morta", imdb: "tt0000003"))
        guard let p = app.player else { report["error"] = "no player"; return }
        let started = await wait(90) { p.started || p.error != nil }
        mark("started", ["ok": started && p.started, "error": p.error ?? "", "source": p.sourceIdx, "torrent": AppLog.short(p.info?.key)])
        guard p.started else { return }
        try? await Task.sleep(for: .seconds(4))
        let first = p.info?.key ?? ""
        mark("before", ["at": p.time, "ahead_s": p.cacheSeconds, "mb": mb(p.status?.progressBytes), "peers": p.status?.peers ?? -1])
        await askSeedToStop("1")
        let stopped = Date()
        // the film goes on with what is buffered; the source is left when that runs low
        var lastAt = p.time
        let switched = await wait(240) {
            if p.sourceIdx == 0 { lastAt = max(lastAt, p.time) }
            return p.sourceIdx == 1 && p.started
        }
        mark("switched", ["ok": switched, "after_s": since(stopped), "left_at": lastAt, "resumed_at": p.time,
                          "torrent_changed": (p.info?.key ?? "") != first, "note": p.switchNote ?? "", "error": p.error ?? ""])
        guard switched else { return }
        let from = p.time
        try? await Task.sleep(for: .seconds(5))
        mark("playing-on-reserve", ["advanced": p.time - from, "buffering": p.buffering, "peers": p.status?.peers ?? -1])
        app.closePlayer()
        try? await Task.sleep(for: .seconds(2))
    }

    /// With the episode all on disk, the next one is fetched ahead: when asked
    /// for, it opens at once. Seen episodes leave the disk, the others stay.
    static func next() async {
        let app = appModel
        guard let m1 = env["PT_MAGNET"], let m2 = env["PT_MAGNET2"] else { report["error"] = "PT_MAGNET / PT_MAGNET2 missing"; return }
        let imdb = "tt0000002"
        let json = """
        {"id":"\(imdb)","name":"Enxame Local","poster":"","background":"","description":"","year":"2026","rating":"","runtime":"","genres":[],"trailer":"",
         "episodes":[{"season":1,"episode":1,"title":"Um","overview":"","thumbnail":"","released":"2020-01-01T00:00:00.000Z"},
                     {"season":1,"episode":2,"title":"Dois","overview":"","thumbnail":"","released":"2020-01-08T00:00:00.000Z"}]}
        """
        guard let show = try? JSONDecoder().decode(SeriesDetail.self, from: Data(json.utf8)) else { report["error"] = "could not build the test show"; return }
        app.shows[imdb] = show
        let k1 = LibraryState.episodeKey(imdb, 1, 1), k2 = LibraryState.episodeKey(imdb, 1, 2)
        app.fixedSources[k1] = [PlaySource(magnet: m1, label: "episódio 1")]
        app.fixedSources[k2] = [PlaySource(magnet: m2, label: "episódio 2")]
        guard let first = try? await app.request(show: show.summary, episode: show.episodes[0]) else { report["error"] = "no request"; return }
        var t = Date()
        app.play(first)
        guard let p = app.player else { report["error"] = "no player"; return }
        let started = await wait(90) { p.started || p.error != nil }
        mark("episode-1", ["started": started && p.started, "error": p.error ?? "", "open_s": since(t), "next_known": p.next != nil])
        guard p.started else { return }
        let complete = await wait(180) { p.status?.complete == true }
        mark("episode-1-complete", ["ok": complete, "after_s": since(t), "mb": mb(p.status?.progressBytes)])
        let asked = await wait(30) { app.ahead != nil }
        mark("fetch-ahead-started", ["ok": asked, "title": app.ahead?.key ?? "", "torrent": AppLog.short(app.ahead?.id)])
        guard asked else { return }
        var aheadMb = 0.0
        let aheadDone = await wait(180) {
            Task { if let s = await app.engine.streamPrefetchStatus() { aheadMb = mb(s.progressBytes); if s.complete { aheadMb = -aheadMb } } }
            return aheadMb < 0
        }
        mark("episode-2-on-disk", ["complete": aheadDone, "mb": abs(aheadMb), "episode_1_still_playing": !p.paused && p.request.key == k1])
        await askSeedToStop("2") // nobody to ask: it has to come from the disk
        t = Date()
        p.playNext()
        let second = await wait(45) { p.request.key == k2 && p.started }
        _ = await wait(5) { p.request.key == k2 && p.status != nil && p.info?.key == app.cache.best(for: k2)?.id }
        mark("episode-2", ["started": second, "error": p.error ?? p.nextError ?? "", "open_s": since(t), "at": p.time, "peers": p.status?.peers ?? -1,
                           "mb": mb(p.status?.progressBytes)])
        let from = p.time
        try? await Task.sleep(for: .seconds(4))
        mark("episode-2-playing", ["advanced": p.time - from])
        await app.cache.tidy()
        mark("both-kept", ["titles": app.cache.count, "on_disk_mb": mb(app.cache.usedBytes)])
        // episode 1 seen: it leaves the disk; episode 2 (on screen) stays
        app.library.setWatched(k1, true)
        await app.cache.tidy()
        mark("seen-one-gone", ["titles": app.cache.count, "kept_1": app.cache.best(for: k1) != nil, "kept_2": app.cache.best(for: k2) != nil])
        app.closePlayer()
        try? await Task.sleep(for: .seconds(2))
    }

    /// A followed show with an episode out yesterday, for a picture of the shelf.
    static func fakeNewEpisode() {
        let app = appModel
        let imdb = "tt0475784"
        func iso(_ daysAgo: Double) -> String { ISO8601DateFormatter().string(from: Date().addingTimeInterval(-daysAgo * 86_400)) }
        let json = """
        {"id":"\(imdb)","name":"Westworld","poster":"https://images.metahub.space/poster/medium/\(imdb)/img","background":"","description":"",
         "year":"2016","rating":"","runtime":"","genres":[],"trailer":"",
         "episodes":[{"season":5,"episode":1,"title":"Um","overview":"","thumbnail":"","released":"\(iso(9))"},
                     {"season":5,"episode":2,"title":"Dois","overview":"","thumbnail":"","released":"\(iso(1))"}]}
        """
        guard let show = try? JSONDecoder().decode(SeriesDetail.self, from: Data(json.utf8)) else { return }
        app.shows[imdb] = show
        app.library.toggleFavorite(SavedTitle(kind: .series, imdb: imdb, title: "Westworld", poster: show.poster, year: "2016"))
        mark("new-episodes", ["on_shelf": app.newEpisodes().map { "\($0.show.name) \(Pick.episodeTag($0.episode.season, $0.episode.episode)) +\($0.more)" }])
    }

    static func settings() async {
        // the same view the Settings window shows, in a window of the test's own
        // (the real one only opens from the menu)
        let host = NSHostingController(rootView: SettingsView().environment(appModel))
        let w = NSWindow(contentViewController: host)
        w.title = "Definições"
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        w.orderBack(nil)
        try? await Task.sleep(for: .seconds(2.5))
        report["settings_window"] = w.windowNumber
        mark("settings", ["open": w.isVisible, "height": w.frame.height, "limit_gb": appModel.cache.limitGB, "titles": appModel.cache.count])
        await hold()
        w.close()
    }

    // MARK: scenarios

    static func ui() async {
        let app = appModel
        let lib = app.library.state
        report["library"] = ["progress": lib.progress.count, "watchlist": lib.watchlist.count, "favorites": lib.favorites.count, "imported": app.library.imported]
        // PT_SORT=<date_added|year|…> and PT_QUERY=<text>: which list to look at
        if let s = env["PT_SORT"], let sort = MoviesModel.sorts.first(where: { $0.value == s }) { app.movies.sort = sort }
        if let q = env["PT_QUERY"] { app.movies.query = q }
        if let h = env["PT_HIDE_INDIAN"] { app.movies.hideIndian = h == "1" }
        try? await Task.sleep(for: .milliseconds(600))
        let loaded = await wait(25) { !app.movies.items.isEmpty && !app.movies.loading }
        // PT_MORE=<n>: scroll on, n times
        for _ in 0..<(Int(env["PT_MORE"] ?? "") ?? 0) { await app.movies.loadMore() }
        if env["PT_WARM"] != nil { _ = await wait(15) { app.slowEngine } }
        mark("movies", ["loaded": loaded, "count": app.movies.items.count, "total": app.movies.total, "hidden": app.movies.hidden,
                        "slow_engine_notice": app.slowEngine,
                        "indian_on_screen": app.movies.items.filter { IndianCinema.includes($0) }.count,
                        "languages": Dictionary(grouping: app.movies.items, by: { $0.language ?? "?" }).mapValues(\.count),
                        "error": app.movies.error ?? ""])
        switch env["PT_OPEN"] ?? "none" {
        case "movie":
            if let m = app.movies.items.first {
                app.path = [.movie(m)]
                mark("opened movie", ["title": m.title])
            }
        case "series":
            if env["PT_FAKE_NEW"] != nil { fakeNewEpisode() }
            app.tab = .series
            let ok = await wait(25) { !app.series.items.isEmpty }
            mark("series", ["loaded": ok, "count": app.series.items.count, "error": app.series.error ?? ""])
            if env["PT_SERIES_PAGE"] != nil, let s = app.series.items.first {
                app.path = [.series(s)]
                _ = await wait(20) { app.shows[s.id] != nil }
                mark("opened series", ["name": s.name, "episodes": app.shows[s.id]?.episodes.count ?? 0])
            }
        case "marks":
            // favourites and seen marks, through the same calls the buttons make
            if let m = app.movies.items.first {
                let saved = SavedTitle(kind: .movie, imdb: m.imdbCode, title: m.title, poster: m.covers.first, year: String(m.year))
                app.library.toggleFavorite(saved)
                app.library.setWatched(LibraryState.movieKey(m.imdbCode), true)
                if let second = app.movies.items.dropFirst().first {
                    app.library.toggleWatchlist(SavedTitle(kind: .movie, imdb: second.imdbCode, title: second.title, poster: second.covers.first, year: String(second.year)))
                }
                app.library.flush()
                let onDisk = LibraryFile.load(AppPaths.library)
                mark("marks", [
                    "favorite": app.library.state.isFavorite(m.imdbCode),
                    "watched": app.library.state.isWatched(LibraryState.movieKey(m.imdbCode)),
                    "onDiskFavorites": onDisk?.favorites.count ?? -1,
                    "onDiskWatched": onDisk?.watched.count ?? -1,
                    "onDiskWatchlist": onDisk?.watchlist.count ?? -1,
                ])
            }
        default: break
        }
        await hold()
    }

    /// A real episode, picked the way a click picks it: which source won, how
    /// big its pieces are, how long until the file opens and the picture
    /// moves, and how long playback stood still while watched for PT_HOLD s.
    static func episode() async {
        let app = appModel
        guard let imdb = env["PT_IMDB"], let s = Int(env["PT_SEASON"] ?? ""), let e = Int(env["PT_EPISODE"] ?? "") else {
            report["error"] = "PT_IMDB / PT_SEASON / PT_EPISODE missing"
            return
        }
        let asked = Date()
        var request: PlayRequest
        do {
            request = try await app.request(show: SeriesSummary(id: imdb, name: env["PT_TITLE"] ?? ""), episode: Episode(season: s, episode: e))
        } catch {
            report["error"] = error.localizedDescription
            return
        }
        // PT_SOURCE=2: start from the second pick (to compare sources of the same episode)
        if let n = Int(env["PT_SOURCE"] ?? ""), n > 1, request.sources.count >= n { request.sources.removeFirst(n - 1) }
        mark("picked", ["after_s": since(asked), "sources": request.sources.map(\.label), "files": request.sources.map { $0.hint?.fileName ?? "(o torrent é o episódio)" }])
        app.play(request)
        guard let p = app.player else { report["error"] = "no player"; return }
        _ = await wait(120) { p.info != nil || p.error != nil }
        mark("stream", ["ok": p.info != nil, "after_s": since(asked), "error": p.error ?? "", "file": p.info?.fileName ?? "",
                        "mb": mb(p.info?.fileSize), "piece_kb": ((p.info?.pieceBytes ?? 0) / 1024).rounded(), "engine": p.info?.engine ?? ""])
        guard p.info != nil else { return }
        _ = await wait(240) { p.fileLoaded || p.error != nil }
        mark("file open", ["ok": p.fileLoaded, "after_s": since(asked), "error": p.error ?? "", "mb_in": mb(p.status?.progressBytes),
                           "peers": p.status?.peers ?? -1, "source": (p.current?.label ?? ""), "note": p.switchNote ?? ""])
        guard p.fileLoaded else { return }
        let from = p.time
        let moving = await wait(120) { p.started && p.time > from + 1 && !p.buffering }
        mark("picture moving", ["ok": moving, "after_s": since(asked), "mbps": p.status?.downloadMbps ?? -1])
        guard moving else { return }
        // watched: how long it stood still
        let watch = Double(env["PT_HOLD"] ?? "") ?? 0
        let began = Date(), t0 = p.time
        var still = 0.0, longest = 0.0, run = 0.0, stops = 0, last = p.time
        while Date().timeIntervalSince(began) < watch {
            try? await Task.sleep(for: .milliseconds(500))
            if p.time - last < 0.1 {
                if run == 0 { stops += 1 }
                run += 0.5; still += 0.5; longest = max(longest, run)
            } else { run = 0 }
            last = p.time
        }
        mark("watched", ["for_s": watch, "advanced_s": p.time - t0, "still_s": still, "longest_still_s": longest, "stops": stops,
                         "mb_in": mb(p.status?.progressBytes), "peers": p.status?.peers ?? -1, "ahead_s": p.cacheSeconds,
                         "source": (p.current?.label ?? ""), "note": p.switchNote ?? "",
                         "subtitle": p.subId, "subtitle_shift_s": p.autoOffset, "subtitle_note": p.syncNote ?? "", "mpv": p.diagnostics()])
        app.closePlayer()
        try? await Task.sleep(for: .seconds(2))
    }

    static func play() async {
        let app = appModel
        guard let magnet = env["PT_MAGNET"] else {
            report["error"] = "PT_MAGNET missing"
            return
        }
        let imdb = env["PT_IMDB"] ?? "tt0000000"
        let request = PlayRequest(key: LibraryState.movieKey(imdb), kind: .movie,
                                  sources: [PlaySource(magnet: magnet, label: "autoteste")],
                                  title: env["PT_TITLE"] ?? "Autoteste", subtitle: "", imdb: imdb,
                                  startAt: Double(env["PT_START"] ?? "") ?? 0)
        app.play(request)
        guard let p = app.player else {
            report["error"] = "no player"
            return
        }
        mark("play asked", ["mpv": p.canPlayHere])
        let gotInfo = await wait(120) { p.info != nil || p.error != nil }
        mark("stream", ["ok": gotInfo && p.info != nil, "error": p.error ?? "", "engine": p.info?.engine ?? "", "file": p.info?.fileName ?? "",
                        "sizeMB": Int((p.info?.fileSize ?? 0) / 1_048_576)])
        guard p.info != nil else { return }
        let loaded = await wait(120) { p.fileLoaded || p.error != nil }
        mark("file loaded", ["ok": loaded && p.fileLoaded, "duration": p.duration, "error": p.error ?? ""])
        let subsListed = await wait(30) { p.subs != nil }
        mark("subtitles listed", ["ok": subsListed, "count": p.subs?.count ?? -1, "hashed": p.hashed, "chosen": p.subId,
                                  "labels": (p.subs ?? []).prefix(4).map(\.label)])
        let started = await wait(130) { p.started }
        mark("started", ["ok": started, "subText": p.subText != nil, "subError": p.subError ?? ""])
        guard started else { return }
        // does the clock move?
        let a = p.time
        try? await Task.sleep(for: .seconds(6))
        mark("playing", ["from": a, "to": p.time, "advanced": p.time - a, "paused": p.paused, "buffering": p.buffering,
                         "peers": p.status?.peers ?? -1, "mbps": p.status?.downloadMbps ?? -1, "ahead": p.cacheSeconds,
                         "mpv": p.diagnostics()])
        await shot("a-tocar")
        // a subtitle handed to mpv (drawn by mpv on the frame it belongs to)
        if env["PT_SUB_FILE"] != nil {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("pt-autotest.srt")
            var srt = ""
            for i in 0..<400 {
                let s = i * 3
                srt += "\(i + 1)\n\(stamp(s)) --> \(stamp(s + 2))\nLegenda de teste \(i + 1)\n\n"
            }
            try? srt.write(to: file, atomically: true, encoding: .utf8)
            p.useFile(file)
            try? await Task.sleep(for: .seconds(2))
            p.nudge(0.5)
            try? await Task.sleep(for: .seconds(1))
            mark("subtitle file", ["chosen": p.subId, "offset": p.offset, "mpv": p.diagnostics()])
            try? FileManager.default.removeItem(at: file)
        }
        // seek
        let target = min(max(30, p.duration * 0.3), max(0, p.duration - 30))
        let framesBefore = p.mpv?.framesDrawn ?? -1
        let asked = Date()
        p.seek(to: target)
        let arrived = await wait(60) { abs(p.time - target) < 3 && p.seekTarget == nil }
        // the picture is only there once the clock moves on from the new place
        let moving = await wait(120) { p.time > target + 2 && !p.buffering }
        mark("seek", ["target": target, "arrived": arrived, "playingAgain": moving,
                      "secondsToPicture": (Date().timeIntervalSince(asked) * 10).rounded() / 10,
                      "time": p.time, "paused": p.paused, "buffering": p.buffering,
                      "framesDrawnBefore": framesBefore, "framesDrawnAfter": p.mpv?.framesDrawn ?? -1])
        // pause holds the clock
        p.togglePause()
        try? await Task.sleep(for: .seconds(1))
        let held = p.time
        try? await Task.sleep(for: .seconds(2))
        mark("pause", ["held": abs(p.time - held) < 0.2, "paused": p.paused, "toolbarHidden": app.mainWindow?.toolbar?.isVisible == false,
                       "mpv": p.diagnostics()])
        await shot("em-pausa")
        p.togglePause()
        await hold()
        // closing saves the place and drops the stream
        let key = p.request.key
        app.closePlayer()
        try? await Task.sleep(for: .seconds(2))
        app.library.flush()
        let status = try? await app.engine.streamStatus()
        mark("closed", ["player": app.player == nil, "savedPosition": app.library.state.progress[key]?.position ?? -1,
                        "streamGone": status == nil])
    }

    static func stamp(_ s: Int) -> String {
        String(format: "%02d:%02d:%02d,000", s / 3600, (s % 3600) / 60, s % 60)
    }
}
