import CKrun
import Foundation
import os

/// One CPU frame buffer handed to libkrun's GPU thread (filled by rutabaga transfer_read).
/// Immutable geometry; the consumer keeps a strong reference while reading so a
/// reconfigure on the GPU thread never frees memory that is still being uploaded.
final class FrameBuffer {
    let ptr: UnsafeMutableRawPointer
    let size: Int
    let width: Int
    let height: Int
    let stride: Int
    let format: UInt32

    init(width: Int, height: Int, format: UInt32) {
        self.width = width
        self.height = height
        self.stride = width * 4
        self.format = format
        self.size = stride * height
        ptr = UnsafeMutableRawPointer.allocate(byteCount: max(size, 1), alignment: 16384)
        ptr.initializeMemory(as: UInt8.self, repeating: 0, count: max(size, 1))
    }

    deinit { ptr.deallocate() }
}

/// Pixel formats libkrun can hand us (virtio-gpu format numbers; names are byte order in memory).
enum ScanoutFormat {
    /// Byte offsets of R, G, B within a 4-byte pixel, or nil for unknown formats.
    static func rgbOffsets(_ format: UInt32) -> (r: Int, g: Int, b: Int)? {
        switch Int32(bitPattern: format) {
        case KRUN_RESOURCE_FORMAT_B_G_R_A, KRUN_RESOURCE_FORMAT_B_G_R_X: return (2, 1, 0)
        case KRUN_RESOURCE_FORMAT_A_R_G_B, KRUN_RESOURCE_FORMAT_X_R_G_B: return (1, 2, 3)
        case KRUN_RESOURCE_FORMAT_R_G_B_A, KRUN_RESOURCE_FORMAT_R_G_B_X: return (0, 1, 2)
        case KRUN_RESOURCE_FORMAT_X_B_G_R, KRUN_RESOURCE_FORMAT_A_B_G_R: return (3, 2, 1)
        default: return nil
        }
    }

    static let all: [UInt32] = [
        KRUN_RESOURCE_FORMAT_B_G_R_A, KRUN_RESOURCE_FORMAT_B_G_R_X,
        KRUN_RESOURCE_FORMAT_A_R_G_B, KRUN_RESOURCE_FORMAT_X_R_G_B,
        KRUN_RESOURCE_FORMAT_R_G_B_A, KRUN_RESOURCE_FORMAT_X_B_G_R,
        KRUN_RESOURCE_FORMAT_A_B_G_R, KRUN_RESOURCE_FORMAT_R_G_B_X,
    ].map { UInt32($0) }

    static func name(_ format: UInt32) -> String {
        switch Int32(bitPattern: format) {
        case KRUN_RESOURCE_FORMAT_B_G_R_A: return "B8G8R8A8"
        case KRUN_RESOURCE_FORMAT_B_G_R_X: return "B8G8R8X8"
        case KRUN_RESOURCE_FORMAT_A_R_G_B: return "A8R8G8B8"
        case KRUN_RESOURCE_FORMAT_X_R_G_B: return "X8R8G8B8"
        case KRUN_RESOURCE_FORMAT_R_G_B_A: return "R8G8B8A8"
        case KRUN_RESOURCE_FORMAT_X_B_G_R: return "X8B8G8R8"
        case KRUN_RESOURCE_FORMAT_A_B_G_R: return "A8B8G8R8"
        case KRUN_RESOURCE_FORMAT_R_G_B_X: return "R8G8B8X8"
        default: return "format\(format)"
        }
    }
}

struct DamageRect {
    var x0: Int, y0: Int, x1: Int, y1: Int   // half-open [x0,x1) x [y0,y1)

    func union(_ o: DamageRect) -> DamageRect {
        DamageRect(x0: min(x0, o.x0), y0: min(y0, o.y0), x1: max(x1, o.x1), y1: max(y1, o.y1))
    }

    func clamped(width: Int, height: Int) -> DamageRect? {
        let r = DamageRect(x0: max(0, x0), y0: max(0, y0), x1: min(width, x1), y1: min(height, y1))
        return (r.x1 > r.x0 && r.y1 > r.y0) ? r : nil
    }
}

/// A frame taken by the consumer (main thread). `damage == nil` means "upload everything".
struct TakenFrame {
    let buffer: FrameBuffer
    let damage: DamageRect?
    let generation: Int
}

/// Per-scanout frame mailbox. Three buffers: the GPU thread never writes into the frame
/// that is ready (= last presented) or the one the consumer is uploading.
final class Scanout {
    let id: UInt32
    private var lock = os_unfair_lock()
    private var buffers: [FrameBuffer] = []
    private var writing: Int?
    private var ready: Int?
    private var displaying: Int?
    private var lastPresented: Int?
    private var damage: DamageRect?
    private var fullDamage = true
    private(set) var generation = 0
    private(set) var enabled = false
    private(set) var presented: UInt64 = 0

