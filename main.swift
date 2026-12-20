import Cocoa
import SwiftUI
import IOKit
import ServiceManagement
import CoreVideo

// =====================================================================
//  StatBar — lightweight macOS menu bar system monitor
//  Shows: network down/up speed, CPU usage, GPU usage, CPU temp, disk free
// =====================================================================

// MARK: - Formatters

func fmtRate(_ bps: Double) -> String {
    if bps < 1 { return "0B/s" }
    if bps < 1000 { return "\(Int(bps))B/s" }
    let kb = bps / 1000
    if kb < 1000 { return String(format: "%.1fK/s", kb) }
    let mb = kb / 1000
    if mb < 1000 { return String(format: "%.1fM/s", mb) }
    return String(format: "%.2fG/s", mb / 1000)
}

func fmtBytes(_ bytes: UInt64) -> String {
    let kb = Double(bytes) / 1024
    let mb = kb / 1024
    let gb = mb / 1024
    if gb >= 100 { return String(format: "%.0f GB", gb) }
    if gb >= 1 { return String(format: "%.1f GB", gb) }
    if mb >= 1 { return String(format: "%.0f MB", mb) }
    return String(format: "%.0f KB", kb)
}

func fmtDiskBytes(_ bytes: UInt64) -> String {
    let gb = Double(bytes) / 1_000_000_000
    if gb >= 100 { return String(format: "%.0f GB", gb) }
    if gb >= 1 { return String(format: "%.1f GB", gb) }
    return String(format: "%.0f MB", Double(bytes) / 1_000_000)
}

func fmtDiskShort(_ bytes: Int64) -> String {
    let gb = Double(bytes) / 1_000_000_000
    if gb >= 10 { return String(format: "%.0fG", gb) }
    return String(format: "%.1fG", gb)
}

// MARK: - SMC reader (temperature sensors)

final class SMCReader {
    private var conn: io_connect_t = 0
    private let bufSize = 80
    private var keyCache: [String: (size: UInt32, type: String)?] = [:]
    private(set) var available = false

    init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        let r = IOServiceOpen(service, mach_task_self_, 0, &conn)
        IOObjectRelease(service)
        available = (r == kIOReturnSuccess)
    }

    deinit {
        if conn != 0 { IOServiceClose(conn) }
    }

    func reset() {
        if conn != 0 { IOServiceClose(conn); conn = 0 }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { available = false; return }
        let r = IOServiceOpen(service, mach_task_self_, 0, &conn)
        IOObjectRelease(service)
        available = (r == kIOReturnSuccess)
    }

    private func keyCode(_ s: String) -> UInt32 {
        var v: UInt32 = 0
        for c in s.utf8.prefix(4) { v = (v << 8) | UInt32(c) }
        return v
    }

    private func putU32(_ a: inout [UInt8], _ off: Int, _ v: UInt32) {
        a[off] = UInt8(v & 0xff); a[off + 1] = UInt8((v >> 8) & 0xff)
        a[off + 2] = UInt8((v >> 16) & 0xff); a[off + 3] = UInt8((v >> 24) & 0xff)
    }

    private func getU32(_ a: [UInt8], _ off: Int) -> UInt32 {
        UInt32(a[off]) | UInt32(a[off + 1]) << 8 | UInt32(a[off + 2]) << 16 | UInt32(a[off + 3]) << 24
    }

    private func call(_ index: UInt32, _ input: inout [UInt8]) -> [UInt8]? {
        guard conn != 0 else { return nil }
        var output = [UInt8](repeating: 0, count: bufSize)
        var outSize = bufSize
        let r = input.withUnsafeMutableBytes { inPtr in
            output.withUnsafeMutableBytes { outPtr in
                IOConnectCallStructMethod(conn, index, inPtr.baseAddress!, bufSize, outPtr.baseAddress!, &outSize)
            }
        }
        return r == kIOReturnSuccess ? output : nil
    }

    private func keyInfo(_ key: String) -> (size: UInt32, type: String)? {
        if let cached = keyCache[key] { return cached }
        var input = [UInt8](repeating: 0, count: bufSize)
        putU32(&input, 0, keyCode(key))
        input[42] = 9 // kSMCGetKeyInfo
        guard let out = call(2, &input) else { keyCache[key] = nil; return nil }
        let size = getU32(out, 28)
        let typeRaw = getU32(out, 32)
        let type = String(bytes: [UInt8((typeRaw >> 24) & 0xff), UInt8((typeRaw >> 16) & 0xff),
                                  UInt8((typeRaw >> 8) & 0xff), UInt8(typeRaw & 0xff)], encoding: .ascii) ?? "????"
        let info: (size: UInt32, type: String)? = (size > 0 && size <= 32) ? (size, type) : nil
        keyCache[key] = info
        return info
    }

    func value(_ key: String) -> Double? {
        guard available, let (size, type) = keyInfo(key) else { return nil }
        var input = [UInt8](repeating: 0, count: bufSize)
        putU32(&input, 0, keyCode(key))
        putU32(&input, 28, size)
        input[42] = 5 // kSMCReadKey
        guard let out = call(2, &input) else { return nil }
        let bytes = Array(out[48..<(48 + Int(size))])
        switch type {
        case "flt ":
            if bytes.count >= 4 { return Double(bytes.withUnsafeBytes { $0.load(as: Float32.self) }) }
        case "sp78":
            if bytes.count >= 2 {
                let raw = Int16(bitPattern: UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
                return Double(raw) / 256.0
            }
        case "fpe2":
            if bytes.count >= 2 { return Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) / 4.0 }
        case "ui8 ":
            if let b = bytes.first { return Double(b) }
        case "ui16":
            if bytes.count >= 2 { return Double(UInt16(bytes[0]) << 8 | UInt16(bytes[1])) }
        case "ui32":
            if bytes.count >= 4 {
                return Double(UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3]))
            }
        default:
            break
        }
        return nil
    }

    func validTemp(_ keys: [String], range: ClosedRange<Double> = 10...115) -> Double? {
        var vals: [Double] = []
        for k in keys {
            if let v = value(k), range.contains(v) { vals.append(v) }
        }
        guard !vals.isEmpty else { return nil }
        return vals.reduce(0, +) / Double(vals.count)
    }
}

