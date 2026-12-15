import AppKit
import CMpv
import PopcornCore
import SwiftUI

/// The mpv picture, hosted under the SwiftUI controls.
struct MpvHost: NSViewRepresentable {
    let player: PTMpvPlayer

    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.black.cgColor
        let video = player.view
        video.frame = host.bounds
        video.autoresizingMask = [.width, .height]
        host.addSubview(video)
        return host
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// A round control inside a glass island.
struct IslandButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 15
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// Full-window player: the film edge to edge, the controls as Liquid Glass
/// islands floating over it. They leave after three quiet seconds.
struct PlayerView: View {
    let model: PlayerModel
    @Environment(AppModel.self) private var app
    @Local private var showInfo = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let mpv = model.mpv {
                    MpvHost(player: mpv)
                }
                // the picture itself: click pauses, double click is fullscreen
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { model.togglePause() }
                    .simultaneousGesture(TapGesture(count: 2).onEnded { model.toggleFullscreen() })
                center
                chrome
            }
            .onChange(of: model.chromeVisible, initial: true) { _, visible in
                // the subtitle moves up while the control bar is on screen
                model.liftSubtitles(above: visible && model.started ? 150 : 0, windowHeight: geo.size.height)
            }
            .onChange(of: model.started) { _, _ in
                model.liftSubtitles(above: model.chromeVisible ? 150 : 0, windowHeight: geo.size.height)
            }
        }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .onContinuousHover { _ in model.wake() }
        .dropDestination(for: URL.self) { urls, _ in
            guard let file = urls.first(where: { ["srt", "vtt"].contains($0.pathExtension.lowercased()) }) else { return false }
            model.useFile(file)
            return true
        }
        .onChange(of: showInfo) { _, open in
            model.pinned = open
            if !open { model.wake() }
        }
    }

    // MARK: islands

    private var chrome: some View {
        VStack(spacing: 12) {
            topBar
            notes
            Spacer(minLength: 0)
            HStack(alignment: .bottom) {
                Spacer(minLength: 0)
                if model.started { controlBar }
                Spacer(minLength: 0)
            }
            .overlay(alignment: .bottomTrailing) { upNext }
        }
        .padding(16)
        .opacity(model.chromeVisible ? 1 : 0)
        .allowsHitTesting(model.chromeVisible)
        .animation(.easeInOut(duration: 0.25), value: model.chromeVisible)
    }

    private var topBar: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    IslandButton(symbol: "chevron.left", help: "Fechar (Esc)") { app.closePlayer() }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.request.title)
                            .font(.headline)
                            .lineLimit(1)
                        if !model.request.subtitle.isEmpty {
                            Text(model.request.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.trailing, 14)
                }
                .padding(.leading, 5)
                .frame(height: 46)
                .glassEffect(.regular, in: .capsule)

                // the empty part of the bar moves the window
                Color.clear
                    .frame(height: 46)
                    .contentShape(Rectangle())
                    .gesture(WindowDragGesture())
                    .allowsWindowActivationEvents(true)

                HStack(spacing: 0) {
                    subtitleMenu
                    sourceMenu
                    IslandButton(symbol: "info.circle", help: "Estado do stream") { showInfo.toggle() }
                        .popover(isPresented: $showInfo, arrowEdge: .bottom) { infoPanel }
                    if model.next != nil {
                        IslandButton(symbol: "forward.end.fill", help: "Próximo episódio (N)") { model.playNext() }
                    }
                    IslandButton(symbol: model.fullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                                 help: "Ecrã inteiro (F)") { model.toggleFullscreen() }
                }
                .padding(.horizontal, 6)
                .frame(height: 46)
                .glassEffect(.regular, in: .capsule)
            }
        }
        // clear of the window's close/minimise/zoom buttons
        .padding(.leading, model.fullscreen ? 0 : 68)
    }

    private var subtitleMenu: some View {
        Menu {
            if let subs = model.subs {
                Picker("Legendas", selection: Binding(get: { model.subId }, set: { model.choose($0) })) {
                    Text("Sem legendas").tag("")
                    ForEach(subs) { Text($0.label).tag($0.id) }
                    if model.subId == PlayerModel.fileId { Text("Ficheiro largado aqui").tag(PlayerModel.fileId) }
                }
                .pickerStyle(.inline)
                if model.subText != nil {
                    Section("Acerto manual: \(offsetText)") {
                        Button("Mais cedo, 0,5 s   [") { model.nudge(-PlayerModel.offsetStep) }
                        Button("Mais tarde, 0,5 s   ]") { model.nudge(PlayerModel.offsetStep) }
                        if model.offset != 0 { Button("Repor") { model.resetNudge() } }
                    }
                }
                if subs.isEmpty {
                    Text("Nenhuma encontrada: larga um .srt na janela")
                }
            } else {
                Text("A procurar legendas…")
            }
        } label: {
            Image(systemName: model.subText == nil ? "captions.bubble" : "captions.bubble.fill")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("Legendas")
    }

    private var offsetText: String {
        let o = model.offset
        return (o > 0 ? "+" : "") + String(format: "%.1f", o).replacingOccurrences(of: ".", with: ",") + " s"
    }

    private var sourceMenu: some View {
        Menu {
            Section("Fonte") {
                ForEach(Array(model.sources.enumerated()), id: \.offset) { i, source in
                    Button {
                        model.useSource(i)
                    } label: {
                        if i == model.sourceIdx {
                            Label(source.label.isEmpty ? "Fonte \(i + 1)" : source.label, systemImage: "checkmark")
                        } else {
                            Text(source.label.isEmpty ? "Fonte \(i + 1)" : source.label)
                        }
                    }
                }
            }
            Button("Abrir no VLC") { model.openInVLC() }
                .disabled(model.info == nil)
        } label: {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("Fonte e VLC")
    }

    /// What used to crowd the top bar: here only when asked for.
    private var infoPanel: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
            if let info = model.info {
                fact("Ficheiro", info.fileName)
                fact("Tamanho", Fmt.megabytes(info.fileSize))
                fact("Motor", info.engine == "librqbit" ? "de reserva (mais lento): brew install libtorrent-rasterbar" : "libtorrent")
            }
            if let label = model.current?.label, !label.isEmpty { fact("Fonte", label) }
            if let s = model.status {
                fact("Peers", "\(s.peers)")
                fact("Velocidade", Fmt.speed(s.downloadMbps))
                fact("Descarregado", "\(Fmt.megabytes(s.progressBytes)) (\(Int((model.downloadedFraction * 100).rounded())) %)")
            }
            if model.fileLoaded { fact("À frente", "\(Int(model.cacheSeconds)) s prontos a ver") }
            if model.subText != nil {
                fact("Legenda", model.hashed ? "procurada com a impressão digital deste ficheiro" : "procurada só pelo título")
            }
            if let note = model.syncNote { fact("Acerto", note) }
            if let note = model.translateNote { fact("Tradução", note) }
            if let t = model.translation, !t.finished, t.error == nil { fact("Tradução", "\(t.done)/\(t.total) falas") }
        }
        .font(.callout)
        .padding(16)
        .frame(minWidth: 320, maxWidth: 460, alignment: .leading)
    }

    private func fact(_ name: String, _ value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(name).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var controlBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 12) {
                Text(Clock.format(model.shownTime))
                    .monospacedDigit()
                    .frame(minWidth: 52, alignment: .trailing)
                Slider(
                    value: Binding(get: { model.shownTime }, set: { model.seekTarget = $0 }),
                    in: 0...max(model.duration, 1)
                ) { editing in
                    model.scrubbing = editing
                    if !editing, let target = model.seekTarget { model.seek(to: target) }
                }
                .controlSize(.small)
                Text("−" + Clock.format(max(0, model.duration - model.shownTime)))
                    .monospacedDigit()
                    .frame(minWidth: 56, alignment: .leading)
            }
            .font(.callout)
            HStack(spacing: 0) {
                HStack(spacing: 6) {
                    IslandButton(symbol: model.muted || model.volume == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                 help: "Som (M)", size: 13) { model.toggleMute() }
                    Slider(value: Binding(get: { model.muted ? 0 : model.volume }, set: { model.setVolume($0) }), in: 0...1)
                        .controlSize(.mini)
                        .frame(width: 84)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 10) {
                    IslandButton(symbol: "gobackward.10", help: "Recuar 10 s (←)", size: 18) { model.skip(-10) }
                    IslandButton(symbol: model.ended ? "arrow.counterclockwise" : (model.paused ? "play.fill" : "pause.fill"),
                                 help: "Pausa (espaço)", size: 26) { model.togglePause() }
                        .frame(width: 48)
                    IslandButton(symbol: "goforward.10", help: "Avançar 10 s (→)", size: 18) { model.skip(10) }
                }
                HStack(spacing: 8) {
                    if model.buffering {
                        ProgressView().controlSize(.small)
                        Text("a carregar…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .frame(maxWidth: 720)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    // MARK: messages

    @ViewBuilder private var notes: some View {
        VStack(spacing: 8) {
            if model.resumedAt > 0 {
                HStack(spacing: 10) {
                    Text("Retomado em \(Clock.format(model.resumedAt))")
                    Button("Recomeçar") { model.startOver() }
                        .buttonStyle(.glass)
                        .controlSize(.small)
                }
                .font(.callout)
                .padding(.leading, 16).padding(.trailing, 8).frame(height: 38)
                .glassEffect(.regular, in: .capsule)
            }
            if let note = model.switchNote { pill(note, symbol: "arrow.triangle.2.circlepath") }
            if let note = model.subError { pill(note, symbol: "exclamationmark.triangle") }
            if let note = model.nextError { pill(note, symbol: "exclamationmark.triangle") }
            if model.findingNext { pill("A procurar o próximo episódio…", symbol: "hourglass") }
        }
    }

    private func pill(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .font(.callout)
            .lineLimit(2)
            .padding(.horizontal, 16)
            .frame(minHeight: 38)
            .glassEffect(.regular, in: .capsule)
    }

    @ViewBuilder private var upNext: some View {
        if let seconds = model.countdown, let label = model.nextLabel {
            VStack(alignment: .leading, spacing: 8) {
                Text("A seguir, em \(seconds) s").font(.caption).foregroundStyle(.secondary)
                Text(label).font(.headline).lineLimit(2)
                HStack(spacing: 8) {
                    Button("Ver agora") { model.playNext() }.buttonStyle(.glassProminent)
                    Button("Cancelar") { model.cancelCountdown() }.buttonStyle(.glass)
                }
            }
            .padding(16)
            .frame(width: 260, alignment: .leading)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }

    @ViewBuilder private var center: some View {
        if let error = model.error {
            card {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 30, weight: .light))
                Text(error).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    if model.info != nil { Button("Abrir no VLC") { model.openInVLC() }.buttonStyle(.glass) }
                    Button("Fechar") { app.closePlayer() }.buttonStyle(.glassProminent)
                }
            }
        } else if model.info == nil {
            card {
                ProgressView().controlSize(.large)
                Text("A ligar aos peers…").font(.headline)
                if let label = model.current?.label, !label.isEmpty {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if !model.started {
            card {
                Text(model.subId.isEmpty && model.subs != nil ? "A preparar o vídeo…" : "A preparar o vídeo e a legenda…").font(.headline)
                VStack(alignment: .leading, spacing: 6) {
                    step(done: model.fileLoaded, model.fileLoaded ? "Vídeo pronto" : "A abrir o vídeo…")
                    step(done: model.subtitlesReady, model.subtitlesReady ? "Legenda pronta" : model.subtitleStep)
                }
                if let f = model.translationFraction {
                    ProgressView(value: f).frame(width: 240)
                }
                if model.fileLoaded {
                    Button("Começar já") { model.startNow() }.buttonStyle(.glass)
                }
            }
        }
    }

    private func step(done: Bool, _ text: String) -> some View {
        HStack(spacing: 8) {
            if done {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(text).font(.callout)
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 14, content: content)
            .padding(26)
            .frame(maxWidth: 420)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
    }
}
