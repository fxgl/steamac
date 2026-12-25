import Foundation
import IOKit.hid
import GameController

/// Raw HID controllers passed through to the guest as uhid devices (GamepadBridge, `hid-create`
/// on fx.pad): DualSense, Steam Controller, and generic joysticks/gamepads not published by
/// GameController. The guest gets their own descriptors and reports, including output reports.
///
/// GameController keeps the device too (it still picks the controller and wakes a sleeping
/// guest): both read the same input reports. Devices are opened shared, except a USB Steam
/// Controller (the cable, or a Puck slot) while it is passed through and the VM runs: it is
/// then opened with SeizeDevice (`updateSeize`), because a shared open made feature report 1
/// STALL and Steam's retries cut Desktop Mode input every 1-2 s. A paused VM, a released
/// device, or an exclusive open that IOKit refuses go back to the shared open.
/// Reports keep the HID convention on both sides: a numbered report starts with its ID.
/// Discovery runs on the main run loop and device events on the main queue. Get/SetReport block,
/// so they run on a serial queue and complete on the main queue.
final class HIDPassthrough {
    /// DualSense, DualSense Edge (the products hid-playstation binds to as a DualSense).
    static let dualSenses: [(vendor: Int, product: Int)] = [(0x054c, 0x0ce6), (0x054c, 0x0df2)]
    /// Steam Controller (2026) on the Mac itself: Bluetooth LE (`28de:1303`) and USB cable
    /// (`28de:1302`). Not the Puck dongle (`28de:1304`): SDL and Steam take the dongle's
    /// controllers only on USB interfaces 2-5, which a uhid device does not have; the controller
    /// itself they take by its IDs. Without matching USB `1302`, GameController still sees the
    /// wired pad as a Steam Controller but SteamOS only gets the Xbox 360 uinput stand-in (#94).
    static let steamControllers: [(vendor: Int, product: Int)] = [(0x28de, 0x1303), (0x28de, 0x1302)]
    /// The Steam Controller Puck: interfaces 2-5 are its controller slots, each with the
    /// controller's own descriptor and reports. A slot goes to SteamOS as a wired Steam
    /// Controller (28de:1302), which SDL and Steam take without a USB interface number, and only
    /// while a controller sends on it (an idle slot would be a phantom pad).
    static let puck = (vendor: 0x28de, product: 0x1304)
    static let puckSlots = 2...5
    /// Guest identity for a Puck slot (and the Mac PID of a USB-plugged controller).
    static let wiredSteamController: UInt16 = 0x1302
    /// The controller-state report IDs: USB/dongle (0x42), BLE (0x45) and the newer "Ibex" with
    /// a trackpad timestamp (0x47). Outside Desktop Mode only these keep a Puck slot alive.
    /// Desktop Mode also accepts other input (including lizard keyboard/mouse and battery
    /// 0x43), since Plasma can leave the controller in lizard mode. Wireless status 0x46/0x79
    /// never refreshes liveness; Disconnect clears the slot immediately in either focus mode.
    static let stateReports: Set<UInt8> = [0x42, 0x45, 0x47]
    /// A slot without controller state for this long has no controller (Gaming Mode / Steam).
    static let puckSlotTimeout: TimeInterval = 2
    /// Desktop Mode grace: longer idle before treating a quiet Puck slot as empty.
    static let puckDesktopSlotTimeout: TimeInterval = 30

    /// What the guest's uhid device is created with (`hid-create`).
    struct Identity: Equatable {
        /// Linux BUS_USB / BUS_BLUETOOTH: hid-playstation's report layouts depend on it.
        let bus: UInt16
        let vendor: UInt16
        let product: UInt16
        let version: UInt16
        let country: UInt32
        let descriptor: [UInt8]
        let name: String

        var createLine: String {
            String(format: "hid-create %04x %04x %04x %04x %x ", bus, vendor, product, version, country)
                + HIDPassthrough.hex(descriptor) + " " + name
        }
    }

    final class Device {
        /// Our own I/O client, never shared with discovery or a later routing of this service.
        fileprivate let ref: IOHIDDevice
        /// Stable across IOHIDManager re-matching, unlike the newly created IOHIDDevice refs.
        let registryID: UInt64
        let identity: Identity
        let maxInput: Int
        /// Generic Desktop controller not owned by a published GCController (not DualSense/Valve).
        let generic: Bool
        let maxFeature: Int
        /// Report IDs apply device-wide, including requests for undeclared report types.
        let numbered: Bool
        /// IOHIDLib may copy a report here even if the client callback no longer forwards it.
        /// Keep it with the callback context until IOKit has finished cancelling the client.
        fileprivate let inputBuffer: UnsafeMutablePointer<UInt8>
        /// The Puck's USB interface (a controller slot), nil for a controller itself.
        let puckSlot: Int?
        /// When the slot last carried qualifying controller activity (monotonic clock).
        fileprivate var lastState: TimeInterval?
        fileprivate weak var owner: HIDPassthrough?
        /// Where this device's input reports go while it is passed through (nil = not passed
        /// through). Set by `activate` / `deactivate`.
        fileprivate var onInput: ((UnsafeBufferPointer<UInt8>) -> Void)?
        /// Which PadSlot last activated this device: `deactivate` from another slot must not
        /// clear a handler the new owner just set (device moving to a lower player).
        fileprivate var inputOwner: ObjectIdentifier?
        /// Diagnostic snapshot uses IOKit's existing callback buffer; no report copy or
        /// per-input allocation. Only read on the main thread, like the callback itself.
        fileprivate var lastInputLength = 0
        fileprivate var lastInputTime: TimeInterval = 0
        /// Actual current open options; nil after retirement or a failed reopen.
        fileprivate var openOptions: IOOptionBits? = IOOptionBits(kIOHIDOptionsTypeNone)
        /// IOKit refused the exclusive open: this connection stays shared.
        fileprivate var seizeRefused = false
        fileprivate var seized: Bool { openOptions == IOOptionBits(kIOHIDOptionsTypeSeizeDevice) }
        fileprivate var hostID: String {
            String(format: "%04x:%04x", identity.vendor, puckSlot == nil ? Int(identity.product) : HIDPassthrough.puck.product)
        }

