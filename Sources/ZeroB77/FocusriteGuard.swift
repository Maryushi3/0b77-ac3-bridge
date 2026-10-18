import Foundation

/// Focusrite mixer guard: the S/PDIF output must carry our playback pair and
/// nothing else, bit for bit. Model of the device as Focusrite Control's
/// server describes it (`<device-arrival>`), plus the check itself — a pure
/// function so it can be exercised without hardware.
///
/// Semantics observed on a Scarlett 18i20 (3rd Gen), Focusrite Control 3.27:
/// the server only sends non-default values (an absent mute/solo is off, an
/// absent slot source is "none"); gains are dB strings, -128 = -inf; stereo
/// mixes carry their values on the L lane only; stereo mixer slots carry
/// theirs on the first slot of the pair.
struct FocusriteSchema: Sendable {
    struct Slot: Sendable { let source: String?; let stereo: String? }
    struct MixInput: Sendable { let gain, pan, mute, solo: String? }
    struct Mix: Sendable {
        let id: String
        let name: String
        let stereoName: String
        let talkback: String?
        let inputs: [MixInput]
    }
    struct Output: Sendable { let source, mute, talkback: String? }

    let deviceID: String
    let model: String
    let serial: String
    /// Playback N (1-based, = CoreAudio output channel N) -> element id.
    let playback: [Int: String]
    /// Element id -> display name, for everything a source item can point at.
    let names: [String: String]
    let slots: [Slot]
    let mixes: [Mix]
    let spdif: [Output]
    let spdifMode: String?
    let clockLocked: String?
    let sampleRate: String?
    let meterIDs: Set<String>
    let initialValues: [String: String]

    init?(device d: XMLNode) {
        guard d.tag == "device", let id = d.attrs["id"] else { return nil }
        deviceID = id
        model = d.attrs["model"] ?? ""
        serial = d.attrs["serial-number"] ?? ""

        var playback: [Int: String] = [:]
        var names: [String: String] = [:]
        for src in d.child("inputs")?.children ?? [] {
            guard let sid = src.attrs["id"], let name = src.attrs["name"] else { continue }
            names[sid] = name
            if src.tag == "playback", let n = Int(name.split(separator: " ").last ?? "") {
                playback[n] = sid
            }
        }
        let mixer = d.child("mixer")
        slots = (mixer?.child("inputs")?.all("input") ?? []).map {
            Slot(source: $0.id("source"), stereo: $0.id("stereo"))
        }
        mixes = (mixer?.child("mixes")?.all("mix") ?? []).compactMap { m in
            guard let mid = m.attrs["id"] else { return nil }
            names[mid] = m.attrs["name"] ?? mid
            return Mix(id: mid, name: m.attrs["name"] ?? mid,
                       stereoName: m.attrs["stereo-name"] ?? "",
                       talkback: m.id("talkback"),
                       inputs: m.all("input").map {
                           MixInput(gain: $0.id("gain"), pan: $0.id("pan"),
                                    mute: $0.id("mute"), solo: $0.id("solo"))
                       })
        }
        spdif = (d.child("outputs")?.all("spdif-rca") ?? []).map {
            Output(source: $0.id("source"), mute: $0.id("mute"), talkback: $0.id("assign-talkback-mix"))
        }
        spdifMode = d.child("settings")?.child("spdif-mode")?.id("mode")
        clockLocked = d.child("clocking")?.id("locked")
        sampleRate = d.child("clocking")?.id("sample-rate")

        var meters: Set<String> = []
        var initial: [String: String] = [:]
        d.walk { n in
            guard let nid = n.attrs["id"] else { return }
            if n.tag == "meter" { meters.insert(nid) }
            if let v = n.attrs["value"] { initial[nid] = v }
        }
        self.playback = playback
        self.names = names
        meterIDs = meters
        initialValues = initial
    }
}

enum FocusriteIssue: Equatable, Sendable {
    // Can't verify at all (fail closed).
    case serverUnavailable
    case deviceUnknown
    case waiting
    // Device-wide.
    case spdifOff(String)
    case clockUnlocked
    case sampleRate(String)
    // S/PDIF output itself.
    case spdifMuted
    case spdifTalkback
    case spdifSource(String)
    // S/PDIF fed by a mix.
    case mixNotStereo(String)
    case mixTalkback(String)
    case mixExtra(mix: String, source: String)
    case pairMissing(String)
    case pairMono(String)
    case pairTwice(String)
    case pairGain(mix: String, gain: String)
    case pairPan(mix: String, pan: String)

    /// Transient: the link is (re)connecting or still loading state.
    var isTransient: Bool { self == .serverUnavailable || self == .deviceUnknown || self == .waiting }
}

