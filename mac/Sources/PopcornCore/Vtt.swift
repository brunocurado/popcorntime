import Foundation

public struct Cue: Hashable, Sendable {
    public var start: Double
    public var end: Double
    public var text: String
    public init(start: Double, end: Double, text: String) { self.start = start; self.end = end; self.text = text }
}

public enum Vtt {
    static func time(_ s: String) -> Double? {
        // [hh:]mm:ss.mmm (comma accepted)
        let t = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = t.split(separator: ":").map(String.init)
        guard parts.count == 2 || parts.count == 3, let sec = Double(parts[parts.count - 1]),
              let min = Double(parts[parts.count - 2]) else { return nil }
        let h = parts.count == 3 ? (Double(parts[0]) ?? 0) : 0
        return h * 3600 + min * 60 + sec
    }

    /// WebVTT → cues (what the sync needs: when each line is on screen).
    public static func parse(_ vtt: String) -> [Cue] {
        var cues: [Cue] = []
        let text = vtt.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for block in text.components(separatedBy: "\n\n") {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let i = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let sides = lines[i].components(separatedBy: "-->")
            guard sides.count == 2, let start = time(sides[0]),
                  let endToken = sides[1].split(whereSeparator: \.isWhitespace).first,
                  let end = time(String(endToken)) else { continue }
            let body = lines[(i + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty { cues.append(Cue(start: start, end: end, text: body)) }
        }
        return cues
    }

    /// How a subtitle that recaps earlier episodes begins ("Anteriormente em Westworld...").
    static let recapOpeners = ["anteriormente", "previously on", "previously in", "nos episódios anteriores",
                               "no episódio anterior", "nos capítulos anteriores", "en episodios anteriores",
                               "en capítulos anteriores", "précédemment", "last time on",
                               "negli episodi precedenti", "zuvor bei", "was bisher geschah"]

    /// The subtitle opens with a recap. A release cut without it then runs a
    /// recap's length (a minute or more) ahead of every line, so until the
    /// sync has measured the file these lines cannot be trusted.
    public static func opensWithRecap(_ cues: [Cue]) -> Bool {
        let lead = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—♪#[]("))
        return cues.prefix(3).contains { cue in
            guard cue.start < 90 else { return false }
            let plain = cue.text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .lowercased().trimmingCharacters(in: lead)
            return recapOpeners.contains { plain.hasPrefix($0) }
        }
    }

    /// SRT → WebVTT, for a subtitle file dropped onto the player.
    public static func fromSrt(_ srt: String) -> String {
        var body = srt
        if body.hasPrefix("\u{FEFF}") { body.removeFirst() }
        body = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("WEBVTT") { return body }
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            line.contains("-->") ? line.replacingOccurrences(of: ",", with: ".") : String(line)
        }
        return "WEBVTT\n\n" + lines.joined(separator: "\n")
    }
}

/// YTS and Cinemeta name genres in English; the interface shows them in Portuguese.
public enum Genres {
    /// (value the YTS API takes, label)
    public static let movies: [(value: String, label: String)] = [
        ("", "Todos"), ("action", "Ação"), ("adventure", "Aventura"), ("animation", "Animação"),
        ("biography", "Biografia"), ("comedy", "Comédia"), ("crime", "Crime"), ("documentary", "Documentário"),
        ("drama", "Drama"), ("family", "Família"), ("fantasy", "Fantasia"), ("sci-fi", "Ficção científica"),
        ("film-noir", "Film-noir"), ("war", "Guerra"), ("history", "História"), ("mystery", "Mistério"),
        ("music", "Música"), ("musical", "Musical"), ("romance", "Romance"), ("sport", "Desporto"),
        ("thriller", "Suspense"), ("horror", "Terror"), ("western", "Western"),
    ]

    /// (value Cinemeta takes, label)
    public static let series: [(value: String, label: String)] = [
        ("", "Todas"), ("Action", "Ação"), ("Adventure", "Aventura"), ("Animation", "Animação"),
        ("Biography", "Biografia"), ("Comedy", "Comédia"), ("Crime", "Crime"), ("Documentary", "Documentário"),
        ("Drama", "Drama"), ("Family", "Família"), ("Fantasy", "Fantasia"), ("Sci-Fi", "Ficção científica"),
        ("War", "Guerra"), ("History", "História"), ("Mystery", "Mistério"), ("Reality-TV", "Reality"),
        ("Romance", "Romance"), ("Sport", "Desporto"), ("Thriller", "Suspense"), ("Talk-Show", "Talk-show"),
        ("Horror", "Terror"), ("Western", "Western"),
    ]

    static let byEnglish: [String: String] = {
        var d: [String: String] = ["science fiction": "Ficção científica", "news": "Notícias", "game-show": "Concurso", "short": "Curta"]
        for (v, l) in movies + series where !v.isEmpty { d[v.lowercased()] = l }
        return d
    }()

    /// "Sci-Fi" → "Ficção científica"; unknown names stay as they are.
    public static func label(_ english: String) -> String {
        byEnglish[english.lowercased()] ?? english
    }
}
