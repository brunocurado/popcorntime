import AppKit
import CMpv
import Observation
import PopcornCore
import SwiftUI

/// One title playing: the torrent stream, the native picture (mpv), its
/// subtitles, where you are in it, and the rules that keep it going — a slow
/// or dead source is swapped for the next best one at the same second.
@MainActor @Observable
final class PlayerModel {
    /// Virtual track: the best English subtitle, translated to Portuguese on the Mac.
    static let translatedId = "tr-por"
    /// A subtitle file dropped onto the player.
    static let fileId = "file"

    /// subtitle sync: seconds of audio per window, windows at most, confidence floor (matches subsync.rs)
    static let syncWindow: Double = 300
    static let syncMaxWindows = 3
    /// A subtitle held back for the sync shows anyway after this long.
    static let holdSeconds: Double = 180
    static let syncConfidence: Double = 3
    static let offsetStep = 0.5
    static let hideControlsAfter: Double = 3
    static let nextCountdown = 10
    /// A translation lets the film start once this many lines are in…
    static let leadCues = 25
    /// …or this much film is covered from the start point.
    static let leadSeconds: Double = 120
    /// Never hold the film longer than this waiting for subtitles.
    static let maxWait: Double = 120
    /// Still looking for peers after this long → the next source.
    static let stuckConnecting: Double = 45

    private unowned let app: AppModel
    let mpv: PTMpvPlayer?
    private(set) var request: PlayRequest

    // the stream
    private(set) var sourceIdx = 0
    private(set) var info: StreamInfo?
    private(set) var status: StreamStatus?
    private(set) var error: String?
    private(set) var switchNote: String?

    // the picture
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var paused = true
    private(set) var buffering = false
    private(set) var cacheSeconds: Double = 0
    private(set) var volume: Double
    private(set) var muted = false
    private(set) var fileLoaded = false
    private(set) var ended = false
    /// where the scrubber is being dragged to, until mpv gets there
    var seekTarget: Double?
    /// the scrubber is held
    var scrubbing = false

    // subtitles
    private(set) var subs: [SubtitleTrack]?
    private(set) var subId = ""
    private(set) var subText: String?
    private(set) var subOwner = ""
    private(set) var subError: String?
    /// the list was asked with the file's own fingerprint
    private(set) var hashed = false
    private(set) var offset: Double = 0
    private(set) var autoOffset: Double = 0
    private(set) var syncNote: String?
    /// the subtitle is kept off the picture until the sync has measured it
    private(set) var subsHeld = false
    private(set) var translation: TranslationProgress?
    private(set) var translateNote: String?

    // the gate: playback waits for the subtitle (a little)
    private(set) var started = false
    private(set) var skipWait = false
    private(set) var waitedOut = false

