import AppKit
import Combine
import FreefallClient
import FreefallCore
import FreefallVoice
import QuartzCore
import SwiftUI

/// Hands-free voice: always listening while on, on this Mac. A sentence that
/// starts with "Freefall" (WakeGate) is sent like typed text (`AppState.ask`),
/// "stop" stops. The words
/// are heard by FluidVoice's Parakeet models (FreefallVoice); no audio
/// leaves the computer, and no Live key (Gemini, OpenAI) is needed.
final class HandsFreeController: ObservableObject {
    enum Phase: Equatable {
        case off, starting, listening
        case failed(String)
    }

    @Published var phase: Phase = .off {  // set here, and by design shots
        didSet { if oldValue != phase { state.applyCountdown() } }
    }
    /// What it is hearing right now (the model's partial transcript).
    @Published private(set) var heard = ""
    @Published private(set) var level: Double = 0
    /// The request being worked on, so the bar shows it heard you; "" after it ends.
    @Published private(set) var lastSent = ""
    /// What Freefall just said, shown in the bar long enough to read.
    @Published private(set) var reply = ""
    private var replyTimer: Timer?
    /// When the sentence being heard began, and when its last new word came.
    private var sentence: (began: Double, last: Double)?
    /// The floating Freefall bar.
    @Published var showPill: Bool {
        didSet {
            defaults.set(showPill, forKey: Self.pillKey)
            onShowPill?(showPill)
        }
    }

    /// Only sentences that start with "Freefall", and quick follow-ups, are requests.
    @Published var needsWakeWord: Bool {
        didSet {
            defaults.set(needsWakeWord, forKey: Self.wakeWordKey)
            gate.needsWakeWord = needsWakeWord
            refreshAwake()
        }
    }
    /// The next sentence is taken as a request, name or not.
    @Published private(set) var awake = false

    var onShowPill: ((Bool) -> Void)?
    /// The bar's menu (set by the app delegate).
    var openSettings: () -> Void = {}
    static let wakeWordKey = "handsFreeNeedsWakeWord"
    static let pillKey = "handsFreePill"
    /// The user left hands-free on: it is on again when Freefall next starts.
    static let onKey = "handsFreeOn"

    var on: Bool { phase == .starting || phase == .listening }
    var modelInstalled: Bool { HandsFreeModel.isInstalled }

    private let listener = HandsFreeListener()
    private var gate = WakeGate()
    private var awakeTimer: Timer?
    private let otherAudio = OtherAudioWatch()
    private var busy: Bool { Self.busy(state.label) }
    private unowned let state: AppState
    private let defaults: UserDefaults
    private var watch: Set<AnyCancellable> = []

    init(state: AppState, defaults: UserDefaults) {
        self.state = state
        self.defaults = defaults
        showPill = defaults.object(forKey: Self.pillKey) as? Bool ?? true
        needsWakeWord = defaults.object(forKey: Self.wakeWordKey) as? Bool ?? true
        gate.needsWakeWord = needsWakeWord
        // Talk that is not for Freefall is not shown either.
        listener.onPartial = { [weak self] text in
            guard let self else { return }
            self.heard = self.awake || HandsFree.isAddressed(text) ? HandsFree.shown(text) : ""
            if !text.isEmpty {
                let now = CACurrentMediaTime()
                self.sentence = (self.sentence?.began ?? now, now)
            }
        }
        listener.onUtterance = { [weak self] text in self?.finished(text) }
        listener.onLevel = { [weak self] level in self?.level = level }
        listener.onFailed = { [weak self] error in
            self?.turnOff(remember: false)
            self?.phase = .failed(error.localizedDescription)
            self?.state.log("mic_failed", ["error": HandsFreeController.code(error)])
        }
        otherAudio.onChange = { [weak self] _ in self?.refreshAwake() }
        HandsFreeModel.onFallback = { [weak self] error in
            Task { @MainActor in self?.state.log("speech_model_fallback", ["error": HandsFreeController.code(error)]) }
        }
        // Spoken replies come back through the microphone: cancel them only while they are on.
        state.$voiceOn.removeDuplicates().dropFirst().sink { [weak self] speaks in
            guard let self, self.phase == .listening else { return }
            self.listener.stop()
            self.open(cancellingEcho: speaks)
        }.store(in: &watch)
        // Push to talk owns the microphone's words while ⌃Space is held.
        state.$listening.removeDuplicates().sink { [weak self] held in
            self?.listener.paused = held
            if held { self?.heard = "" }
        }.store(in: &watch)
        // A task that ends leaves a moment for the next request without the name.
        state.$label.map(Self.busy).removeDuplicates().dropFirst().sink { [weak self] busy in
            guard let self, !busy else { return }
            self.lastSent = ""
            guard self.phase == .listening else { return }
            self.gate.taskEnded(now: CACurrentMediaTime())
            self.refreshAwake()
        }.store(in: &watch)
        // Live (Gemini or OpenAI) is the other always-on voice: one at a time.
        state.$live.removeDuplicates().sink { [weak self] live in
            if live { self?.turnOff() }
        }.store(in: &watch)
    }