        var live: Bool {
            guard puckSlot != nil else { return true }
            guard let t = lastState else { return false }
            let timeout = owner?.desktopFocus == true
                ? HIDPassthrough.puckDesktopSlotTimeout : HIDPassthrough.puckSlotTimeout
            return ProcessInfo.processInfo.systemUptime - t < timeout
        }

        init(ref: IOHIDDevice, registryID: UInt64, identity: Identity, maxInput: Int, maxFeature: Int, puckSlot: Int? = nil, generic: Bool = false) {
            self.ref = ref
            self.registryID = registryID
            self.identity = identity
            self.maxInput = maxInput
            self.maxFeature = maxFeature
            self.puckSlot = puckSlot
            self.generic = generic
            let elements = IOHIDDeviceCopyMatchingElements(ref, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] ?? []
            numbered = elements.contains { IOHIDElementGetReportID($0) != 0 }
            inputBuffer = .allocate(capacity: maxInput)
        }

        deinit { inputBuffer.deallocate() }
    }

    private var manager: IOHIDManager?
    /// Whether to match Valve's Steam Controllers (USB, BLE and Puck): their
    /// descriptors have keyboard/mouse collections, so matching them triggers the Input
    /// Monitoring prompt. Only Auto / Steam Controller pass them through.
    var matchSteamControllers = false {
        didSet { if matchSteamControllers != oldValue { rematch() } }
    }
    /// Guest Desktop Mode (Plasma): keep Puck slots alive on lizard-mode reports and with a
    /// longer idle timeout so Valve passthrough does not flap to Xbox while the controller is still
    /// on the dongle.
    var desktopFocus = false {
        didSet {
            guard desktopFocus != oldValue else { return }
            if desktopFocus {
                // Extending the window must not revive a slot already dead in Gaming Mode.
                let now = ProcessInfo.processInfo.systemUptime
                for d in devices where d.puckSlot != nil {
                    if let t = d.lastState, now - t >= HIDPassthrough.puckSlotTimeout {
                        d.lastState = nil
                    }
                }
            }
            onChange?()
        }
    }
    /// Generic controllers use Automatic and the existing Virtual controller off switch.
    var matchGenericControllers = false {
        didSet { if matchGenericControllers != oldValue { rematch() } }
    }

    private func rematch() {
        if !matchSteamControllers && !matchGenericControllers {
            needsInputMonitoring = false
            permissionTimer?.invalidate()
            permissionTimer = nil
            waitingForPermission = false
        }
        guard let m = manager else { return }
        if !matchGenericControllers {
            genericDevices.removeAll()
            genericTimer?.invalidate()
            genericTimer = nil
        }
        IOHIDManagerSetDeviceMatchingMultiple(m, matching as CFArray)
        let excluded = devices.filter {
            $0.generic ? !matchGenericControllers : (HIDPassthrough.isSteamController($0) && !matchSteamControllers)
        }
        devices.removeAll { d in excluded.contains { $0 === d } }
        for d in excluded { retire(d) }
        if !devices.contains(where: { $0.puckSlot != nil }) { stopPuckTimer() }
        if !excluded.isEmpty { onChange?() }
    }
    /// Connected supported devices in connection order.
    private(set) var devices: [Device] = []

    /// Usage matching discovers controllers, but does not open them: the independent-devices
    /// manager lets `added` exclude GameController devices before opening any HID reports.
    private var matching: [CFDictionary] {
        let valve = matchSteamControllers ? HIDPassthrough.steamControllers + [HIDPassthrough.puck] : []
        let known = (HIDPassthrough.dualSenses + valve).map {
            [kIOHIDVendorIDKey: $0.vendor, kIOHIDProductIDKey: $0.product] as CFDictionary
        }
        return known + (matchGenericControllers ? GenericHIDRouting.usages.map {
            [kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: $0] as CFDictionary
        } : [])
    }
    /// Keep unopened candidates too: GC publication/removal must re-evaluate the same HID
    /// registry entry, without re-matching or opening a device just to discover ownership.
    private final class GenericDevice {
        let ref: IOHIDDevice
        let result: IOReturn
        let appeared = ProcessInfo.processInfo.systemUptime
        /// supportsHIDDevice is expensive and stable for one HID registry entry.
        let supported: Bool
        var ownership: GenericHIDRouting.Ownership?
        init(_ ref: IOHIDDevice, result: IOReturn) {
            self.ref = ref
            self.result = result
            supported = GCController.supportsHIDDevice(ref)
        }
    }
    private var genericDevices: [UInt64: GenericDevice] = [:]
    private var genericTimer: Timer?
    /// Devices came or went.
    var onChange: (() -> Void)?
    /// Settings > Controller shows a warning while Input Monitoring is still required for a
    /// matched Steam Controller / composite HID device.
    private(set) var needsInputMonitoring = false {
        didSet { if needsInputMonitoring != oldValue { onPermissionNeededChange?(needsInputMonitoring) } }
    }
    var onPermissionNeededChange: ((Bool) -> Void)?
    private let io = DispatchQueue(label: "es.fxgam.steamac.hid-passthrough")
    private var failedOpenCount = 0
    private var loggedOpenFailures = false