// MARK: - IOHID temperature sensors (private API, used for GPU temp on Apple Silicon)

final class IOHIDTempReader {
    typealias CreateFn = @convention(c) (CFAllocator?) -> Unmanaged<CFTypeRef>?
    typealias CopyServicesFn = @convention(c) (CFTypeRef?) -> Unmanaged<CFArray>?
    typealias CopyPropertyFn = @convention(c) (CFTypeRef?, CFString) -> Unmanaged<CFTypeRef>?
    typealias CopyEventFn = @convention(c) (CFTypeRef?, Int64, Int32, Int64) -> Unmanaged<CFTypeRef>?
    typealias GetFloatFn = @convention(c) (CFTypeRef?, Int32) -> Double

    private var gpuServices: [CFTypeRef] = []
    private var client: CFTypeRef?
    private var lastValidGPU: Double?
    private var copyPropertyFn: CopyPropertyFn?
    private var copyEventFn: CopyEventFn?
    private var getFloatFn: GetFloatFn?
    private(set) var available = false

    init() {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else { return }
        func sym<T>(_ name: String, _ type: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
        }
        guard let create = sym("IOHIDEventSystemClientCreate", CreateFn.self),
              let copyServices = sym("IOHIDEventSystemClientCopyServices", CopyServicesFn.self),
              let cp = sym("IOHIDServiceClientCopyProperty", CopyPropertyFn.self),
              let ce = sym("IOHIDServiceClientCopyEvent", CopyEventFn.self),
              let gf = sym("IOHIDEventGetFloatValue", GetFloatFn.self) else { return }
        copyPropertyFn = cp
        copyEventFn = ce
        getFloatFn = gf
        guard let client = create(kCFAllocatorDefault)?.takeRetainedValue(),
              let services = copyServices(client)?.takeRetainedValue() as? [CFTypeRef] else { return }
        self.client = client   // keep the event system client alive for later service reads
        for s in services {
            let page = prop(s, "PrimaryUsagePage") as? Int
            let usage = prop(s, "PrimaryUsage") as? Int
            guard page == 0xff00, usage == 5 else { continue }   // Apple SMC sensor page
            let product = prop(s, "Product") as? String ?? ""
            if product.contains("GPU") {
                gpuServices.append(s)
            }
        }
        available = !gpuServices.isEmpty
        _ = gpuTemperature() // warm up: first read often returns a stale 30.0
    }

    private func prop(_ s: CFTypeRef, _ key: String) -> CFTypeRef? {
        copyPropertyFn?(s, key as CFString)?.takeRetainedValue()
    }

    private func value(_ s: CFTypeRef) -> Double? {
        guard let ce = copyEventFn, let gf = getFloatFn else { return nil }
        guard let ev = ce(s, 15, 0, 0)?.takeRetainedValue() else { return nil }   // kIOHIDEventTypeTemperature
        let v = gf(ev, 15 << 16)
        return v.isFinite ? v : nil
    }

    func gpuTemperature() -> Double? {
        // The GPU MTR sensors intermittently report an exact 30.0 placeholder while the
        // GPU is idle/asleep; treat that as "no reading" and keep the last real value.
        var vals: [Double] = []
        for s in gpuServices {
            if let v = value(s), v > 5, v < 120, abs(v - 30.0) > 0.05 { vals.append(v) }
        }
        if !vals.isEmpty {
            let avg = vals.reduce(0, +) / Double(vals.count)
            lastValidGPU = avg
            return avg
        }
        return lastValidGPU
    }
}

// MARK: - Formatters

// MARK: - Display link FPS counter

/// Counts CVDisplayLink vsync callbacks to report the display's current frame rate
/// (60 on the M1 Air, 120 on ProMotion / VRR displays when running at the higher rate).
final class FPSReader {
    private var link: CVDisplayLink?
    private let lock = NSLock()
    private var ticks: UInt64 = 0
    private var lastTicks: UInt64 = 0
    private var lastTime: Double = 0

    init() {
        var l: CVDisplayLink?
        if CVDisplayLinkCreateWithActiveCGDisplays(&l) == kCVReturnSuccess, let l = l {
            CVDisplayLinkSetOutputHandler(l) { [weak self] _, _, _, _, _ in
                guard let self = self else { return kCVReturnSuccess }
                self.lock.lock()
                self.ticks &+= 1
                self.lock.unlock()
                return kCVReturnSuccess
            }
            link = l
            CVDisplayLinkStart(l)
        }
        lastTime = ProcessInfo.processInfo.systemUptime
    }

    deinit {
        if let link = link { CVDisplayLinkStop(link) }
    }

    /// Frames per second since the previous call (nil until two calls are a moment apart).
    func fps() -> Int? {
        guard link != nil else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        let t = ticks
        lock.unlock()
        let dt = now - lastTime
        let d = t &- lastTicks
        guard dt > 0.2 else { return nil }
        lastTicks = t
        lastTime = now
        return Int((Double(d) / dt).rounded())
    }
}

// MARK: - Stats snapshot