    /// For the log: where the error came from, not its message.
    static func code(_ error: Error) -> String { "\((error as NSError).domain) \((error as NSError).code)" }

    func toggle() { on ? turnOff() : turnOn() }

    func turnOn() {
        guard !on else { return }
        guard state.disclosureAccepted else {
            state.needsDisclosure = true
            state.showDisclosure()
            return
        }
        guard HandsFreeModel.isInstalled else {
            phase = .failed(HandsFreeModel.missingMessage)
            return
        }
        if state.live { state.endLive(notify: true) }
        defaults.set(true, forKey: Self.onKey)
        if state.status != .connected && state.status != .connecting { state.connect() }
        open(cancellingEcho: state.voiceOn)
    }

    private func open(cancellingEcho: Bool) {
        phase = .starting
        let began = CACurrentMediaTime()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.listener.start(cancellingEcho: cancellingEcho)
                if self.phase == .starting {
                    self.phase = .listening
                    self.refreshAwake()
                    self.state.log("mic_on", ["ms": Int((CACurrentMediaTime() - began) * 1000),
                                              "echo_cancelled": self.listener.cancelsEcho, "wake_word": self.needsWakeWord])
                    // Spoken replies were switched while the microphone opened.
                    if self.state.voiceOn != cancellingEcho {
                        self.listener.stop()
                        self.open(cancellingEcho: self.state.voiceOn)
                    }
                } else { self.listener.stop() }
            } catch {
                self.phase = .failed(error.localizedDescription)
                self.state.log("mic_failed", ["error": HandsFreeController.code(error)])
            }
        }
    }

    /// The user left this Mac with hands-free on: it comes back with them.
    private(set) var resumesOnReturn = false
    /// Turns the microphone on; replaced in tests.
    lazy var resume: () -> Void = { [unowned self] in self.turnOn() }

    func userLeft() {
        resumesOnReturn = on
        turnOff(remember: false)
    }

    /// At launch: on again if the user left it on.
    func restore() {
        if defaults.bool(forKey: Self.onKey), HandsFreeModel.isInstalled, state.disclosureAccepted { turnOn() }
    }

    func userReturned() {
        guard resumesOnReturn else { return }
        resumesOnReturn = false
        resume()
    }

    /// remember: false when the Mac locks, so it is on again at the next launch.
    func turnOff(remember: Bool = true) {
        if remember { defaults.set(false, forKey: Self.onKey) }
        if phase == .listening { state.log("mic_off") }
        listener.stop()
        phase = .off
        gate.sleep()
        refreshAwake()
        heard = ""
        level = 0
        sentence = nil
    }

    /// A `say` line: the bar shows it, and when spoken it comes back through the microphone.
    func freefallSaid(_ text: String) {
        show(text)
        gate.freefallSaid(text)
        guard state.voiceOn else { return }
        gate.echo.said(text, now: CACurrentMediaTime())
    }

    /// Words for the bar, as long as it takes to read them.
    func show(_ text: String) {
        reply = text.trimmingCharacters(in: .whitespacesAndNewlines)
        replyTimer?.invalidate()
        replyTimer = Timer.scheduledTimer(withTimeInterval: Self.replyTime(reply), repeats: false) { [weak self] _ in self?.reply = "" }
    }

    private func finished(_ heardSentence: HeardSentence) {
        let text = heardSentence.text
        heard = ""
        let now = CACurrentMediaTime()
        // The voice detector knows when the talking stopped; the last new word is a guess at it.
        if let wait = heardSentence.waitMs { sentence?.last = now - Double(wait) / 1000 }
        let said = sentence
        sentence = nil
        guard phase == .listening, !state.listening else { return }
        if state.overlay.model.confirm != nil, gate.approves(text, now: now) {
            state.log("hands_free", ["action": "approve", "speech_model": heardSentence.model])
            state.overlay.model.answerConfirm(true, source: .voice)
            return
        }
        let action = gate.hear(text, busy: busy, paused: state.taskPaused, now: now)
        log(action, heardSentence, said: said, now: now)
        switch action {
        case .ignore, .awake:
            break
        case .stop:
            state.stop()
        case .pause:
            state.pauseTask(true)
        case .resume:
            state.pauseTask(false)
        case .request(let request):
            lastSent = request
            reply = ""
            state.ask(request, saidAt: said?.last ?? now)
        }
        refreshAwake()
    }

    /// What was decided and how long the pause before it was. The words are
    /// logged with the request itself (AppState.ask); what was not for
    /// Freefall leaves only the decision, never the words.
    private func log(_ action: HandsFree.Action, _ heard: HeardSentence, said: (began: Double, last: Double)?, now: Double) {
        let name = switch action {
        case .ignore: "ignore"
        case .awake: "awake"
        case .stop: "stop"
        case .pause: "pause"
        case .resume: "resume"
        case .request: "request"
        }
        var fields: [String: Any] = ["action": name, "why": gate.why, "speech_model": heard.model]
        fields["read_ms"] = heard.readMs
        fields["words"] = heard.text.split(whereSeparator: \.isWhitespace).count  // how many, never which
        fields["task_running"] = busy
        if let said {
            fields["wait_ms"] = Int((now - said.last) * 1000)
            fields["speech_ms"] = Int(max(0, said.last - said.began) * 1000)
        }
        state.log("heard", fields)
    }

    /// Seconds a reply stays in the bar.
    static func replyTime(_ text: String) -> Double { min(16, 4 + 0.3 * Double(text.split(separator: " ").count)) }

    static func busy(_ label: BuddyState) -> Bool { [.thinking, .working, .waiting].contains(label) }

    /// Shows whether the name is needed, and looks again when the window closes.
    private func refreshAwake() {
        awakeTimer?.invalidate()
        awakeTimer = nil
        let now = CACurrentMediaTime()
        if phase == .listening, needsWakeWord, gate.followUpOpen(now: now) {
            otherAudio.start()
            gate.otherAudio = otherAudio.playing
        } else {
            otherAudio.stop()
        }
        awake = phase == .listening && gate.listening(now: now)
        guard phase == .listening, needsWakeWord, let until = gate.nextClose(now: now) else { return }
        awakeTimer = Timer.scheduledTimer(withTimeInterval: until - now + 0.05, repeats: false) { [weak self] _ in self?.refreshAwake() }
    }
}

