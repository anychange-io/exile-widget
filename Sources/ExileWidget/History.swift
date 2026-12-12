import Foundation
import SQLite3

/// One stored point: averages over a 30 s window.
struct HistoryPoint: Identifiable {
    let t: Date
    var cpu: Double         // 0...1
    var gpu: Double         // 0...1
    var memUsed: Double     // GB
    var swap: Double        // GB
    var netIn: Double       // bytes/s
    var netOut: Double
    var diskRead: Double    // bytes/s
    var diskWrite: Double
    var watts: Double       // whole-system draw
    var cpuTemp: Double     // °C
    var id: Date { t }
}

struct HistoryTopProcess: Identifiable {
    let name: String
    let windows: Int        // how many 30 s windows it was the busiest process
    let avgCPU: Double      // its average % while it was
    var id: String { name }
}

/// Local history in SQLite (~/Library/Application Support/Exile Widget/history.sqlite).
/// Monitor feeds every refresh; a row is written per 30 s window and kept for 7 days.
final class HistoryStore: @unchecked Sendable {
    static let window: TimeInterval = 30
    static let retention: TimeInterval = 7 * 86400

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "exile.history", qos: .utility)

    // Accumulator for the current window (main thread only).
    private var acc: [String: Double] = [:]
    private var count = 0
    private var windowStart = Date()
    private var topCPU: [String: (sum: Double, n: Int)] = [:]

    init() {
        queue.sync { open() }
    }

    private func open() {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let dir = base.appendingPathComponent("Exile Widget", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("history.sqlite").path
        guard sqlite3_open(path, &db) == SQLITE_OK else { db = nil; return }
        exec("PRAGMA journal_mode=WAL")
        exec("""
            CREATE TABLE IF NOT EXISTS samples (
              t INTEGER PRIMARY KEY,
              cpu REAL, gpu REAL, mem REAL, swap REAL,
              net_in REAL, net_out REAL, disk_r REAL, disk_w REAL,
              watts REAL, temp REAL,
              top_proc TEXT, top_cpu REAL)
            """)
        exec("DELETE FROM samples WHERE t < \(Int(Date().timeIntervalSince1970 - Self.retention))")
    }

    private func exec(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    // MARK: Recording

    @MainActor
    func record(_ s: MonitorState) {
        func add(_ k: String, _ v: Double?) { if let v { acc[k, default: 0] += v } }
        add("cpu", s.cpu?.total)
        add("gpu", s.gpu)
        add("mem", s.memory.map { Double($0.used) / 1_073_741_824 })
        add("swap", s.memory.map { Double($0.swapUsed) / 1_073_741_824 })
        add("net_in", s.network?.inPerSec)
        add("net_out", s.network?.outPerSec)
        add("disk_r", s.disk?.readPerSec)
        add("disk_w", s.disk?.writePerSec)
        add("watts", s.power?.systemWatts)
        add("temp", s.thermal?.cpu)
        count += 1
        if let p = s.processes?.topCPU.first, p.cpu >= 1 {
            let e = topCPU[p.name] ?? (0, 0)
            topCPU[p.name] = (e.sum + p.cpu, e.n + 1)
        }

        let now = Date()
        guard now.timeIntervalSince(windowStart) >= Self.window, count > 0 else { return }
        var row = acc.mapValues { $0 / Double(count) }
        // Busiest process of the window: the one most often on top.
        let top = topCPU.max { $0.value.n < $1.value.n }
        row["top_cpu"] = top.map { $0.value.sum / Double($0.value.n) }
        let topName = top?.key
        let t = Int(now.timeIntervalSince1970)
        acc = [:]; count = 0; topCPU = [:]; windowStart = now
        queue.async { [weak self] in self?.insert(t: t, row: row, topName: topName) }
    }

    private func insert(t: Int, row: [String: Double], topName: String?) {
        guard let db else { return }
        let cols = ["cpu", "gpu", "mem", "swap", "net_in", "net_out", "disk_r", "disk_w", "watts", "temp", "top_cpu"]
        let sql = "INSERT OR REPLACE INTO samples (t, \(cols.joined(separator: ", ")), top_proc) VALUES (?\(String(repeating: ", ?", count: cols.count + 1)))"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, Int64(t))
        for (i, c) in cols.enumerated() {
            if let v = row[c] { sqlite3_bind_double(stmt, Int32(i + 2), v) } else { sqlite3_bind_null(stmt, Int32(i + 2)) }
        }
        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let topName { sqlite3_bind_text(stmt, Int32(cols.count + 2), topName, -1, SQLITE_TRANSIENT) }
        else { sqlite3_bind_null(stmt, Int32(cols.count + 2)) }
        sqlite3_step(stmt)
        if t % 3600 < 30 { exec("DELETE FROM samples WHERE t < \(t - Int(Self.retention))") }
    }

    // MARK: Reading

    /// Points over the last `span` seconds, averaged into at most `buckets` buckets.
    func points(span: TimeInterval, buckets: Int = 240) -> [HistoryPoint] {
        queue.sync {
            guard let db else { return [] }
            let now = Int(Date().timeIntervalSince1970)
            var from = now - Int(span)
            // Bucket over the data that exists, not the whole span: on the first day a 24 h view
            // would otherwise squash a few hours into a handful of 6-minute buckets.
            var first: OpaquePointer?
            if sqlite3_prepare_v2(db, "SELECT min(t) FROM samples WHERE t >= \(from)", -1, &first, nil) == SQLITE_OK,
               sqlite3_step(first) == SQLITE_ROW, sqlite3_column_type(first, 0) != SQLITE_NULL {
                from = max(from, Int(sqlite3_column_int64(first, 0)))
            }
            sqlite3_finalize(first)
            let size = max((now - from) / buckets, Int(Self.window))
            let sql = """
                SELECT (t / \(size)) * \(size) AS b, avg(cpu), avg(gpu), avg(mem), avg(swap), avg(net_in), avg(net_out),
                       avg(disk_r), avg(disk_w), avg(watts), avg(temp)
                FROM samples WHERE t >= \(from) GROUP BY b ORDER BY b
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [HistoryPoint] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                func d(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
                out.append(HistoryPoint(t: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(stmt, 0))),
                                        cpu: d(1), gpu: d(2), memUsed: d(3), swap: d(4), netIn: d(5), netOut: d(6),
                                        diskRead: d(7), diskWrite: d(8), watts: d(9), cpuTemp: d(10)))
            }
            return out
        }
    }

    func topProcesses(span: TimeInterval, limit: Int = 8) -> [HistoryTopProcess] {
        queue.sync {
            guard let db else { return [] }
            let from = Int(Date().timeIntervalSince1970 - span)
            let sql = """
                SELECT top_proc, count(*), avg(top_cpu) FROM samples
                WHERE t >= \(from) AND top_proc IS NOT NULL
                GROUP BY top_proc ORDER BY count(*) DESC LIMIT \(limit)
                """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(stmt) }
            var out: [HistoryTopProcess] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let c = sqlite3_column_text(stmt, 0) else { continue }
                out.append(HistoryTopProcess(name: String(cString: c), windows: Int(sqlite3_column_int64(stmt, 1)),
                                             avgCPU: sqlite3_column_double(stmt, 2)))
            }
            return out
        }
    }
}
