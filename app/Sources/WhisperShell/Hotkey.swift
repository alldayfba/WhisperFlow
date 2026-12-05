import AppKit
import CoreGraphics

// CGEventTap hotkey — the ONE hotkey implementation. Gestures:
//   • single tap  → toggle start/stop
//   • long-press >1s (while recording/paused) → pause/resume
// Double-tap "locked mode", middle-mouse, and the NSEvent duplicate are all dropped
// Re-enables itself when macOS disables the tap.
final class Hotkey {
    var onToggle: (() -> Void)?
    var onLongPress: (() -> Void)?
    var isActive: (() -> Bool)?            // true when recording or paused (arms long-press)
    var onKeyForward: ((Int, String?) -> Void)?
    var forwardKeys = false                // set by engine "watch" events (correction learning)

    private let targetKeycode: Int
    private let pauseHold: Double
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    private var keyIsDown = false
    private var downTime: CFTimeInterval = 0
    private var otherKeyPressed = false
    private var longPressHandled = false
    private var longPressWork: DispatchWorkItem?

    init(keycode: Int, pauseHoldSeconds: Double) {
        self.targetKeycode = keycode
        self.pauseHold = pauseHoldSeconds
    }

    @discardableResult
    func start() -> Bool {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,               // passive — never swallow the user's keys
            eventsOfInterest: CGEventMask(mask),
            callback: hotkeyCallback,
            userInfo: refcon
        ) else {
            logmsg("hotkey: CGEvent.tapCreate FAILED (needs Accessibility + Input Monitoring)")
            return false
        }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        self.source = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        logmsg("hotkey: tap active on keycode \(targetKeycode)")
        return true
    }

    func reEnable() {
        if let tap = tap { CGEvent.tapEnable(tap: tap, enable: true); logmsg("hotkey: re-enabled after system disable") }
    }

    // Called from the C trampoline.
    fileprivate func handle(type: CGEventType, event: CGEvent) {
        switch type {
        case .flagsChanged:
            let kc = Int(event.getIntegerValueField(.keyboardEventKeycode))
            guard kc == targetKeycode else { return }
            keyIsDown.toggle()
            logmsg("hotkey: option \(keyIsDown ? "down" : "up")")
            if keyIsDown {
                downTime = CACurrentMediaTime()
                otherKeyPressed = false
                longPressHandled = false
                if isActive?() == true {
                    let work = DispatchWorkItem { [weak self] in
                        guard let self = self, self.keyIsDown else { return }
                        self.longPressHandled = true
                        self.downTime = 0
                        self.onLongPress?()
                    }
                    longPressWork = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + pauseHold, execute: work)
                }
            } else {
                longPressWork?.cancel(); longPressWork = nil
                if longPressHandled { downTime = 0; return }
                if downTime <= 0 { return }
                let held = CACurrentMediaTime() - downTime
                downTime = 0
                if otherKeyPressed { return }           // modifier combo — ignore
                if held >= pauseHold { return }          // long-press handled by timer
                onToggle?()
            }
        case .keyDown:
            otherKeyPressed = true
            if forwardKeys {
                let kc = Int(event.getIntegerValueField(.keyboardEventKeycode))
                let ch = NSEvent(cgEvent: event)?.characters
                onKeyForward?(kc, (ch?.count == 1) ? ch : nil)
            }
        default:
            break
        }
    }
}

// C-compatible trampoline: bridges refcon back to the Hotkey instance, handles
// the system-disable events, and always passes the event through unmodified.
private func hotkeyCallback(proxy: CGEventTapProxy,
                            type: CGEventType,
                            event: CGEvent,
                            refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let refcon = refcon {
            Unmanaged<Hotkey>.fromOpaque(refcon).takeUnretainedValue().reEnable()
        }
        return Unmanaged.passUnretained(event)
    }
    if let refcon = refcon {
        Unmanaged<Hotkey>.fromOpaque(refcon).takeUnretainedValue().handle(type: type, event: event)
    }
    return Unmanaged.passUnretained(event)
}