struct Stats {
    var downloadBps: Double = 0
    var uploadBps: Double = 0
    var totalRx: UInt64 = 0
    var totalTx: UInt64 = 0
    var cpuUsage: Double = 0
    var coreUsage: [Double] = []
    var gpuUsage: Int? = nil
    var gpuMem: UInt64? = nil
    var fps: Int? = nil
    var memUsed: UInt64 = 0
    var memTotal: UInt64 = 0
    var cpuTemp: Double? = nil
    var gpuTemp: Double? = nil
    var batteryTemp: Double? = nil
    var diskFree: Int64 = 0
    var diskTotal: Int64 = 0
}

// MARK: - Sampler

final class Sampler {
    private let smc = SMCReader()
    private let hid = IOHIDTempReader()
    private let fpsReader = FPSReader()

    private var prevTicks: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)] = []
    private var prevNet: (rx: UInt64, tx: UInt64) = (0, 0)
    private var prevTime: TimeInterval = 0
    private var baseNet: (rx: UInt64, tx: UInt64)? = nil

    private let cpuTempLists: [[String]] = [
        ["Tc0a", "Tc0b", "Tc0x", "Tc0z"],
        ["Tp01", "Tp05", "Tp0D", "Tp0H", "Tp0L", "Tp0P", "Tp0X", "Tp0b", "Tp09", "Tp0T"],
        ["Tp2a", "Tp2b", "Tp3a", "Tp3b", "Tp4a", "Tp4b", "Tp5a", "Tp5b",
         "Tp7a", "Tp7b", "Tp8a", "Tp8b", "Tp9a", "Tp9b"],
        ["TC0P", "TC0D"]
    ]
    private let gpuTempKeys = ["Tg05", "Tg0D", "Tg0L", "Tg0T", "Tg1b", "Tg4b"]

    func sample() -> Stats {
        var s = Stats()
        let now = ProcessInfo.processInfo.systemUptime

        // --- CPU ---
        let ticks = Self.readCPUTicks()
        if !prevTicks.isEmpty && prevTicks.count == ticks.count && someAdvances(prevTicks, ticks) {
            var totalFrac = 0.0, totalWeight = 0.0
            var cores: [Double] = []
            for i in 0..<ticks.count {
                let du = Double(ticks[i].user &- prevTicks[i].user)
                let ds = Double(ticks[i].system &- prevTicks[i].system)
                let dn = Double(ticks[i].nice &- prevTicks[i].nice)
                let di = Double(ticks[i].idle &- prevTicks[i].idle)
                let total = du + ds + dn + di
                let used = (du + ds + dn) / max(total, 1)
                cores.append(used)
                totalFrac += used * total
                totalWeight += total
            }
            s.coreUsage = cores
            s.cpuUsage = totalWeight > 0 ? totalFrac / totalWeight : 0
        }
        prevTicks = ticks

        // --- Network ---
        let net = Self.readNetBytes()
        if let base = baseNet {
            s.totalRx = net.rx > base.rx ? net.rx - base.rx : 0
            s.totalTx = net.tx > base.tx ? net.tx - base.tx : 0
        } else {
            baseNet = net
        }
        let dt = now - prevTime
        if prevTime > 0 && dt > 0.05 {
            s.downloadBps = net.rx >= prevNet.rx ? Double(net.rx - prevNet.rx) / dt : 0
            s.uploadBps = net.tx >= prevNet.tx ? Double(net.tx - prevNet.tx) / dt : 0
        }
        prevNet = net
        prevTime = now

        // --- GPU ---
        if let gpu = Self.readGPU() {
            s.gpuUsage = gpu.util
            s.gpuMem = gpu.mem
        }

        // --- FPS (display refresh rate) ---
        s.fps = fpsReader.fps()

        // --- Memory ---
        let mem = Self.readMemory()
        s.memUsed = mem.used
        s.memTotal = mem.total

        // --- Disk ---
        let disk = Self.readDisk()
        s.diskFree = disk.free
        s.diskTotal = disk.total

        // --- Temps ---
        if smc.available {
            for keys in cpuTempLists {
                if let t = smc.validTemp(keys) { s.cpuTemp = t; break }
            }
            s.gpuTemp = hid.gpuTemperature() ?? smc.validTemp(gpuTempKeys)
            s.batteryTemp = smc.validTemp(["TB0T", "TB1T"], range: 5...80)
            if s.cpuTemp == nil && s.gpuTemp == nil && s.batteryTemp == nil {
                smc.reset() // SMC connection may have died after sleep
            }
        } else {
            s.gpuTemp = hid.gpuTemperature()
        }

        return s
    }

    private func someAdvances(_ a: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)],
                              _ b: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)]) -> Bool {
        for i in 0..<a.count {
            if a[i].idle != b[i].idle || a[i].user != b[i].user || a[i].system != b[i].system { return true }
        }
        return false
    }

    // Per-core tick counters
    static func readCPUTicks() -> [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)] {
        var numCPU: natural_t = 0
        var infoPtr: UnsafeMutablePointer<integer_t>? = nil
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPU, &infoPtr, &infoCount) == KERN_SUCCESS,
              let ptr = infoPtr else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: ptr), vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size))
        }
        let load = UnsafeRawPointer(ptr).bindMemory(to: processor_cpu_load_info.self, capacity: Int(numCPU))
        var out: [(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)] = []
        out.reserveCapacity(Int(numCPU))
        for i in 0..<Int(numCPU) {
            let t = load[i].cpu_ticks
            out.append((t.0, t.1, t.2, t.3))
        }
        return out
    }

    // Physical interfaces (en*) only, so VPN utun traffic is not double counted.
    // Uses NET_RT_IFLIST2 (64-bit if_data64 counters): getifaddrs' 32-bit if_data
    // wraps/truncates counters on machines with >4 GB of traffic.
    static func readNetBytes() -> (rx: UInt64, tx: UInt64) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len: size_t = 0
        guard sysctl(&mib, u_int(mib.count), nil, &len, nil, 0) == 0, len > 0 else { return (0, 0) }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, u_int(mib.count), &buf, &len, nil, 0) == 0 else { return (0, 0) }
        var rx: UInt64 = 0, tx: UInt64 = 0
        buf.withUnsafeBytes { raw in
            var off = 0
            while off + MemoryLayout<if_msghdr2>.size <= len {
                let msg = raw.baseAddress!.advanced(by: off).assumingMemoryBound(to: if_msghdr2.self)
                let mlen = Int(msg.pointee.ifm_msglen)
                if mlen <= 0 { break }
                if Int(msg.pointee.ifm_type) == RTM_IFINFO2 {
                    var nameBuf = [CChar](repeating: 0, count: Int(IFNAMSIZ) + 1)
                    let name = if_indextoname(UInt32(msg.pointee.ifm_index), &nameBuf).map { String(cString: $0) } ?? ""
                    if name.hasPrefix("en") {
                        rx &+= msg.pointee.ifm_data.ifi_ibytes
                        tx &+= msg.pointee.ifm_data.ifi_obytes
                    }
                }
                off += mlen
            }
        }
        return (rx, tx)
    }

    // GPU utilisation via IOAccelerator registry (no root needed)
    static func readGPU() -> (util: Int?, mem: UInt64?)? {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == kIOReturnSuccess else { return nil }
        defer { IOObjectRelease(iter) }
        var util: Int? = nil
        var mem: UInt64? = nil
        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(svc, &props, kCFAllocatorDefault, 0) == kIOReturnSuccess,
               let dict = props?.takeRetainedValue() as? [String: Any],
               let perf = dict["PerformanceStatistics"] as? [String: Any] {
                if util == nil, let v = perf["Device Utilization %"] as? NSNumber { util = v.intValue }
                if mem == nil, let v = perf["In use system memory"] as? NSNumber { mem = v.uint64Value }
            }
        }
        return (util, mem)
    }

    static func readMemory() -> (used: UInt64, total: UInt64) {
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var total: UInt64 = 0
        var len = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &total, &len, nil, 0)
        guard kr == KERN_SUCCESS else { return (0, total) }
        let page = UInt64(vm_kernel_page_size)
        let used = (UInt64(vm.active_count) + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * page
        return (min(used, total), total)
    }

    static func readDisk() -> (free: Int64, total: Int64) {
        var st = statfs()
        let path = "/System/Volumes/Data"
        guard statfs(path, &st) == 0 else {
            var st2 = statfs()
            guard statfs("/", &st2) == 0 else { return (0, 0) }
            return (Int64(st2.f_bavail) * Int64(st2.f_bsize), Int64(st2.f_blocks) * Int64(st2.f_bsize))
        }
        return (Int64(st.f_bavail) * Int64(st.f_bsize), Int64(st.f_blocks) * Int64(st.f_bsize))
    }
}

