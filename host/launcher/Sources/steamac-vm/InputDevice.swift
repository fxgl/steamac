import CKrun
import Darwin
import os

struct AbsAxis {
    var min: Int32
    var max: Int32
    var fuzz: Int32 = 0
    var flat: Int32 = 0
    var res: Int32 = 0
}

/// A virtio-input device backed by libkrun's input backend and event source vtables.
/// Events are queued from any thread. The input worker drains them when the pipe is readable.
final class InputDevice {
    let name: String
    let serial: String
    let ids: KrunInputDeviceIds
    let properties: [UInt16]
    let capabilities: [UInt16: [UInt16]]   // EV type -> codes
    let absInfo: [UInt16: AbsAxis]

    private var lock = os_unfair_lock()
    private var queue: [KrunInputEvent]
    private var head = 0
    private var count = 0
    private var active = false
    private let readFd: Int32
    private let writeFd: Int32
    static let capacity = 4096

    init(name: String, serial: String, ids: KrunInputDeviceIds, properties: [UInt16] = [],
         capabilities: [UInt16: [UInt16]], absInfo: [UInt16: AbsAxis] = [:]) {
        self.name = name
        self.serial = serial
        self.ids = ids
        self.properties = properties
        self.capabilities = capabilities
        self.absInfo = absInfo
        queue = Array(repeating: KrunInputEvent(), count: InputDevice.capacity)
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { fatal("pipe: \(String(cString: strerror(errno)))") }
        readFd = fds[0]
        writeFd = fds[1]
        for fd in fds {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
    }

    deinit {
        Darwin.close(readFd)
        Darwin.close(writeFd)
    }

    // MARK: producer side

    typealias Event = (UInt16, UInt16, Int32)

    /// Pointer motion and individual buttons need no temporary array.
    func send(_ first: Event, _ second: Event? = nil) {
        enqueue(second == nil ? 1 : 2) {
            push(KrunInputEvent(type_: first.0, code: first.1, value: first.2))
            if let second {
                push(KrunInputEvent(type_: second.0, code: second.1, value: second.2))
            }
        }
    }

    func send(_ events: [Event]) {
        guard !events.isEmpty else { return }
        enqueue(events.count) {
            for (type, code, value) in events {
                push(KrunInputEvent(type_: type, code: code, value: value))
            }
        }
    }

    /// Reserve the whole batch including SYN_REPORT under the lock, or drop it intact.
    private func enqueue(_ size: Int, _ appendEvents: () -> Void) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard active, count + size + 1 <= InputDevice.capacity else { return }
        let wasEmpty = count == 0
        appendEvents()
        push(KrunInputEvent(type_: EV.SYN, code: SYN.REPORT, value: 0))
        if wasEmpty {
            var b: UInt8 = 1
            while Darwin.write(writeFd, &b, 1) < 0 && errno == EINTR {}
        }
    }

    private func push(_ e: KrunInputEvent) {
        queue[(head + count) % InputDevice.capacity] = e
        count += 1
    }

    // MARK: consumer side (libkrun input worker thread)

    private func setActive(_ active: Bool) {
        os_unfair_lock_lock(&lock)
        self.active = active
        head = 0
        count = 0
        drainPipe()
        os_unfair_lock_unlock(&lock)
    }