    /// Start watching for supported devices; false if the IOHIDManager cannot be opened.
    @discardableResult
    func start() -> Bool {
        failedOpenCount = 0
        loggedOpenFailures = false
        HIDPlugIn.hold()
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOHIDManagerOptions.independentDevices.rawValue)
        IOHIDManagerSetDeviceMatchingMultiple(m, matching as CFArray)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(m, { ctx, result, _, device in
            guard let ctx else { return }
            Unmanaged<HIDPassthrough>.fromOpaque(ctx).takeUnretainedValue().added(device, result: result)
        }, ctx)
        // Pending/GC-owned devices only have the manager watching for removal.
        // Our private I/O clients also have their own removal callbacks (see `watch`).
        IOHIDManagerRegisterDeviceRemovalCallback(m, { ctx, _, _, device in
            guard let ctx else { return }
            Unmanaged<HIDPassthrough>.fromOpaque(ctx).takeUnretainedValue().removed(device)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        guard r == kIOReturnSuccess else {
            HIDPassthrough.stopWatching(m)
            log("hid passthrough: cannot open the HID manager: \(HIDPassthrough.describe(r))")
            return false
        }
        manager = m
        needsInputMonitoring = false
        return true
    }

    private static func stopWatching(_ manager: IOHIDManager) {
        IOHIDManagerRegisterDeviceMatchingCallback(manager, nil, nil)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, nil, nil)
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    }

    private func stopManager() {
        guard let m = manager else { return }
        manager = nil
        HIDPassthrough.stopWatching(m)
        IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    deinit {
        stopManager()
        genericTimer?.invalidate()
        permissionTimer?.invalidate()
        stopPuckTimer()
        for d in devices { retire(d) }
    }

    /// A grant is being waited for (the poll timer is running).
    private var waitingForPermission = false
    private var permissionTimer: Timer?
    /// After Input Monitoring was granted we already recreated the manager once: further
    /// `kIOReturnNotPermitted` sometimes only clears on a relaunch (do not keep recreating a
    /// passed-through DualSense every 3 s).
    private var recreatedAfterGrant = false
    private var loggedRelaunchNeeded = false

    /// Settings > Controller "Enable Input Monitoring…": request access again and keep polling.
    func requestInputMonitoring() {
        awaitPermission()
    }

    /// Steam Controllers and generic composite controllers can have keyboard/mouse collections:
    /// ask for Input Monitoring, then recreate the manager once it is granted.
    private func awaitPermission() {
        needsInputMonitoring = true
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        // Already recreated after a grant and devices still fail: only a relaunch helps.
        if recreatedAfterGrant {
            if !loggedRelaunchNeeded {
                loggedRelaunchNeeded = true
                log("hid passthrough: a device is still not permitted after Input Monitoring was granted; restart the launcher")
            }
            return
        }
        // Re-opening the manager cannot pick up a grant: IOHIDManagerOpen on an already-open
        // manager returns success without touching its devices, and the TCC denial is cached per
        // device. Poll TCC and, once granted, recreate the manager so the devices open.
        guard !waitingForPermission else { return }
        waitingForPermission = true
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else { return }
            t.invalidate()
            self.waitingForPermission = false
            self.permissionTimer = nil
            self.recreatedAfterGrant = true
            log("hid passthrough: Input Monitoring granted, reopening the HID manager")
            self.restart()
        }
    }

    /// Close the current manager and start a fresh one, so its devices open now after an Input
    /// Monitoring grant. The matching callback re-finds the devices.
    private func restart() {
        genericTimer?.invalidate()
        genericTimer = nil
        genericDevices.removeAll()
        stopManager()
        let oldDevices = devices
        devices.removeAll()
        for d in oldDevices { retire(d) }
        stopPuckTimer()
        _ = start()
        if !oldDevices.isEmpty { onChange?() }
    }