// MARK: - The floating Freefall bar

/// The pill's window: floats over every app and Space, never takes focus (so
/// typing still goes to the app Freefall works in), and is dragged anywhere.
/// Screen capture already leaves out Freefall's own windows (Capture.swift),
/// so the model never sees it.
final class HandsFreePanel: NSPanel {
    /// The most the bar grows to, for a reply. It is as small as what it shows,
    /// centred in this window; the clear rest lets clicks through.
    static let pill = NSSize(width: 320, height: 66)
    static let resting: CGFloat = 32
    /// Clear space for the capsule's shadow: cut short, it shows as a box around the bar.
    static let margin = NSEdgeInsets(top: 14, left: 20, bottom: 24, right: 20)
    static let size = NSSize(width: pill.width + margin.left + margin.right, height: pill.height + margin.top + margin.bottom)
    static let originKey = "handsFreePillOrigin"
    private var moved: NSObjectProtocol?
    private var displays: NSObjectProtocol?
    private let defaults: UserDefaults
    /// Moved by the app, not the user: the saved place stays.
    private var placing = false

    init(controller: HandsFreeController, state: AppState, defaults: UserDefaults) {
        self.defaults = defaults
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false  // the capsule draws its own
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        title = "Freefall"
        contentView = FirstMouseHostingView(rootView: HandsFreePill(controller: controller, state: state))
        setFrameOrigin(Self.origin(saved: defaults.string(forKey: Self.originKey), screens: NSScreen.screens))
        moved = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: self, queue: .main) {
            [weak self] _ in
            guard let self, !self.placing else { return }
            self.defaults.set(NSStringFromPoint(Self.saved(window: self.frame.origin)), forKey: Self.originKey)
        }
        displays = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.place() }
    }

    /// A display came or went: the bar is never left where no display is, and
    /// returns to its saved place with the display it was on.
    func place(on screens: [NSScreen] = NSScreen.screens) {
        placing = true
        setFrameOrigin(Self.origin(saved: defaults.string(forKey: Self.originKey), screens: screens))
        // The move is announced on this turn of the main queue.
        DispatchQueue.main.async { [weak self] in self?.placing = false }
    }

    deinit { [moved, displays].compactMap { $0 }.forEach { NotificationCenter.default.removeObserver($0) } }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// The stored point is 4, 6 below and left of a 352 x 48 bar with the same
    /// centre: the first version stored that, and the bar stays where it was left.
    private static let half = NSSize(width: 176 + 4, height: 24 + 6)
    static func centre(window o: NSPoint) -> NSPoint {
        NSPoint(x: o.x + margin.left + pill.width / 2, y: o.y + margin.bottom + pill.height / 2)
    }
    static func window(centre c: NSPoint) -> NSPoint {
        NSPoint(x: c.x - margin.left - pill.width / 2, y: c.y - margin.bottom - pill.height / 2)
    }
    static func saved(window o: NSPoint) -> NSPoint {
        let c = centre(window: o)
        return NSPoint(x: c.x - half.width, y: c.y - half.height)
    }
    static func window(saved p: NSPoint) -> NSPoint { window(centre: NSPoint(x: p.x + half.width, y: p.y + half.height)) }

    /// Where it was left when that is still on a screen, else top centre under the menu bar.
    static func origin(saved: String?, screens: [NSScreen]) -> NSPoint {
        origin(saved: saved, visible: screens.map(\.visibleFrame), main: (NSScreen.main ?? screens.first)?.visibleFrame)
    }

    static func origin(saved: String?, visible: [NSRect], main: NSRect?) -> NSPoint {
        if let saved {
            let o = window(saved: NSPointFromString(saved)), c = centre(window: o)
            let rect = NSRect(x: c.x - resting, y: c.y - resting / 2, width: resting * 2, height: resting)
            if visible.contains(where: { $0.intersects(rect) }) { return o }
        }
        let frame = main ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return window(centre: NSPoint(x: frame.midX, y: frame.maxY - 12 - resting / 2))
    }
}

