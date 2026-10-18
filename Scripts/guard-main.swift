// Hardware-free tests for FocusriteGuard.check (built by Scripts/guard-test.sh).
// A synthetic 18i20-shaped device: 8 analogue + 20 playback sources, 24 mixer
// slots, stereo mixes A-F (L/R lanes), two S/PDIF outputs.
import Foundation

func control(_ tag: String, _ id: Int) -> String { "<\(tag) id=\"\(id)\"/>" }

func deviceXML() -> String {
    var sources = ""
    for ch in 1...8 { sources += "<analogue id=\"\(1000 + ch)\" name=\"Analogue \(ch)\"/>" }
    for ch in 1...20 { sources += "<playback id=\"\(1100 + ch)\" name=\"Playback \(ch)\"/>" }
    var slots = ""
    for k in 0..<24 { slots += "<input>\(control("source", 100 + k * 2))\(control("stereo", 101 + k * 2))</input>" }
    var mixes = ""
    for (i, name) in ["Mix A", "Mix B", "Mix C", "Mix D", "Mix E", "Mix F"].enumerated() {
        for lane in 0..<2 {
            let base = 2000 + i * 400 + lane * 200
            var ins = ""
            for k in 0..<24 {
                let b = base + 2 + k * 4
                ins += "<input>\(control("gain", b))\(control("pan", b + 1))\(control("mute", b + 2))\(control("solo", b + 3))</input>"
            }
            mixes += "<mix id=\"\(base)\" name=\"\(name)\" stereo-name=\"\(lane == 0 ? name : "")\">\(control("meter", base + 199))\(control("talkback", base + 1))\(ins)</mix>"
        }
    }
    let spdif = (1...2).map { k in
        "<spdif-rca name=\"S/PDIF Output \(k)\">\(control("source", 3000 + k * 10))\(control("mute", 3001 + k * 10))\(control("assign-talkback-mix", 3002 + k * 10))</spdif-rca>"
    }.joined()
    return """
    <device-arrival><device id="7" model="Scarlett 18i20 (3rd Gen)" serial-number="TEST123">\
    <mixer><inputs>\(slots)</inputs><mixes>\(mixes)</mixes></mixer>\
    <inputs>\(sources)</inputs><outputs>\(spdif)</outputs>\
    <clocking>\(control("locked", 4000))\(control("sample-rate", 4001))</clocking>\
    <settings><spdif-mode>\(control("mode", 4002))</spdif-mode></settings>\
    </device></device-arrival>
    """
}

let schema = FocusriteSchema(device: XMLNode.parse(deviceXML())!.child("device")!)!
// Mix E lanes: 3600 (L, carries values) / 3800 (R). Input k of lane L: gain 3602+4k.
func mixE(_ k: Int, _ field: Int) -> String { String(3602 + k * 4 + field) }  // 0 gain 1 pan 2 mute 3 solo

/// The user's working layout: S/PDIF <- Mix E; slot 0 = Playback 1-2 stereo
/// (muted), slot 1 = Analogue 3, slot 2 = Playback 9-10 stereo at 0 dB.
func base() -> [String: String] {
    var v: [String: String] = [
        "4000": "true", "4001": "48 kHz", "4002": "S/PDIF RCA",
        "3010": "3600", "3020": "3800",
        "100": "1101", "101": "true",  // slot 0: Playback 1-2
        "102": "1003",                 // slot 1: Analogue 3
        "104": "1109", "105": "true",  // slot 2: Playback 9-10
    ]
    for k in 0..<24 { v[mixE(k, 0)] = "0" }
    v[mixE(0, 2)] = "true"  // Playback 1-2 muted
    v[mixE(1, 2)] = "true"  // Analogue 3 muted
    return v
}

var failures = 0
func expect(_ label: String, _ v: [String: String], pair: Int = 9, _ want: [FocusriteIssue]) {
    let got = FocusriteGuard.check(schema, values: v, pair: pair)
    let ok = got == want
    if !ok { failures += 1 }
    print("\(ok ? "ok  " : "FAIL") \(label)\(ok ? "" : "\n     want \(want)\n     got  \(got)")")
}

