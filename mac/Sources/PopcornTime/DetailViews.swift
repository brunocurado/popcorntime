import AppKit
import PopcornCore
import SwiftUI
import WebKit

// MARK: - shared pieces

/// The top of a film or series page: a wide still fading into the window,
/// the cover, the name and what you can do with it.
struct DetailHero<Actions: View>: View {
    let backdrops: [String]
    let posters: [String]
    let title: String
    let facts: [String]
    let genres: [String]
    var symbol = "film"
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear
                .frame(height: 440)
                .overlay { RemoteImage(urls: backdrops, maxPixel: 2200, symbol: "photo") }
                .clipped()
                .mask(LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black.opacity(0.85), location: 0.4),
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom))
                .backgroundExtensionEffect()
            HStack(alignment: .bottom, spacing: 26) {
                Color.clear
                    .frame(width: 176, height: 264)
                    .overlay { RemoteImage(urls: posters, maxPixel: 720, symbol: symbol) }
                    .rounded(16)
                    .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
                VStack(alignment: .leading, spacing: 10) {
                    // over a sharp, bright picture the words need their own edge
                    Text(title)
                        .font(.system(size: 36, weight: .bold))
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                        .shadow(color: .black.opacity(0.55), radius: 10, y: 1)
                    FactsLine(facts: facts)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary.opacity(0.85))
                        .shadow(color: .black.opacity(0.6), radius: 6, y: 1)
                    if !genres.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(genres.prefix(5), id: \.self) { g in
                                Text(Genres.label(g))
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(.quaternary, in: Capsule())
                            }
                        }
                    }
                    actions().padding(.top, 8)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 28)
        }
    }
}

/// Favourite / later / seen: a glass button that is tinted while it is on.
struct ToggleGlassButton: View {
    let on: Bool
    let onSymbol: String
    let offSymbol: String
    let tint: Color
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: on ? onSymbol : offSymbol)
                .frame(width: 18, height: 20)
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.glass)
        .controlSize(.extraLarge)
        .tint(on ? tint : nil)
        .help(help)
    }
}

/// Seeds asked from the trackers now (green), or what the source published.
struct SeedsLabel: View {
    let candidate: Candidate
    var body: some View {
        HStack(spacing: 5) {
            if candidate.live {
                Circle().fill(candidate.seeds > 0 ? Color.green : Color.gray).frame(width: 7, height: 7)
                Text(candidate.seeds > 0 ? "\(candidate.seeds) seeds agora" : "sem seeds agora")
            } else {
                Text("\(candidate.seeds) seeds")
            }
        }
    }
}

/// Every torrent known for a title, for when you want to choose by hand.
struct SourcesList: View {
    let candidates: [Candidate]
    let play: (Candidate) -> Void
    @Environment(AppModel.self) private var app
    @Local private var showAll = false

    var body: some View {
        let shown = showAll ? candidates : Array(candidates.prefix(8))
        VStack(spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.hash) { i, c in
                if i > 0 { Divider().padding(.leading, 14) }
                row(c)
            }
            if candidates.count > shown.count {
                Divider()
                Button("Mostrar as \(candidates.count)") { showAll = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                    .padding(.vertical, 10)
            }
        }
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func row(_ c: Candidate) -> some View {
        HStack(spacing: 12) {
            Text(c.quality.isEmpty ? "?" : c.quality)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .frame(width: 58)
                .padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(c.fileName ?? c.title)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(c.fileName ?? c.title)
                HStack(spacing: 8) {
                    Text(c.source)
                    Text(c.size.isEmpty ? "?" : c.size)
                    SeedsLabel(candidate: c)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button { play(c) } label: { Image(systemName: "play.fill") }
                .buttonStyle(.glass)
                .help("Ver com esta fonte")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .opacity(c.live && c.seeds == 0 ? 0.5 : 1)
        .contextMenu {
            Button("Copiar magnet") { magnet(c) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString($0, forType: .string); app.say("Magnet copiado.") } }
            Button("Abrir na app de torrents") { magnet(c) { if let u = URL(string: $0) { NSWorkspace.shared.open(u) } } }
        }
    }

    private func magnet(_ c: Candidate, then: @escaping (String) -> Void) {
        Task {
            if let m = try? await app.engine.magnet(hash: c.hash, name: c.title) { then(m) }
        }
    }
}

// MARK: - trailer

struct WebView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.load(URLRequest(url: url))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: ()) {
        view.loadHTMLString("", baseURL: nil) // stops the sound with the sheet
    }
}