// MARK: - App model (settings + live stats)

final class AppModel: ObservableObject {
    @Published var stats = Stats()          // pushed to SwiftUI only while the popover is open
    private var latest = Stats()            // always up to date, used for the menu bar title
    var isPanelVisible = false
    @Published var showNetDown: Bool { didSet { save("showNetDown", showNetDown) } }
    @Published var showNetUp: Bool { didSet { save("showNetUp", showNetUp) } }
    @Published var showCPU: Bool { didSet { save("showCPU", showCPU) } }
    @Published var showGPU: Bool { didSet { save("showGPU", showGPU) } }
    @Published var showTemp: Bool { didSet { save("showTemp", showTemp) } }
    @Published var showDisk: Bool { didSet { save("showDisk", showDisk) } }
    @Published var showMemory: Bool { didSet { save("showMemory", showMemory) } }
    @Published var showFPS: Bool { didSet { save("showFPS", showFPS) } }
    @Published var interval: Double { didSet { save("interval", interval); if oldValue != interval { restartTimer() } } }
    @Published var launchAtLogin: Bool { didSet { applyLoginItem(launchAtLogin) } }
    @Published var loginItemMessage: String? = nil

    var onTick: (() -> Void)?

    private let sampler = Sampler()
    private var timer: Timer?
    private let defaults = UserDefaults.standard