expect("working layout is safe", base(), [])
expect("Playback 1-2 unmuted in Mix E", base().merging([mixE(0, 2): "false"]) { $1 },
       [.mixExtra(mix: "Mix E", source: "Playback 1–2")])
expect("mute item absent = unmuted", { var v = base(); v[mixE(0, 2)] = nil; return v }(),
       [.mixExtra(mix: "Mix E", source: "Playback 1–2")])
expect("other input fader at -inf counts as silent",
       base().merging([mixE(0, 2): "false", mixE(0, 0): "-128"]) { $1 }, [])
expect("pair muted", base().merging([mixE(2, 2): "true"]) { $1 }, [.pairMissing("Mix E")])
expect("pair at +6 dB", base().merging([mixE(2, 0): "6"]) { $1 }, [.pairGain(mix: "Mix E", gain: "6")])
expect("pair panned", base().merging([mixE(2, 1): "-20"]) { $1 }, [.pairPan(mix: "Mix E", pan: "-20")])
expect("solo on another input silences the pair",
       base().merging([mixE(1, 2): "false", mixE(1, 3): "true"]) { $1 },
       [.mixExtra(mix: "Mix E", source: "Analogue 3"), .pairMissing("Mix E")])
expect("muted + soloed input stays silent", base().merging([mixE(1, 3): "true"]) { $1 },
       [.pairMissing("Mix E")])
expect("solo on the pair silences the rest",
       base().merging([mixE(0, 2): "false", mixE(2, 3): "true"]) { $1 }, [])
expect("pair as mono slot", base().merging(["105": "false"]) { $1 }, [.pairMono("Mix E"), .pairMissing("Mix E")])
expect("pair patched twice", base().merging(["106": "1109", "107": "true"]) { $1 },
       [.pairTwice("Mix E")])
expect("direct routing Playback 9/10", base().merging(["3010": "1109", "3020": "1110"]) { $1 }, [])
expect("direct routing, wrong pair", base().merging(["3010": "1101", "3020": "1102"]) { $1 },
       [.spdifSource("Playback 1 / Playback 2")])
expect("S/PDIF from a mix with no values set (fails closed)",
       base().merging(["3010": "2400", "3020": "2600"]) { $1 },
       [.mixExtra(mix: "Mix B", source: "Playback 1–2"), .mixExtra(mix: "Mix B", source: "Analogue 3"),
        .pairGain(mix: "Mix B", gain: "?")])
expect("S/PDIF lanes swapped", base().merging(["3010": "3800", "3020": "3600"]) { $1 },
       [.spdifSource("Mix E")])
expect("S/PDIF unpatched", { var v = base(); v["3010"] = nil; v["3020"] = nil; return v }(),
       [.spdifSource("–")])
expect("Dual ADAT mode", base().merging(["4002": "Dual ADAT"]) { $1 }, [.spdifOff("Dual ADAT")])
expect("S/PDIF Optical is fine", base().merging(["4002": "S/PDIF Optical"]) { $1 }, [])
expect("clock unlocked", base().merging(["4000": "false"]) { $1 }, [.clockUnlocked])
expect("44.1 kHz", base().merging(["4001": "44.1 kHz"]) { $1 }, [.sampleRate("44.1 kHz")])
expect("S/PDIF muted", base().merging(["3011": "true"]) { $1 }, [.spdifMuted])
expect("talkback on S/PDIF", base().merging(["3022": "true"]) { $1 }, [.spdifTalkback])
expect("talkback into Mix E", base().merging(["3601": "true"]) { $1 }, [.mixTalkback("Mix E")])
expect("pair 9 on a device without Playback 21", base(), pair: 20, [.spdifSource("Mix E")])
expect("unknown pair gain fails closed", { var v = base(); v[mixE(2, 0)] = nil; return v }(),
       [.pairGain(mix: "Mix E", gain: "?")])

print(failures == 0 ? "GUARD OK" : "GUARD FAILED (\(failures))")
exit(failures == 0 ? 0 : 1)
