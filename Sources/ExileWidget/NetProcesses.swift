import Foundation

struct NetAppEntry: Identifiable {
    let name: String
    let inPerSec: Double
    let outPerSec: Double
    var id: String { name }
}

/// Which apps are using the network, from `nettop`. Delta mode (`-d -L 2`) costs about 1.4 s of CPU
/// per run, so one cheap snapshot (`-L 1`, ~10 ms) of cumulative per-process byte counters is
/// taken instead, and rates come from the difference between snapshots.
final class NetProcessSampler: @unchecked Sendable {
    private var last: [Int32: (inBytes: UInt64, outBytes: UInt64)] = [:]
    private var lastTime: TimeInterval?
    private var names = ProcessNames()

    func sample(top: Int = 3) -> [NetAppEntry] {
        guard let text = Self.run() else { return [] }
        let now = ProcessInfo.processInfo.systemUptime
        var current: [Int32: (UInt64, UInt64)] = [:]
        var fallbackName: [Int32: String] = [:]

        for line in text.split(separator: "\n").dropFirst() {          // header: ",bytes_in,bytes_out,"
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count >= 3, let dot = f[0].lastIndex(of: "."),
                  let pid = Int32(f[0][f[0].index(after: dot)...]),
                  let bin = UInt64(f[1]), let bout = UInt64(f[2]) else { continue }
            current[pid] = (bin, bout)
            fallbackName[pid] = String(f[0][..<dot])
        }

        defer { last = current; lastTime = now }
        guard let lastTime, now > lastTime else { return [] }
        let dt = now - lastTime

        var perApp: [String: (Double, Double)] = [:]
        for (pid, c) in current {
            guard let p = last[pid], c.0 >= p.inBytes, c.1 >= p.outBytes else { continue }
            let rin = Double(c.0 - p.inBytes) / dt, rout = Double(c.1 - p.outBytes) / dt
            guard rin + rout > 0 else { continue }
            let app = pid == 0 ? "kernel" : names.app(pid: pid, fallback: fallbackName[pid] ?? "pid \(pid)")
            let a = perApp[app] ?? (0, 0)
            perApp[app] = (a.0 + rin, a.1 + rout)
        }
        var entries: [NetAppEntry] = []
        for (name, rates) in perApp where rates.0 + rates.1 >= 512 {
            entries.append(NetAppEntry(name: name, inPerSec: rates.0, outPerSec: rates.1))
        }
        entries.sort { ($0.inPerSec + $0.outPerSec) > ($1.inPerSec + $1.outPerSec) }
        return Array(entries.prefix(top))
    }

    private static func run() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        task.arguments = ["-P", "-L", "1", "-x", "-n", "-J", "bytes_in,bytes_out"]
        task.environment = ["LC_ALL": "C"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
