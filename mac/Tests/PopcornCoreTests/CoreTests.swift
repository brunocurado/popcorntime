import Foundation
import Testing
@testable import PopcornCore

// MARK: - pick (ported from the web app's pick.test.ts: same cases, same answers)

private func c(_ hash: String = UUID().uuidString, title: String = "Movie 2020 1080p WEB x264", quality: String = "1080p",
               seeds: Int = 50, size: String = "2.1 GB", source: String = "Torrentio · 1337x",
               fileIdx: Int? = nil, fileName: String? = nil) -> Candidate {
    Candidate(hash: hash, title: title, quality: quality, seeds: seeds, size: size, source: source, fileIdx: fileIdx, fileName: fileName)
}

@Suite struct PickTests {
    @Test func readsTheUnitsTheSourcesPrint() {
        #expect(abs(Pick.parseSize("1.85 GB")! - 1.85 * 1_073_741_824) < 1)
        #expect(Pick.parseSize("700 MB") == Double(700 * 1_048_576))
        #expect(abs(Pick.parseSize("5,6 GiB")! - 5.6 * 1_073_741_824) < 1)
        #expect(Pick.parseSize("?") == nil)
    }

    @Test func neverAutoPicksCamsRemuxes3DHugeFilesOrDeadTorrents() {
        #expect(Pick.score(c(title: "Movie 2020 HDCAM x264")) == nil)
        #expect(Pick.score(c(title: "Movie 2020 1080p BluRay REMUX AVC")) == nil)
        #expect(Pick.score(c(title: "Movie 3D", quality: "3D")) == nil)
        #expect(Pick.score(c(size: "35.09 GB")) == nil)
        #expect(Pick.score(c(seeds: 0)) == nil)
    }

    @Test func prefersAHealthy1080pOverAHugeSeeded4KAndDolbyVisionOnly() {
        let best = Pick.best([
            c("a", title: "Movie 2160p WEB HEVC", quality: "4k", seeds: 400, size: "7.9 GB"),
            c("b", title: "Movie 1080p WEB DV HEVC", seeds: 300),
            c("c", title: "Movie 1080p WEB x264", seeds: 120),
            c("d", title: "Movie 720p WEB x264", quality: "720p", seeds: 150),
        ])
        #expect(best?.hash == "c")
    }

    @Test func givesYtsTheEdgeAtSimilarHealth() {
        let best = Pick.best([
            c("x", seeds: 90, source: "Torrentio · RARBG"),
            c("y", title: "Movie 1080p bluray x264", seeds: 80, source: "YTS"),
        ])
        #expect(best?.hash == "y")
    }

    @Test func forEpisodesKeepsOnlyFilesThatAreThatEpisode() {
        let ranked = Pick.rank([
            c("pack-nohint", title: "Show S01 1080p", seeds: 500),
            c("pack-hint", title: "Show S01 1080p", seeds: 200, fileIdx: 1, fileName: "Show.S01E02.1080p.mkv"),
            c("single", title: "Show S01E02 1080p WEB x264", seeds: 100),
            c("other", title: "Show S01E20 1080p WEB x264", seeds: 900),
        ], episode: EpisodeRef(season: 1, episode: 2)).map(\.hash)
        #expect(!ranked.contains("pack-nohint"))
        #expect(!ranked.contains("other"))
        // both are that episode; its own torrent goes first (a pack's pieces are
        // bigger, so it takes longer to show the first frame)
        #expect(ranked == ["single", "pack-hint"])
    }

    @Test func forAnEpisodePrefersASmallFileOverABigOneWithMoreSeeds() {
        let best = Pick.best([
            c("big", title: "MobLand S02E01 1080p WEB H264-POKE", seeds: 300, size: "3.67 GB"),
            c("small", title: "MobLand S02E01 1080p WEB x265-ELiTE", seeds: 80, size: "612 MB"),
            c("tiny-dead", title: "MobLand S02E01 720p x264", seeds: 1, size: "450 MB"),
        ], episode: EpisodeRef(season: 2, episode: 1))
        #expect(best?.hash == "small")
    }

    @Test func returnsNothingWhenNothingQualifies() {
        #expect(Pick.best([c(seeds: 0)]) == nil)
    }

    @Test func trustsTheTrackersOverStalePublishedSeeds() async {
        let list = [
            c("stale", title: "Westworld S01E02 1080p x265", seeds: 368, size: "900 MB"),
            c("alive", title: "Westworld S01E02 1080p x265", seeds: 40, size: "900 MB"),
            c("dead", title: "Westworld S01E02 720p x264", seeds: 90, size: "700 MB"),
        ]
        let ranked = await Pick.rankLive(list, episode: EpisodeRef(season: 1, episode: 2)) { hashes in
            #expect(hashes.sorted() == ["alive", "dead", "stale"])
            return [
                TorrentHealth(hash: "stale", seeds: 4, leechers: 1, trackers: 3),
                TorrentHealth(hash: "alive", seeds: 210, leechers: 120, trackers: 5),
                TorrentHealth(hash: "dead", seeds: 0, leechers: 6, trackers: 4),
            ]
        }
        #expect(ranked.map(\.hash) == ["alive", "stale"])
        #expect(ranked.first?.seeds == 210)
        #expect(ranked.first?.leechers == 120)
        #expect(ranked.first?.live == true)
    }

