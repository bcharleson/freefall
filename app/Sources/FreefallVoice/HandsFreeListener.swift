import AVFoundation
import CoreML
import FluidAudio
import Foundation

/// Where hands-free voice finds its models: the Parakeet models that FluidVoice
/// (or anything else built on FluidAudio) already downloaded. Freefall reads them
/// in place and never downloads or changes them. The full-size one with its voice
/// detector is used when both are there, else the small streaming one.
public enum HandsFreeModel {
    /// The FluidAudio model folder in Application Support, the one FluidVoice uses.
    public static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
    }

    /// FluidAudio's layout for the 160 ms end-of-utterance model.
    public static var directory: URL {
        root.appendingPathComponent("parakeet-eou-streaming/parakeet-eou-streaming/160ms", isDirectory: true)
    }

    static let required = ["streaming_encoder.mlmodelc", "decoder.mlmodelc", "joint_decision.mlmodelc", "vocab.json"]

    static var readerDirectory: URL { root.appendingPathComponent("parakeet-tdt-0.6b-v2-coreml", isDirectory: true) }
    static var detectorFile: URL {
        root.appendingPathComponent("silero-vad-coreml/silero-vad-unified-256ms-v6.0.0.mlmodelc", isDirectory: true)
    }

    /// What `loadAccurate` opens. Not `AsrModels.modelsExist`: it wants the
    /// files of FluidAudio's newest download, and FluidVoice's older one, which
    /// loads fine, failed it, so hands-free fell back to the small model unseen.
    static let readerFiles = ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecision.mlmodelc"]

    public static var hasAccurate: Bool {
        let here = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        return readerFiles.allSatisfy { here(readerDirectory.appendingPathComponent($0)) }
            && ["parakeet_vocab.json", "vocab.json"].contains { here(readerDirectory.appendingPathComponent($0)) }
            && here(detectorFile)
    }
    static var hasLive: Bool {
        required.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }
    public static var isInstalled: Bool { hasAccurate || hasLive }

    /// Told why the full-size model did not load, before the small one is used.
    nonisolated(unsafe) public static var onFallback: ((Error) -> Void)?

    /// The best one here. A full-size model that does not load leaves the small one.
    static func load(endOfSpeechMs: Int) async throws -> any SentenceSource {
        if hasAccurate {
            do { return try await loadAccurate() } catch where hasLive { onFallback?(error) }
        }
        guard hasLive else { throw HandsFreeError.modelMissing }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        let live = StreamingEouAsrManager(configuration: config, chunkSize: .ms160, eouDebounceMs: endOfSpeechMs)
        try await live.loadModels(from: directory)
        return await LiveSource(live: live)
    }

    static func loadAccurate() async throws -> AccurateSource {
        let models = try AsrModels.loadLocal(from: readerDirectory, version: .v2)
        let reader = AsrManager(config: .default, models: models)
        try await reader.loadModels(models)
        // The first run is slow while the Neural Engine sets up: not on a real sentence.
        var state = try TdtDecoderState()
        _ = try? await reader.transcribe([Float](repeating: 0, count: 32_000), decoderState: &state)
        let config = MLModelConfiguration()
        config.computeUnits = .cpuOnly  // tiny; leaves the Neural Engine to the reader
        let detector = VadManager(vadModel: try await MLModel.load(contentsOf: detectorFile, configuration: config))
        return AccurateSource(detector: detector, reader: reader)
    }

    public static let missingMessage =
        "Hands-free needs a speech model from FluidVoice. Open FluidVoice, pick Parakeet TDT v2 (or the Parakeet realtime model) once, then turn hands-free on again."
}

public enum HandsFreeError: LocalizedError {
    case modelMissing
    case noMicrophone

    public var errorDescription: String? {
        switch self {
        case .modelMissing: return HandsFreeModel.missingMessage
        case .noMicrophone: return "No microphone is available."
        }
    }
}

/// Listens all the time while on, transcribes on this Mac (Neural Engine), and
/// reports each finished sentence. Nothing it hears leaves the computer: only
/// the finished text is handed to the app, which sends it like typed text.
///
/// Callbacks arrive on the main queue.
/// State changes only on the main thread; the audio tap and model callbacks hop there.
public final class HandsFreeListener: @unchecked Sendable {
    public var onPartial: ((String) -> Void)?
    public var onUtterance: ((HeardSentence) -> Void)?
    public var onLevel: ((Double) -> Void)?
    /// The microphone stopped by itself (headphones came or went) and did not come back.
    public var onFailed: ((Error) -> Void)?

    public private(set) var running = false
    /// Milliseconds of silence after speech before a sentence counts as
    /// finished, for the small streaming model. The full-size one: SentenceEnd.
    public var endOfSpeechMs = 900
    /// While true the microphone stays open but nothing is transcribed (push to
    /// talk is held). On resume the model starts a fresh sentence.
    public var paused: Bool {
        get { pauseLock.withLock { pausedValue } }
        set {
            let resumed = pauseLock.withLock { () -> Bool in
                let was = pausedValue
                pausedValue = newValue
                return was && !newValue
            }
            if resumed, let source { Task { await source.reset() } }
        }
    }
    private var pausedValue = false
    private let pauseLock = NSLock()

