import Foundation

/// Hands-free voice: the decisions about what was heard, with no audio or
/// model in them. The listening itself (FluidVoice's streaming Parakeet model,
/// on this Mac) is in FreefallVoice; the pill and its switch are in the app.
public enum HandsFree {
    /// What to do with one finished utterance.
    public enum Action: Equatable {
        /// Send it as a request, exactly like text typed in the box.
        case request(String)
        /// Stop the running task (the same as the Stop button).
        case stop
        /// Not a request: filler, noise, or Freefall hearing its own voice.
        case ignore
    }

    /// Single words that end the running task when said on their own.
    static let stopWords: Set<String> = ["stop", "cancel", "halt", "abort", "nevermind", "never mind", "stop it", "stop that"]

    /// Utterances that are never a request.
    static let fillers: Set<String> = [
        "", "um", "uh", "uhm", "hmm", "hm", "mm", "mhm", "ah", "oh", "okay", "ok", "yeah", "yes", "no",
        "thanks", "thank you", "right", "so", "and", "the", "a", "huh",
    ]

    /// Words, lowercased, without punctuation: "Stop!" and "stop." are "stop".
    static func normalized(_ text: String) -> String {
        let kept = text.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    /// The model writes "Freefall, open Safari" as said; the request is the rest.
    static func withoutWakeWord(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["hey freefall", "ok freefall", "okay freefall", "freefall"] {
            guard t.lowercased().hasPrefix(prefix) else { continue }
            let rest = t.dropFirst(prefix.count)
            // Only a whole word: "Freefalling" is not the wake word.
            guard rest.first.map({ !$0.isLetter }) ?? true else { continue }
            // Only what separates it from the request: "Freefall, open Safari." keeps its full stop.
            return String(rest.drop { " ,.!?:;-".contains($0) || $0.isWhitespace })
        }
        return t
    }

    /// `echo`: what Freefall said out loud lately, so its own voice coming back
    /// through the microphone is not sent as a request.
    public static func classify(_ heard: String, echo: EchoGuard = EchoGuard(), now: Double = 0) -> Action {
        let text = withoutWakeWord(heard)
        let words = normalized(text)
        if stopWords.contains(words) || words == "freefall stop" { return .stop }
        if fillers.contains(words) || words.count < 3 { return .ignore }
        if echo.isEcho(words, now: now) { return .ignore }
        return .request(text)
    }

    /// The text the pill shows while it hears, cut to what fits.
    public static func shown(_ partial: String, limit: Int = 60) -> String {
        let t = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > limit else { return t }
        return "…" + t.suffix(limit - 1)
    }
}

/// Freefall's spoken replies come back through the microphone. While a reply
/// is being spoken (estimated from its length) nothing is sent, and for a
/// while after, an utterance that is mostly the same words is dropped.
public struct EchoGuard: Equatable {
    struct Line: Equatable {
        let words: [String]
        let until: Double  // estimated end of speaking
        let at: Double
    }

    var lines: [Line] = []
    /// Spoken words a second (a slow voice), plus a margin for the tail.
    static let wordsPerSecond = 2.5
    static let margin = 1.0
    /// How long a reply is remembered for the same-words check.
    static let memory = 20.0

    public init() {}

    /// Freefall said `text` at `now` (seconds, any monotonic clock).
    public mutating func said(_ text: String, now: Double) {
        let words = HandsFree.normalized(text).split(separator: " ").map(String.init)
        guard !words.isEmpty else { return }
        let duration = Double(words.count) / Self.wordsPerSecond + Self.margin
        lines.append(Line(words: words, until: now + duration, at: now))
        lines.removeAll { now - $0.at > Self.memory }
    }

    /// True while a reply is still being spoken.
    public func speaking(now: Double) -> Bool { lines.contains { now < $0.until } }

    /// `words`: normalized. Echo when Freefall is still talking, or when most
    /// of what was heard is in a recent reply.
    public func isEcho(_ words: String, now: Double) -> Bool {
        if speaking(now: now) { return true }
        let heard = words.split(separator: " ").map(String.init)
        guard !heard.isEmpty else { return false }
        for line in lines where now - line.at <= Self.memory {
            let said = Set(line.words)
            let shared = heard.filter { said.contains($0) }.count
            if Double(shared) / Double(heard.count) >= 0.7 { return true }
        }
        return false
    }
}
