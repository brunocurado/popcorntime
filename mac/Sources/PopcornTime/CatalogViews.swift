import PopcornCore
import SwiftUI

/// A cover in the grid: the picture, its name, a line of facts. Small marks
/// say what you already did with it (seen, favourite, how far you got).
struct PosterCard: View {
    let title: String
    let detail: String
    let urls: [String]
    var symbol = "film"
    var progress: Double = 0
    var watched = false
    var favorite = false
    let action: () -> Void

    @Local private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .overlay { RemoteImage(urls: urls, maxPixel: 720, symbol: symbol) }
                    .overlay(alignment: .topTrailing) { marks }
                    .overlay(alignment: .bottom) {
                        if progress > 0.01, !watched { ProgressBar(fraction: progress) }
                    }
                    .rounded(14)
                    .shadow(color: .black.opacity(hover ? 0.35 : 0.18), radius: hover ? 16 : 6, y: hover ? 10 : 3)
                    .scaleEffect(hover ? 1.03 : 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over in withAnimation(.easeOut(duration: 0.16)) { hover = over } }
    }

    @ViewBuilder private var marks: some View {
        HStack(spacing: 4) {
            if favorite { mark("heart.fill", .pink) }
            if watched { mark("checkmark", .green) }
        }
        .padding(7)
    }

    private func mark(_ symbol: String, _ color: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(color.gradient, in: Circle())
            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
    }
}

/// How far a title was watched, along the bottom of its picture.
struct ProgressBar: View {
    let fraction: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(.black.opacity(0.45))
                Rectangle().fill(Color.accentColor).frame(width: geo.size.width * min(1, max(0, fraction)))
            }
        }
        .frame(height: 4)
    }
}

struct SectionHeader: View {
    let title: String
    var detail = ""
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).font(.title2.weight(.bold))
            if !detail.isEmpty {
                Text(detail).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 0)
        }
    }
}

// MARK: - the shelves above a catalogue

/// "Episódios novos" (series), "Continuar a ver", "Favoritos" and "Ver depois"
/// for one catalogue. Each row only exists when it has something in it.
struct LibraryShelves: View {
    let kind: TitleKind
    @Environment(AppModel.self) private var app

    var body: some View {
        let lib = app.library.state
        let inProgress = lib.continueWatching(kind == .movie ? .movie : .episode)
        let favorites = lib.favorites.filter { $0.kind == kind }
        let later = lib.watchlist.filter { $0.kind == kind }
        let fresh = kind == .series ? app.newEpisodes() : []
        if !fresh.isEmpty {
            shelf("Episódios novos") {
                ForEach(fresh) { f in FreshCard(item: f) }
            }
        }
        if !inProgress.isEmpty {
            shelf("Continuar a ver") {
                ForEach(inProgress) { p in ContinueCard(entry: p) }
            }
        }
        if !favorites.isEmpty {
            shelf("Favoritos") {
                ForEach(favorites) { t in
                    SavedCard(item: t, removeLabel: "Tirar dos favoritos") { app.library.toggleFavorite(t) }
                }
            }
        }
        if !later.isEmpty {
            shelf("Ver depois") {
                ForEach(later) { t in
                    SavedCard(item: t, removeLabel: "Tirar de Ver depois") { app.library.toggleWatchlist(t) }
                }
            }
        }
    }

    private func shelf<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: title)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 18, content: content)
                    .padding(.vertical, 8)
                    .padding(.horizontal, 2)
            }
            .scrollIndicators(.never)
            .scrollClipDisabled()
        }
    }
}

private struct ContinueCard: View {
    let entry: ProgressEntry
    @Environment(AppModel.self) private var app

