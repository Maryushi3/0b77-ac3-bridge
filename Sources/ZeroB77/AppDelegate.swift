import AppKit
import Combine
import CoreAudio

/// Menu-bar UI: a real NSMenu — submenus for devices, a status submenu (so the
/// top level never changes width), the standard About panel, ⌘Q Quit.
/// Rebuilt on every open; live bits (icon, status lines) refresh on a timer.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    // Created on the main thread at launch (both are @MainActor).
    private(set) var settings: BridgeSettings!
    private(set) var controller: BridgeController!

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var toggleItem: NSMenuItem?
    private var statusMenu: NSMenu?
    /// Pickers that lock while streaming, and whether they'd be on otherwise.
    private var pickers: [(item: NSMenuItem, usable: Bool)] = []
    private var menuOpen = false
    private var iconUpdates: AnyCancellable?
    private var poll: Timer?
    private var signalSources: [DispatchSourceSignal] = []

    // MARK: - launch

    nonisolated func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            self.applicationDidFinishLaunchingMain()
        }
    }

    private func applicationDidFinishLaunchingMain() {
        settings = BridgeSettings()
        controller = BridgeController()
        controller.restoreSelection(settings: settings)
        controller.onError = { [weak self] msg in self?.alert(msg) }
        controller.confirmSpeakers = { [weak self] ch in self?.askSpeakers(ch) ?? false }
        controller.uiPolish = settings.usePolish
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.toolTip = "0B77"
        menu.delegate = self
        statusItem.menu = menu
        // Fires with the current value right away, so the icon is never blank.
        iconUpdates = controller.$isRunning.removeDuplicates().sink { [weak self] running in
            self?.statusItem.button?.image = MenuIcon.image(streaming: running)
        }
        rebuildMenu()
        // .common: the open menu runs the loop in event-tracking mode.
        let live = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshLive() }
        }
        RunLoop.main.add(live, forMode: .common)
        poll = live
        // launchctl bootout / kill / Ctrl-C: quit normally so willTerminate
        // stops the bridge and gives the system output back.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApplication.shared.terminate(nil) }
            src.resume()
            signalSources.append(src)
        }
    }

    // MARK: - menu build (main thread throughout)

    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            // Fresh device list on every open (hot-plugged devices show up);
            // pickers are locked while busy, so leave it alone then.
            if let c = self.controller, let s = self.settings, !c.isBusy {
                c.refreshDevices()
                c.restoreSelection(settings: s)  // a replugged device comes back
            }
            self.rebuildMenu()
        }
    }

    nonisolated func menuWillOpen(_ menu: NSMenu) {
        MainActor.assumeIsolated { self.menuOpen = true }
    }

    nonisolated func menuDidClose(_ menu: NSMenu) {
        MainActor.assumeIsolated { self.menuOpen = false }
    }

    private func rebuildMenu() {
        guard let settings, let controller else { return }
        menu.removeAllItems()
        controller.uiPolish = settings.usePolish
        pickers = []
        let t = T(pl: settings.usePolish)
        let c = controller

        let toggle = actionItem(title: c.isRunning ? t.stop : t.start, action: #selector(doToggle))
        toggleItem = toggle
        menu.addItem(toggle)

        menu.addItem(.separator())

        addDeviceSubmenu(
            title: t.inputLabel,
            entries: c.inputDevices.map { ($0.id, "\($0.name) (\(t.channelsIn($0.inputChannels)))") },
            selected: c.selectedInputID, missing: (settings.inDeviceUID, settings.inDeviceName),
            action: #selector(pickInput(_:)))
        addDeviceSubmenu(
            title: t.outputLabel,
            entries: c.outputDevices.map { ($0.id, "\($0.name) (\(t.channelsOut($0.outputChannels)))") },
            selected: c.selectedOutputID, missing: (settings.outDeviceUID, settings.outDeviceName),
            action: #selector(pickOutput(_:)))

        let inRange = Array(DeviceRules.bankRange(channels: c.selectedInput?.inputChannels ?? 6))
        addIntSubmenu(title: t.inputChannelsLabel, values: inRange, selected: c.inChannel(settings),
                      usable: c.selectedInput != nil, label: { t.channelSet($0) }, action: #selector(pickInChannel(_:)))

        let range = Array(DeviceRules.pairRange(channels: c.selectedOutput?.outputChannels ?? 20))
        addIntSubmenu(title: t.firstChannelLabel, values: range, selected: c.pair(settings),
                      usable: c.selectedOutput != nil, label: { t.channelPair($0) }, action: #selector(pickChannel(_:)))
        addIntSubmenu(title: t.bitrateLabel, values: [384, 448, 576, 640], selected: settings.bitrate,
                      label: { t.bitrateUnit($0) }, action: #selector(pickBitrate(_:)))
        addIntSubmenu(title: t.bufferLabel, values: Array(1...8), selected: settings.prefill, locks: false,
                      label: { t.bufferRow($0) }, action: #selector(pickBuffer(_:)))

        menu.addItem(.separator())

        let statusParent = NSMenuItem(title: "Status", action: nil, keyEquivalent: "")
        let sm = NSMenu()
        statusMenu = sm
        showStatus(statusLines(t))
        statusParent.submenu = sm
        menu.addItem(statusParent)

        menu.addItem(.separator())

        if controller.updateVersion != nil {
            menu.addItem(actionItem(title: "⬇ \(t.updateAvailable(controller.updateVersion!))",
                                    action: #selector(openDownload)))
        } else {
            menu.addItem(actionItem(title: t.checkUpdates, action: #selector(doCheckUpdates)))
        }
        let lang = NSMenuItem(title: t.languageLabel, action: nil, keyEquivalent: "")
        let lm = NSMenu()
        for (key, name) in [("system", t.languageSystem), ("en", "English"), ("pl", "Polski")] {
            let it = NSMenuItem(title: name, action: #selector(pickLanguage(_:)), keyEquivalent: "")
            it.representedObject = key
            it.state = settings.language == key ? .on : .off
            lm.addItem(it)
        }
        lang.submenu = lm
        menu.addItem(lang)

        menu.addItem(.separator())
        menu.addItem(actionItem(title: t.about, action: #selector(showAboutPanel)))
        menu.addItem(actionItem(title: "\(t.quit) 0B77", action: #selector(NSApplication.terminate(_:)),
                                target: NSApplication.shared))
    }

    private func actionItem(title: String, action: Selector, key: String = "",
                            target: AnyObject? = nil) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = target ?? self
        return it
    }

    private func addDeviceSubmenu(title: String, entries: [(AudioDeviceID, String)],
                                 selected: AudioDeviceID?, missing: (uid: String, name: String),
                                 action: Selector) {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        lockable(parent)
        let sm = NSMenu()
        if selected == nil, !missing.name.isEmpty {
            // The saved device can't be used: say why instead of showing no
            // checkmark. Present but not listed = it lost channels.
            let t = T(pl: settings.usePolish)
            let present = !missing.uid.isEmpty && DeviceManager.device(forUID: missing.uid) != nil
            let it = NSMenuItem(title: present ? t.tooFewChannels(missing.name) : t.notConnected(missing.name),
                                action: nil, keyEquivalent: "")
            it.isEnabled = false
            it.state = .on
            sm.addItem(it)
        }
        for (id, name) in entries {
            let it = NSMenuItem(title: name, action: action, keyEquivalent: "")
            it.target = self
            it.representedObject = NSNumber(value: id)
            it.state = (selected == id) ? .on : .off
            sm.addItem(it)
        }
        parent.submenu = sm
        menu.addItem(parent)
    }

    private func lockable(_ item: NSMenuItem, usable: Bool = true) {
        pickers.append((item, usable))
        item.isEnabled = usable && !controller.isBusy
    }

    private func addIntSubmenu(title: String, values: [Int], selected: Int,
                              usable: Bool = true, locks: Bool = true,
                              label: (Int) -> String, action: Selector) {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if locks { lockable(parent, usable: usable) }
        let sm = NSMenu()
        for v in values {
            let it = NSMenuItem(title: label(v), action: action, keyEquivalent: "")
            it.target = self
            it.representedObject = NSNumber(value: v)
            it.state = (selected == v) ? .on : .off
            sm.addItem(it)
        }
        parent.submenu = sm
        menu.addItem(parent)
    }

    private func statusLines(_ t: T) -> [String] {
        guard let controller else { return [] }
        let c = controller
        let guardLines = settings.map { c.focusriteLines(firstChannel: c.pair($0)) } ?? []
        if c.isRunning {
            var lines = [c.runSummary.isEmpty ? c.statusLine : c.runSummary]
            lines += c.statusLine.components(separatedBy: "\n")
            lines += guardLines
            if let err = c.lastError { lines.append(err) }
            return lines
        }
        var lines = [c.statusLine]
        if let settings { lines += c.preflightWarnings(settings: settings) }
        lines += guardLines
        if let err = c.lastError { lines.append(err) }
        return lines
    }

    /// Live bits of the open menu; a closed one is rebuilt on open anyway.
    private func refreshLive() {
        guard menuOpen, let controller, let settings else { return }
        let t = T(pl: settings.usePolish)
        toggleItem?.title = controller.isRunning ? t.stop : t.start
        for p in pickers { p.item.isEnabled = p.usable && !controller.isBusy }
        showStatus(statusLines(t))
    }

    /// Update the status submenu in place (the number of lines varies).
    private func showStatus(_ lines: [String]) {
        guard let sm = statusMenu else { return }
        while sm.numberOfItems > lines.count { sm.removeItem(at: sm.numberOfItems - 1) }
        for (i, line) in lines.enumerated() {
            if i < sm.numberOfItems {
                if let it = sm.item(at: i), it.title != line { it.title = line }
            } else {
                let it = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                it.isEnabled = false
                sm.addItem(it)
            }
        }
    }

    // MARK: - dialogs

    /// Shown from the run loop, once any open menu is gone: callers sit in
    /// main-queue blocks, which a modal session would keep blocked (mixer
    /// updates, SIGTERM) until it is dismissed.
    private func alert(_ msg: String) {
        menu.cancelTracking()
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated { _ = self?.runAlert(msg, buttons: ["OK"]) }
        }
    }

    /// Index of the pressed button. A menu-bar app isn't active by itself:
    /// without activating, dialogs get no keyboard and windows open behind.
    private func runAlert(_ msg: String, buttons: [String], style: NSAlert.Style = .warning) -> Int {
        let a = NSAlert()
        a.messageText = "0B77"
        a.informativeText = msg
        a.alertStyle = style
        for b in buttons { a.addButton(withTitle: b) }
        NSApplication.shared.activate(ignoringOtherApps: true)
        return a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }

    /// Cancel comes first: Return must not start full-scale noise.
    private func askSpeakers(_ ch: Int) -> Bool {
        let t = T(pl: settings.usePolish)
        return runAlert(t.speakerConfirm(ch), buttons: [t.cancel, t.startOn(ch)]) == 1
    }

    private func showUpdateResult(_ result: BridgeController.UpdateResult) {
        let t = T(pl: settings.usePolish)
        switch result {
        case .upToDate:
            _ = runAlert(t.upToDate(controller.appVersion), buttons: ["OK"], style: .informational)
        case .available(let v):
            if runAlert(t.updateFound(v), buttons: [t.download, t.cancel], style: .informational) == 0 {
                openDownload()
            }
        case .offline:
            _ = runAlert(t.updateOffline, buttons: ["OK"])
        case .failed:
            _ = runAlert(t.updateFailed, buttons: ["OK"])
        }
    }

    // MARK: - actions (main thread: AppKit calls them on the main actor)

    /// Value of a picked item; nil once busy (a submenu can still be open then).
    private func picked(_ sender: NSMenuItem) -> NSNumber? {
        controller?.isBusy == false ? sender.representedObject as? NSNumber : nil
    }

    @objc private func doToggle() {
        guard let controller, let settings else { return }
        controller.toggle(settings: settings)
    }

    @objc private func pickInput(_ sender: NSMenuItem) {
        guard let id = picked(sender)?.uint32Value else { return }
        controller?.selectedInputID = id
        if let d = controller?.inputDevices.first(where: { $0.id == id }) { settings?.saveInput(d) }
    }

    @objc private func pickOutput(_ sender: NSMenuItem) {
        guard let id = picked(sender)?.uint32Value else { return }
        controller?.selectedOutputID = id
        if let d = controller?.outputDevices.first(where: { $0.id == id }) { settings?.saveOutput(d) }
    }

    @objc private func pickChannel(_ sender: NSMenuItem) {
        guard let v = picked(sender)?.intValue else { return }
        settings?.firstChannel = v
    }

    @objc private func pickInChannel(_ sender: NSMenuItem) {
        guard let v = picked(sender)?.intValue else { return }
        settings?.firstInChannel = v
    }

    @objc private func pickBitrate(_ sender: NSMenuItem) {
        guard let v = picked(sender)?.intValue else { return }
        settings?.bitrate = v
    }

    @objc private func pickBuffer(_ sender: NSMenuItem) {
        guard let v = (sender.representedObject as? NSNumber)?.intValue else { return }
        settings?.prefill = v
        controller?.applyPrefill(v)
    }

    @objc private func pickLanguage(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        settings?.language = key
        if let settings { controller?.uiPolish = settings.usePolish }
    }

    @objc private func doCheckUpdates() {
        Task { [weak self] in
            guard let result = await self?.controller?.checkForUpdates() else { return }
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated { self?.showUpdateResult(result) }
            }
        }
    }

    @objc private func openDownload() {
        if let u = controller?.updateURL, let url = URL(string: u) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func showAboutPanel() {
        guard let settings, let controller else { return }
        let t = T(pl: settings.usePolish)
        let credits = NSMutableAttributedString(string: "\(t.madeBy)\n")
        credits.append(NSAttributedString(
            string: t.repoURL,
            attributes: [.link: t.repoURL, .foregroundColor: NSColor.linkColor]))
        credits.append(NSAttributedString(string: "\n\(t.built(controller.buildDate))"))
        NSApplication.shared.activate(ignoringOtherApps: true)
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: "0B77",
            .applicationVersion: controller.appVersion,
            .credits: credits,
        ])
    }
}
