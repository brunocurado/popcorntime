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

    // MARK: scenarios

    static func ui() async {
        let app = appModel
        let lib = app.library.state
        report["library"] = ["progress": lib.progress.count, "watchlist": lib.watchlist.count, "favorites": lib.favorites.count, "imported": app.library.imported]
        let loaded = await wait(25) { !app.movies.items.isEmpty }
        mark("movies", ["loaded": loaded, "count": app.movies.items.count, "total": app.movies.total, "error": app.movies.error ?? ""])
        switch env["PT_OPEN"] ?? "none" {
        case "movie":
            if let m = app.movies.items.first {
                app.path = [.movie(m)]
                mark("opened movie", ["title": m.title])
            }
        case "series":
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
