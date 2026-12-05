import AppKit

// The orchestrator: owns the recording state machine and wires hotkey → audio →
// engine → overlay → paste. Runs on the main thread (hotkey + engine events both
// dispatch here). Replaces WhisperFlowEngine's Python orchestration.
enum RecState { case idle, recording, paused, transcribing }

final class Controller {
    private let config: Config
    private let audio: AudioCapture
    private let overlay = Overlay()
    let hotkey: Hotkey
    let supervisor: EngineSupervisor

    private(set) var state: RecState = .idle
    private var currentId = 0
    private var recordingStart = Date()
    private var flushTimer: Timer?
    private(set) var streamPreview: Bool

    var onMenuState: ((RecState) -> Void)?
    var onReady: ((String, String) -> Void)?          // engine, model
    var onStats: ((Int, Int, Int) -> Void)?           // total, today, chars
    var onFatal: ((String) -> Void)?                  // in-process healing exhausted

    init(config: Config) {
        self.config = config
        self.streamPreview = config.streamPreview
        self.audio = AudioCapture(prerollSeconds: config.prerollSeconds, echoCancel: config.echoCancel)
        self.hotkey = Hotkey(keycode: config.hotkeyKeycode, pauseHoldSeconds: config.pauseHoldSeconds)
        self.supervisor = EngineSupervisor(pythonPath: config.pythonPath,
                                           engineCwd: config.engineCwd,
                                           helloConfig: config.helloConfig)
        wire()
    }

    private func wire() {
        audio.onAmplitude = { [weak self] amp in self?.overlay.updateAmplitude(amp) }
        audio.onFrame = { [weak self] samples in
            guard let self = self else { return }
            // only stream while actively recording (not paused/transcribing)
            self.supervisor.send(Cmd.audio(id: self.currentId, pcmBase64: base64F32(samples)))
        }
        audio.onError = { msg in logmsg("audio error: \(msg)") }
        audio.onFatal = { [weak self] r in self?.onFatal?(r) }
        supervisor.onFatal = { [weak self] r in self?.onFatal?(r) }

        hotkey.isActive = { [weak self] in
            let s = self?.state; return s == .recording || s == .paused
        }
        hotkey.onToggle = { [weak self] in self?.toggle() }
        hotkey.onLongPress = { [weak self] in self?.longPress() }
        hotkey.onKeyForward = { [weak self] kc, ch in self?.supervisor.send(Cmd.key(keycode: kc, char: ch)) }

        supervisor.onEvent = { [weak self] ev in self?.onEngineEvent(ev) }
    }

    func start() {
        audio.start()
        supervisor.start()
    }

    func stop() {
        supervisor.stop()
    }

    // MARK: gestures
    private func toggle() {
        switch state {
        case .idle: startRecording()
        case .recording, .paused: stopRecording()
        case .transcribing: overlay.hide(); setState(.idle)   // clear a stuck overlay
        }
    }

    private func longPress() {
        switch state {
        case .recording: pause()
        case .paused: resume()
        default: break
        }
    }

    // MARK: state transitions
    private func startRecording() {
        audio.ensureAlive()   // dead-tap self-heal: recover mid-recording instead of capturing nothing
        Sound.playStart()
        currentId += 1
        recordingStart = Date()
        overlay.show(state: .recording)
        let preroll = audio.snapshotPreroll()
        audio.isRecording = true
        supervisor.send(Cmd.start(id: currentId))
        if !preroll.isEmpty {
            supervisor.send(Cmd.audio(id: currentId, pcmBase64: base64F32(preroll)))
        }
        setState(.recording)
        startFlushTimer()
        logmsg("rec: start id=\(currentId) preroll=\(preroll.count) samples stream=\(streamPreview)")
    }

    private func stopRecording() {
        stopFlushTimer()
        audio.isRecording = false
        Sound.playStop()
        let dur = Date().timeIntervalSince(recordingStart)
        overlay.setState(.transcribing)
        overlay.updateProgress(0.35)
        setState(.transcribing)
        supervisor.send(Cmd.stop(id: currentId, duration: dur))
        logmsg("rec: stop id=\(currentId) dur=\(String(format: "%.2f", dur))s")
    }

    private func pause() {
        stopFlushTimer()
        audio.isRecording = false
        Sound.playStop()
        overlay.setState(.paused)
        setState(.paused)
    }

    private func resume() {
        Sound.playStart()
        audio.isRecording = true
        overlay.setState(.recording)
        setState(.recording)
        startFlushTimer()
    }

    // Live preview: periodically ask the engine for a partial transcription.
    private func startFlushTimer() {
        stopFlushTimer()
        guard streamPreview else { return }
        let t = Timer(timeInterval: config.streamIntervalMs / 1000.0, repeats: true) { [weak self] _ in
            guard let self = self, self.state == .recording else { return }
            self.supervisor.send(Cmd.flush(id: self.currentId))
        }
        RunLoop.main.add(t, forMode: .common)
        flushTimer = t
    }

    private func stopFlushTimer() { flushTimer?.invalidate(); flushTimer = nil }

    func setStreamPreview(_ on: Bool) {
        streamPreview = on
        if !on { stopFlushTimer() } else if state == .recording { startFlushTimer() }
    }

    private func setState(_ s: RecState) {
        state = s
        onMenuState?(s)
    }

    // MARK: engine events
    private func onEngineEvent(_ ev: EngineEvent) {
        switch ev.type {
        case "ready":
            onReady?(ev.engine ?? "?", ev.model ?? "?")
        case "partial":
            if state == .recording { overlay.showPartial(ev.text ?? "") }
        case "final":
            overlay.updateProgress(1.0)
            overlay.hide()
            if state == .transcribing { setState(.idle) }
            let text = ev.text ?? ""
            if ev.paste && !text.isEmpty {
                Paste.paste(text)
            }
        case "watch":
            hotkey.forwardKeys = ev.on
        case "notify":
            overlay.showNotification(ev.text ?? "", duration: 2.5)
            postUserNotification(ev.text ?? "")
        case "stats":
            onStats?(ev.total, ev.today, ev.chars)
        case "error":
            logmsg("engine error: \(ev.msg ?? "?")")
            if state == .transcribing { overlay.hide(); setState(.idle) }
        default:
            break
        }
    }

    func teach(wrong: String, right: String) { supervisor.send(Cmd.teach(wrong: wrong, right: right)) }
    func requestStats() { supervisor.send(Cmd.statsReq()) }
    func setEngine(_ name: String) { supervisor.send(Cmd.setEngine(name)) }
    func setEchoCancel(_ on: Bool) { audio.setEchoCancel(on) }

    private func postUserNotification(_ text: String) {
        guard !text.isEmpty else { return }
        let n = NSUserNotification()
        n.title = "WhisperFlow"
        n.informativeText = text
        NSUserNotificationCenter.default.deliver(n)
    }
}
