#if os(macOS)
import CoreAudio
import Foundation
import Synchronization

/// The output the sound goes to, and whether AVPlayer can play there through a tap on its mix.
///
/// Such a tap runs at 48 kHz whatever the output does. An output asks for up to 1024 of its own frames at a time, which is
/// all the system's mixer can take, and a slower output needs more than that at 48 kHz. On macOS 26, AVPlayer then stops
/// without an error.
final class SoundOutput: Sendable {
    static let shared = SoundOutput()
    static let didChange = Notification.Name("SoundOutputDidChange")
    static let tapRate = 48_000.0

    private struct State {
        var device = AudioObjectID(kAudioObjectUnknown)
        var rate = 0.0
        /// The tap stopped playback at this output, for whatever reason.
        var failed = false
        var takesTap: Bool { !failed && (rate == 0 || rate >= SoundOutput.tapRate) }
    }

    private let state = Mutex(State())
    private let watched = Mutex(Set<AudioObjectID>())
    private let queue = DispatchQueue(label: "youtubetv.sound-output")

    var takesTap: Bool { state.withLock { $0.takesTap } }

    private init() {
        // The engine reads the first answer right away. Later ones can take the system a while.
        update()
        watch(kAudioHardwarePropertyDefaultOutputDevice, of: AudioObjectID(kAudioObjectSystemObject))
    }

    /// No tap again until the output or its rate changes.
    func tapFailed() {
        state.withLock { $0.failed = true }
    }

    private func update() {
        let device: AudioObjectID = Self.read(kAudioHardwarePropertyDefaultOutputDevice, of: AudioObjectID(kAudioObjectSystemObject)) ?? 0
        watch(kAudioDevicePropertyNominalSampleRate, of: device)
        let rate: Double = Self.read(kAudioDevicePropertyNominalSampleRate, of: device) ?? 0
        let changed = state.withLock { state in
            guard device != state.device || rate != state.rate else { return false }
            state = State(device: device, rate: rate)
            return true
        }
        if changed { NotificationCenter.default.post(name: Self.didChange, object: nil) }
    }

    private func watch(_ property: AudioObjectPropertySelector, of object: AudioObjectID) {
        guard watched.withLock({ $0.insert(object).inserted }) else { return }
        var address = Self.address(property)
        AudioObjectAddPropertyListenerBlock(object, &address, queue) { [weak self] _, _ in self?.update() }
    }

    private static func address(_ property: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        .init(mSelector: property, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<Value: BitwiseCopyable>(_ property: AudioObjectPropertySelector, of object: AudioObjectID) -> Value? {
        var address = address(property)
        var size = UInt32(MemoryLayout<Value>.size)
        return withUnsafeTemporaryAllocation(of: Value.self, capacity: 1) { value in
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, value.baseAddress!) == noErr ? value[0] : nil
        }
    }
}
#endif
