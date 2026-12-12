import Darwin
import Foundation
import IOKit

// MARK: - Model

struct GPUClient: Identifiable {
    let name: String        // app, helpers summed in (e.g. "Google Chrome")
    let share: Double       // GPU time per wall time, 0...1 (can exceed 1 briefly)
    var id: String { name }
}

struct MetalSample {
    var model: String
    var cores: Int
    var device: Double              // 0...1
    var renderer: Double            // 0...1 (fragment work)
    var tiler: Double               // 0...1 (geometry / binning)
    var memoryInUse: UInt64         // bytes the GPU currently has resident
    var memoryAllocated: UInt64
    var frequencyMHz: Double?       // residency-weighted average while active
    var maxFrequencyMHz: Double?
    var stateResidency: [Double]    // share of active time in each P-state, low → high
    var stateMHz: [Double]
    var gpuWatts: Double?
    var cpuWatts: Double?
    var aneWatts: Double?
    var dramWatts: Double?
    var clients: [GPUClient]
}

// MARK: - IOReport (private, but readable without root: the same source macmon and asitop use)

private final class IOReport {
    private typealias CopyChannels = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    private typealias MergeChannels = @convention(c) (CFMutableDictionary, CFDictionary, CFTypeRef?) -> Void
    private typealias CreateSubscription = @convention(c) (UnsafeRawPointer?, CFMutableDictionary,
        UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> OpaquePointer?
    private typealias CreateSamples = @convention(c) (OpaquePointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias SamplesDelta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias ChannelString = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias SimpleInteger = @convention(c) (CFDictionary, Int32) -> Int64
    private typealias StateCount = @convention(c) (CFDictionary) -> Int32
    private typealias StateName = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
    private typealias StateResidency = @convention(c) (CFDictionary, Int32) -> Int64

    private let createSamples: CreateSamples
    private let samplesDelta: SamplesDelta
    private let group: ChannelString
    private let name: ChannelString
    private let unit: ChannelString
    private let integer: SimpleInteger
    private let stateCount: StateCount
    private let stateName: StateName
    private let stateResidency: StateResidency

    private let subscription: OpaquePointer
    private let channels: CFMutableDictionary
    private var previous: CFDictionary?
    private var previousTime: TimeInterval = 0

    struct Delta {
        var seconds: Double
        var energyJoules: [String: Double] = [:]        // Energy Model channel → joules
        var gpuStates: [(name: String, residency: Double)] = []
    }

    init?() {
        guard let h = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return nil }
        func sym<T>(_ n: String) -> T? { dlsym(h, n).map { unsafeBitCast($0, to: T.self) } }
        guard let copy: CopyChannels = sym("IOReportCopyChannelsInGroup"),
              let merge: MergeChannels = sym("IOReportMergeChannels"),
              let subscribe: CreateSubscription = sym("IOReportCreateSubscription"),
              let createSamples: CreateSamples = sym("IOReportCreateSamples"),
              let samplesDelta: SamplesDelta = sym("IOReportCreateSamplesDelta"),
              let group: ChannelString = sym("IOReportChannelGetGroup"),
              let name: ChannelString = sym("IOReportChannelGetChannelName"),
              let unit: ChannelString = sym("IOReportChannelGetUnitLabel"),
              let integer: SimpleInteger = sym("IOReportSimpleGetIntegerValue"),
              let stateCount: StateCount = sym("IOReportStateGetCount"),
              let stateName: StateName = sym("IOReportStateGetNameForIndex"),
              let stateResidency: StateResidency = sym("IOReportStateGetResidency")
        else { return nil }

        guard let energy = copy("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue() else { return nil }
        if let gpu = copy("GPU Stats" as CFString, "GPU Performance States" as CFString, 0, 0, 0)?.takeRetainedValue() {
            merge(energy, gpu, nil)
        }
        var subscribed: Unmanaged<CFMutableDictionary>?
        guard let sub = subscribe(nil, energy, &subscribed, 0, nil), let subscribed else { return nil }

        self.subscription = sub
        self.channels = subscribed.takeRetainedValue()
        self.createSamples = createSamples
        self.samplesDelta = samplesDelta
        self.group = group
        self.name = name
        self.unit = unit
        self.integer = integer
        self.stateCount = stateCount
        self.stateName = stateName
        self.stateResidency = stateResidency
    }

    func sample() -> Delta? {
        guard let current = createSamples(subscription, channels, nil)?.takeRetainedValue() else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        defer { previous = current; previousTime = now }
        guard let previous, now > previousTime,
              let delta = samplesDelta(previous, current, nil)?.takeRetainedValue() as NSDictionary?,
              let items = delta["IOReportChannels"] as? [NSDictionary] else { return nil }

        var out = Delta(seconds: now - previousTime)
        for item in items {
            let ch = item as CFDictionary
            let g = group(ch)?.takeUnretainedValue() as String? ?? ""
            let n = name(ch)?.takeUnretainedValue() as String? ?? ""
            if g == "Energy Model" {
                let u = unit(ch)?.takeUnretainedValue() as String? ?? ""
                let scale: Double
                switch u {
                case "mJ": scale = 1e-3
                case "uJ", "µJ": scale = 1e-6
                case "nJ": scale = 1e-9
                default: continue
                }
                out.energyJoules[n, default: 0] += Double(integer(ch, 0)) * scale
            } else if g == "GPU Stats", n == "GPUPH" {
                for i in 0..<stateCount(ch) {
                    let sn = stateName(ch, i)?.takeUnretainedValue() as String? ?? ""
                    out.gpuStates.append((sn, Double(stateResidency(ch, i))))
                }
            }
        }
        return out
    }
}

// MARK: - Sampler

final class MetalSampler {
    private let report = IOReport()
    private let frequencies: [Double] = MetalSampler.gpuFrequencyTable()   // MHz, index 0 = OFF
    private var lastGPUTime: [Int32: UInt64] = [:]
    private var lastTime: TimeInterval?
    private var names = ProcessNames()
    private let me = ProcessInfo.processInfo.processIdentifier

    let model: String
    let cores: Int
    var stateCount: Int { max(frequencies.count - 1, 0) }

    // Utilisation counters are instantaneous: poll them at 4 Hz and report the average,
    // otherwise bursty work reads as 0% or 100% depending on luck.
    private let pollQueue = DispatchQueue(label: "exile.gpu.poll", qos: .utility)
    private var pollTimer: DispatchSourceTimer?
    private let lock = NSLock()
    private var acc = (device: 0.0, renderer: 0.0, tiler: 0.0, count: 0)

    func setPolling(_ on: Bool) {
        if on, pollTimer == nil {
            let t = DispatchSource.makeTimerSource(queue: pollQueue)
            t.schedule(deadline: .now(), repeating: .milliseconds(250), leeway: .milliseconds(50))
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume()
            pollTimer = t
        } else if !on {
            pollTimer?.cancel()
            pollTimer = nil
        }
    }

    private func poll() {
        guard let accel = MetalSampler.firstAccelerator() else { return }
        defer { IOObjectRelease(accel) }
        guard let stats = IORegistryEntryCreateCFProperty(accel, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any] else { return }
        func pct(_ k: String) -> Double { ((stats[k] as? NSNumber)?.doubleValue ?? 0) / 100 }
        lock.lock()
        acc.device += pct("Device Utilization %")
        acc.renderer += pct("Renderer Utilization %")
        acc.tiler += pct("Tiler Utilization %")
        acc.count += 1
        lock.unlock()
    }

    private func takeAverages() -> (device: Double, renderer: Double, tiler: Double)? {
        lock.lock(); defer { lock.unlock() }
        guard acc.count > 0 else { return nil }
        let n = Double(acc.count)
        let r = (acc.device / n, acc.renderer / n, acc.tiler / n)
        acc = (0, 0, 0, 0)
        return r
    }

    init() {
        var model = "GPU", cores = 0
        if let accel = MetalSampler.firstAccelerator() {
            defer { IOObjectRelease(accel) }
            if let m = IORegistryEntryCreateCFProperty(accel, "model" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String { model = m }
            if let c = IORegistryEntryCreateCFProperty(accel, "gpu-core-count" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber { cores = c.intValue }
        }
        self.model = model.replacingOccurrences(of: "Apple ", with: "")
        self.cores = cores
    }

    func sample() -> MetalSample {
        var s = MetalSample(model: model, cores: cores, device: 0, renderer: 0, tiler: 0,
                            memoryInUse: 0, memoryAllocated: 0, frequencyMHz: nil, maxFrequencyMHz: frequencies.max(),
                            stateResidency: [], stateMHz: Array(frequencies.dropFirst()),
                            gpuWatts: nil, cpuWatts: nil, aneWatts: nil, dramWatts: nil, clients: [])

        // Utilisation and memory: IOAccelerator PerformanceStatistics.
        var gpuTimes: [Int32: (name: String, ns: UInt64)] = [:]
        var iterator: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS {
            defer { IOObjectRelease(iterator) }
            while true {
                let accel = IOIteratorNext(iterator)
                if accel == 0 { break }
                defer { IOObjectRelease(accel) }
                if let stats = IORegistryEntryCreateCFProperty(accel, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any] {
                    func pct(_ k: String) -> Double { ((stats[k] as? NSNumber)?.doubleValue ?? 0) / 100 }
                    s.device = max(s.device, pct("Device Utilization %"))
                    s.renderer = max(s.renderer, pct("Renderer Utilization %"))
                    s.tiler = max(s.tiler, pct("Tiler Utilization %"))
                    s.memoryInUse += (stats["In use system memory"] as? NSNumber)?.uint64Value ?? 0
                    s.memoryAllocated += (stats["Alloc system memory"] as? NSNumber)?.uint64Value ?? 0
                }
                collectClients(of: accel, into: &gpuTimes)
            }
        }

        if let avg = takeAverages() {
            s.device = avg.device
            s.renderer = avg.renderer
            s.tiler = avg.tiler
        }

        // Per-app GPU time: what Activity Monitor's GPU column is built on.
        let now = ProcessInfo.processInfo.systemUptime
        if let lastTime, now > lastTime {
            let dtNs = (now - lastTime) * 1e9
            var perApp: [String: Double] = [:]
            for (pid, entry) in gpuTimes where pid != me {
                guard let prev = lastGPUTime[pid], entry.ns > prev else { continue }
                perApp[names.app(pid: pid, fallback: entry.name), default: 0] += Double(entry.ns - prev) / dtNs
            }
            s.clients = perApp
                .filter { $0.value >= 0.001 }
                .map { GPUClient(name: $0.key, share: $0.value) }
                .sorted { $0.share > $1.share }
        }
        lastGPUTime = gpuTimes.mapValues(\.ns)
        lastTime = now

        // Power and frequency: IOReport.
        if let d = report?.sample(), d.seconds > 0 {
            func watts(_ keys: [String]) -> Double? {
                for k in keys { if let j = d.energyJoules[k] { return j / d.seconds } }
                return nil
            }
            s.gpuWatts = watts(["GPU Energy", "GPU"])
            s.cpuWatts = watts(["CPU Energy"])
            s.aneWatts = watts(["ANE"])
            s.dramWatts = watts(["DRAM"])

            // GPUPH: OFF, P1…Pn. Frequencies come from the pmgr table (index 0 = OFF).
            let active = d.gpuStates.filter { $0.name != "OFF" && $0.name != "IDLE" && $0.name != "DOWN" }
            let activeTotal = active.reduce(0) { $0 + $1.residency }
            let usable = min(active.count, max(frequencies.count - 1, 0))
            if activeTotal > 0, usable > 0 {
                var weighted = 0.0
                for i in 0..<usable { weighted += active[i].residency * frequencies[i + 1] }
                s.frequencyMHz = weighted / activeTotal
                s.stateResidency = (0..<usable).map { active[$0].residency / activeTotal }
            } else {
                s.stateResidency = Array(repeating: 0, count: max(frequencies.count - 1, 0))
            }
        }
        return s
    }

    /// AGXDeviceUserClient children carry "IOUserClientCreator" ("pid 416, WindowServer") and
    /// "AppUsage" (per-API accumulated GPU time in ns).
    private func collectClients(of accel: io_registry_entry_t, into out: inout [Int32: (name: String, ns: UInt64)]) {
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(accel, kIOServicePlane, &children) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(children) }
        while true {
            let child = IOIteratorNext(children)
            if child == 0 { break }
            defer { IOObjectRelease(child) }
            guard let usage = IORegistryEntryCreateCFProperty(child, "AppUsage" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [[String: Any]], !usage.isEmpty,
                  let creator = IORegistryEntryCreateCFProperty(child, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String else { continue }
            // "pid 416, WindowServer"
            let parts = creator.split(separator: ",", maxSplits: 1)
            guard let pid = Int32(parts[0].replacingOccurrences(of: "pid ", with: "").trimmingCharacters(in: .whitespaces))
            else { continue }
            let name = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : "pid \(pid)"
            let ns = usage.reduce(UInt64(0)) { $0 + ((($1["accumulatedGPUTime"]) as? NSNumber)?.uint64Value ?? 0) }
            let prev = out[pid]?.ns ?? 0
            out[pid] = (name, prev + ns)
        }
    }

    private static func firstAccelerator() -> io_service_t? {
        let s = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOAccelerator"))
        return s == 0 ? nil : s
    }

    /// GPU DVFS table from the power manager: pairs of (Hz, mV) little-endian UInt32.
    /// "voltage-states9" is the GPU on M1–M3.
    private static func gpuFrequencyTable() -> [Double] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceNameMatching("pmgr"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        while true {
            let entry = IOIteratorNext(iterator)
            if entry == 0 { break }
            defer { IOObjectRelease(entry) }
            guard let data = IORegistryEntryCreateCFProperty(entry, "voltage-states9" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Data, data.count >= 8 else { continue }
            var mhz: [Double] = []
            data.withUnsafeBytes { raw in
                for off in stride(from: 0, to: data.count - 7, by: 8) {
                    mhz.append(Double(raw.loadUnaligned(fromByteOffset: off, as: UInt32.self).littleEndian) / 1e6)
                }
            }
            return mhz
        }
        return []
    }
}

// MARK: - Process names (shared logic)

/// "…/Google Chrome.app/…/Google Chrome Helper (GPU).app/…" → name "Chrome Helper (GPU)", app "Google Chrome".
struct ProcessNames {
    private var cache: [String: (name: String, app: String)] = [:]

    mutating func names(forPath path: String) -> (name: String, app: String) {
        if let cached = cache[path] { return cached }
        let parts = path.split(separator: "/").map(String.init)
        let bundles = parts.compactMap { part -> String? in
            if part.hasSuffix(".app") { return String(part.dropLast(4)) }
            if part.hasSuffix(".xpc") {
                let comps = part.dropLast(4).split(separator: ".")
                return comps.count > 2 ? comps.suffix(2).joined(separator: ".") : String(part.dropLast(4))
            }
            return nil
        }
        let exe = parts.last ?? path
        let app = bundles.first ?? exe
        var name = bundles.last ?? exe
        if bundles.count > 1, name.hasPrefix(app + " "), let space = app.firstIndex(of: " ") {
            let vendor = app[..<space]
            if name.hasPrefix(vendor + " ") { name = String(name.dropFirst(vendor.count + 1)) }
        }
        if cache.count > 4000 { cache.removeAll() }
        cache[path] = (name, app)
        return (name, app)
    }

    mutating func app(pid: Int32, fallback: String) -> String {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return fallback }
        return names(forPath: String(cString: buf)).app
    }
}
