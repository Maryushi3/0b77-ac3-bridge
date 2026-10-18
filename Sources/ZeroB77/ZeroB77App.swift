import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation

/// Menu-bar-only entry: manual NSApplication run, no SwiftUI scene (a Scene
/// would spawn a window on launch — exactly what we don't want).
@main
enum ZeroB77App {
    static func main() {
        // A dead ffmpeg child must surface as a write error, not kill us.
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

// MARK: - controller

@MainActor
final class BridgeController: ObservableObject {
    @Published var isRunning = false
    @Published var statusLine = "Stopped"
    @Published var lastError: String?
    @Published var inputDevices: [AudioDeviceInfo] = []
    @Published var outputDevices: [AudioDeviceInfo] = []
    @Published var selectedInputID: AudioDeviceID?
    @Published var selectedOutputID: AudioDeviceID? {
        didSet { syncFocusriteLink() }
    }
    /// Two-step arm: starting on ch 1-2 (speakers) needs a second press
    /// within `speakerConfirmWindow`; it disarms itself after that.
    @Published var speakerConfirmPending = false
    private static let speakerConfirmWindow: Duration = .seconds(15)
    private var speakerConfirmToken = 0
    /// Frozen at Start for the running summary line.
    @Published var runSummary = ""
    /// Mirrors BridgeSettings.usePolish (synced by the menu); drives all controller strings.
    @Published var uiPolish = false
    /// Newer GitHub release tag (e.g. "0.1.1"); nil when up to date / offline.
    @Published var updateVersion: String?
    @Published var updateURL: String?
    /// Transient result of a manual update check ("Up to Date" / cleared).
    @Published var updateNote: String?
    /// Error sink for modal alerts (no popover to show them in).
    var onError: ((String) -> Void)?

    /// From the bundle (stamped by bundle.sh) — shown in header and About.
    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
    }
    var buildDate: String {
        Bundle.main.object(forInfoDictionaryKey: "ZeroB77BuildDate") as? String ?? "–"
    }

    private var bridge: AudioBridge?
    private var timer: Timer?
    /// Start in flight (awaiting mic permission): further toggles are ignored.
    private var starting = false
    // System output auto-switch, persisted by UID so a crash or kill is
    // undone at the next launch: what to restore, and what we switched to.
    private static let restoreOutputKey = "restoreOutputUID"
    private static let switchedOutputKey = "switchedOutputUID"
    // Watchdog: device set, rates and channel counts captured at Start;
    // HAL listeners (DeviceWatch) trigger checkDevices(), which stops on change.
    private var watch: DeviceWatch?
    private var watchInID: AudioDeviceID?
    private var watchOutID: AudioDeviceID?
    private var watchInRate: Double = 0
    private var watchOutRate: Double = 0
    private var watchInChannels = 0
    private var watchOutChannels = 0
    // Focusrite mixer guard: with a Focusrite interface as output, Start and
    // streaming require FocusriteGuard to pass on live state read from
    // Focusrite Control. Fail closed: no verified state, no stream.
    private var focusriteLink: FocusriteLink?
    private var focusriteSnap = FocusriteLink.Snapshot()
    /// Output + pair being streamed under the guard.
    private var guardedOutput: (dev: AudioDeviceInfo, pair: Int)?

    init() {
        refreshDevices()
        // Leftover from a run that never reached stop() (crash, SIGKILL).
        restoreDefaultOutput()
        // Clean shutdown: stop HAL IOProcs + ffmpeg child before the app exits,
        // otherwise the child keeps running and the device stays claimed.
        // SIGTERM/SIGINT/SIGHUP are routed here too (see AppDelegate).
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        Task { await checkForUpdates() }
    }

    /// One-shot update check against GitHub releases. Silent on failure
    /// (offline, no releases yet) — installs stay manual regardless.
    /// Manual checks report "up to date" instead of staying silent.
    func checkForUpdates(manual: Bool = false) async {
        updateNote = nil
        struct Release: Decodable { var tag_name: String; var html_url: String }
        guard let url = URL(string: "https://api.github.com/repos/Maryushi3/0b77-ac3-bridge/releases/latest"),
              let current = Bundle.main.object(
                  forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        else { return }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            let rel = try JSONDecoder().decode(Release.self, from: data)
            let latest = rel.tag_name.hasPrefix("v")
                ? String(rel.tag_name.dropFirst()) : rel.tag_name
            if Self.newer(latest, than: current) {
                updateVersion = latest
                updateURL = rel.html_url
            } else if manual {
                updateVersion = nil
                updateURL = nil
                updateNote = T(pl: uiPolish).upToDate
            }
        } catch { /* stay silent */ }
    }

    private static func newer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            Array((s.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]).prefix(3))
        }
        return parts(b).lexicographicallyPrecedes(parts(a))
    }

    /// Preflight warnings for the current selection (ffmpeg, sample rates).
    /// Never blocks Start — the 18i20 is shared, so we warn instead of forcing.
    func preflightWarnings() -> [String] {
        let t = T(pl: uiPolish)
        var w: [String] = []
        let needsFFmpeg = AudioBridge.forceSubprocess || !StaticEncoder.isAvailable
        if needsFFmpeg, FFmpegLocator.find() == nil {
            w.append(t.ffmpegMissing)
        }
        if let inID = selectedInputID {
            let r = DeviceManager.nominalSampleRate(inID)
            if r != 0, abs(r - AudioBridge.sampleRate) > 1 {
                w.append(t.inputRate(r))
            }
        }
        if let outID = selectedOutputID {
            let r = DeviceManager.nominalSampleRate(outID)
            if r != 0, abs(r - AudioBridge.sampleRate) > 1 {
                w.append(t.outputRate(r))
            }
        }
        return w
    }

    /// Re-enumerate; a selection whose ID vanished follows its device UID
    /// (replugs hand out new IDs) or clears if the device is gone.
    func refreshDevices() {
        let oldIn = inputDevices.first(where: { $0.id == selectedInputID })?.uid
        let oldOut = outputDevices.first(where: { $0.id == selectedOutputID })?.uid
        let ins = DeviceManager.inputCandidates()
        let outs = DeviceManager.outputCandidates()
        if ins.map(\.uid) != inputDevices.map(\.uid) || outs.map(\.uid) != outputDevices.map(\.uid) {
            NSLog("0B77: devices: %lu in-candidates, %lu out-candidates, running=%d",
                  ins.count, outs.count, isRunning ? 1 : 0)
        }
        inputDevices = ins
        outputDevices = outs
        if let sel = selectedInputID, !ins.contains(where: { $0.id == sel }) {
            selectedInputID = ins.first(where: { $0.uid == oldIn })?.id
        }
        if let sel = selectedOutputID, !outs.contains(where: { $0.id == sel }) {
            selectedOutputID = outs.first(where: { $0.uid == oldOut })?.id
        }
    }

    func restoreSelection(settings: BridgeSettings) {
        if let m = inputDevices.first(where: { $0.name == settings.inDeviceName }) {
            selectedInputID = m.id
        } else if let m = inputDevices.first(where: { $0.name.localizedCaseInsensitiveContains("blackhole") }) {
            selectedInputID = m.id
        } else {
            selectedInputID = inputDevices.first?.id
        }
        if let m = outputDevices.first(where: { $0.name == settings.outDeviceName }) {
            selectedOutputID = m.id
        } else if let m = outputDevices.first(where: { $0.name.localizedCaseInsensitiveContains("scarlett") }) {
            selectedOutputID = m.id
        } else {
            selectedOutputID = outputDevices.first?.id
        }
    }

    func toggle(settings: BridgeSettings) {
        if bridge != nil {
            stop()
            return
        }
        guard !starting else { return }
        starting = true
        Task {
            await startFlow(settings: settings)
            starting = false
        }
    }

    /// Mic permission (needed even for virtual inputs like BlackHole) is async — hence the split.
    private func startFlow(settings: BridgeSettings) async {
        let t = T(pl: uiPolish)
        lastError = nil
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            fail(t.micDenied)
            return
        }
        guard let inID = selectedInputID, let outID = selectedOutputID else {
            fail(t.pickDevices)
            return
        }
        // Safeguard: same device for in+out would loop the encoded blast back into the encoder.
        if inID == outID {
            fail(t.sameDevice)
            return
        }
        guard let inDev = inputDevices.first(where: { $0.id == inID }),
              let outDev = outputDevices.first(where: { $0.id == outID })
        else {
            fail(t.deviceGone)
            return
        }
        if settings.firstChannel + 1 > outDev.outputChannels {
            fail(t.onlyChannels(outDev.outputChannels))
            return
        }
        if settings.firstInChannel + 5 > inDev.inputChannels {
            fail(t.onlyInputChannels(inDev.inputChannels))
            return
        }
        // Safeguard: Focusrite mixer must route only our pair to S/PDIF.
        if var issues = focusriteIssues(output: outDev, pair: settings.firstChannel) {
            // The link may still be connecting or loading state: give it a moment.
            var waited = 0
            while !issues.isEmpty, issues.allSatisfy(\.isTransient), waited < 30 {
                try? await Task.sleep(for: .milliseconds(100))
                waited += 1
                issues = focusriteIssues(output: outDev, pair: settings.firstChannel) ?? []
            }
            if !issues.isEmpty {
                fail(t.focusriteList(t.focusriteBlocked(settings.firstChannel), issues,
                                     pair: settings.firstChannel))
                return
            }
        }
        // Safeguard: 1-2 are the speakers on a shared device (e.g. 18i20) —
        // encoded AC-3 there is full-scale noise. Require a second press.
        if settings.firstChannel <= 2, !speakerConfirmPending {
            speakerConfirmPending = true
            lastError = t.speakerConfirm
            speakerConfirmToken += 1
            let token = speakerConfirmToken
            Task { [weak self] in
                try? await Task.sleep(for: Self.speakerConfirmWindow)
                guard let self, self.speakerConfirmToken == token else { return }
                self.disarmSpeakerConfirm()
            }
            return
        }
        speakerConfirmPending = false
        // Route system audio into the bridge input; restored on stop/quit/failure.
        let previousDefault = DeviceManager.defaultOutputDevice()
        if previousDefault != inID {
            do {
                try DeviceManager.setDefaultOutputDevice(inID)
            } catch {
                fail(t.couldNotStart(error.localizedDescription))
                return
            }
            if let prev = previousDefault, let prevUID = DeviceManager.uid(of: prev) {
                UserDefaults.standard.set(prevUID, forKey: Self.restoreOutputKey)
                UserDefaults.standard.set(inDev.uid, forKey: Self.switchedOutputKey)
            }
        }
        let b = AudioBridge(inDevice: inID, outDevice: outID,
                            firstChannel: settings.firstChannel,
                            firstInChannel: settings.firstInChannel,
                            bitrate: settings.bitrate, prefill: settings.prefill)
        do {
            try b.start()
        } catch {
            restoreDefaultOutput()
            fail(t.couldNotStart(error.localizedDescription))
            return
        }
        bridge = b
        isRunning = true
        runSummary = t.runSummary(inName: inDev.name, inCh: settings.firstInChannel,
                                  outName: outDev.name, ch: settings.firstChannel)
        watchInID = inID
        watchOutID = outID
        watchInRate = DeviceManager.nominalSampleRate(inID)
        watchOutRate = DeviceManager.nominalSampleRate(outID)
        watchInChannels = inDev.inputChannels
        watchOutChannels = outDev.outputChannels
        watch = DeviceWatch(devices: [inID, outID]) { [weak self] in
            MainActor.assumeIsolated { self?.checkDevices() }
        }
        if outDev.isFocusrite {
            guardedOutput = (outDev, settings.firstChannel)
            // Re-check: the mixer may have moved while we were starting.
            focusriteUpdated(focusriteSnap)
        }
        settings.inDeviceName = inDev.name
        settings.outDeviceName = outDev.name
    }

    /// Hard failure: record + surface modally (menus have no error surface).
    private func fail(_ msg: String) {
        lastError = msg
        speakerConfirmPending = false
        onError?(msg)
    }

    func stop() {
        bridge?.stop()
        bridge = nil
        isRunning = false
        statusLine = T(pl: uiPolish).stopped
        runSummary = ""
        speakerConfirmPending = false
        watch?.invalidate()
        watch = nil
        guardedOutput = nil
        watchInID = nil
        watchOutID = nil
        restoreDefaultOutput()
    }

    // MARK: - Focusrite mixer guard

    /// Keep the link to Focusrite Control up while a Focusrite output is selected.
    private func syncFocusriteLink() {
        let wanted = outputDevices.first(where: { $0.id == selectedOutputID })?.isFocusrite ?? false
        if wanted, focusriteLink == nil {
            let link = FocusriteLink { [weak self] snap in
                MainActor.assumeIsolated { self?.focusriteUpdated(snap) }
            }
            focusriteLink = link
            link.start()
        } else if !wanted, guardedOutput == nil, let link = focusriteLink {
            link.stop()
            focusriteLink = nil
            focusriteSnap = FocusriteLink.Snapshot()
        }
    }

    /// nil = not a Focusrite output (guard not applicable); [] = safe.
    func focusriteIssues(output dev: AudioDeviceInfo, pair: Int) -> [FocusriteIssue]? {
        guard dev.isFocusrite else { return nil }
        guard focusriteSnap.connected else { return [.serverUnavailable] }
        guard let d = focusriteSnap.devices.values.first(where: {
            !$0.schema.serial.isEmpty && dev.uid.contains($0.schema.serial)
        }) else { return [.deviceUnknown] }
        guard d.ready else { return [.waiting] }
        return FocusriteGuard.check(d.schema, values: d.values, pair: pair)
    }

    /// Live: any mixer change that breaks the guard stops the stream at once
    /// (losing the link counts too).
    private func focusriteUpdated(_ snap: FocusriteLink.Snapshot) {
        focusriteSnap = snap
        guard let g = guardedOutput, bridge != nil,
              let issues = focusriteIssues(output: g.dev, pair: g.pair), !issues.isEmpty
        else { return }
        let t = T(pl: uiPolish)
        NSLog("0B77: Focusrite guard tripped: %@", "\(issues)" as NSString)
        stop()
        statusLine = t.stoppedFocusrite
        fail(t.focusriteList(t.focusriteStopped(g.pair), issues, pair: g.pair))
    }

    /// Status-menu lines for the guard (empty when not applicable).
    func focusriteLines(firstChannel: Int) -> [String] {
        let t = T(pl: uiPolish)
        let target = guardedOutput
            ?? outputDevices.first(where: { $0.id == selectedOutputID }).map { ($0, firstChannel) }
        guard let (dev, pair) = target, let issues = focusriteIssues(output: dev, pair: pair) else { return [] }
        if issues.isEmpty { return [t.focusriteOK(pair)] }
        return issues.map { t.focusriteLine(t.focusriteIssue($0, pair: pair)) }
    }

    /// Drop a pending ch 1–2 confirm (timeout, or the pair/device changed).
    func disarmSpeakerConfirm() {
        guard speakerConfirmPending else { return }
        speakerConfirmPending = false
        speakerConfirmToken += 1
        if lastError == T(pl: uiPolish).speakerConfirm { lastError = nil }
    }

    /// Give the system output back (best-effort; never fails a stop). Only
    /// undoes our own switch: an output the user picked meanwhile stays.
    private func restoreDefaultOutput() {
        let d = UserDefaults.standard
        guard let saved = d.string(forKey: Self.restoreOutputKey) else { return }
        let switched = d.string(forKey: Self.switchedOutputKey)
        d.removeObject(forKey: Self.restoreOutputKey)
        d.removeObject(forKey: Self.switchedOutputKey)
        if let cur = DeviceManager.defaultOutputDevice(), let switched,
           DeviceManager.uid(of: cur) != switched { return }
        guard let id = DeviceManager.device(forUID: saved) else { return }
        try? DeviceManager.setDefaultOutputDevice(id)
    }

    /// First channels of 6-channel banks (hard 5.1): 1–6, 2–7, … never past
    /// the device's last channel. Tiny devices fall back to pairs.
    static func setRange(channels: Int) -> Range<Int> {
        if channels >= 6 { return 1..<(min(60, channels - 4)) }
        return 1..<(min(64, max(2, channels)))
    }

    /// First channels of stereo pairs (SPDIF out).
    static func pairRange(channels: Int) -> Range<Int> {
        1..<(min(64, max(2, channels)))
    }

    /// Keep both saved channel selections valid for the current devices.
    func clampChannels(settings: BridgeSettings) {
        let outs = outputDevices.first(where: { $0.id == selectedOutputID })?.outputChannels ?? 20
        let prange = Self.pairRange(channels: outs)
        if !prange.contains(settings.firstChannel) {
            settings.firstChannel = prange.lowerBound
        }
        let ins = inputDevices.first(where: { $0.id == selectedInputID })?.inputChannels ?? 6
        let srange = Self.setRange(channels: ins)
        if !srange.contains(settings.firstInChannel) {
            settings.firstInChannel = srange.lowerBound
        }
    }

    func applyPrefill(_ n: Int) {
        bridge?.prefill = n
    }

    /// Watchdog: replug, sample-rate flip or channel-layout change under a
    /// shared device must never keep streaming onto a re-routed layout.
    private func checkDevices() {
        guard bridge != nil, let wIn = watchInID, let wOut = watchOutID else { return }
        let t = T(pl: uiPolish)
        let devs = DeviceManager.allDevices()
        let inDev = devs.first(where: { $0.id == wIn })
        let outDev = devs.first(where: { $0.id == wOut })
        let changed = inDev == nil || outDev == nil
            || DeviceManager.nominalSampleRate(wIn) != watchInRate
            || DeviceManager.nominalSampleRate(wOut) != watchOutRate
            || inDev?.inputChannels != watchInChannels
            || outDev?.outputChannels != watchOutChannels
        guard changed else { return }
        stop()
        statusLine = t.stoppedDeviceChanged
        fail(t.deviceChangedHelp)
        refreshDevices()
    }

    private func tick() {
        guard let b = bridge else { return }
        let t = T(pl: uiPolish)
        if !b.isAlive {
            let msg = b.lastEncoderError.isEmpty ? t.encoderStopped : b.lastEncoderError
            stop()
            statusLine = "\(t.stopped): \(msg)"
            fail(msg)
            return
        }
        let s = b.stats
        let mode = s.playing ? t.streaming : t.buffering
        let peak: String
        if s.inPeak <= 0.0001 {
            peak = t.inputSilent
        } else {
            peak = t.inputPeak(Int((20 * log10(s.inPeak)).rounded()))
        }
        statusLine = t.running(mode, fill: s.fill, max: s.maxBuf, drops: s.drops, underruns: s.underruns, peak: peak)
    }
}
