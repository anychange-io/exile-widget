import Darwin
import Foundation
import IOKit
import IOKit.ps

// MARK: - Helpers

private let hostPort = mach_host_self()

func sysctlInt(_ name: String) -> Int? {
    var value: Int64 = 0
    var size = MemoryLayout<Int64>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    // Values may be 32-bit; size tells us how many bytes were written.
    if size == MemoryLayout<Int32>.size {
        return Int(Int32(truncatingIfNeeded: value))
    }
    return Int(value)
}

func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    return String(cString: buf)
}

// MARK: - CPU

struct CPUSample {
    var total: Double           // 0...1
    var perCore: [Double]       // 0...1, in kernel order
}

final class CPUSampler {
    private var previous: [[UInt32]] = []   // per core: user, system, idle, nice

    func sample() -> CPUSample? {
        var cpuCount: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(hostPort, PROCESSOR_CPU_LOAD_INFO, &cpuCount, &info, &infoCount) == KERN_SUCCESS,
              let info else { return nil }
        defer {
            vm_deallocate(mach_task_self_,
                          vm_address_t(bitPattern: info),
                          vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }

        let stateMax = Int(CPU_STATE_MAX)
        var current: [[UInt32]] = []
        current.reserveCapacity(Int(cpuCount))
        for i in 0..<Int(cpuCount) {
            let b = i * stateMax
            current.append([
                UInt32(bitPattern: info[b + Int(CPU_STATE_USER)]),
                UInt32(bitPattern: info[b + Int(CPU_STATE_SYSTEM)]),
                UInt32(bitPattern: info[b + Int(CPU_STATE_IDLE)]),
                UInt32(bitPattern: info[b + Int(CPU_STATE_NICE)]),
            ])
        }
        defer { previous = current }
        guard previous.count == current.count else { return nil }

        var perCore: [Double] = []
        var busyAll: UInt64 = 0, totalAll: UInt64 = 0
        for (cur, prev) in zip(current, previous) {
            // Tick counters are 32-bit and wrap; wrapping subtraction handles that.
            let user = UInt64(cur[0] &- prev[0])
            let sys = UInt64(cur[1] &- prev[1])
            let idle = UInt64(cur[2] &- prev[2])
            let nice = UInt64(cur[3] &- prev[3])
            let busy = user + sys + nice
            let total = busy + idle
            perCore.append(total == 0 ? 0 : Double(busy) / Double(total))
            busyAll += busy
            totalAll += total
        }
        return CPUSample(total: totalAll == 0 ? 0 : Double(busyAll) / Double(totalAll), perCore: perCore)
    }
}

// MARK: - Memory

enum MemoryPressure: Int {
    case normal = 1, warning = 2, critical = 4
}

struct MemorySample {
    var total: UInt64
    var app: UInt64
    var wired: UInt64
    var compressed: UInt64
    var cached: UInt64
    var swapUsed: UInt64
    var swapTotal: UInt64
    var pressure: MemoryPressure

    var used: UInt64 { app + wired + compressed }   // what Activity Monitor calls "Memory Used"
    var usedFraction: Double { total == 0 ? 0 : Double(used) / Double(total) }
}

enum MemorySampler {
    static func sample() -> MemorySample? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }

        let page = UInt64(vm_kernel_page_size)
        let internalPages = UInt64(stats.internal_page_count)
        let purgeable = UInt64(stats.purgeable_count)
        let app = (internalPages > purgeable ? internalPages - purgeable : 0) * page

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0) != 0 { swap = xsw_usage() }

        let level = sysctlInt("kern.memorystatus_vm_pressure_level") ?? 1

        return MemorySample(
            total: ProcessInfo.processInfo.physicalMemory,
            app: app,
            wired: UInt64(stats.wire_count) * page,
            compressed: UInt64(stats.compressor_page_count) * page,
            cached: (UInt64(stats.external_page_count) + purgeable) * page,
            swapUsed: swap.xsu_used,
            swapTotal: swap.xsu_total,
            pressure: MemoryPressure(rawValue: level) ?? .normal
        )
    }
}

// MARK: - GPU

enum GPUSampler {
    /// Device utilisation 0...1 read from the IOAccelerator's PerformanceStatistics (no root needed).
    static func sample() -> Double? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var result: Double?
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            guard let prop = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any],
                  let util = prop["Device Utilization %"] as? NSNumber else { continue }
            result = max(result ?? 0, util.doubleValue / 100)
        }
        return result
    }
}

// MARK: - Disk