    @Test func keepsThePublishedOrderWhenTheTrackersDoNotAnswerInTime() async {
        let list = [c("a", title: "X 1080p", seeds: 50, size: "1 GB"), c("b", title: "X 1080p", seeds: 10, size: "1 GB")]
        let ranked = await Pick.rankLive(list, timeout: 0.05) { _ in
            try await Task.sleep(for: .seconds(30))
            return []
        }
        #expect(ranked.map(\.hash) == ["a", "b"])
        #expect(ranked.first?.live == false)
    }

    @Test func buildsUpToThreeSourcesWithTheEpisodeInTheHint() async {
        let ranked = (1...5).map { c("h\($0)", title: "Show S01E02 1080p", seeds: 10 * $0, size: "900 MB") }
        let sources = await Pick.playSources(ranked, episode: EpisodeRef(season: 1, episode: 2)) { hash, _ in
            if hash == "h2" { throw EngineError("no magnet") }
            return "magnet:?xt=urn:btih:\(hash)"
        }
        #expect(sources.map(\.magnet) == ["magnet:?xt=urn:btih:h1", "magnet:?xt=urn:btih:h3"])
        #expect(sources.first?.hint?.season == 1)
        #expect(sources.first?.hint?.episode == 2)
        #expect(sources.first?.label == "1080p · 10 seeds · 900 MB · Torrentio · 1337x")
    }
}

// MARK: - library

private func entry(_ key: String = "movie:tt1", kind: WatchKind = .movie, imdb: String = "tt1",
                   season: Int? = nil, episode: Int? = nil, position: Double = 600, duration: Double = 6000) -> ProgressEntry {
    ProgressEntry(key: key, kind: kind, imdb: imdb, title: "Film", season: season, episode: episode,
                  magnet: "magnet:?xt=urn:btih:a", position: position, duration: duration)
}

@Suite struct PackTests {
    private let ep = EpisodeRef(season: 2, episode: 3)

    private func source(_ title: String, file: String?, seeds: Int, size: String) -> Candidate {
        Candidate(hash: String(title.hashValue), title: title, quality: "1080p", seeds: seeds, size: size, source: "Torrentio",
                  fileIdx: file == nil ? nil : 3, fileName: file, live: true)
    }

    @Test func aSeasonPackBeatsACompleteSeriesPackWithThreeTimesTheSeeds() {
        // what the trackers said for Westworld S02E03 on 15-Dec-2026: the complete-series
        // pack (32 MB pieces) was picked and took 70 s to open
        let series = source("Westworld (Complete Series) - Season 1 to 4 - Mp4 x264 AC3", file: "Westworld S02E03.mp4", seeds: 186, size: "1.74 GB")
        let season = source("Westworld.S02.1080p.BluRay.x265-RARBG", file: "Westworld.S02E03.1080p.BluRay.x265-RARBG.mp4", seeds: 56, size: "926.24 MB")
        #expect(Pick.best([series, season], episode: ep)?.title == season.title)
    }

    @Test func theEpisodesOwnTorrentBeatsASeasonPackAtSimilarHealth() {
        let single = source("Westworld S02E03 1080p AMZN WEB-DL HEVC x265-GIRAYS", file: nil, seeds: 50, size: "1 GB")
        let season = source("Westworld.S02.1080p.BluRay.x265-RARBG", file: "Westworld.S02E03.1080p.BluRay.x265-RARBG.mp4", seeds: 56, size: "926.24 MB")
        #expect(Pick.best([season, single], episode: ep)?.title == single.title)
    }

    @Test func aPackStillWinsWhenNothingElseIsAlive() {
        let single = source("Westworld S02E03 720p WEB H264-DEFLATE", file: nil, seeds: 1, size: "1.7 GB")
        let series = source("Westworld (2016) S01-S04 (1080p BluRay x265)", file: "Westworld (2016) - S02E03.mkv", seeds: 51, size: "1.2 GB")
        #expect(Pick.best([single, series], episode: ep)?.title == series.title)
    }

    @Test func knowsAPackOfSeveralSeasonsByItsName() {
        for name in ["Westworld (Complete Series) - Season 1 to 4", "Westworld (2016) S01-S04 (1080p)", "Westworld S01 - S04", "Show Seasons 1-3 1080p",
                     "Westworld: Dove Tutto È Concesso - Stagione 01-04", "Мир дикого Запада / Westworld / Сезон: 1-4 из 4"] {
            #expect(Pick.matches(Pick.severalSeasons, name), "\(name)")
        }
        for name in ["Westworld.S02.1080p.BluRay.x265-RARBG", "Westworld Season 2 Complete 720p", "Westworld S02E03 1080p", "Мир Дикого запада / Сезон: 2 / Серии: 1-10"] {
            #expect(!Pick.matches(Pick.severalSeasons, name), "\(name)")
        }
    }
}

