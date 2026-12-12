// IOKit boundary for hid-passthrough.py. No real HID devices are opened or used.
// A removed service no longer answers registry queries. A USB DualSense fixture
// requires a descriptor-sized firmware GET_REPORT; BLE Valve needs its extra byte.
// These model the two regressions in STEAMAC-84, not a physical USB reproduction.
typealias IOHIDDevice = TestHIDDevice
typealias IOHIDManager = TestHIDManager
typealias IOHIDElement = TestHIDElement
typealias TestDeviceCallback = (UnsafeMutableRawPointer?, IOReturn, UnsafeMutableRawPointer?, IOHIDDevice) -> Void

private var services: [io_service_t: TestHIDDevice] = [:]
private var nextService: io_service_t = 1
private var permissionRequests = 0
private var diagnosticInventory: [TestHIDDevice] = []
private var loggedLines: [String] = []

final class TestHIDElement: NSObject {
    let reportID: UInt32
    init(reportID: UInt32) { self.reportID = reportID }
}

final class GCController {
    static var published: [GCController] = []
    let vendorName: String?
    let productCategory: String
    init(vendorName: String?, productCategory: String = "Gamepad") {
        self.vendorName = vendorName
        self.productCategory = productCategory
    }
    static func controllers() -> [GCController] { published }
    static func supportsHIDDevice(_ device: IOHIDDevice) -> Bool {
        device.supportQueries += 1
        return device.gameControllerSupported
    }
}

final class TestHIDDevice: NSObject {
    let service: io_service_t
    let id: UInt64
    var live = true
    private var opened = false
    var isOpen: Bool {
        get { client?.isOpen ?? opened }
        set { opened = newValue }
    }
    private var watching = false
    var scheduled: Bool {
        get { client?.scheduled ?? watching }
        set { watching = newValue }
    }
    // A dispatch client is a distinct handle for the same service; operations still target
    // the same physical fixture. Only the production client and IOKit retain the new handle.
    private weak var client: TestHIDDevice?
    private var discovered: TestHIDDevice?
    var physical: TestHIDDevice { discovered ?? self }
    var dispatchQueue: DispatchQueue?
    var cancelHandler: (() -> Void)?
    var cancelling = false
    var openResult = kIOReturnSuccess
    var openCalls = 0
    var closeCalls = 0
    /// Every IOHIDDeviceOpen's options, in order; `seizeResult` is what an exclusive open returns.
    var openOptionLog: [IOOptionBits] = []
    var seizeResult = kIOReturnSuccess
    var failSharedOpens = 0
    var onOperation: ((String) -> Void)?
    var lastOpenOptions: IOOptionBits { openOptionLog.last ?? 0 }
    var usagePage: UInt32 = 1
    var usages: Set<UInt32> = [5]
    var gameControllerSupported = false
    var supportQueries = 0
    // The default descriptor declares one numbered input report. No output or
    // feature elements: report numbering still applies to those requests.
    var elements = [TestHIDElement(reportID: 1)]
    weak var manager: TestHIDManager?
    var properties: [String: Any]
    var getRequests: [(IOHIDReportType, Int, Int)] = []
    var setRequests: [(IOHIDReportType, Int, [UInt8])] = []
    var inputCallback: IOHIDReportCallback?
    var inputContext: UnsafeMutableRawPointer?
    var removalCallback: IOHIDCallback?
    var removalContext: UnsafeMutableRawPointer?
    var inputBuffer: UnsafeMutablePointer<UInt8>?
    var inputCapacity = 0

    init(id: UInt64, bluetooth: Bool = false, valve: Bool = false, puckSlot: Int? = nil, product: Int? = nil,
         aliasOf original: TestHIDDevice? = nil) {
        self.id = id
        if let original { service = original.service }
        else {
            service = nextService
            nextService += 1
        }
        let valveProduct = product ?? (puckSlot == nil ? 0x1303 : 0x1304)
        properties = [kIOHIDVendorIDKey: valve ? 0x28de : 0x054c,
                      kIOHIDProductIDKey: valve ? valveProduct : 0x0ce6,
                      kIOHIDTransportKey: bluetooth ? kIOHIDTransportBluetoothLowEnergyValue : kIOHIDTransportUSBValue,
                      kIOHIDReportDescriptorKey: Data([0x05, 0x01, 0x09, 0x05, 0xa1, 0x01,
                                                       0x85, 0x01, 0x75, 0x08, 0x95, 0x3f, 0x81, 0x02, 0xc0]),
                      kIOHIDMaxInputReportSizeKey: bluetooth && !valve ? 78 : 64,
                      kIOHIDMaxFeatureReportSizeKey: 64]
        if let puckSlot { properties["bInterfaceNumber"] = puckSlot }
        super.init()
        if original == nil { services[service] = self }
    }

    private init(discovered: TestHIDDevice) {
        self.discovered = discovered
        service = discovered.service
        id = discovered.id
        properties = discovered.properties
        elements = discovered.elements
    }

    func makeClient() -> TestHIDDevice {
        let handle = TestHIDDevice(discovered: self)
        client = handle
        return handle
    }

    func emit(_ report: [UInt8]) {
        if let client { client.emit(report); return }
        guard physical.live && isOpen && scheduled else { return }
        guard let inputBuffer, report.count <= inputCapacity else { return }
        for (i, byte) in report.enumerated() { inputBuffer[i] = byte }
        inputCallback?(inputContext, kIOReturnSuccess, nil, kIOHIDReportTypeInput,
                       UInt32(report[0]), inputBuffer, report.count)
    }

    func emitRemoval() {
        live = false
        services[service]?.live = false
        let watched = client ?? self
        if watched.scheduled { watched.removalCallback?(watched.removalContext, kIOReturnSuccess, nil) }
        if let manager, manager.isOpen && manager.scheduled {
            manager.removalCallback?(manager.removalContext, kIOReturnSuccess, nil, self)
        }
    }

    #if HAS_HID_CANCEL_DRAIN
    /// Snapshot a delivery already dequeued by the plugin. Unregistering cannot recall it,
    /// and the plugin still writes to the registered address before invoking the callback.
    func dequeuedCallbacks() -> (input: ([UInt8]) -> Void, removal: () -> Void) {
        let handle = client ?? self
        let input = handle.inputCallback!, context = handle.inputContext
        let removal = handle.removalCallback!, removalContext = handle.removalContext
        let buffer = handle.inputBuffer!, capacity = handle.inputCapacity
        return ({ report in
            precondition(!report.isEmpty && report.count <= capacity)
            for (i, byte) in report.enumerated() { buffer[i] = byte }
            input(context, kIOReturnSuccess, nil, kIOHIDReportTypeInput, UInt32(report[0]), buffer, report.count)
        }, { removal(removalContext, kIOReturnSuccess, nil) })
    }
    #endif
}
final class TestHIDManager {
    let independent: Bool
    var isOpen = false
    var scheduled = false
    var matchingCallback: TestDeviceCallback?
    var matchingContext: UnsafeMutableRawPointer?
    var removalCallback: TestDeviceCallback?
    var removalContext: UnsafeMutableRawPointer?
    var devices: [TestHIDDevice] = []

    init(options: IOOptionBits) {
        independent = options & IOHIDManagerOptions.independentDevices.rawValue != 0
    }

    // Legacy managers open and schedule matched devices themselves; independent
    // managers only enumerate. The production callback must do its own I/O setup.
    func emitMatch(_ device: TestHIDDevice) {
        precondition(isOpen && scheduled)
        devices.append(device)
        device.manager = self
        let result: IOReturn
        if independent { result = kIOReturnSuccess }
        else {
            result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
            device.scheduled = scheduled
        }
        matchingCallback?(matchingContext, result, nil, device)
    }
}