    static let bufferCount = 3

    init(id: UInt32) { self.id = id }

    private func locked<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return body()
    }

    /// Returns true if geometry/format changed (new generation).
    func configure(width: Int, height: Int, format: UInt32) -> Bool {
        locked {
            enabled = true
            if let b = buffers.first, b.width == width, b.height == height, b.format == format {
                return false
            }
            buffers = (0..<Scanout.bufferCount).map { _ in FrameBuffer(width: width, height: height, format: format) }
            writing = nil; ready = nil; displaying = nil; lastPresented = nil
            damage = nil; fullDamage = true
            generation += 1
            return true
        }
    }

    func disable() {
        locked {
            enabled = false
            buffers = []
            writing = nil; ready = nil; displaying = nil; lastPresented = nil
            damage = nil; fullDamage = true
            generation += 1
        }
    }

    var geometry: (width: Int, height: Int, format: UInt32)? {
        locked { buffers.first.map { ($0.width, $0.height, $0.format) } }
    }

    func alloc() -> (Int32, UnsafeMutableRawPointer, Int)? {
        locked {
            guard writing == nil else { return nil }
            for i in 0..<buffers.count where i != ready && i != displaying && i != lastPresented {
                writing = i
                return (Int32(i), buffers[i].ptr, buffers[i].size)
            }
            return nil
        }
    }

    var writeBuffer: FrameBuffer? {
        locked { writing.map { buffers[$0] } }
    }

    func cancelWrite() {
        locked { writing = nil }
    }

    func present(frameId: Int32, rect: DamageRect?) -> Bool {
        presentWrite(frameId: Int(frameId), rect: rect)
    }

    func presentWrite(frameId: Int? = nil, rect: DamageRect?) -> Bool {
        locked {
            guard let w = writing, frameId == nil || w == frameId else { return false }
            writing = nil
            ready = w
            lastPresented = w
            presented &+= 1
            if let rect, !fullDamage {
                damage = damage.map { $0.union(rect) } ?? rect
            } else {
                fullDamage = true
            }
            return true
        }
    }

    func take() -> TakenFrame? {
        locked {
            guard let r = ready else { return nil }
            ready = nil
            displaying = r
            let d: DamageRect? = fullDamage ? nil : damage
            damage = nil
            fullDamage = false
            return TakenFrame(buffer: buffers[r], damage: d, generation: generation)
        }
    }

    func release(_ frame: TakenFrame) {
        locked {
            if frame.generation == generation { displaying = nil }
        }
    }

    /// Copy of the most recently presented frame (safe: the GPU thread never writes into it).
    func snapshot() -> (data: Data, width: Int, height: Int, format: UInt32)? {
        locked {
            guard let i = lastPresented else { return nil }
            let b = buffers[i]
            return (Data(bytes: b.ptr, count: b.size), b.width, b.height, b.format)
        }
    }

    /// What the window can show, for NoPictureGuard (main thread, a few times a second).
    struct Probe {
        var enabled: Bool
        /// A frame was presented since the last scanout set / resize.
        var hasPicture: Bool
        var presented: UInt64
        /// Fraction of sample points darker than `darkLuma` in the latest frame; nil = not sampled
        /// (no frame, or none newer than the caller has seen).
        var dark: Double?
    }

    static let sampleColumns = 64
    static let sampleRows = 40
    /// Rec. 709 luma below this (0...255) counts as black.
    static let darkLuma = 8

    /// Scanout state, plus the darkness of the latest frame if one newer than `seen` (a
    /// `presented` value) arrived. The GPU thread never writes into the last presented frame.
    func probe(sampleIfNewerThan seen: UInt64) -> Probe {
        locked {
            var p = Probe(enabled: enabled, hasPicture: lastPresented != nil, presented: presented, dark: nil)
            if let i = lastPresented, presented != seen { p.dark = Scanout.darkFraction(buffers[i]) }
            return p
        }
    }

    /// Sparse black test: luma at a `sampleColumns`×`sampleRows` grid of pixel centres (2560 reads,
    /// a few microseconds); the fraction of them below `darkLuma`.
    static func darkFraction(_ b: FrameBuffer) -> Double {
        guard let (r, g, bl) = ScanoutFormat.rgbOffsets(b.format), b.width > 0, b.height > 0 else { return 0 }
        let px = UnsafeRawPointer(b.ptr).assumingMemoryBound(to: UInt8.self)
        let limit = darkLuma * 256
        var dark = 0
        for j in 0..<sampleRows {
            let row = px + ((2 * j + 1) * b.height / (2 * sampleRows)) * b.stride
            for i in 0..<sampleColumns {
                let p = row + ((2 * i + 1) * b.width / (2 * sampleColumns)) * 4
                // Rec. 709 weights in 1/256 units.
                if 54 * Int(p[r]) + 183 * Int(p[g]) + 19 * Int(p[bl]) < limit { dark += 1 }
            }
        }
        return Double(dark) / Double(sampleColumns * sampleRows)
    }
}