enum FocusriteGuard {
    /// Problems with putting a bitstream on Playback `pair`/`pair+1`; empty =
    /// the S/PDIF output carries exactly that pair, untouched. Accepted paths:
    /// S/PDIF L/R sourced straight from Playback pair/pair+1, or from one
    /// stereo-linked mix whose only audible input is the stereo slot of that
    /// pair at 0 dB, centred, with no talkback.
    static func check(_ s: FocusriteSchema, values v: [String: String], pair n: Int) -> [FocusriteIssue] {
        func val(_ id: String?) -> String? { id.flatMap { v[$0] } }
        func on(_ id: String?) -> Bool { val(id) == "true" }
        var issues: [FocusriteIssue] = []

        if s.spdifMode != nil {
            let mode = val(s.spdifMode) ?? "?"
            if !mode.hasPrefix("S/PDIF") { issues.append(.spdifOff(mode)) }
        }
        if s.clockLocked != nil, !on(s.clockLocked) { issues.append(.clockUnlocked) }
        if s.sampleRate != nil, val(s.sampleRate) != "48 kHz" {
            issues.append(.sampleRate(val(s.sampleRate) ?? "?"))
        }

        guard s.spdif.count == 2 else { return issues + [.spdifSource("?")] }
        if s.spdif.contains(where: { on($0.mute) }) { issues.append(.spdifMuted) }
        if s.spdif.contains(where: { on($0.talkback) }) { issues.append(.spdifTalkback) }

        let srcL = val(s.spdif[0].source), srcR = val(s.spdif[1].source)
        guard let pl = s.playback[n], let pr = s.playback[n + 1] else {
            return issues + [.spdifSource(describe(srcL, srcR, s))]
        }
        if srcL == pl, srcR == pr { return issues }  // direct routing

        guard let li = s.mixes.firstIndex(where: { $0.id == srcL }), li + 1 < s.mixes.count,
              s.mixes[li + 1].id == srcR, s.mixes[li + 1].name == s.mixes[li].name
        else { return issues + [.spdifSource(describe(srcL, srcR, s))] }
        let mix = s.mixes[li]
        guard !mix.stereoName.isEmpty else { return issues + [.mixNotStereo(mix.name)] }
        if on(mix.talkback) { issues.append(.mixTalkback(mix.name)) }

        struct Row { let source: String; let stereo: Bool; let mute, solo: Bool; let gain, pan: String? }
        var rows: [Row] = []
        for i in 0..<min(mix.inputs.count, s.slots.count) {
            guard let src = val(s.slots[i].source), !src.isEmpty else { continue }  // nothing patched
            let m = mix.inputs[i]
            rows.append(Row(source: src, stereo: on(s.slots[i].stereo), mute: on(m.mute),
                            solo: on(m.solo), gain: val(m.gain), pan: val(m.pan)))
        }
        let anySolo = rows.contains { $0.solo }
        var pairRows = 0
        for r in rows {
            // Fader at -128 dB is -inf; an unknown gain counts as audible.
            let silentFader = r.gain.flatMap(Double.init).map { $0 <= -128 } ?? false
            guard !r.mute, !anySolo || r.solo, !silentFader else { continue }
            if r.source == pl, r.stereo {
                pairRows += 1
                if r.gain.flatMap(Double.init) != 0 {
                    issues.append(.pairGain(mix: mix.name, gain: r.gain ?? "?"))
                }
                if let p = r.pan, Double(p) != 0 { issues.append(.pairPan(mix: mix.name, pan: p)) }
            } else if r.source == pl || r.source == pr {
                issues.append(.pairMono(mix.name))
            } else {
                issues.append(.mixExtra(mix: mix.name, source: name(r.source, stereo: r.stereo, s)))
            }
        }
        if pairRows == 0 { issues.append(.pairMissing(mix.name)) }
        if pairRows > 1 { issues.append(.pairTwice(mix.name)) }
        return issues
    }

    /// "Analogue 7" + stereo -> "Analogue 7–8".
    static func name(_ id: String, stereo: Bool, _ s: FocusriteSchema) -> String {
        let base = s.names[id] ?? "#\(id)"
        guard stereo, let last = base.split(separator: " ").last, let k = Int(last) else { return base }
        return "\(base.dropLast(last.count))\(k)–\(k + 1)"
    }

    private static func describe(_ l: String?, _ r: String?, _ s: FocusriteSchema) -> String {
        func one(_ id: String?) -> String { id.map { s.names[$0] ?? "#\($0)" } ?? "–" }
        return one(l) == one(r) ? one(l) : "\(one(l)) / \(one(r))"
    }
}

/// Minimal DOM over XMLParser (the server's XML is small and well-formed).
final class XMLNode {
    let tag: String
    let attrs: [String: String]
    fileprivate(set) var children: [XMLNode] = []

    init(tag: String, attrs: [String: String]) {
        self.tag = tag
        self.attrs = attrs
    }

    func child(_ t: String) -> XMLNode? { children.first { $0.tag == t } }
    func all(_ t: String) -> [XMLNode] { children.filter { $0.tag == t } }
    /// Id of the named child control (`<mute id="70"/>` -> "70").
    func id(_ t: String) -> String? { child(t)?.attrs["id"] }

    func walk(_ f: (XMLNode) -> Void) {
        f(self)
        for c in children { c.walk(f) }
    }

    static func parse(_ xml: String) -> XMLNode? {
        let b = Builder()
        let p = XMLParser(data: Data(xml.utf8))
        p.delegate = b
        return p.parse() ? b.root : nil
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XMLNode?
        var stack: [XMLNode] = []

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            let n = XMLNode(tag: name, attrs: attributes)
            if let top = stack.last { top.children.append(n) } else { root = n }
            stack.append(n)
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                    qualifiedName: String?) {
            stack.removeLast()
        }
    }
}