@Suite struct AheadTests {
    private let pack = PlaySource(magnet: "magnet:?xt=urn:btih:416D283A7B1F5AA9346F684446899213E577BEA4&dn=Show.S02", hint: FileHint(fileIdx: 25), label: "pack")
    private let single = PlaySource(magnet: "magnet:?xt=urn:btih:1111111111111111111111111111111111111111&dn=Show.S02E05", label: "single")
    private let other = PlaySource(magnet: "magnet:?xt=urn:btih:2222222222222222222222222222222222222222&dn=Show.S02E05.b", label: "other")

    @Test func theNextEpisodeOfASeasonPackIsFetchedFromAnotherTorrent() {
        // Westworld S02E04 playing from the season pack: S02E05's best source is that same torrent
        let order = Pick.aheadOrder([pack, single, other], playing: "416d283a7b1f5aa9346f684446899213e577bea4")
        #expect(order?.map(\.label) == ["single", "pack", "other"])
    }

    @Test func anotherTorrentPlayingLeavesTheOrderAlone() {
        #expect(Pick.aheadOrder([pack, single], playing: "9f234a83ffffffffffffffffffffffffffffffff")?.map(\.label) == ["pack", "single"])
        #expect(Pick.aheadOrder([pack, single], playing: "")?.map(\.label) == ["pack", "single"])
    }

    @Test func nothingToFetchWhenThePackPlayingIsAllThereIs() {
        #expect(Pick.aheadOrder([pack], playing: "416d283a7b1f5aa9346f684446899213e577bea4") == nil)
        #expect(Pick.aheadOrder([], playing: "") == nil)
    }
}

@Suite struct LibraryTests {
    @Test func resumesOnlyBetweenOneMinuteAnd92Percent() {
        var lib = LibraryState()
        lib.saveProgress(entry(position: 30), now: 1)
        #expect(lib.resumePosition("movie:tt1") == 0)
        lib.saveProgress(entry(position: 600), now: 2)
        #expect(lib.resumePosition("movie:tt1") == 600)
        lib.saveProgress(entry(position: 5600), now: 3)
        #expect(lib.isWatched("movie:tt1"))
        #expect(lib.resumePosition("movie:tt1") == 0)
    }

    @Test func listsOneEntryPerShowNewestFirst() {
        var lib = LibraryState()
        lib.saveProgress(entry("ep:tt9:1:1", kind: .episode, imdb: "tt9", season: 1, episode: 1), now: 1000)
        lib.saveProgress(entry("ep:tt9:1:2", kind: .episode, imdb: "tt9", season: 1, episode: 2), now: 2000)
        lib.saveProgress(entry("movie:tt5", imdb: "tt5"), now: 3000)
        #expect(lib.continueWatching(.episode).map(\.key) == ["ep:tt9:1:2"])
        #expect(lib.continueWatching().map(\.key) == ["movie:tt5", "ep:tt9:1:2"])
        #expect(lib.lastEpisode("tt9")?.episode == 2)
    }

    @Test func marksSeenByHandAndBack() {
        var lib = LibraryState()
        let key = LibraryState.episodeKey("tt9", 1, 3)
        #expect(!lib.isWatched(key))
        lib.setWatched(key, true)
        #expect(lib.isWatched(key))
        // an episode in progress, then marked seen: leaves "Continuar a ver"
        lib.saveProgress(entry("ep:tt9:1:4", kind: .episode, imdb: "tt9", season: 1, episode: 4), now: 10)
        #expect(lib.continueWatching(.episode).count == 1)
        lib.setWatched("ep:tt9:1:4", true)
        #expect(lib.continueWatching(.episode).isEmpty)
        #expect(lib.resumePosition("ep:tt9:1:4") == 0)
    }

    @Test func notSeenBeatsTheAutomaticMarkAndStartsOver() {
        var lib = LibraryState()
        lib.saveProgress(entry(position: 5900), now: 1)
        #expect(lib.isWatched("movie:tt1"))
        lib.setWatched("movie:tt1", false)
        #expect(!lib.isWatched("movie:tt1"))
        #expect(lib.resumePosition("movie:tt1") == 0)
        #expect(lib.progress["movie:tt1"] == nil)
        // watched through again: seen once more, without touching the button
        lib.saveProgress(entry(position: 5900), now: 2)
        #expect(lib.isWatched("movie:tt1"))
    }