/// The YouTube trailer inside the app. YouTube refuses embeds without an
/// http(s) page around them, so the engine serves a one-line page on 127.0.0.1.
struct TrailerSheet: View {
    let youtubeId: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Local private var url: URL?
    @Local private var failed = false

    var body: some View {
        ZStack {
            Color.black
            if let url {
                WebView(url: url)
            } else if failed {
                Text("Trailer indisponível.").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.large)
            }
        }
        .frame(width: 960, height: 540)
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: { Image(systemName: "xmark") }
                .buttonStyle(.glass)
                .keyboardShortcut(.cancelAction)
                .padding(12)
        }
        .task {
            if let s = try? await app.engine.trailerURL(youtubeId: youtubeId), let u = URL(string: s) {
                url = u
            } else {
                failed = true
            }
        }
    }
}

// MARK: - a film

struct MovieDetailView: View {
    let movie: YtsMovie
    @Environment(AppModel.self) private var app
    @Local private var details: YtsMovie?
    @Local private var extras: [ExtraTorrent]?
    @Local private var ranked: [Candidate]?
    @Local private var busy = false
    @Local private var playError: String?
    @Local private var showTrailer = false
    @Local private var showSources = false

    private var shown: YtsMovie { movie.merged(with: details) }
    private var key: String { LibraryState.movieKey(movie.imdbCode) }
    private var saved: SavedTitle {
        SavedTitle(kind: .movie, imdb: shown.imdbCode, title: shown.title, poster: shown.covers.first, year: shown.year > 0 ? String(shown.year) : nil)
    }

