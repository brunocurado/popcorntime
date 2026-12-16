import Foundation

public struct EngineError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// The Rust engine as a helper process: started on first use, spoken to over
/// 127.0.0.1 (`POST /rpc/<command>`), stopped with the app. It also leaves on
/// its own when the app disappears. What it downloaded stays on disk until
/// the app asks for it to be deleted.
public actor EngineClient {
    public struct Paths: Sendable {
        public var binary: URL
        public var cache: URL
        public var logs: URL
        public var environment: [String: String]

        public init(binary: URL, cache: URL, logs: URL, environment: [String: String] = [:]) {
            self.binary = binary; self.cache = cache; self.logs = logs; self.environment = environment
        }
    }

    /// The helper process, reachable without awaiting (the app's last moments).
    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        func set(_ p: Process?) { lock.lock(); process = p; lock.unlock() }
        func get() -> Process? { lock.lock(); defer { lock.unlock() }; return process }
    }

    private let paths: Paths
    private let box = ProcessBox()
    private var process: Process? {
        get { box.get() }
        set { box.set(newValue) }
    }
    private var base: URL?
    private var token = ""
    private var starting: Task<Void, Error>?
    private let session: URLSession
    private let decoder: JSONDecoder

    public init(paths: Paths) {
        self.paths = paths
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 600
        cfg.connectionProxyDictionary = [:] // 127.0.0.1 only: never through a proxy
        self.session = URLSession(configuration: cfg)
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        self.decoder = d
    }

    private func ensureStarted() async throws {
        if let process, process.isRunning, base != nil { return }
        if let starting { return try await starting.value }
        let task = Task { try await self.launch() }
        starting = task
        defer { starting = nil }
        try await task.value
    }

    private func launch() async throws {
        guard FileManager.default.isExecutableFile(atPath: paths.binary.path) else {
            throw EngineError("O motor não está na app (\(paths.binary.lastPathComponent)).")
        }
        try? FileManager.default.createDirectory(at: paths.cache, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: paths.logs, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = paths.binary
        p.arguments = ["--cache", paths.cache.path, "--logs", paths.logs.path]
        var env = ProcessInfo.processInfo.environment
        // a GUI app has no shell PATH: the engine looks for ffmpeg/ffprobe there
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        for (k, v) in paths.environment { env[k] = v }
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
        process = p
        // first line: READY <port> <token>
        let line: String = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                var data = Data()
                let h = out.fileHandleForReading
                while !data.contains(0x0A) {
                    let chunk = h.availableData
                    if chunk.isEmpty { break }
                    data.append(chunk)
                }
                return String(decoding: data, as: UTF8.self)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(15))
                p.terminate() // closes the pipe, so the reader above ends too
                throw EngineError("O motor não arrancou em 15 s.")
            }
            let first = try await group.next() ?? ""
            group.cancelAll()
            return first
        }
        let parts = line.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 3, parts[0] == "READY", let port = Int(parts[1]) else {
            p.terminate()
            throw EngineError("O motor respondeu de forma inesperada ao arrancar.")
        }
        token = String(parts[2])
        base = URL(string: "http://127.0.0.1:\(port)/rpc/")
    }

    /// Ask the engine and decode the answer.
    public func call<T: Decodable & Sendable>(_ command: String, _ args: [String: Any] = [:], as type: T.Type = T.self) async throws -> T {
        let data = try await raw(command, args)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw EngineError("Resposta inesperada do motor (\(command)): \(error.localizedDescription)")
        }
    }

    /// Ask the engine for something with nothing to read back.
    public func send(_ command: String, _ args: [String: Any] = [:]) async throws {
        _ = try await raw(command, args)
    }

    private func raw(_ command: String, _ args: [String: Any]) async throws -> Data {
        try await ensureStarted()
        guard let base else { throw EngineError("O motor não está a correr.") }
        var req = URLRequest(url: base.appendingPathComponent(command))
        req.httpMethod = "POST"
        req.setValue(token, forHTTPHeaderField: "x-pt-token")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: args)
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: req)
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as URLError where e.code == .cancelled {
            throw CancellationError()
        } catch {
            if let process, !process.isRunning { self.base = nil }
            throw EngineError("Sem resposta do motor: \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else { throw EngineError("Resposta inválida do motor.") }
        if http.statusCode == 200 { return data }
        struct Failure: Decodable { let error: String }
        let message = (try? JSONDecoder().decode(Failure.self, from: data).error) ?? "erro \(http.statusCode)"
        throw EngineError(message)
    }

    /// Stop the helper (it drops the torrent on the way out; the files stay).
    public func stop() {
        process?.terminate()
        process = nil
        base = nil
    }

    /// For `applicationWillTerminate`, where nothing can be awaited.
    public nonisolated func stopNow() {
        box.get()?.terminate()
    }
}

// MARK: - The engine's commands, typed

public extension EngineClient {
    func ping() async throws -> EnginePing { try await call("ping") }

    func listMovies(page: Int, query: String, sortBy: String, orderBy: String, quality: String, genre: String, limit: Int = 30) async throws -> YtsMovieListData {
        var a: [String: Any] = ["limit": limit, "page": page, "sortBy": sortBy, "orderBy": orderBy]
        if !query.isEmpty { a["queryTerm"] = query }
        if !quality.isEmpty { a["quality"] = quality }
        if !genre.isEmpty { a["genre"] = genre }
        let env: YtsEnvelope<YtsMovieListData> = try await call("yts_list_movies", a)
        guard env.status == "ok" else { throw EngineError(env.statusMessage ?? "O YTS não respondeu bem.") }
        return env.data
    }

