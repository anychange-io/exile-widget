import Darwin
import Foundation

struct ProcEntry: Identifiable {
    let pid: Int32
    let name: String
    /// Tag for processes that are not the user's own: "root" or "sys".
    let owner: String?
    let cpu: Double          // percent of one core, may exceed 100 (as in Activity Monitor)
    let memory: UInt64       // bytes
    var id: Int32 { pid }
}

struct AppMemoryEntry: Identifiable {
    let name: String
    let memory: UInt64
    let processes: Int
    var id: String { name }
}

struct ProcessSnapshot {
    var count: Int
    var topCPU: [ProcEntry]
    var topMemory: [AppMemoryEntry]
}

/// Every process on the machine, system daemons included.
///
/// An unprivileged process can only read the CPU time of its own user's processes. `/bin/ps` is
/// setuid root, so CPU comes from the delta of ps's cumulative CPU time. Memory is the
/// phys_footprint (Activity Monitor's "Memory") where we may read it, otherwise ps's RSS.
final class ProcessSampler: @unchecked Sendable {
    private var lastCPUTime: [Int32: Double] = [:]
    private var lastTime: TimeInterval?
    private let myUID = getuid()
    private var nameCache: [String: (name: String, app: String)] = [:]

    func sample(topCPU: Int = 6, topMemory: Int = 4) -> ProcessSnapshot? {
        guard let rows = Self.runPS() else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        let dt = lastTime.map { now - $0 } ?? 0
        lastTime = now

        var cpuTimes: [Int32: Double] = [:]
        var entries: [ProcEntry] = []
        var perApp: [String: (memory: UInt64, count: Int)] = [:]
        entries.reserveCapacity(rows.count)

        for row in rows {
            cpuTimes[row.pid] = row.cpuSeconds
            var cpu = 0.0
            if dt > 0.2, let prev = lastCPUTime[row.pid], row.cpuSeconds >= prev {
                cpu = (row.cpuSeconds - prev) / dt * 100
            }
            let memory = Self.footprint(row.pid) ?? row.rssBytes
            let (name, app) = displayName(row.path)
            let owner: String? = row.uid == myUID ? nil : (row.uid == 0 ? "root" : "sys")
            entries.append(ProcEntry(pid: row.pid, name: name, owner: owner, cpu: cpu, memory: memory))
            let agg = perApp[app] ?? (0, 0)
            perApp[app] = (agg.memory + memory, agg.count + 1)
        }
        lastCPUTime = cpuTimes

        let cpuTop = entries
            .filter { $0.cpu >= 0.1 }
            .sorted { $0.cpu > $1.cpu }
            .prefix(topCPU)
        let memTop = perApp
            .map { AppMemoryEntry(name: $0.key, memory: $0.value.memory, processes: $0.value.count) }
            .sorted { $0.memory > $1.memory }
            .prefix(topMemory)

        return ProcessSnapshot(count: rows.count, topCPU: Array(cpuTop), topMemory: Array(memTop))
    }

    // MARK: Names

    /// "…/Google Chrome.app/…/Google Chrome Helper (Renderer).app/…/Google Chrome Helper (Renderer)"
    ///   → name "Chrome Helper (Renderer)", app "Google Chrome"
    /// "/usr/libexec/logd" → name "logd", app "logd"
    private func displayName(_ path: String) -> (String, String) {
        if let cached = nameCache[path] { return cached }
        let parts = path.split(separator: "/").map(String.init)
        let bundles = parts.compactMap { part -> String? in
            if part.hasSuffix(".app") { return String(part.dropLast(4)) }
            if part.hasSuffix(".xpc") {
                // "com.apple.Virtualization.VirtualMachine.xpc" -> "Virtualization.VirtualMachine"
                let comps = part.dropLast(4).split(separator: ".")
                return comps.count > 2 ? comps.suffix(2).joined(separator: ".") : String(part.dropLast(4))
            }
            return nil
        }
        let exe = parts.last ?? path
        let app = bundles.first ?? exe
        var name = bundles.last ?? exe
        // Inner helper bundles repeat the outer app's name: drop its first word, which is usually the vendor.
        if bundles.count > 1, name.hasPrefix(app + " "), let space = app.firstIndex(of: " ") {
            let vendor = app[..<space]
            if name.hasPrefix(vendor + " ") { name = String(name.dropFirst(vendor.count + 1)) }
        }
        let result = (name, app)
        if nameCache.count > 4000 { nameCache.removeAll() }
        nameCache[path] = result
        return result
    }

    // MARK: Sources

    private static func footprint(_ pid: Int32) -> UInt64? {
        var info = rusage_info_v4()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return r == 0 ? info.ri_phys_footprint : nil
    }

    private struct PSRow {
        let pid: Int32
        let uid: UInt32
        let rssBytes: UInt64
        let cpuSeconds: Double
        let path: String
    }

    private static func runPS() -> [PSRow]? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-Ao", "pid=,uid=,rss=,time=,comm="]
        task.environment = ["LC_ALL": "C"]      // decimal point, not comma
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }

        var rows: [PSRow] = []
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
            guard f.count == 5, let pid = Int32(f[0]), let uid = UInt32(f[1]), let rss = UInt64(f[2]),
                  let secs = parseCPUTime(f[3]) else { continue }
            rows.append(PSRow(pid: pid, uid: uid, rssBytes: rss * 1024, cpuSeconds: secs,
                              path: String(f[4]).trimmingCharacters(in: .whitespaces)))
        }
        return rows
    }

    /// ps time: "[dd-][hh:]mm:ss.ss"
    private static func parseCPUTime(_ s: Substring) -> Double? {
        var days = 0.0
        var rest = s
        if let dash = s.firstIndex(of: "-") {
            guard let d = Double(s[..<dash]) else { return nil }
            days = d
            rest = s[s.index(after: dash)...]
        }
        var total = 0.0
        for part in rest.split(separator: ":") {
            guard let v = Double(part) else { return nil }
            total = total * 60 + v
        }
        return days * 86400 + total
    }
}
