import Foundation

/// Hands-free voice: the decisions about what was heard, with no audio or
/// model in them. The listening itself (FluidVoice's Parakeet models,
/// on this Mac) is in FreefallVoice; the pill and its switch are in the app.
public enum HandsFree {
    /// What to do with one finished utterance.
    public enum Action: Equatable {
        /// Send it as a request, exactly like text typed in the box.
        case request(String)
        /// Stop the running task (the same as the Stop button).
        case stop
        /// Hold the running task, or go on with the held one.
        case pause, resume
        /// Only its name was said: the next sentence is the request.
        case awake
        /// Not a request: filler, noise, talk not meant for Freefall, or its own voice.
        case ignore
    }

    /// Single words that end the running task when said on their own.
    static let stopWords: Set<String> = ["stop", "cancel", "halt", "abort", "nevermind", "never mind", "stop it", "stop that"]
    /// For the running task, and for a paused one. Otherwise they are requests
    /// ("Freefall, pause" with a video playing).
    static let pauseWords: Set<String> = ["pause", "wait", "hold on", "hold it", "pause it", "wait a second", "wait a minute"]
    static let resumeWords: Set<String> = ["resume", "continue", "go on", "carry on", "go ahead", "keep going", "unpause"]

    /// How a short "stop" is misheard. Taken only for a running task or right after the name.
    static let nearStops: Set<String> = ["stock", "stops", "stopped"]

    /// "Freefall, yes" with a confirmation open. Never without the name.
    static let approvals: Set<String> = ["yes", "yeah", "yep", "allow", "allow it", "approve", "approved", "do it", "go ahead", "ok", "okay"]

    /// Not requests on their own, but answers when Freefall has just asked something.
    static let answers: Set<String> = ["yes", "yeah", "no", "okay", "ok", "right"]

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

    // MARK: The wake word

    /// The name as the streaming model writes it: "free fall" as often as "freefall".
    static let names: [[String]] = [["freefall"], ["free", "fall"], ["freefalls"]]
    /// Near misses it writes for a clear "Freefall". Not everyday words, and taken
    /// only where a name belongs: first, or after a greeting.
    static let nearNames: [[String]] = [["threefall"], ["three", "fall"], ["freeball"], ["freefor"], ["free", "force"]]
    /// Near misses in a noisy room that are everyday words too ("free for lunch?"):
    /// the name only when a command or a question follows.
    static let everydayNames: [[String]] = [
        ["free", "for"], ["free", "four"], ["free", "full"], ["free", "fold"], ["three", "four"], ["pre", "fall"], ["prefall"],
    ]
    static let commandStarts: Set<String> = [
        "open", "close", "click", "press", "type", "scroll", "search", "find", "go", "show", "play", "pause", "stop", "cancel",
        "copy", "paste", "write", "reply", "send", "create", "make", "turn", "switch", "move", "select", "rename", "delete",
        "circle", "highlight", "point", "read", "summarize", "what", "what's", "where", "which", "who", "how", "can", "could",
    ]
    static let greetings: Set<String> = ["hey", "hay", "hi", "ok", "okay"]
    /// What "Hey" turns into in front of the name ("pay freefall scroll down").
    /// No "the", "this" or "in": "the free fall" is talk about one.
    static let leadIns: Set<String> = greetings.union(["a", "pay", "play", "very", "they", "so", "um", "uh", "please"])
    /// After the name these make it a thing, not someone being spoken to.
    static let notAName: Set<String> = ["ride", "rides", "rider", "tower", "was", "were", "of"]
    /// "Freefall, open Safari" is often heard as "freefall opens safari".
    static let verbs = ["opens": "open", "opened": "open", "scrolls": "scroll", "scrolled": "scroll", "closes": "close",
                        "closed": "close", "clicks": "click", "clicked": "click", "types": "type", "typed": "type",
                        "plays": "play", "searches": "search", "shows": "show", "goes": "go", "switches": "switch"]