    var body: some View {
        let lib = app.library.state
        PosterCard(
            title: entry.showTitle ?? entry.title,
            detail: detail,
            urls: Posters.sharp(entry.poster),
            symbol: entry.kind == .episode ? "tv" : "film",
            progress: lib.fraction(entry.key),
            favorite: lib.isFavorite(entry.imdb)
        ) { app.resume(entry) }
            .frame(width: 138)
            .contextMenu {
                Button("Marcar como visto") { app.library.setWatched(entry.key, true) }
                Button("Tirar de Continuar a ver") { app.library.update { $0.forgetProgress(entry.key) } }
            }
    }

    private var detail: String {
        let at = Clock.format(entry.position)
        if entry.kind == .episode, let s = entry.season, let e = entry.episode {
            return "\(Pick.episodeTag(s, e)) · \(at)"
        }
        return "parado em \(at)"
    }
}

/// An episode that came out since the show was last watched: one tap plays it.
private struct FreshCard: View {
    let item: FreshEpisode
    @Environment(AppModel.self) private var app

    var body: some View {
        let ep = item.episode
        let tag = Pick.episodeTag(ep.season, ep.episode)
        PosterCard(
            title: item.show.name,
            detail: [tag, Fmt.date(ep.released), item.more > 0 ? "+\(item.more)" : ""].filter { !$0.isEmpty }.joined(separator: " · "),
            urls: Posters.sharp(item.show.poster),
            symbol: "tv",
            favorite: app.library.state.isFavorite(item.show.id)
        ) { app.play(show: item.show, episode: ep) }
            .frame(width: 138)
            .help(ep.title.isEmpty ? "Ver \(tag)" : "Ver \(tag) · \(ep.title)")
            .contextMenu {
                Button("Abrir a série") { app.path.append(.series(item.show)) }
                Button("Marcar \(tag) como visto") {
                    app.library.setWatched(LibraryState.episodeKey(item.show.id, ep.season, ep.episode), true)
                }
            }
    }
}

private struct SavedCard: View {
    let item: SavedTitle
    let removeLabel: String
    let remove: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        PosterCard(
            title: item.title,
            detail: item.year ?? "",
            urls: Posters.sharp(item.poster),
            symbol: item.kind == .series ? "tv" : "film",
            watched: item.kind == .movie && app.library.state.isWatched(LibraryState.movieKey(item.imdb))
        ) { app.open(item) }
            .frame(width: 138)
            .contextMenu { Button(removeLabel, action: remove) }
    }
}

/// Covers saved by the old app point at the small files; ask for the sharp
/// ones first and keep the saved address as the fallback.
enum Posters {
    static func sharp(_ url: String?) -> [String] {
        guard let url, !url.isEmpty else { return [] }
        var out: [String] = []
        if url.contains("/poster/small/") { out.append(url.replacingOccurrences(of: "/poster/small/", with: "/poster/medium/")) }
        if url.contains("medium-cover") { out.append(url.replacingOccurrences(of: "medium-cover", with: "large-cover")) }
        out.append(url)
        return out
    }
}

// MARK: - Filmes

