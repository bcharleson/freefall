import FreefallClient
import FreefallCore
import SwiftUI

func milliseconds(_ ms: Double) -> String {
    ms < 1000 ? String(format: "%.0f ms", ms) : String(format: "%.1f s", ms / 1000)
}

extension TelemetrySummary.Model {
    /// "claude-haiku-5-5", without the company before it.
    var shortName: String { name.split(separator: "/").last?.split(separator: ":", maxSplits: 1).last.map(String.init) ?? name }
}

/// Settings > Telemetry: Developer mode, the switch, and what was recorded.
struct TelemetryPane: View {
    @ObservedObject var state: AppState

    var body: some View {
        Form {
            Section(header: FormHeader("Developer")) {
                Toggle(isOn: $state.developerMode) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Developer mode")
                        Text("For working on Freefall: adds telemetry here and in the menu. Turning it off stops recording.")
                            .font(T.callout).foregroundStyle(P.ink2)
                    }
                }
                Toggle(isOn: $state.telemetryOn) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Record telemetry on this Mac")
                        Text("Timings, tool names, shortcuts pressed, errors, the model and the names of apps in front. Never what you say or type, what Freefall types or says, links, sound or pictures. Kept 30 days, never sent.")
                            .font(T.callout).foregroundStyle(P.ink2)
                    }
                }
                .disabled(!state.developerMode)
                .opacity(state.developerMode ? 1 : 0.5)
            }
            if state.developerMode { recorded }
        }
        .onAppear { state.refreshTelemetry() }
        .onChange(of: state.developerMode) { _, _ in state.refreshTelemetry() }
    }

    @ViewBuilder var recorded: some View {
        Section(header: FormHeader("Recorded")) {
            Picker("Show", selection: $state.telemetryDays) {
                Text("24 hours").tag(1.0)
                Text("7 days").tag(7.0)
                Text("30 days").tag(30.0)
            }
            .pickerStyle(.segmented)
            if let t = state.telemetry, t.tasks > 0 {
                LabeledContent("Tasks") { Text("\(t.finished) of \(t.tasks) finished").foregroundStyle(P.ink2) }
                if t.inputTokens + t.outputTokens > 0 {
                    LabeledContent("Tokens") {
                        Text("\(t.inputTokens.formatted()) in, \(t.outputTokens.formatted()) out").foregroundStyle(P.ink2)
                    }
                }
            } else {
                Text(state.telemetryOn ? "Nothing recorded yet. Ask Freefall for something." : "Nothing recorded.")
                    .font(T.callout).foregroundStyle(P.ink2)
            }
            HStack {
                Button("Refresh") { state.refreshTelemetry() }
                Button("Show in Finder") { NSWorkspace.shared.open(state.telemetryFolder) }
                    .disabled(!FileManager.default.fileExists(atPath: state.telemetryFolder.path))
            }
        }
        if let t = state.telemetry, t.tasks > 0 {
            if !t.lag.isEmpty { times("Lag, from your last word or Return", t.lag) }
            if !t.stages.isEmpty { times("Where each step's time goes", t.stages) }
            models(t.models)
            tools(t.tools)
            recent(t.recent)
        }
    }

    /// Typical and slow times, as bars on one scale.
    func times(_ title: String, _ rows: [TelemetrySummary.Row]) -> some View {
        let most = max(1, rows.map(\.stat.slow).max() ?? 1)
        return Section(header: FormHeader(title)) {
            ForEach(rows) { r in
                HStack(spacing: 10) {
                    Text(r.name).frame(width: 120, alignment: .leading)
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(P.canopySoft).frame(width: max(3, g.size.width * r.stat.slow / most))
                            Capsule().fill(P.canopy).frame(width: max(3, g.size.width * r.stat.typical / most))
                        }
                        .frame(height: 6).frame(maxHeight: .infinity)
                    }
                    number(milliseconds(r.stat.typical), width: 58)
                    number(milliseconds(r.stat.slow), width: 58, faint: true)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(r.name): typically \(milliseconds(r.stat.typical)), slowest \(milliseconds(r.stat.slow))")
            }
            Text("Typical, then the slowest 5%.").font(T.caption).foregroundStyle(P.ink3)
        }
    }

    func number(_ text: String, width: CGFloat, faint: Bool = false) -> some View {
        Text(text).font(T.mono.monospacedDigit()).foregroundStyle(faint ? P.ink3 : P.ink).frame(width: width, alignment: .trailing)
    }

    func header(_ first: String, _ rest: [(String, CGFloat)]) -> some View {
        HStack(spacing: 10) {
            Text(first)
            Spacer()
            ForEach(rest, id: \.0) { Text($0.0).frame(width: $0.1, alignment: .trailing) }
        }
        .font(T.caption).foregroundStyle(P.ink3)
        .accessibilityHidden(true)
    }

    @ViewBuilder func models(_ models: [TelemetrySummary.Model]) -> some View {
        if !models.isEmpty {
            Section(header: FormHeader("Models, slowest first")) {
                header("Model", [("Finished", 60), ("First word", 64), ("Whole turn", 66)])
                ForEach(models) { m in
                    HStack(spacing: 10) {
                        Text(m.name).font(T.mono).lineLimit(1).truncationMode(.middle).help(m.name)
                        Spacer()
                        number("\(m.finished)/\(m.tasks)", width: 60)
                        number(m.firstToken.map { milliseconds($0.typical) } ?? "–", width: 64)
                        number(m.turn.map { milliseconds($0.typical) } ?? "–", width: 66)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    @ViewBuilder func tools(_ tools: [TelemetrySummary.Tool]) -> some View {
        if !tools.isEmpty {
            Section(header: FormHeader("Tool calls")) {
                header("Tool", [("Calls", 50), ("Failed", 50), ("To run", 58)])
                ForEach(tools) { t in
                    HStack(spacing: 10) {
                        Text(t.verb).font(T.mono)
                        Spacer()
                        number("\(t.calls)", width: 50)
                        Text("\(t.failed)").font(T.mono.monospacedDigit()).foregroundStyle(t.failed > 0 ? P.cutaway : P.ink3)
                            .frame(width: 50, alignment: .trailing)
                        number(t.stat.map { milliseconds($0.typical) } ?? "–", width: 58)
                    }
                    .accessibilityElement(children: .combine)
                }
                Text("To run: the safety check, waiting for your answer when it asks, and the action.")
                    .font(T.caption).foregroundStyle(P.ink3)
            }
        }
    }

    func recent(_ runs: [TelemetrySummary.Run]) -> some View {
        Section(header: FormHeader("Recent tasks")) {
            ForEach(runs) { r in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(detail(r)).font(T.callout).foregroundStyle(P.ink2)
                        ForEach(Array(r.calls.enumerated()), id: \.offset) { _, c in
                            HStack {
                                Text(c.verb).font(T.mono)
                                if let failed = c.failed { Text(failed).font(T.mono).foregroundStyle(P.cutaway) }
                                Spacer()
                                number(c.ms.map(milliseconds) ?? "–", width: 60, faint: true)
                            }
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    HStack(spacing: 8) {
                        StepGlyph(status: r.finished ? .done : .failed)
                        Text(r.started, format: .dateTime.month().day().hour().minute())
                        if !r.finished { Text(r.status).font(T.mono).foregroundStyle(P.cutaway) }
                        Spacer()
                        if let reply = r.replyMs { Text("reply \(milliseconds(reply))").font(T.mono).foregroundStyle(P.ink2) }
                        number(r.seconds.map(formatDuration) ?? "–", width: 52)
                    }
                }
            }
        }
    }

    func detail(_ r: TelemetrySummary.Run) -> String {
        [r.model, r.mode, r.turns > 0 ? "\(r.turns) turn\(r.turns == 1 ? "" : "s")" : "", r.apps.isEmpty ? "" : "in " + r.apps.joined(separator: ", "),
         r.error.map { "error \($0)" } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// The menu's short version, in Developer mode.
struct TelemetryGlance: View {
    @ObservedObject var state: AppState
    var open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionHeader(text: "Telemetry", trailing: AnyView(Button("Details", action: open).buttonStyle(LinkButton())))
            if !state.telemetryOn {
                HStack {
                    Text("Not recording").font(T.callout).foregroundStyle(P.ink2)
                    Spacer()
                    Button("Record") { state.telemetryOn = true }.buttonStyle(LinkButton())
                }
            } else if let t = state.telemetry, t.tasks > 0 {
                if let last = t.recent.first { line("Last task", parts(last)) }
                ForEach(t.models.prefix(3)) { m in
                    line(m.shortName, m.firstToken.map { "first word \(milliseconds($0.typical))" } ?? "no timing", help: m.name)
                }
                let failed = t.tools.reduce(0) { $0 + $1.failed }
                line("Tool calls", "\(t.tools.reduce(0) { $0 + $1.calls })" + (failed > 0 ? ", \(failed) failed" : ""))
            } else {
                Text("Nothing recorded yet").font(T.callout).foregroundStyle(P.ink2)
            }
        }
        .onAppear { state.refreshTelemetry() }
    }

    func parts(_ r: TelemetrySummary.Run) -> String {
        [r.replyMs.map { "reply \(milliseconds($0))" }, r.seconds.map { "\(formatDuration($0)) total" }, r.finished ? nil : r.status]
            .compactMap { $0 }.joined(separator: ", ")
    }

    func line(_ name: String, _ value: String, help: String = "") -> some View {
        HStack(spacing: 8) {
            Text(name).font(T.callout).foregroundStyle(P.ink).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(value).font(T.mono.monospacedDigit()).foregroundStyle(P.ink2).lineLimit(1)
        }
        .help(help)
        .accessibilityElement(children: .combine)
    }
}