    init() {
        let d = UserDefaults.standard
        // v2: network block became two lines (upload above download) with upload enabled by default
        let freshInstallOrOldSettings = d.integer(forKey: "settingsVersion") < 2
        showNetDown = d.object(forKey: "showNetDown") as? Bool ?? true
        showNetUp = freshInstallOrOldSettings ? true : (d.object(forKey: "showNetUp") as? Bool ?? true)
        showCPU = d.object(forKey: "showCPU") as? Bool ?? true
        showGPU = d.object(forKey: "showGPU") as? Bool ?? true
        showTemp = d.object(forKey: "showTemp") as? Bool ?? true
        showDisk = d.object(forKey: "showDisk") as? Bool ?? true
        showMemory = d.object(forKey: "showMemory") as? Bool ?? true
        showFPS = d.object(forKey: "showFPS") as? Bool ?? true
        let saved = d.object(forKey: "interval") as? Double ?? 1.0
        interval = [1.0, 2.0, 5.0].contains(saved) ? saved : 1.0
        if freshInstallOrOldSettings {
            d.set(true, forKey: "showNetUp")
            d.set(2, forKey: "settingsVersion")
        }
        if #available(macOS 13.0, *) {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } else {
            launchAtLogin = false
        }
    }

    private func save(_ key: String, _ value: Any) {
        defaults.set(value, forKey: key)
    }

    func start() {
        restartTimer()
        tick()
    }

    private func restartTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let s = sampler.sample()
        latest = s
        if isPanelVisible { stats = s }
        onTick?()
    }

    func syncStats() {
        stats = latest
    }

    func refreshSettings() {
        if #available(macOS 13.0, *) {
            let enabled = SMAppService.mainApp.status == .enabled
            if launchAtLogin != enabled {
                // avoid re-registering during programmatic sync
                let prev = launchAtLogin
                launchAtLogin = enabled
                _ = prev
            }
        }
    }

    private func applyLoginItem(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            let current = SMAppService.mainApp.status == .enabled
            guard enabled != current else { return }
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
                DispatchQueue.main.async { self.loginItemMessage = nil }
            } catch {
                DispatchQueue.main.async {
                    self.loginItemMessage = "Login item: \(error.localizedDescription)"
                    // revert without re-triggering
                    let current = SMAppService.mainApp.status == .enabled
                    if self.launchAtLogin != current {
                        self.launchAtLogin = current
                    }
                }
            }
        }
    }

    // Menu bar content, iStat Menus style: every metric is a block with a small label on
    // top and a bold value underneath (CPU 36% / GPU 1% / CPU 57° / GPU 50° / MEM 26% /
    // SSD 66% / ↑ up / ↓ down)
    func menuBarBlocks() -> [MetricBlock] {
        var blocks: [MetricBlock] = []
        let s = latest
        if showCPU {
            blocks.append(.stat(label: "CPU", value: String(format: "%.0f%%", s.cpuUsage * 100), template: "99%"))
        }
        if showGPU, let g = s.gpuUsage {
            blocks.append(.stat(label: "GPU", value: "\(g)%", template: "99%"))
        }
        if showTemp {
            blocks.append(.stat(label: "CPU", value: s.cpuTemp.map { String(format: "%.0f°", $0) } ?? "—", template: "99°"))
            if showGPU { blocks.append(.stat(label: "GPU", value: s.gpuTemp.map { String(format: "%.0f°", $0) } ?? "—", template: "99°")) }
        }
        if showFPS, let fps = s.fps {
            blocks.append(.stat(label: "FPS", value: "\(fps)", template: "120"))
        }
        if showMemory, s.memTotal > 0 {
            let frac = Double(s.memUsed) / Double(s.memTotal)
            blocks.append(.stat(label: "MEM", value: String(format: "%.0f%%", max(0, min(1, frac)) * 100), template: "99%"))
        }
        if showDisk, s.diskTotal > 0, s.diskFree > 0 {
            let used = 1.0 - Double(s.diskFree) / Double(s.diskTotal)
            blocks.append(.stat(label: "SSD", value: String(format: "%.0f%%", max(0, min(1, used)) * 100), template: "99%"))
        }
        if showNetUp && showNetDown {
            blocks.append(.pair(labelTop: "↑", labelBottom: "↓",
                                valueTop: fmtRate(s.uploadBps), valueBottom: fmtRate(s.downloadBps),
                                template: "888.8M/s"))
        } else if showNetUp {
            blocks.append(.pair(labelTop: "↑", labelBottom: "",
                                valueTop: fmtRate(s.uploadBps), valueBottom: "",
                                template: "888.8M/s"))
        } else if showNetDown {
            blocks.append(.pair(labelTop: "↓", labelBottom: "",
                                valueTop: fmtRate(s.downloadBps), valueBottom: "",
                                template: "888.8M/s"))
        }
        if blocks.isEmpty { blocks.append(.stat(label: "StatBar", value: "—", template: "StatBar")) }
        return blocks
    }

    func plainTitle() -> String {
        menuBarBlocks().map { b in
            switch b {
            case .stat(let label, let value, _): return "\(label) \(value)"
            case .pair(let lt, let lb, let vt, let vb, _): return "\(lt) \(vt)  \(lb) \(vb)"
            }
        }.joined(separator: "  ")
    }
}

// MARK: - Menu bar two-row renderer (small label row + bold value row)

enum MetricBlock {
    /// Small label on top, value below (centred). `template` is the widest value string the
    /// block has to hold — the block's width is fixed to it, so changing numbers (3.1K/s ->
    /// 88.8M/s) never resize the menu bar item.
    case stat(label: String, value: String, template: String)
    /// Two-row block: arrows in the left column, values in the right column (fixed width)
    case pair(labelTop: String, labelBottom: String, valueTop: String, valueBottom: String, template: String)

    var cacheKey: String {
        switch self {
        case .stat(let l, let v, let w): return "s:\(l)/\(v)/\(w)"
        case .pair(let lt, let lb, let vt, let vb, let w): return "p:\(lt)\(vt)/\(lb)\(vb)/\(w)"
        }
    }
}

