import AppKit
import CMpv
import PopcornCore
import SwiftUI

/// ⌘, — the few things worth setting: the OpenSubtitles.com account (the
/// fallback when the free sources have no Portuguese), and where things are.
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Local private var status: OpenSubtitlesStatus?
    @Local private var apiKey = ""
    @Local private var username = ""
    @Local private var password = ""
    @Local private var saving = false
    @Local private var message: String?
    @Local private var engineName: String?

    var body: some View {
        Form {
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
            status = try? await app.engine.openSubtitlesStatus()
            engineName = (try? await app.engine.ping())?.engine
        }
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
