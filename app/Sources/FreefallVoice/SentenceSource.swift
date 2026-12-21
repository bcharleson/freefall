import AVFoundation
import CoreML
import FluidAudio
import Foundation

/// One finished sentence and what it took.
public struct HeardSentence: Sendable, Equatable {
    public let text: String
    /// From the last sound of it to now, the reading included; nil when not known.
    public let waitMs: Int?
    /// The model's time on the whole sentence, once; nil when not known.
    public let readMs: Int?
    /// Which model wrote it, for the log.
    public let model: String
}

enum SentenceEvent: Equatable, Sendable {
    case partial(String)
    case sentence(HeardSentence)
}

/// 16 kHz mono sound in, words out. No microphone in it, so it runs on files too.
protocol SentenceSource: Actor {
    func feed(_ samples: [Float]) async -> [SentenceEvent]
    /// Starts over, for example after push to talk.
    func reset() async
}

/// The full-size model reads the sentence again every quarter second while it is
/// being said (40 ms each on an M5 Max), so the words shown are its words, and the
/// last reading is the request. Between sentences only the voice detector runs.
actor AccurateSource: SentenceSource {
    static let name = "parakeet-tdt-0.6b-v2"
    private static let rate = 16_000
    /// Sound kept from before the first word, so its start is not clipped.
    private static let lead = rate
    /// The most of one sentence that is read. The model takes 15 s at a time.
    private static let longest = rate * 30
    /// From here on it is read once a second: each reading takes longer.
    private static let long = rate * 12

    private let detector: VadManager
    private let reader: AsrManager
    private var detectorState = VadStreamState.initial()
    private var waiting: [Float] = []  // not yet a whole detector frame
    private var sound: [Float] = []
    private var end = SentenceEnd()
    private var frames = 0
    private var readMs = 0

    init(detector: VadManager, reader: AsrManager) {
        self.detector = detector
        self.reader = reader
    }

    func feed(_ samples: [Float]) async -> [SentenceEvent] {
        var events: [SentenceEvent] = []
        waiting += samples
        while waiting.count >= VadManager.chunkSize {
            let frame = Array(waiting.prefix(VadManager.chunkSize))
            waiting.removeFirst(VadManager.chunkSize)
            events += await hear(frame)
        }
        return events
    }

    private func hear(_ frame: [Float]) async -> [SentenceEvent] {
        sound += frame
        let keep = end.spoke ? Self.longest : Self.lead
        if sound.count > keep { sound.removeFirst(sound.count - keep) }
        guard let result = try? await detector.processStreamingChunk(frame, state: detectorState) else { return [] }
        detectorState = result.state
        end.heard(speech: result.probability, seconds: Double(frame.count) / Double(Self.rate))
        guard end.spoke else { return [] }

        var events: [SentenceEvent] = []
        frames += 1
        if sound.count < Self.long || end.quiet > 0 || frames % 4 == 0 {
            let before = end.text
            await read()
            if end.text != before { events.append(.partial(end.text)) }
        }
        guard end.ended else { return events }
        // Nothing in it: a cough or a door.
        if !end.text.isEmpty {
            let quiet = end.quiet > 0 ? end.quiet : end.still
            events.append(.sentence(HeardSentence(
                text: end.text, waitMs: Int(quiet * 1000) + readMs, readMs: readMs, model: Self.name)))
        }
        startOver()
        return events
    }

    private func read() async {
        let began = ContinuousClock.now
        guard var state = try? TdtDecoderState(), let result = try? await reader.transcribe(sound, decoderState: &state) else { return }
        readMs = Int((ContinuousClock.now - began) / .milliseconds(1))
        end.read(result.text)
    }

    private func startOver() {
        sound = []
        end = SentenceEnd()
        frames = 0
    }

    func reset() {
        detectorState = .initial()
        waiting = []
        startOver()
    }
}

/// The small streaming model alone, for a Mac without the full-size one.
actor LiveSource: SentenceSource {
    static let name = "parakeet-realtime-eou-120m"
    private let live: StreamingEouAsrManager
    private let inbox = Inbox()

    init(live: StreamingEouAsrManager) async {
        self.live = live
        let inbox = inbox
        await live.setPartialCallback { text in inbox.put(.partial(text)) }
        await live.setEouCallback { text in
            inbox.put(.sentence(HeardSentence(text: text, waitMs: nil, readMs: nil, model: Self.name)))
        }
    }

    func feed(_ samples: [Float]) async -> [SentenceEvent] {
        guard let buffer = Self.buffer(samples) else { return [] }
        _ = try? await live.process(audioBuffer: buffer)
        let events = inbox.take()
        // The next sentence starts from nothing; sound after the end is kept.
        if events.contains(where: { if case .sentence = $0 { true } else { false } }) { try? await live.rearm(keepTranscript: false) }
        return events
    }

    func reset() async {
        await live.reset()
        _ = inbox.take()
    }

    private static func buffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        out.frameLength = out.frameCapacity
        samples.withUnsafeBufferPointer { out.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        return out
    }
}

/// What the streaming model said during one `process`; its callbacks run on its own actor.
private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [SentenceEvent] = []

    func put(_ event: SentenceEvent) { lock.withLock { events.append(event) } }
    func take() -> [SentenceEvent] {
        lock.withLock {
            defer { events = [] }
            return events
        }
    }
}