/// Receives notifications from libkrun's GPU thread. Implementations must be cheap and non-blocking.
protocol DisplaySink: AnyObject {
    func scanoutConfigured(_ scanout: Scanout, changed: Bool)
    func scanoutDisabled(_ scanout: Scanout)
    func framePresented(_ scanout: Scanout)
}

/// libkrun invokes the framebuffer callbacks on its GPU worker thread.
final class DisplayBackend {
    let scanouts: [Scanout] = (0..<UInt32(16)).map { Scanout(id: $0) }
    weak var sink: DisplaySink?
    var verbose = false
    private var bootMode: (width: UInt32, height: UInt32, widthMM: UInt16, heightMM: UInt16, refreshHz: UInt32)?

    /// Set before handing the backend to libkrun. The GPU worker tracks subsequent mode changes.
    func configureDisplay(width: Int, height: Int, widthMM: Int, heightMM: Int, refreshHz: Int) {
        bootMode = (UInt32(width), UInt32(height), UInt16(clamping: widthMM), UInt16(clamping: heightMM), UInt32(refreshHz))
    }

    func resize(width: Int, height: Int, widthMM: Int, heightMM: Int) -> Int32 {
        krun_display_resize(0, UInt32(width), UInt32(height), UInt16(clamping: widthMM), UInt16(clamping: heightMM))
    }

    // libkrun borrows each shared vtable for the lifetime of its owned handle.
    private static let backendVtable: UnsafePointer<KrunDisplayBackendVtable> = {
        let table = UnsafeMutablePointer<KrunDisplayBackendVtable>.allocate(capacity: 1)
        table.initialize(to: KrunDisplayBackendVtable(
            _num_slots: 3, _reserved1: 0, _reserved2: 0,
            drop: { Unmanaged<DisplayBackend>.fromOpaque($0!).release() },
            max_displays: { _ in 1 },
            features: { _ in UInt64(KRUN_DISPLAY_FEATURES_BASIC_FRAMEBUFFER) },
            create_context: { data, err in
                guard let context = from(data).makeKrunContext() else {
                    err?.pointee = krun_error_new(STEAMAC_KRUN_DISPLAY_INVALID_PARAM)
                    return nil
                }
                return context
            }
        ))
        return UnsafePointer(table)
    }()

    private static let contextVtable: UnsafePointer<KrunDisplayContextVtable> = {
        var vtable = KrunDisplayContextVtable()
        vtable._num_slots = 7
        vtable.drop = { Unmanaged<DisplayBackend>.fromOpaque($0!).release() }
        vtable.display_info = { data, id, writer, _ in
            defer { krun_display_info_writer_destroy(writer) }
            guard id == 0 else { return STEAMAC_KRUN_DISPLAY_INVALID_SCANOUT_ID }
            guard let mode = from(data).bootMode else { return STEAMAC_KRUN_DISPLAY_INVALID_PARAM }
            krun_display_info_writer_size(writer, mode.width, mode.height)
            krun_display_info_writer_physical_size(writer, mode.widthMM, mode.heightMM)
            krun_display_info_writer_refresh_rate(writer, mode.refreshHz)
            return 0
        }
        vtable.configure_scanout_frame = { data, id, width, height, format, _ in
            from(data).configureScanout(id: id, width: width, height: height, format: format)
        }
        vtable.disable_scanout = { data, id, _ in from(data).disableScanout(id: id) }
        vtable.alloc_frame = { data, id, result, _ in from(data).allocFrame(id: id, result: result) }
        vtable.frame_buffer = { data, id, result, _ in from(data).frameBuffer(frameId: id, result: result) }
        vtable.present_frame = { data, id, frame, rect, _ in from(data).presentFrame(id: id, frameId: frame, rect: rect) }
        vtable.release_frame = { from($0).releaseFrame(frameId: $1) }
        let table = UnsafeMutablePointer<KrunDisplayContextVtable>.allocate(capacity: 1)
        table.initialize(to: vtable)
        return UnsafePointer(table)
    }()

    func makeKrunBackend() throws -> KrunDisplayBackend {
        let retained = Unmanaged.passRetained(self)
        guard let backend = krun_vtable_handle_new(UInt32(KRUN_DISPLAY_BACKEND_TYPE_TAG), Self.backendVtable, retained.toOpaque()) else {
            retained.release()
            throw OptionError("could not create libkrun display backend")
        }
        return backend
    }