    private func nextEvent() -> KrunInputEvent? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard count > 0 else {
            drainPipe()
            return nil
        }
        let event = queue[head]
        head = (head + 1) % InputDevice.capacity
        count -= 1
        if count == 0 { drainPipe() }
        return event
    }

    private func drainPipe() {
        // The empty-to-nonempty transition writes one byte under the same lock.
        var byte: UInt8 = 0
        while Darwin.read(readFd, &byte, 1) < 0 && errno == EINTR {}
    }

    // MARK: config queries (libkrun device thread)

    private static func writeBitmap(_ codes: [UInt16], _ buffer: KrunBytesMut) -> UInt8 {
        guard let buf = buffer.data, let maxCode = codes.max() else { return 0 }
        let bytes = min(Int(maxCode) / 8 + 1, buffer.len, Int(UInt8.max))
        for i in 0..<bytes { buf[i] = 0 }
        for c in codes where Int(c) / 8 < bytes {
            buf[Int(c) / 8] |= UInt8(1 << (c % 8))
        }
        return UInt8(bytes)
    }

    private static func writeString(_ s: String, _ buffer: KrunBytesMut) -> UInt8 {
        guard let buf = buffer.data else { return 0 }
        let bytes = s.utf8.prefix(min(buffer.len, Int(UInt8.max)))
        for (i, b) in bytes.enumerated() { buf[i] = b }
        return UInt8(bytes.count)
    }

    private func queryCapabilities(_ type: UInt8, _ buffer: KrunBytesMut) -> UInt8 {
        if UInt16(type) == EV.REP {
            // Advertise EV_REP (1 zero byte, like QEMU): guest input core does soft autorepeat.
            guard capabilities[EV.REP] != nil, let buf = buffer.data, buffer.len >= 1 else { return 0 }
            buf[0] = 0
            return 1
        }
        guard let codes = capabilities[UInt16(type)] else { return 0 }
        return InputDevice.writeBitmap(codes, buffer)
    }

    private func queryAbs(_ axis: UInt8) -> KrunInputAbsInfo {
        guard let a = absInfo[UInt16(axis)] else { return KrunInputAbsInfo() }
        return KrunInputAbsInfo(min: a.min, max: a.max, fuzz: a.fuzz, flat: a.flat, res: a.res)
    }

    // MARK: C vtables

    private static func dev(_ p: UnsafeMutableRawPointer?) -> InputDevice {
        Unmanaged<InputDevice>.fromOpaque(p!).takeUnretainedValue()
    }

    // libkrun borrows each immutable vtable for the lifetime of its handles.
    private static let backendVtable: UnsafePointer<KrunInputBackendVtable> = {
        let vtable = UnsafeMutablePointer<KrunInputBackendVtable>.allocate(capacity: 1)
        vtable.initialize(to: KrunInputBackendVtable(
            _num_slots: 7, _reserved1: 0, _reserved2: 0,
            drop: { Unmanaged<InputDevice>.fromOpaque($0!).release() },
            device_name: { inst, buf, result, _ in
                result?.pointee = writeString(dev(inst).name, buf)
                return 0
            },
            serial_number: { inst, buf, result, _ in
                result?.pointee = writeString(dev(inst).serial, buf)
                return 0
            },
            device_ids: { inst, ids, _ in
                ids?.pointee = dev(inst).ids
                return 0
            },
            event_capabilities: { inst, type, buf, result, _ in
                result?.pointee = dev(inst).queryCapabilities(type, buf)
                return 0
            },
            abs_info: { inst, axis, info, _ in
                info?.pointee = dev(inst).queryAbs(axis)
                return 0
            },
            properties: { inst, buf, result, _ in
                result?.pointee = writeBitmap(dev(inst).properties, buf)
                return 0
            },
            create_event_source: { inst, _ in
                let device = dev(inst)
                device.setActive(true)
                return krun_vtable_handle_new(UInt32(KRUN_INPUT_EVENT_SOURCE_TYPE_TAG), sourceVtable,
                                              Unmanaged.passRetained(device).toOpaque())
            }
        ))
        return UnsafePointer(vtable)
    }()

    private static let sourceVtable: UnsafePointer<KrunInputEventSourceVtable> = {
        let vtable = UnsafeMutablePointer<KrunInputEventSourceVtable>.allocate(capacity: 1)
        vtable.initialize(to: KrunInputEventSourceVtable(
            _num_slots: 2, _reserved1: 0, _reserved2: 0,
            drop: { inst in
                Unmanaged<InputDevice>.fromOpaque(inst!).takeRetainedValue().setActive(false)
            },
            notification_event: { inst, _ in krun_event_rx_from_fd(dev(inst).readFd, 0, 0) },
            next_event: { inst, present, out, _ in
                let event = dev(inst).nextEvent()
                present?.pointee = event != nil
                if let event { out?.pointee = event }
                return 0
            }
        ))
        return UnsafePointer(vtable)
    }()

    func attach(to devices: KrunMmioDeviceManager) {
        let backend = krun_vtable_handle_new(UInt32(KRUN_INPUT_BACKEND_TYPE_TAG), Self.backendVtable,
                                             Unmanaged.passRetained(self).toOpaque())
        krun_mmio_device_manager_add(devices, krun_input_device_new(backend))
    }
}

// MARK: device definitions

enum InputDevices {
    static let absMax: Int32 = 32767
    static let mouseButtons = [BTN.LEFT, BTN.RIGHT, BTN.MIDDLE, BTN.SIDE, BTN.EXTRA]
    /// joydev treats an ABS_X/ABS_Y device as a joystick unless it looks exactly like an absolute
    /// mouse (EV = SYN|KEY|ABS|MSC|REL, keys exactly LEFT/RIGHT/MIDDLE; see
    /// joydev_dev_is_absolute_mouse()). Side/extra buttons go through the relative mouse instead.
    static let tabletButtons = [BTN.LEFT, BTN.RIGHT, BTN.MIDDLE]
    static let MSC_SCAN: UInt16 = 0x04
    static let wheels = [REL.WHEEL, REL.HWHEEL, REL.WHEEL_HI_RES, REL.HWHEEL_HI_RES]

    static func keyboard() -> InputDevice {
        InputDevice(name: "steamac virtio keyboard", serial: "steamac-kbd",
                    ids: KrunInputDeviceIds(bustype: BUS.VIRTUAL, vendor: 0x1af4, product: 0x0001, version: 1),
                    capabilities: [EV.KEY: Keymap.allCodes, EV.REP: []])
    }

    static func tablet() -> InputDevice {
        InputDevice(name: "steamac virtio tablet", serial: "steamac-tablet",
                    ids: KrunInputDeviceIds(bustype: BUS.VIRTUAL, vendor: 0x1af4, product: 0x0003, version: 1),
                    capabilities: [EV.KEY: tabletButtons, EV.REL: wheels, EV.ABS: [ABS.X, ABS.Y], EV.MSC: [MSC_SCAN]],
                    absInfo: [ABS.X: AbsAxis(min: 0, max: absMax), ABS.Y: AbsAxis(min: 0, max: absMax)])
    }

    static func mouse() -> InputDevice {
        InputDevice(name: "steamac virtio mouse", serial: "steamac-mouse",
                    ids: KrunInputDeviceIds(bustype: BUS.VIRTUAL, vendor: 0x1af4, product: 0x0002, version: 1),
                    capabilities: [EV.KEY: mouseButtons, EV.REL: [REL.X, REL.Y] + wheels])
    }
}
