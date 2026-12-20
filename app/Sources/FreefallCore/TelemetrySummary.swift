import Foundation

/// What the telemetry logs add up to, for Settings > Telemetry and the menu:
/// lag as the user feels it, where the time goes, tool calls, and each model.
/// The same two kinds of log as `freefall report` (src/freefall/report.py).
/// Logs from before 2026-12-19 hold words; none of them are read into this.
public struct TelemetrySummary: Equatable, Sendable {
    /// Milliseconds: the middle one, and the one 5% are slower than.
    public struct Stat: Equatable, Sendable {
        public let count: Int, typical: Double, slow: Double
        public init?(_ values: [Double]) {
            guard !values.isEmpty else { return nil }
            let v = values.sorted()
            func at(_ q: Double) -> Double { v[min(v.count - 1, Int((q * Double(v.count - 1)).rounded(.toNearestOrEven)))] }
            (count, typical, slow) = (v.count, at(0.5), at(0.95))
        }
    }
    public struct Row: Equatable, Sendable, Identifiable {
        public let name: String, stat: Stat
        public var id: String { name }
    }
    public struct Tool: Equatable, Sendable, Identifiable {
        public let verb: String, calls: Int, failed: Int, stat: Stat?
        public var id: String { verb }
    }
    public struct Model: Equatable, Sendable, Identifiable {
        public let name: String, tasks: Int, finished: Int, firstToken: Stat?, turn: Stat?
        public var id: String { name }
    }
    public struct Call: Equatable, Sendable {
        public let verb: String, ms: Double?, failed: String?
    }
    public struct Run: Equatable, Sendable, Identifiable {
        public let id: String
        public var started = Date.distantPast
        public var model = "", mode = "", status = "unfinished", error: String?
        public var seconds: Double?, turns = 0, replyMs: Double?, calls: [Call] = [], apps: [String] = []
        var instant = false, firstToken: [Double] = [], turnMs: [Double] = []
        public var finished: Bool { status == "done" || status == "asked" }
    }

    public var tasks = 0, finished = 0, inputTokens = 0, outputTokens = 0
    public var lag: [Row] = [], stages: [Row] = [], tools: [Tool] = [], models: [Model] = []
    public var recent: [Run] = []

    public static let lagNames = [("thinking", "Thinking shown"), ("reply", "First reply"), ("action", "First action"), ("end", "Finished")]
    static let stageNames = [("observation", "See the screen"), ("transport", "Reach the model"), ("inference", "Model thinks"),
                             ("dispatch", "Check and send"), ("app_response", "App reacts")]

    public init() {}

    /// `days`: logs changed since then. Reads whole files, so call it off the main thread.
    public static func read(_ folder: URL, days: Double, now: Date = Date()) -> TelemetrySummary {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var runs: [Run] = [], marks: [[String: Any]] = [], out = TelemetrySummary()
        var stages: [String: [Double]] = [:]
        for f in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where f.pathExtension == "jsonl" {
            guard let changed = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(changed) <= days * 86400 else { continue }
            let events = lines(f)
            if f.lastPathComponent.hasPrefix("app-") {
                marks += events.filter { $0["type"] as? String == "mark" }
            } else {
                runs += out.session(f.deletingPathExtension().lastPathComponent, events, &stages)
            }
        }
        var replies: [String: Double] = [:]
        for m in marks where m["what"] as? String == "end" {
            if let run = m["run"] as? String, let task = m["task"] as? String { replies["\(run)/\(task)"] = number(m["reply_ms"]) }
        }
        for i in runs.indices { runs[i].replyMs = replies[runs[i].id] }
        out.tasks = runs.count
        out.finished = runs.filter(\.finished).count
        out.lag = lagNames.compactMap { key, name in
            Stat(marks.filter { $0["what"] as? String == key }.compactMap { number($0["ms"]) }).map { Row(name: name, stat: $0) }
        }
        out.stages = stageNames.compactMap { key, name in Stat(stages[key] ?? []).map { Row(name: name, stat: $0) } }
        out.tools = Dictionary(grouping: runs.flatMap(\.calls), by: \.verb).map { verb, calls in
            Tool(verb: verb, calls: calls.count, failed: calls.filter { $0.failed != nil }.count, stat: Stat(calls.compactMap(\.ms)))
        }.sorted { ($1.calls, $0.verb) < ($0.calls, $1.verb) }
        out.models = Dictionary(grouping: runs.filter { !$0.instant && !$0.model.isEmpty }, by: \.model).map { name, runs in
            Model(name: name, tasks: runs.count, finished: runs.filter(\.finished).count,
                  firstToken: Stat(runs.flatMap(\.firstToken)), turn: Stat(runs.flatMap(\.turnMs)))
        }.sorted { ($1.firstToken?.typical ?? -1, $0.name) < ($0.firstToken?.typical ?? -1, $1.name) }  // slowest first
        out.recent = Array(runs.sorted { $0.started > $1.started }.prefix(12))
        return out
    }

