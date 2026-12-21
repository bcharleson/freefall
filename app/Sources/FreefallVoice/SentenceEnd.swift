import Foundation

/// When a sentence is over, from how long it has been quiet and how it reads so
/// far. A finished sentence ends after a short pause; one that stops on "open
/// the" or without a full stop gets longer, so a pause to think does not cut it.
struct SentenceEnd: Equatable {
    /// Quiet after words that read as finished.
    static let pause = 0.5
    /// Quiet after words that do not.
    static let thinking = 1.2
    /// No new words for this long ends it too: music or a fan is never quiet.
    static let unchanged = 1.5
    /// The voice detector's "speech" and "quiet" levels; between them nothing changes.
    static let speechLevel: Float = 0.5
    static let quietLevel: Float = 0.35

    /// Someone started talking.
    private(set) var spoke = false
    /// Seconds of quiet since the last speech.
    private(set) var quiet = 0.0
    /// Seconds without a new word.
    private(set) var still = 0.0
    private(set) var text = ""

    /// One stretch of sound.
    mutating func heard(speech probability: Float, seconds: Double) {
        if probability >= Self.speechLevel {
            spoke = true
            quiet = 0
        } else if spoke, quiet > 0 || probability < Self.quietLevel {
            quiet += seconds
        }
        if spoke { still += seconds }
    }

    /// The whole sentence so far, read after `heard`.
    mutating func read(_ now: String) {
        if now != text { still = 0 }
        text = now
    }

    var ended: Bool {
        guard spoke else { return false }
        return quiet >= Self.thinking || (quiet >= Self.pause && Self.reads(asFinished: text))
            || (!text.isEmpty && still >= Self.unchanged)
    }

    /// Words a sentence rarely ends on.
    static let openEnded: Set<String> = [
        "a", "an", "the", "duh", "and", "or", "but", "so", "then", "to", "of", "for", "with", "from", "into",
        "my", "your", "his", "her", "their", "our", "is", "are", "because", "if", "when", "um", "uh",
    ]

    /// A full stop or question mark, and not after "the" or "and".
    static func reads(asFinished text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mark = t.last, ".?!".contains(mark), !t.hasSuffix("..") else { return false }
        let last = t.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" }).last.map { $0.lowercased() }
        return last.map { !openEnded.contains($0) } ?? false
    }
}