    // the interface
    private(set) var chromeVisible = true
    private(set) var fullscreen = false
    private(set) var resumedAt: Double = 0
    private(set) var countdown: Int?
    private(set) var nextError: String?
    private(set) var findingNext = false
    /// a menu or popover of the player is open: the controls stay
    var pinned = false

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var currentStart: Double = 0
    @ObservationIgnored private var subsKey = ""
    @ObservationIgnored private var subAdded = false
    @ObservationIgnored private var subFile: URL
    @ObservationIgnored private var watch = StreamWatch()
    @ObservationIgnored private var findingSource = false
    @ObservationIgnored private var searches = 0
    @ObservationIgnored private var lastSearch = Date.distantPast
    @ObservationIgnored private var statusBusy = false
    /// the title whose next episode was already asked for ahead of time
    @ObservationIgnored private var aheadAsked = ""
    /// the torrent the subtitle shift in use was measured on ("" = not measured)
    @ObservationIgnored private var syncedFor = ""
    @ObservationIgnored private var holdTask: Task<Void, Never>?
    @ObservationIgnored private var heldSince = Date()
    @ObservationIgnored private var began = Date()
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var subsTask: Task<Void, Never>?
    @ObservationIgnored private var fetchTask: Task<Void, Never>?
    @ObservationIgnored private var translateTask: Task<Void, Never>?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var waitTask: Task<Void, Never>?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var noteTask: Task<Void, Never>?
    @ObservationIgnored private var resumeTask: Task<Void, Never>?
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init(request: PlayRequest, app: AppModel) {
        self.request = request
        self.app = app
        let saved = UserDefaults.standard.object(forKey: "pt.volume") as? Double
        volume = min(1, max(0, saved ?? 1))
        mpv = PTMpvPlayer()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("popcorntime-subs-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        subFile = dir.appendingPathComponent("legenda.vtt")
        if mpv == nil {
            error = "Falta o leitor de vídeo (mpv). No Terminal: brew install mpv"
        }
        if ProcessInfo.processInfo.environment["PT_MUTE"] != nil { muted = true } // tests play in silence
        installKeys()
        observeFullscreen()
        runLoop()
        begin(startAt: request.startAt)
        wake()
    }

    // MARK: what the interface reads

    var sources: [PlaySource] { request.sources }
    var current: PlaySource? { sources.indices.contains(sourceIdx) ? sources[sourceIdx] : sources.first }
    var hasReserve: Bool { sourceIdx < sources.count - 1 }
    var shownTime: Double { seekTarget ?? time }
    var canPlayHere: Bool { mpv != nil }
    var next: (show: SeriesDetail, episode: Episode)? { app.nextEpisode(after: request) }
    var nextLabel: String? {
        next.map { "\(Pick.episodeTag($0.episode.season, $0.episode.episode)) · \($0.episode.title)" }
    }
    var downloadedFraction: Double {
        guard let s = status, s.totalBytes > 0 else { return 0 }
        return min(1, s.progressBytes / s.totalBytes)
    }

    private var translationLead: Bool {
        guard let t = translation else { return false }
        return t.finished || t.error != nil || t.done >= min(Self.leadCues, t.total)
            || t.readyUntil >= currentStart + Self.leadSeconds
    }

    var subtitlesReady: Bool {
        guard let subs else { return false }
        if subs.isEmpty || subId.isEmpty { return true }
        // a translation kept from last time is all there already
        if subId == Self.translatedId { return translationLead || (translation == nil && subText != nil) }
        return subText != nil || subError != nil
    }

    /// What the wait screen says the app is doing about subtitles.
    var subtitleStep: String {
        if subs == nil { return "A procurar legendas…" }
        if subId == Self.translatedId {
            if let t = translation {
                return "A traduzir a legenda: \(min(t.done, Self.leadCues))/\(min(Self.leadCues, t.total)) falas"
            }
            return "A traduzir a legenda…"
        }
        return "A descarregar a legenda…"
    }

    var translationFraction: Double? {
        guard subId == Self.translatedId, let t = translation else { return nil }
        return min(1, Double(t.done) / Double(max(1, min(Self.leadCues, t.total))))
    }

    // MARK: the stream

    /// Start (or restart) the current source at `startAt` seconds.
    private func begin(startAt: Double) {
        generation += 1
        let gen = generation
        info = nil
        status = nil
        error = mpv == nil ? error : nil
        fileLoaded = false
        started = false
        ended = false
        subAdded = false
        buffering = false
        countdown = nil
        countdownTask?.cancel()
        currentStart = max(0, startAt)
        time = currentStart
        seekTarget = nil
        watch = StreamWatch()
        began = Date()
        _ = mpv?.setProperty("pause", to: "yes")
        guard let source = current else {
            error = "Este título não tem nenhuma fonte."
            return
        }
        AppLog.write("play", ["title": request.key, "source": "\(sourceIdx + 1)/\(sources.count)",
                              "torrent": AppLog.short(Self.infoHash(source.magnet)), "label": source.label, "at": startAt.rounded()])
        streamTask?.cancel()
        streamTask = Task { [engine = app.engine] in
            do {
                let i = try await engine.streamPlay(magnet: source.magnet, hint: source.hint, startAt: startAt)
                guard gen == self.generation, !self.closed else {
                    await engine.streamStop(torrentId: i.torrentId, keep: true)
                    return
                }
                self.info = i
                let torrent = i.key ?? ""
                AppLog.write("stream", ["torrent": AppLog.short(torrent), "file": i.fileName, "mb": (i.fileSize / 1_048_576).rounded(),
                                        "piece_kb": ((i.pieceBytes ?? 0) / 1024).rounded(), "engine": i.engine,
                                        "after_s": Date().timeIntervalSince(self.began)])
                // whatever was fetched ahead is this stream now, or was stopped by it
                self.app.ahead = nil
                self.app.cache.record(self.request, source: source, id: torrent)
                // the stream before this one is off: see what may be deleted
                self.app.cache.tidySoon()
                self.mpv?.load(i.url, start: self.currentStart)
                self.applyVolume()
                // subtitles belong to the title, not to the source: a switch keeps them
                if self.subsKey != self.request.key { self.loadSubtitles() }
            } catch {
                guard gen == self.generation, !self.closed else { return }
                let message = error.localizedDescription
                if message.contains("superseded") { return }
                AppLog.write("stream-failed", ["torrent": AppLog.short(Self.infoHash(source.magnet)), "why": message])
                self.leave("Esta fonte falhou", orFail: Self.friendly(message))
            }
        }
        connectTask?.cancel()
        connectTask = Task {
            try? await Task.sleep(for: .seconds(Self.stuckConnecting))
            guard !Task.isCancelled, gen == self.generation, self.info == nil, self.error == nil else { return }
            self.leave("Sem peers a responder ao fim de 45 s", orFail: nil)
        }
    }

    static func friendly(_ message: String) -> String {
        if message.contains("no metadata") || message.contains("no peers") {
            return "Esta fonte não respondeu: ninguém a está a partilhar agora. Escolhe outra em «Fontes»."
        }
        if message.contains("cache cap") { return "Este ficheiro é grande de mais (acima de 8 GB). Escolhe uma versão mais leve." }
        if message.contains("no file for") { return "Este torrent não tem o episódio pedido." }
        if message.contains("no video file") { return "Este torrent não tem nenhum vídeo." }
        return message
    }

    private func note(_ text: String, seconds: Double = 12) {
        switchNote = text
        noteTask?.cancel()
        noteTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self.switchNote = nil }
        }
    }

    /// Another release of the same film runs seconds apart: the measured
    /// subtitle shift belongs to the file it was measured on.
    private func forgetSync() {
        autoOffset = 0
        syncedFor = ""
        syncNote = nil
        syncTask?.cancel()
        hold(false, why: "source changed")
        applyDelay()
    }

    /// Go to the next source at the same second.
    func switchSource(_ why: String) {
        guard hasReserve else { return }
        let at = info != nil && fileLoaded ? time : currentStart
        persist()
        sourceIdx += 1
        let label = current?.label ?? ""
        note("\(why): a passar para \(label.isEmpty ? "a fonte seguinte" : label)")
        forgetSync()
        begin(startAt: at)
    }

    func useSource(_ index: Int) {
        guard sources.indices.contains(index), index != sourceIdx else { return }
        let at = info != nil && fileLoaded ? time : currentStart
        persist()
        sourceIdx = index
        switchNote = nil
        forgetSync()
        begin(startAt: at)
    }

    /// This source is no good (dead, failed, too slow): the next reserve, and
    /// with none left — a source picked by hand has none — look for fresh
    /// ones now and carry on from the same second. `orFail` is what to say
    /// when nothing can be found and the picture has nothing to show.
    private func leave(_ why: String, orFail failure: String?) {
        AppLog.write("leave-source", ["why": why, "torrent": AppLog.short(info?.key ?? Self.infoHash(current?.magnet ?? "")),
                                      "reserve": hasReserve, "after_s": Date().timeIntervalSince(began).rounded(),
                                      "loaded": fileLoaded, "at": time.rounded(), "ahead_s": cacheSeconds.rounded(),
                                      "mb": ((status?.progressBytes ?? 0) / 1_048_576).rounded(), "peers": status?.peers ?? -1])
        if hasReserve {
            switchSource(why)
            return
        }
        guard !findingSource else { return }
        guard searches < 3, Date().timeIntervalSince(lastSearch) > 60 else {
            if let failure, info == nil || !fileLoaded { error = failure }
            return
        }
        findingSource = true
        searches += 1
        lastSearch = Date()
        note("\(why): a procurar outra fonte…", seconds: 30)
        let gen = generation
        Task {
            let tried = Set(self.sources.compactMap { Self.infoHash($0.magnet) })
            let fresh = await self.app.moreSources(for: self.request, excluding: tried)
            self.findingSource = false
            guard !self.closed, gen == self.generation else { return }
            if fresh.isEmpty {
                if let failure, self.info == nil || !self.fileLoaded {
                    self.error = failure
                } else {
                    self.note("\(why). Não encontrei outra fonte com seeds agora.")
                }
                return
            }
            self.request.sources.append(contentsOf: fresh)
            self.switchSource(why)
        }
    }

    static func infoHash(_ magnet: String) -> String? { Pick.infoHash(magnet) }

    /// Another title in the same player (next episode).
    func replace(_ request: PlayRequest) {
        persist()
        self.request = request
        sourceIdx = 0
        nextError = nil
        findingNext = false
        resumedAt = 0
        begin(startAt: request.startAt)
        wake()
    }

    private func pollStatus() {
        guard !statusBusy, error == nil else { return }
        statusBusy = true
        let gen = generation
        Task { [engine = app.engine] in
            let s = try? await engine.streamStatus()
            self.statusBusy = false
            guard gen == self.generation, !self.closed, let s else { return }
            self.status = s
            self.judge(s)
            self.fetchAhead(s)
        }
    }

    /// Once this episode is all on disk, start on the next one: when its turn
    /// comes it opens at once instead of searching, connecting and buffering.
    private func fetchAhead(_ s: StreamStatus) {
        guard s.complete, app.cache.keeps, aheadAsked != request.key, info?.engine == "libtorrent", let n = next else { return }
        aheadAsked = request.key
        let nextKey = LibraryState.episodeKey(n.show.id, n.episode.season, n.episode.episode)
        guard app.ahead?.key != nextKey else { return }
        Task { [app] in
            do {
                var req = try await app.request(show: n.show.summary, episode: n.episode)
                guard !self.closed else { return }
                // A season pack holds the next episode in the torrent that is
                // playing, and the engine fetches one file per torrent: take the
                // best source that is another torrent, and put it first.
                guard let order = Pick.aheadOrder(req.sources, playing: self.info?.key ?? ""), let source = order.first else {
                    AppLog.write("fetch-ahead-failed", ["title": nextKey, "why": "its only source is the torrent that is playing"])
                    return
                }
                req.sources = order
                let a = try await app.engine.streamPrefetch(magnet: source.magnet, hint: source.hint)
                guard !self.closed else { return }
                app.ahead = AheadTitle(key: nextKey, id: a.key, request: req)
                app.cache.record(req, source: source, id: a.key)
                AppLog.write("fetch-ahead", ["title": nextKey, "torrent": AppLog.short(a.key), "file": a.fileName, "mb": (a.fileSize / 1_048_576).rounded(),
                                             "label": source.label])
            } catch {
                AppLog.write("fetch-ahead-failed", ["title": nextKey, "why": error.localizedDescription])
            }
        }
    }

    /// Is this source still worth keeping? (rules and numbers: StreamWatch)
    private func judge(_ s: StreamStatus) {
        guard let info, !findingSource else { return }
        let verdict = watch.feed(now: ProcessInfo.processInfo.systemUptime, progressBytes: s.progressBytes, totalBytes: s.totalBytes,
                                 ahead: cacheSeconds, fileSize: info.fileSize, duration: duration, episode: request.kind == .episode,
                                 starting: s.starting ?? false, loaded: fileLoaded)
        switch verdict {
        case .slow(let speed, let need):
            // a source chosen by hand is only left when it dies
            guard !request.manual else { return }
            leave("Fonte lenta (\(Fmt.speed(speed / 1_048_576)); este ficheiro precisa de ~\(Fmt.speed(need / 1_048_576)))", orFail: nil)
        case .dead:
            leave("Esta fonte ficou sem ninguém a partilhar", orFail: nil)
        case nil:
            break
        }
    }

    // MARK: the picture

    private struct Snapshot: Sendable {
        var path: String?
        var time, duration, cache, volume: Double?
        var paused = true, eof = false, buffering = false, muted = false
        var vid: String?
    }

    private nonisolated static func read(_ mpv: PTMpvPlayer) -> Snapshot {
        func num(_ name: String) -> Double? {
            guard let s = mpv.getProperty(name), let v = Double(s.trimmingCharacters(in: .whitespaces)), v.isFinite else { return nil }
            return v
        }
        func flag(_ name: String) -> Bool { mpv.getProperty(name) == "yes" }
        return Snapshot(path: mpv.getProperty("path"), time: num("time-pos"), duration: num("duration"),
                        cache: num("demuxer-cache-duration"), volume: num("volume"),
                        paused: flag("pause"), eof: flag("eof-reached"), buffering: flag("paused-for-cache"),
                        muted: flag("mute"), vid: mpv.getProperty("vid"))
    }

    private func runLoop() {
        loopTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self, !self.closed else { return }
                tick += 1
                if let mpv = self.mpv {
                    nonisolated(unsafe) let player = mpv
                    let snap = await Task.detached { Self.read(player) }.value
                    if self.closed { return }
                    self.apply(snap)
                }
                if tick % 5 == 0 { self.pollStatus() }
                if tick % 25 == 0, self.started, !self.paused { self.persist() }
            }
        }
    }

    private func apply(_ s: Snapshot) {
        guard let info else { return }
        // properties of the previous file linger for a moment after a new load
        let mine = s.path == info.url
        if mine, !fileLoaded, let d = s.duration, d > 0 {
            duration = d
            fileLoaded = true
            fileDidLoad()
        }
        guard mine, fileLoaded else { return }
        if let d = s.duration, d > 0 { duration = d }
        if let t = s.time {
            time = t
            if !scrubbing, let target = seekTarget, abs(t - target) < 1.5 { seekTarget = nil }
        }
        paused = s.paused
        buffering = s.buffering && started
        cacheSeconds = s.cache ?? 0
        muted = s.muted
        if s.vid == "no", error == nil {
            // mpv opened the file but found no picture (bad file / codec)
            if hasReserve { switchSource("O leitor não abriu este ficheiro") }
            else { error = "O leitor não conseguiu abrir a imagem deste ficheiro. Experimenta outra fonte ou o VLC." }
            return
        }
        if s.eof, !ended {
            ended = true
            didEnd()
        } else if !s.eof {
            ended = false
        }
        openGate()
    }

    private func fileDidLoad() {
        AppLog.write("file-open", ["after_s": Date().timeIntervalSince(began), "duration_s": duration.rounded(),
                                   "mb_in": ((status?.progressBytes ?? 0) / 1_048_576).rounded()])
        applySubtitle()
        if currentStart > 0, switchNote == nil, currentStart < duration - 5 {
            resumedAt = currentStart
            resumeTask?.cancel()
            resumeTask = Task {
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { self.resumedAt = 0 }
            }
        }
        if subText != nil { startSync() }
    }

    /// Let the film go once the subtitle is ready (or the wait is over).
    private func openGate() {
        guard fileLoaded, !started, subtitlesReady || waitedOut || skipWait else { return }
        started = true
        AppLog.write("playing", ["after_s": Date().timeIntervalSince(began), "subtitle": subId.isEmpty ? "-" : subId,
                                 "waited_out": waitedOut, "skipped_wait": skipWait])
        _ = mpv?.setProperty("pause", to: "no")
        wake()
    }

    func startNow() {
        skipWait = true
        openGate()
    }

    func togglePause() {
        guard started, let mpv else { return }
        if ended {
            seek(to: 0)
            _ = mpv.setProperty("pause", to: "no")
        } else {
            _ = mpv.setProperty("pause", to: paused ? "no" : "yes")
        }
        paused.toggle()
        wake()
    }

    func seek(to seconds: Double) {
        guard fileLoaded, let mpv else { return }
        let target = min(max(0, seconds), max(0, duration - 1))
        seekTarget = target
        time = target
        _ = mpv.command(["seek", String(format: "%.3f", target), "absolute"])
        wake()
    }

    func skip(_ delta: Double) {
        seek(to: shownTime + delta)
    }

    func startOver() {
        resumedAt = 0
        seek(to: 0)
    }

    private func applyVolume() {
        _ = mpv?.setProperty("volume", to: String(Int((volume * 100).rounded())))
        _ = mpv?.setProperty("mute", to: muted ? "yes" : "no")
    }

    func setVolume(_ v: Double) {
        volume = min(1, max(0, v))
        muted = volume == 0
        UserDefaults.standard.set(volume, forKey: "pt.volume")
        applyVolume()
        wake()
    }

    func toggleMute() {
        muted.toggle()
        applyVolume()
        wake()
    }

    private func didEnd() {
        persist(position: duration > 0 ? duration : time)
        guard next != nil else { return }
        countdown = Self.nextCountdown
        chromeVisible = true
        countdownTask?.cancel()
        countdownTask = Task {
            while let c = self.countdown, c > 0 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                self.countdown = c - 1
            }
            if !Task.isCancelled, self.countdown == 0 { self.playNext() }
        }
    }

    func cancelCountdown() {
        countdownTask?.cancel()
        countdown = nil
    }

    func playNext() {
        guard let n = next, !findingNext else { return }
        cancelCountdown()
        if let a = app.ahead, a.key == LibraryState.episodeKey(n.show.id, n.episode.season, n.episode.episode) {
            // fetched ahead while this one played: it is (partly) here already
            var req = a.request
            req.startAt = 0
            replace(req)
            return
        }
        findingNext = true
        nextError = nil
        Task {
            do {
                var req = try await self.app.request(show: n.show.summary, episode: n.episode)
                req.startAt = 0
                if !self.closed { self.replace(req) }
            } catch {
                self.findingNext = false
                self.nextError = error.localizedDescription
            }
        }
    }

    // MARK: where you are

    func persist(position: Double? = nil) {
        guard info != nil, fileLoaded else { return }
        let p = position ?? time
        guard p > 0, let source = current else { return }
        let r = request
        let entry = ProgressEntry(key: r.key, kind: r.kind, imdb: r.imdb, title: r.title, poster: r.poster,
                                  showTitle: r.showTitle, season: r.season, episode: r.episode, episodeTitle: r.episodeTitle,
                                  magnet: source.magnet, hint: source.hint, position: p, duration: duration)
        app.library.update { $0.saveProgress(entry, now: Clock.nowMs()) }
    }

    // MARK: subtitles

    private func loadSubtitles() {
        let key = request.key
        subsKey = key
        subs = nil
        subId = ""
        subError = nil
        translation = nil
        translateNote = nil
        waitedOut = false
        skipWait = false
        offset = 0
        autoOffset = 0
        syncNote = nil
        hold(false, why: "new title")
        setSubtitle(nil, owner: "")
        fetchTask?.cancel()
        translateTask?.cancel()
        syncTask?.cancel()
        waitTask?.cancel()
        waitTask = Task {
            try? await Task.sleep(for: .seconds(Self.maxWait))
            if !Task.isCancelled, self.subsKey == key { self.waitedOut = true; self.openGate() }
        }
        // the subtitle chosen last time for this title, kept with the film
        let restored = restoreSubtitle(key)
        subsTask?.cancel()
        if ProcessInfo.processInfo.environment["PT_NO_SUBS"] != nil {
            // self-tests on a swarm of one: no subtitle search on the internet
            if !restored { subs = []; openGate() }
            return
        }
        // asked now, with the stream up: the file's fingerprint goes along and
        // subtitles made for this very release come first
        subsTask = Task { [engine = app.engine, r = request] in
            let answer = try? await engine.subtitles(imdb: r.imdb, season: r.season, episode: r.episode)
            guard !Task.isCancelled, self.subsKey == key, !self.closed else { return }
            var list = answer?.tracks ?? []
            self.hashed = answer?.hashed ?? false
            let hasPt = list.contains { $0.lang == "por" || $0.lang == "pob" }
            if !hasPt, let english = list.first(where: { $0.lang == "eng" }) {
                list.insert(SubtitleTrack(id: Self.translatedId, lang: "por", label: "Português (traduzido do inglês)", url: english.url), at: 0)
            }
            if restored {
                // the list is for the menu only: what was chosen stays chosen
                if let mine = self.subs?.first(where: { $0.id == self.subId }), !list.contains(where: { $0.id == mine.id }) {
                    list.insert(mine, at: 0)
                }
                self.subs = list
                return
            }
            self.subs = list
            self.choose(list.first?.id ?? "", byViewer: false)
        }
    }

    /// Show at once what was chosen last time (no search, no download), with
    /// the shift measured then when the film is the same file.
    private func restoreSubtitle(_ key: String) -> Bool {
        guard app.cache.keeps, let k = SubtitleShelf.load(key) else { return false }
        if k.id.isEmpty {
            subs = [] // none was wanted
            AppLog.write("subtitle-kept", ["title": key, "id": "-"])
            openGate()
            return true
        }
        guard let vtt = k.vtt, !vtt.isEmpty else { return false }
        subs = [SubtitleTrack(id: k.id, lang: k.lang, label: k.label, url: k.url)]
        subId = k.id
        offset = k.manual
        let torrent = info?.key ?? ""
        let sameFile = !torrent.isEmpty && torrent == k.torrent
        if sameFile {
            autoOffset = k.auto
            syncedFor = torrent
        }
        setSubtitle(vtt, owner: k.id)
        AppLog.write("subtitle-kept", ["title": key, "id": k.id, "shift_s": sameFile ? k.auto : 0, "same_file": sameFile, "nudge_s": k.manual])
        openGate()
        return true
    }

    /// Keep what is chosen now (and how it is lined up) for next time.
    private func rememberSubtitle() {
        guard app.cache.keeps, subsKey == request.key else { return }
        // half a translation is not worth keeping
        if subId == Self.translatedId, let t = translation, !t.finished { return }
        let track = subs?.first { $0.id == subId }
        SubtitleShelf.save(KeptSubtitle(id: subId, lang: track?.lang ?? "", label: track?.label ?? (subId == Self.fileId ? "Ficheiro" : ""),
                                        url: track?.url ?? "", vtt: subId.isEmpty ? nil : subText,
                                        auto: autoOffset, torrent: syncedFor, manual: offset), for: request.key)
    }

    /// Pick a subtitle ("" = none). `byViewer`: a choice made in the menu,
    /// remembered even when it is "none".
    func choose(_ id: String, byViewer: Bool = true) {
        let wasTranslating = subId == Self.translatedId
        subId = id
        offset = 0
        autoOffset = 0
        syncedFor = ""
        syncNote = nil
        hold(false, why: "subtitle changed")
        subError = nil
        translateNote = nil
        translation = nil
        fetchTask?.cancel()
        translateTask?.cancel()
        syncTask?.cancel()
        if wasTranslating { Task { [engine = app.engine] in await engine.translateCancel() } }
        guard !id.isEmpty else {
            setSubtitle(nil, owner: "")
            if byViewer { rememberSubtitle() }
            openGate()
            return
        }
        guard let track = subs?.first(where: { $0.id == id }) else { return }
        if id == Self.translatedId {
            translate(track)
            return
        }
        fetchTask = Task { [engine = app.engine] in
            do {
                let vtt = try await engine.subtitleVtt(url: track.url)
                guard !Task.isCancelled, self.subId == id else { return }
                self.setSubtitle(vtt, owner: id)
                self.rememberSubtitle()
                self.startSync()
            } catch {
                guard !Task.isCancelled, self.subId == id else { return }
                self.subError = "Não deu para carregar essa legenda."
            }
            self.openGate()
        }
    }

    /// On-device translation of the English track, from the start point onward.
    private func translate(_ track: SubtitleTrack) {
        let startAt = fileLoaded ? time : currentStart
        translateTask = Task { [engine = app.engine] in
            let fallBack: @MainActor (String) -> Void = { why in self.fallBackToEnglish(why) }
            do {
                let job = try await engine.translateStart(url: track.url, startAt: startAt)
                var shown = -1
                var synced = false
                while !Task.isCancelled, self.subId == Self.translatedId, !self.closed {
                    if let p = try? await engine.translateProgress(job: job) {
                        guard !Task.isCancelled, self.subId == Self.translatedId else { return }
                        self.translation = p
                        if p.done > 0, p.done != shown {
                            shown = p.done
                            self.setSubtitle(p.vtt, owner: Self.translatedId)
                            if !synced { synced = true; self.startSync() }
                        }
                        if let e = p.error {
                            if p.done == 0 { fallBack(e) }
                            return
                        }
                        self.openGate()
                        if p.finished {
                            self.rememberSubtitle()
                            return
                        }
                    }
                    try? await Task.sleep(for: .seconds(2))
                }
            } catch {
                if !Task.isCancelled { fallBack(error.localizedDescription) }
            }
        }
    }

    private func fallBackToEnglish(_ why: String) {
        guard subId == Self.translatedId else { return }
        let english = subs?.first { $0.lang == "eng" }?.id ?? ""
        choose(english)
        translateNote = "Tradução indisponível: a usar inglês. \(why)"
    }

    /// A subtitle file dropped onto the player.
    func useFile(_ url: URL) {
        guard ["srt", "vtt"].contains(url.pathExtension.lowercased()),
              let data = try? Data(contentsOf: url) else { return }
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        choose("", byViewer: false)
        subId = Self.fileId
        setSubtitle(Vtt.fromSrt(text), owner: "file:\(url.lastPathComponent)")
        rememberSubtitle()
        startSync()
        openGate()
    }

    private func setSubtitle(_ text: String?, owner: String) {
        subText = text
        subOwner = owner
        if let text {
            try? text.write(to: subFile, atomically: true, encoding: .utf8)
        }
        applySubtitle()
    }

    /// Hand the subtitle to mpv, which draws it on the frame it belongs to.
    private func applySubtitle() {
        guard fileLoaded, let mpv else { return }
        if subText == nil {
            if subAdded { _ = mpv.command(["sub-remove"]) }
            subAdded = false
            return
        }
        if subAdded {
            _ = mpv.command(["sub-reload"])
        } else {
            subAdded = mpv.command(["sub-add", subFile.path, "select"]) >= 0
        }
        applyDelay()
    }

    private func applyDelay() {
        _ = mpv?.setProperty("sub-delay", to: String(format: "%.3f", offset + autoOffset))
    }

    /// Manual nudge, on top of the automatic sync.
    func nudge(_ delta: Double) {
        offset = ((offset + delta) * 10).rounded() / 10
        applyDelay()
        rememberSubtitle()
        wake()
    }

    func resetNudge() {
        offset = 0
        applyDelay()
        rememberSubtitle()
    }

    /// Keep the subtitle clear of the control bar while it shows.
    func liftSubtitles(above points: CGFloat, windowHeight: CGFloat) {
        guard windowHeight > 0 else { return }
        // sub-margin-y is measured on a 720-line picture
        let margin = max(36, Int((points / windowHeight * 720).rounded()))
        _ = mpv?.setProperty("sub-margin-y", to: String(margin))
    }

    /// Keep the subtitle off the picture (or let it back). A subtitle that
    /// opens with a recap sits a recap's length away from a file cut without
    /// one, and the measure takes as long as the first minutes take to arrive
    /// (95 s on 16-Dec-2026): until then it would show the wrong lines.
    private func hold(_ on: Bool, why: String) {
        guard on != subsHeld else { return }
        subsHeld = on
        holdTask?.cancel()
        _ = mpv?.setProperty("sub-visibility", to: on ? "no" : "yes")
        if on {
            heldSince = Date()
            AppLog.write("subtitle-hold", ["why": why])
            note("Legendas com resumo: ficam escondidas até acertarem pelo som deste ficheiro", seconds: 10)
            holdTask = Task {
                try? await Task.sleep(for: .seconds(Self.holdSeconds))
                if !Task.isCancelled { self.hold(false, why: "waited long enough") }
            }
        } else {
            AppLog.write("subtitle-show", ["why": why, "after_s": Date().timeIntervalSince(heldSince)])
            if why == "shifted" { note("Legendas acertadas: já aparecem", seconds: 6) }
            if why == "waited long enough" { note("Sem medida ao fim de 3 min: as legendas aparecem; ajusta com [ e ]", seconds: 10) }
        }
    }

    /// Line the subtitle up with the file's own speech: subtitles are timed
    /// for one release, and another release of the same film runs seconds
    /// apart. Five minutes from where playback starts; when that isn't
    /// conclusive (an intro, credits) a 2nd and 3rd window join as it plays.
    private func startSync() {
        syncTask?.cancel()
        guard let info, fileLoaded, let text = subText else { return }
        let torrent = info.key ?? ""
        // already measured on this very file (kept from last time)
        if !torrent.isEmpty, syncedFor == torrent { return }
        if Vtt.opensWithRecap(Vtt.parse(text)) { hold(true, why: "opens with a recap") }
        let owner = subOwner
        let from = max(0, currentStart.rounded(.down))
        let url = info.url
        syncTask = Task { [engine = app.engine] in
            var windows = 1
            while !Task.isCancelled, windows <= Self.syncMaxWindows {
                self.syncNote = self.subsHeld ? "legendas escondidas até acertarem pelo som…" : "a sincronizar legendas…"
                let cues = Vtt.parse(self.subText ?? text)
                let starts = (0..<windows).map { from + Self.syncWindow * Double($0) }
                let asked = Date()
                guard let fit = try? await engine.subtitleSync(url: url, cues: cues, starts: starts) else {
                    if !Task.isCancelled, self.subOwner == owner {
                        self.syncNote = nil
                        self.hold(false, why: "sync failed")
                    }
                    AppLog.write("subtitle-sync", ["result": "error", "windows": windows, "took_s": Date().timeIntervalSince(asked)])
                    return
                }
                guard !Task.isCancelled, self.subOwner == owner else { return }
                AppLog.write("subtitle-sync", ["result": fit.shift != nil ? "shifted" : (fit.confidence >= Self.syncConfidence ? "already-right" : "unsure"),
                                               "offset_s": fit.offset, "confidence": fit.confidence, "windows": windows,
                                               "took_s": Date().timeIntervalSince(asked)])
                if self.subsHeld {
                    // the first measure is in, whatever it says: line up, then show
                    if let shift = fit.shift {
                        self.autoOffset = shift
                        self.applyDelay()
                    }
                    self.hold(false, why: fit.shift != nil ? "shifted" : "measured")
                }
                if let shift = fit.shift {
                    self.autoOffset = shift
                    self.syncedFor = torrent
                    self.applyDelay()
                    self.rememberSubtitle()
                    self.syncNote = "legendas acertadas \(shift > 0 ? "+" : "")\(String(format: "%.1f", shift).replacingOccurrences(of: ".", with: ",")) s"
                    return
                }
                if fit.confidence >= Self.syncConfidence {
                    self.syncedFor = torrent
                    self.rememberSubtitle()
                    self.syncNote = "legendas já estavam certas"
                    return
                }
                if windows >= Self.syncMaxWindows {
                    self.syncNote = "sem certeza do acerto: ajusta com [ e ]"
                    return
                }
                // not clear yet: add the next 5 minutes once playback gets there
                let need = from + Self.syncWindow * Double(windows)
                while !Task.isCancelled, self.time < need {
                    try? await Task.sleep(for: .seconds(5))
                }
                windows += 1
            }
        }
    }

    // MARK: the window

    func wake() {
        chromeVisible = true
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(Self.hideControlsAfter))
            guard !Task.isCancelled, self.started, !self.paused, !self.pinned, self.countdown == nil, self.error == nil else { return }
            self.chromeVisible = false
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    func toggleFullscreen() {
        app.mainWindow?.toggleFullScreen(nil)
    }

    private func observeFullscreen() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fullscreen = true }
        })
        observers.append(nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fullscreen = false }
        })
        fullscreen = NSApp.windows.contains { $0.styleMask.contains(.fullScreen) }
    }

    /// Space pauses, arrows seek and change the volume, F is fullscreen, M mutes,
    /// [ and ] nudge the subtitle, N is the next episode, Esc leaves.
    private func installKeys() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.closed else { return event }
            if event.modifierFlags.intersection([.command, .control, .option]).isEmpty == false { return event }
            if event.window?.firstResponder is NSText { return event }
            return self.handleKey(event) ? nil : event
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 49: togglePause() // space
        case 123: skip(-10)
        case 124: skip(10)
        case 126: setVolume(volume + 0.05)
        case 125: setVolume(volume - 0.05)
        case 53: // esc
            if fullscreen { toggleFullscreen() } else { app.closePlayer() }
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f": toggleFullscreen()
            case "m": toggleMute()
            case "[": nudge(-Self.offsetStep)
            case "]": nudge(Self.offsetStep)
            case "n": if next != nil { playNext() } else { return false }
            default: return false
            }
        }
        return true
    }

    /// What mpv itself says (for the self-test).
    func diagnostics() -> [String: String] {
        var d: [String: String] = [:]
        for name in ["sid", "sub-delay", "sub-margin-y", "sub-text", "track-list/count", "video-params/w", "video-params/h",
                     "hwdec-current", "mute", "volume", "estimated-vf-fps", "frame-drop-count", "time-pos",
                     "display-fps", "estimated-display-fps", "mistimed-frame-count", "vo-delayed-frame-count",
                     "pause", "core-idle", "seeking", "paused-for-cache", "demuxer-cache-duration", "demuxer-cache-idle",
                     "eof-reached", "audio-pts", "playback-time", "cache-buffering-state"] {
            d[name] = mpv?.getProperty(name) ?? "-"
        }
        d["frames-drawn"] = String(mpv?.framesDrawn ?? -1)
        d["frames-skipped"] = String(mpv?.framesSkipped ?? -1)
        return d
    }

    /// Hand the stream to VLC, with the chosen subtitle.
    func openInVLC() {
        guard let info else { return }
        let vlc = URL(fileURLWithPath: "/Applications/VLC.app")
        guard FileManager.default.fileExists(atPath: vlc.path) else {
            app.say("O VLC não está instalado em /Applications.")
            return
        }
        if started, !paused { togglePause() }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        cfg.arguments = [info.url] + (subText != nil ? ["--sub-file=\(subFile.path)"] : [])
        NSWorkspace.shared.openApplication(at: vlc, configuration: cfg)
    }

    /// Stop everything: where you are is saved and the torrent stops. What it
    /// downloaded stays on this Mac (within the limit set in Settings).
    func close() {
        guard !closed else { return }
        persist()
        AppLog.write("close", ["title": request.key, "at": time.rounded(), "of": duration.rounded(),
                               "mb": ((status?.progressBytes ?? 0) / 1_048_576).rounded(), "complete": status?.complete ?? false])
        closed = true
        generation += 1
        for t in [streamTask, subsTask, fetchTask, translateTask, syncTask, hideTask, loopTask,
                  waitTask, connectTask, countdownTask, noteTask, resumeTask] { t?.cancel() }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        mpv?.shutdown()
        NSCursor.setHiddenUntilMouseMoves(false)
        if fullscreen { toggleFullscreen() }
        try? FileManager.default.removeItem(at: subFile)
        app.ahead = nil
        Task { [engine = app.engine, cache = app.cache] in
            await engine.translateCancel()
            await engine.streamPrefetchStop()
            await engine.streamStop(torrentId: nil, keep: cache.keeps)
            await cache.tidy()
        }
    }
}
