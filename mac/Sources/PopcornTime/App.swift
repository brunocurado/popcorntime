import AppKit
import PopcornCore
import SwiftUI

@MainActor let appModel = AppModel()

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["PT_BG"] != nil {
            // tests: run without a Dock icon and without coming to the front
            NSApp.setActivationPolicy(.accessory)
        }
        Autotest.runIfAsked()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        appModel.shutdown()
    }
}

@main
struct PopcornTimeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Popcorn Time", id: "main") {
            RootView()
                .environment(appModel)
                .task {
                    // the torrent engine takes a moment to find its feet (DHT): start it now
                    // (not for the interface self-test, which plays nothing)
                    let env = ProcessInfo.processInfo.environment
                    guard env["PT_AUTOTEST"] != "ui" || env["PT_WARM"] != nil else { return }
                    try? await Task.sleep(for: .seconds(2))
                    let engine = await appModel.engine.streamWarm()
                    if engine == "librqbit" {
                        appModel.slowEngine = true
                        AppLog.write("slow-engine", ["engine": "librqbit"])
                    }
                    // what is on disk from other days: seen, too old or over the limit goes now
                    await appModel.cache.tidy()
                    // new episodes of the shows being followed
                    await appModel.loadFollowedShows()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1240, height: 800)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("Catálogo") {
                Button("Filmes") { appModel.tab = .movies; appModel.path = [] }
                    .keyboardShortcut("1", modifiers: .command)
                Button("Séries") { appModel.tab = .series; appModel.path = [] }
                    .keyboardShortcut("2", modifiers: .command)
            }
        }

        Settings {
            SettingsView().environment(appModel)
        }
    }
}