func log(_ line: String) { loggedLines.append(line); print(line) }
let IOHIDManagerCreate: (CFAllocator?, IOOptionBits) -> IOHIDManager = { _, options in TestHIDManager(options: options) }
func IOHIDManagerSetDeviceMatchingMultiple(_ manager: IOHIDManager, _ matching: CFArray?) {}
func IOHIDManagerSetDeviceMatching(_ manager: IOHIDManager, _ matching: CFDictionary?) {}
func IOHIDManagerCopyDevices(_ manager: IOHIDManager) -> CFSet? {
    diagnosticInventory.isEmpty ? nil : NSSet(array: diagnosticInventory) as CFSet
}
func IOHIDManagerRegisterDeviceMatchingCallback(_ manager: IOHIDManager, _ callback: TestDeviceCallback?, _ context: UnsafeMutableRawPointer?) {
    manager.matchingCallback = callback
    manager.matchingContext = context
}
func IOHIDManagerRegisterDeviceRemovalCallback(_ manager: IOHIDManager, _ callback: TestDeviceCallback?, _ context: UnsafeMutableRawPointer?) {
    manager.removalCallback = callback
    manager.removalContext = context
}
func IOHIDManagerScheduleWithRunLoop(_ manager: IOHIDManager, _ runLoop: CFRunLoop?, _ mode: CFString?) { manager.scheduled = true }
func IOHIDManagerUnscheduleFromRunLoop(_ manager: IOHIDManager, _ runLoop: CFRunLoop?, _ mode: CFString?) { manager.scheduled = false }
func IOHIDManagerOpen(_ manager: IOHIDManager, _ options: IOOptionBits) -> IOReturn {
    manager.isOpen = true
    return kIOReturnSuccess
}
@discardableResult
func IOHIDManagerClose(_ manager: IOHIDManager, _ options: IOOptionBits) -> IOReturn {
    if !manager.independent {
        for device in manager.devices { IOHIDDeviceClose(device, options) }
    }
    manager.isOpen = false
    return kIOReturnSuccess
}
func IOHIDRequestAccess(_ type: IOHIDRequestType) -> Bool { permissionRequests += 1; return false }
func IOHIDCheckAccess(_ type: IOHIDRequestType) -> IOHIDAccessType { kIOHIDAccessTypeDenied }
let IOHIDDeviceCreate: (CFAllocator?, io_service_t) -> IOHIDDevice? = { _, service in
    guard let physical = services[service], physical.live else { return nil }
    return physical.makeClient()
}
func IOHIDDeviceOpen(_ device: IOHIDDevice, _ options: IOOptionBits) -> IOReturn {
    let physical = device.physical
    physical.onOperation?("open")
    physical.openCalls += 1
    physical.openOptionLog.append(options)
    guard physical.live else { return kIOReturnNoDevice }
    guard physical.openResult == kIOReturnSuccess else { return physical.openResult }
    if options == IOOptionBits(kIOHIDOptionsTypeSeizeDevice), physical.seizeResult != kIOReturnSuccess {
        return physical.seizeResult
    }
    if options == IOOptionBits(kIOHIDOptionsTypeNone), physical.failSharedOpens > 0 {
        physical.failSharedOpens -= 1
        return kIOReturnBusy
    }
    device.isOpen = true
    return kIOReturnSuccess
}
@discardableResult
func IOHIDDeviceClose(_ device: IOHIDDevice, _ options: IOOptionBits) -> IOReturn {
    let physical = device.physical
    physical.onOperation?("close")
    physical.closeCalls += 1
    device.isOpen = false
    // The dispatch client's source and callback survive close/open. For saved revisions with
    // run-loop clients, also exercise their ability to restore a dropped schedule on reopen.
    if device.dispatchQueue == nil {
        device.scheduled = false
        device.inputCallback = nil
    }
    return kIOReturnSuccess
}
func IOHIDDeviceSetDispatchQueue(_ device: IOHIDDevice, _ queue: DispatchQueue) {
    precondition(device.dispatchQueue == nil)
    device.dispatchQueue = queue
}
func IOHIDDeviceSetCancelHandler(_ device: IOHIDDevice, _ handler: @escaping () -> Void) {
    device.cancelHandler = handler
}
func IOHIDDeviceActivate(_ device: IOHIDDevice) {
    precondition(device.dispatchQueue != nil && !device.cancelling)
    device.scheduled = true
}
func IOHIDDeviceCancel(_ device: IOHIDDevice) {
    precondition(device.scheduled && !device.cancelling)
    device.cancelling = true
    device.scheduled = false
    device.dispatchQueue!.async {
        device.cancelHandler!()
        device.cancelHandler = nil
    }
}
func IOHIDDeviceScheduleWithRunLoop(_ device: IOHIDDevice, _ runLoop: CFRunLoop?, _ mode: CFString?) { device.scheduled = true }
func IOHIDDeviceUnscheduleFromRunLoop(_ device: IOHIDDevice, _ runLoop: CFRunLoop?, _ mode: CFString?) { device.scheduled = false }
func IOHIDDeviceConformsTo(_ device: IOHIDDevice, _ page: UInt32, _ usage: UInt32) -> Bool {
    device.usagePage == page && device.usages.contains(usage)
}
func IOHIDDeviceCopyMatchingElements(_ device: IOHIDDevice, _ matching: CFDictionary?, _ options: IOOptionBits) -> CFArray? {
    device.elements as CFArray
}
func IOHIDElementGetReportID(_ element: IOHIDElement) -> UInt32 { element.reportID }
func IOHIDDeviceGetService(_ device: IOHIDDevice) -> io_service_t { device.service }
func IORegistryEntryGetRegistryEntryID(_ service: io_service_t, _ id: UnsafeMutablePointer<UInt64>) -> IOReturn {
    guard let device = services[service], device.live else { return kIOReturnBadArgument }
    id.pointee = device.id
    return kIOReturnSuccess
}
func IOHIDDeviceGetProperty(_ device: IOHIDDevice, _ key: CFString) -> CFTypeRef? {
    device.properties[key as String] as AnyObject?
}
func IOHIDDeviceRegisterRemovalCallback(_ device: IOHIDDevice, _ callback: IOHIDCallback?, _ context: UnsafeMutableRawPointer?) {
    device.removalCallback = callback
    device.removalContext = context
}
func IOHIDDeviceRegisterInputReportCallback(_ device: IOHIDDevice, _ report: UnsafeMutablePointer<UInt8>, _ size: CFIndex,
                                          _ callback: IOHIDReportCallback?, _ context: UnsafeMutableRawPointer?) {
    device.inputCallback = callback
    device.inputContext = context
    device.inputBuffer = report
    device.inputCapacity = size
}
func IOHIDDeviceGetReport(_ device: IOHIDDevice, _ type: IOHIDReportType, _ id: CFIndex,
                         _ report: UnsafeMutablePointer<UInt8>, _ size: UnsafeMutablePointer<CFIndex>) -> IOReturn {
    let physical = device.physical
    physical.onOperation?("get")
    physical.getRequests.append((type, id, size.pointee))
    guard physical.live && device.isOpen else { return kIOReturnNotOpen }
    let valveBLE = (device.properties[kIOHIDVendorIDKey] as? Int) == 0x28de
        && (device.properties[kIOHIDTransportKey] as? String) == kIOHIDTransportBluetoothLowEnergyValue
    if !valveBLE && type == kIOHIDReportTypeFeature && id == 32 && size.pointee != 64 { return kIOReturnTimeout }
    let count = valveBLE && type == kIOHIDReportTypeFeature ? 65 : (id == 9 ? 20 : 64)
    guard size.pointee >= count else { return kIOReturnNoSpace }
    for i in 0..<count { report[i] = i == 0 ? UInt8(id) : UInt8(i) }
    size.pointee = count
    return kIOReturnSuccess
}
func IOHIDDeviceSetReport(_ device: IOHIDDevice, _ type: IOHIDReportType, _ id: CFIndex,
                         _ report: UnsafePointer<UInt8>, _ size: CFIndex) -> IOReturn {
    let physical = device.physical
    physical.onOperation?("set")
    physical.setRequests.append((type, id, Array(UnsafeBufferPointer(start: report, count: size))))
    return physical.live && device.isOpen ? kIOReturnSuccess : kIOReturnNotOpen
}