    var body: some View {
        let m = shown
        let lib = app.library.state
        let resumeAt = lib.resumePosition(key)
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                DetailHero(
                    backdrops: m.backdrops, posters: m.covers, title: m.title,
                    facts: [m.year > 0 ? String(m.year) : "", Fmt.rating(m.rating), m.runtime > 0 ? "\(m.runtime) min" : "", m.mpaRating],
                    genres: m.genres
                ) {
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            Button(action: playBest) {
                                HStack(spacing: 8) {
                                    if busy { ProgressView().controlSize(.small) } else { Image(systemName: "play.fill") }
                                    Text(busy ? "A procurar a melhor fonte…" : (resumeAt > 0 ? "Continuar · \(Clock.format(resumeAt))" : "Ver"))
                                }
                                .padding(.horizontal, 8)
                            }
                            .buttonStyle(.glassProminent)
                            .controlSize(.extraLarge)
                            .disabled(busy)
                            .keyboardShortcut(.defaultAction)
                            if !m.ytTrailerCode.isEmpty {
                                Button { showTrailer = true } label: { Label("Trailer", systemImage: "play.rectangle") }
                                    .buttonStyle(.glass)
                                    .controlSize(.extraLarge)
                            }
                            if !m.imdbCode.isEmpty {
                                ToggleGlassButton(on: lib.isFavorite(m.imdbCode), onSymbol: "heart.fill", offSymbol: "heart", tint: .pink,
                                                  help: lib.isFavorite(m.imdbCode) ? "Tirar dos favoritos" : "Favorito") { app.library.toggleFavorite(saved) }
                                ToggleGlassButton(on: lib.inWatchlist(m.imdbCode), onSymbol: "bookmark.fill", offSymbol: "bookmark", tint: .blue,
                                                  help: lib.inWatchlist(m.imdbCode) ? "Tirar de Ver depois" : "Ver depois") { app.library.toggleWatchlist(saved) }
                                ToggleGlassButton(on: lib.isWatched(key), onSymbol: "checkmark.circle.fill", offSymbol: "checkmark.circle", tint: .green,
                                                  help: lib.isWatched(key) ? "Marcar como não visto" : "Marcar como visto") { app.library.setWatched(key, !lib.isWatched(key)) }
                            }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 26) {
                    if let playError {
                        Label(playError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    if let best = ranked?.first ?? Pick.best(app.candidates(movie: m, extras: extras ?? [])) {
                        HStack(spacing: 8) {
                            Text("Melhor fonte:")
                            Text([best.quality, best.source, best.size].filter { !$0.isEmpty }.joined(separator: " · "))
                            SeedsLabel(candidate: best)
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                    if !m.plot.isEmpty {
                        Text(m.plot)
                            .font(.body)
                            .lineSpacing(3)
                            .frame(maxWidth: 760, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    if !m.cast.isEmpty { cast(m.cast) }
                    if !m.screenshots.isEmpty { stills(m.screenshots) }
                    sources(m)
                    if !m.imdbCode.isEmpty, let url = URL(string: "https://www.imdb.com/title/\(m.imdbCode)/") {
                        Link("Ver no IMDb", destination: url).font(.callout)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 40)
            }
        }
        .ignoresSafeArea(edges: .top)
        .sheet(isPresented: $showTrailer) { TrailerSheet(youtubeId: m.ytTrailerCode) }
        .task(id: movie.id) { await load() }
    }

    private func cast(_ people: [YtsCast]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Elenco").font(.title3.weight(.semibold))
            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 18) {
                    ForEach(people.prefix(10), id: \.self) { p in
                        VStack(spacing: 6) {
                            Color.clear.frame(width: 76, height: 76)
                                .overlay { RemoteImage(urls: [p.urlSmallImage].filter { !$0.isEmpty }, maxPixel: 240, symbol: "person.fill") }
                                .clipShape(Circle())
                            Text(p.name).font(.caption.weight(.medium)).lineLimit(2).multilineTextAlignment(.center)
                            if !p.characterName.isEmpty {
                                Text(p.characterName).font(.caption2).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
                            }
                        }
                        .frame(width: 92)
                    }
                }
            }
            .scrollIndicators(.never)
        }
    }

    private func stills(_ urls: [String]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Imagens").font(.title3.weight(.semibold))
            ScrollView(.horizontal) {
                HStack(spacing: 14) {
                    ForEach(urls, id: \.self) { u in
                        Color.clear.frame(width: 320, height: 180)
                            .overlay { RemoteImage(urls: [u], maxPixel: 900, symbol: "photo") }
                            .rounded(12)
                    }
                }
            }
            .scrollIndicators(.never)
        }
    }

    private func sources(_ m: YtsMovie) -> some View {
        let all = ranked.map { live in
            // ranked first, then whatever the ranking left out (cams, huge files…)
            let seen = Set(live.map(\.hash))
            return live + app.candidates(movie: m, extras: extras ?? []).filter { !seen.contains($0.hash) }
        } ?? app.candidates(movie: m, extras: extras ?? [])
        return VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showSources.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("Escolher outra fonte").font(.title3.weight(.semibold))
                    Text(extras == nil ? "a procurar…" : "\(all.count)").font(.callout).foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .rotationEffect(.degrees(showSources ? 90 : 0))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showSources {
                if all.isEmpty {
                    Text(extras == nil ? "A procurar noutras fontes…" : "Nenhum torrent encontrado para este filme.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    SourcesList(candidates: all) { c in play(c, movie: m) }
                }
            }
        }
    }

    private func load() async {
        async let detailsTask = try? app.engine.movieDetails(id: movie.id)
        async let extrasTask = movie.imdbCode.isEmpty ? [] : ((try? await app.engine.movieSources(imdb: movie.imdbCode, title: movie.title, year: movie.year)) ?? [])
        details = await detailsTask
        let found = await extrasTask
        if Task.isCancelled { return }
        extras = found
        // published seeds can be days old: re-rank with what the trackers say now
        let engine = app.engine
        let live = await Pick.rankLive(app.candidates(movie: shown, extras: found)) { try await engine.health($0) }
        if !Task.isCancelled { ranked = live }
    }

    private func playBest() {
        busy = true
        playError = nil
        Task {
            defer { busy = false }
            do {
                app.play(try await app.request(movie: shown, ranked: ranked, extras: extras))
            } catch {
                playError = error.localizedDescription
            }
        }
    }

    private func play(_ c: Candidate, movie m: YtsMovie) {
        Task {
            do {
                let magnet = try await app.engine.magnet(hash: c.hash, name: c.title)
                var req = app.request(movie: m, sources: [PlaySource(magnet: magnet, hint: FileHint(fileIdx: c.fileIdx, fileName: c.fileName), label: Pick.label(c))])
                req.manual = true
                app.play(req)
            } catch {
                playError = error.localizedDescription
            }
        }
    }
}

// MARK: - a series

struct SeriesDetailView: View {
    let summary: SeriesSummary
    @Environment(AppModel.self) private var app
    @Local private var detail: SeriesDetail?
    @Local private var error: String?
    @Local private var season: Int?
    @Local private var busyKey: String?
    @Local private var playError: String?
    @Local private var showTrailer = false
    @Local private var openSources: String?
    @Local private var sources: [String: [Candidate]] = [:]

