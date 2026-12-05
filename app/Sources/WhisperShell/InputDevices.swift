import CoreAudio
import Foundation

// System default input healing (2026-09-14). macOS can leave the default input pointing
// at a device that no longer exists: USB EarPods unplugged at 10:22, the default input
// stayed on the dead EarPods id, every app lost its mic, and AVAudioEngine's inputNode
// reported sampleRate 0 ("no input format") through 7 fresh-engine rebuilds AND a full
// relaunch. Rebuilding our own engine can't fix a dead system pointer, so when the default
// input is gone we repoint it at a live mic (built-in first). A live default is never touched.
enum InputDevices {
    static func defaultInput() -> AudioObjectID {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        let st = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return st == noErr ? id : AudioObjectID(kAudioObjectUnknown)
    }

    static func allDevices() -> [AudioObjectID] {
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    /// Human label: device name, else its UID (a dead device often still answers UID), else the id.
    static func label(_ id: AudioObjectID) -> String {
        if let n = string(id, kAudioObjectPropertyName) { return n }
        if let u = string(id, kAudioDevicePropertyDeviceUID) { return u }
        return "device \(id)"
    }

    /// Present in the HAL device list, alive, and has at least one input channel.
    static func isUsableInput(_ id: AudioObjectID, among devices: [AudioObjectID]) -> Bool {
        guard id != AudioObjectID(kAudioObjectUnknown), devices.contains(id) else { return false }
        guard uint32(id, kAudioDevicePropertyDeviceIsAlive) == 1 else { return false }
        return inputChannels(id) > 0
    }

    /// Built-in mic first, then any other physical input (USB, Bluetooth, iPhone).
    /// Virtual (Loom/Zoom) and aggregate devices carry no real mic, so they're never picked.
    static func fallbackInput(among devices: [AudioObjectID]) -> AudioObjectID? {
        let usable = devices.filter { isUsableInput($0, among: devices) }
        let transport = { (id: AudioObjectID) -> UInt32 in uint32(id, kAudioDevicePropertyTransportType) ?? 0 }
        if let builtIn = usable.first(where: { transport($0) == UInt32(kAudioDeviceTransportTypeBuiltIn) }) {
            return builtIn
        }
        let skip: Set<UInt32> = [UInt32(kAudioDeviceTransportTypeVirtual),
                                 UInt32(kAudioDeviceTransportTypeAggregate),
                                 UInt32(kAudioDeviceTransportTypeAutoAggregate)]
        return usable.first(where: { !skip.contains(transport($0)) })
    }

    /// If the system default input is dead, repoint it at a live mic. Returns what we
    /// switched from/to; nil when the default is fine or there is nothing usable to pick.
    static func healDefaultInput() -> (from: String, to: AudioObjectID)? {
        let devices = allDevices()
        let current = defaultInput()
        if isUsableInput(current, among: devices) { return nil }
        guard let target = fallbackInput(among: devices) else { return nil }
        var id = target
        var addr = address(kAudioHardwarePropertyDefaultInputDevice)
        let st = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                            UInt32(MemoryLayout<AudioObjectID>.size), &id)
        guard st == noErr else {
            logmsg("audio: default input '\(label(current))' is dead, switching to \(label(target)) failed (OSStatus \(st))")
            return nil
        }
        return (label(current), target)
    }

    // MARK: HAL property helpers

    private static func address(_ sel: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func uint32(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32? {
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = address(sel)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &v) == noErr ? v : nil
    }

    private static func string(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var cf: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = address(sel)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &cf) == noErr,
              let s = cf?.takeRetainedValue() else { return nil }
        return s as String
    }

    private static func inputChannels(_ id: AudioObjectID) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
