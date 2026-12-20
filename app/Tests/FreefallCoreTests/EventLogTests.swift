import Foundation
import Testing
@testable import FreefallCore

@Suite struct EventLogTests {
    func folder() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("eventlog-\(UUID().uuidString)") }

    @Test func writesOwnerOnlyLinesAndDropsOldLogs() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = EventLog(folder: dir)
        let day = Date(timeIntervalSince1970: 1_797_000_000)
        log.write("heard", ["action": "ignore"], at: day)
        log.write("mark", ["ms": 12], at: day)
        log.flush()
        let file = dir.appendingPathComponent(EventLog.fileName(day))
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 2 && lines[0].contains("\"type\":\"heard\""))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        let other = dir.appendingPathComponent("keep.txt")
        try Data().write(to: other)
        EventLog.prune(dir, now: Date().addingTimeInterval(40 * 86400))
        #expect(!FileManager.default.fileExists(atPath: file.path) && FileManager.default.fileExists(atPath: other.path))
    }

    @Test func aLogKeepsNumbersAndCodesAndNoWords() throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = EventLog(folder: dir)
        log.write("heard", ["text": "my password is hunter2", "why": "not addressed", "words": 4, "model": "a\nhunter2",
                            "error": "https://example.test/?token=hunter2"])
        log.flush()
        let file = try #require(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        let line = try String(contentsOf: file, encoding: .utf8)
        #expect(!line.contains("hunter2") && line.contains("\"words\":4") && line.contains("not addressed"))
    }

    @Test func theEndSaysWhenTheReplyCameAndWhichTask() {
        var c = RequestClock()
        let began = c.begin(via: "typed", text: "open my secret notes", now: 0)
        #expect(!String(describing: began).contains("secret"))
        _ = c.task("3", state: "active", title: "open my secret notes", now: 0.1)
        _ = c.mark("reply", now: 1.2)
        let end = c.task("3", state: "done", title: "open my secret notes", now: 2)
        #expect(end.first?.fields["reply_ms"] as? Int == 1200 && end.first?.fields["task"] as? String == "3")
        #expect(!String(describing: end).contains("secret"))
    }

    @Test func clockCountsFromTheLastWordAndMarksOnce() {
        var c = RequestClock()
        _ = c.begin(via: "hands-free", text: "hello", saidAt: 10, now: 11)
        #expect(c.task("1", state: "active", title: "hello", now: 11.1).isEmpty)
        #expect(c.mark("reply", now: 12.5)?.fields["ms"] as? Int == 2500)
        #expect(c.mark("reply", now: 13) == nil)
        let end = c.task("1", state: "done", title: "hello", now: 13)
        #expect(end.count == 1 && end[0].fields["ms"] as? Int == 3000 && end[0].fields["replied"] as? Bool == true)
        #expect(c.mark("action", now: 14) == nil)
    }

    /// A new request while one runs: the old task's late end is not the new one's.
    @Test func aReplacedRequestEndsOnce() {
        var c = RequestClock()
        _ = c.begin(via: "typed", text: "a", now: 0)
        _ = c.task("1", state: "active", title: "a", now: 0)
        let next = c.begin(via: "typed", text: "b", now: 1)
        #expect(next.map(\.type) == ["mark", "request"] && next[0].fields["state"] as? String == "replaced")
        #expect(c.task("1", state: "stopped", title: "a", now: 1.1).isEmpty)
        _ = c.task("2", state: "active", title: "b", now: 1.2)
        #expect(c.task("2", state: "done", title: "b", now: 2).count == 1)
    }

    @Test func aTaskStartedAnotherWayIsTimedToo() {
        var c = RequestClock()
        #expect(c.task("7", state: "active", title: "push to talk", now: 5).first?.fields["via"] as? String == "other")
        #expect(c.task("7", state: "done", title: "push to talk", now: 6).first?.fields["ms"] as? Int == 1000)
    }
}

@Suite struct ReplyTrackerTests {
    func task(_ state: String, _ note: String? = nil, origin: String = "user") -> TaskUpdated {
        TaskUpdated(taskID: "1", state: state, title: "can you hear me?", notes: note.map { [$0] }, origin: origin)
    }

    @Test func aSilentEndShowsItsSummaryOnce() {
        var r = ReplyTracker()
        #expect(r.update(task("active")) == nil)
        #expect(r.update(task("done", "Yes, I can hear you.")) == "Yes, I can hear you.")
        #expect(r.update(task("done", "Yes, I can hear you.")) == nil)
    }

    @Test func nothingIsAddedToAReplyAnInstantCommandOrAStop() {
        for (note, origin, said, state) in [("Done it", "user", true, "done"), ("instant: scroll (ok)", "user", false, "done"),
                                            ("done", "user", false, "done"), ("Sub-task", "model", false, "done"),
                                            ("Stopped after 10 turns", "user", false, "stopped")] {
            var r = ReplyTracker()
            _ = r.update(task("active", origin: origin))
            if said { r.said() }
            #expect(r.update(task(state, note, origin: origin)) == nil, "\(note)")
        }
    }
}
