import Foundation

/// Telemetry the user can turn on (Settings > Telemetry): one JSON line per
/// event, in a folder only this user can read, kept for 30 days. The brain
/// writes its own files next to these; `TelemetrySummary` and `freefall report`
/// read both. Nothing here is ever sent anywhere.
///
/// It holds what happened and how long it took, never words: text is kept only
/// in the fields of `codes`, and only when it looks like one (the brain's half
/// is telemetry_filter.py).
public final class EventLog: @unchecked Sendable {
    public static let keepDays = 30.0

    public static var defaultFolder: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Freefall/sessions", isDirectory: true)
    }

    /// Fields whose values are the app's own words ("hands-free", "not addressed").
    static let codes: Set<String> = ["via", "what", "state", "action", "why", "task", "run", "model", "mode", "error",
                                     "version", "macos", "capture", "speech_model", "how"]

    static func isCode(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z0-9][A-Za-z0-9_.:/+ -]{0,79}$", options: .regularExpression) != nil
    }

    public let folder: URL
    private let queue = DispatchQueue(label: "ai.freefall.eventlog", qos: .utility)

    public init(folder: URL = EventLog.defaultFolder, now: Date = Date()) {
        self.folder = folder
        queue.async { Self.prune(folder, now: now) }
    }

    /// `app-2026-12-19.jsonl`, by the local day.
    public static func fileName(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let d = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "app-%04d-%02d-%02d.jsonl", d.year ?? 0, d.month ?? 0, d.day ?? 0)
    }

    public func write(_ type: String, _ fields: [String: Any] = [:], at date: Date = Date()) {
        var record = fields.filter { key, value in
            if let s = value as? String { return Self.codes.contains(key) && Self.isCode(s) }
            return value is NSNumber
        }
        record["type"] = type
        record["wall"] = (date.timeIntervalSince1970 * 1000).rounded() / 1000
        guard JSONSerialization.isValidJSONObject(record),
              var line = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return }
        line.append(0x0A)
        let url = folder.appendingPathComponent(Self.fileName(date))
        queue.async { Self.append(line, to: url) }
    }

    /// Waits for what was written so far (tests, quitting).
    public func flush() { queue.sync {} }

    private static func append(_ line: Data, to url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: line)
    }

    /// Only logs (`*.jsonl`) older than `keepDays`, the brain's included.
    static func prune(_ folder: URL, now: Date) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files where f.pathExtension == "jsonl" {
            guard let changed = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(changed) > keepDays * 86400 else { continue }
            try? fm.removeItem(at: f)
        }
    }
}

/// How long one request took, as the user feels it: from their last word (or
/// from sending typed text) to the first sign of thinking, the first reply on
/// screen, the first action and the end. One request at a time.
public struct RequestClock {
    public typealias Event = (type: String, fields: [String: Any])
    private struct Open {
        let via: String
        let start: Double
        var task: String?
        var marks: [String: Int] = [:]
    }

    private var open: Open?

    public init() {}

    /// `saidAt`: when the last word was heard; nil when there was no speech.
    public mutating func begin(via: String, text: String, saidAt: Double? = nil, now: Double) -> [Event] {
        let cut = finish("replaced", now: now)
        open = Open(via: via, start: saidAt ?? now)
        return cut + [("request", ["via": via, "words": text.split(whereSeparator: \.isWhitespace).count])]
    }

    /// The first time `what` happens for this request; nil after that.
    public mutating func mark(_ what: String, now: Double) -> Event? {
        guard var o = open, o.marks[what] == nil else { return nil }
        let ms = Self.ms(now - o.start)
        o.marks[what] = ms
        open = o
        return ("mark", ["via": o.via, "what": what, "ms": ms])
    }

    /// A task the user started changed state. A task with no request before it
    /// (push to talk, a routine) is timed from here, as "other".
    public mutating func task(_ id: String, state: String, title: String, now: Double) -> [Event] {
        if state == "active" {
            if let task = open?.task { return task == id ? [] : beginOther(id, title, now) }
            guard open != nil else { return beginOther(id, title, now) }
            open?.task = id
            return []
        }
        guard state == "done" || state == "stopped", let task = open?.task, task == id else { return [] }
        return finish(state, now: now)
    }

    private mutating func beginOther(_ id: String, _ title: String, _ now: Double) -> [Event] {
        let events = begin(via: "other", text: title, now: now)
        open?.task = id
        return events
    }

    private mutating func finish(_ state: String, now: Double) -> [Event] {
        guard let o = open else { return [] }
        open = nil
        var end: [String: Any] = ["via": o.via, "what": "end", "ms": Self.ms(now - o.start), "state": state,
                                  "replied": o.marks["reply"] != nil]
        end["task"] = o.task
        end["reply_ms"] = o.marks["reply"]
        return [("mark", end)]
    }

    static func ms(_ seconds: Double) -> Int { Int((seconds * 1000).rounded()) }
}