enum MenuBarRenderer {
    // Same weight everywhere; values one point larger than labels.
    static let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .semibold)
    static let valueFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    static let gap: CGFloat = 9
    static let innerGap: CGFloat = 4
    static let height: CGFloat = 22

    private static func labelAttr(_ s: String) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: labelFont, .foregroundColor: NSColor.black])
    }

    private static func valueAttr(_ s: String) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: valueFont, .foregroundColor: NSColor.black])
    }

    // Network numbers are one weight lighter than the rest (user: "具体数字再细一点"),
    // and the whole network block uses slightly smaller fonts ("整体再小一点")
    static let netLabelFont = NSFont.monospacedDigitSystemFont(ofSize: 8, weight: .semibold)
    static let netNumFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
    static let netUnitFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)

    private static func netLabelAttr(_ s: String) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: netLabelFont, .foregroundColor: NSColor.black])
    }

    private static func netNumAttr(_ s: String) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: netNumFont, .foregroundColor: NSColor.black])
    }

    private static func netUnitAttr(_ s: String) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: netUnitFont, .foregroundColor: NSColor.black])
    }

    /// Splits a value into its numeric part and its trailing unit ("12.3K/s" -> "12.3" / "K/s").
    private static func splitValue(_ s: String) -> (num: String, unit: String) {
        var idx = s.endIndex
        while idx > s.startIndex {
            let c = s[s.index(before: idx)]
            if c.isNumber || c == "." { break }
            idx = s.index(before: idx)
        }
        return (String(s[..<idx]), String(s[idx...]))
    }

    static func render(_ blocks: [MetricBlock]) -> NSImage {
        struct Item {
            let labelTop: NSAttributedString
            let labelBottom: NSAttributedString?
            let numTop: NSAttributedString
            let numBottom: NSAttributedString?
            let unitTop: NSAttributedString
            let unitBottom: NSAttributedString?
            let labelWidth: CGFloat
            let numFieldWidth: CGFloat   // fixed numeric field (taken from the template)
            let unitWidth: CGFloat       // fixed unit slot (taken from the template)
            let isPair: Bool
            var valueWidth: CGFloat { numFieldWidth + unitWidth }
            var width: CGFloat { isPair ? labelWidth + MenuBarRenderer.innerGap + valueWidth : max(labelWidth, valueWidth) }
        }
        var items: [Item] = []
        var totalWidth: CGFloat = 0
        for (i, b) in blocks.enumerated() {
            let item: Item
            switch b {
            case .stat(let label, let value, let template):
                // Widths come from the template only: number is right-aligned inside a fixed
                // numeric field and the unit sits at a fixed x, so neither the block nor the
                // unit ever moves when the digits change.
                let la = labelAttr(label)
                let t = splitValue(template), v = splitValue(value)
                item = Item(labelTop: la, labelBottom: nil,
                            numTop: valueAttr(v.num), numBottom: nil,
                            unitTop: valueAttr(v.unit), unitBottom: nil,
                            labelWidth: ceil(la.size().width),
                            numFieldWidth: ceil(valueAttr(t.num).size().width),
                            unitWidth: ceil(valueAttr(t.unit).size().width),
                            isPair: false)
            case .pair(let lt, let lb, let vt, let vb, let template):
                let lta = netLabelAttr(lt), lba = netLabelAttr(lb)
                let t = splitValue(template), vTop = splitValue(vt), vBot = splitValue(vb)
                item = Item(labelTop: lta, labelBottom: lba,
                            numTop: netNumAttr(vTop.num), numBottom: netNumAttr(vBot.num),
                            unitTop: netUnitAttr(vTop.unit), unitBottom: netUnitAttr(vBot.unit),
                            labelWidth: ceil(max(lta.size().width, lba.size().width)),
                            numFieldWidth: ceil(netNumAttr(t.num).size().width),
                            unitWidth: ceil(netUnitAttr(t.unit).size().width),
                            isPair: true)
            }
            if i > 0 { totalWidth += gap }
            totalWidth += item.width
            items.append(item)
        }
        // Baseline-anchored vertical layout using real cap heights, so the 9pt label row and
        // the 11pt value row sit with equal top/bottom margins and never clip at 22pt.
        let capL = labelFont.capHeight
        let capV = valueFont.capHeight
        let rowGap: CGFloat = 2.5
        // "/" in the rate strings ("K/s") dips ~1.6pt below the baseline — count it so the
        // value row keeps the same visual margin at the bottom as the label row has on top.
        let slashDrop: CGFloat = 1.6
        let valueBaseline = (height + capV + capL + rowGap - slashDrop) / 2
        let labelBaseline = valueBaseline - capV - rowGap
        let labelY = labelBaseline - labelFont.ascender
        let valueY = valueBaseline - valueFont.ascender
        // Network block rows: all rows share the block's two baselines, but each piece is
        // drawn with its own font's ascender (draw(at:) anchors the line box top, not the
        // baseline) and the smaller arrow glyph is centred on the row's cap height.
        let netArrowOffset = (netLabelFont.capHeight - netNumFont.capHeight) / 2
        let netLabelTopY = labelBaseline - netLabelFont.ascender + netArrowOffset
        let netLabelBottomY = valueBaseline - netLabelFont.ascender + netArrowOffset
        let netNumTopY = labelBaseline - netNumFont.ascender
        let netNumBottomY = valueBaseline - netNumFont.ascender
        let netUnitTopY = labelBaseline - netUnitFont.ascender
        let netUnitBottomY = valueBaseline - netUnitFont.ascender
        let size = NSSize(width: totalWidth + 2, height: height)
        let image = NSImage(size: size, flipped: true) { _ in
            var x: CGFloat = 1
            for (i, item) in items.enumerated() {
                if i > 0 { x += gap }
                if item.isPair {
                    // network block: arrows flush left and vertically centred on their row,
                    // numbers centred between arrow column and fixed unit slot
                    item.labelTop.draw(at: NSPoint(x: x, y: netLabelTopY))
                    if let lb = item.labelBottom {
                        lb.draw(at: NSPoint(x: x, y: netLabelBottomY))
                    }
                    let colX = x + item.labelWidth + innerGap
                    let numRight = colX + item.numFieldWidth
                    item.numTop.draw(at: NSPoint(x: colX + (item.numFieldWidth - item.numTop.size().width) / 2, y: netNumTopY))
                    if let nb = item.numBottom {
                        nb.draw(at: NSPoint(x: colX + (item.numFieldWidth - nb.size().width) / 2, y: netNumBottomY))
                    }
                    item.unitTop.draw(at: NSPoint(x: numRight, y: netUnitTopY))
                    if let ub = item.unitBottom {
                        ub.draw(at: NSPoint(x: numRight, y: netUnitBottomY))
                    }
                } else {
                    // metric blocks: label and the [numeric field][unit] group both start at
                    // the block's left edge; the number is right-aligned inside its fixed
                    // field so the unit stays put
                    item.labelTop.draw(at: NSPoint(x: x, y: labelY))
                    let fieldX = x
                    let numRight = fieldX + item.numFieldWidth
                    item.numTop.draw(at: NSPoint(x: numRight - item.numTop.size().width, y: valueY))
                    item.unitTop.draw(at: NSPoint(x: numRight, y: valueY))
                }
                x += item.width
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - SwiftUI views

struct Meter: View {
    var fraction: Double
    var color: Color = .accentColor
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.primary.opacity(0.12))
                RoundedRectangle(cornerRadius: 3).fill(color)
                    .frame(width: geo.size.width * max(0, min(1, fraction)))
            }
        }
        .frame(height: 6)
    }
}

