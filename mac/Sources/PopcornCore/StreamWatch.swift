import Foundation

/// Watches one source while it plays and says when it should be given up:
/// too slow for this film's bitrate, or dead (nobody is sending anything).
/// Fed once a second with what the engine reports.
public struct StreamWatch: Sendable {
    public enum Verdict: Equatable, Sendable {
        /// bytes/s it manages, bytes/s the film needs
        case slow(speed: Double, need: Double)
        /// seconds with nothing coming in
        case dead(seconds: Double)
    }

    /// Give a new source this long before judging it.
    public static let grace: Double = 25
    /// Before the film is open its length and what is buffered are unknown,
    /// so "too slow for this film" is a guess: wait this long before guessing.
    public static let openGrace: Double = 60
    /// Speed is averaged over this window.
    public static let window: Double = 20
    /// Download must beat the film's own bitrate by this much…
    public static let factor = 1.1
    /// …unless this much film is already buffered ahead.
    public static let aheadOk: Double = 90
    /// Nothing at all for this long, with the file unfinished: dead.
    public static let deadAfter: Double = 20
    /// A dead source is left only when the buffer is nearly used up: what is
    /// already on this Mac gets watched first.
    public static let deadAhead: Double = 45
    /// Less than this in the window counts as nothing (keep-alives, a stray block).
    public static let trickle: Double = 64 * 1024

    private var samples: [(t: Double, bytes: Double)] = []
    private var started: Double?
    private var lastMove: Double?
    private var lastBytes: Double = -1

    public init() {}

    /// Bytes per second the film needs: size over length (a guess when unknown).
    public static func neededRate(fileSize: Double, duration: Double, episode: Bool) -> Double {
        let d = duration > 0 ? duration : (episode ? 45 * 60 : 110 * 60)
        return fileSize / d
    }

    /// `now` in seconds (any clock that only moves forward).
    /// `starting`: the engine is still fetching only the two ends of the file
    /// (a few MB, on purpose): its speed says nothing yet, the clock waits.
    /// `loaded`: the player has the film open (length and buffer are real).
    public mutating func feed(now: Double, progressBytes: Double, totalBytes: Double, ahead: Double,
                              fileSize: Double, duration: Double, episode: Bool,
                              starting: Bool = false, loaded: Bool = true) -> Verdict? {
        if starting, progressBytes > lastBytes {
            // bytes are coming in and the start is not over: nothing to judge
            lastBytes = progressBytes
            started = nil
            lastMove = now
            samples = []
            return nil
        }
        if started == nil { started = now; lastMove = lastMove ?? now }
        if progressBytes > lastBytes + Self.trickle || lastBytes < 0 {
            lastBytes = progressBytes
            lastMove = now
        }
        samples.append((now, progressBytes))
        samples.removeAll { now - $0.t > Self.window + 2 }
        let complete = totalBytes > 0 && progressBytes >= totalBytes * 0.98
        guard !complete, let started, now - started >= Self.grace else { return nil }
        if let lastMove, now - lastMove >= Self.deadAfter {
            return ahead < Self.deadAhead ? .dead(seconds: now - lastMove) : nil
        }
        guard loaded || now - started >= Self.openGrace else { return nil }
        guard let first = samples.first, now - first.t >= Self.window * 0.75 else { return nil }
        let speed = (progressBytes - first.bytes) / (now - first.t)
        let need = Self.neededRate(fileSize: fileSize, duration: duration, episode: episode)
        if speed < need * Self.factor, ahead < Self.aheadOk { return .slow(speed: speed, need: need) }
        return nil
    }
}
