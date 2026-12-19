import AVFoundation
import CoreML
import FluidAudio
import Foundation

/// Where hands-free voice finds its model: the streaming Parakeet model that
/// FluidVoice (or anything else built on FluidAudio) already downloaded. Freefall
/// reads it in place and never downloads or changes it.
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

    public static var isInstalled: Bool {
        required.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    public static let missingMessage =
        "Hands-free needs FluidVoice's streaming speech model. Open FluidVoice, pick the Parakeet realtime (EOU) model once, then turn hands-free on again."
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
    public var onUtterance: ((String) -> Void)?
    public var onLevel: ((Double) -> Void)?
    /// The microphone stopped by itself (headphones came or went) and did not come back.
    public var onFailed: ((Error) -> Void)?

    public private(set) var running = false
    /// Milliseconds of silence after speech before a sentence counts as finished.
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
            if resumed, let asr { Task { await asr.reset() } }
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
    private var asr: StreamingEouAsrManager?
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

        let manager: StreamingEouAsrManager
        if let asr {
            manager = asr
            await manager.reset()
        } else {
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            manager = StreamingEouAsrManager(configuration: config, chunkSize: .ms160, eouDebounceMs: endOfSpeechMs)
            try await manager.loadModels(from: HandsFreeModel.directory)
            asr = manager
        }
        await manager.setPartialCallback { [weak self] text in
            DispatchQueue.main.async { self?.onPartial?(text) }
        }
        await manager.setEouCallback { [weak self] text in
            DispatchQueue.main.async { self?.onUtterance?(text) }
            // The next sentence starts from nothing; audio after the end is kept.
            Task { try? await manager.rearm(keepTranscript: false) }
        }

        if cancellingEcho {
            do { return try open(manager, cancellingEcho: true) } catch {}
        }
        try open(manager, cancellingEcho: false)
    }

    private func open(_ manager: StreamingEouAsrManager, cancellingEcho: Bool) throws {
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
        feeder = Task.detached(priority: .userInitiated) {
            for await buffer in stream {
                if Task.isCancelled { break }
                _ = try? await manager.process(audioBuffer: buffer)
            }
        }
        running = true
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
        if let asr { Task { await asr.reset() } }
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