/// A click on the pill acts at once, even though the panel never becomes key.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Drag the pill by any part that is not a button.
private struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }

    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Freefall's own bar, as small as what it has to say: the Drop and the switch
/// at rest, and words only while it hears, works, answers or cannot start.
struct HandsFreePill: View {
    @ObservedObject var controller: HandsFreeController
    @ObservedObject var state: AppState

    var busy: Bool { HandsFreeController.busy(state.label) }
    var on: Bool { controller.on }

    /// Empty at rest: the switch already shows on or off.
    var line: String {
        switch controller.phase {
        case .off:
            return busy ? working : state.taskPaused ? "Paused" : ""
        case .starting:
            return "Starting…"
        case .failed(let why):
            return why
        case .listening:
            if !controller.heard.isEmpty { return controller.heard }
            if busy { return working }
            if state.taskPaused { return "Paused. Say \u{201C}resume\u{201D}" }
            if state.status != .connected { return "Connecting…" }
            return controller.awake ? "Listening" : "Say \u{201C}Freefall\u{201D}"
        }
    }

    var working: String {
        let detail = state.overlay.model.labelText
        switch state.label {
        case .thinking: return controller.lastSent.isEmpty ? "Thinking…" : "\u{201C}\(controller.lastSent)\u{201D}"
        case .waiting: return "Waiting for you"
        default: return detail.isEmpty || detail == "Working" ? "Working…" : detail
        }
    }

