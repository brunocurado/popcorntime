import AppKit
import CMpv
import PopcornCore
import SwiftUI

/// ⌘, — the few things worth setting: how much disk the kept films may take,
/// the OpenSubtitles.com account (the fallback when the free sources have no
/// Portuguese), and where things are.
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Local private var status: OpenSubtitlesStatus?
    @Local private var apiKey = ""
    @Local private var username = ""
    @Local private var password = ""
    @Local private var saving = false
    @Local private var message: String?
    @Local private var engineName: String?
    @Local private var limit: Double = CacheIndex.defaultLimitGB
    @Local private var confirmClear = false
    @Local private var clearing = false

    var body: some View {
        Form {
            cacheSection
            Section {
                if let s = status, s.configured {
                    LabeledContent("Conta") {
                        Text(s.username ?? "só com chave de API")
                    }
                    if let left = s.remaining {
                        LabeledContent("Downloads hoje", value: "\(left) por usar")
                    }
                    Button("Esquecer a conta", role: .destructive) { clear() }
                } else {
                    TextField("Chave de API", text: $apiKey)
                    TextField("Utilizador", text: $username)
                    SecureField("Palavra-passe", text: $password)
                    HStack {
                        Button(saving ? "A verificar…" : "Guardar") { save() }
                            .disabled(saving || apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                        Link("Criar chave em opensubtitles.com", destination: URL(string: "https://www.opensubtitles.com/consumers")!)
                            .font(.callout)
                    }
                }
                if let message {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
            } header: {
                Text("OpenSubtitles.com")
            } footer: {
                Text("Só é usada quando as fontes livres não têm legenda em português. A conta é verificada antes de ser guardada e fica no Porta-chaves do Mac.")
            }

            Section("Biblioteca") {
                let lib = app.library.state
                LabeledContent("A meio", value: "\(lib.continueWatching().count)")
                LabeledContent("Favoritos", value: "\(lib.favorites.count)")
                LabeledContent("Ver depois", value: "\(lib.watchlist.count)")
                Button("Mostrar o ficheiro da biblioteca") {
                    NSWorkspace.shared.activateFileViewerSelecting([AppPaths.library])
                }
            }

            Section("Estado") {
                LabeledContent("Leitor de vídeo", value: PTMpvPlayer.available() ? "mpv" : "em falta: brew install mpv")
                LabeledContent("Motor de torrents", value: engineName.map { $0 == "librqbit" ? "de reserva (brew install libtorrent-rasterbar)" : $0 } ?? "arranca com o primeiro filme")
                Button("Abrir a pasta dos registos") { NSWorkspace.shared.open(AppPaths.logs) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            limit = app.cache.limitGB
            await app.cache.tidy()
            status = try? await app.engine.openSubtitlesStatus()
            engineName = (try? await app.engine.ping())?.engine
        }
    }

    /// What stays on the Mac between sessions, and how much room it may take.
    @ViewBuilder private var cacheSection: some View {
        let cache = app.cache
        Section {
            LabeledContent("No Mac agora") {
                if cache.kept == nil {
                    ProgressView().controlSize(.small)
                } else {
                    Text(cache.count == 0 ? "nada guardado" : "\(Self.size(cache.usedBytes)) · \(cache.count) \(cache.count == 1 ? "título" : "títulos")")
                        .monospacedDigit()
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Espaço para a cache")
                    Spacer()
                    Text(limit == 0 ? "não guardar" : "\(Int(limit)) GB").monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: $limit, in: 0...50, step: 1) {
                    EmptyView()
                } minimumValueLabel: {
                    Text("0").font(.caption).foregroundStyle(.secondary)
                } maximumValueLabel: {
                    Text("50 GB").font(.caption).foregroundStyle(.secondary)
                } onEditingChanged: { editing in
                    if !editing { cache.setLimit(limit) }
                }
            }
            Button(clearing ? "A limpar…" : "Limpar cache", role: .destructive) { confirmClear = true }
                .disabled(clearing || cache.count == 0)
                .confirmationDialog("Apagar tudo o que está guardado?", isPresented: $confirmClear) {
                    Button("Apagar \(Self.size(cache.usedBytes))", role: .destructive) {
                        clearing = true
                        Task {
                            await cache.clear()
                            clearing = false
                        }
                    }
                    Button("Cancelar", role: .cancel) {}
                } message: {
                    Text("Saem os filmes e episódios descarregados e as legendas guardadas com eles. O que estiver a tocar agora fica. O teu progresso e os favoritos não são tocados.")
                }
        } header: {
            Text("Cache")
        } footer: {
            Text(limit == 0
                ? "Nada fica guardado: cada filme é apagado quando o fechas, como antes."
                : "O que estás a ver e o episódio seguinte ficam no Mac: fechas a app, voltas e continuas no mesmo sítio, sem descarregar outra vez. O que já viste sai sozinho; acima do limite sai primeiro o mais antigo, e o que ficar um mês parado também.")
        }
    }

    static func size(_ bytes: Double) -> String {
        let gb = bytes / 1_073_741_824
        if gb >= 1 { return String(format: "%.1f GB", gb).replacingOccurrences(of: ".", with: ",") }
        return "\(Int((bytes / 1_048_576).rounded())) MB"
    }

    private func save() {
        saving = true
        message = nil
        Task {
            defer { saving = false }
            do {
                status = try await app.engine.openSubtitlesSave(apiKey: apiKey.trimmingCharacters(in: .whitespaces), username: username, password: password)
                password = ""
                message = "Conta verificada e guardada."
            } catch {
                message = "Não foi guardada: \(error.localizedDescription)"
            }
        }
    }

    private func clear() {
        Task {
            try? await app.engine.openSubtitlesClear()
            status = try? await app.engine.openSubtitlesStatus()
            message = "Conta esquecida."
        }
    }
}