    /// One brain session's tasks, which run one at a time.
    private mutating func session(_ name: String, _ events: [[String: Any]], _ stages: inout [String: [Double]]) -> [Run] {
        var runs: [Run] = [], start = 0.0
        for e in events {
            let type = e["type"] as? String ?? ""
            if type == "task_start" {
                var r = Run(id: "\(name)/\(e["task_id"].map { "\($0)" } ?? "\(runs.count)")")
                r.started = Self.number(e["wall"]).map { Date(timeIntervalSince1970: $0) } ?? .distantPast
                r.model = Self.code(e["provider"]) ?? ""
                r.mode = Self.code(e["mode"]) ?? ""
                r.instant = e["instant"] is String
                start = Self.number(e["t"]) ?? 0
                runs.append(r)
                continue
            }
            guard let i = runs.indices.last else { continue }
            switch type {
            case "turn":
                if let app = e["front"] as? String, !runs[i].apps.contains(app) { runs[i].apps.append(String(app.prefix(64))) }
            case "turn_done":
                runs[i].turns += 1
                Self.number(e["ttft_ms"]).map { runs[i].firstToken.append($0) }
                Self.number(e["ms"]).map { runs[i].turnMs.append($0) }
                inputTokens += Int(Self.number(e["input_tokens"]) ?? 0)
                outputTokens += Int(Self.number(e["output_tokens"]) ?? 0)
            case "timing":
                let clocks = e["clocks"] as? [String: Any] ?? [:], extra = e["extra"] as? [String: Any] ?? [:]
                if !runs[i].instant {
                    for (key, _) in Self.stageNames { Self.number(clocks[key]).map { stages[key, default: []].append($0) } }
                }
                let failed = (extra["error"] as? String).map(Self.errorCode)
                    ?? (extra["verdict"] as? String == "deny" ? "refused" : nil)
                runs[i].calls.append(Call(verb: Self.verb(e["command"] as? String ?? ""), ms: Self.number(clocks["dispatch"]), failed: failed))
            case "run_done":
                runs[i].status = Self.code(e["status"]) ?? "other"
                runs[i].error = (e["error"] as? String).map(Self.errorCode)
                runs[i].seconds = Self.number(e["t"]).map { $0 - start }
            default:
                break
            }
        }
        return runs
    }

    /// Readable lines only: the last one may still be being written.
    private static func lines(_ file: URL) -> [[String: Any]] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return data.split(separator: 0x0A).compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    private static func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }

    private static func code(_ v: Any?) -> String? { (v as? String).flatMap { EventLog.isCode($0) && !$0.contains(" ") ? $0 : nil } }

    /// The command's name, never what follows it.
    static func verb(_ line: String) -> String {
        let word = line.prefix { $0.isLetter || $0 == "_" }.lowercased()
        return CommandParser.verbs.contains(word) || word == "repeat" ? word : "other"
    }

    /// "stale_target: …" is "stale_target"; a message in words is "other".
    static func errorCode(_ text: String) -> String {
        let head = text.prefix { $0 != ":" }
        return head.range(of: "^[A-Za-z0-9_]{1,40}$", options: .regularExpression) != nil ? String(head) : "other"
    }
}
