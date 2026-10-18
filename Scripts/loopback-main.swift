// Loopback harness for AudioBridge (built by Scripts/loopback-test.sh).
// BlackHole loops its outputs back to its inputs, so: a generator writes six
// tones into BlackHole 1-6, the bridge encodes them and plays IEC 61937 on
// 9-10, and a capture proc checks the bursts coming back on input 9-10.
// Modes: single | multi | churn | killchild
import CoreAudio
import Foundation

signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IOLBF, 0)

let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "single"
let bhUID = "BlackHole16ch_UID"
guard let bh = DeviceManager.device(forUID: bhUID) else {
    print("SKIP: BlackHole 16ch not installed"); exit(2)
}

/// Private aggregate [other device, BlackHole]: BlackHole sits behind the
/// other device's channels, so the bridge sees two streams per direction.
/// ZB77_AGG_DEVICE=<name substring> picks the other device.
func makeAggregate() -> (AudioDeviceID, inOff: Int, outOff: Int)? {
    let want = ProcessInfo.processInfo.environment["ZB77_AGG_DEVICE"]
    // Prefer a device with inputs too, so both directions go multi-stream.
    let pool = DeviceManager.allDevices().filter {
        $0.uid != bhUID && $0.outputChannels >= 2 && !$0.uid.isEmpty
            && (want == nil || $0.name.localizedCaseInsensitiveContains(want!))
    }
    guard let other = pool.first(where: { $0.inputChannels > 0 }) ?? pool.first else { return nil }
    let desc: [String: Any] = [
        kAudioAggregateDeviceUIDKey: "moe.mary.0b77.loopback.agg",
        kAudioAggregateDeviceNameKey: "0B77 loopback test",
        kAudioAggregateDeviceIsPrivateKey: 1,
        kAudioAggregateDeviceMainSubDeviceKey: bhUID,
        kAudioAggregateDeviceSubDeviceListKey: [
            [kAudioSubDeviceUIDKey: other.uid, kAudioSubDeviceDriftCompensationKey: 1],
            [kAudioSubDeviceUIDKey: bhUID, kAudioSubDeviceDriftCompensationKey: 0],
        ],
    ]
    var id: AudioDeviceID = 0
    guard AudioHardwareCreateAggregateDevice(desc as CFDictionary, &id) == noErr else { return nil }
    Thread.sleep(forTimeInterval: 1.0)
    print("aggregate: \(other.name) (\(other.inputChannels) in / \(other.outputChannels) out) + BlackHole")
    return (id, other.inputChannels, other.outputChannels)
}

// Generator: six distinct tones at -12 dBFS into BlackHole out 1-6.
final class Gen: @unchecked Sendable { var phase = 0 }
let gen = Gen()
var genID: AudioDeviceIOProcID?
AudioDeviceCreateIOProcIDWithBlock(&genID, bh, nil) { _, _, _, out, _ in
    let b = UnsafeMutableAudioBufferListPointer(out)[0]
    let n = Int(b.mNumberChannels)
    guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { return }
    let frames = Int(b.mDataByteSize) / (4 * n)
    for i in 0..<frames {
        for ch in 0..<6 {
            p[i * n + ch] = 0.25 * sinf(2 * .pi * Float(440 + 110 * ch) * Float(gen.phase + i) / 48000)
        }
    }
    gen.phase += frames
}

// Capture: BlackHole in 9-10 -> s16 stereo.
final class Cap: @unchecked Sendable { let lock = NSLock(); var data: [Int16] = []; var on = false }
let cap = Cap()
var capID: AudioDeviceIOProcID?
AudioDeviceCreateIOProcIDWithBlock(&capID, bh, nil) { _, inp, _, _, _ in
    let b = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inp))[0]
    let n = Int(b.mNumberChannels)
    guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { return }
    let frames = Int(b.mDataByteSize) / (4 * n)
    cap.lock.lock()
    if cap.on {
        for i in 0..<frames {
            cap.data.append(Int16(clamping: Int((p[i * n + 8] * 32768).rounded())))
            cap.data.append(Int16(clamping: Int((p[i * n + 9] * 32768).rounded())))
        }
    }
    cap.lock.unlock()
}
AudioDeviceStart(bh, genID)
AudioDeviceStart(bh, capID)

