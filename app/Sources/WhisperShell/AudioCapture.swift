import AVFoundation
import AppKit
import CoreAudio
import IOKit

// Mic capture lives in the shell: AVAudioEngine input tap →
// AVAudioConverter → 16k mono float32. Proper resampling kills the aliasing/44.1k
// decimation bug. Always-on ring buffer keeps a 0.75s pre-roll so a tap
// grabs audio from *before* the keypress — no first-word cutoff (best idea in the old code).
final class AudioCapture {
    private var engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                          sampleRate: 16000, channels: 1, interleaved: false)!
    private let ringLock = NSLock()
    private var ring: [Float] = []
    private let ringMax: Int
    private var running = false
    /// Apple voice processing (acoustic echo cancellation + noise suppression).
    private var echoCancel: Bool
    /// Mono view of the tap format — what the converter is actually pinned to.
    private var monoTapFormat: AVAudioFormat?
    private var formatRestartPending = false

    // Watchdog: CoreAudio can wedge the input tap with NO configuration-change
    // notification (observed 2026-07-09/10 — hotkeys fire, preroll=0, zero samples
    // forever). The tap is always-on (ring fills even when idle), so "no buffer in
    // N seconds" reliably means dead, not quiet.
    private var lastBufferAt = Date()
    private var watchdogTimer: Timer?
    private var deadRestarts = 0
    private var nextRestartAllowed = Date.distantPast
    private let staleAfter: TimeInterval = 3.0
    private var lastRestartAt = Date.distantPast
    private let flapWindow: TimeInterval = 30.0

    var isRecording = false
    var onFrame: (([Float]) -> Void)?
    var onAmplitude: ((Double) -> Void)?
    var onError: ((String) -> Void)?
    /// Last resort: we could not bring the mic back in-process. The app relaunches
    /// itself (launchd KeepAlive) — a fresh process gets a fresh CoreAudio session.
    var onFatal: ((String) -> Void)?
    private var deadSince: Date?
    private let fatalAfter: TimeInterval = 120

    // Sleep / lid-closed awareness (2026-11-14). Closing the lid cuts the built-in mic at
    // the hardware level and sleep stops every buffer, so the watchdog read "dead mic",
    // burned its 8 restarts and the app exited every night. A dark mic while the Mac is
    // asleep or shut is normal: wait quietly, then start clean on wake.
    private var suspended = false
    private var lastTickAt = Date()
    private var lidIdleLogged = false
    private var lastLidRetryAt = Date.distantPast
    /// A fresh process that still has no mic will not be fixed by another fresh process.
    /// One relaunch per window, then slow in-process retries.
    private let relaunchWindow: TimeInterval = 15 * 60
    private var relaunchMarker: URL { Paths.stateDir.appendingPathComponent("last_fatal_relaunch") }

    init(prerollSeconds: Double = 0.75, echoCancel: Bool = true) {
        ringMax = Int(16000.0 * prerollSeconds)
        self.echoCancel = echoCancel
        NotificationCenter.default.addObserver(
            self, selector: #selector(configChanged),
            name: .AVAudioEngineConfigurationChange, object: engine)
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        startWatchdog()
    }

    @objc private func willSleep() {
        logmsg("audio: system going to sleep, watchdog paused")
        suspended = true
    }

    @objc private func didWake() { resumeAfterSleep(why: "system woke") }

    /// Forget everything the watchdog counted while the Mac was asleep and open the mic
    /// on a fresh engine (the old one is bound to a pre-sleep CoreAudio session).
    private func resumeAfterSleep(why: String) {
        logmsg("audio: \(why), fresh mic start")
        suspended = false
        deadRestarts = 0
        startFailures = 0
        deadSince = nil
        nextRestartAllowed = .distantPast
        lidIdleLogged = false
        stampBuffer()
        if isRecording { return }   // never pull the mic out from under a live dictation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.rebuildEngine() }
    }

    /// MacBook lid shut (IOPMrootDomain AppleClamshellState). False on desktops.
    static func lidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let v = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString,
                                                kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (v as? Bool) ?? false
    }

    /// Ask for a whole-process relaunch, at most once per `relaunchWindow`. Returns false
    /// when one was already spent, so the caller keeps retrying in-process instead.
    private func escalate(_ reason: String) -> Bool {
        let fm = FileManager.default
        if let at = (try? fm.attributesOfItem(atPath: relaunchMarker.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(at) < relaunchWindow {
            return false
        }
        fm.createFile(atPath: relaunchMarker.path, contents: Data())
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: relaunchMarker.path)
        onFatal?(reason)
        return true
    }

    func start() {
        guard !running else { return }
        // 2026-09-14: the system default input can be left on an unplugged device (EarPods).
        // No rebuild of OUR engine fixes that. Repoint the default at a live mic, then use a
        // fresh engine so its inputNode binds to the new device.
        if let healed = InputDevices.healDefaultInput() {
            logmsg("audio: default input '\(healed.from)' is gone, switched system input to \(InputDevices.label(healed.to))")
            replaceEngine()
        }
        do {
            try installTapAndStart()
            running = true
            startFailures = 0
            deadSince = nil
            stampBuffer()   // grace period so the watchdog doesn't fire before first buffer
            logmsg("audio: engine started (input: \(InputDevices.label(InputDevices.defaultInput())))")
        } catch {
            // 2026-09-12: "no input format" during a CoreAudio device transition left the
            // shell dead for 9h — running=false meant the watchdog never retried, and
            // ensureAlive() re-called start() on the SAME wedged AVAudioEngine (its inputNode
            // keeps reporting sampleRate 0). Recovery = fresh engine + retry with backoff.
            startFailures += 1
            if deadSince == nil { deadSince = Date() }
            if startFailures == 1 { onError?("audio start failed: \(error.localizedDescription)") }
            if let d = deadSince, Date().timeIntervalSince(d) > fatalAfter, !suspended, !Self.lidClosed(),
               escalate("mic tap dead \(Int(Date().timeIntervalSince(d)))s despite \(startFailures) rebuilds") {
                return
            }
            logmsg("audio: start failed (\(startFailures)) \(error)")
            scheduleRetry(afterFailure: true)
        }
    }

    // MARK: start-failure retry (fresh engine every time)
    private var startFailures = 0
    private var retryPending = false

    /// Schedule a rebuild+start. Single-flight: overlapping callers (watchdog tick,
    /// hotkey ensureAlive, start-failure) collapse into one pending timer.
    private func scheduleRetry(afterFailure: Bool) {
        guard !retryPending else { return }
        retryPending = true
        let delay = afterFailure ? min(30.0, pow(2.0, Double(min(startFailures, 5)))) : 0.25
        logmsg(String(format: "audio: retry with fresh engine in %.1fs", delay))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else { return }
            self.retryPending = false
            guard !self.running else { return }
            self.rebuildEngine()
        }
    }

    private func installTapAndStart() throws {
        let input = engine.inputNode
        // 2026-09-19: the built-in mic hears whatever the built-in speakers play, so music
        // landed in the transcript. Control Center's "Voice Isolation" never reaches a raw
        // input tap — only the voice-processing IO unit does, and it carries the AEC.
        if input.isVoiceProcessingEnabled != echoCancel {
            do { try input.setVoiceProcessingEnabled(echoCancel) }
            catch { logmsg("audio: voice processing → \(echoCancel) failed, staying raw: \(error)") }
        }
        // Voice processing ducks every other app's audio while it runs. .min is the least
        // it will duck (still ~68x down, hence the off-by-default) — never leave it .default.
        if echoCancel, #available(macOS 14.0, *) {
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false,
                                                                     duckingLevel: .min)
        }
        let inFormat = input.inputFormat(forBus: 0)
        guard inFormat.sampleRate > 0 else { throw NSError(domain: "wf", code: 1, userInfo: [NSLocalizedDescriptionKey: "no input format"]) }
        // With voice processing on, the node hands back the processed mono mic replicated
        // across a 9-channel discrete layout, and AVAudioConverter downmixes that to pure
        // SILENCE (measured: 9ch→mono rms 0.000000 vs channel 0 rms 0.0021). Take channel 0.
        guard let monoIn = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFormat.sampleRate,
                                         channels: 1, interleaved: false) else {
            throw NSError(domain: "wf", code: 2, userInfo: [NSLocalizedDescriptionKey: "no mono tap format"])
        }
        monoTapFormat = monoIn
        formatRestartPending = false
        converter = AVAudioConverter(from: monoIn, to: outFormat)

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
            self?.process(buffer)
        }
        engine.prepare()
        try engine.start()
    }

    /// Menu toggle. Voice processing can only be switched on a stopped engine, so swap in
    /// a fresh one and reinstall the tap.
    func setEchoCancel(_ on: Bool) {
        guard on != echoCancel else { return }
        echoCancel = on
        logmsg("audio: echo cancellation → \(on)")
        rebuildEngine()
    }

    @objc private func configChanged() {
        // Device switch (EarPods↔internal↔AirPods) or format change — rebuild the tap.
        logmsg("audio: configuration change — restarting tap")
        restart()
    }

    func restart() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        // brief settle so CoreAudio finishes the device swap before we re-open
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.start() }
    }

    // MARK: watchdog

    private func stampBuffer() {
        ringLock.lock(); lastBufferAt = Date(); ringLock.unlock()
    }

    private func startWatchdog() {
        let t = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in self?.checkPulse() }
        RunLoop.main.add(t, forMode: .common)
        watchdogTimer = t
    }

    private func checkPulse() {
        // A big gap between 2s ticks means the process was frozen (sleep, dark wake) and
        // the sleep/wake notifications may not have reached us. Treat it as a wake.
        let now = Date()
        let gap = now.timeIntervalSince(lastTickAt)
        lastTickAt = now
        if gap > 15 { resumeAfterSleep(why: String(format: "watchdog was frozen %.0fs", gap)); return }
        if suspended { return }
        guard running else {
            // Not running = a start() failed (or never happened). Never sit dead: keep
            // retrying with a fresh engine until the mic comes back.
            if !retryPending { scheduleRetry(afterFailure: true) }
            return
        }
        ringLock.lock(); let last = lastBufferAt; ringLock.unlock()
        let age = Date().timeIntervalSince(last)
        if age < staleAfter {
            if lidIdleLogged && !Self.lidClosed() { lidIdleLogged = false }
            if deadRestarts > 0 {
                // Flap guard (observed 2026-09-12 03:38: restart→recover→dead every 4s for
                // minutes, never escalating). Only forgive the count once buffers have been
                // flowing for a while; a quick relapse keeps counting toward the rebuild.
                if Date().timeIntervalSince(lastRestartAt) >= flapWindow {
                    logmsg("audio: watchdog — buffers flowing again, recovered after \(deadRestarts) restart(s)")
                    deadRestarts = 0
                    nextRestartAllowed = .distantPast
                }
            }
            return
        }
        if Self.lidClosed() {
            // Lid shut: the built-in mic is cut on purpose. Nothing is broken, so nothing
            // counts toward a relaunch. One quiet retry a minute covers a headset used shut.
            if !lidIdleLogged { lidIdleLogged = true; logmsg("audio: lid closed and mic silent, idling until it opens") }
            if now.timeIntervalSince(lastLidRetryAt) >= 60 {
                lastLidRetryAt = now
                replaceEngine()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.start() }
            }
            return
        }
        if lidIdleLogged { resumeAfterSleep(why: "lid opened"); return }
        guard Date() >= nextRestartAllowed else { return }
        deadRestarts += 1
        if deadRestarts >= 8 {
            if escalate("mic tap flapping/dead through \(deadRestarts) watchdog restarts") { return }
            deadRestarts = 6   // relaunch already spent: keep a fresh-engine retry every 60s
        }
        // exponential backoff, capped — keeps retrying forever (mic may come back)
        // without spinning when there's genuinely no input device
        let backoff = min(60.0, pow(2.0, Double(min(deadRestarts, 6))))
        nextRestartAllowed = Date().addingTimeInterval(backoff)
        lastRestartAt = Date()
        logmsg(String(format: "audio: watchdog — no mic buffers for %.1fs, restarting tap (attempt %d)", age, deadRestarts))
        if deadRestarts >= 3 {
            rebuildEngine()   // same-engine restarts didn't take — the HAL IO proc is wedged
        } else {
            restart()
        }
    }

    /// Nuclear option: a wedged CoreAudio IO proc can survive stop()/start() on the
    /// same AVAudioEngine. Tear the whole engine down and build a fresh one.
    private func rebuildEngine() {
        logmsg("audio: watchdog — rebuilding AVAudioEngine")
        replaceEngine()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.start() }
    }

    /// Swap in a brand-new AVAudioEngine; the config-change observer moves with it.
    private func replaceEngine() {
        NotificationCenter.default.removeObserver(
            self, name: .AVAudioEngineConfigurationChange, object: engine)
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        engine = AVAudioEngine()
        NotificationCenter.default.addObserver(
            self, selector: #selector(configChanged),
            name: .AVAudioEngineConfigurationChange, object: engine)
    }

    /// Called at recording start: if the tap has gone silent, kick a restart
    /// immediately instead of waiting for the next watchdog tick.
    func ensureAlive() {
        guard running else {
            // start() on the wedged engine just fails again — rebuild instead.
            logmsg("audio: ensureAlive — not running at rec start, rebuilding engine")
            if !retryPending { scheduleRetry(afterFailure: false) }
            return
        }
        ringLock.lock(); let last = lastBufferAt; ringLock.unlock()
        if Date().timeIntervalSince(last) > staleAfter {
            logmsg("audio: ensureAlive — tap silent at rec start, forcing restart")
            restart()
        }
    }

    private func process(_ buffer: AVAudioPCMBuffer) {
        stampBuffer()
        guard let converter = converter, let monoIn = monoTapFormat else { return }
        // A tap can come back at a different rate with no configuration-change notification.
        // The converter is pinned to the old one, so rebuild instead of feeding it mismatched
        // audio — that fails silently (healthy pulse, empty transcripts).
        guard buffer.format.sampleRate == monoIn.sampleRate else {
            if !formatRestartPending {
                formatRestartPending = true
                logmsg("audio: tap rate \(buffer.format.sampleRate) ≠ converter \(monoIn.sampleRate) — restarting")
                DispatchQueue.main.async { [weak self] in self?.restart() }
            }
            return
        }
        guard let src = buffer.floatChannelData?[0],
              let monoBuf = AVAudioPCMBuffer(pcmFormat: monoIn, frameCapacity: buffer.frameLength),
              let dst = monoBuf.floatChannelData?[0] else { return }
        monoBuf.frameLength = buffer.frameLength
        dst.update(from: src, count: Int(buffer.frameLength))

        let ratio = 16000.0 / buffer.format.sampleRate
        let outCap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 16
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCap) else { return }

        var supplied = false
        var convErr: NSError?
        let status = converter.convert(to: outBuf, error: &convErr) { _, outStatus in
            if supplied { outStatus.pointee = .noDataNow; return nil }
            supplied = true
            outStatus.pointee = .haveData
            return monoBuf
        }
        if status == .error || convErr != nil {
            logmsg("audio: convert error \(String(describing: convErr))")
            return
        }
        let n = Int(outBuf.frameLength)
        guard n > 0, let ch = outBuf.floatChannelData else { return }
        let samples = Array(UnsafeBufferPointer(start: ch[0], count: n))

        // Amplitude for the overlay waveform.
        var peak: Float = 0, sumsq: Float = 0
        for s in samples { let a = abs(s); if a > peak { peak = a }; sumsq += s * s }
        let rms = (n > 0) ? (sumsq / Float(n)).squareRoot() : 0
        let amp = min(1.0, Double(peak) * 0.6 + Double(rms) * 0.4) * 25.0
        onAmplitude?(min(1.0, amp))

        if isRecording {
            onFrame?(samples)
        } else {
            ringLock.lock()
            ring.append(contentsOf: samples)
            if ring.count > ringMax { ring.removeFirst(ring.count - ringMax) }
            ringLock.unlock()
        }
    }

    /// Snapshot the pre-roll (last ~0.75s) and clear the ring. Call at recording start.
    func snapshotPreroll() -> [Float] {
        ringLock.lock(); defer { ringLock.unlock() }
        let pre = ring
        ring.removeAll(keepingCapacity: true)
        return pre
    }

    /// Idle max-peak backstop (audit "mic dead vs user quiet"): expose recent ring energy.
    func idleMaxPeak() -> Float {
        ringLock.lock(); defer { ringLock.unlock() }
        return ring.reduce(Float(0)) { max($0, abs($1)) }
    }
}

// Encode Float samples as base64 little-endian float32 for the pipe.
func base64F32(_ samples: [Float]) -> String {
    // host is little-endian on Apple Silicon → raw float32-LE bytes, as the engine expects
    let data = samples.withUnsafeBytes { Data($0) }
    return data.base64EncodedString()
}