    func makeKrunContext() -> KrunDisplayContext? {
        let retained = Unmanaged.passRetained(self)
        let context = krun_vtable_handle_new(UInt32(KRUN_DISPLAY_CONTEXT_TYPE_TAG), Self.contextVtable, retained.toOpaque())
        if context == nil { retained.release() }
        return context
    }

    private static func from(_ data: UnsafeMutableRawPointer?) -> DisplayBackend {
        Unmanaged<DisplayBackend>.fromOpaque(data!).takeUnretainedValue()
    }

    private func configureScanout(id: UInt32, width: UInt32, height: UInt32, format: UInt32) -> KrunResult {
        guard scanouts.indices.contains(Int(id)) else { return STEAMAC_KRUN_DISPLAY_INVALID_SCANOUT_ID }
        guard ScanoutFormat.rgbOffsets(format) != nil else {
            log("display: scanout \(id): unsupported format \(format)")
            return STEAMAC_KRUN_DISPLAY_INVALID_PARAM
        }
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return STEAMAC_KRUN_DISPLAY_INVALID_PARAM }
        let s = scanouts[Int(id)]
        let changed = s.configure(width: Int(width), height: Int(height), format: format)
        if changed { log("display: scanout \(id) \(width)x\(height) \(ScanoutFormat.name(format))") }
        sink?.scanoutConfigured(s, changed: changed)
        return 0
    }

    private func disableScanout(id: UInt32) -> KrunResult {
        guard scanouts.indices.contains(Int(id)) else { return STEAMAC_KRUN_DISPLAY_INVALID_SCANOUT_ID }
        let s = scanouts[Int(id)]
        s.disable()
        log("display: scanout \(id) disabled")
        sink?.scanoutDisabled(s)
        return 0
    }

    private func allocFrame(id: UInt32, result: UnsafeMutablePointer<UInt32>?) -> KrunResult {
        guard scanouts.indices.contains(Int(id)), scanouts[Int(id)].geometry != nil else {
            return STEAMAC_KRUN_DISPLAY_INVALID_SCANOUT_ID
        }
        guard let result else { return STEAMAC_KRUN_DISPLAY_INVALID_PARAM }
        guard scanouts[Int(id)].alloc() != nil else { return STEAMAC_KRUN_DISPLAY_OUT_OF_BUFFERS }
        // One outstanding frame per scanout. The scanout ID is unique among live frames.
        result.pointee = id
        if id == 0 { PerfStats.shared?.frameAllocated() }
        return 0
    }

    private func frameBuffer(frameId: UInt32, result: UnsafeMutablePointer<KrunBytesMut>?) -> KrunResult {
        guard let result, scanouts.indices.contains(Int(frameId)), let b = scanouts[Int(frameId)].writeBuffer else {
            return STEAMAC_KRUN_DISPLAY_INVALID_PARAM
        }
        // The built-in GPU reads back the whole image even when it supplies a damage hint.
        result.pointee = KrunBytesMut(data: b.ptr.assumingMemoryBound(to: UInt8.self), len: b.size)
        return 0
    }

    private func releaseFrame(frameId: UInt32) {
        guard scanouts.indices.contains(Int(frameId)) else { return }
        scanouts[Int(frameId)].cancelWrite()
    }

    private func presentFrame(id: UInt32, frameId: UInt32, rect: UnsafePointer<KrunRect>?) -> KrunResult {
        guard id == frameId, scanouts.indices.contains(Int(id)) else {
            releaseFrame(frameId: frameId)
            return STEAMAC_KRUN_DISPLAY_INVALID_SCANOUT_ID
        }
        let s = scanouts[Int(id)]
        let damage = rect.map { p in
            let r = p.pointee
            return DamageRect(x0: Int(r.x), y0: Int(r.y), x1: Int(r.x) + Int(r.width), y1: Int(r.y) + Int(r.height))
        }
        guard s.presentWrite(rect: damage) else { return STEAMAC_KRUN_DISPLAY_INVALID_PARAM }
        if id == 0 {
            PerfStats.shared?.framePresented()
            FrameMeter.flushed()
        }
        sink?.framePresented(s)
        return 0
    }

    /// Write scanout `id`'s last presented frame to `path` as PNG.
    func dumpPNG(scanout id: Int = 0, to path: String) throws {
        guard let snap = scanouts[id].snapshot() else { throw OptionError("no frame presented on scanout \(id) yet") }
        try PNG.write(bgrxLike: snap.data, width: snap.width, height: snap.height, format: snap.format, to: path)
    }
}
