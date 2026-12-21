import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

/// `FreefallApp --shot NAME`: render one window with sample data so the
/// design can be checked against the mock. No brain, no microphone, no prompts.
enum Shots {
    static var keep: [AnyObject] = []
    static let suite = "ai.freefall.app.shots"

    /// Sample settings go to a throwaway suite. They used to go to the user's
    /// own settings: a shot of the dry-run page left the real install on the
    /// Demo model, which plans and never acts.
    static func isolateSettings(store given: UserDefaults? = nil) {
        guard let store = given ?? UserDefaults(suiteName: suite) else { exit(2) }
        if given == nil { store.removePersistentDomain(forName: suite) }
        AppState.store = store
        AppState.telemetryFolder = FileManager.default.temporaryDirectory.appendingPathComponent("freefall-shots-telemetry")
        HistoryStore.enabled = false
    }

    static func run(name: String, argv: [String]) {
        isolateSettings()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let i = argv.firstIndex(of: "--theme"), i + 1 < argv.count {
            app.appearance = NSAppearance(named: argv[i + 1] == "dark" ? .darkAqua : .aqua)
        }
        let state = sample()
        if argv.contains("--developer") { sampleTelemetry(state) }
        let w: NSWindow
        switch name {
        case "pill", "pill-on", "pill-reply", "pill-working", "pill-paused":
            state.mode = .drive
            state.label = name == "pill-working" ? .working : .idle
            if name == "pill-reply" { state.handsFree.show("The address bar is at the top, just right of the reload button.") }
            if name == "pill-on" { state.handsFree.phase = .listening }
            if name == "pill-paused" { state.handsFree.phase = .listening; state.label = .paused; state.resumable = true }
            if name == "pill-working" { state.handsFree.phase = .listening; state.label = .working }
            w = HandsFreePanel(controller: state.handsFree, state: state, defaults: AppState.store)
        case "settings-models", "settings-models-edit":
            let cloud = ModelEndpoint(name: "Team gateway", format: .anthropic, address: "https://models.example.com/v1", model: "claude-haiku-5-5")
            state.endpoints = [ModelEndpoint(name: "LM Studio", address: "http://127.0.0.1:1234/v1", model: "qwen3-vl-8b", effort: "none"), cloud]
            state.endpointID = state.endpoints[0].id
            state.provider = ModelEndpoint.providerName
            state.model = "qwen3-vl-8b"
            w = paneWindow(SettingsView(state: state, pane: .models, endpointDraft: name.hasSuffix("edit") ? cloud : nil))
        case _ where name.hasPrefix("settings-"):  // one pane, whole: settings-telemetry, settings-models
            let pane = SettingsView.Pane.allCases.first { $0.rawValue.lowercased() == name.dropFirst("settings-".count) }
            w = paneWindow(SettingsView(state: state, pane: pane ?? .general))
        case "popover", "popover-demo":
            if name == "popover-demo" {  // the Demo model with a Codex CLI signed in
                state.provider = "Demo"
                state.model = "demo"
                state.status = .off
                state.tasks = []
                state.chatgptSignIn = .chatgpt
                state.keyIsSaved = { _ in false }
            }
            let host = NSHostingView(rootView: PopoverView(state: state)
                .background(P.surface)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.popover))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.popover).stroke(P.hairline, lineWidth: 0.5)))
            let size = host.fittingSize
            w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.contentView = host
        case _ where name == "onboarding" || name.hasPrefix("onboarding-"):
            // onboarding (agent), onboarding-share, -permissions, -voice, -practice (old names still work)
            let step = OnboardingRender.step(named: String(name.dropFirst("onboarding".count).drop { $0 == "-" }))
            w = AppWindows.make("onboarding", state: state)
            w.contentViewController = NSHostingController(rootView: OnboardingView(state: state, flow: .walked(to: step)))
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
        default:
            w = AppWindows.make(name, state: state)
        }
        // `--png PATH`: drawn off screen into a file; nothing appears on the display.
        if let i = argv.firstIndex(of: "--png"), i + 1 < argv.count, let view = w.contentView {
            keep.append(w)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                view.layoutSubtreeIfNeeded()
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
                view.cacheDisplay(in: view.bounds, to: rep)
                let ok = (try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: argv[i + 1]))) != nil
                exit(ok ? 0 : 1)
            }
            app.setActivationPolicy(.prohibited)
            app.run()
            return
        }
        w.level = .floating
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.center()
        w.orderFrontRegardless()
        keep.append(w)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            let mainH = CGDisplayBounds(CGMainDisplayID()).height
            let f = w.frame
            let s = String(format: "%.0f,%.0f,%.0f,%.0f", f.minX, mainH - f.maxY, f.width, f.height)
            // Window id for `screencapture -l` (captures only this window).
            if let i = argv.firstIndex(of: "--frame-file"), i + 1 < argv.count {
                try? String(w.windowNumber).write(toFile: argv[i + 1], atomically: true, encoding: .utf8)
            }
            print("window \(w.windowNumber) \(s)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { exit(0) }
        app.run()
    }

    static func paneWindow(_ view: SettingsView) -> NSWindow {
        let host = NSHostingView(rootView: view.paneOnly.frame(width: 530, height: 1500, alignment: .top).background(P.surface))
        host.frame.size = host.fittingSize
        let w = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.contentView = host
        return w
    }

    /// Developer mode with made-up telemetry: three models, one that loops.
    static func sampleTelemetry(_ s: AppState) {
        let folder = AppState.telemetryFolder
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date().timeIntervalSince1970
        var brain = "", app = ""
        func add(_ e: [String: Any], to out: inout String) {
            guard let d = try? JSONSerialization.data(withJSONObject: e) else { return }
            out += String(decoding: d, as: UTF8.self) + "\n"
        }
        let models: [(String, Double, String)] = [("anthropic:claude-haiku-5-5", 430, "done"), ("ollama:qwen3-vl:4b-instruct", 3900, "max_turns"),
                                                  ("anthropic:claude-haiku-5-5", 510, "done"), ("openai:gpt-6-luna", 880, "done")]
        for (i, (model, ttft, status)) in models.enumerated() {
            let t = Double(i * 100)
            add(["type": "task_start", "t": t, "task_id": "\(i)", "wall": now - 3600 * Double(i + 1), "provider": model, "mode": "drive"], to: &brain)
            add(["type": "turn", "t": t, "front": "Safari"], to: &brain)
            add(["type": "turn_done", "t": t, "ttft_ms": ttft, "ms": ttft * 2.2, "input_tokens": 4100, "output_tokens": 90], to: &brain)
            for (verb, ms, error) in [("click", 62.0, ""), ("press cmd+t", 41, ""), ("say", 3, ""), ("click", 70, status == "done" ? "" : "stale_target")] {
                add(["type": "timing", "command": verb, "extra": error.isEmpty ? [:] : ["error": error],
                     "clocks": ["observation": 90 + ms, "transport": 180 + ms, "inference": ttft, "dispatch": ms, "app_response": 2 * ms]], to: &brain)
            }
            add(["type": "run_done", "t": t + ttft / 180, "status": status], to: &brain)
            for (what, ms) in [("thinking", 60.0), ("reply", ttft * 1.6), ("action", ttft * 1.9), ("end", ttft * 5)] {
                add(["type": "mark", "via": "typed", "what": what, "ms": ms, "run": "sample", "task": "\(i)", "reply_ms": ttft * 1.6], to: &app)
            }
        }
        try? brain.write(to: folder.appendingPathComponent("sample.jsonl"), atomically: true, encoding: .utf8)
        try? app.write(to: folder.appendingPathComponent("app-sample.jsonl"), atomically: true, encoding: .utf8)
        s.developerMode = true
        s.telemetryOn = true
        s.telemetry = TelemetrySummary.read(folder, days: 7)
    }

    /// Sample tasks shaped like the design mock. Never saved to disk.
    static func sample() -> AppState {
        let s = AppState.shared
        s.keyIsSaved = { _ in true }  // the sample has a working model: no Keychain read, no offer
        s.chatgptSignIn = .missing  // and the Codex CLI is never run for a shot
        s.status = .connected
        s.label = .waiting
        s.mode = .background
        let now = Date()
        func step(_ id: String, _ line: String, _ text: String, _ st: Step.Status, _ c: [Double], waited: Double? = nil) -> Step {
            var x = Step(id: id, line: line, text: text, status: st)
            if c.count == 6 { (x.see, x.send, x.think, x.act, x.app, x.check) = (c[0], c[1], c[2], c[3], c[4], c[5]) }
            x.waitedMs = waited
            return x
        }
        var current = TaskRecord(id: "9", title: "Search for Jev", state: "active", started: now.addingTimeInterval(-6), mode: "background")
        current.steps = [
            step("c1", "say \"search for Jev\"", "Heard \"search for Jev\"", .done, [120, 60, 520, 40, 80, 80]),
            step("c2", "click 712 116", "Clicked the search field", .done, [90, 40, 610, 60, 210, 130]),
            step("c3", "type \"Jev\"", "Typed \"Jev\"", .done, [80, 40, 430, 90, 120, 80]),
            step("c4", "click 852 116", "Press Search", .waiting, []),
            step("c5", "done \"Check the results\"", "Check the results", .todo, []),
        ]
        var t1 = TaskRecord(id: "8", title: "Search for Jev", state: "done", started: now.addingTimeInterval(-600), ended: now.addingTimeInterval(-591.6), mode: "background",
                            notes: ["Typed Jev in Directory and pressed Search after the 3 s confirm. One result, Jev Lindqvist."])
        t1.steps = [
            step("a1", "click 712 116", "Clicked the search field", .done, [90, 40, 610, 120, 180, 100]),
            step("a2", "type \"Jev\"", "Typed into the field", .done, [80, 40, 430, 90, 120, 80]),
            step("a3", "click 852 116", "Pressed Search", .done, [90, 40, 410, 3260, 120, 100], waited: 3000),
            step("a4", "check \"Results for Jev\"", "Confirmed one result", .done, [60, 30, 300, 0, 0, 70]),
        ]
        let t2 = TaskRecord(id: "7", title: "Rename the Q4 deck in Finder", state: "done", started: now.addingTimeInterval(-7200), ended: now.addingTimeInterval(-7186), mode: "background")
        let t3 = TaskRecord(id: "6", title: "Find the Kitehouse invoice in Mail", state: "done", started: now.addingTimeInterval(-14400), ended: now.addingTimeInterval(-14378), mode: "dry-run")
        let t4 = TaskRecord(id: "5", title: "Book Thursday 3 pm with Sam", state: "stopped", started: now.addingTimeInterval(-90000), ended: now.addingTimeInterval(-89991), mode: "background")
        s.tasks = [current, t1, t2, t3, t4]
        return s
    }
}

struct VisualEffect: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}
