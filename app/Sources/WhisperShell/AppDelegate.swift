import AppKit

// Faceless menubar app (LSUIElement). Owns the status item, the menu, and the
// permission preflight badge. No windows for healing/errors — a menubar badge only.
// User-invoked panels (Teach Correction) are allowed since the user asked for them.
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var controller: Controller!
    private var config = Config.load()
    private var degraded = false
    private var recState: RecState = .idle
    private var engineName = "…"
    private var modelName = "…"
    private var stats = (total: 0, today: 0, chars: 0)

    private let icons: [RecState: String] = [
        .idle: "🎤", .recording: "🔴", .paused: "⏸", .transcribing: "⏳",
    ]

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // One way in: the launchd agent. A click in Finder / Spotlight / Launchpad starts
        // (or wakes) that agent and this copy steps aside, so the instance that is running
        // is always the one launchd restarts when it dies.
        if !Launchd.isManaged && Launchd.handOff() {
            logmsg("shell: opened by hand, handed off to the launchd agent")
            exit(0)
        }
        enforceSingleInstance()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = icons[.idle]!
        buildMenu()

        controller = Controller(config: config)
        controller.onMenuState = { [weak self] s in self?.updateState(s) }
        controller.onReady = { [weak self] eng, model in
            self?.engineName = eng; self?.modelName = model
            self?.degraded = false; self?.refreshIcon()
            logmsg("shell: engine ready \(eng)/\(model)")
        }
        controller.onStats = { [weak self] t, d, c in self?.stats = (t, d, c) }
        controller.supervisor.onHealthy = { [weak self] ok in
            self?.degraded = !ok; self?.refreshIcon()
        }
        controller.onFatal = { [weak self] reason in self?.relaunch(reason: reason) }
        killOrphanEngines()

        preflightPermissions()
        controller.start()

        // Start the hotkey tap; if TCC not yet granted it fails → badge + menu prompt.
        if !controller.hotkey.start() {
            degraded = true; refreshIcon()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller?.stop()
    }

    private func enforceSingleInstance() {
        let me = NSRunningApplication.current
        func others() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier:
                Bundle.main.bundleIdentifier ?? "com.whisperflow.shell")
                .filter { $0.processIdentifier != me.processIdentifier && !$0.isTerminated }
        }
        // A copy that just handed off to us is still on its way out. Give it a moment.
        var waited = 0.0
        while !others().isEmpty && waited < 3.0 { Thread.sleep(forTimeInterval: 0.2); waited += 0.2 }
        let left = others()
        guard !left.isEmpty else { return }
        if Launchd.isManaged {
            // The launchd-owned instance always wins: a stray hand-started copy is the one
            // nothing would restart.
            logmsg("shell: replacing \(left.count) unmanaged instance(s)")
            left.forEach { $0.forceTerminate() }
            Thread.sleep(forTimeInterval: 0.5)
        } else {
            logmsg("shell: another instance running — exiting")
            exit(0)
        }
    }

    // MARK: permissions
    private func preflightPermissions() {
        let s = Permissions.check()
        logmsg("perms: mic=\(s.mic) ax=\(s.accessibility) im=\(s.inputMonitoring)")
        if !s.mic { Permissions.requestMic { _ in } }
        if !s.inputMonitoring { Permissions.requestInputMonitoring() }
        if !s.accessibility { Permissions.requestAccessibilityPrompt() }
        if !s.allGranted { degraded = true; refreshIcon() }
    }

    // MARK: icon / state
    private func updateState(_ s: RecState) { recState = s; refreshIcon() }
    private func refreshIcon() {
        DispatchQueue.main.async {
            let base = self.icons[self.recState] ?? "🎤"
            self.statusItem.button?.title = self.degraded ? "⚠️" + base : base
        }
    }

    // MARK: menu
    private func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        controller?.requestStats()
        menu.removeAllItems()

        let header = NSMenuItem(title: "WhisperFlow — \(stateLabel(recState))", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        // One button for "it's not working": full process relaunch via launchd.
        let fix = item("🔧 Fix It  (restart WhisperFlow)", #selector(fixIt))
        menu.addItem(fix)
        menu.addItem(.separator())

        let s = Permissions.check()
        if !s.allGranted {
            let warn = NSMenuItem(title: "⚠️ Permissions needed", action: nil, keyEquivalent: "")
            warn.isEnabled = false
            menu.addItem(warn)
            if !s.mic { menu.addItem(item("  Grant Microphone…", #selector(openMic))) }
            if !s.accessibility { menu.addItem(item("  Grant Accessibility…", #selector(openAX))) }
            if !s.inputMonitoring { menu.addItem(item("  Grant Input Monitoring…", #selector(openIM))) }
            menu.addItem(.separator())
        }

        menu.addItem(item("Teach Correction…", #selector(teach)))
        menu.addItem(item("Show Dictionary", #selector(showDictionary)))
        let live = item("Live Preview (words as you speak)", #selector(toggleLive))
        live.state = controller.streamPreview ? .on : .off
        menu.addItem(live)
        let hist = NSMenuItem(title: "History: \(stats.total) total · \(stats.today) today", action: nil, keyEquivalent: "")
        hist.isEnabled = false
        menu.addItem(hist)
        menu.addItem(.separator())

        let health = NSMenuItem(title: "Engine: \(engineName)/\(modelName)\(degraded ? " ⚠️" : " ✓")", action: nil, keyEquivalent: "")
        health.isEnabled = false
        menu.addItem(health)
        menu.addItem(item("Restart Engine", #selector(restartEngine)))

        let echo = item("Echo Cancellation (dims other audio)", #selector(toggleEcho))
        echo.state = config.echoCancel ? .on : .off
        menu.addItem(echo)

        let engineMenu = NSMenu()
        for name in ["pywhispercpp", "mlx"] {
            let mi = item("  \(name)", #selector(swapEngine(_:)))
            mi.representedObject = name
            if name == config.engine { mi.state = .on }
            engineMenu.addItem(mi)
        }
        let engineItem = NSMenuItem(title: "ASR Engine", action: nil, keyEquivalent: "")
        engineItem.submenu = engineMenu
        menu.addItem(engineItem)

        menu.addItem(.separator())
        menu.addItem(item("Quit WhisperFlow", #selector(quit)))
    }

    private func stateLabel(_ s: RecState) -> String {
        switch s { case .idle: return "idle"; case .recording: return "recording";
                   case .paused: return "paused"; case .transcribing: return "transcribing" }
    }

    private func item(_ title: String, _ sel: Selector) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        mi.target = self
        return mi
    }

    // MARK: actions
    @objc private func openMic() { Permissions.openMicPane() }
    @objc private func openAX() { Permissions.openAccessibilityPane() }
    @objc private func openIM() { Permissions.openInputMonitoringPane() }
    @objc private func restartEngine() { controller.supervisor.restartNow() }
    @objc private func toggleLive() { controller.setStreamPreview(!controller.streamPreview) }
    @objc private func toggleEcho() {
        config.echoCancel.toggle()
        config.save()
        controller.setEchoCancel(config.echoCancel)
    }
    @objc private func swapEngine(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        config.engine = name
        controller.setEngine(name)
    }
    @objc private func showDictionary() {
        NSWorkspace.shared.activateFileViewerSelecting([Paths.stateDir.appendingPathComponent("dictionary.json")])
    }
    /// Quit = off until the next login or the next time the app is opened. Unloading the
    /// agent is what stops launchd bringing it straight back (KeepAlive is unconditional).
    @objc private func quit() {
        logmsg("shell: quit from menu")
        controller?.stop()
        if Launchd.isManaged && Launchd.unload() { return }   // bootout sends us SIGTERM
        NSApp.terminate(nil)
    }
    @objc private func fixIt() { relaunch(reason: "menu Fix It") }

    // MARK: self-relaunch (healer layer 2)
    // In-process healing (fresh AVAudioEngine, engine child restarts) is layer 1. When it
    // is exhausted we exit non-zero; launchd KeepAlive (SuccessfulExit=false) starts a
    // brand-new process ~1s later. No extra daemon, no extra CPU — launchd already runs.
    private var relaunching = false
    private func relaunch(reason: String) {
        DispatchQueue.main.async {
            guard !self.relaunching else { return }
            self.relaunching = true
            logmsg("shell: RELAUNCH — \(reason)")
            self.statusItem.button?.title = "🔧"
            self.controller?.stop()          // shutdown + kill the engine child first
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { exit(1) }
        }
    }

    /// Any `whisperflow.engine` python alive at our launch is an orphan (single-instance
    /// guard already ran) — kill it so a relaunch never leaks a 1 GB model process.
    private func killOrphanEngines() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-f", "python -m whisperflow.engine"]
        try? p.run(); p.waitUntilExit()
        if p.terminationStatus == 0 { logmsg("shell: killed orphan engine process(es)") }
    }

    @objc private func teach() {
        let alert = NSAlert()
        alert.messageText = "Teach a Correction"
        alert.informativeText = "Whisper hears “wrong”, you meant “right”."
        alert.addButton(withTitle: "Learn")
        alert.addButton(withTitle: "Cancel")
        let wrong = NSTextField(frame: NSRect(x: 0, y: 30, width: 240, height: 24))
        wrong.placeholderString = "heard (e.g. cube or netties)"
        let right = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        right.placeholderString = "meant (e.g. Kubernetes)"
        let stack = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        stack.addSubview(wrong); stack.addSubview(right)
        alert.accessoryView = stack
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            let w = wrong.stringValue.trimmingCharacters(in: .whitespaces)
            let r = right.stringValue.trimmingCharacters(in: .whitespaces)
            if !w.isEmpty && !r.isEmpty { controller.teach(wrong: w, right: r) }
        }
    }
}

// MARK: - launchd hand-off

/// The app has exactly one supervised way to run: the per-user LaunchAgent
/// `com.whisperflow.shell` (RunAtLoad + KeepAlive). Everything else routes into it.
enum Launchd {
    static let label = "com.whisperflow.shell"
    static var domain: String { "gui/\(getuid())" }
    static var plist: String { NSHomeDirectory() + "/Library/LaunchAgents/\(label).plist" }

    /// launchd sets XPC_SERVICE_NAME to the job label for the process it starts.
    static var isManaged: Bool {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label
    }

    /// Start the agent (loading it first if needed). False = no agent installed or launchd
    /// refused, in which case the caller just runs standalone rather than leaving no app.
    static func handOff() -> Bool {
        if ProcessInfo.processInfo.environment["WHISPERSHELL_NO_HANDOFF"] != nil { return false }
        guard FileManager.default.fileExists(atPath: plist) else { return false }
        if run(["print", "\(domain)/\(label)"]) != 0 {
            _ = run(["enable", "\(domain)/\(label)"])
            return run(["bootstrap", domain, plist]) == 0     // RunAtLoad starts it
        }
        return run(["kickstart", "\(domain)/\(label)"]) == 0  // no-op when already running
    }

    static func unload() -> Bool { run(["bootout", "\(domain)/\(label)"]) == 0 }

    @discardableResult
    private static func run(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