struct DiskSample {
    var total: UInt64
    var available: UInt64
    var readPerSec: Double
    var writePerSec: Double
    var usedFraction: Double { total == 0 ? 0 : 1 - Double(available) / Double(total) }
    /// Under 10% free: macOS starts to struggle (swap, updates, caches).
    var isLow: Bool { total > 0 && Double(available) / Double(total) < 0.10 }
    /// Under 2% free or under 5 GB: things will start failing.
    var isCritical: Bool { total > 0 && (Double(available) / Double(total) < 0.02 || available < 5_000_000_000) }
}

final class DiskSampler {
    private var lastRead: UInt64?
    private var lastWrite: UInt64?
    private var lastTime: TimeInterval?
    private var capacity: (total: UInt64, available: UInt64) = (0, 0)
    private var capacityTime: TimeInterval = -.infinity

    func sample() -> DiskSample? {
        let now = ProcessInfo.processInfo.systemUptime
        // "Available for important usage" includes purgeable space and is costly to compute
        // (~2% CPU if read every second). Free space changes slowly: refresh every 30 s.
        if now - capacityTime >= 30 {
            let values = try? URL(fileURLWithPath: "/").resourceValues(
                forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
            capacity = (UInt64(values?.volumeTotalCapacity ?? 0),
                        UInt64(values?.volumeAvailableCapacityForImportantUsage ?? 0))
            capacityTime = now
        }
        let (total, available) = capacity

        let (read, write) = Self.ioBytes()
        var rps = 0.0, wps = 0.0
        if let lr = lastRead, let lw = lastWrite, let lt = lastTime, now > lt {
            let dt = now - lt
            rps = read >= lr ? Double(read - lr) / dt : 0
            wps = write >= lw ? Double(write - lw) / dt : 0
        }
        lastRead = read; lastWrite = write; lastTime = now
        return DiskSample(total: total, available: available, readPerSec: rps, writePerSec: wps)
    }

    private static func ioBytes() -> (UInt64, UInt64) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == KERN_SUCCESS else {
            return (0, 0)
        }
        defer { IOObjectRelease(iterator) }
        var read: UInt64 = 0, write: UInt64 = 0
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }
            guard let stats = IORegistryEntryCreateCFProperty(service, "Statistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] else { continue }
            read += (stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0
            write += (stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0
        }
        return (read, write)
    }
}

// MARK: - Network

struct NetworkSample {
    var inPerSec: Double
    var outPerSec: Double
}

final class NetworkSampler {
    private var lastIn: UInt64?
    private var lastOut: UInt64?
    private var lastTime: TimeInterval?

    func sample() -> NetworkSample {
        let (bytesIn, bytesOut) = Self.counters()
        let now = ProcessInfo.processInfo.systemUptime
        var ips = 0.0, ops = 0.0
        if let li = lastIn, let lo = lastOut, let lt = lastTime, now > lt {
            let dt = now - lt
            ips = bytesIn >= li ? Double(bytesIn - li) / dt : 0
            ops = bytesOut >= lo ? Double(bytesOut - lo) / dt : 0
        }
        lastIn = bytesIn; lastOut = bytesOut; lastTime = now
        return NetworkSample(inPerSec: ips, outPerSec: ops)
    }

    /// 64-bit byte counters of physical interfaces (en*), via NET_RT_IFLIST2.
    /// getifaddrs' if_data is 32-bit and wraps at 4 GB, so it is not used.
    private static func counters() -> (UInt64, UInt64) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, u_int(mib.count), nil, &len, nil, 0) == 0, len > 0 else { return (0, 0) }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, u_int(mib.count), &buf, &len, nil, 0) == 0 else { return (0, 0) }

        var totalIn: UInt64 = 0, totalOut: UInt64 = 0
        var nameBuf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        buf.withUnsafeBytes { raw in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= len {
                let hdr = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                if hdr.ifm_msglen == 0 { break }
                if Int32(hdr.ifm_type) == RTM_IFINFO2 {
                    let hdr2 = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    if if_indextoname(UInt32(hdr2.ifm_index), &nameBuf) != nil {
                        let name = String(cString: nameBuf)
                        if name.hasPrefix("en") {
                            totalIn += hdr2.ifm_data.ifi_ibytes
                            totalOut += hdr2.ifm_data.ifi_obytes
                        }
                    }
                }
                offset += Int(hdr.ifm_msglen)
            }
        }
        return (totalIn, totalOut)
    }
}

// MARK: - Power

