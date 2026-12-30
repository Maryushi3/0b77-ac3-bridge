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
    /// Frozen at Start for the running summary line.
    @Published var runSummary = ""
    /// Mirrors BridgeSettings.usePolish (synced by the menu); drives all controller strings.
    @Published var uiPolish = false {
        didSet {
            if statusLine == T(pl: oldValue).stopped { statusLine = T(pl: uiPolish).stopped }
        }
    }
    /// Newer GitHub release tag (e.g. "0.1.1"); nil when up to date / offline.
    @Published var updateVersion: String?
    @Published var updateURL: String?
    /// Error sink for modal alerts (no popover to show them in).
    var onError: ((String) -> Void)?
    /// Asks before streaming onto a pair that may feed speakers; true = go.
    var confirmSpeakers: ((Int) -> Bool)?

    /// From the bundle (stamped by bundle.sh) — shown in header and About.
    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
    }
    var buildDate: String {
        Bundle.main.object(forInfoDictionaryKey: "ZeroB77BuildDate") as? String ?? "–"
    }

    private var bridge: AudioBridge?
    private var timer: Timer?
    private var updateTimer: Timer?
    private var lastUpdateCheck: Date?
    /// Start in flight (awaiting mic permission): further toggles are ignored.
    private var starting = false
    /// Streaming or about to: device and channel picks are locked.
    var isBusy: Bool { isRunning || starting }
    // System output auto-switch, persisted by UID so a crash or kill is
    // undone at the next launch: what to restore, and what we switched to.
    private static let restoreOutputKey = "restoreOutputUID"
    private static let switchedOutputKey = "switchedOutputUID"
    private var deviceListWatch: DeviceWatch?
    // Watchdog: devices, rates and channel layouts captured at Start;
    // HAL listeners (DeviceWatch) trigger checkDevices(), which stops on change.
    private var watch: DeviceWatch?
    private var watchIn: AudioDeviceInfo?
    private var watchOut: AudioDeviceInfo?
    private var watchInRate: Double = 0
    private var watchOutRate: Double = 0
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
        // An output that was away when we wanted to restore it may come back.
        deviceListWatch = DeviceWatch(devices: []) { [weak self] in
            MainActor.assumeIsolated { self?.retryRestore() }
        }
        // Clean shutdown: stop HAL IOProcs + ffmpeg child before the app exits,
        // otherwise the child keeps running and the device stays claimed.
        // SIGTERM/SIGINT/SIGHUP are routed here too (see AppDelegate).
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
        // .common: keep ticking while the menu is open (event-tracking mode).
        let tick = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(tick, forMode: .common)
        timer = tick
        // Login item, runs for weeks: launch alone would never see a release.
        // Hourly look at the clock, since timers don't count time asleep.
        updateTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if let last = self.lastUpdateCheck, Date().timeIntervalSince(last) < 24 * 3600 { return }
                await self.checkForUpdates()
            }
        }
        Task { await checkForUpdates() }
    }

    enum UpdateResult { case upToDate, available(String), offline, failed }

    /// Asks GitHub for the latest release. The background checks ignore the
    /// result (a newer version shows up in the menu); installs stay manual.
    @discardableResult
    func checkForUpdates() async -> UpdateResult {
        struct Release: Decodable { var tag_name: String; var html_url: String }
        guard let url = URL(string: "https://api.github.com/repos/Maryushi3/0b77-ac3-bridge/releases/latest"),
              let current = Bundle.main.object(
                  forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        else { return .failed }
        guard let (data, response) = try? await URLSession.shared.data(from: url) else { return .offline }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let rel = try? JSONDecoder().decode(Release.self, from: data)
        else { return .failed }
        lastUpdateCheck = Date()
        let latest = rel.tag_name.hasPrefix("v") ? String(rel.tag_name.dropFirst()) : rel.tag_name
        guard Self.newer(latest, than: current) else {
            updateVersion = nil
            updateURL = nil
            return .upToDate
        }
        updateVersion = latest
        updateURL = rel.html_url
        return .available(latest)
    }

    private static func newer(_ a: String, than b: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            Array((s.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]).prefix(3))
        }
        return parts(b).lexicographicallyPrecedes(parts(a))
    }

    /// Preflight warnings for the current selection (routing, ffmpeg, sample
    /// rates). Rates never block Start: the 18i20 is shared, so we warn
    /// instead of forcing.
    func preflightWarnings(settings: BridgeSettings) -> [String] {
        let t = T(pl: uiPolish)
        var w: [String] = []
        if let i = selectedInput, let o = selectedOutput,
           let p = DeviceRules.routeProblem(input: i, bank: inChannel(settings), output: o, pair: pair(settings)) {
            w.append(t.routeProblem(p))
        }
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

    var selectedInput: AudioDeviceInfo? { inputDevices.first { $0.id == selectedInputID } }
    var selectedOutput: AudioDeviceInfo? { outputDevices.first { $0.id == selectedOutputID } }

    /// First output channel in effect: the saved one if the device has it.
    func pair(_ s: BridgeSettings) -> Int {
        guard let o = selectedOutput else { return s.firstChannel }
        return DeviceRules.effective(s.firstChannel, in: DeviceRules.pairRange(channels: o.outputChannels))
    }

    /// First input channel in effect: the saved one if the device has it.
    func inChannel(_ s: BridgeSettings) -> Int {
        guard let i = selectedInput else { return s.firstInChannel }
        return DeviceRules.effective(s.firstInChannel, in: DeviceRules.bankRange(channels: i.inputChannels))
    }

    /// Re-enumerate. Selections follow the device UID: a replug hands out a
    /// new ID, and an ID can come back on another device. Gone = cleared.
    func refreshDevices() {
        let oldIn = selectedInput?.uid
        let oldOut = selectedOutput?.uid
        let ins = DeviceManager.inputCandidates()
        let outs = DeviceManager.outputCandidates()
        if ins.map(\.uid) != inputDevices.map(\.uid) || outs.map(\.uid) != outputDevices.map(\.uid) {
            NSLog("0B77: devices: %lu in-candidates, %lu out-candidates, running=%d",
                  ins.count, outs.count, isRunning ? 1 : 0)
        }
        inputDevices = ins
        outputDevices = outs
        let inID = ins.first(where: { $0.uid == oldIn })?.id
        let outID = outs.first(where: { $0.uid == oldOut })?.id
        if selectedInputID != inID { selectedInputID = inID }
        if selectedOutputID != outID { selectedOutputID = outID }
        // An aggregate can gain or lose the interface under the same ID.
        syncFocusriteLink()
    }

    /// Fill an empty selection with the saved device. While that one is away
    /// the selection stays empty: guessing another device would put the
    /// stream somewhere unexpected.
    func restoreSelection(settings: BridgeSettings) {
        if selectedInputID == nil {
            selectedInputID = DeviceRules.resolve(uid: settings.inDeviceUID, name: settings.inDeviceName,
                                                  hint: "blackhole", in: inputDevices)
        }
        if selectedOutputID == nil {
            selectedOutputID = DeviceRules.resolve(uid: settings.outDeviceUID, name: settings.outDeviceName,
                                                   hint: "scarlett", in: outputDevices)
        }
    }

    /// What a Start was asked for. Devices by UID: they are looked up again
    /// after every wait, and the checks must cover exactly what gets streamed.
    private struct StartRequest {
        let inUID, outUID: String
        let pair, inChannel: Int
        /// The user confirmed that `pair` may feed speakers.
        let speakersOK: Bool
    }

    func toggle(settings: BridgeSettings) {
        if bridge != nil {
            stop()
            return
        }
        guard !starting else { return }
        guard let input = selectedInput, let output = selectedOutput else {
            fail(T(pl: uiPolish).pickDevices)
            return
        }
        settings.saveInput(input)
        settings.saveOutput(output)
        starting = true
        // Safeguard: 1-2 are the speakers on a shared device (e.g. 18i20) —
        // encoded AC-3 there is full-scale noise.
        let pair = pair(settings)
        let speakers = DeviceRules.mayFeedSpeakers(output, pair: pair)
        if speakers, confirmSpeakers?(pair) != true {
            starting = false
            return
        }
        let req = StartRequest(inUID: input.uid, outUID: output.uid, pair: pair,
                               inChannel: inChannel(settings), speakersOK: speakers)
        Task {
            await startFlow(req, settings: settings)
            starting = false
        }
    }

    /// The requested devices as they are right now, or why they can't be used.
    private func currentRoute(_ req: StartRequest) -> (devices: (AudioDeviceInfo, AudioDeviceInfo)?, error: String) {
        let t = T(pl: uiPolish)
        refreshDevices()
        guard let inDev = inputDevices.first(where: { $0.uid == req.inUID }),
              let outDev = outputDevices.first(where: { $0.uid == req.outUID })
        else { return (nil, t.deviceGone) }
        if req.pair + 1 > outDev.outputChannels { return (nil, t.onlyChannels(outDev.outputChannels)) }
        if req.inChannel + 5 > inDev.inputChannels { return (nil, t.onlyInputChannels(inDev.inputChannels)) }
        if let p = DeviceRules.routeProblem(input: inDev, bank: req.inChannel, output: outDev, pair: req.pair) {
            return (nil, t.routeProblem(p))
        }
        // The layout changed behind the dialog: nobody agreed to this.
        if !req.speakersOK, DeviceRules.mayFeedSpeakers(outDev, pair: req.pair) { return (nil, t.layoutChanged) }
        return ((inDev, outDev), "")
    }

    /// Mic permission (needed even for virtual inputs like BlackHole) is async — hence the split.
    private func startFlow(_ req: StartRequest, settings: BridgeSettings) async {
        let t = T(pl: uiPolish)
        lastError = nil
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            fail(t.micDenied)
            return
        }
        // Every check runs on fresh state, again after each wait; from the end
        // of this loop to the running stream nothing suspends.
        let inDev, outDev: AudioDeviceInfo
        var waited = 0
        while true {
            let route = currentRoute(req)
            guard let devices = route.devices else {
                fail(route.error)
                return
            }
            // Safeguard: Focusrite mixer must route only our pair to S/PDIF.
            guard let check = focusriteCheck(output: devices.1, pair: req.pair), !check.issues.isEmpty else {
                (inDev, outDev) = devices
                break
            }
            // The link may still be connecting or loading state: give it a moment.
            guard check.issues.allSatisfy(\.isTransient), waited < 30 else {
                fail(t.focusriteList(t.focusriteBlocked(check.playback), check.issues, pair: check.playback))
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        let (inID, outID, pair) = (inDev.id, outDev.id, req.pair)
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
                let d = UserDefaults.standard
                // On the fallback, still waiting for the real one: keep that.
                let waiting = d.string(forKey: Self.restoreOutputKey) != nil
                    && d.string(forKey: Self.switchedOutputKey) == prevUID
                if !waiting { d.set(prevUID, forKey: Self.restoreOutputKey) }
                d.set(inDev.uid, forKey: Self.switchedOutputKey)
            }
        }
        let b = AudioBridge(inDevice: inID, outDevice: outID,
                            firstChannel: pair,
                            firstInChannel: req.inChannel,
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
        runSummary = t.runSummary(inName: inDev.name, inCh: req.inChannel,
                                  outName: outDev.name, ch: pair)
        watchIn = inDev
        watchOut = outDev
        watchInRate = DeviceManager.nominalSampleRate(inID)
        watchOutRate = DeviceManager.nominalSampleRate(outID)
        watch = DeviceWatch(devices: [inID, outID]) { [weak self] in
            MainActor.assumeIsolated { self?.checkDevices() }
        }
        if outDev.isFocusrite {
            guardedOutput = (outDev, pair)
            // Re-check: the mixer may have moved while we were starting.
            focusriteUpdated(focusriteSnap)
        }
        checkDevices()  // changes from before the listeners were in place
    }

    /// Hard failure: record + surface modally (menus have no error surface).
    private func fail(_ msg: String) {
        lastError = msg
        onError?(msg)
    }

    func stop() {
        bridge?.stop()
        bridge = nil
        isRunning = false
        statusLine = T(pl: uiPolish).stopped
        runSummary = ""
        watch?.invalidate()
        watch = nil
        guardedOutput = nil
        watchIn = nil
        watchOut = nil
        restoreDefaultOutput()
    }

    // MARK: - Focusrite mixer guard

    /// Keep the link to Focusrite Control up while a Focusrite output is selected.
    private func syncFocusriteLink() {
        let wanted = selectedOutput?.isFocusrite ?? false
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

    /// nil = no Focusrite interface behind this pair (guard not applicable);
    /// no issues = safe. `playback` is the pair's number on the interface
    /// itself, which differs from `pair` inside an aggregate device. Pairs
    /// across two members never get here (DeviceRules.routeProblem).
    func focusriteCheck(output dev: AudioDeviceInfo, pair: Int) -> (playback: Int, issues: [FocusriteIssue])? {
        let parts = dev.outputParts.filter { $0.isFocusrite && $0.contains(pair, width: 2) }
        guard let first = parts.first else { return nil }
        // Several only in a multi-output device: report the first bad one.
        for p in parts {
            let issues = focusriteIssues(p, playback: p.local(pair))
            if !issues.isEmpty { return (p.local(pair), issues) }
        }
        return (first.local(pair), [])
    }

    private func focusriteIssues(_ part: ChannelPart, playback: Int) -> [FocusriteIssue] {
        guard focusriteSnap.connected else { return [.serverUnavailable] }
        guard let d = focusriteSnap.devices.values.first(where: {
            !$0.schema.serial.isEmpty && part.uid.contains($0.schema.serial)
        }) else { return [.deviceUnknown] }
        guard d.ready else { return [.waiting] }
        return FocusriteGuard.check(d.schema, values: d.values, pair: playback)
    }

    /// Live: any mixer change that breaks the guard stops the stream at once
    /// (losing the link counts too).
    private func focusriteUpdated(_ snap: FocusriteLink.Snapshot) {
        focusriteSnap = snap
        guard let g = guardedOutput, bridge != nil,
              let (playback, issues) = focusriteCheck(output: g.dev, pair: g.pair), !issues.isEmpty
        else { return }
        let t = T(pl: uiPolish)
        NSLog("0B77: Focusrite guard tripped: %@", "\(issues)" as NSString)
        stop()
        statusLine = t.stoppedFocusrite
        fail(t.focusriteList(t.focusriteStopped(playback), issues, pair: playback))
    }

    /// Status-menu lines for the guard (empty when not applicable).
    func focusriteLines(firstChannel: Int) -> [String] {
        let t = T(pl: uiPolish)
        let target = guardedOutput
            ?? selectedOutput.map { ($0, firstChannel) }
        guard let (dev, pair) = target,
              let (playback, issues) = focusriteCheck(output: dev, pair: pair) else { return [] }
        if issues.isEmpty { return [t.focusriteOK(playback)] }
        return issues.map { t.focusriteLine(t.focusriteIssue($0, pair: playback)) }
    }

    /// Give the system output back (best-effort; never fails a stop). Only
    /// undoes our own switch: an output the user picked meanwhile stays. If the
    /// previous output is gone, a real one beats staying on the silent input;
    /// the previous one is kept in mind for when it returns (retryRestore).
    private func restoreDefaultOutput() {
        let d = UserDefaults.standard
        func forget() {
            d.removeObject(forKey: Self.restoreOutputKey)
            d.removeObject(forKey: Self.switchedOutputKey)
        }
        guard let saved = d.string(forKey: Self.restoreOutputKey),
              let switched = d.string(forKey: Self.switchedOutputKey) else { return forget() }
        let current = DeviceManager.defaultOutputDevice()
        if let current, DeviceManager.uid(of: current) != switched { return forget() }
        if let id = DeviceManager.usableOutput(uid: saved),
           (try? DeviceManager.setDefaultOutputDevice(id)) != nil { return forget() }
        if let current, DeviceManager.isRealOutput(current) { return }  // already on the fallback
        if let id = DeviceManager.fallbackOutput(), let uid = DeviceManager.uid(of: id),
           (try? DeviceManager.setDefaultOutputDevice(id)) != nil {
            d.set(uid, forKey: Self.switchedOutputKey)
        }
    }

    /// The device list changed: maybe the output we still owe the user is back.
    private func retryRestore() {
        func pending() -> Bool {
            !isBusy && UserDefaults.standard.string(forKey: Self.restoreOutputKey) != nil
        }
        guard pending() else { return }
        restoreDefaultOutput()
        guard pending() else { return }
        // A device can be listed before its channels are up: one more look.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if pending() { self?.restoreDefaultOutput() }
        }
    }

    func applyPrefill(_ n: Int) {
        bridge?.prefill = n
    }

    /// Watchdog: replug, sample-rate flip or channel-layout change under a
    /// shared device must never keep streaming onto a re-routed layout.
    private func checkDevices() {
        guard bridge != nil, let oldIn = watchIn, let oldOut = watchOut else { return }
        let t = T(pl: uiPolish)
        let devs = DeviceManager.allDevices()
        let inDev = devs.first(where: { $0.id == oldIn.id })
        let outDev = devs.first(where: { $0.id == oldOut.id })
        let changed = inDev.map { !DeviceRules.sameLayout(oldIn, $0) } ?? true
            || outDev.map { !DeviceRules.sameLayout(oldOut, $0) } ?? true
            || DeviceManager.nominalSampleRate(oldIn.id) != watchInRate
            || DeviceManager.nominalSampleRate(oldOut.id) != watchOutRate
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