    @Test func marksAWholeSeasonAndFindsTheNextEpisode() {
        var lib = LibraryState()
        let eps = (1...4).map { Episode(season: 1, episode: $0) } + [Episode(season: 0, episode: 1)]
        lib.setWatched(imdb: "tt9", episodes: [EpisodeRef(season: 1, episode: 1), EpisodeRef(season: 1, episode: 2)], true)
        #expect(lib.nextUnwatched("tt9", in: eps)?.episode == 3)
        lib.setWatched(imdb: "tt9", episodes: eps.filter { $0.season == 1 }.map { EpisodeRef(season: $0.season, episode: $0.episode) }, true)
        #expect(lib.nextUnwatched("tt9", in: eps) == nil)
    }

    @Test func favouritesAndWatchlistAreSeparateLists() {
        var lib = LibraryState()
        let bb = SavedTitle(kind: .series, imdb: "tt0903747", title: "Breaking Bad")
        lib.toggleFavorite(bb, now: 5)
        #expect(lib.isFavorite("tt0903747"))
        #expect(!lib.inWatchlist("tt0903747"))
        lib.toggleWatchlist(bb, now: 6)
        lib.toggleFavorite(bb, now: 7)
        #expect(!lib.isFavorite("tt0903747"))
        #expect(lib.inWatchlist("tt0903747"))
    }