/// IEC 61937 preamble Pa=F872 Pb=4E1F, one burst every 1536 stereo samples.
func bursts(_ s: [Int16], label: String) -> Bool {
    var starts: [Int] = []
    var i = 0
    while i + 1 < s.count {
        if UInt16(bitPattern: s[i]) == 0xF872, UInt16(bitPattern: s[i + 1]) == 0x4E1F {
            starts.append(i / 2); i += 2
        } else { i += 1 }
    }
    let gaps = zip(starts.dropFirst(), starts).map { $0 - $1 }
    let good = gaps.filter { $0 == 1536 }.count
    print("[\(label)] \(s.count / 2) frames captured, \(starts.count) bursts, \(good)/\(gaps.count) gaps of 1536")
    return starts.count > 20 && good >= gaps.count - 2
}

func stream(inDev: AudioDeviceID, outDev: AudioDeviceID, outCh: Int, inCh: Int, label: String) -> Bool {
    let b = AudioBridge(inDevice: inDev, outDevice: outDev, firstChannel: outCh,
                        firstInChannel: inCh, bitrate: 640, prefill: 2)
    do { try b.start() } catch { print("[\(label)] start failed: \(error)"); return false }
    Thread.sleep(forTimeInterval: 0.5)
    cap.lock.lock(); cap.data.removeAll(); cap.on = true; cap.lock.unlock()
    var peak: Float = 0
    for _ in 0..<8 {
        Thread.sleep(forTimeInterval: 0.5)
        peak = max(peak, b.stats.inPeak)
    }
    cap.lock.lock(); cap.on = false; let s = cap.data; cap.lock.unlock()
    let st = b.stats
    print("[\(label)] alive=\(b.isAlive) drops=\(st.drops) underruns=\(st.underruns) inPeak=\(String(format: "%.3f", peak))")
    b.stop()
    if peak < 0.0001 { print("[\(label)] input silent: grant microphone access to your terminal") }
    return bursts(s, label: label) && abs(peak - 0.25) < 0.01
}

var ok = true
switch mode {
case "single":
    ok = stream(inDev: bh, outDev: bh, outCh: 9, inCh: 1, label: "single")
case "multi":
    guard let (agg, inOff, outOff) = makeAggregate() else { print("SKIP: no device to aggregate with"); exit(2) }
    ok = stream(inDev: agg, outDev: agg, outCh: outOff + 9, inCh: inOff + 1, label: "multi")
    AudioHardwareDestroyAggregateDevice(agg)
case "churn":
    for k in 0..<25 {
        let b = AudioBridge(inDevice: bh, outDevice: bh, firstChannel: 9, firstInChannel: 1,
                            bitrate: 640, prefill: 1)
        try! b.start()
        Thread.sleep(forTimeInterval: Double(k % 5) * 0.03 + 0.01)
        b.prefill = k % 8 + 1
        b.stop()
    }
    print("[churn] 25 start/stop cycles")
case "killchild":
    let b = AudioBridge(inDevice: bh, outDevice: bh, firstChannel: 9, firstInChannel: 1,
                        bitrate: 640, prefill: 2)
    try! b.start()
    Thread.sleep(forTimeInterval: 1.5)
    let before = b.isAlive
    let k = Process()
    k.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
    k.arguments = ["-KILL", "-P", "\(getpid())", "ffmpeg"]
    try! k.run(); k.waitUntilExit()
    Thread.sleep(forTimeInterval: 1.5)
    print("[killchild] alive before=\(before) after=\(b.isAlive)")
    ok = before && !b.isAlive
    b.stop()
default:
    print("unknown mode \(mode)"); ok = false
}
AudioDeviceStop(bh, genID)
AudioDeviceStop(bh, capID)
AudioDeviceDestroyIOProcID(bh, genID!)
AudioDeviceDestroyIOProcID(bh, capID!)
print(ok ? "PASS \(mode)" : "FAIL \(mode)")
exit(ok ? 0 : 1)