    private var engine: AVAudioEngine?
    private var changed: NSObjectProtocol?
    /// Started and not stopped since; a reopen must not outlive a stop.
    private var wanted = false
    /// Apple's echo canceller is on the open microphone.
    public private(set) var cancelsEcho = false
    private var source: (any SentenceSource)?
    private var feeder: Task<Void, Never>?
    private var feed: AsyncStream<AVAudioPCMBuffer>.Continuation?

    public init() {}

    /// Loads the model the first time (a second or two), then opens the microphone.
    /// `cancellingEcho`: with Apple's voice processing, which takes this Mac's own
    /// sound out of the microphone. It also turns other apps down a little, so it
    /// is for when Freefall speaks. Without it when this audio route refuses it.
    @MainActor public func start(cancellingEcho: Bool = false) async throws {
        wanted = true
        try await begin(cancellingEcho: cancellingEcho)
    }

    @MainActor private func begin(cancellingEcho: Bool) async throws {
        guard !running else { return }
        guard HandsFreeModel.isInstalled else { throw HandsFreeError.modelMissing }

        let source: any SentenceSource
        if let loaded = self.source {
            source = loaded
            await source.reset()
        } else {
            source = try await HandsFreeModel.load(endOfSpeechMs: endOfSpeechMs)
            self.source = source
        }

        if cancellingEcho {
            do { return try open(source, cancellingEcho: true) } catch {}
        }
        try open(source, cancellingEcho: false)
    }

    private func open(_ source: any SentenceSource, cancellingEcho: Bool) throws {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if cancellingEcho {
            try input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw HandsFreeError.noMicrophone }

        let (stream, continuation) = AsyncStream<AVAudioPCMBuffer>.makeStream(bufferingPolicy: .bufferingNewest(128))
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            let level = buffer.rmsLevel()
            if self?.paused != true, let copy = buffer.firstChannel() ?? buffer.copied() { continuation.yield(copy) }
            DispatchQueue.main.async { self?.onLevel?(level) }
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            continuation.finish()
            throw error
        }
        self.engine = engine
        cancelsEcho = cancellingEcho
        changed = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) {
            [weak self, weak engine] _ in
            // Turning voice processing on says this too; only a stopped engine needs a new one.
            guard let self, let engine, self.engine === engine, !engine.isRunning else { return }
            self.reopen()
        }
        feed = continuation
        // One task feeds the model in order; the actor does the work off main.
        let converter = AudioConverter()
        feeder = Task.detached(priority: .userInitiated) { [weak self] in
            for await buffer in stream {
                if Task.isCancelled { break }
                guard let samples = try? converter.resampleBuffer(buffer) else { continue }
                let events = await source.feed(samples)
                guard !events.isEmpty else { continue }
                DispatchQueue.main.async { events.forEach { self?.tell($0) } }
            }
        }
        running = true
    }

    private func tell(_ event: SentenceEvent) {
        switch event {
        case .partial(let text): onPartial?(text)
        case .sentence(let sentence): onUtterance?(sentence)
        }
    }

    /// The audio device changed under the microphone: open it again on the new one.
    private func reopen() {
        let echo = cancelsEcho
        close()
        Task { @MainActor [weak self] in
            guard let self, self.wanted else { return }
            do { try await self.begin(cancellingEcho: echo) } catch { self.onFailed?(error) }
            if !self.wanted { self.close() }
        }
    }

    public func stop() {
        wanted = false
        close()
    }

    private func close() {
        guard running else { return }
        running = false
        if let changed { NotificationCenter.default.removeObserver(changed) }
        changed = nil
        cancelsEcho = false
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        feed?.finish()
        feed = nil
        feeder?.cancel()
        feeder = nil
        onLevel?(0)
        if let source { Task { await source.reset() } }
    }
}

extension AVAudioPCMBuffer {
    /// The tap reuses its buffer; the model reads it later.
    func copied() -> AVAudioPCMBuffer? {
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
        out.frameLength = frameLength
        // Interleaved audio is one buffer of frames × channels.
        let channels = format.isInterleaved ? 1 : Int(format.channelCount)
        let frames = Int(frameLength) * (format.isInterleaved ? Int(format.channelCount) : 1)
        if let src = floatChannelData, let dst = out.floatChannelData {
            for c in 0..<channels { dst[c].update(from: src[c], count: frames) }
        } else if let src = int16ChannelData, let dst = out.int16ChannelData {
            for c in 0..<channels { dst[c].update(from: src[c], count: frames) }
        } else if let src = int32ChannelData, let dst = out.int32ChannelData {
            for c in 0..<channels { dst[c].update(from: src[c], count: frames) }
        } else {
            return nil
        }
        return out
    }

    /// The first channel alone, when there are several: voice processing gives
    /// nine on a MacBook Pro and puts the processed voice first. nil for mono.
    func firstChannel() -> AVAudioPCMBuffer? {
        guard format.channelCount > 1, !format.isInterleaved, let src = floatChannelData,
              let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1),
              let out = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: frameLength) else { return nil }
        out.frameLength = frameLength
        out.floatChannelData![0].update(from: src[0], count: Int(frameLength))
        return out
    }

    /// 0...1, for the pill's level.
    func rmsLevel() -> Double {
        guard let data = floatChannelData, frameLength > 0 else { return 0 }
        let n = Int(frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += data[0][i] * data[0][i] }
        let rms = sqrt(sum / Float(n))
        return Double(min(1, rms * 8))
    }
}