struct MoviesCatalog: View {
    @Environment(AppModel.self) private var app
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 22, alignment: .top)]

    var body: some View {
        let model = app.movies
        let lib = app.library.state
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 30) {
                LibraryShelves(kind: .movie)
                VStack(alignment: .leading, spacing: 14) {
                    SectionHeader(title: heading(model), detail: detail(model))
                    LazyVGrid(columns: columns, spacing: 26) {
                        ForEach(model.items) { movie in
                            let key = LibraryState.movieKey(movie.imdbCode)
                            PosterCard(
                                title: movie.title,
                                detail: [movie.year > 0 ? String(movie.year) : "", Fmt.rating(movie.rating)].filter { !$0.isEmpty }.joined(separator: " · "),
                                urls: movie.covers,
                                progress: lib.fraction(key),
                                watched: lib.isWatched(key),
                                favorite: lib.isFavorite(movie.imdbCode)
                            ) { app.path.append(.movie(movie)) }
                                .onAppear {
                                    if movie.id == model.items.last?.id { Task { await model.loadMore() } }
                                }
                        }
                    }
                    CatalogFooter(loading: model.loading, error: model.error, empty: model.items.isEmpty,
                                  emptyText: "Nenhum filme encontrado.") { Task { await model.reload() } }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 14)
            .padding(.bottom, 40)
        }
        .task(id: model.filters) {
            guard model.asked != model.filters else { return } // back from a film: nothing to redo
            if model.asked != nil {
                // typing: wait for a pause before asking
                try? await Task.sleep(for: .milliseconds(350))
                if Task.isCancelled { return }
            }
            await model.reload()
        }
    }

    private func detail(_ m: MoviesModel) -> String {
        guard m.total > 0 else { return "" }
        let count = "\(m.items.count.formatted()) de \(m.total.formatted())"
        return m.hidden > 0 ? "\(count) · \(m.hidden) de cinema indiano \(m.hidden == 1 ? "escondido" : "escondidos")" : count
    }

    private func heading(_ m: MoviesModel) -> String {
        if !m.filters.query.isEmpty { return "Resultados para «\(m.filters.query)»" }
        if let g = Genres.movies.first(where: { $0.value == m.genre }), !g.value.isEmpty { return g.label }
        return m.sort.label
    }
}

// MARK: - Séries

struct SeriesCatalog: View {
    let active: Bool
    @Environment(AppModel.self) private var app
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 22, alignment: .top)]

    private struct Trigger: Hashable {
        var filters: SeriesModel.Filters
        var active: Bool
    }

    var body: some View {
        let model = app.series
        let lib = app.library.state
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 30) {
                LibraryShelves(kind: .series)
                VStack(alignment: .leading, spacing: 14) {
                    SectionHeader(title: heading(model))
                    LazyVGrid(columns: columns, spacing: 26) {
                        ForEach(model.items) { show in
                            PosterCard(
                                title: show.name,
                                detail: [show.year, Fmt.rating(show.rating)].filter { !$0.isEmpty }.joined(separator: " · "),
                                urls: Posters.sharp(show.poster),
                                symbol: "tv",
                                favorite: lib.isFavorite(show.id)
                            ) { app.path.append(.series(show)) }
                                .onAppear {
                                    if show.id == model.items.last?.id { Task { await model.loadMore() } }
                                }
                        }
                    }
                    CatalogFooter(loading: model.loading, error: model.error, empty: model.items.isEmpty && model.loadedOnce,
                                  emptyText: "Nenhuma série encontrada.") { Task { await model.reload() } }
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 14)
            .padding(.bottom, 40)
        }
        // asked the first time the tab is opened, not at launch
        .task(id: Trigger(filters: model.filters, active: active)) {
            guard active, model.asked != model.filters else { return }
            if model.asked != nil {
                try? await Task.sleep(for: .milliseconds(350))
                if Task.isCancelled { return }
            }
            await model.reload()
        }
    }

    private func heading(_ m: SeriesModel) -> String {
        if !m.filters.query.isEmpty { return "Resultados para «\(m.filters.query)»" }
        if let g = Genres.series.first(where: { $0.value == m.genre }), !g.value.isEmpty { return g.label }
        return "Populares"
    }
}

/// What sits under a grid: more on the way, nothing found, or what went wrong.
struct CatalogFooter: View {
    let loading: Bool
    let error: String?
    let empty: Bool
    let emptyText: String
    let retry: () -> Void

    var body: some View {
        HStack {
            Spacer()
            if let error {
                VStack(spacing: 10) {
                    Label("Não deu para carregar", systemImage: "wifi.exclamationmark").font(.headline)
                    Text(error).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Tentar outra vez", action: retry).buttonStyle(.glass)
                }
                .padding(.vertical, 30)
            } else if loading {
                ProgressView().controlSize(empty ? .large : .small).padding(.vertical, empty ? 80 : 20)
            } else if empty {
                Text(emptyText).font(.callout).foregroundStyle(.secondary).padding(.vertical, 60)
            }
            Spacer()
        }
    }
}
