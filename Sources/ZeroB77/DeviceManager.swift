import CoreAudio
import Foundation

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
        var info = AudioDeviceInfo(id: id, uid: uid, name: name, manufacturer: manufacturer,
                                   inputChannels: ins, outputChannels: outs)
        guard isAggregate(transportType(id)) else {
            let focusrite = madeByFocusrite(manufacturer)
            info.inputParts = [ChannelPart(uid: uid, first: 1, count: ins, isFocusrite: focusrite)]
            info.outputParts = [ChannelPart(uid: uid, first: 1, count: outs, isFocusrite: focusrite)]
            return info
        }
        guard let subs = subDevices(id), let composition = composition(id) else {
            info.layoutKnown = false
            return info
        }
        // Members' channels follow each other in list order, except in a
        // stacked (multi-output) device, where every member gets channel 1 up.
        let stacked = (composition[kAudioAggregateDeviceIsStackedKey] as? NSNumber)?.boolValue ?? false
        // The main member sets the clock, so its own drift flag has no effect.
        let main = composition[kAudioAggregateDeviceMainSubDeviceKey] as? String
        let drifting = Set((composition[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]] ?? [])
            .filter { ($0[kAudioSubDeviceDriftCompensationKey] as? NSNumber)?.boolValue ?? false }
            .compactMap { $0[kAudioSubDeviceUIDKey] as? String }
            .filter { $0 != main })
        func parts(_ scope: AudioObjectPropertyScope) -> [ChannelPart] {
            var list: [ChannelPart] = []
            var first = 1
            for sub in subs {
                let n = channelCount(sub, scope: scope)
                guard n > 0 else { continue }
                let subUID = self.uid(of: sub) ?? ""
                list.append(ChannelPart(
                    uid: subUID, first: first, count: n,
                    isFocusrite: madeByFocusrite(stringProperty(sub, selector: kAudioObjectPropertyManufacturer) ?? ""),
                    driftCorrected: drifting.contains(subUID)))
                if !stacked { first += n }
            }
            return list
        }
        info.inputParts = parts(kAudioDevicePropertyScopeInput)
        info.outputParts = parts(kAudioDevicePropertyScopeOutput)
        // Members that don't add up mean the channel map would be a guess.
        info.layoutKnown = stacked || info.outputParts.reduce(0) { $0 + $1.count } == outs
        return info
    }

    private static func madeByFocusrite(_ manufacturer: String) -> Bool {
        manufacturer.localizedCaseInsensitiveContains("focusrite")
    }

    private static func isAggregate(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeAggregate || transport == kAudioDeviceTransportTypeAutoAggregate
    }

    private static func transportType(_ id: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var type: UInt32 = kAudioDeviceTransportTypeUnknown
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &type) == noErr
        else { return kAudioDeviceTransportTypeUnknown }
        return type
    }

    /// Active members of an aggregate; nil when they can't be read.
    private static func subDevices(_ id: AudioDeviceID) -> [AudioDeviceID]? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyActiveSubDeviceList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr else { return nil }
        guard size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ids) == noErr else { return nil }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioDeviceID>.size))
    }

    private static func composition(_ id: AudioDeviceID) -> NSDictionary? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyComposition,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var dict: CFDictionary = [:] as CFDictionary
        var size = UInt32(MemoryLayout<CFDictionary>.size)
        let status = withUnsafeMutablePointer(to: &dict) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
        }
        return status == noErr ? dict as NSDictionary : nil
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

    /// The device with this UID if sound can come out of it. Aggregates stay
    /// listed with no channels when all their members are gone.
    static func usableOutput(uid: String) -> AudioDeviceID? {
        allDevices().first(where: { $0.uid == uid && $0.outputChannels > 0 })?.id
    }

    /// Hardware, i.e. not a virtual or aggregate device (those can be silent).
    static func isRealOutput(_ id: AudioDeviceID) -> Bool {
        let t = transportType(id)
        return t != kAudioDeviceTransportTypeVirtual && t != kAudioDeviceTransportTypeUnknown && !isAggregate(t)
    }

    /// Where to land when the output to restore is gone: built-in first.
    static func fallbackOutput() -> AudioDeviceID? {
        let real = outputCandidates().map(\.id).filter(isRealOutput)
        return real.first { transportType($0) == kAudioDeviceTransportTypeBuiltIn } ?? real.first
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
/// death, nominal rate, channel layout and aggregate members. `onChange` runs on the main queue;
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
            // Aggregates only; plain devices refuse these, which is fine.
            add(d, kAudioAggregateDevicePropertyActiveSubDeviceList)
            add(d, kAudioAggregateDevicePropertyComposition)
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
