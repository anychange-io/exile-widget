import Foundation
import IOKit

struct CoreState {
    let cluster: Character      // "P" or "E"
    let index: Int
    let active: Double          // 0...1, share of the interval not idle
    let mhz: Double?            // average frequency while active
    let watts: Double?
}

struct ClusterState {
    let cluster: Character
    let active: Double          // average across its cores
    let mhz: Double?            // active-time weighted
    let maxMHz: Double?
    let watts: Double?
    let residency: [Double]     // share of active time per frequency step, low → high
    let stepsMHz: [Double]
}

struct CPUSocSample {
    var cores: [CoreState]          // P cores first, then E
    var clusters: [ClusterState]    // P, E
    var cpuWatts: Double?
}

/// Per-core CPU activity, frequency and power from IOReport ("CPU Core Performance States" and
/// "Energy Model"). Readable without root, unlike powermetrics.
final class CPUSocSampler {
    private let report = IOReport([("Energy Model", nil), ("CPU Stats", "CPU Core Performance States")])
    /// DVFS tables (MHz) from the power manager: E cluster, P cluster (M1–M3 layout).
    private let tables: [Character: [Double]] = [
        "E": PMGR.table("voltage-states1-sram"),
        "P": PMGR.table("voltage-states5-sram"),
    ]

    var available: Bool { report != nil }

    func sample() -> CPUSocSample? {
        guard let d = report?.sample(), d.seconds > 0 else { return nil }
        let prefix = "CPU Core Performance States/"

        var cores: [CoreState] = []
        var perCluster: [Character: (activeSum: Double, count: Int, weightedMHz: Double, activeTime: Double, steps: [Double])] = [:]

        for (key, states) in d.states where key.hasPrefix(prefix) {
            let channel = String(key.dropFirst(prefix.count))      // "ECPU3", "PCPU0"
            guard channel.count > 4, let kind = channel.first, kind == "E" || kind == "P",
                  channel.dropFirst().hasPrefix("CPU"), let index = Int(channel.dropFirst(4)) else { continue }
            let table = tables[kind] ?? []

            var idle = 0.0, activeTime = 0.0, weighted = 0.0
            var steps = Array(repeating: 0.0, count: table.count)
            for (name, residency) in states {
                if name == "IDLE" || name == "OFF" || name == "DOWN" { idle += residency; continue }
                activeTime += residency
                // "V3P4": V is the voltage/frequency step.
                if name.first == "V", let p = name.firstIndex(of: "P"),
                   let v = Int(name[name.index(after: name.startIndex)..<p]), v < table.count {
                    weighted += residency * table[v]
                    steps[v] += residency
                }
            }
            let total = idle + activeTime
            let active = total > 0 ? activeTime / total : 0
            let mhz = activeTime > 0 && weighted > 0 ? weighted / activeTime : nil
            let joules = d.energyJoules[channel]
            cores.append(CoreState(cluster: kind, index: index, active: active, mhz: mhz,
                                   watts: joules.map { $0 / d.seconds }))

            var agg = perCluster[kind] ?? (0, 0, 0, 0, Array(repeating: 0, count: table.count))
            agg.activeSum += active
            agg.count += 1
            agg.weightedMHz += weighted
            agg.activeTime += activeTime
            for i in 0..<min(steps.count, agg.steps.count) { agg.steps[i] += steps[i] }
            perCluster[kind] = agg
        }

        cores.sort { a, b in
            a.cluster != b.cluster ? a.cluster == "P" : a.index < b.index
        }

        var clusters: [ClusterState] = []
        for kind: Character in ["P", "E"] {
            guard let agg = perCluster[kind], agg.count > 0 else { continue }
            let table = tables[kind] ?? []
            let stepTotal = agg.steps.reduce(0, +)
            clusters.append(ClusterState(
                cluster: kind,
                active: agg.activeSum / Double(agg.count),
                mhz: agg.activeTime > 0 && agg.weightedMHz > 0 ? agg.weightedMHz / agg.activeTime : nil,
                maxMHz: table.max(),
                watts: d.energyJoules[kind == "P" ? "PCPU" : "ECPU"].map { $0 / d.seconds },
                residency: stepTotal > 0 ? agg.steps.map { $0 / stepTotal } : agg.steps,
                stepsMHz: table))
        }

        return CPUSocSample(cores: cores, clusters: clusters,
                            cpuWatts: d.energyJoules["CPU Energy"].map { $0 / d.seconds })
    }
}

/// Power-manager DVFS tables: pairs of little-endian UInt32 (Hz, mV).
enum PMGR {
    static func table(_ key: String) -> [Double] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceNameMatching("pmgr"), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        while true {
            let entry = IOIteratorNext(iterator)
            if entry == 0 { break }
            defer { IOObjectRelease(entry) }
            guard let data = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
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
