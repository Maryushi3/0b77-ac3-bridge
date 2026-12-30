// Tests for DeviceRules (built by Scripts/device-test.sh). No audio hardware.
import Foundation

nonisolated(unsafe) var failed = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "ok   \(name)" : "FAIL \(name)")
    if !ok { failed += 1 }
}

func dev(_ id: UInt32, _ uid: String, name: String = "", ins: Int = 0, outs: Int = 0,
         inParts: [ChannelPart]? = nil, outParts: [ChannelPart]? = nil, known: Bool = true) -> AudioDeviceInfo {
    AudioDeviceInfo(id: id, uid: uid, name: name, manufacturer: "", inputChannels: ins, outputChannels: outs,
                    inputParts: inParts ?? (ins > 0 ? [ChannelPart(uid: uid, first: 1, count: ins)] : []),
                    outputParts: outParts ?? (outs > 0 ? [ChannelPart(uid: uid, first: 1, count: outs)] : []),
                    layoutKnown: known)
}

let bh = dev(1, "BH", name: "BlackHole 16ch", ins: 16, outs: 16)
let scarlett = dev(2, "SC", name: "Scarlett 18i20 USB", ins: 20, outs: 20)
let speakers = dev(3, "SPK", name: "MacBook Speakers", outs: 2)
/// Speakers 1-2, then the interface on 3-22.
func aggregate(drift: Bool = false) -> AudioDeviceInfo {
    dev(4, "AGG", outs: 22, outParts: [
        ChannelPart(uid: "SPK", first: 1, count: 2),
        ChannelPart(uid: "SC", first: 3, count: 20, isFocusrite: true, driftCorrected: drift),
    ])
}

// Saved device
let twin = dev(9, "SC-2", name: "Scarlett 18i20 USB", outs: 20)
func resolve(_ uid: String, _ name: String, _ d: [AudioDeviceInfo]) -> UInt32? {
    DeviceRules.resolve(uid: uid, name: name, hint: "scarlett", in: d)
}
check("saved UID wins over a same-named device", resolve("SC", scarlett.name, [twin, scarlett]) == 2)
check("same-named device never replaces the saved UID", resolve("SC", scarlett.name, [twin, speakers]) == nil)
check("name alone works for old settings", resolve("", scarlett.name, [speakers, scarlett]) == 2)
check("old settings, device away: nothing guessed", resolve("", scarlett.name, [speakers]) == nil)
check("nothing saved: hint", resolve("", "", [speakers, scarlett]) == 2)
check("nothing saved, no match: nothing guessed", resolve("", "", [speakers]) == nil)

// Channels
check("saved pair kept", DeviceRules.effective(9, in: DeviceRules.pairRange(channels: 20)) == 9)
check("saved pair too high: first one", DeviceRules.effective(9, in: DeviceRules.pairRange(channels: 2)) == 1)
check("last pair of 20 is 19-20", DeviceRules.pairRange(channels: 20).upperBound == 20)
check("last bank of 16 is 11-16", DeviceRules.bankRange(channels: 16).upperBound == 12)
check("6 channels: one bank", DeviceRules.bankRange(channels: 6) == 1..<2)

// Speakers
check("pairs 1 and 2 ask, 3 doesn't", DeviceRules.mayFeedSpeakers(scarlett, pair: 1)
    && DeviceRules.mayFeedSpeakers(scarlett, pair: 2) && !DeviceRules.mayFeedSpeakers(scarlett, pair: 3))
check("member's outputs 1-2 ask", DeviceRules.mayFeedSpeakers(aggregate(), pair: 3)
    && DeviceRules.mayFeedSpeakers(aggregate(), pair: 4))
check("member's outputs 9-10 don't", !DeviceRules.mayFeedSpeakers(aggregate(), pair: 11))

// Routes
func route(_ i: AudioDeviceInfo, _ bank: Int, _ o: AudioDeviceInfo, _ pair: Int) -> DeviceRules.RouteProblem? {
    DeviceRules.routeProblem(input: i, bank: bank, output: o, pair: pair)
}
check("BlackHole to interface", route(bh, 1, scarlett, 9) == nil)
check("same device", route(bh, 1, bh, 9) == .sameDevice)
check("interface inside an aggregate", route(bh, 1, aggregate(), 11) == nil)
check("pair across two members", route(bh, 1, aggregate(), 2) == .spansDevices)
check("drift correction on the pair's device", route(bh, 1, aggregate(drift: true), 11) == .driftCorrected)
check("drift correction elsewhere is fine", route(bh, 1, aggregate(drift: true), 1) == nil)
check("unreadable members", route(bh, 1, dev(5, "X", outs: 22, outParts: [], known: false), 9) == .unknownLayout)
let multi = dev(6, "MULTI", outs: 2, outParts: [ChannelPart(uid: "SPK", first: 1, count: 2),
                                                ChannelPart(uid: "BH", first: 1, count: 16)])
check("output containing the input", route(bh, 1, multi, 1) == .sameDevice)
let mixIn = dev(7, "IN", ins: 36, inParts: [ChannelPart(uid: "SC", first: 1, count: 20),
                                            ChannelPart(uid: "BH", first: 21, count: 16)])
check("aggregate input, captured part elsewhere", route(mixIn, 21, scarlett, 9) == nil)
check("aggregate input, captured part is the output", route(mixIn, 1, scarlett, 9) == .sameDevice)

// Watchdog
check("unchanged layout", DeviceRules.sameLayout(aggregate(), aggregate()))
let swapped = dev(4, "AGG", outs: 22, outParts: [ChannelPart(uid: "SC", first: 1, count: 20, isFocusrite: true),
                                                 ChannelPart(uid: "SPK", first: 21, count: 2)])
check("reordered members, same channel count", !DeviceRules.sameLayout(aggregate(), swapped))
check("drift correction switched on", !DeviceRules.sameLayout(aggregate(), aggregate(drift: true)))

print(failed == 0 ? "DEVICE OK" : "\(failed) FAILED")
exit(failed == 0 ? 0 : 1)
