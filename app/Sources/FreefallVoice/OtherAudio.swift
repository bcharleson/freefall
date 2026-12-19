import CoreAudio
import Foundation

/// Whether another app is playing sound. Reads only which processes have
/// output running, never the sound itself, so it needs no permission.
public enum OtherAudio {
    /// nil when macOS cannot say (before 14.2, or an error).
    public static func isPlaying(except own: pid_t = getpid()) -> Bool? {
        guard #available(macOS 14.2, *) else { return nil }
        let system = AudioObjectID(kAudioObjectSystemObject)
        var list = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return false }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &ids) == noErr else { return nil }
        return ids.contains { id in
            id != 0 && value(id, kAudioProcessPropertyIsRunningOutput) == 1
                && value(id, kAudioProcessPropertyPID) != UInt32(bitPattern: own)
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func value(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var a = address(selector), v: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }
}

/// Looks twice a second, off the main thread, only while asked to. Sound counts
/// as playing for a moment after it stops, so a video's last sentence is not
/// taken for the user's. Call on the main thread; `onChange` comes there too.
public final class OtherAudioWatch {
    public var onChange: ((Bool) -> Void)?
    /// True until the first look says otherwise.
    public private(set) var playing = true
    static let tail = 2.0

    private let queue = DispatchQueue(label: "ai.freefall.other-audio", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var lastHeard: Double?

    public init() {}

    public func start() {
        guard timer == nil else { return }
        playing = true
        lastHeard = nil
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 0.5)
        t.setEventHandler { [weak self, weak t] in
            let now = OtherAudio.isPlaying() ?? true
            DispatchQueue.main.async { if let self, let t, self.timer === t { self.saw(now) } }
        }
        timer = t
        t.resume()
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        playing = true
    }

    private func saw(_ heard: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if heard { lastHeard = now }
        let next = lastHeard.map { now - $0 < Self.tail } ?? false
        guard next != playing else { return }
        playing = next
        onChange?(next)
    }
}
