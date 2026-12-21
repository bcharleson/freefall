import AVFoundation
import CoreML
import FluidAudio
import Foundation
import Testing
@testable import FreefallVoice

/// Hands-free accuracy and waiting time on recorded clips, old way against new.
/// Off unless FREEFALL_VOICE_BENCH names a folder of `name.wav` + `name.txt`
/// pairs; it needs the models, plays nothing and opens no microphone.
@Suite struct VoiceBench {
    static let folder = ProcessInfo.processInfo.environment["FREEFALL_VOICE_BENCH"]

    static func words(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "free fall", with: "freefall")
            .replacingOccurrences(of: "sixteen", with: "16").replacingOccurrences(of: "ten minutes", with: "10 minutes")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }

    static func errors(_ a: [String], _ b: [String]) -> Int {
        var row = Array(0...b.count)
        for i in 0..<a.count {
            var last = row[0]
            row[0] = i + 1
            for j in 0..<b.count {
                let next = min(row[j + 1] + 1, row[j] + 1, last + (a[i] == b[j] ? 0 : 1))
                last = row[j + 1]
                row[j + 1] = next
            }
        }
        return row[b.count]
    }

    /// The clip as the microphone gives it: 4096-frame buffers, then `after` seconds of the room.
    static func buffers(_ url: URL, noise: Float, after: Double) throws -> [AVAudioPCMBuffer] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let whole = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: whole)
        var seed: UInt64 = 42
        func hiss() -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return (Float(seed >> 40) / Float(1 << 24) * 2 - 1) * noise
        }
        let rate = format.sampleRate
        var all = (0..<Int(rate * 0.6)).map { _ in hiss() }
        all += (0..<Int(whole.frameLength)).map { whole.floatChannelData![0][$0] * 0.5 + hiss() }
        all += (0..<Int(rate * after)).map { _ in hiss() }
        return stride(from: 0, to: all.count, by: 4096).map { at in
            let part = all[at..<min(at + 4096, all.count)]
            let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(part.count))!
            b.frameLength = b.frameCapacity
            for (i, v) in part.enumerated() { b.floatChannelData![0][i] = v }
            return b
        }
    }

    @Test(.enabled(if: VoiceBench.folder != nil)) func oldAgainstNew() async throws {
        let dir = URL(fileURLWithPath: Self.folder!)
        let clips = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "wav" }.sorted { $0.path < $1.path }
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        let old = StreamingEouAsrManager(configuration: config, chunkSize: .ms160, eouDebounceMs: 900)
        try await old.loadModels(from: HandsFreeModel.directory)
        let began = ContinuousClock.now
        let source = try await HandsFreeModel.loadAccurate()
        print("loaded in", ContinuousClock.now - began)
        for noise in [Float(0.002), 0.02] {
            var said = 0, oldWrong = 0, newWrong = 0, oldWait: [Int] = [], newWait: [Int] = [], read: [Int] = [], parts = 0
            for clip in clips {
                let want = Self.words(try String(contentsOf: clip.deletingPathExtension().appendingPathExtension("txt"), encoding: .utf8))
                said += want.count
                let sound = try Self.buffers(clip, noise: noise, after: 5)
                let speechEnds = 0.6 + (try AVAudioFile(forReading: clip)).duration

                final class Box: @unchecked Sendable { var text: [String] = []; var partial = ""; var at: Double?; var now = 0.0 }
                let box = Box()
                await old.reset()
                await old.setPartialCallback { box.partial = $0 }
                await old.setEouCallback { text in box.text.append(text); box.at = box.now; Task { try? await old.rearm(keepTranscript: false) } }
                for b in sound {
                    box.now += Double(b.frameLength) / b.format.sampleRate
                    _ = try await old.process(audioBuffer: b)
                }
                let before = box.text.isEmpty ? box.partial : box.text.joined(separator: " ")
                oldWait.append(box.at.map { Int(($0 - speechEnds) * 1000) } ?? 9999)

                await source.reset()
                let converter = AudioConverter()
                var now = 0.0, heard: [HeardSentence] = [], at = 9.999 + speechEnds
                for b in sound {
                    now += Double(b.frameLength) / b.format.sampleRate
                    for case .sentence(let s) in await source.feed(try converter.resampleBuffer(b)) { heard.append(s); at = now }
                }
                let text = heard.map(\.text).joined(separator: " ")
                parts += heard.count > 1 ? 1 : 0
                read += heard.compactMap(\.readMs)
                newWait.append(Int((at - speechEnds) * 1000) + (heard.last?.readMs ?? 0))
                let e = [before, text].map { Self.errors(want, Self.words($0)) }
                oldWrong += e[0]; newWrong += e[1]
                if e[1] > 0 || heard.count != 1 {
                    print("\(clip.lastPathComponent) [\(want.joined(separator: " "))]\n   old: \(before)\n   new: \(heard.map(\.text))")
                }
            }
            func mid(_ x: [Int]) -> Int { x.sorted()[x.count / 2] }
            func p90(_ x: [Int]) -> Int { x.sorted()[x.count * 9 / 10] }
            func pct(_ n: Int) -> String { String(format: "%.1f%%", 100 * Double(n) / Double(said)) }
            print("noise \(noise): \(clips.count) clips, \(said) words")
            print("  word errors: old \(pct(oldWrong)), new \(pct(newWrong))")
            print("  wait after the last word: old \(mid(oldWait)) ms (p90 \(p90(oldWait))), new \(mid(newWait)) ms (p90 \(p90(newWait))); read \(mid(read)) ms; split \(parts)")
        }
    }
}

private extension AVAudioFile { var duration: Double { Double(length) / fileFormat.sampleRate } }

/// Loads the full-size model the way the app does. Off unless FREEFALL_VOICE_LOAD is set.
@Test(.enabled(if: ProcessInfo.processInfo.environment["FREEFALL_VOICE_LOAD"] != nil))
func accurateModelLoads() async throws {
    #expect(HandsFreeModel.hasAccurate)
    do { _ = try await HandsFreeModel.loadAccurate() } catch {
        Issue.record("loadAccurate: \(error) [\((error as NSError).domain) \((error as NSError).code)]")
    }
}
