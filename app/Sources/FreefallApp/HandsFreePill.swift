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
/// are heard by FluidVoice's streaming Parakeet model (FreefallVoice); no audio
/// leaves the computer, and no Live key (Gemini, OpenAI) is needed.
final class HandsFreeController: ObservableObject {
    enum Phase: Equatable {
        case off, starting, listening
        case failed(String)
    }

    @Published private(set) var phase: Phase = .off
    /// What it is hearing right now (the model's partial transcript).
    @Published private(set) var heard = ""
    @Published private(set) var level: Double = 0
    /// The last thing it sent, for the pill.
    @Published private(set) var lastSent = ""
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
    static let wakeWordKey = "handsFreeNeedsWakeWord"
    static let pillKey = "handsFreePill"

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
        }
        listener.onUtterance = { [weak self] text in self?.finished(text) }
        listener.onLevel = { [weak self] level in self?.level = level }
        listener.onFailed = { [weak self] error in
            self?.turnOff()
            self?.phase = .failed(error.localizedDescription)
        }
        otherAudio.onChange = { [weak self] _ in self?.refreshAwake() }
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
            guard let self, !busy, self.phase == .listening else { return }
            self.gate.taskEnded(now: CACurrentMediaTime())
            self.refreshAwake()
        }.store(in: &watch)
        // Live (Gemini or OpenAI) is the other always-on voice: one at a time.
        state.$live.removeDuplicates().sink { [weak self] live in
            if live { self?.turnOff() }
        }.store(in: &watch)
    }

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
        if state.status != .connected && state.status != .connecting { state.connect() }
        open(cancellingEcho: state.voiceOn)
    }

    private func open(cancellingEcho: Bool) {
        phase = .starting
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.listener.start(cancellingEcho: cancellingEcho)
                if self.phase == .starting {
                    self.phase = .listening
                    self.refreshAwake()
                    // Spoken replies were switched while the microphone opened.
                    if self.state.voiceOn != cancellingEcho {
                        self.listener.stop()
                        self.open(cancellingEcho: self.state.voiceOn)
                    }
                } else { self.listener.stop() }
            } catch {
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func turnOff() {
        listener.stop()
        phase = .off
        gate.sleep()
        refreshAwake()
        heard = ""
        level = 0
    }

    /// A `say` line: spoken replies come back through the microphone.
    func freefallSaid(_ text: String) {
        guard state.voiceOn else { return }
        gate.echo.said(text, now: CACurrentMediaTime())
    }

    private func finished(_ text: String) {
        heard = ""
        guard phase == .listening, !state.listening else { return }
        switch gate.hear(text, busy: busy, now: CACurrentMediaTime()) {
        case .ignore, .awake:
            break
        case .stop:
            lastSent = "Stopped"
            state.stop()
        case .request(let request):
            lastSent = request
            state.ask(request)
        }
        refreshAwake()
    }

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
    static let size = NSSize(width: 360, height: 60)
    static let originKey = "handsFreePillOrigin"
    private var moved: NSObjectProtocol?
    private let defaults: UserDefaults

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
            guard let self else { return }
            self.defaults.set(NSStringFromPoint(self.frame.origin), forKey: Self.originKey)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Where it was left when that is still on a screen, else top centre under the menu bar.
    static func origin(saved: String?, screens: [NSScreen]) -> NSPoint {
        if let saved {
            let p = NSPointFromString(saved)
            let rect = NSRect(origin: p, size: size)
            if screens.contains(where: { $0.visibleFrame.intersects(rect) }) { return p }
        }
        let frame = (NSScreen.main ?? screens.first)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 6)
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

/// Freefall's own bar: the Drop, the name, what it hears or does, the mode it
/// acts in, and one switch. Canopy orange when on.
struct HandsFreePill: View {
    @ObservedObject var controller: HandsFreeController
    @ObservedObject var state: AppState

    var busy: Bool { HandsFreeController.busy(state.label) }
    var on: Bool { controller.on }

    var line: String {
        switch controller.phase {
        case .off:
            if busy { return working }
            return controller.modelInstalled ? "Hands-free is off" : "Needs FluidVoice's streaming model"
        case .starting:
            return "Starting on this Mac…"
        case .failed(let why):
            return why
        case .listening:
            if !controller.heard.isEmpty { return controller.heard }
            if busy { return working }
            if state.status != .connected { return "Connecting to the brain…" }
            return controller.awake ? "Listening. Say what to do" : "Say \"Freefall\" and what to do"
        }
    }

    var working: String {
        let detail = state.overlay.model.labelText
        switch state.label {
        case .thinking: return "Thinking…"
        case .waiting: return "Waiting for you"
        default: return detail.isEmpty || detail == "Working" ? "Working…" : detail
        }
    }

    var failed: Bool { if case .failed = controller.phase { return true } else { return false } }

    var body: some View {
        HStack(spacing: 11) {
            mark
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("Freefall").font(T.label).foregroundStyle(P.ink)
                    Text(state.mode.title.uppercased())
                        .font(.system(size: 9, weight: .bold)).tracking(0.6)
                        .foregroundStyle(state.mode == .drive ? P.canopyDeep : P.ink2)
                        .padding(.horizontal, 5).padding(.vertical, 1.5)
                        .background(Capsule().fill(state.mode == .drive ? P.canopySoft : P.hairline))
                        .accessibilityLabel("Mode \(state.mode.title)")
                }
                Text(line)
                    .font(T.callout)
                    .foregroundStyle(failed ? P.cutaway : (controller.heard.isEmpty ? P.ink2 : P.ink))
                    .lineLimit(1).truncationMode(.head)
                    .animation(nil, value: line)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if busy {
                Button { state.stop() } label: {
                    Image(systemName: "stop.fill").font(.system(size: 10, weight: .bold))
                        .foregroundStyle(P.ink)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(P.surfaceSunken))
                        .overlay(Circle().stroke(P.hairlineStrong, lineWidth: 0.5))
                }
                .buttonStyle(.plain).help("Stop (or say \"stop\")")
                .accessibilityLabel("Stop")
            }
            micSwitch
        }
        .padding(.leading, 14).padding(.trailing, 10)
        .frame(width: HandsFreePanel.size.width - 8, height: HandsFreePanel.size.height - 12)
        .background(WindowDragArea())
        .background(Capsule().fill(.regularMaterial))
        .background(Capsule().fill(P.materialTint))
        .overlay(Capsule().stroke(on ? P.canopy : P.hairlineStrong, lineWidth: on ? 1.5 : 0.5))
        .shadow(color: .black.opacity(0.22), radius: 10, y: 3)
        .frame(width: HandsFreePanel.size.width, height: HandsFreePanel.size.height)
        .animation(Theme.Motion.snappy, value: on)
        .animation(Theme.Motion.snappy, value: busy)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Freefall hands-free bar")
    }

    /// The Drop; it breathes with your voice while listening.
    var mark: some View {
        ZStack {
            Circle().fill(P.canopySoft)
                .frame(width: 30, height: 30)
                .scaleEffect(on ? 1 + controller.level * 0.45 : 0.8)
                .opacity(on ? 1 : 0)
                .animation(.easeOut(duration: 0.12), value: controller.level)
            DropMark(size: 18)
        }
        .frame(width: 30, height: 30)
    }

    var micSwitch: some View {
        Button { controller.toggle() } label: {
            ZStack {
                Circle().fill(on ? AnyShapeStyle(Theme.Gradient.body(for: .idle)) : AnyShapeStyle(P.surface))
                Circle().stroke(on ? Color.white.opacity(0.35) : P.hairlineStrong, lineWidth: on ? 1 : 0.5)
                if controller.phase == .starting {
                    ProgressView().controlSize(.small).tint(.white)
                } else {
                    Image(systemName: on ? "mic.fill" : "mic.slash")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(on ? Color.white : P.ink2)
                }
            }
            .frame(width: 34, height: 34)
        }
        .buttonStyle(.plain)
        .help(on ? "Turn hands-free off" : "Turn hands-free on: Freefall listens and acts when you finish a sentence")
        .accessibilityLabel(on ? "Hands-free on" : "Hands-free off")
    }
}

/// The popover's switch for the same thing, with the bar's own switch.
struct HandsFreeRow: View {
    @ObservedObject var controller: HandsFreeController

    var note: String {
        switch controller.phase {
        case .off: return controller.modelInstalled ? (controller.needsWakeWord ? "Say \"Freefall, …\" any time" : "Talk any time; it acts when you finish") : "Needs FluidVoice's streaming model"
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
            if controller.on {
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