    private func added(_ ref: IOHIDDevice, result: IOReturn) {
        guard let id = HIDPassthrough.registryID(ref),
              (matchSteamControllers || !HIDPassthrough.isValve(ref)),
              !devices.contains(where: { $0.registryID == id }) else { return }
        if let vendor = (IOHIDDeviceGetProperty(ref, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue,
           let product = (IOHIDDeviceGetProperty(ref, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue,
           vendor == HIDPassthrough.puck.vendor, product == HIDPassthrough.puck.product {
            guard let interface = (IOHIDDeviceGetProperty(ref, "bInterfaceNumber" as CFString) as? NSNumber)?.intValue,
                  HIDPassthrough.puckSlots.contains(interface) else { return }
        }
        let generic = !HIDPassthrough.isKnownController(ref)
        if generic {
            guard matchGenericControllers else { return }
            guard GenericHIDRouting.usages.contains(where: {
                IOHIDDeviceConformsTo(ref, 1, UInt32($0)) &&
                    GenericHIDRouting.accepts(usagePage: 1, usage: $0, knownController: false)
            }) else { return }
            let candidate: GenericDevice
            if let cached = genericDevices[id] { candidate = cached }
            else {
                candidate = GenericDevice(ref, result: result)
                genericDevices[id] = candidate
            }
            evaluateGeneric(candidate, id: id, controllers: GCController.controllers())
            scheduleGenericCheck()
            return
        }
        open(ref, id: id, result: result, generic: false)
    }

    private func failedToOpen(_ result: IOReturn) {
        failedOpenCount += 1
        if failedOpenCount == 1 {
            // Matching callbacks arrive together; summarize all denied Puck interfaces once
            // per manager start, rather than logging each interface separately.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.loggedOpenFailures else { return }
                self.loggedOpenFailures = true
                log("hid passthrough: \(self.failedOpenCount) devices did not open: \(HIDPassthrough.describe(result))")
            }
        }
        // A later device that cannot open never reopens on its own. A grant recreates the manager.
        if result == kIOReturnNotPermitted { awaitPermission() }
    }

    private func open(_ matched: IOHIDDevice, id: UInt64, result: IOReturn, generic: Bool) {
        guard result == kIOReturnSuccess else { failedToOpen(result); return }
        // A dispatch-scheduled client cannot be reactivated after cancellation. A new client
        // also keeps the previous route's callbacks and buffer out of the next open (STEAMAC-CV/JX).
        guard let ref = IOHIDDeviceCreate(kCFAllocatorDefault, IOHIDDeviceGetService(matched)) else {
            log("hid passthrough: cannot create an I/O client for HID registry \(id)")
            return
        }
        // Opening only accepted devices avoids prompting for Input Monitoring on unrelated HID
        // devices. Composite controllers may need it, unlike ordinary gamepad/joystick devices.
        let opened = IOHIDDeviceOpen(ref, IOOptionBits(kIOHIDOptionsTypeNone))
        guard opened == kIOReturnSuccess else { failedToOpen(opened); return }
        guard let d = HIDPassthrough.device(ref, registryID: id, generic: generic) else {
            IOHIDDeviceClose(ref, IOOptionBits(kIOHIDOptionsTypeNone))
            return
        }
        devices.append(d)
        d.owner = self
        watch(d)
        if d.puckSlot != nil { startPuckTimer() }
        log("hid passthrough: found \(d.identity.name) (\(d.identity.bus == HIDPassthrough.busBluetooth ? "Bluetooth" : "USB"), "
            + "\(d.identity.descriptor.count)-byte descriptor, input reports up to \(d.maxInput) bytes)")
        onChange?()
    }

    private func matchingController(_ ref: IOHIDDevice, controllers: [GCController]) -> Bool {
        let product = IOHIDDeviceGetProperty(ref, kIOHIDProductKey as CFString) as? String
        let manufacturer = IOHIDDeviceGetProperty(ref, kIOHIDManufacturerKey as CFString) as? String
        return controllers.contains {
            GenericHIDRouting.matchesController(product: product, manufacturer: manufacturer,
                                                vendorName: $0.vendorName, productCategory: $0.productCategory)
        }
    }

    private func evaluateGeneric(_ candidate: GenericDevice, id: UInt64, controllers: [GCController]) {
        let ownership = GenericHIDRouting.ownership(supported: candidate.supported,
            matchingController: candidate.supported && matchingController(candidate.ref, controllers: controllers),
            elapsed: ProcessInfo.processInfo.systemUptime - candidate.appeared)
        if ownership != candidate.ownership {
            let ref = candidate.ref
            let vendor = (IOHIDDeviceGetProperty(ref, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue ?? 0
            let product = (IOHIDDeviceGetProperty(ref, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0
            let name = IOHIDDeviceGetProperty(ref, kIOHIDProductKey as CFString) as? String ?? "?"
            let reason: String
            switch ownership {
            case .held: reason = "held for GameController publication (up to 2s; supportsHIDDevice=true)"
            case .gameController: reason = "skipped/released: matching published GameController (supportsHIDDevice=true)"
            case .generic:
                reason = candidate.supported ? "accepted as generic: no matching published GameController after 2s"
                    : "accepted as generic: supportsHIDDevice=false"
            }
            log(String(format: "hid passthrough: %04x:%04x", vendor, product) + " \(name): \(reason)")
            candidate.ownership = ownership
        }
        if ownership == .generic {
            if !devices.contains(where: { $0.registryID == id }) {
                open(candidate.ref, id: id, result: candidate.result, generic: true)
            }
        } else if let i = devices.firstIndex(where: { $0.registryID == id }) {
            // Stop raw reports before GamepadBridge can create the GC-backed guest pad.
            retire(devices.remove(at: i))
            onChange?()
        }
    }

    /// Called before player assignment on both GC connect and disconnect notifications.
    /// A late publication releases generic passthrough; disappearance re-offers the device.
    func gameControllersChanged() {
        let controllers = GCController.controllers()
        for (id, candidate) in genericDevices {
            evaluateGeneric(candidate, id: id, controllers: controllers)
        }
        scheduleGenericCheck()
    }

    private func scheduleGenericCheck() {
        genericTimer?.invalidate()
        genericTimer = nil
        guard let deadline = genericDevices.values.filter({ $0.ownership == .held })
            .map({ $0.appeared + GenericHIDRouting.publicationGrace }).min() else { return }
        genericTimer = Timer.scheduledTimer(withTimeInterval: max(0.001, deadline - ProcessInfo.processInfo.systemUptime),
                                           repeats: false) { [weak self] _ in
            self?.gameControllersChanged()
        }
    }

    private func removed(_ ref: IOHIDDevice) {
        // Rematching creates new manager refs for the same service. Compare the retained
        // service port rather than asking a terminated device for its registry ID.
        let service = IOHIDDeviceGetService(ref)
        if let id = genericDevices.first(where: { IOHIDDeviceGetService($0.value.ref) == service })?.key {
            genericDevices.removeValue(forKey: id)
            scheduleGenericCheck()
        }
    }

    private func removed(_ d: Device) {
        guard let i = devices.firstIndex(where: { $0 === d }) else { return }
        devices.remove(at: i)
        if d.generic {
            genericDevices.removeValue(forKey: d.registryID)
            scheduleGenericCheck()
        }
        retire(d)
        if !devices.contains(where: { $0.puckSlot != nil }) { stopPuckTimer() }
        log("hid passthrough: \(d.identity.name) disconnected")
        HIDPlugIn.check()
        onChange?()
    }

    /// End the route now, independent of how long a PadSlot still holds the old device.
    private func retire(_ d: Device) {
        d.owner = nil
        d.onInput = nil
        d.inputOwner = nil
        if let options = d.openOptions {
            d.openOptions = nil
            // Drain queued report I/O before closing; its completions never wait on main.
            io.sync { _ = IOHIDDeviceClose(d.ref, options) }
        }
        IOHIDDeviceCancel(d.ref)
    }

    /// A device's input reports for as long as it is connected: Puck-slot liveness from
    /// controller activity, and delivery to `onInput` while some PadSlot has activated it.
    /// Registered for every matched device (DualSenses included); with passthrough off the
    /// handler is nil and the callback only updates Puck liveness when relevant.
    private func watch(_ d: Device) {
        // IOKit can already have copied a callback or be about to write the report buffer
        // when a route ends. The cancellation handler runs after those events are drained.
        // Keep both the private ref and its report storage alive until that acknowledgement.
        let ctx = Unmanaged.passRetained(d).toOpaque()
        IOHIDDeviceRegisterRemovalCallback(d.ref, { ctx, _, _ in
            guard let ctx else { return }
            let d = Unmanaged<Device>.fromOpaque(ctx).takeUnretainedValue()
            d.owner?.removed(d)
        }, ctx)
        IOHIDDeviceRegisterInputReportCallback(d.ref, d.inputBuffer, d.maxInput, { ctx, result, _, _, _, report, length in
            guard let ctx, result == kIOReturnSuccess, length > 0 else { return }
            let d = Unmanaged<Device>.fromOpaque(ctx).takeUnretainedValue()
            guard let me = d.owner else { return }
            d.lastInputLength = length
            d.lastInputTime = ProcessInfo.processInfo.systemUptime
            let reportID = report[0]
            if d.puckSlot != nil {
                let state = HIDPassthrough.stateReports.contains(reportID)
                let wireless = reportID == 0x46 || reportID == 0x79
                if wireless {
                    // SDL's steam/controller_structs.h: TritonWirelessStatus_t is a single
                    // state byte after the report ID; Disconnect=1, Connect=2. Both IDs use
                    // this layout in SDL_hidapi_steam_triton.c. Status is never activity.
                    if length >= 2 && report[1] == 1 {
                        d.lastState = nil
                        me.onChange?()
                    }
                } else if state || me.desktopFocus {
                    let wasLive = d.live
                    d.lastState = ProcessInfo.processInfo.systemUptime
                    if !wasLive {
                        if state {
                            log("hid passthrough: Puck slot \(d.puckSlot ?? 0): controller state (report 0x\(String(reportID, radix: 16)), \(length) bytes)")
                        } else {
                            log("hid passthrough: Puck slot \(d.puckSlot ?? 0): kept alive in Desktop Mode (report 0x\(String(reportID, radix: 16)), \(length) bytes)")
                        }
                        me.onChange?()
                    }
                }
            }
            // While passed through, every report goes to SteamOS (state, battery, wireless, ...).
            d.onInput?(UnsafeBufferPointer(start: report, count: length))
        }, ctx)
        IOHIDDeviceSetDispatchQueue(d.ref, .main)
        IOHIDDeviceSetCancelHandler(d.ref) { Unmanaged<Device>.fromOpaque(ctx).release() }
        IOHIDDeviceActivate(d.ref)
    }

    private var puckTimer: Timer?

    /// Notice slots that went quiet (controller off, moved to another slot or to Bluetooth).
    private func startPuckTimer() {
        guard puckTimer == nil else { return }
        var wasLive: Set<ObjectIdentifier> = []
        puckTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let live = Set(self.devices.filter { $0.puckSlot != nil && $0.live }.map(ObjectIdentifier.init))
            if !wasLive.subtracting(live).isEmpty {
                log("hid passthrough: a Puck slot went quiet")
                self.onChange?()
            }
            wasLive = live
        }
    }

    /// No Puck device left: stop watching for quiet slots.
    private func stopPuckTimer() {
        puckTimer?.invalidate()
        puckTimer = nil
    }
    /// On-demand inventory for `pad state` and problem reports (STEAMAC-8V). An
    /// independent manager enumerates *all* usages without opening any HID device,
    /// scheduling callbacks, seizing it or asking for Input Monitoring. In particular,
    /// show devices the routing manager never matched, rather than only accepted pads.
    func diagnosticLines() -> [String] {
        let now = ProcessInfo.processInfo.systemUptime
        var lines = ["HID routing: generic=\(matchGenericControllers), Valve=\(matchSteamControllers), desktopFocus=\(desktopFocus)"]
        for d in devices {
            let route = d.onInput == nil ? "not forwarding" : "forwarding"
            var line = "HID \(d.hostID)"
                + " \(d.identity.name), registry=\(d.registryID), \(route), \(d.seized ? "exclusive" : "shared")"
            if let slot = d.puckSlot {
                let age = d.lastState.map { String(format: "%.3fs", now - $0) } ?? "none"
                line += ", Puck slot=\(slot) live=\(d.live) state age=\(age)"
            }
            if d.lastInputLength > 0 {
                let report = UnsafeBufferPointer(start: d.inputBuffer, count: min(d.lastInputLength, d.maxInput))
                line += String(format: ", input=%d bytes age=%.3fs", report.count,
                               now - d.lastInputTime)
                if Self.dualSenses.contains(where: { $0.vendor == Int(d.identity.vendor) && $0.product == Int(d.identity.product) }),
                   let decoded = Self.dualSenseDiagnostic(report, bus: d.identity.bus) {
                    line += ", " + decoded
                }
            } else { line += ", no input reports" }
            lines.append(line)
        }
        let census = IOHIDManagerCreate(kCFAllocatorDefault, IOHIDManagerOptions.independentDevices.rawValue)
        IOHIDManagerSetDeviceMatching(census, nil)
        let result = IOHIDManagerOpen(census, IOOptionBits(kIOHIDOptionsTypeNone))
        defer { IOHIDManagerClose(census, IOOptionBits(kIOHIDOptionsTypeNone)) }
        guard result == kIOReturnSuccess else {
            lines.append("HID inventory unavailable: \(Self.describe(result))")
            return lines
        }
        let refs = IOHIDManagerCopyDevices(census) as? Set<IOHIDDevice> ?? []
        if refs.isEmpty { lines.append("HID inventory: no HID devices") }
        for ref in refs.sorted(by: { (Self.registryID($0) ?? 0) < (Self.registryID($1) ?? 0) }) {
            func int(_ key: String) -> Int { (IOHIDDeviceGetProperty(ref, key as CFString) as? NSNumber)?.intValue ?? 0 }
            func string(_ key: String) -> String { (IOHIDDeviceGetProperty(ref, key as CFString) as? String) ?? "?" }
            let id = Self.registryID(ref)
            let controller = GenericHIDRouting.usages.contains { IOHIDDeviceConformsTo(ref, 1, UInt32($0)) }
            let multiAxis = IOHIDDeviceConformsTo(ref, 1, 8)
            let known = Self.isKnownController(ref)
            let route: String
            if devices.contains(where: { $0.registryID == id }) { route = "passed through (see forwarding state above)" }
            else if known { route = "known controller, not opened (see settings/open errors)" }
            else if !controller { route = "excluded usage" }
            else if !matchGenericControllers { route = "generic routing disabled" }
            else if (id.flatMap { genericDevices[$0]?.supported } ?? GCController.supportsHIDDevice(ref)),
                    matchingController(ref, controllers: GCController.controllers()) {
                route = "GameController-owned (matching published controller)"
            }
            else if id.flatMap({ genericDevices[$0]?.ownership }) == .held {
                route = "held for GameController publication (up to 2s, not opened)"
            }
            else { route = "eligible generic HID, no matching published GameController (see matching/open errors)" }
            var line = String(format: "HID inventory: %04x:%04x", int(kIOHIDVendorIDKey), int(kIOHIDProductIDKey))
                + " \(string(kIOHIDProductKey)), transport=\(string(kIOHIDTransportKey)), registry=\(id.map(String.init) ?? "?")"
                + ", primary=\(int(kIOHIDPrimaryUsagePageKey))/\(int(kIOHIDPrimaryUsageKey))"
            if let pairs = IOHIDDeviceGetProperty(ref, kIOHIDDeviceUsagePairsKey as CFString) as? [[String: NSNumber]] {
                line += ", usages=" + pairs.map {
                    "\($0[kIOHIDDeviceUsagePageKey]?.intValue ?? 0)/\($0[kIOHIDDeviceUsageKey]?.intValue ?? 0)"
                }.joined(separator: ",")
            }
            line += ", \(route)"
            // Descriptor bytes describe layout, not input values; do not dump keyboard,
            // mouse or other unrelated HID reports/descriptors, nor any serial numbers.
            if controller || multiAxis || known,
               let descriptor = IOHIDDeviceGetProperty(ref, kIOHIDReportDescriptorKey as CFString) as? Data,
               descriptor.count <= 4096 {
                line += ", descriptor=" + Self.hex([UInt8](descriptor))
            }
            lines.append(line)
        }
        return lines
    }

    /// Diagnostic-only decoding; never changes forwarded bytes or applies a deadzone.
    /// Layout/offsets: Linux hid-playstation.c, dualsense_input_report and
    /// dualsense_parse_report (USB data[1], Bluetooth data[2]). Motion is raw signed
    /// sensor counts, not calibrated evdev units; touch coordinates are valid only
    /// for active contacts. This separates the candidate inputs in STEAMAC-8R.
    static func dualSenseDiagnostic(_ report: UnsafeBufferPointer<UInt8>, bus: UInt16) -> String? {
        let base: Int
        if bus == busUSB, report.count == 64, report[0] == 1 { base = 1 }
        else if bus == busBluetooth, report.count == 78, report[0] == 0x31 { base = 2 }
        else { return nil }
        func signed(_ offset: Int) -> Int16 {
            Int16(bitPattern: UInt16(report[base + offset]) | UInt16(report[base + offset + 1]) << 8)
        }
        func touch(_ index: Int) -> String {
            let offset = base + 32 + index * 4
            guard report[offset] & 0x80 == 0 else { return "inactive" }
            let x = Int(report[offset + 1]) | Int(report[offset + 2] & 0x0f) << 8
            let y = Int(report[offset + 2] >> 4) | Int(report[offset + 3]) << 4
            return "\(x),\(y)"
        }
        return "sticks L=\(report[base]),\(report[base + 1]) R=\(report[base + 2]),\(report[base + 3])"
            + " (center 127/128; passthrough has no launcher deadzone), triggers=\(report[base + 4]),\(report[base + 5])"
            + ", gyro=\(signed(15)),\(signed(17)),\(signed(19)) raw"
            + ", accel=\(signed(21)),\(signed(23)),\(signed(25)) raw"
            + ", touch0=\(touch(0)), touch1=\(touch(1))"
    }

    static let busUSB: UInt16 = 0x03
    static let busBluetooth: UInt16 = 0x05

    /// A Steam Controller (itself, or a Puck slot) — whether or not it can be passed through now.
    static func isSteamController(_ d: Device) -> Bool {
        d.puckSlot != nil || steamControllers.contains { $0.vendor == Int(d.identity.vendor) && $0.product == Int(d.identity.product) }
    }

    /// The physical USB-wired controller, not a Puck slot with the same guest identity.
    static func isUSBSteamController(_ d: Device) -> Bool {
        !d.generic && d.puckSlot == nil && d.identity.bus == busUSB
            && d.identity.vendor == 0x28de && d.identity.product == wiredSteamController
    }

    /// A Steam Controller to pass through now: connected, and for a Puck slot, sending state.
    static func isLiveSteamController(_ d: Device) -> Bool {
        isSteamController(d) && d.live
    }
    private static func isValve(_ ref: IOHIDDevice) -> Bool {
        let vendor = (IOHIDDeviceGetProperty(ref, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue
        let product = (IOHIDDeviceGetProperty(ref, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue
        return (steamControllers + [puck]).contains { $0.vendor == vendor && $0.product == product }
    }

    private static func isKnownController(_ ref: IOHIDDevice) -> Bool {
        let vendor = (IOHIDDeviceGetProperty(ref, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue
        let product = (IOHIDDeviceGetProperty(ref, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue
        return (dualSenses + steamControllers + [puck]).contains { $0.vendor == vendor && $0.product == product }
    }

    /// Registry identity while matching a live service, for de-duplicating re-matches. Removal
    /// uses the retained device's callback instead: terminated services need not answer queries.
    static func registryID(_ ref: IOHIDDevice) -> UInt64? {
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(IOHIDDeviceGetService(ref), &id) == kIOReturnSuccess else { return nil }
        return id
    }

    private static func device(_ ref: IOHIDDevice, registryID: UInt64, generic: Bool) -> Device? {
        func int(_ key: String) -> Int? { (IOHIDDeviceGetProperty(ref, key as CFString) as? NSNumber)?.intValue }
        func string(_ key: String) -> String? { IOHIDDeviceGetProperty(ref, key as CFString) as? String }
        let transport = string(kIOHIDTransportKey) ?? "?"
        let bus: UInt16
        switch transport {
        case kIOHIDTransportUSBValue: bus = busUSB
        case kIOHIDTransportBluetoothValue, kIOHIDTransportBluetoothLowEnergyValue, "Bluetooth Low Energy": bus = busBluetooth
        default:
            log("hid passthrough: skipping a controller on transport \(transport)")
            return nil
        }
        var puckSlot: Int?
        if int(kIOHIDVendorIDKey) == puck.vendor, int(kIOHIDProductIDKey) == puck.product {
            guard let i = int("bInterfaceNumber"), puckSlots.contains(i) else { return nil }
            puckSlot = i
        }
        guard let vendor = int(kIOHIDVendorIDKey), let product = int(kIOHIDProductIDKey),
              let descriptor = IOHIDDeviceGetProperty(ref, kIOHIDReportDescriptorKey as CFString) as? Data,
              !descriptor.isEmpty, descriptor.count <= 4096 else {
            log("hid passthrough: skipping a controller without a usable report descriptor")
            return nil
        }
        // The names Linux gives the controller (hid-playstation does not depend on them).
        let valve = vendor == 0x28de
        let sony = dualSenses.contains { $0.vendor == vendor && $0.product == product }
        let fallback = valve ? "Steam Controller" : (sony ? "DualSense Wireless Controller" : String(format: "HID %04x:%04x", vendor, product))
        let productName = GenericHIDRouting.productName(string(kIOHIDProductKey), fallback: fallback)
        let manufacturer = string(kIOHIDManufacturerKey) ?? (valve ? "Valve" : (sony ? "Sony Interactive Entertainment" : ""))
        let name = bus == busUSB && !manufacturer.isEmpty ? "\(manufacturer) \(productName)" : productName
        let identity = Identity(bus: bus, vendor: UInt16(truncatingIfNeeded: vendor),
                                product: puckSlot != nil ? wiredSteamController : UInt16(truncatingIfNeeded: product),
                                version: UInt16(truncatingIfNeeded: int(kIOHIDVersionNumberKey) ?? 0),
                                country: UInt32(truncatingIfNeeded: int(kIOHIDCountryCodeKey) ?? 0),
                                descriptor: [UInt8](descriptor), name: puckSlot != nil ? "Valve Steam Controller" : name)
        return Device(ref: ref, registryID: registryID, identity: identity,
                      maxInput: max(64, int(kIOHIDMaxInputReportSizeKey) ?? 0),
                      maxFeature: max(64, int(kIOHIDMaxFeatureReportSizeKey) ?? 0), puckSlot: puckSlot, generic: generic)
    }

    /// Input reports of `d` go to `handler` from now on (its input callback is registered once in
    /// `watch` and routes through `Device.onInput`). `owner` is the PadSlot that claimed it.
    func activate(_ d: Device, owner: AnyObject, handler: @escaping (UnsafeBufferPointer<UInt8>) -> Void) {
        guard d.owner === self else { return }
        d.inputOwner = ObjectIdentifier(owner)
        d.onInput = handler
        scheduleSeizeUpdate()
    }

    /// Stop passing `d` through for `owner` only: a later slot that already claimed the device
    /// (Steam Controller moving to a lower player) keeps its handler.
    func deactivate(_ d: Device, owner: AnyObject) {
        guard d.inputOwner == ObjectIdentifier(owner) else { return }
        d.inputOwner = nil
        d.onInput = nil
        scheduleSeizeUpdate()
    }

    /// The VM is paused (suspended, guest asleep): nothing is passed through, so the
    /// controllers go back to the shared open and GameController sees them as it does without
    /// passthrough. Exclusive again when the VM runs.
    var vmPaused = false {
        didSet { if vmPaused != oldValue { updateSeize() } }
    }

    private var guestStopping = false

    /// BootProgress has observed a guest shutdown/reboot; do not acquire again on this VM.
    func stopGuest() {
        guestStopping = true
        updateSeize()
    }

    private var seizeUpdatePending = false

    /// Re-evaluate every device's open mode after the current main-queue turn: a Steam
    /// Controller moving between players is deactivated and activated again in one reconcile
    /// and must not be reopened in between.
    private func scheduleSeizeUpdate() {
        guard !seizeUpdatePending else { return }
        seizeUpdatePending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.seizeUpdatePending = false
            self.updateSeize()
        }
    }

    /// USB Steam Controllers: the cable (`28de:1302`) and the Puck's controller slots. The
    /// GameController publishes both, so they are the ones a shared open competes with. A
    /// BLE controller is not published by GameController and stays shared.
    static func seizable(_ d: Device) -> Bool {
        !d.generic && d.identity.bus == busUSB && isSteamController(d)
    }

    private func updateSeize() {
        var dropped = false
        for d in devices where HIDPassthrough.seizable(d) {
            guard let oldOptions = d.openOptions else { continue }
            let want = d.onInput != nil && !vmPaused && !guestStopping && !d.seizeRefused
            guard want != d.seized else { continue }
            let shared = IOOptionBits(kIOHIDOptionsTypeNone)
            let exclusive = IOOptionBits(kIOHIDOptionsTypeSeizeDevice)
            let ref = d.ref
            let tag = "hid passthrough: \(d.hostID) \(d.identity.name)"
            let slot = d.puckSlot.map { "; Puck slot \($0)" } ?? ""
            var reason = guestStopping ? "guest stopping" : vmPaused ? "VM paused" : want ? "passing through" : "not passed through"

            // No GET/SET can land between close and open. The same active dispatch client
            // keeps its registered callbacks across a change of open options.
            let reopened: IOOptionBits? = io.sync {
                IOHIDDeviceClose(ref, oldOptions)
                if want {
                    let result = IOHIDDeviceOpen(ref, exclusive)
                    if result == kIOReturnSuccess { return exclusive }
                    d.seizeRefused = true
                    reason = "exclusive open refused"
                    let page = (IOHIDDeviceGetProperty(ref, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.stringValue ?? "?"
                    let usage = (IOHIDDeviceGetProperty(ref, kIOHIDPrimaryUsageKey as CFString) as? NSNumber)?.stringValue ?? "?"
                    log(tag + String(format: " cannot be opened exclusively (IOReturn 0x%08x, primary=%@/%@%@)",
                                     UInt32(bitPattern: result), page, usage, slot))
                }
                var result = IOHIDDeviceOpen(ref, shared)
                if result != kIOReturnSuccess {
                    log("\(tag) did not reopen (\(HIDPassthrough.describe(result))\(slot)); retrying shared open")
                    result = IOHIDDeviceOpen(ref, shared)
                }
                if result == kIOReturnSuccess { return shared }
                log("\(tag) did not reopen after retry (\(HIDPassthrough.describe(result))\(slot)); dropping device")
                return nil
            }
            d.openOptions = reopened
            if reopened != nil {
                log("\(tag) opened \(d.seized ? "exclusively" : "shared") (\(reason)\(slot))")
            } else {
                devices.removeAll { $0 === d }
                retire(d)
                dropped = true
            }
        }
        if dropped {
            if !devices.contains(where: { $0.puckSlot != nil }) { stopPuckTimer() }
            onChange?()
        }
    }

    enum ReportType: String {
        case feature, output, input

        var io: IOHIDReportType {
            switch self {
            case .feature: return kIOHIDReportTypeFeature
            case .output: return kIOHIDReportTypeOutput
            case .input: return kIOHIDReportTypeInput
            }
        }
    }

    /// GET_REPORT of report `id`: the report (ID first) or an error, on the main queue.
    func getReport(_ d: Device, type: ReportType, id: UInt8, done: @escaping (Result<[UInt8], IOReturnError>) -> Void) {
        guard d.openOptions != nil else {
            DispatchQueue.main.async { done(.failure(IOReturnError(code: kIOReturnNotOpen))) }
            return
        }
        // macOS needs headroom for a BLE Steam Controller's feature reports (64 bytes become
        // 65). Do not enlarge other devices' requests: this length reaches the USB transfer,
        // and a DualSense firmware-info request must keep its descriptor-sized buffer.
        let headroom = type == .feature && d.identity.bus == HIDPassthrough.busBluetooth
            && HIDPassthrough.isSteamController(d) ? 64 : 0
        let ref = d.ref, size = (type == .input ? d.maxInput : d.maxFeature) + headroom
        let name = d.identity.name, bus = d.identity.bus, registryID = d.registryID
        io.async {
            var buf = [UInt8](repeating: 0, count: size)
            buf[0] = id
            var len = CFIndex(size)
            let r = buf.withUnsafeMutableBufferPointer {
                IOHIDDeviceGetReport(ref, type.io, CFIndex(id), $0.baseAddress!, &len)
            }
            if r != kIOReturnSuccess {
                log("hid passthrough: GET \(type.rawValue) report \(id) from \(name) (bus \(bus), registry \(registryID)): "
                    + "\(HIDPassthrough.describe(r)) (requested \(size) bytes, result length \(len))")
            }
            let result: Result<[UInt8], IOReturnError> =
                r == kIOReturnSuccess ? .success(Array(buf.prefix(len))) : .failure(IOReturnError(code: r))
            DispatchQueue.main.async { done(result) }
        }
    }

    /// SET_REPORT / output: numbered reports include their ID, unnumbered reports are payload only.
    func setReport(_ d: Device, type: ReportType, data: [UInt8], done: ((IOReturn) -> Void)? = nil) {
        guard !data.isEmpty else { done?(kIOReturnBadArgument); return }
        guard d.openOptions != nil else {
            if let done { DispatchQueue.main.async { done(kIOReturnNotOpen) } }
            return
        }
        let ref = d.ref
        let numbered = d.numbered
        let reportID = GenericHIDRouting.reportID(numbered: numbered, firstByte: data[0])
        io.async {
            let r = data.withUnsafeBufferPointer {
                IOHIDDeviceSetReport(ref, type.io, CFIndex(reportID), $0.baseAddress!, data.count)
            }
            if r != kIOReturnSuccess { log("hid passthrough: \(type.rawValue) report \(reportID): \(HIDPassthrough.describe(r))") }
            if let done { DispatchQueue.main.async { done(r) } }
        }
    }

    struct IOReturnError: Error {
        let code: IOReturn
    }

    static func describe(_ r: IOReturn) -> String {
        if r == kIOReturnNotPermitted {
            return "not permitted (System Settings > Privacy & Security > Input Monitoring)"
        }
        if r == kIOReturnNotOpen {
            return "device not open"
        }
        return String(format: "IOReturn 0x%08x", UInt32(bitPattern: r))
    }

    static func hex(_ bytes: UnsafeBufferPointer<UInt8>) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8](repeating: 0, count: bytes.count * 2)
        for (i, b) in bytes.enumerated() {
            out[2 * i] = digits[Int(b >> 4)]
            out[2 * i + 1] = digits[Int(b & 15)]
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.withUnsafeBufferPointer { hex($0) }
    }

    /// Lowercase or uppercase hex to bytes; nil for an odd length or a non-hex digit.
    static func unhex(_ s: Substring) -> [UInt8]? {
        let u = Array(s.utf8)
        guard u.count % 2 == 0 else { return nil }
        func digit(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x61...0x66: return c - 0x61 + 10
            case 0x41...0x46: return c - 0x41 + 10
            default: return nil
            }
        }
        var out = [UInt8]()
        out.reserveCapacity(u.count / 2)
        var i = 0
        while i < u.count {
            guard let hi = digit(u[i]), let lo = digit(u[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }
}