extension HIDPassthrough {
    static func regressionTests() -> Int32 {
        var failures = 0
        var checks = 0
        func check(_ condition: Bool, _ name: String) {
            checks += 1
            print("\(condition ? "PASS" : "FAIL"): \(name)")
            if !condition { failures += 1 }
        }
        func get(_ hid: HIDPassthrough, _ device: Device, _ type: ReportType, _ id: UInt8) -> [UInt8]? {
            var completed = false
            var bytes: [UInt8]?
            hid.getReport(device, type: type, id: id) { result in
                if case .success(let data) = result { bytes = data }
                completed = true
            }
            let deadline = Date(timeIntervalSinceNow: 2)
            while !completed && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001)) }
            check(completed, "GET_REPORT completes on main queue")
            return bytes
        }

        let hid = HIDPassthrough()
        hid.matchSteamControllers = true
        precondition(hid.start())
        let usb = TestHIDDevice(id: 10)
        hid.manager!.emitMatch(usb)
        let first = hid.devices[0]
        let firmware = get(hid, first, .feature, 32)
        check(firmware?.count == 64 && firmware?.first == 32, "USB DualSense firmware read succeeds without global headroom")
        check(usb.getRequests.last?.2 == 64, "USB GET_REPORT retains descriptor-sized request")
        let owner = NSObject()
        var inputs = 0
        hid.activate(first, owner: owner) { _ in inputs += 1 }
        usb.emit([1, 0])
        check(inputs == 1, "initial controller forwards input")
        usb.emitRemoval()
        check(hid.devices.isEmpty, "removal survives failed registry lookup")
        hid.deactivate(first, owner: owner)

        let bluetooth = TestHIDDevice(id: 11, bluetooth: true)
        hid.manager!.emitMatch(bluetooth)
        check(hid.devices.count == 1 && hid.devices.first?.ref.physical === bluetooth, "USB to Bluetooth reconnect selects the live controller")
        let reconnected = hid.devices[0]
        let pairing = get(hid, reconnected, .feature, 9)
        check(pairing?.first == 9, "pairing request uses the reconnected device, not the dead USB ref")
        hid.activate(reconnected, owner: owner) { _ in inputs += 1 }
        bluetooth.emit([0x31, 0])
        check(inputs == 2, "reconnected device forwards input")
        _ = get(hid, reconnected, .input, 0x31)
        check(bluetooth.getRequests.last?.2 == 78, "Bluetooth DualSense input keeps descriptor size")

        let rematched = HIDPassthrough()
        precondition(rematched.start())
        let original = TestHIDDevice(id: 12, bluetooth: true)
        let alias = TestHIDDevice(id: 12, bluetooth: true)
        rematched.manager!.emitMatch(original)
        rematched.manager!.emitMatch(alias)
        rematched.manager!.emitMatch(alias)
        check(rematched.devices.count == 1 && rematched.devices.first?.ref.physical === original,
              "re-matching still de-duplicates registry identity and keeps the open ref")
        check(rematched.devices.first?.ref.removalCallback != nil && alias.removalCallback == nil,
              "re-matching retains the original device's removal notification")
        alias.live = false
        original.emitRemoval()
        check(rematched.devices.isEmpty, "retained device removal survives re-match and failed registry lookup")
        rematched.removed(original)
        check(rematched.devices.isEmpty, "duplicate removal is harmless")
        hid.deactivate(reconnected, owner: owner)

        let ble = TestHIDDevice(id: 20, bluetooth: true, valve: true)
        hid.manager!.emitMatch(ble)
        let valve = hid.devices.last!
        check(HIDPassthrough.isSteamController(valve), "Valve BLE is matched once Steam Controllers are enabled")
        let feature = get(hid, valve, .feature, 1)
        check(feature?.count == 65 && feature?.first == 1, "BLE Steam Controller keeps the 65-byte feature fix")
        check(ble.getRequests.last?.2 == 128, "BLE Steam Controller feature requests keep headroom")
        _ = get(hid, valve, .input, 1)
        check(ble.getRequests.last?.2 == 64, "BLE input requests are not enlarged")

        let usbWired = TestHIDDevice(id: 23, valve: true, product: 0x1302)
        hid.manager!.emitMatch(usbWired)
        let wired = hid.devices.last!
        check(HIDPassthrough.isSteamController(wired) && wired.puckSlot == nil
              && wired.identity.product == HIDPassthrough.wiredSteamController
              && wired.identity.bus == HIDPassthrough.busUSB,
              "USB-wired Steam Controller (28de:1302) is matched and passed through as itself")
        _ = get(hid, wired, .feature, 1)
        check(usbWired.getRequests.last?.2 == 64, "USB-wired Steam Controller feature requests stay at descriptor size")

        let puck = TestHIDDevice(id: 21, valve: true, puckSlot: 2)
        hid.manager!.emitMatch(puck)
        let slot = hid.devices.last!
        _ = get(hid, slot, .feature, 1)
        check(puck.getRequests.last?.2 == 64, "USB Puck requests are not enlarged")
        var movedInputs = 0
        let secondOwner = NSObject()
        hid.activate(slot, owner: owner) { _ in movedInputs += 100 }
        hid.activate(slot, owner: secondOwner) { _ in movedInputs += 1 }
        hid.deactivate(slot, owner: owner)
        puck.emit([0x42, 0])
        check(movedInputs == 1, "moving a Steam Controller preserves the new player's input handler")
        hid.deactivate(slot, owner: secondOwner)
        puck.emit([0x42, 0])
        check(movedInputs == 1, "deactivating the current player stops forwarding")
        check(HIDPassthrough.isLiveSteamController(slot), "state report 0x42 makes a Puck slot live")
        let lizard = TestHIDDevice(id: 22, valve: true, puckSlot: 3)
        hid.manager!.emitMatch(lizard)
        let lizardSlot = hid.devices.last!
        check(!HIDPassthrough.isLiveSteamController(lizardSlot), "Puck slot without state is not live")
        lizard.emit([0x40, 0, 0, 0, 0, 0])
        check(!HIDPassthrough.isLiveSteamController(lizardSlot),
              "lizard report does not keep a Gaming Mode Puck slot alive")
        hid.desktopFocus = true
        lizard.emit([0x40, 0, 0, 0, 0, 0])
        check(HIDPassthrough.isLiveSteamController(lizardSlot),
              "Desktop Mode lizard report keeps the Puck slot alive")
        hid.stopPuckTimer()
        var livenessChanges = 0
        hid.onChange = { livenessChanges += 1 }
        // Same-file access ages the production monotonic timestamp without sleeping.
        lizardSlot.lastState = ProcessInfo.processInfo.systemUptime - 2.1
        check(lizardSlot.live, "Desktop Mode Puck slot stays live after more than 2 seconds")
        let desktopDiagnostics = hid.diagnosticLines().joined(separator: "\n")
        check(desktopDiagnostics.contains("desktopFocus=true")
              && desktopDiagnostics.contains("Puck slot=3 live=true state age="),
              "HID diagnostics expose Desktop focus and each Puck slot's liveness/age")
        lizardSlot.lastState = ProcessInfo.processInfo.systemUptime - 30.1
        check(!lizardSlot.live, "Desktop Mode Puck slot expires after more than 30 seconds")
        lizard.emit([0x40, 0, 0, 0, 0, 0])
        lizardSlot.lastState = ProcessInfo.processInfo.systemUptime - 2.1
        let changesBeforeSteam = livenessChanges
        hid.desktopFocus = false
        check(!lizardSlot.live && livenessChanges == changesBeforeSteam + 1,
              "desktop to Steam focus immediately drops a lizard-only slot older than 2 seconds")
        let changesBeforeDesktop = livenessChanges
        hid.desktopFocus = true
        check(!lizardSlot.live && lizardSlot.lastState == nil
              && livenessChanges == changesBeforeDesktop + 1,
              "Steam to desktop focus does not resurrect an expired lizard-only slot")
        let expiredDiagnostics = hid.diagnosticLines().joined(separator: "\n")
        check(expiredDiagnostics.contains("Puck slot=3 live=false state age=none"),
              "HID diagnostics distinguish a slot with no liveness timestamp")
        for reportID: UInt8 in [0x42, 0x45, 0x47] {
            hid.desktopFocus = false
            puck.emit([reportID, 0])
            hid.desktopFocus = true
            check(slot.live, "Steam to desktop focus preserves fresh state report \(reportID)")
            hid.desktopFocus = false
            slot.lastState = ProcessInfo.processInfo.systemUptime - 2.1
            check(!slot.live, "Gaming Mode state report \(reportID) expires after 2 seconds")
            hid.desktopFocus = true
            check(!slot.live && slot.lastState == nil,
                  "Steam to desktop focus does not resurrect expired state report \(reportID)")
        }
        for desktop in [false, true] {
            hid.desktopFocus = desktop
            let mode = desktop ? "Desktop" : "Gaming"
            slot.lastState = nil
            puck.emit([0x43, 0])
            check(slot.live == desktop, "\(mode) Mode battery liveness follows the focus policy")
            for reportID: UInt8 in [0x79, 0x46] {
                slot.lastState = nil
                let changesBeforeStatus = livenessChanges
                puck.emit([reportID, 2]) // SDL's Connect status, not controller input.
                check(!slot.live && slot.lastState == nil && livenessChanges == changesBeforeStatus,
                      "\(mode) Mode wireless status \(reportID) does not activate an empty slot")
                puck.emit([reportID]) // No state byte: cannot be a Disconnect.
                check(slot.lastState == nil && livenessChanges == changesBeforeStatus,
                      "\(mode) Mode truncated wireless status \(reportID) does not change liveness")
                puck.emit([0x42, 0])
                let lastState = slot.lastState
                let changesBeforeConnect = livenessChanges
                puck.emit([reportID, 2, 1]) // State is byte 1, not a later payload byte.
                check(slot.live && slot.lastState == lastState && livenessChanges == changesBeforeConnect,
                      "\(mode) Mode non-disconnect status \(reportID) does not refresh or clear state")
                let expired = ProcessInfo.processInfo.systemUptime - (desktop ? 30.1 : 2.1)
                slot.lastState = expired
                puck.emit([reportID, 2])
                check(!slot.live && slot.lastState == expired && livenessChanges == changesBeforeConnect,
                      "\(mode) Mode non-disconnect status \(reportID) cannot keep an expired slot alive")
                puck.emit([0x42, 0])
                let changesBeforeDisconnect = livenessChanges
                puck.emit([reportID, 1])
                check(!slot.live && slot.lastState == nil && livenessChanges == changesBeforeDisconnect + 1,
                      "\(mode) Mode Disconnect \(reportID) clears the slot and notifies immediately")
                hid.desktopFocus = !desktop
                check(!slot.live, "Disconnect \(reportID) stays dead after leaving \(mode) Mode")
                hid.desktopFocus = desktop
            }
        }
        hid.desktopFocus = false
        hid.onChange = nil
        print("Original regressions: \(checks) checks, \(failures) failures")

        #if HAS_INDEPENDENT_DEVICES
        check(hid.manager!.independent, "manager enumerates in independent-devices mode")
        check(bluetooth.isOpen && bluetooth.scheduled && bluetooth.openCalls == 1,
              "accepted device is explicitly opened and scheduled once")
        check(original.closeCalls == 1 && !original.isOpen && !original.scheduled && alias.openCalls == 0,
              "removal closes and unschedules the retained ref; re-matches never open aliases")

        let deniedHID = HIDPassthrough()
        precondition(deniedHID.start())
        let denied = TestHIDDevice(id: 30)
        denied.openResult = kIOReturnNotPermitted
        let requestsBefore = permissionRequests
        deniedHID.manager!.emitMatch(denied)
        check(deniedHID.devices.isEmpty && denied.openCalls == 1 && !denied.isOpen
              && !denied.scheduled && denied.inputCallback == nil,
              "NotPermitted device open never adds, schedules or passes through the device")
        check(permissionRequests == requestsBefore + 1, "denied device open requests Input Monitoring")
        let failedMatch = TestHIDDevice(id: 31)
        deniedHID.added(failedMatch, result: kIOReturnError)
        check(failedMatch.openCalls == 0 && deniedHID.devices.isEmpty,
              "failed matching callback is not retried as a successful device open")
        let invalid = TestHIDDevice(id: 32)
        invalid.properties[kIOHIDReportDescriptorKey] = Data()
        deniedHID.manager!.emitMatch(invalid)
        check(invalid.openCalls == 1 && invalid.closeCalls == 1 && !invalid.isOpen,
              "device rejected after open is closed without scheduling")

        let owned = TestHIDDevice(id: 33)
        autoreleasepool {
            let lifecycle = HIDPassthrough()
            precondition(lifecycle.start())
            lifecycle.manager!.emitMatch(owned)
            var delivered = 0
            if let device = lifecycle.devices.first {
                lifecycle.activate(device, owner: owner) { _ in delivered += 1 }
            }
            IOHIDManagerClose(lifecycle.manager!, IOOptionBits(kIOHIDOptionsTypeNone))
            owned.emit([1, 0])
            check(owned.isOpen && delivered == 1, "closing independent manager leaves device I/O owned by Device")
            owned.emitRemoval()
            check(lifecycle.devices.isEmpty, "independent device removal works after manager close")
        }
        check(owned.closeCalls == 1 && !owned.isOpen && !owned.scheduled,
              "released Device closes and unschedules its own I/O")
        #if HAS_HID_CANCEL_DRAIN
        let abandoned = TestHIDDevice(id: 34)
        autoreleasepool {
            let lifecycle = HIDPassthrough()
            precondition(lifecycle.start())
            lifecycle.manager!.emitMatch(abandoned)
        }
        check(abandoned.closeCalls == 1 && !abandoned.isOpen && !abandoned.scheduled,
              "teardown closes an active route without waiting for physical removal")
        #endif
        #endif

        #if HAS_GENERIC_HID
        let genericHID = HIDPassthrough()
        genericHID.matchGenericControllers = true
        precondition(genericHID.start())
        func generic(_ id: UInt64, usage: UInt32 = 5, bluetooth: Bool = false) -> TestHIDDevice {
            let device = TestHIDDevice(id: id, bluetooth: bluetooth)
            device.properties[kIOHIDVendorIDKey] = 0x1234
            device.properties[kIOHIDProductIDKey] = 0x5678
            device.usages = [usage]
            var descriptor = device.properties[kIOHIDReportDescriptorKey] as! Data
            descriptor[3] = UInt8(usage)
            device.properties[kIOHIDReportDescriptorKey] = descriptor
            return device
        }
        let supported = generic(40)
        supported.gameControllerSupported = true
        #if HAS_GAMECONTROLLER_OWNERSHIP
        supported.properties[kIOHIDVendorIDKey] = 0x2ca3
        supported.properties[kIOHIDProductIDKey] = 0x1020
        supported.properties[kIOHIDProductKey] = "C5"
        supported.properties[kIOHIDManufacturerKey] = "DJI"
        #endif
        genericHID.manager!.emitMatch(supported)
        genericHID.manager!.emitMatch(supported)
        #if HAS_GAMECONTROLLER_OWNERSHIP
        check(genericHID.devices.isEmpty && supported.openCalls == 0 && supported.supportQueries == 1
              && !supported.scheduled,
              "advertised support without publication holds HID unopened; support cached on re-match")
        let early = generic(44)
        early.gameControllerSupported = true
        early.properties[kIOHIDProductKey] = "Early Pad"
        genericHID.manager!.emitMatch(early)
        GCController.published = [GCController(vendorName: "Xbox Wireless Controller", productCategory: "Xbox One")]
        genericHID.gameControllersChanged()
        check(supported.openCalls == 0 && early.openCalls == 0,
              "unrelated published controller does not end another HID's grace period")
        let earlyController = GCController(vendorName: "  EARLY \n PAD ")
        GCController.published.append(earlyController)
        genericHID.gameControllersChanged()
        check(early.openCalls == 0 && !early.scheduled && genericHID.genericDevices[early.id]?.ownership == .gameController,
              "matching controller published within grace excludes generic HID without opening")
        let removedPending = generic(45)
        removedPending.gameControllerSupported = true
        genericHID.manager!.emitMatch(removedPending)
        removedPending.emitRemoval()
        check(genericHID.genericDevices[removedPending.id] == nil && removedPending.openCalls == 0,
              "manager removal forgets unopened pending HID without querying dead registry")

        let specialHID = HIDPassthrough()
        specialHID.matchSteamControllers = true
        specialHID.matchGenericControllers = true
        precondition(specialHID.start())
        let specialSony = TestHIDDevice(id: 46)
        let specialValve = TestHIDDevice(id: 47, bluetooth: true, valve: true)
        specialSony.gameControllerSupported = true
        specialValve.gameControllerSupported = true
        specialHID.manager!.emitMatch(specialSony)
        specialHID.manager!.emitMatch(specialValve)
        specialHID.gameControllersChanged()
        check(specialHID.devices.count == 2 && specialHID.devices.allSatisfy { !$0.generic }
              && specialSony.openCalls == 1 && specialValve.openCalls == 1
              && specialSony.supportQueries == 0 && specialValve.supportQueries == 0,
              "DualSense and Valve retain immediate special routes despite advertised support and GC changes")
        #else
        check(genericHID.devices.isEmpty && supported.openCalls == 0 && supported.supportQueries == 1,
              "GameController-supported gamepad is excluded before open; support is cached on re-match")
        #endif
        let multiAxis = generic(41, usage: 8)
        genericHID.manager!.emitMatch(multiAxis)
        check(genericHID.devices.isEmpty && multiAxis.openCalls == 0,
              "non-gamepad/joystick usage is excluded before open")
        let numbered = generic(42, usage: 4)
        genericHID.manager!.emitMatch(numbered)
        check(genericHID.devices.first?.ref.physical === numbered && genericHID.devices.first?.generic == true,
              "unsupported generic joystick takes the raw HID path")

        func set(_ device: Device, _ type: ReportType, _ bytes: [UInt8]) {
            var result: IOReturn?
            genericHID.setReport(device, type: type, data: bytes) { result = $0 }
            let deadline = Date(timeIntervalSinceNow: 2)
            while result == nil && Date() < deadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001)) }
            check(result == kIOReturnSuccess, "SET_REPORT completes successfully on main queue")
        }
        if let device = genericHID.devices.first {
            set(device, .output, [0x81, 0x55])
            check(numbered.setRequests.last?.1 == 0x81 && numbered.setRequests.last?.2 == [0x81, 0x55],
                  "input-only report IDs apply device-wide to undeclared output reports")
            set(device, .feature, [0x82, 0x66])
            check(numbered.setRequests.last?.1 == 0x82 && numbered.setRequests.last?.2 == [0x82, 0x66],
                  "input-only report IDs apply device-wide to undeclared feature reports")
        }
        let unnumbered = generic(43)
        unnumbered.elements = []
        unnumbered.properties[kIOHIDReportDescriptorKey] = Data([0x05, 0x01, 0x09, 0x05, 0xa1, 0x01,
                                                               0x75, 0x08, 0x95, 0x40, 0x81, 0x02, 0xc0])
        genericHID.manager!.emitMatch(unnumbered)
        check(genericHID.devices.last?.ref.physical === unnumbered, "unsupported generic gamepad takes the raw HID path")
        if let device = genericHID.devices.last, device.ref.physical === unnumbered {
            set(device, .output, [0x81, 0x55])
            check(unnumbered.setRequests.last?.1 == 0 && unnumbered.setRequests.last?.2 == [0x81, 0x55],
                  "unnumbered output uses report ID zero without stripping payload")
        }
        #if HAS_GAMECONTROLLER_OWNERSHIP
        #if HAS_HID_CANCEL_DRAIN
        let joyHID = HIDPassthrough()
        joyHID.matchGenericControllers = true
        precondition(joyHID.start())
        let left = generic(110, bluetooth: true), right = generic(111, bluetooth: true)
        for (device, product, side) in [(left, 0x2006, "L"), (right, 0x2007, "R")] {
            device.properties[kIOHIDVendorIDKey] = 0x057e
            device.properties[kIOHIDProductIDKey] = product
            device.properties[kIOHIDProductKey] = "Joy-Con (\(side))"
            device.gameControllerSupported = true
            joyHID.manager!.emitMatch(device)
        }
        check(joyHID.devices.isEmpty && left.openCalls == 0 && right.openCalls == 0,
              "unpublished Joy-Cons wait unopened for the GameController routing grace period")
        #endif
        // Exercise the real production timer, not an artificial supportsHIDDevice override.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: GenericHIDRouting.publicationGrace + 0.1))
        #if HAS_HID_CANCEL_DRAIN
        if var previous = joyHID.devices.first(where: { $0.registryID == left.id }),
           let rightRoute = joyHID.devices.first(where: { $0.registryID == right.id }) {
            weak var draining = previous
            weak var drainingRef = previous.ref
            let late = left.dequeuedCallbacks()
            var oldInputs = 0, rightInputs = 0
            joyHID.activate(previous, owner: owner) { _ in oldInputs += 1 }
            joyHID.activate(rightRoute, owner: owner) { _ in rightInputs += 1 }
            left.emit([1, 0])

            let joyGC = GCController(vendorName: "Joy-Con (L)")
            GCController.published.append(joyGC)
            joyHID.gameControllersChanged()
            right.emit([1, 0])
            check(left.closeCalls == 1 && !left.isOpen && joyHID.devices.count == 1
                  && joyHID.devices.first === rightRoute && rightInputs == 1,
                  "publishing one Joy-Con closes its old I/O immediately, even while the old route is retained")

            GCController.published.removeAll { $0 === joyGC }
            joyHID.gameControllersChanged()
            if let next = joyHID.devices.first(where: { $0.registryID == left.id }) {
                var oldGetError: IOReturn?, oldSetResult: IOReturn?
                joyHID.getReport(previous, type: .feature, id: 1) {
                    if case .failure(let error) = $0 { oldGetError = error.code }
                }
                joyHID.setReport(previous, type: .output, data: [1, 0]) { oldSetResult = $0 }
                previous = next  // only IOKit's drain may keep the old route and buffer alive now
                var received: [UInt8] = []
                joyHID.activate(next, owner: owner) { received = Array($0) }
                left.emit([1, 0xa5])
                check(draining != nil && drainingRef != nil && drainingRef !== next.ref,
                      "the old client and its buffer stay alive through cancellation as the next route uses a fresh client")
                late.input([1, 0xde])
                late.removal()
                check(oldInputs == 1 && received == [1, 0xa5] && joyHID.devices.contains { $0 === next }
                      && next.inputBuffer[1] == 0xa5,
                      "dequeued input and removal from the old Joy-Con route neither overwrite nor detach the new route")

                let deadline = Date(timeIntervalSinceNow: 1)
                while (draining != nil || drainingRef != nil || oldGetError == nil || oldSetResult == nil) && Date() < deadline {
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
                }
                check(draining == nil && drainingRef == nil, "the cancelled route and its private client are released")
                check(oldGetError == kIOReturnNotOpen && oldSetResult == kIOReturnNotOpen
                      && left.getRequests.isEmpty && left.setRequests.isEmpty,
                      "stale guest requests are rejected without reaching the reopened Joy-Con")
            } else {
                check(false, "Joy-Con returns to raw HID after its GC publication disappears")
            }

            // The manager's replacement discovery ref must also forget a GC-owned candidate.
            joyHID.matchSteamControllers = true
            let rightAlias = TestHIDDevice(id: right.id, aliasOf: right)
            joyHID.manager!.emitMatch(rightAlias)
            GCController.published.append(GCController(vendorName: "Joy-Con (R)"))
            joyHID.gameControllersChanged()
            rightAlias.emitRemoval()
            check(joyHID.genericDevices[right.id] == nil && right.closeCalls == 1,
                  "a rematched manager removal forgets the unopened Joy-Con candidate")
            GCController.published.removeLast()
        } else {
            check(false, "both Joy-Cons are offered to raw HID after the grace period")
        }
        #endif
        check(genericHID.devices.contains { $0.ref.physical === supported } && supported.openCalls == 1,
              "advertised support with no matching published controller accepts HID after real grace timer")
        check(early.openCalls == 0 && !genericHID.devices.contains { $0.ref.physical === early },
              "controller published during grace remains excluded after timer expiry")
        check(removedPending.openCalls == 0, "removed pending device is not opened at grace expiry")
        var lateInputs = 0
        if let device = genericHID.devices.first(where: { $0.ref.physical === supported }) {
            genericHID.activate(device, owner: owner) { _ in lateInputs += 1 }
        }
        supported.emit([1, 0])
        check(lateInputs == 1, "accepted supported HID forwards input before GC publication")
        let lateController = GCController(vendorName: " dJi  C5 ")
        GCController.published.append(lateController)
        genericHID.gameControllersChanged()
        supported.emit([1, 0])
        check(!genericHID.devices.contains { $0.ref.physical === supported } && !supported.isOpen
              && !supported.scheduled && lateInputs == 1,
              "late matching GC publication releases generic HID and stops duplicate input")
        GCController.published.removeAll { $0 === lateController }
        genericHID.gameControllersChanged()
        check(genericHID.devices.contains { $0.ref.physical === supported } && supported.openCalls == 2,
              "GC disappearance re-offers the retained HID without a fresh match")
        GCController.published.append(lateController)
        genericHID.gameControllersChanged()
        let decisionsBefore = loggedLines.filter { $0.contains("2ca3:1020 C5:") }.count
        genericHID.gameControllersChanged()
        genericHID.manager!.emitMatch(supported)
        check(decisionsBefore == 5 && loggedLines.filter { $0.contains("2ca3:1020 C5:") }.count == decisionsBefore,
              "one VID:PID/product ownership log per transition, no repeated GC/rematch spam")
        early.emitRemoval()
        check(genericHID.genericDevices[early.id] == nil && early.openCalls == 0,
              "manager removal forgets GC-owned unopened device")
        let publishedBeforeEmptyTest = GCController.published
        GCController.published = []
        let emptyGCHID = HIDPassthrough()
        emptyGCHID.matchGenericControllers = true
        precondition(emptyGCHID.start())
        let unpublished = generic(48)
        unpublished.gameControllerSupported = true
        emptyGCHID.manager!.emitMatch(unpublished)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: GenericHIDRouting.publicationGrace + 0.1))
        check(GCController.controllers().isEmpty && emptyGCHID.devices.first?.ref.physical === unpublished
              && unpublished.openCalls == 1,
              "supportsHIDDevice=true with zero published controllers accepts HID after grace")
        GCController.published = publishedBeforeEmptyTest
        #endif
        #endif
        #if HAS_HID_DIAGNOSTICS
        let unseen = generic(50, usage: 8)
        unseen.properties[kIOHIDProductKey] = "Horizon SLT6"
        unseen.properties[kIOHIDVendorIDKey] = 0x35cf
        unseen.properties[kIOHIDProductIDKey] = 0x04fb
        unseen.properties[kIOHIDPrimaryUsagePageKey] = 1
        unseen.properties[kIOHIDPrimaryUsageKey] = 8
        let keyboard = generic(51, usage: 6)
        keyboard.properties[kIOHIDProductKey] = "Keyboard"
        diagnosticInventory = [unseen, keyboard, supported, numbered]
        let supportedOpensBeforeCensus = supported.openCalls
        let census = genericHID.diagnosticLines().joined(separator: "\n")
        check(census.contains("35cf:04fb") && census.contains("Horizon SLT6")
              && census.contains("primary=1/8") && census.contains("excluded usage"),
              "inventory exposes controllers excluded by usage matching (STEAMAC-8V)")
        #if HAS_GAMECONTROLLER_OWNERSHIP
        check(census.contains("GameController-owned (matching published controller)"),
              "inventory requires matching published controller, not advertised HID support")
        #else
        check(census.contains("GameController-supported"), "inventory distinguishes GameController filtering")
        #endif
        check(census.contains("passed through"), "inventory identifies active raw HID routes")
        check(unseen.openCalls == 0 && keyboard.openCalls == 0 && supported.openCalls == supportedOpensBeforeCensus
              && !unseen.scheduled && !keyboard.scheduled && permissionRequests == requestsBefore + 1,
              "diagnostic census never opens or schedules excluded devices or requests access")
        check(keyboard.supportQueries == 0, "diagnostics do not probe GameController support for keyboards")
        diagnosticInventory = []
        check(genericHID.diagnosticLines().contains(where: { $0.contains("no HID devices") }),
              "empty inventory is explicit")

        func dualSenseReport(bluetooth: Bool) -> [UInt8] {
            var report = [UInt8](repeating: 0, count: bluetooth ? 78 : 64)
            report[0] = bluetooth ? 0x31 : 1
            let base = bluetooth ? 2 : 1
            for (i, byte): (Int, UInt8) in [128, 127, 129, 126, 0, 255].enumerated() { report[base + i] = byte }
            report[base + 15] = 0xff; report[base + 16] = 0xff // gyro x = -1, little endian
            report[base + 21] = 0x00; report[base + 22] = 0xe0 // accel x = -8192
            report[base + 32] = 0 // first contact active at (0x345, 0x678)
            report[base + 33] = 0x45; report[base + 34] = 0x83; report[base + 35] = 0x67
            report[base + 36] = 0x80 // second contact inactive; coordinates must not be interpreted
            return report
        }
        for bluetooth in [false, true] {
            let report = dualSenseReport(bluetooth: bluetooth)
            let decoded = report.withUnsafeBufferPointer { HIDPassthrough.dualSenseDiagnostic($0, bus: bluetooth ? busBluetooth : busUSB) }
            check(decoded?.contains("sticks L=128,127 R=129,126") == true
                  && decoded?.contains("triggers=0,255") == true
                  && decoded?.contains("gyro=-1,0,0") == true
                  && decoded?.contains("accel=-8192,0,0") == true
                  && decoded?.contains("touch0=837,1656") == true
                  && decoded?.contains("touch1=inactive") == true,
                  "\(bluetooth ? "Bluetooth" : "USB") DualSense diagnostics separate sticks, sensors and touches (STEAMAC-8R)")
            let truncated = Array(report.dropLast())
            check(truncated.withUnsafeBufferPointer { HIDPassthrough.dualSenseDiagnostic($0, bus: bluetooth ? busBluetooth : busUSB) } == nil,
                  "truncated DualSense report is not decoded")
        }
        let snapshot = dualSenseReport(bluetooth: true)
        bluetooth.emit(snapshot)
        let lines = hid.diagnosticLines().joined(separator: "\n")
        check(lines.contains("sticks L=128,127 R=129,126") && lines.contains("age="),
              "diagnostic report reads the latest callback buffer and its age")
        check(inputs == 2, "diagnostics do not reactivate a deactivated input route")
        #elseif HAS_GENERIC_HID
        check(false, "HID discovery and DualSense axis diagnostics present (STEAMAC-8V/8R)")
        #endif
        #if HAS_INPUT_MONITORING_WARNING
        let warningHID = HIDPassthrough()
        warningHID.matchSteamControllers = true
        var permissionChanges: [Bool] = []
        warningHID.onPermissionNeededChange = { permissionChanges.append($0) }
        warningHID.awaitPermission()
        check(warningHID.needsInputMonitoring && warningHID.waitingForPermission,
              "permission denial publishes warning and polls for a grant")
        warningHID.matchGenericControllers = true
        warningHID.matchSteamControllers = false
        check(warningHID.needsInputMonitoring, "generic matching keeps the composite-controller warning")
        let permissionTimer = warningHID.permissionTimer
        warningHID.matchGenericControllers = false
        check(!warningHID.needsInputMonitoring && !warningHID.waitingForPermission
              && warningHID.permissionTimer == nil && permissionTimer?.isValid == false,
              "disabling permission-requiring matching clears warning and stops polling even before start")
        check(permissionChanges == [true, false], "permission warning changes propagate to Settings")
        warningHID.matchSteamControllers = true
        warningHID.recreatedAfterGrant = true
        warningHID.awaitPermission()
        check(warningHID.needsInputMonitoring && warningHID.permissionTimer == nil
              && !warningHID.waitingForPermission,
              "second denial after grant retains warning without promising another automatic reopen")
        warningHID.matchSteamControllers = false
        #endif
        #if HAS_USB_STANDIN
        check(HIDPassthrough.isUSBSteamController(wired) && !HIDPassthrough.isUSBSteamController(valve)
              && !HIDPassthrough.isUSBSteamController(slot),
              "stand-in ownership requires physical USB 1302, never BLE or Puck's guest identity")
        check(SteamControllerRouting.selfCheck().isEmpty, "scoped stand-in suppression and stable player handoff")
        #endif
        #if HAS_STANDIN_WAKE
        let wakePad = GameController.GCController.withExtendedGamepad().extendedGamepad!
        var wakes = 0
        StandInWake.observe(wakePad) { wakes += 1 }
        wakePad.buttonA.pressedChangedHandler?(wakePad.buttonA, 0, false)
        check(wakes == 0 && wakePad.leftTrigger.pressedChangedHandler == nil
              && wakePad.dpad.up.pressedChangedHandler == nil,
              "suppressed stand-in releases, triggers and D-pad do not wake the guest")
        wakePad.buttonA.pressedChangedHandler?(wakePad.buttonA, 1, true)
        check(wakes == 1, "a suppressed stand-in (Puck or USB) can wake a sleeping guest via GameController")
        StandInWake.observe(wakePad, onPress: nil)
        check(wakePad.buttonA.pressedChangedHandler == nil, "discard wake handler when no longer suspended")
        #endif
        #if HAS_HID_DIAGNOSTICS
        diagnosticInventory = [usbWired]
        let usbInventory = hid.diagnosticLines().joined(separator: "\n")
        check(usbInventory.contains("28de:1302") && usbInventory.contains("passed through")
              && usbWired.supportQueries == 0, "USB 1302 diagnostics use the known Valve path, not generic GC ownership")
        diagnosticInventory = []
        #endif
        #if HAS_SEIZE
        // Exclusive only while a USB Steam Controller (cable or Puck slot) is passed through and the VM runs.
        let seize = IOOptionBits(kIOHIDOptionsTypeSeizeDevice), shared = IOOptionBits(kIOHIDOptionsTypeNone)
        func settle() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        let seizeHID = HIDPassthrough()
        seizeHID.matchSteamControllers = true
        precondition(seizeHID.start())
        let seizeOwner = NSObject(), otherOwner = NSObject()
        var seizedInputs = 0
        let seizeUSB = TestHIDDevice(id: 70, valve: true, product: 0x1302)
        let seizeBLE = TestHIDDevice(id: 71, bluetooth: true, valve: true, product: 0x1303)
        let seizePuck = TestHIDDevice(id: 72, valve: true, puckSlot: 2)
        let seizeDualSense = TestHIDDevice(id: 73)
        for device in [seizeUSB, seizeBLE, seizePuck, seizeDualSense] { seizeHID.manager!.emitMatch(device) }
        let seizeDevices = seizeHID.devices
        check(seizeDevices.count == 4 && [seizeUSB, seizeBLE, seizePuck, seizeDualSense].allSatisfy { $0.openOptionLog == [shared] },
              "devices are opened shared until they are passed through")
        seizeHID.activate(seizeDevices[0], owner: seizeOwner) { _ in seizedInputs += 1 }
        seizeHID.activate(seizeDevices[1], owner: seizeOwner) { _ in seizedInputs += 1 }
        seizeHID.activate(seizeDevices[2], owner: seizeOwner) { _ in seizedInputs += 1 }
        seizeHID.activate(seizeDevices[3], owner: seizeOwner) { _ in seizedInputs += 1 }
        check(seizeUSB.openOptionLog == [shared], "activation reopens only after the current turn")
        settle()
        check(seizeUSB.lastOpenOptions == seize && seizePuck.lastOpenOptions == seize,
              "passed-through USB Steam Controllers and Puck slots are opened with SeizeDevice")
        check(seizeBLE.openOptionLog == [shared] && seizeDualSense.openOptionLog == [shared],
              "BLE Steam Controllers and DualSenses stay shared")
        seizeUSB.emit([0x42, 1])
        check(seizedInputs == 1, "input still reaches the guest after the exclusive reopen")
        seizeHID.vmPaused = true
        check(seizeUSB.lastOpenOptions == shared && seizePuck.lastOpenOptions == shared,
              "a paused VM releases the exclusive open at once")
        seizePuck.emit([0x42, 1])
        check(seizedInputs == 2, "reports keep arriving after the shared reopen")
        seizeHID.vmPaused = false
        check(seizeUSB.lastOpenOptions == seize && seizePuck.lastOpenOptions == seize, "a running VM seizes again")
        let reopens = seizeUSB.openCalls
        seizeHID.deactivate(seizeDevices[0], owner: otherOwner)
        settle()
        check(seizeUSB.openCalls == reopens && seizeUSB.lastOpenOptions == seize,
              "deactivation by a slot that no longer owns the device changes nothing")
        seizeHID.deactivate(seizeDevices[0], owner: seizeOwner)
        seizeHID.activate(seizeDevices[0], owner: otherOwner) { _ in seizedInputs += 1 }
        settle()
        check(seizeUSB.openCalls == reopens && seizeUSB.lastOpenOptions == seize,
              "a device moving between players is not reopened in between")
        seizeHID.deactivate(seizeDevices[0], owner: otherOwner)
        settle()
        check(seizeUSB.lastOpenOptions == shared, "a released Steam Controller goes back to the shared open")
        let refused = TestHIDDevice(id: 74, valve: true, product: 0x1302)
        refused.properties[kIOHIDPrimaryUsagePageKey] = 1
        refused.properties[kIOHIDPrimaryUsageKey] = 6
        refused.seizeResult = kIOReturnNotPrivileged
        seizeHID.manager!.emitMatch(refused)
        let refusedDevice = seizeHID.devices.last!
        seizeHID.activate(refusedDevice, owner: seizeOwner) { _ in seizedInputs += 1 }
        settle()
        check(refused.openOptionLog == [shared, seize, shared] && refused.isOpen,
              "a refused exclusive open falls back to a shared open")
        refused.emit([0x42, 1])
        check(seizedInputs == 3, "a controller that could not be seized still passes through")
        seizeHID.vmPaused = true
        seizeHID.vmPaused = false
        settle()
        check(refused.openOptionLog == [shared, seize, shared], "a refused seize is not retried on every pause")
        check(seizeHID.diagnosticLines().joined(separator: "\n").contains("exclusive"),
              "diagnostics show the exclusive open")
        #if HAS_SEIZE_REVIEW
        let state = seizeHID.diagnosticLines()
        check(state.contains { $0.hasPrefix("HID 28de:1304 ") && $0.contains("exclusive, Puck slot=2") }
              && state.contains { $0.hasPrefix("HID 28de:1302 ") && $0.contains("registry=74, forwarding, shared") },
              "pad state displays physical Puck ID and the actual per-device open mode")
        check(loggedLines.contains { $0.hasPrefix("hid passthrough: 28de:1304 ")
                                     && $0.contains("opened exclusively (passing through; Puck slot 2)") }
              && loggedLines.contains { $0.hasPrefix("hid passthrough: 28de:1302 ")
                                        && $0.contains("opened shared (VM paused)") }
              && loggedLines.contains { $0.hasPrefix("hid passthrough: 28de:1302 ")
                                        && $0.contains("cannot be opened exclusively (IOReturn 0xe00002c1, primary=1/6)") },
              "transitions log physical identity, reason, and raw IOReturn and primary usage on refusal")

        seizeHID.activate(seizeDevices[0], owner: seizeOwner) { _ in seizedInputs += 1 }
        settle()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var operations: [String] = []
        seizeUSB.onOperation = { operation in
            lock.lock()
            operations.append(operation)
            lock.unlock()
            if operation == "get" {
                entered.signal()
                _ = release.wait(timeout: .now() + 2)
            }
        }
        var getPassed = false, setPassed = false
        seizeHID.getReport(seizeDevices[0], type: .feature, id: 1) {
            getPassed = (try? $0.get())?.first == 1
        }
        precondition(entered.wait(timeout: .now() + 2) == .success)
        seizeHID.setReport(seizeDevices[0], type: .feature, data: [1, 3]) { setPassed = $0 == kIOReturnSuccess }
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { release.signal() }
        seizeUSB.failSharedOpens = 1
        seizeHID.vmPaused = true
        settle()
        seizeUSB.onOperation = nil
        check(operations == ["get", "set", "close", "open", "open"] && getPassed && setPassed,
              "pause drains in-flight GET and queued SET before the close/reopen")
        check(seizeUSB.isOpen && seizeUSB.lastOpenOptions == shared, "transient failed reopen is retried as shared")
        seizeUSB.emit([0x42, 1])
        check(seizedInputs == 4, "input callback is restored after a successful retry")
        seizeHID.vmPaused = false
        seizeUSB.failSharedOpens = 2
        var changes = 0
        seizeHID.onChange = { changes += 1 }
        seizeHID.stopGuest()
        check(!seizeUSB.isOpen && !seizeHID.devices.contains { $0 === seizeDevices[0] } && changes == 1,
              "persistent reopen failure removes the unusable HID device and notifies the bridge")
        check(seizePuck.lastOpenOptions == shared
              && loggedLines.contains { $0.contains("opened shared (guest stopping; Puck slot 2)") },
              "guest shutdown/reboot releases exclusive devices before process exit")
        seizeHID.vmPaused = true
        seizeHID.vmPaused = false
        check(seizePuck.lastOpenOptions == shared, "late resume cannot reacquire HID while the guest stops")
        #endif
        #endif
        #if HAS_INPUT_MONITORING_WARNING
        let deniedUSBHID = HIDPassthrough()
        deniedUSBHID.matchSteamControllers = true
        precondition(deniedUSBHID.start())
        let deniedUSB = TestHIDDevice(id: 60, valve: true, product: 0x1302)
        deniedUSB.openResult = kIOReturnNotPermitted
        deniedUSBHID.manager!.emitMatch(deniedUSB)
        check(deniedUSBHID.devices.isEmpty && deniedUSBHID.needsInputMonitoring
              && deniedUSBHID.waitingForPermission, "USB 1302 denial publishes the Input Monitoring warning")
        deniedUSBHID.matchSteamControllers = false
        check(!deniedUSBHID.needsInputMonitoring, "disabling Valve matching clears the USB permission warning")
        let disabledUSB = TestHIDDevice(id: 61, valve: true, product: 0x1302)
        deniedUSBHID.added(disabledUSB, result: kIOReturnSuccess)
        check(disabledUSB.openCalls == 0 && deniedUSBHID.devices.isEmpty,
              "USB 1302 stays excluded when Valve passthrough is disabled")
        #endif
        print("HID passthrough: \(checks) checks, \(failures) failures")
        return failures == 0 ? 0 : 1
    }
}
extension PadPort {
    static func transportRegressionTests() -> Int32 {
        var checks = 0, failures = 0
        func check(_ ok: Bool, _ name: String) {
            checks += 1
            print("\(ok ? "PASS" : "FAIL") PadPort: \(name)")
            if !ok { failures += 1 }
        }
        func latest(_ port: PadPort, _ report: String, _ id: UInt8) {
            #if HAS_PER_ID_COALESCE
            check(port.sendLatest("hid-input " + report, reportID: id), "accept report \(report)")
            #else
            check(port.sendLatest("hid-input " + report), "accept report \(report)")
            #endif
        }
        func drain(_ port: PadPort) -> String {
            _ = fcntl(port.guestInputFd, F_SETFL, fcntl(port.guestInputFd, F_GETFL) | O_NONBLOCK)
            var got = Data(), buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(port.guestInputFd, &buf, buf.count)
                if n > 0 { got.append(contentsOf: buf[..<n]) }
                else if n < 0 && errno == EINTR { continue }
                else { break }
            }
            return String(decoding: got, as: UTF8.self)
        }
        func fill(_ port: PadPort) {
            let bytes = [UInt8](repeating: UInt8(ascii: "x"), count: 4096)
            while bytes.withUnsafeBytes({ Darwin.write(port.writeFd, $0.baseAddress, $0.count) }) > 0 {}
        }
        do {
            let port = try PadPort()
            fill(port)
            port.pending = Array("parked-control\n".utf8)
            latest(port, "4201", 0x42)
            port.send("remove")
            port.send("hid-create NEW")
            _ = drain(port)
            port.flush()
            let lines = drain(port).split(separator: "\n").map(String.init)
            check(lines == ["parked-control", "hid-input 4201", "remove", "hid-create NEW"],
                  "old input precedes remove/create, never reaches the new device")

            port.pending = Array("parked-control\n".utf8)
            latest(port, "0101", 1)
            latest(port, "0100", 1) // Lizard key-up must survive later state reports.
            latest(port, "4201", 0x42)
            latest(port, "4600", 0x46) // Wireless Disconnect.
            latest(port, "4202", 0x42)
            port.flush()
            let reports = drain(port)
            check(reports.contains("hid-input 0100\n") && !reports.contains("hid-input 0101\n"),
                  "lizard key-up survives state reports")
            check(reports.contains("hid-input 4600\n"), "Disconnect survives state reports")
            check(reports.contains("hid-input 4202\n") && !reports.contains("hid-input 4201\n"),
                  "same-ID state coalesces to the latest report")
            port.pending = Array("parked-control\n".utf8)
            latest(port, "4203", 0x42)
            for line in ["hid-get-reply 1 0 aa", "hid-set-reply 2 0", "ev 1:2:0", "remove", "hid-create NEXT"] {
                port.send(line)
            }
            check(drain(port).split(separator: "\n").map(String.init) == [
                "parked-control", "hid-input 4203", "hid-get-reply 1 0 aa", "hid-set-reply 2 0",
                "ev 1:2:0", "remove", "hid-create NEXT"
            ], "commands are ordered barriers and are never coalesced")

            #if HAS_PADPORT_CANCELLATION
            for suspended in [false, true] {
                var closing: PadPort? = try PadPort()
                let fd = closing!.writeFd
                fill(closing!)
                closing!.send("remove")
                if suspended {
                    _ = drain(closing!)
                    closing!.flush()
                }
                closing = nil
                check(fcntl(fd, F_GETFD) >= 0, "write descriptor owned by cancellation (suspended=\(suspended))")
                let deadline = Date(timeIntervalSinceNow: 2)
                while fcntl(fd, F_GETFD) >= 0 && Date() < deadline {
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
                }
                check(fcntl(fd, F_GETFD) < 0 && errno == EBADF,
                      "cancel closes write descriptor (suspended=\(suspended))")
            }
            var reading: PadPort? = try PadPort()
            let readerFD = reading!.readFd
            var received: [String] = []
            reading!.start { received.append($0) }
            let bytes = Array("hello\ncaps hid\n".utf8)
            _ = bytes.withUnsafeBytes { Darwin.write(reading!.guestOutputFd, $0.baseAddress, $0.count) }
            let deadline = Date(timeIntervalSinceNow: 2)
            while received.count < 2 && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
            }
            check(received == ["hello", "caps hid"], "reader delivers complete lines on the main queue")
            reading = nil
            while fcntl(readerFD, F_GETFD) >= 0 && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
            }
            check(fcntl(readerFD, F_GETFD) < 0 && errno == EBADF, "cancel closes reader descriptor")
            #endif
        } catch {
            check(false, "setup: \(error)")
        }
        print("PadPort: \(checks) checks, \(failures) failures")
        return failures == 0 ? 0 : 1
    }
}
let hidResult = HIDPassthrough.regressionTests()
let transportResult = PadPort.transportRegressionTests()
exit(max(hidResult, transportResult))
