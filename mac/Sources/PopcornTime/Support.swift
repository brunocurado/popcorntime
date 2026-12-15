import AppKit
import ImageIO
import SwiftUI

/// `@State` without the macro: the Command Line Tools ship no SwiftUI macro
/// plugin, so `@State` doesn't compile there. Same behaviour, built from the
/// `State` struct SwiftUI still provides.
@propertyWrapper
struct Local<Value>: DynamicProperty {
    private var state: State<Value>
    init(wrappedValue: Value) { state = State(initialValue: wrappedValue) }
    var wrappedValue: Value {
        get { state.wrappedValue }
        nonmutating set { state.wrappedValue = newValue }
    }
    var projectedValue: Binding<Value> { state.projectedValue }
}

/// The window's own material: blurs what is behind the window (wallpaper,
/// other apps), as in the Liquid Glass guide, section 4.
struct VisualEffectBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active // stays on when the window loses focus
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
    }
}

/// Frosted window background: dark glass in dark mode, the light
/// under-window material in light mode.
struct FrostedBackground: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        VisualEffectBlur(material: scheme == .dark ? .hudWindow : .underWindowBackground)
            .ignoresSafeArea()
    }
}

// MARK: - images

/// Covers and stills: fetched once, decoded at the size they are shown,
/// kept in memory and on disk.
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()

    private let memory = NSCache<NSString, CGImage>()
    private let session: URLSession
    private let lock = NSLock()
    private var inflight: [String: Task<CGImage?, Never>] = [:]

    private init() {
        memory.countLimit = 600
        let cfg = URLSessionConfiguration.default
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AppPaths.bundleId).appendingPathComponent("images")
        cfg.urlCache = URLCache(memoryCapacity: 16 << 20, diskCapacity: 400 << 20, directory: dir)
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.timeoutIntervalForRequest = 20
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
        ]
        session = URLSession(configuration: cfg)
    }

    private func key(_ url: String, _ maxPixel: Int) -> NSString { "\(maxPixel)|\(url)" as NSString }

    /// Already decoded? (no waiting: lets a view draw the picture on its first frame)
    func peek(_ url: String, maxPixel: Int) -> CGImage? {
        memory.object(forKey: key(url, maxPixel))
    }

    func image(_ url: String, maxPixel: Int) async -> CGImage? {
        let k = key(url, maxPixel)
        if let hit = memory.object(forKey: k) { return hit }
        guard let u = URL(string: url), u.scheme == "https" || u.scheme == "http" else { return nil }
        let key = k as String
        let (task, mine): (Task<CGImage?, Never>, Bool) = lock.withLock {
            if let running = inflight[key] { return (running, false) }
            let fresh = Task<CGImage?, Never> { [session, memory] in
                guard let (data, response) = try? await session.data(from: u),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                ]
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
                memory.setObject(image, forKey: k)
                return image
            }
            inflight[key] = fresh
            return (fresh, true)
        }
        let result = await task.value
        if mine { lock.withLock { inflight[key] = nil } }
        return result
    }
}

/// A picture from the web, trying each address in turn; a quiet placeholder
/// while it loads or when none works.
struct RemoteImage: View {
    let urls: [String]
    var maxPixel = 800
    var symbol = "film"

    @Local private var loaded: CGImage?
    @Local private var failed = false

    private var ready: CGImage? {
        if let loaded { return loaded }
        for u in urls { if let hit = ImageCache.shared.peek(u, maxPixel: maxPixel) { return hit } }
        return nil
    }

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary.opacity(0.6))
            if let image = ready {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else if failed {
                Image(systemName: symbol)
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(.tertiary)
            }
        }
        .task(id: urls) {
            if ready != nil { return }
            failed = false
            for u in urls where !u.isEmpty {
                if let image = await ImageCache.shared.image(u, maxPixel: maxPixel) {
                    if Task.isCancelled { return }
                    withAnimation(.easeOut(duration: 0.25)) { loaded = image }
                    return
                }
            }
            if !Task.isCancelled { failed = true }
        }
    }
}

// MARK: - small pieces

extension View {
    /// Rounded like the poster cards, with the continuous (Apple) corner.
    func rounded(_ radius: CGFloat) -> some View {
        clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// A line of small facts separated by dots: "2018 · ★ 8,4 · 149 min".
struct FactsLine: View {
    let facts: [String]
    var body: some View {
        Text(facts.filter { !$0.isEmpty }.joined(separator: "  ·  "))
    }
}

enum Fmt {
    static func rating(_ r: Double) -> String {
        r > 0 ? "★ " + String(format: "%.1f", r).replacingOccurrences(of: ".", with: ",") : ""
    }

    static func rating(_ r: String) -> String {
        guard let v = Double(r), v > 0 else { return "" }
        return rating(v)
    }

    static func megabytes(_ bytes: Double) -> String {
        bytes >= 1_073_741_824
            ? String(format: "%.1f GB", bytes / 1_073_741_824).replacingOccurrences(of: ".", with: ",")
            : String(format: "%.0f MB", bytes / 1_048_576)
    }

    static func speed(_ mbps: Double) -> String {
        String(format: "%.1f MB/s", mbps).replacingOccurrences(of: ".", with: ",")
    }

    static func date(_ iso: String) -> String {
        guard !iso.isEmpty else { return "" }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        guard let d = parser.date(from: iso) ?? plain.date(from: iso) else { return "" }
        let out = DateFormatter()
        out.locale = Locale(identifier: "pt_PT")
        out.dateStyle = .medium
        return out.string(from: d)
    }

    static func aired(_ iso: String) -> Bool {
        guard !iso.isEmpty else { return true }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let d = parser.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return true }
        return d <= Date()
    }
}

/// Where the app keeps its things. `PT_DATA_DIR` moves everything into one
/// folder (tests), so a test run never touches the real library.
enum AppPaths {
    static let bundleId = Bundle.main.bundleIdentifier ?? "app.popcorntime.mac"

    static var sandbox: URL? {
        ProcessInfo.processInfo.environment["PT_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private static func home(_ sub: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/\(sub)/\(bundleId)")
    }

    static var support: URL { sandbox?.appendingPathComponent("support") ?? home("Application Support") }
    static var cache: URL { sandbox?.appendingPathComponent("cache") ?? home("Caches") }
    static var logs: URL { sandbox?.appendingPathComponent("logs") ?? home("Logs") }
    static var library: URL { support.appendingPathComponent("library.json") }

    /// The engine: inside the app bundle; next to a development build, the
    /// repository's own `target/release`.
    static var engineBinary: URL {
        if let override = ProcessInfo.processInfo.environment["PT_ENGINE_BIN"] { return URL(fileURLWithPath: override) }
        if let inBundle = Bundle.main.url(forResource: "popcorntime-engine", withExtension: nil) { return inBundle }
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("target/release/popcorntime-engine")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: "/nonexistent/popcorntime-engine")
    }
}