    /// The reply shows until something newer happens.
    var showsReply: Bool { !controller.reply.isEmpty && controller.heard.isEmpty }

    var failed: Bool { if case .failed = controller.phase { return true } else { return false } }

    var body: some View {
        bar
            .frame(width: HandsFreePanel.pill.width, height: HandsFreePanel.pill.height)
            .padding(EdgeInsets(top: HandsFreePanel.margin.top, leading: HandsFreePanel.margin.left,
                                bottom: HandsFreePanel.margin.bottom, trailing: HandsFreePanel.margin.right))
            .animation(Theme.Motion.snappy, value: on)
            .animation(Theme.Motion.snappy, value: busy)
            .animation(Theme.Motion.snappy, value: showsReply)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Freefall hands-free bar, \(state.mode.title) mode")
    }

    /// What is drawn; the window around it is clear.
    var bar: some View {
        HStack(spacing: 7) {
            mark
            if showsReply {
                words(controller.reply, lines: 3).foregroundStyle(P.ink)
                    .help(controller.reply)
                    .accessibilityLabel("Freefall said: \(controller.reply)")
            } else if !line.isEmpty {
                words(line, lines: failed ? 3 : 1)
                    .foregroundStyle(failed ? P.cutaway : (controller.heard.isEmpty ? P.ink2 : P.ink))
                    .animation(nil, value: line)
            }
            if state.taskPaused {
                control("play.fill", "Resume") { state.pauseTask(false) }
            } else if busy, state.label != .waiting {
                control("pause.fill", "Pause") { state.pauseTask(true) }
            }
            if busy || state.taskPaused {
                control("stop.fill", "Stop") { state.stop() }
            }
            micSwitch
        }
        .padding(.leading, 7).padding(.trailing, 5).padding(.vertical, 5)
        .frame(minHeight: HandsFreePanel.resting)
        .background(WindowDragArea())
        .background(shape.fill(.regularMaterial))
        .background(shape.fill(P.materialTint))
        .overlay(shape.stroke(on ? P.canopy : P.hairlineStrong, lineWidth: on ? 1.25 : 0.5))
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .help("Freefall, \(state.mode.title) mode. Drag to move, right-click for more.")
        .contextMenu {
            Text("\(state.mode.title) mode")
            Divider()
            Picker("Freefall's Cursor", selection: $state.buddy) {
                ForEach(Theme.Buddy.Presence.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Toggle("Speak Replies", isOn: $state.voiceOn)
            Divider()
            Button("Settings…") { controller.openSettings() }
            Button("Hide This Bar") { controller.showPill = false }
        }
    }

    func control(_ symbol: String, _ name: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Image(systemName: symbol).font(.system(size: 8, weight: .bold))
                .foregroundStyle(P.ink)
                .frame(width: 22, height: 22)
                .background(Circle().fill(P.surfaceSunken))
                .overlay(Circle().stroke(P.hairlineStrong, lineWidth: 0.5))
        }
        .buttonStyle(.plain).help("\(name) (or say \"\(name.lowercased())\")")
        .accessibilityLabel(name)
    }

    /// A capsule at rest; the same corners when a reply makes it taller.
    var shape: RoundedRectangle { RoundedRectangle(cornerRadius: HandsFreePanel.resting / 2, style: .circular) }

    func words(_ text: String, lines: Int) -> some View {
        Text(text).font(T.callout).lineLimit(lines).truncationMode(lines == 1 ? .head : .tail)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The Drop; it breathes with your voice while listening.
    var mark: some View {
        ZStack {
            Circle().fill(P.canopySoft)
                .scaleEffect(on ? 1 + controller.level * 0.45 : 0.8)
                .opacity(on ? 1 : 0)
                .animation(.easeOut(duration: 0.12), value: controller.level)
            DropMark(size: 14)
        }
        .frame(width: 22, height: 22)
    }

    var micSwitch: some View {
        Button { controller.toggle() } label: {
            ZStack {
                Circle().fill(on ? AnyShapeStyle(Theme.Gradient.body(for: .idle)) : AnyShapeStyle(P.surface))
                Circle().stroke(on ? Color.white.opacity(0.35) : P.hairlineStrong, lineWidth: on ? 1 : 0.5)
                if controller.phase == .starting {
                    ProgressView().controlSize(.mini).tint(.white)
                } else {
                    Image(systemName: on ? "mic.fill" : "mic.slash")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(on ? Color.white : P.ink2)
                }
            }
            .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .help(on ? "Turn hands-free off" : "Turn hands-free on: Freefall listens and acts when you finish a sentence")
        .accessibilityLabel(on ? "Hands-free on" : "Hands-free off")
    }
}

/// Off, small or regular: the companion that flies to what Freefall works on.
struct CursorPicker: View {
    @ObservedObject var state: AppState
    var body: some View {
        Picker("Freefall's cursor", selection: $state.buddy) {
            ForEach(Theme.Buddy.Presence.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden()
    }
}

/// The popover's switch for the same thing, with the bar's own switch.
struct HandsFreeRow: View {
    @ObservedObject var controller: HandsFreeController

    var note: String {
        switch controller.phase {
        case .off: return controller.modelInstalled ? (controller.needsWakeWord ? "Say \"Freefall, …\" any time" : "Talk any time; it acts when you finish") : "Needs a speech model from FluidVoice"
        case .starting: return "Starting on this Mac…"
        case .listening:
            if !controller.heard.isEmpty { return controller.heard }
            return controller.awake ? "Listening on this Mac" : "Waiting for \"Freefall\""
        case .failed(let why): return why
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            main
            if controller.modelInstalled {
                Toggle("Only when I say \"Freefall\" first", isOn: $controller.needsWakeWord)
                    .toggleStyle(.checkbox).controlSize(.small)
                    .font(T.caption).foregroundStyle(P.ink2)
                    .padding(.leading, 14)
                    .help("Off: every sentence this Mac hears is a request, including other people and videos")
            }
        }
    }

    var main: some View {
        HStack(spacing: 8) {
            Circle().fill(controller.on ? P.canopy : P.ink3).frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text("Hands-free").font(T.label).foregroundStyle(P.ink)
                Text(note).font(T.caption).foregroundStyle(P.ink2).lineLimit(1)
            }
            Spacer()
            Button(controller.showPill ? "Hide bar" : "Show bar") { controller.showPill.toggle() }
                .buttonStyle(LinkButton())
            Toggle("", isOn: Binding(get: { controller.on }, set: { $0 ? controller.turnOn() : controller.turnOff() }))
                .toggleStyle(.switch).controlSize(.small).labelsHidden()
                .accessibilityLabel("Hands-free voice")
        }
    }
}