    @Test func readsTheOldAppsLibraryAndSurvivesARoundTrip() throws {
        // exactly the shape the web app wrote to localStorage
        let old = #"""
        {"progress":{"ep:tt0475784:1:1":{"key":"ep:tt0475784:1:1","kind":"episode","imdb":"tt0475784","title":"Westworld · S01E01 · The Original","poster":"https://x/p","showTitle":"Westworld","season":1,"episode":1,"episodeTitle":"The Original","magnet":"magnet:?xt=urn:btih:d1","hint":{"file_idx":0,"file_name":"Westworld.S01E01.mkv","season":1,"episode":1},"position":2181.05,"duration":4000,"updatedAt":1796149447926}},
         "watchlist":[{"kind":"series","imdb":"tt0475784","title":"Westworld","poster":"https://x/p","year":"2016–2022","addedAt":1796595575913}]}
        """#
        let lib = try JSONDecoder().decode(LibraryState.self, from: Data(old.utf8))
        #expect(lib.progress["ep:tt0475784:1:1"]?.hint?.fileName == "Westworld.S01E01.mkv")
        #expect(lib.resumePosition("ep:tt0475784:1:1") == 2181.05)
        #expect(lib.watchlist.first?.year == "2016–2022")
        #expect(lib.favorites.isEmpty)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pt-lib-\(UUID().uuidString)/library.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var changed = lib
        changed.setWatched("ep:tt0475784:1:2", true)
        try LibraryFile.save(changed, to: url)
        #expect(LibraryFile.load(url) == changed)
    }

    @Test func formatsClockTimes() {
        #expect(Clock.format(754) == "12:34")
        #expect(Clock.format(3725) == "1:02:05")
    }
}

// MARK: - subtitles text, genres

@Suite struct TextTests {
    @Test func parsesWebVttCues() {
        let cues = Vtt.parse("WEBVTT\n\n1\n00:00:01.500 --> 00:00:04.000 line:90%\nOlá\nmundo\n\n00:01:05,250 --> 01:00:00.000\nFim\n")
        #expect(cues.count == 2)
        #expect(cues[0] == Cue(start: 1.5, end: 4, text: "Olá\nmundo"))
        #expect(cues[1].start == 65.25)
        #expect(cues[1].end == 3600)
    }

    @Test func convertsSrtToVtt() {
        let vtt = Vtt.fromSrt("\u{FEFF}1\r\n00:00:01,000 --> 00:00:02,000\r\nUm, dois\r\n")
        #expect(vtt.hasPrefix("WEBVTT\n\n"))
        #expect(vtt.contains("00:00:01.000 --> 00:00:02.000"))
        #expect(vtt.contains("Um, dois")) // commas in the text stay
        #expect(Vtt.parse(vtt).count == 1)
    }

    @Test func showsGenresInPortuguese() {
        #expect(Genres.label("Sci-Fi") == "Ficção científica")
        #expect(Genres.label("Action") == "Ação")
        #expect(Genres.label("Anime") == "Anime")
    }

    @Test func seasonsComeInOrderWithSpecialsLast() {
        let d = SeriesDetail(id: "tt1", name: "X", poster: "", background: "", description: "", year: "", rating: "", runtime: "",
                             genres: [], trailer: "", episodes: [Episode(season: 0, episode: 1), Episode(season: 2, episode: 1), Episode(season: 1, episode: 1)])
        #expect(d.seasons == [1, 2, 0])
    }
}

// MARK: - giving up on a source

@Suite struct StreamWatchTests {
    /// 1 GB episode of 45 min: needs ~398 KB/s
    private func run(_ w: inout StreamWatch, from: Double, to: Double, start: Double, rate: Double, ahead: Double) -> (StreamWatch.Verdict?, Double) {
        var bytes = start
        var t = from
        var last: StreamWatch.Verdict?
        while t <= to {
            last = w.feed(now: t, progressBytes: bytes, totalBytes: 1_073_741_824, ahead: ahead,
                          fileSize: 1_073_741_824, duration: 2700, episode: true)
            if last != nil { return (last, t) }
            bytes += rate
            t += 1
        }
        return (nil, bytes)
    }

    @Test func aHealthySourceIsLeftAlone() {
        var w = StreamWatch()
        #expect(run(&w, from: 0, to: 300, start: 0, rate: 2_000_000, ahead: 10).0 == nil)
    }

    @Test func aSlowSourceIsNamedAfterTheGraceWithItsNumbers() {
        var w = StreamWatch()
        let (v, at) = run(&w, from: 0, to: 120, start: 0, rate: 100_000, ahead: 10)
        guard case .slow(let speed, let need)? = v else { Issue.record("expected slow, got \(String(describing: v))"); return }
        #expect(at >= StreamWatch.grace)
        #expect(abs(speed - 100_000) < 5_000)
        #expect(abs(need - 1_073_741_824.0 / 2700) < 1)
    }

    @Test func slowIsForgivenWhileThereIsPlentyBuffered() {
        var w = StreamWatch()
        #expect(run(&w, from: 0, to: 120, start: 0, rate: 100_000, ahead: 200).0 == nil)
    }

    @Test func aSourceThatDriesUpMidFilmIsDeadOnceTheBufferRunsLow() {
        // what happened on 15-Dec: fine up to 68.5 %, then nobody left
        var w = StreamWatch()
        let (ok, bytes) = run(&w, from: 0, to: 600, start: 0, rate: 1_200_000, ahead: 120)
        #expect(ok == nil)
        // nothing comes in any more, but two minutes are buffered: keep watching
        let (waiting, _) = run(&w, from: 601, to: 660, start: bytes, rate: 0, ahead: 120)
        #expect(waiting == nil)
        // the buffer is nearly used up: now it is time to leave
        let (v, at) = run(&w, from: 661, to: 700, start: bytes, rate: 0, ahead: 30)
        guard case .dead(let seconds)? = v else { Issue.record("expected dead, got \(String(describing: v))"); return }
        #expect(at == 661)
        #expect(seconds >= 60)
    }

    @Test func theStartIsNotJudged() {
        // the engine fetches only the two ends of the file first: a few MB in
        // 40 s is by design, and says nothing about the source
        var w = StreamWatch()
        var bytes = 0.0
        for t in stride(from: 0.0, through: 40, by: 1) {
            bytes += 50_000
            #expect(w.feed(now: t, progressBytes: bytes, totalBytes: 1_073_741_824, ahead: 0, fileSize: 1_073_741_824,
                           duration: 0, episode: true, starting: true, loaded: false) == nil)
        }
        // the start is over and the source is good: still nothing, the grace counts from here
        let (v, _) = run(&w, from: 41, to: 120, start: bytes, rate: 2_000_000, ahead: 60)
        #expect(v == nil)
    }

    @Test func aStartThatStopsMovingIsDead() {
        var w = StreamWatch()
        var last: StreamWatch.Verdict?
        for t in stride(from: 0.0, through: 60, by: 1) {
            last = w.feed(now: t, progressBytes: 300_000, totalBytes: 1_073_741_824, ahead: 0, fileSize: 1_073_741_824,
                          duration: 0, episode: true, starting: true, loaded: false)
            if last != nil { break }
        }
        guard case .dead? = last else { Issue.record("expected dead, got \(String(describing: last))"); return }
    }

    @Test func beforeTheFilmIsOpenSlowWaitsAMinute() {
        // not open yet: the film's length is a guess, so the verdict waits for openGrace
        var w = StreamWatch()
        var bytes = 0.0
        var at: Double?
        for t in stride(from: 0.0, through: 120, by: 1) {
            bytes += 100_000
            if w.feed(now: t, progressBytes: bytes, totalBytes: 1_073_741_824, ahead: 0, fileSize: 1_073_741_824,
                      duration: 0, episode: true, starting: false, loaded: false) != nil { at = t; break }
        }
        #expect(at != nil && at! >= StreamWatch.openGrace)
    }

    @Test func aFinishedDownloadIsNeverDead() {
        var w = StreamWatch()
        _ = run(&w, from: 0, to: 30, start: 1_073_741_824, rate: 0, ahead: 5)
        #expect(run(&w, from: 31, to: 200, start: 1_073_741_824, rate: 0, ahead: 5).0 == nil)
    }
}

// MARK: - what stays on disk

@Suite struct CacheTests {
    private let gb = 1_073_741_824.0
    private let day = 86_400_000.0
    private let now = 1_800_000_000_000.0

    private func entry(_ key: String, _ id: String, daysAgo: Double = 0) -> CacheEntry {
        CacheEntry(key: key, id: id, magnet: "magnet:?xt=urn:btih:\(id)", used: now - daysAgo * day)
    }

    private func index(_ entries: [CacheEntry], limit: Double = 10) -> CacheIndex {
        var i = CacheIndex()
        i.limitGB = limit
        for e in entries.reversed() { i.entries.insert(e, at: 0) }
        return i
    }

    @Test func keepsTheEpisodeHalfSeenAndTheNextOne() {
        let kept = [KeptFile(id: "a", onDisk: gb), KeptFile(id: "b", onDisk: gb)]
        let i = index([entry("ep:tt1:1:1", "a"), entry("ep:tt1:1:2", "b")])
        #expect(CachePolicy.toDelete(kept: kept, index: i, watched: { _ in false }, protected: [], now: now).isEmpty)
    }

    @Test func seenEpisodesGoButNotTheOnePlaying() {
        let kept = [KeptFile(id: "a", onDisk: gb), KeptFile(id: "b", onDisk: gb), KeptFile(id: "c", onDisk: gb)]
        let i = index([entry("ep:tt1:1:1", "a"), entry("ep:tt1:1:2", "b"), entry("ep:tt1:1:3", "c")])
        let seen: Set<String> = ["ep:tt1:1:1", "ep:tt1:1:2"]
        // b is seen but still on screen (the credits): it stays for now
        #expect(CachePolicy.toDelete(kept: kept, index: i, watched: seen.contains, protected: ["b"], now: now) == ["a"])
    }

    @Test func aSeasonPackGoesOnlyWhenEveryEpisodeFromItIsSeen() {
        let kept = [KeptFile(id: "pack", onDisk: 3 * gb)]
        let i = index([entry("ep:tt1:1:1", "pack"), entry("ep:tt1:1:2", "pack")])
        #expect(CachePolicy.toDelete(kept: kept, index: i, watched: { $0 == "ep:tt1:1:1" }, protected: [], now: now).isEmpty)
        #expect(CachePolicy.toDelete(kept: kept, index: i, watched: { _ in true }, protected: [], now: now) == ["pack"])
    }

    @Test func leftoversTheAppDoesNotKnowGo() {
        let kept = [KeptFile(id: "old-source", onDisk: gb), KeptFile(id: "a", onDisk: gb)]
        let i = index([entry("movie:tt9", "a")])
        #expect(CachePolicy.toDelete(kept: kept, index: i, watched: { _ in false }, protected: [], now: now) == ["old-source"])
    }

    @Test func untouchedForAMonthGoes() {
        let kept = [KeptFile(id: "a", onDisk: gb), KeptFile(id: "b", onDisk: gb)]
        let i = index([entry("movie:tt1", "a", daysAgo: 31), entry("movie:tt2", "b", daysAgo: 29)])
        #expect(CachePolicy.toDelete(kept: kept, index: i, watched: { _ in false }, protected: [], now: now) == ["a"])
    }

    @Test func aboveTheLimitTheLeastRecentlyUsedGoFirst() {
        let kept = [KeptFile(id: "a", onDisk: 4 * gb), KeptFile(id: "b", onDisk: 4 * gb), KeptFile(id: "c", onDisk: 4 * gb)]
        let i = index([entry("movie:tt1", "a", daysAgo: 3), entry("movie:tt2", "b", daysAgo: 1), entry("movie:tt3", "c", daysAgo: 2)], limit: 10)
        #expect(CachePolicy.toDelete(kept: kept, index: i, watched: { _ in false }, protected: [], now: now) == ["a"])
        // the oldest is the one playing: the next oldest pays instead
        #expect(CachePolicy.toDelete(kept: kept, index: i, watched: { _ in false }, protected: ["a"], now: now) == ["c"])
    }

    @Test func aLimitOfZeroKeepsNothingButWhatIsInUse() {
        let kept = [KeptFile(id: "a", onDisk: gb), KeptFile(id: "b", onDisk: gb, active: true)]
        let i = index([entry("movie:tt1", "a"), entry("movie:tt2", "b")], limit: 0)
        #expect(CachePolicy.toDelete(kept: kept, index: i, watched: { _ in false }, protected: [], now: now) == ["a"])
    }

    @Test func remembersTwoSourcesPerTitleNewestFirst() {
        var i = CacheIndex()
        i.touch(entry("ep:tt1:1:1", "a", daysAgo: 3))
        i.touch(entry("ep:tt1:1:1", "b", daysAgo: 2))
        i.touch(entry("ep:tt1:1:1", "c", daysAgo: 1))
        i.touch(entry("ep:tt1:1:2", "d"))
        #expect(i.entries(for: "ep:tt1:1:1").map(\.id) == ["c", "b"])
        i.touch(entry("ep:tt1:1:1", "b")) // played again: it moves to the front, nothing is lost
        #expect(i.entries(for: "ep:tt1:1:1").map(\.id) == ["b", "c"])
        #expect(i.entries(for: "ep:tt1:1:2").map(\.id) == ["d"])
    }

    @Test func theIndexSurvivesItsFileAndOldFilesWithoutALimit() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pt-cache-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var i = CacheIndex()
        i.limitGB = 25
        i.touch(CacheEntry(key: "ep:tt1:1:1", id: "a", magnet: "magnet:?xt=urn:btih:a", hint: FileHint(fileIdx: 2, season: 1, episode: 1), label: "1080p", title: "Show S01E01", used: now))
        try CacheFile.save(i, to: url)
        #expect(CacheFile.load(url) == i)
        try Data(#"{"entries":[]}"#.utf8).write(to: url)
        #expect(CacheFile.load(url).limitGB == CacheIndex.defaultLimitGB)
        #expect(CacheFile.load(url.appendingPathExtension("missing")) == CacheIndex())
    }
}

// MARK: - the catalogue

@Suite struct CatalogueTests {
    private func movie(_ extra: String) throws -> YtsMovie {
        let json = """
        {"id":1,"imdb_code":"tt4154756","title":"T","title_long":"T (2018)","year":2018,"rating":8.4,"runtime":149,"genres":[],"summary":"",
         "description_full":"","description_intro":"","synopsis":"","yt_trailer_code":"","mpa_rating":"",
         "background_image":"https://yts/bg.jpg","background_image_original":"https://yts/bg-original.jpg",
         "small_cover_image":"","medium_cover_image":"","large_cover_image":"","torrents":[],"like_count":0,"download_count":0,
         "medium_screenshot_image1":"","medium_screenshot_image2":"","medium_screenshot_image3":"",
         "large_screenshot_image1":"https://yts/shot1.jpg","large_screenshot_image2":"","large_screenshot_image3":"","cast":[]\(extra)}
        """
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return try d.decode(YtsMovie.self, from: Data(json.utf8))
    }

    @Test func theWidePictureIsTheSharpestKnownWithTheCataloguesOwnLast() throws {
        let m = try movie("")
        #expect(m.backdrops == ["https://images.metahub.space/background/medium/tt4154756/img", "https://yts/shot1.jpg",
                                "https://yts/bg-original.jpg", "https://yts/bg.jpg"])
    }

    @Test func indianCinemaIsKnownByTheFilmsLanguage() throws {
        for code in ["hi", "ta", "te", "ml", "kn", "bn", "mr", "pa", "HI"] {
            #expect(IndianCinema.includes(try movie(#","language":"\#(code)""#)), "\(code)")
        }
        for code in ["en", "fr", "ja", "ko", "pt", "es", ""] {
            #expect(!IndianCinema.includes(try movie(#","language":"\#(code)""#)), "\(code)")
        }
        // a catalogue entry without the field is never hidden
        #expect(!IndianCinema.includes(try movie("")))
    }
}

// MARK: - new episodes

@Suite struct NewEpisodeTests {
    private let day = 86_400_000.0
    private let now = 1_797_379_200_000.0 // 16-Dec-2026

    private func iso(daysAgo: Double) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: (now - daysAgo * day) / 1000))
    }

    private func watched(_ lib: inout LibraryState, _ imdb: String, _ s: Int, _ e: Int, daysAgo: Double, to position: Double = 3000) {
        lib.saveProgress(ProgressEntry(key: LibraryState.episodeKey(imdb, s, e), kind: .episode, imdb: imdb, title: "Show", season: s, episode: e,
                                       magnet: "magnet:?xt=urn:btih:x", position: position, duration: 3000), now: now - daysAgo * day)
    }

    @Test func anEpisodeOutSinceTheLastSittingIsNew() {
        var lib = LibraryState()
        watched(&lib, "tt1", 2, 4, daysAgo: 6)
        let eps = [Episode(season: 2, episode: 4, released: iso(daysAgo: 8)), Episode(season: 2, episode: 5, released: iso(daysAgo: 1)),
                   Episode(season: 2, episode: 6, released: iso(daysAgo: -6))]
        #expect(lib.newEpisodes(imdb: "tt1", episodes: eps, now: now).map(\.episode) == [5]) // 6 has not aired
    }

    @Test func catchingUpOnAnOldShowBringsNothing() {
        // Westworld's second season in 2026: the next episode exists, but it is not news
        var lib = LibraryState()
        watched(&lib, "tt0475784", 2, 2, daysAgo: 0.1)
        let eps = (1...10).map { Episode(season: 2, episode: $0, released: "2018-0\(4 + $0 / 5)-2\($0 % 9)T01:00:00.000Z") }
        #expect(lib.newEpisodes(imdb: "tt0475784", episodes: eps, now: now).isEmpty)
    }

    @Test func aFavouriteNeverWatchedShowsOnlyWhatCameOutLately() {
        var lib = LibraryState()
        lib.toggleFavorite(SavedTitle(kind: .series, imdb: "tt2", title: "Nova"), now: now)
        let eps = [Episode(season: 1, episode: 1, released: iso(daysAgo: 200)), Episode(season: 3, episode: 1, released: iso(daysAgo: 10)),
                   Episode(season: 3, episode: 2, released: iso(daysAgo: 3)), Episode(season: 0, episode: 1, released: iso(daysAgo: 2))]
        #expect(lib.newEpisodes(imdb: "tt2", episodes: eps, now: now).map(\.episode) == [1, 2]) // the special (season 0) is left out
        lib.setWatched(LibraryState.episodeKey("tt2", 3, 1), true)
        #expect(lib.newEpisodes(imdb: "tt2", episodes: eps, now: now).map(\.episode) == [2])
    }

    @Test func followsFavouritesWatchlistAndWhatWasWatchedLately() {
        var lib = LibraryState()
        lib.toggleFavorite(SavedTitle(kind: .series, imdb: "fav", title: "F"), now: now - 50 * day)
        lib.toggleWatchlist(SavedTitle(kind: .series, imdb: "later", title: "L"), now: now - 40 * day)
        lib.toggleFavorite(SavedTitle(kind: .movie, imdb: "film", title: "M"), now: now)
        watched(&lib, "recent", 1, 1, daysAgo: 2)
        watched(&lib, "dropped", 1, 1, daysAgo: 200)
        #expect(lib.followedShows(now: now) == ["recent", "later", "fav"])
    }

    @Test func readsTheCataloguesDates() {
        #expect(EpisodeDate.ms("2026-12-14T02:00:00.000Z") == 1_797_213_600_000)
        #expect(EpisodeDate.ms("2026-12-14T02:00:00Z") == 1_797_213_600_000)
        #expect(EpisodeDate.ms("") == nil)
        #expect(EpisodeDate.ms("em breve") == nil)
    }
}

// MARK: - a thin first answer, and subtitles that open with a recap (16-Dec-2026)

@Suite struct SecondLookTests {
    @Test func noPlayableSourceWithTenSeedsIsWorthASecondLook() {
        // what the evening of 16-Dec got first: 4, 3 and 6 seeds
        #expect(Pick.isThin([c(seeds: 4), c(seeds: 3), c(seeds: 6)]))
        #expect(Pick.isThin([]))
        #expect(!Pick.isThin([c(seeds: 4), c(seeds: 60)]))
        #expect(!Pick.isThin([c(seeds: 60), c(seeds: 3)]))
        // a healthy one too far down to be played does not count
        #expect(Pick.isThin([c(seeds: 4), c(seeds: 3), c(seeds: 6), c(seeds: 60)]))
    }

    @Test func twoAnswersBecomeOneListWithEachTorrentOnce() {
        let got = Pick.merged([c("AAA", seeds: 4), c("bbb", seeds: 3)], [c("aaa", seeds: 99), c("ccc", seeds: 60)])
        #expect(got.map(\.hash) == ["AAA", "bbb", "ccc"])
        #expect(got[0].seeds == 4)
    }
}

@Suite struct RecapTests {
    private func cues(_ lines: [(Double, String)]) -> [Cue] {
        lines.map { Cue(start: $0.0, end: $0.0 + 2, text: $0.1) }
    }

    @Test func aSubtitleThatOpensWithARecapIsRecognised() {
        // the first lines of the subtitles the app kept for Westworld S02E03 and S02E05
        #expect(Vtt.opensWithRecap(cues([(0.003, "<i>Anteriormente em Westworld...</i>"), (3.208, "Ficaste à minha espera, papá?")])))
        #expect(Vtt.opensWithRecap(cues([(0.461, "<i>Anteriormente em Westworld...</i>"), (11.102, "Com tantos bancos e comboios aqui\ne escolhes roubar-nos?")])))
        #expect(Vtt.opensWithRecap(cues([(1, "- Previously on Westworld..."), (4, "Bring her back online.")])))
        #expect(Vtt.opensWithRecap(cues([(2, "Legendas: alguém"), (5, "Nos episódios anteriores...")])))
    }

    @Test func ordinaryOpeningLinesAreNot() {
        // S02E04 as kept: the file's own lines, the first one four minutes in
        #expect(!Vtt.opensWithRecap(cues([(252.084, "<i>Tem uma visita, Sr. Delos.</i>"), (253.554, "<i>Posso mandá-lo entrar?</i>")])))
        // the word inside a line, or a recap line far into the film, is not an opening recap
        #expect(!Vtt.opensWithRecap(cues([(3, "Como eu disse anteriormente, não."), (6, "Está bem.")])))
        #expect(!Vtt.opensWithRecap(cues([(300, "Anteriormente em Westworld...")])))
        #expect(!Vtt.opensWithRecap([]))
    }
}
