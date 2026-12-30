import CoreAudio

/// One real device's share of a device's channels in one direction: the whole
/// device, or one member of an aggregate / multi-output device.
struct ChannelPart: Hashable, Sendable {
    /// UID of the real device.
    let uid: String
    /// 1-based channel of the containing device that is the real device's channel 1.
    let first: Int
    let count: Int
    var isFocusrite = false
    /// Drift correction resamples this member: fine for PCM, fatal for AC-3.
    var driftCorrected = false

    func overlaps(_ ch: Int, width: Int) -> Bool { ch + width > first && ch < first + count }
    func contains(_ ch: Int, width: Int) -> Bool { ch >= first && ch + width <= first + count }
    /// Number of channel `ch` on the real device itself.
    func local(_ ch: Int) -> Int { ch - first + 1 }
}

struct AudioDeviceInfo: Identifiable, Hashable {
    let id: AudioDeviceID
    /// Stable across replugs/reboots (AudioDeviceIDs are not).
    let uid: String
    let name: String
    let manufacturer: String
    let inputChannels: Int
    let outputChannels: Int
    /// The real devices behind the channels; one entry unless it's an aggregate.
    var inputParts: [ChannelPart] = []
    var outputParts: [ChannelPart] = []
    /// False for an aggregate whose members couldn't be read: never stream there.
    var layoutKnown = true

    /// Focusrite involved: Start/streaming go through the mixer guard.
    var isFocusrite: Bool { outputParts.contains { $0.isFocusrite } }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

/// Decisions about devices and channels, as pure functions so they can be
/// tested without hardware (Scripts/device-test.sh).
enum DeviceRules {
    /// The saved device: by UID, or by name for settings from before UIDs were
    /// saved. A same-named device with another UID is a different device. The
    /// hint only counts if nothing was ever saved.
    static func resolve(uid: String, name: String, hint: String,
                        in devices: [AudioDeviceInfo]) -> AudioDeviceID? {
        if !uid.isEmpty { return devices.first { $0.uid == uid }?.id }
        if !name.isEmpty { return devices.first { $0.name == name }?.id }
        return devices.first { $0.name.localizedCaseInsensitiveContains(hint) }?.id
    }

    /// First channels of 6-channel banks (hard 5.1): 1–6, 2–7, … never past
    /// the device's last channel. Tiny devices fall back to pairs.
    static func bankRange(channels: Int) -> Range<Int> {
        if channels >= 6 { return 1..<(min(60, channels - 4)) }
        return 1..<(min(64, max(2, channels)))
    }

    /// First channels of stereo pairs (SPDIF out).
    static func pairRange(channels: Int) -> Range<Int> {
        1..<(min(64, max(2, channels)))
    }

    /// The saved first channel if the device has it, else the first valid one.
    /// Never save the result: the device may be back to its full size later.
    static func effective(_ saved: Int, in range: Range<Int>) -> Int {
        range.contains(saved) ? saved : range.lowerBound
    }

    /// Channels 1–2 feed the speakers, of the device itself or of any member.
    static func mayFeedSpeakers(_ out: AudioDeviceInfo, pair: Int) -> Bool {
        pair <= 2 || out.outputParts.contains { $0.overlaps(pair, width: 2) && $0.local(pair) <= 2 }
    }

    enum RouteProblem: Equatable {
        case sameDevice
        case unknownLayout
        case spansDevices
        case driftCorrected
    }

    /// Why a bitstream on `pair` can't work or isn't safe, whatever the mixer says.
    static func routeProblem(input: AudioDeviceInfo, bank: Int,
                             output: AudioDeviceInfo, pair: Int) -> RouteProblem? {
        if input.uid == output.uid { return .sameDevice }
        guard output.layoutKnown, input.layoutKnown else { return .unknownLayout }
        let outs = output.outputParts.filter { $0.overlaps(pair, width: 2) }
        let captured = Set(input.inputParts.filter { $0.overlaps(bank, width: 6) }.map(\.uid))
        // Encoding our own output again would loop full-scale noise.
        if outs.contains(where: { captured.contains($0.uid) }) { return .sameDevice }
        if outs.contains(where: { !$0.contains(pair, width: 2) }) { return .spansDevices }
        if outs.contains(where: \.driftCorrected) { return .driftCorrected }
        return nil
    }

    /// Same channels on the same real devices, i.e. a running stream still
    /// lands where it was checked.
    static func sameLayout(_ a: AudioDeviceInfo, _ b: AudioDeviceInfo) -> Bool {
        a.uid == b.uid && a.inputChannels == b.inputChannels && a.outputChannels == b.outputChannels
            && a.inputParts == b.inputParts && a.outputParts == b.outputParts && a.layoutKnown == b.layoutKnown
    }
}