    private var saved: SavedTitle {
        SavedTitle(kind: .series, imdb: summary.id, title: detail?.name ?? summary.name,
                   poster: (detail?.poster ?? summary.poster).isEmpty ? nil : (detail?.poster ?? summary.poster),
                   year: (detail?.year ?? summary.year).isEmpty ? nil : (detail?.year ?? summary.year))
    }

    var body: some View {
        let lib = app.library.state
        let name = detail?.name ?? summary.name
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                DetailHero(
                    backdrops: [detail?.background ?? ""].filter { !$0.isEmpty },
                    posters: Posters.sharp(detail?.poster ?? summary.poster),
                    title: name,
                    facts: [detail?.year ?? summary.year, Fmt.rating(detail?.rating ?? summary.rating), detail?.runtime ?? ""],
                    genres: detail?.genres ?? [],
                    symbol: "tv"
                ) {
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            if let d = detail, let target = upNext(d, lib) {
                                let key = LibraryState.episodeKey(d.id, target.season, target.episode)
                                let at = lib.resumePosition(key)
                                let tag = Pick.episodeTag(target.season, target.episode)
                                Button { play(target, in: d) } label: {
                                    HStack(spacing: 8) {
                                        if busyKey == key { ProgressView().controlSize(.small) } else { Image(systemName: "play.fill") }
                                        Text(busyKey == key ? "A procurar a melhor fonte…" : (at > 0 ? "Continuar \(tag) · \(Clock.format(at))" : "Ver \(tag)"))
                                    }
                                    .padding(.horizontal, 8)
                                }
                                .buttonStyle(.glassProminent)
                                .controlSize(.extraLarge)
                                .disabled(busyKey != nil)
                                .keyboardShortcut(.defaultAction)
                            }
                            if let t = detail?.trailer, !t.isEmpty {
                                Button { showTrailer = true } label: { Label("Trailer", systemImage: "play.rectangle") }
                                    .buttonStyle(.glass)
                                    .controlSize(.extraLarge)
                            }
                            ToggleGlassButton(on: lib.isFavorite(summary.id), onSymbol: "heart.fill", offSymbol: "heart", tint: .pink,
                                              help: lib.isFavorite(summary.id) ? "Tirar dos favoritos" : "Favorito") { app.library.toggleFavorite(saved) }
                            ToggleGlassButton(on: lib.inWatchlist(summary.id), onSymbol: "bookmark.fill", offSymbol: "bookmark", tint: .blue,
                                              help: lib.inWatchlist(summary.id) ? "Tirar de Ver depois" : "Ver depois") { app.library.toggleWatchlist(saved) }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 24) {
                    if let playError {
                        Label(playError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    if let text = detail?.description, !text.isEmpty {
                        Text(text).font(.body).lineSpacing(3).frame(maxWidth: 760, alignment: .leading).textSelection(.enabled)
                    }
                    if let error {
                        Label(error, systemImage: "wifi.exclamationmark").foregroundStyle(.orange)
                    } else if let d = detail {
                        episodes(d, lib)
                    } else {
                        HStack { Spacer(); ProgressView().controlSize(.large).padding(40); Spacer() }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 40)
            }
        }
        .ignoresSafeArea(edges: .top)
        .sheet(isPresented: $showTrailer) { TrailerSheet(youtubeId: detail?.trailer ?? "") }
        .task(id: summary.id) { await load() }
    }

    /// What the big button plays: the episode you left half-way, else the
    /// first one not seen yet, else the very first.
    private func upNext(_ d: SeriesDetail, _ lib: LibraryState) -> Episode? {
        if let last = lib.lastEpisode(d.id), let s = last.season, let e = last.episode,
           lib.resumePosition(last.key) > 0,
           let ep = d.episodes.first(where: { $0.season == s && $0.episode == e }) {
            return ep
        }
        let aired = d.episodes.filter { Fmt.aired($0.released) }
        return lib.nextUnwatched(d.id, in: aired) ?? aired.first { $0.season > 0 } ?? aired.first
    }

    @ViewBuilder private func episodes(_ d: SeriesDetail, _ lib: LibraryState) -> some View {
        let current = season ?? d.seasons.first ?? 1
        let list = d.episodes.filter { $0.season == current }
        let refs = list.filter { Fmt.aired($0.released) }.map { EpisodeRef(season: $0.season, episode: $0.episode) }
        let allSeen = !refs.isEmpty && refs.allSatisfy { lib.isWatched(LibraryState.episodeKey(d.id, $0.season, $0.episode)) }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                if d.seasons.count > 1 {
                    Picker("Temporada", selection: Binding(get: { current }, set: { season = $0 })) {
                        ForEach(d.seasons, id: \.self) { s in
                            Text(s == 0 ? "Especiais" : "Temporada \(s)").tag(s)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                } else {
                    Text(current == 0 ? "Especiais" : "Temporada \(current)").font(.title3.weight(.semibold))
                }
                Text("\(list.count) episódios").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button {
                    app.library.update { $0.setWatched(imdb: d.id, episodes: refs, !allSeen) }
                } label: {
                    Label(allSeen ? "Marcar temporada como não vista" : "Marcar temporada como vista",
                          systemImage: allSeen ? "arrow.uturn.backward.circle" : "checkmark.circle")
                }
                .buttonStyle(.glass)
                .disabled(refs.isEmpty)
            }
            LazyVStack(spacing: 6) {
                ForEach(list, id: \.self) { ep in
                    let key = LibraryState.episodeKey(d.id, ep.season, ep.episode)
                    EpisodeRow(
                        episode: ep, fallbackImage: d.background,
                        watched: lib.isWatched(key), fraction: lib.fraction(key), resumeAt: lib.resumePosition(key),
                        busy: busyKey == key, sourcesOpen: openSources == key,
                        play: { play(ep, in: d) },
                        toggleWatched: { app.library.setWatched(key, !lib.isWatched(key)) },
                        toggleSources: { toggleSources(ep, in: d) }
                    )
                    if openSources == key {
                        if let found = sources[key] {
                            if found.isEmpty {
                                Text("Nenhum torrent encontrado para este episódio.").font(.callout).foregroundStyle(.secondary).padding(.vertical, 8)
                            } else {
                                SourcesList(candidates: found) { c in play(c, episode: ep, in: d) }.padding(.leading, 12).padding(.bottom, 8)
                            }
                        } else {
                            ProgressView().controlSize(.small).padding(.vertical, 10)
                        }
                    }
                }
            }
        }
    }

    private func load() async {
        if let known = app.shows[summary.id] {
            detail = known
        } else {
            do {
                let d = try await app.engine.seriesMeta(imdb: summary.id)
                if Task.isCancelled { return }
                detail = d
                app.shows[d.id] = d
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
                return
            }
        }
        // open on the season you were watching, else the first one
        if season == nil, let d = detail {
            season = app.library.state.lastEpisode(d.id)?.season ?? d.seasons.first
        }
    }

    private func play(_ ep: Episode, in d: SeriesDetail) {
        let key = LibraryState.episodeKey(d.id, ep.season, ep.episode)
        busyKey = key
        playError = nil
        Task {
            defer { busyKey = nil }
            do {
                app.play(try await app.request(show: d.summary, episode: ep))
            } catch {
                playError = error.localizedDescription
            }
        }
    }

    private func play(_ c: Candidate, episode ep: Episode, in d: SeriesDetail) {
        Task {
            do {
                let magnet = try await app.engine.magnet(hash: c.hash, name: c.title)
                let hint = FileHint(fileIdx: c.fileIdx, fileName: c.fileName, season: ep.season, episode: ep.episode)
                var req = app.request(show: d.summary, episode: ep, sources: [PlaySource(magnet: magnet, hint: hint, label: Pick.label(c))])
                req.manual = true
                app.play(req)
            } catch {
                playError = error.localizedDescription
            }
        }
    }

    private func toggleSources(_ ep: Episode, in d: SeriesDetail) {
        let key = LibraryState.episodeKey(d.id, ep.season, ep.episode)
        if openSources == key {
            openSources = nil
            return
        }
        openSources = key
        guard sources[key] == nil else { return }
        Task {
            let ref = EpisodeRef(season: ep.season, episode: ep.episode)
            let found = (try? await app.engine.episodeSources(imdb: d.id, show: d.name, season: ep.season, episode: ep.episode)) ?? []
            let engine = app.engine
            let all = found.map(Candidate.init)
            let live = await Pick.rankLive(all, episode: ref) { try await engine.health($0) }
            let seen = Set(live.map(\.hash))
            sources[key] = live + all.filter { !seen.contains($0.hash) }
        }
    }
}

/// One episode: its still, what it is about, and three things to do with it —
/// play it, mark it seen, pick its source by hand.
private struct EpisodeRow: View {
    let episode: Episode
    let fallbackImage: String
    let watched: Bool
    let fraction: Double
    let resumeAt: Double
    let busy: Bool
    let sourcesOpen: Bool
    let play: () -> Void
    let toggleWatched: () -> Void
    let toggleSources: () -> Void