    func movieDetails(id: Int) async throws -> YtsMovie {
        let env: YtsEnvelope<YtsMovieDetailsData> = try await call("yts_movie_details", ["movieId": id, "withCast": true, "withImages": true])
        return env.data.movie
    }

    func movie(imdb: String) async throws -> YtsMovie? {
        try await listMovies(page: 1, query: imdb, sortBy: "download_count", orderBy: "desc", quality: "", genre: "", limit: 1).movies.first
    }

    func magnet(hash: String, name: String) async throws -> String {
        try await call("magnet_url", ["hash": hash, "name": name])
    }

    /// `patient`: wait for the slow sites too (up to 8 s instead of 2.5 s).
    func movieSources(imdb: String, title: String, year: Int, patient: Bool = false) async throws -> [ExtraTorrent] {
        try await call("movie_sources", ["imdb_code": imdb, "title": title, "year": year, "patient": patient])
    }

    func episodeSources(imdb: String, show: String, season: Int, episode: Int, patient: Bool = false) async throws -> [ExtraTorrent] {
        try await call("episode_sources", ["imdb_code": imdb, "show": show, "season": season, "episode": episode, "patient": patient])
    }

    func health(_ hashes: [String]) async throws -> [TorrentHealth] {
        if hashes.isEmpty { return [] }
        return try await call("torrent_health", ["hashes": hashes])
    }

    func seriesCatalog(genre: String, search: String, skip: Int) async throws -> [SeriesSummary] {
        var a: [String: Any] = ["skip": skip]
        if !genre.isEmpty { a["genre"] = genre }
        if !search.isEmpty { a["search"] = search }
        return try await call("series_catalog", a)
    }

    func seriesMeta(imdb: String) async throws -> SeriesDetail {
        try await call("series_meta", ["imdb_code": imdb])
    }

    func streamPlay(magnet: String, hint: FileHint?, startAt: Double) async throws -> StreamInfo {
        var a: [String: Any] = ["magnet": magnet]
        if let hint { a["hint"] = hint.json }
        if startAt > 0 { a["start_at"] = startAt }
        return try await call("stream_play", a)
    }

    /// `keep`: the files stay on disk for next time.
    func streamStop(torrentId: Int?, keep: Bool) async {
        var a: [String: Any] = ["keep": keep]
        if let torrentId { a["torrent_id"] = torrentId }
        try? await send("stream_stop", a)
    }

    /// Start fetching another torrent while the current one plays (the next episode).
    func streamPrefetch(magnet: String, hint: FileHint?) async throws -> Ahead {
        var a: [String: Any] = ["magnet": magnet]
        if let hint { a["hint"] = hint.json }
        return try await call("stream_prefetch", a)
    }

    func streamPrefetchStatus() async -> StreamStatus? {
        (try? await call("stream_prefetch_status", as: StreamStatus?.self)) ?? nil
    }

    func streamPrefetchStop() async {
        try? await send("stream_prefetch_stop")
    }

    /// What is on disk, torrent by torrent.
    func cacheList() async throws -> [KeptFile] {
        try await call("cache_list")
    }

    func cacheRemove(_ ids: [String]) async {
        if ids.isEmpty { return }
        try? await send("cache_remove", ["ids": ids])
    }

    /// Everything kept, except what is in use.
    func cacheClear() async {
        try? await send("cache_clear")
    }

    func streamStatus() async throws -> StreamStatus? {
        try await call("stream_status", as: StreamStatus?.self)
    }

    /// Start the torrent engine ahead of the first film. Answers which one
    /// came up: "libtorrent", or "librqbit" (the slow fallback).
    @discardableResult
    func streamWarm() async -> String? {
        struct Warm: Decodable, Sendable { let engine: String }
        return (try? await call("stream_warm", as: Warm.self))?.engine
    }

    func subtitles(imdb: String, season: Int?, episode: Int?) async throws -> SubtitlesAnswer {
        var a: [String: Any] = ["imdb_code": imdb]
        if let season { a["season"] = season }
        if let episode { a["episode"] = episode }
        return try await call("subtitles_list", a)
    }

    func subtitleVtt(url: String) async throws -> String {
        try await call("subtitle_vtt", ["url": url])
    }

    func subtitleSync(url: String, cues: [Cue], starts: [Double]) async throws -> SubtitleFit {
        try await call("subtitle_sync", [
            "url": url,
            "cues": cues.map { ["start": $0.start, "end": $0.end] },
            "starts": starts,
        ])
    }

    func translateStart(url: String, startAt: Double) async throws -> Int {
        try await call("subtitle_translate_start", ["url": url, "start_at": startAt])
    }

    func translateProgress(job: Int) async throws -> TranslationProgress? {
        try await call("subtitle_translate_progress", ["job_id": job], as: TranslationProgress?.self)
    }

    func translateCancel() async {
        try? await send("subtitle_translate_cancel")
    }

    func openSubtitlesStatus() async throws -> OpenSubtitlesStatus {
        try await call("opensubtitles_status")
    }

    func openSubtitlesSave(apiKey: String, username: String, password: String) async throws -> OpenSubtitlesStatus {
        var a: [String: Any] = ["api_key": apiKey]
        if !username.isEmpty { a["username"] = username }
        if !password.isEmpty { a["password"] = password }
        return try await call("opensubtitles_save", a)
    }

    func openSubtitlesClear() async throws {
        try await send("opensubtitles_clear")
    }

    func trailerURL(youtubeId: String) async throws -> String {
        try await call("trailer_url", ["youtube_id": youtubeId])
    }
}