struct PowerSample {
    var percent: Int
    var charging: Bool
    var onAC: Bool
    var systemWatts: Double?     // whole-system draw
    var minutesRemaining: Int?
}

enum PowerSampler {
    static func sample() -> PowerSample? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
            let current = desc[kIOPSCurrentCapacityKey] as? Int ?? 0
            let max = desc[kIOPSMaxCapacityKey] as? Int ?? 100
            let state = desc[kIOPSPowerSourceStateKey] as? String
            let charging = desc[kIOPSIsChargingKey] as? Bool ?? false
            let onAC = state == kIOPSACPowerValue
            var minutes: Int?
            if !onAC, let t = desc[kIOPSTimeToEmptyKey] as? Int, t > 0 { minutes = t }
            if charging, let t = desc[kIOPSTimeToFullChargeKey] as? Int, t > 0 { minutes = t }
            return PowerSample(
                percent: max > 0 ? current * 100 / max : current,
                charging: charging,
                onAC: onAC,
                systemWatts: systemWatts(),
                minutesRemaining: minutes
            )
        }
        return nil
    }

    private static func systemWatts() -> Double? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let telemetry = IORegistryEntryCreateCFProperty(service, "PowerTelemetryData" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any],
              let load = telemetry["SystemLoad"] as? NSNumber else { return nil }
        let watts = load.doubleValue / 1000
        return watts > 0 ? watts : nil
    }
}

// MARK: - System

enum SystemInfo {
    static let chip: String = {
        let brand = sysctlString("machdep.cpu.brand_string") ?? "Mac"
        return brand.replacingOccurrences(of: "Apple ", with: "")
    }()
    static let performanceCores = sysctlInt("hw.perflevel0.logicalcpu") ?? 0
    static let efficiencyCores = sysctlInt("hw.perflevel1.logicalcpu") ?? 0
    static let memory = ProcessInfo.processInfo.physicalMemory

    static func loadAverage() -> (Double, Double, Double) {
        var loads = [Double](repeating: 0, count: 3)
        guard getloadavg(&loads, 3) == 3 else { return (0, 0, 0) }
        return (loads[0], loads[1], loads[2])
    }

    static var uptime: TimeInterval {
        var boottime = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boottime, &size, nil, 0) == 0 else { return ProcessInfo.processInfo.systemUptime }
        return Date().timeIntervalSince1970 - TimeInterval(boottime.tv_sec)
    }
}

// MARK: - Core topology

extension SystemInfo {
    /// Cluster type ("P"/"E") per logical CPU id, read from IODeviceTree:/cpus.
    /// Falls back to "efficiency cores first", the Apple Silicon convention.
    static let clusterTypes: [Int: Character] = {
        var map: [Int: Character] = [:]
        let cpus = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        if cpus != 0 {
            defer { IOObjectRelease(cpus) }
            var iterator: io_iterator_t = 0
            if IORegistryEntryGetChildIterator(cpus, kIODeviceTreePlane, &iterator) == KERN_SUCCESS {
                defer { IOObjectRelease(iterator) }
                while true {
                    let cpu = IOIteratorNext(iterator)
                    if cpu == 0 { break }
                    defer { IOObjectRelease(cpu) }
                    let type = IORegistryEntryCreateCFProperty(cpu, "cluster-type" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? Data
                    let id = IORegistryEntryCreateCFProperty(cpu, "logical-cpu-id" as CFString, kCFAllocatorDefault, 0)?
                        .takeRetainedValue() as? NSNumber
                    if let type, let first = type.first, let id {
                        map[id.intValue] = Character(UnicodeScalar(first))
                    }
                }
            }
        }
        if map.isEmpty {
            for i in 0..<efficiencyCores { map[i] = "E" }
            for i in 0..<performanceCores { map[efficiencyCores + i] = "P" }
        }
        return map
    }()

    /// Splits per-core load into labelled groups, performance cores first.
    static func coreGroups(_ perCore: [Double]) -> [(label: String, values: [Double])] {
        var p: [Double] = [], e: [Double] = [], other: [Double] = []
        for (i, v) in perCore.enumerated() {
            switch clusterTypes[i] {
            case "P": p.append(v)
            case "E": e.append(v)
            default: other.append(v)
            }
        }
        var groups: [(String, [Double])] = []
        if !p.isEmpty { groups.append(("P", p)) }
        if !e.isEmpty { groups.append(("E", e)) }
        if !other.isEmpty { groups.append(("", other)) }
        return groups
    }
}