    @Local private var hover = false

    var body: some View {
        let aired = Fmt.aired(episode.released)
        HStack(alignment: .top, spacing: 16) {
            Button(action: play) {
                Color.clear
                    .frame(width: 184, height: 104)
                    .overlay { RemoteImage(urls: [episode.thumbnail, fallbackImage].filter { !$0.isEmpty }, maxPixel: 560, symbol: "tv") }
                    .overlay {
                        if busy {
                            ZStack { Color.black.opacity(0.45); ProgressView().controlSize(.regular) }
                        } else if hover, aired {
                            ZStack {
                                Color.black.opacity(0.3)
                                Image(systemName: "play.fill").font(.system(size: 26)).foregroundStyle(.white)
                            }
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if fraction > 0.01, !watched { ProgressBar(fraction: fraction) }
                    }
                    .rounded(10)
            }
            .buttonStyle(.plain)
            .disabled(!aired || busy)

            VStack(alignment: .leading, spacing: 4) {
                Text("\(episode.episode). \(episode.title.isEmpty ? "Episódio \(episode.episode)" : episode.title)")
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    if !aired {
                        Text("Ainda não saiu").foregroundStyle(.orange)
                    } else if busy {
                        Text("A procurar a melhor fonte…")
                    } else if resumeAt > 0 {
                        Text("Parado em \(Clock.format(resumeAt))").foregroundStyle(.tint)
                    }
                    Text(Fmt.date(episode.released))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if !episode.overview.isEmpty {
                    Text(episode.overview)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.top, 1)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                Button(action: toggleSources) {
                    Image(systemName: sourcesOpen ? "list.bullet.circle.fill" : "list.bullet.circle")
                        .font(.system(size: 19))
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Escolher a fonte")
                .disabled(!aired)
                .opacity(hover || sourcesOpen ? 1 : 0)
                Button(action: toggleWatched) {
                    Image(systemName: watched ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 21))
                        .foregroundStyle(watched ? AnyShapeStyle(Color.green) : AnyShapeStyle(.tertiary))
                        .frame(width: 34, height: 34)
                        .contentShape(Circle())
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                .help(watched ? "Marcar como não visto" : "Marcar como visto")
            }
            .padding(.top, 2)
        }
        .padding(8)
        .background(hover ? AnyShapeStyle(.quaternary.opacity(0.6)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .opacity(aired ? (watched ? 0.72 : 1) : 0.5)
        .onHover { hover = $0 }
    }
}
