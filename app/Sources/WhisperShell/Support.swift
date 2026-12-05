import Foundation
import AppKit

// MARK: - Paths (mirror engine/whisperflow/paths.py)

enum Paths {
    static var stateDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("WhisperFlow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static var configPath: URL { stateDir.appendingPathComponent("config.json") }
    static func log(_ name: String) -> URL { stateDir.appendingPathComponent("\(name).log") }
}

// MARK: - Logging (rotated, stderr + shell.log)

final class Log {
    static let shared = Log()
    private let url = Paths.log("shell")
    private let q = DispatchQueue(label: "wf.log")
    private let maxBytes = 2_000_000

    private init() { rotateIfNeeded() }

    func write(_ msg: String) {
        let line = "[\(Self.ts())] \(msg)\n"
        FileHandle.standardError.write(line.data(using: .utf8) ?? Data())
        q.async {
            if let h = try? FileHandle(forWritingTo: self.url) {
                h.seekToEndOfFile(); h.write(line.data(using: .utf8) ?? Data()); try? h.close()
            } else {
                try? line.data(using: .utf8)?.write(to: self.url)
            }
        }
    }

    private func rotateIfNeeded() {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attrs?[.size] as? Int, size > maxBytes {
            let one = url.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: one)
            try? FileManager.default.moveItem(at: url, to: one)
        }
    }

    static func ts() -> String {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss.SSS"; return f.string(from: Date())
    }
}

func logmsg(_ s: String) { Log.shared.write(s) }

// MARK: - Config (mirror config.json)

struct Config {
    var engine: String = "pywhispercpp"
    var cleanupMode: String = "regex"
    var hotkeyKeycode: Int = 58            // 58 = Left Option (default); 61 = Right Option
    var pauseHoldSeconds: Double = 1.0
    var prerollSeconds: Double = 0.75
    var streamPreview: Bool = true         // live partial text in the pill while speaking
    // Apple voice processing kills speaker bleed into the mic, but macOS ducks ALL other
    // audio the whole time it is active (measured 2026-09-19: music down 68x even at
    // duckingLevel .min) and the tap here is always-on. Off by default; opt in per session.
    var echoCancel: Bool = false
    var streamIntervalMs: Double = 550     // how often to ask the engine for a partial
    // Set by install.sh (config.json + the LaunchAgent env) to point at this checkout's
    // engine folder and its venv. Empty here so nothing machine-specific is baked in.
    var pythonPath: String = ""
    var engineCwd: String = ""

    var helloConfig: [String: Any] {
        ["engine": engine, "cleanup_mode": cleanupMode]
    }

    static func load() -> Config {
        var c = Config()
        if let data = try? Data(contentsOf: Paths.configPath),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            c.engine = obj["engine"] as? String ?? c.engine
            c.cleanupMode = obj["cleanup_mode"] as? String ?? c.cleanupMode
            c.hotkeyKeycode = obj["hotkey_keycode"] as? Int ?? c.hotkeyKeycode
            c.pauseHoldSeconds = obj["pause_hold_seconds"] as? Double ?? c.pauseHoldSeconds
            c.prerollSeconds = obj["preroll_seconds"] as? Double ?? c.prerollSeconds
            c.streamPreview = obj["stream_preview"] as? Bool ?? c.streamPreview
            c.echoCancel = obj["echo_cancel"] as? Bool ?? c.echoCancel
            c.streamIntervalMs = obj["stream_interval_ms"] as? Double ?? c.streamIntervalMs
            c.pythonPath = obj["python_path"] as? String ?? c.pythonPath
            c.engineCwd = obj["engine_cwd"] as? String ?? c.engineCwd
        }
        // Env overrides (installer passes these so the .app is repo-relocatable)
        let env = ProcessInfo.processInfo.environment
        if let p = env["WHISPERSHELL_PYTHON"], !p.isEmpty { c.pythonPath = p }
        if let d = env["WHISPERSHELL_ENGINE_CWD"], !d.isEmpty { c.engineCwd = d }
        if let k = env["WHISPERSHELL_HOTKEY"], let kc = Int(k) { c.hotkeyKeycode = kc }
        if let e = env["WHISPERSHELL_ECHO_CANCEL"], !e.isEmpty { c.echoCancel = (e as NSString).boolValue }
        return c
    }

    /// Persist a menu-flipped toggle. Merges into config.json so hand-written keys
    /// (python_path, hotkey_keycode…) survive the write.
    func save() {
        var obj: [String: Any] = [:]
        if let data = try? Data(contentsOf: Paths.configPath),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            obj = existing
        }
        obj["echo_cancel"] = echoCancel
        guard let out = try? JSONSerialization.data(withJSONObject: obj,
                                                    options: [.prettyPrinted, .sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: Paths.stateDir, withIntermediateDirectories: true)
        try? out.write(to: Paths.configPath, options: .atomic)
    }
}

// MARK: - Sounds (shell owns them so attribution never leaves the app)

enum Sound {
    static let start = NSSound(contentsOfFile: "/System/Library/Sounds/Tink.aiff", byReference: true)
    static let stop = NSSound(contentsOfFile: "/System/Library/Sounds/Pop.aiff", byReference: true)
    static func playStart() { start?.stop(); start?.play() }
    static func playStop() { stop?.stop(); stop?.play() }
}