    /// What was said to Freefall after its name, or nil when the name was not
    /// said at the start. "" when only the name was said.
    static func addressed(_ text: String) -> String? {
        // Words with where they end, so the request keeps its own spelling.
        var words: [(word: String, end: String.Index)] = []
        var i = text.startIndex
        while i < text.endIndex, words.count < 6 {
            guard text[i].isLetter || text[i].isNumber else { i = text.index(after: i); continue }
            var j = i
            while j < text.endIndex, text[j].isLetter || text[j].isNumber || text[j] == "'" { j = text.index(after: j) }
            words.append((text[i..<j].lowercased(), j))
            i = j
        }
        let said = words.map(\.word)
        func name(_ list: [[String]], at start: Int) -> Int? {
            list.first { said.dropFirst(start).starts(with: $0) }.map { start + $0.count }
        }
        var end = name(names + nearNames, at: 0)
        if end == nil, let first = said.first, leadIns.contains(first) {
            end = name(greetings.contains(first) ? names + nearNames : names, at: 1)
        }
        if end == nil, let near = name(everydayNames, at: 0) ?? (greetings.contains(said.first ?? "") ? name(everydayNames, at: 1) : nil),
           near < said.count, commandStarts.contains(said[near]) || verbs[said[near]] != nil {
            end = near
        }
        guard let end else { return nil }
        if end < said.count, notAName.contains(said[end]) { return nil }
        let rest = String(text[words[end - 1].end...].drop { !$0.isLetter && !$0.isNumber && !"\"'“/~$".contains($0) })
        guard end < said.count, let verb = verbs[said[end]] else { return rest }
        return verb + rest.dropFirst(said[end].count)
    }

    /// For the bar: whether what is being heard is meant for Freefall.
    public static func isAddressed(_ partial: String) -> Bool { addressed(partial) != nil }

    /// "Stop", alone or as the end of a few words: "Freefall, stop" is heard as
    /// "fall stop" and "free force stop". A wrong stop costs little, a missed one a lot.
    static func isStop(_ words: String) -> Bool {
        if stopWords.contains(words) { return true }
        let list = words.split(separator: " ")
        return list.count <= 4 && list.last == "stop"
    }

    static func isFiller(_ words: String) -> Bool { fillers.contains(words) || words.count < 2 }

    /// The text the pill shows while it hears, cut to what fits.
    public static func shown(_ partial: String, limit: Int = 60) -> String {
        let t = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > limit else { return t }
        return "…" + t.suffix(limit - 1)
    }
}

/// Who a sentence is for. With the wake word on, a sentence is a request only
/// when it starts with "Freefall", or comes within a short while of one that
/// did, so a video or someone else in the room does not drive the Mac by
/// accident. It knows words, not voices: anyone who says the name is heard.
public struct WakeGate: Equatable {
    /// How long after a request, or after its task ends, the next one needs no name.
    public static let followUp = 20.0
    /// How long after the name alone the request may start.
    public static let afterName = 8.0

    /// Off: every finished sentence is a request.
    public var needsWakeWord: Bool
    public var echo = EchoGuard()
    /// Another app is playing sound: a follow-up then needs the name too, or
    /// "Freefall, play that video" would hand the video the next 20 seconds.
    public var otherAudio = false
    private var openUntil: Double?
    /// The name was said on its own; what comes next is the request.
    private var namedUntil: Double?
    /// Why the last sentence was taken or left, for the log.
    public private(set) var why = ""
    /// The running task was asked for by voice: its end opens the follow-up window.
    private var asked = false
    /// Freefall's last words were a question.
    private var askedUser = false

    public init(needsWakeWord: Bool = true) { self.needsWakeWord = needsWakeWord }

    /// When the window closes, for the bar; nil when it is closed.
    public func awakeUntil(now: Double) -> Double? {
        [namedUntil, otherAudio ? nil : openUntil].compactMap { $0 }.filter { now < $0 }.max()
    }

    /// When a window closes next, for a timer; nil when none is open.
    public func nextClose(now: Double) -> Double? {
        [namedUntil, openUntil].compactMap { $0 }.filter { now < $0 }.min()
    }

