import Foundation
import IOKit.hid

/// Keeps IOKit's IOHIDLib.plugin loaded (STEAMAC-CX: the VM process crashed when a gamepad left).
///
/// Every IOHIDDevice holds a reference to the plug-in, GameController's included. IOKit leaves one
/// more behind for each device it creates, so the count should only grow. In the reports it still
/// reached zero inside a device's release, and CoreFoundation cannot free a plug-in there: it
/// traps in `_CFBundleDeallocatePlugIn` ("CFRelease() called with NULL"). What drops the other
/// references is not known, so hold far more than a session's worth of devices could use.
enum HIDPlugIn {
    static let references = 1 << 16
    private static let path = "/System/Library/Extensions/IOHIDFamily.kext/Contents/PlugIns/IOHIDLib.plugin"
    private static var reported = false

    /// The plug-in object IOKit uses (CoreFoundation keeps one per URL); nil if macOS moved it.
    private static let plugIn: CFPlugIn? = {
        guard let p = CFPlugInCreate(kCFAllocatorDefault, URL(fileURLWithPath: path, isDirectory: true) as CFURL) else {
            log("hid: cannot hold \(path)")
            return nil
        }
        for _ in 0..<references { _ = Unmanaged.passRetained(p) }
        return p
    }()

    static func hold() { _ = plugIn }

    /// After devices went away: log once if something took references that are ours.
    static func check() {
        guard !reported, let plugIn, CFGetRetainCount(plugIn) < references else { return }
        reported = true
        log("hid: IOHIDLib.plugin lost references: \(CFGetRetainCount(plugIn)) left of \(references) held")
    }

    /// --selftest-settings: releasing the last device survives losing every reference but ours.
    static func selfCheck() -> [String] {
        hold()
        guard let plugIn else { return ["HID plug-in: not found at \(path)"] }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iterator) == KERN_SUCCESS else {
            return ["HID plug-in: cannot list HID services"]
        }
        defer { IOObjectRelease(iterator) }
        let service = IOIteratorNext(iterator)
        guard service != 0 else { return [] } // no HID device on this Mac (a build machine)
        defer { IOObjectRelease(service) }

        func cycle(_ body: () -> Void) -> Bool {
            autoreleasepool {
                let before = CFGetRetainCount(plugIn)
                guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { return false }
                // The device must use the object we hold, not another one for the same path.
                let same = CFGetRetainCount(plugIn) > before
                withExtendedLifetime(device, body)
                return same
            }
        }
        guard cycle({
            for _ in 0..<1000 { Unmanaged.passUnretained(plugIn).release() }
        }) else { return ["HID plug-in: a device does not use the plug-in that is held"] }
        for _ in 0..<1000 { _ = Unmanaged.passRetained(plugIn) }
        return cycle({}) ? [] : ["HID plug-in: a device cannot be created again"]
    }
}