func levelColor(_ fraction: Double) -> Color {
    if fraction >= 0.85 { return .red }
    if fraction >= 0.6 { return .orange }
    return .accentColor
}

struct Row: View {
    let title: String
    let value: String
    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 12)).foregroundColor(.secondary)
            Spacer(minLength: 8)
            Text(value).font(.system(size: 12, weight: .medium, design: .monospaced))
        }
    }
}

struct SectionHeader: View {
    let title: String
    var body: some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
    }
}

struct PopoverView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack {
                Text("StatBar").font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 12))
            }

            Divider()

            // Network
            SectionHeader(title: "NETWORK")
            Row(title: "Download", value: fmtRate(model.stats.downloadBps))
            Row(title: "Upload", value: fmtRate(model.stats.uploadBps))
            Row(title: "Since launch", value: "↓ \(fmtBytes(model.stats.totalRx))  ↑ \(fmtBytes(model.stats.totalTx))")

            Divider()

            // CPU
            SectionHeader(title: "CPU")
            Row(title: "Usage", value: String(format: "%.1f%%", model.stats.cpuUsage * 100))
            Meter(fraction: model.stats.cpuUsage, color: levelColor(model.stats.cpuUsage))
            if !model.stats.coreUsage.isEmpty {
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(Array(model.stats.coreUsage.enumerated()), id: \.offset) { _, v in
                        VStack(spacing: 2) {
                            GeometryReader { geo in
                                ZStack(alignment: .bottom) {
                                    RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.12))
                                    RoundedRectangle(cornerRadius: 2).fill(levelColor(v))
                                        .frame(height: geo.size.height * max(0.03, min(1, v)))
                                }
                            }
                            .frame(height: 22)
                            Text(String(format: "%.0f", v * 100))
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .frame(height: 34)
            }

            // GPU
            SectionHeader(title: "GPU")
            if let g = model.stats.gpuUsage {
                Row(title: "Usage", value: "\(g)%")
                Meter(fraction: Double(g) / 100.0, color: levelColor(Double(g) / 100.0))
                if let gm = model.stats.gpuMem {
                    Row(title: "Memory in use", value: fmtBytes(gm))
                }
            } else {
                Row(title: "Usage", value: "unavailable")
            }

            // Memory
            SectionHeader(title: "MEMORY")
            let memFrac = model.stats.memTotal > 0 ? Double(model.stats.memUsed) / Double(model.stats.memTotal) : 0
            Row(title: "Used", value: "\(fmtBytes(model.stats.memUsed)) / \(fmtBytes(model.stats.memTotal))")
            Meter(fraction: memFrac, color: levelColor(memFrac))

            Divider()

            // Temperatures
            SectionHeader(title: "TEMPERATURES")
            Row(title: "CPU", value: model.stats.cpuTemp.map { String(format: "%.1f °C", $0) } ?? "unavailable")
            if let gt = model.stats.gpuTemp { Row(title: "GPU", value: String(format: "%.1f °C", gt)) }
            if let bt = model.stats.batteryTemp { Row(title: "Battery", value: String(format: "%.1f °C", bt)) }

            Divider()

            // Disk
            SectionHeader(title: "DISK")
            let diskUsed = Double(model.stats.diskTotal - model.stats.diskFree)
            let diskFrac = model.stats.diskTotal > 0 ? diskUsed / Double(model.stats.diskTotal) : 0
            Row(title: "Used", value: String(format: "%.0f%%", diskFrac * 100))
            Row(title: "Free", value: "\(fmtDiskBytes(UInt64(max(0, model.stats.diskFree)))) / \(fmtDiskBytes(UInt64(max(0, model.stats.diskTotal))))")
            Meter(fraction: diskFrac, color: diskFrac >= 0.9 ? .red : .accentColor)

            Divider()

            // Menu bar item toggles
            SectionHeader(title: "MENU BAR ITEMS")
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 14) {
                    Toggle("Download", isOn: $model.showNetDown)
                    Toggle("Upload", isOn: $model.showNetUp)
                    Toggle("CPU", isOn: $model.showCPU)
                }
                HStack(spacing: 14) {
                    Toggle("GPU", isOn: $model.showGPU)
                    Toggle("Temp", isOn: $model.showTemp)
                    Toggle("FPS", isOn: $model.showFPS)
                }
                HStack(spacing: 14) {
                    Toggle("Memory", isOn: $model.showMemory)
                    Toggle("Disk", isOn: $model.showDisk)
                }
            }
            .toggleStyle(.checkbox)
            .font(.system(size: 12))

            HStack {
                Text("Refresh").font(.system(size: 12)).foregroundColor(.secondary)
                Spacer()
                Picker("", selection: $model.interval) {
                    Text("1s").tag(1.0)
                    Text("2s").tag(2.0)
                    Text("5s").tag(5.0)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 120)
            }

            Toggle("Launch at login", isOn: $model.launchAtLogin)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))

            if let msg = model.loginItemMessage {
                Text(msg).font(.system(size: 10)).foregroundColor(.orange)
            }
        }
        .padding(14)
        .frame(width: 320)
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    var statusItem: NSStatusItem!
    var popover: NSPopover!
    let model = AppModel()
    private var lastRenderKey = ""
    private var lastImage: NSImage?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusButtonClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageLeading
            button.toolTip = "StatBar"
            button.setAccessibilityLabel("StatBar system monitor")
        }

        let hosting = NSHostingController(rootView: PopoverView(model: model))
        if #available(macOS 13.0, *) {
            hosting.sizingOptions = [.preferredContentSize]
        }
        popover = NSPopover()
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        model.onTick = { [weak self] in self?.updateTitle() }
        model.start()
        updateTitle()

        if CommandLine.arguments.contains("--selftest") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                let b = self.statusItem.button
                setvbuf(stdout, nil, _IONBF, 0)
                print("plain title:", self.model.plainTitle())
                print("image size:", b?.image?.size ?? .zero)
                if let img = b?.image, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                   let png = rep.representation(using: .png, properties: [:]) {
                    try? png.write(to: URL(fileURLWithPath: "/tmp/statbar_title.png"))
                    print("saved /tmp/statbar_title.png")
                }
                print("button frame:", b?.frame ?? .zero)
                print("button window:", b?.window?.frame ?? .zero)
                print("window visible:", b?.window?.isVisible ?? false)
                print("screen frame:", NSScreen.main?.frame ?? .zero)
                self.showPopover()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    print("popover shown:", self.popover.isShown)
                    print("popover content size:", self.popover.contentSize)
                    let vw = self.popover.contentViewController?.view
                    print("popover view frame:", vw?.frame ?? .zero)
                    exit(0)
                }
            }
        }
    }

    func updateTitle() {
        guard let button = statusItem.button else { return }
        let blocks = model.menuBarBlocks()
        let key = blocks.map { $0.cacheKey }.joined(separator: "|")
        if key == lastRenderKey, lastImage != nil { return }
        lastRenderKey = key
        let image = MenuBarRenderer.render(blocks)
        lastImage = image
        button.image = image
        button.imagePosition = .imageOnly
        button.attributedTitle = NSAttributedString(string: "")
    }

    @objc private func statusButtonClicked(_ sender: Any?) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            showContextMenu()
            return
        }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        NSApp.activate(ignoringOtherApps: true)
        model.isPanelVisible = true
        model.syncStats()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        model.refreshSettings()
    }

    func popoverDidShow(_ notification: Notification) {
        model.isPanelVisible = true
        model.syncStats()
    }

    func popoverDidClose(_ notification: Notification) {
        model.isPanelVisible = false
    }

    private func showContextMenu() {
        let menu = NSMenu()
        let openItem = NSMenuItem(title: "Show Stats", action: #selector(openFromMenu), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        let refreshItem = NSMenuItem(title: "Refresh Settings", action: #selector(refreshFromMenu), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit StatBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func openFromMenu() {
        showPopover()
    }

    @objc private func refreshFromMenu() {
        model.refreshSettings()
    }
}