    /// A follow-up window is open, whether or not other sound holds it back.
    public func followUpOpen(now: Double) -> Bool { openUntil.map { now < $0 } ?? false }

    /// Whether the next sentence is taken without the name.
    public func listening(now: Double) -> Bool { !needsWakeWord || awakeUntil(now: now) != nil }

    /// One finished sentence. `busy`: a task is running; `paused`: one is held.
    /// Approves the open confirmation: the name and a yes, said by the user,
    /// not Freefall's own voice. The no-name setting does not apply: a video's
    /// "yes" must not let a risky step through.
    public func approves(_ heard: String, now: Double) -> Bool {
        guard let named = HandsFree.addressed(heard) else { return false }
        return HandsFree.approvals.contains(HandsFree.normalized(named))
            && !echo.repeats(HandsFree.normalized(heard), now: now)
    }

    public mutating func hear(_ heard: String, busy: Bool, paused: Bool = false, now: Double) -> HandsFree.Action {
        let named = HandsFree.addressed(heard)
        let text = named ?? heard.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = HandsFree.normalized(text)
        let nearStop = HandsFree.nearStops.contains(words) && (busy || named != nil)
        if HandsFree.isStop(words) || nearStop, busy || paused || named != nil || listening(now: now) {
            sleep()
            why = named != nil ? "named" : busy ? "busy" : "follow-up"
            return .stop
        }
        if busy, HandsFree.pauseWords.contains(words) {
            why = named != nil ? "named" : "busy"
            return .pause
        }
        // Its own voice first: a reply can say "Freefall" too.
        if echo.repeats(HandsFree.normalized(heard), now: now) {
            why = "own voice"
            return .ignore
        }
        // Stop and pause only ever hold things back; resume hands the mouse back,
        // so "keep going" from a video must not: it needs the name, like a request.
        if paused, HandsFree.resumeWords.contains(words),
           named != nil || (listening(now: now) && !echo.speaking(now: now)) {
            why = named != nil ? "named" : "no name needed"
            return .resume
        }
        guard named != nil || (listening(now: now) && !echo.speaking(now: now)) else {
            why = listening(now: now) ? "while speaking" : followUpOpen(now: now) ? "other sound playing" : "not addressed"
            return .ignore
        }
        why = named != nil ? "named" : needsWakeWord ? "follow-up" : "no name needed"
        if named != nil, HandsFree.isFiller(words), !(askedUser && HandsFree.answers.contains(words)) {
            namedUntil = now + Self.afterName
            return .awake
        }
        if HandsFree.isFiller(words), !(askedUser && HandsFree.answers.contains(words)) {
            why = "filler"
            return .ignore
        }
        asked = true
        askedUser = false
        namedUntil = nil
        open(for: Self.followUp, now: now)
        return .request(text)
    }

    /// The task ended: a follow-up needs no name for a while, counted from the
    /// end of the spoken reply. Nothing opens for a task started another way.
    public mutating func taskEnded(now: Double) {
        guard asked else { return }
        asked = false
        open(for: Self.followUp, now: max(now, echo.spokenUntil ?? now))
    }

    /// Freefall said something: after a question "yes" and "no" are answers.
    public mutating func freefallSaid(_ text: String) {
        askedUser = text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
    }

    /// Back to needing the name.
    public mutating func sleep() {
        askedUser = false
        openUntil = nil
        namedUntil = nil
        asked = false
    }

    private mutating func open(for seconds: Double, now: Double) { openUntil = max(openUntil ?? 0, now + seconds) }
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

    /// The estimated end of the last reply still being spoken or remembered.
    var spokenUntil: Double? { lines.map(\.until).max() }

    /// Most of `words` (normalized) is in a recent reply.
    func repeats(_ words: String, now: Double) -> Bool {
        let heard = words.split(separator: " ").map(String.init)
        guard !heard.isEmpty else { return false }
        return lines.contains { line in
            guard now - line.at <= Self.memory else { return false }
            let said = Set(line.words)
            return Double(heard.filter { said.contains($0) }.count) / Double(heard.count) >= 0.7
        }
    }
}
