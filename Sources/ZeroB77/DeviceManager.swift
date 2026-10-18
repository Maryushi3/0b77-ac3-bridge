import CoreAudio
import Foundation

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: AudioDeviceID
    /// Stable across replugs/reboots (AudioDeviceIDs are not).
    let uid: String
    let name: String
    let manufacturer: String
    let inputChannels: Int
    let outputChannels: Int

    var idValue: UInt32 { id }
    /// Focusrite interface: Start/streaming go through the mixer guard.
    var isFocusrite: Bool { manufacturer.localizedCaseInsensitiveContains("focusrite") }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

enum DeviceManager {
    static func allDevices() -> [AudioDeviceInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr
        else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids.compactMap { describe($0) }
    }

    static func inputCandidates() -> [AudioDeviceInfo] {
        allDevices().filter { $0.inputChannels >= 6 }
    }

    static func outputCandidates() -> [AudioDeviceInfo] {
        allDevices().filter { $0.outputChannels >= 2 }
    }

    // MARK: - private

    private static func describe(_ id: AudioDeviceID) -> AudioDeviceInfo? {
        guard let name = stringProperty(id, selector: kAudioDevicePropertyDeviceNameCFString)
            ?? stringProperty(id, selector: kAudioObjectPropertyName)
        else { return nil }
        let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID) ?? ""
        let manufacturer = stringProperty(id, selector: kAudioObjectPropertyManufacturer) ?? ""
        let ins = channelCount(id, scope: kAudioDevicePropertyScopeInput)
        let outs = channelCount(id, scope: kAudioDevicePropertyScopeOutput)
        return AudioDeviceInfo(id: id, uid: uid, name: name, manufacturer: manufacturer,
                               inputChannels: ins, outputChannels: outs)
    }

    private static func stringProperty(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cfStr: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &cfStr) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        guard status == noErr else { return nil }
        return cfStr as String
    }

    private static func channelCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr else { return 0 }
        let buf = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buf.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, buf) == noErr else { return 0 }
        // Walk the list in place: it holds one AudioBuffer per stream.
        let list = UnsafeMutableAudioBufferListPointer(buf.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func uid(of id: AudioDeviceID) -> String? {
        stringProperty(id, selector: kAudioDevicePropertyDeviceUID)
    }

    static func device(forUID uid: String) -> AudioDeviceID? {
        allDevices().first(where: { $0.uid == uid })?.id
    }

    static func nominalSampleRate(_ id: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate: Double = 0
        var size = UInt32(MemoryLayout<Double>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &rate) == noErr else { return 0 }
        return rate
    }

    /// System default output (what the user hears outside the bridge).
    static func defaultOutputDevice() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
            id != 0
        else { return nil }
        return id
    }

    static func setDefaultOutputDevice(_ id: AudioDeviceID) throws {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var v = id
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
            UInt32(MemoryLayout<AudioDeviceID>.size), &v)
        guard status == noErr else {
            throw NSError(domain: "0B77", code: 20,
                          userInfo: [NSLocalizedDescriptionKey:
                              "Could not switch system output (OSStatus \(status))"])
        }
    }
}

/// HAL property listeners for the running bridge's devices: list changes,
/// death, nominal rate and channel layout. `onChange` runs on the main queue;
/// the receiver re-checks what actually changed (any device list change fires).
///
/// Uses the C-function listener API: removal matches (proc, clientData)
/// exactly. The block API matches by block identity, and Swift re-bridges a
/// closure into a fresh block per call, so block listeners never come off.
final class DeviceWatch {
    /// Callback target. Outlives the watch briefly (see invalidate) so a HAL
    /// callback already in flight never touches freed memory.
    private final class Box: @unchecked Sendable {
        let onChange: @Sendable () -> Void
        init(_ f: @escaping @Sendable () -> Void) { onChange = f }
    }

    private static let proc: AudioObjectPropertyListenerProc = { _, _, _, client in
        guard let client else { return noErr }
        let box = Unmanaged<Box>.fromOpaque(client).takeUnretainedValue()
        DispatchQueue.main.async { box.onChange() }
        return noErr
    }

    private var registrations: [(AudioObjectID, AudioObjectPropertyAddress)] = []
    private var box: Box?
    private let client: UnsafeMutableRawPointer

    init(devices: [AudioDeviceID], onChange: @escaping @Sendable () -> Void) {
        let b = Box(onChange)
        box = b
        client = Unmanaged.passRetained(b).toOpaque()
        add(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
        for d in devices {
            add(d, kAudioDevicePropertyDeviceIsAlive)
            add(d, kAudioDevicePropertyNominalSampleRate)
            add(d, kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
            add(d, kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput)
        }
    }

    private func add(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) {
        var addr = AudioObjectPropertyAddress(
            mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectAddPropertyListener(obj, &addr, Self.proc, client) == noErr {
            registrations.append((obj, addr))
        }
    }

    func invalidate() {
        guard let b = box else { return }
        for (obj, addr) in registrations {
            var a = addr
            AudioObjectRemovePropertyListener(obj, &a, Self.proc, client)
        }
        registrations = []
        box = nil
        // Drop the callback's retain after any in-flight callback is done.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            Unmanaged.passUnretained(b).release()
        }
    }

    deinit { invalidate() }
}