// MARK: - CLI dump mode (for testing)

func runDump() {
    setvbuf(stdout, nil, _IONBF, 0)
    let sampler = Sampler()
    _ = sampler.sample()
    Thread.sleep(forTimeInterval: 1.0)
    for _ in 0..<3 {
        Thread.sleep(forTimeInterval: 1.0)
        let t0 = Date()
        let s = sampler.sample()
        let ms = Date().timeIntervalSince(t0) * 1000
        print("--- sample (took \(String(format: "%.2f", ms)) ms) ---")
        print("net:  ↓ \(fmtRate(s.downloadBps))  ↑ \(fmtRate(s.uploadBps))  total ↓\(fmtBytes(s.totalRx)) ↑\(fmtBytes(s.totalTx))")
        print(String(format: "cpu:  %.1f%%  cores=%@", s.cpuUsage * 100, s.coreUsage.map { String(format: "%.0f", $0 * 100) }.joined(separator: " ")))
        print("gpu:  \(s.gpuUsage.map { "\($0)%" } ?? "unavailable")  mem=\(s.gpuMem.map { fmtBytes($0) } ?? "-")")
        print("fps:  \(s.fps.map { "\($0)" } ?? "-")")
        print("mem:  \(fmtBytes(s.memUsed)) / \(fmtBytes(s.memTotal))")
        print("temp: cpu=\(s.cpuTemp.map { String(format: "%.1f", $0) } ?? "-") gpu=\(s.gpuTemp.map { String(format: "%.1f", $0) } ?? "-") batt=\(s.batteryTemp.map { String(format: "%.1f", $0) } ?? "-")")
        print("disk: free \(fmtDiskBytes(UInt64(s.diskFree))) / \(fmtDiskBytes(UInt64(s.diskTotal)))")
    }
}

// MARK: - Entry point

if CommandLine.arguments.contains("--dump") {
    runDump()
    exit(0)
}

if CommandLine.arguments.contains("--benchrender") {
    setvbuf(stdout, nil, _IONBF, 0)
    let n = 200
    let t0 = Date()
    for i in 0..<n {
        let b: [MetricBlock] = [.stat(label: "CPU", value: "\(i % 100)%", template: "100%"),
                                .stat(label: "GPU", value: "\(i % 99)%", template: "100%"),
                                .stat(label: "CPU", value: "57°", template: "100°"),
                                .stat(label: "GPU", value: "50°", template: "100°"),
                                .stat(label: "MEM", value: "26%", template: "100%"),
                                .stat(label: "SSD", value: "66%", template: "100%"),
                                .pair(labelTop: "↑", labelBottom: "↓",
                                      valueTop: "12.\(i % 10)K/s", valueBottom: "1.\(i % 10)M/s",
                                      template: "888.8M/s")]
        _ = MenuBarRenderer.render(b)
    }
    print(String(format: "render avg: %.3f ms", Date().timeIntervalSince(t0) * 1000 / Double(n)))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
