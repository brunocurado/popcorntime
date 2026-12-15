import AppKit
import PopcornCore
import SwiftUI

/// The window: the two catalogues under a glass toolbar, a film or series
/// page pushed over them, and the player over everything while it runs.
struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        ZStack {
            NavigationStack(path: $app.path) {
                CatalogRoot()
                    .navigationDestination(for: Route.self) { route in
                        Group {
                            switch route {
                            case .movie(let movie): MovieDetailView(movie: movie)
                            case .series(let show): SeriesDetailView(summary: show)
                            }
                        }
                        .scrollContentBackground(.hidden)
                    }
            }
            .containerBackground(for: .window) { FrostedBackground() }
            .overlay(alignment: .bottom) { messages }
            .overlay(alignment: .top) { if app.slowEngine, app.player == nil { SlowEngineNotice() } }

            if let player = app.player {
                PlayerView(model: player)
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .frame(minWidth: 880, minHeight: 580)
    }

    /// A short line at the bottom: something the app did, or is doing.
    @ViewBuilder private var messages: some View {
        VStack(spacing: 8) {
            if let text = app.resolving {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(text)
                }
                .font(.callout)
                .padding(.horizontal, 18)
                .frame(height: 40)
                .glassEffect(.regular, in: .capsule)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let text = app.notice {
                Text(text)
                    .font(.callout)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 40)
                    .glassEffect(.regular, in: .capsule)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 22)
        .animation(.easeInOut(duration: 0.25), value: app.notice)
        .animation(.easeInOut(duration: 0.25), value: app.resolving)
        .allowsHitTesting(false)
    }
}

/// The fast torrent engine is missing (a Homebrew update can take it away):
/// said plainly, with the one command that brings it back.
struct SlowEngineNotice: View {
    @Environment(AppModel.self) private var app
    static let command = "brew install libtorrent-rasterbar"

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "tortoise.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("A descarregar com o motor de reserva, bem mais lento").font(.callout.weight(.semibold))
                Text("O motor rápido (libtorrent) não arrancou. No Terminal: \(Self.command)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Button("Copiar comando") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(Self.command, forType: .string)
                app.say("Comando copiado. Cola-o no Terminal e reabre a app.")
            }
            .buttonStyle(.glass)
            Button { app.slowEngine = false } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Esconder até à próxima vez que abrires a app")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .padding(.top, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}

/// Filmes and Séries, both kept alive: switching changes which one you see,
/// not what it had loaded or where you were in it.
struct CatalogRoot: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        @Bindable var movies = app.movies
        @Bindable var series = app.series
        let onMovies = app.tab == .movies
        ZStack {
            MoviesCatalog()
                .opacity(onMovies ? 1 : 0)
                .allowsHitTesting(onMovies)
                .accessibilityHidden(!onMovies)
            SeriesCatalog(active: !onMovies)
                .opacity(onMovies ? 0 : 1)
                .allowsHitTesting(!onMovies)
                .accessibilityHidden(onMovies)
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("")
        .searchable(text: onMovies ? $movies.query : $series.query, placement: .toolbar,
                    prompt: onMovies ? "Filme, ator, realizador…" : "Procurar série…")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Catálogo", selection: $app.tab) {
                    Text("Filmes").tag(CatalogTab.movies)
                    Text("Séries").tag(CatalogTab.series)
                }
                .pickerStyle(.segmented)
                .frame(width: 190)
                .help("Filmes (⌘1) e Séries (⌘2)")
            }
            ToolbarItem(placement: .primaryAction) {
                if onMovies {
                    genreMenu(Genres.movies, selection: $movies.genre, none: "Géneros")
                } else {
                    genreMenu(Genres.series, selection: $series.genre, none: "Géneros")
                }
            }
            if onMovies {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Picker("Ordenar", selection: $movies.sort) {
                            ForEach(MoviesModel.sorts, id: \.self) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.inline)
                        Picker("Qualidade", selection: $movies.quality) {
                            ForEach(MoviesModel.qualities, id: \.self) { q in
                                Text(q.isEmpty ? "Qualquer qualidade" : q.replacingOccurrences(of: ".", with: " ")).tag(q)
                            }
                        }
                        .pickerStyle(.inline)
                        Divider()
                        Toggle("Esconder cinema indiano", isOn: $movies.hideIndian)
                    } label: {
                        Label("Ordenar", systemImage: "arrow.up.arrow.down")
                    }
                    .help("Ordenar, qualidade e o que esconder")
                }
            }
        }
    }

    private func genreMenu(_ list: [(value: String, label: String)], selection: Binding<String>, none: String) -> some View {
        Menu {
            Picker("Género", selection: selection) {
                ForEach(list, id: \.value) { Text($0.label).tag($0.value) }
            }
            .pickerStyle(.inline)
        } label: {
            let current = list.first { $0.value == selection.wrappedValue }
            Label(current.map { $0.value.isEmpty ? none : $0.label } ?? none, systemImage: "line.3.horizontal.decrease")
                .labelStyle(.titleAndIcon)
        }
        .help("Filtrar por género")
    }
}
