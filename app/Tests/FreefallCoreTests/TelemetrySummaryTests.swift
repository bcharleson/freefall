import Foundation
import Testing
@testable import FreefallCore

/// Synthetic logs only.
@Suite struct TelemetrySummaryTests {
    func folder(_ files: [String: [[String: Any]]]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("telemetry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, events) in files {
            let lines = try events.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            try (lines.joined(separator: "\n") + "\nnot json\n").write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        return dir
    }

    func run(_ id: String, _ model: String, ttft: [Double], status: String = "done", wall: Double = 1_797_000_000) -> [[String: Any]] {
        [["type": "task_start", "t": 10, "task_id": id, "wall": wall, "provider": model, "mode": "drive"]]
            + ttft.map { ["type": "turn_done", "t": 11, "ttft_ms": $0, "ms": $0 * 2, "input_tokens": 100, "output_tokens": 5] }
            + [["type": "timing", "command": "click 10 20", "clocks": ["dispatch": 40, "inference": 300], "extra": [String: Any]()],
               ["type": "timing", "command": "press cmd+t", "clocks": ["dispatch": 60], "extra": ["error": "stale_target: the Pay now button"]],
               ["type": "run_done", "t": 14, "status": status]]
    }

    @Test func addsUpLagModelsAndToolCalls() throws {
        let dir = try folder([
            "brain.jsonl": run("1", "openai:fast", ttft: [200, 400, 300]) + run("2", "ollama:slow", ttft: [4000], status: "max_turns"),
            "app-2026-12-19.jsonl": [["type": "mark", "what": "reply", "ms": 900],
                                     ["type": "mark", "what": "end", "ms": 4000, "run": "brain", "task": "1", "reply_ms": 900]],
        ])
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = TelemetrySummary.read(dir, days: 1)
        #expect(t.tasks == 2 && t.finished == 1 && t.inputTokens == 400 && t.outputTokens == 20)
        #expect(t.lag.map(\.name) == ["First reply", "Finished"] && t.lag[0].stat.typical == 900)
        // The slowest model is first: the one that needs work.
        #expect(t.models.map(\.name) == ["ollama:slow", "openai:fast"])
        #expect(t.models[1].firstToken?.typical == 300 && t.models[1].turn?.typical == 600 && t.models[0].finished == 0)
        #expect(t.tools.map(\.verb) == ["click", "press"] && t.tools.map(\.failed) == [0, 2])
        #expect(t.recent.first { $0.id == "brain/1" }?.replyMs == 900)
        #expect(t.recent[0].seconds == 4 && t.recent[0].calls[1].failed == "stale_target")
    }

    /// A log from before the filter has the words in it; none come out.
    @Test func wordsInAnOlderLogAreNeverShown() throws {
        let secret = "hunter2"
        let dir = try folder(["old.jsonl": [
            ["type": "task_start", "t": 0, "task_id": "1", "title": "log in with \(secret)", "provider": "openai:m"],
            ["type": "timing", "command": "type \"\(secret)\"", "clocks": ["dispatch": 5], "extra": ["error": "could not type \(secret)"]],
            ["type": "timing", "command": "\(secret) 1 2", "clocks": [String: Any](), "extra": [String: Any]()],
            ["type": "run_done", "t": 1, "status": "done", "summary": secret, "error": "said \(secret)"],
        ], "app-2026-12-01.jsonl": [["type": "heard", "text": secret], ["type": "mark", "what": secret, "ms": 3]]])
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = TelemetrySummary.read(dir, days: 1)
        #expect(t.tasks == 1 && t.tools.map(\.verb).sorted() == ["other", "type"])
        #expect(!String(describing: t).contains(secret))
    }

    @Test func onlyTheDaysAskedForAndAnEmptyFolder() throws {
        let dir = try folder(["a.jsonl": run("1", "openai:m", ttft: [1])])
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(TelemetrySummary.read(dir, days: 7, now: Date().addingTimeInterval(8 * 86400)).tasks == 0)
        #expect(TelemetrySummary.read(dir.appendingPathComponent("none"), days: 7) == TelemetrySummary())
    }
}
