import Foundation
import IOKit

struct FanState {
    let rpm: Double
    let maxRPM: Double
}

struct ThermalSample {
    var cpuP: Double?       // °C, average of P-core sensors
    var cpuE: Double?
    var gpu: Double?
    var hottest: Double?    // highest single CPU/GPU sensor
    var battery: Double?
    var ssd: Double?
    var fans: [FanState]
    var state: ProcessInfo.ThermalState

    var cpu: Double? {
        switch (cpuP, cpuE) {
        case let (p?, e?): return max(p, e)
        case let (p?, nil): return p
        case let (nil, e?): return e
        default: return nil
        }
    }
    /// macOS is slowing the machine down to cool it.
    var throttling: Bool { state == .serious || state == .critical }
}

/// Temperatures and fans from the SMC, readable without root. Keys differ between machines, so
/// they are discovered once by enumerating all SMC keys and grouping them by prefix:
/// Tp = P cores, Te = E cores, Tg = GPU, TB*T = battery, TH0x = SSD, F<n>Ac = fan speed.
final class ThermalSampler: @unchecked Sendable {
    private var smc: SMC?
    private var groups: [String: [UInt32]] = [:]
    private var fans: [(actual: UInt32, max: UInt32)] = []
    private let lock = NSLock()
    private var ready = false

    init() {
        DispatchQueue.global(qos: .utility).async { [weak self] in self?.discover() }
    }

    private func discover() {
        guard let smc = SMC() else { return }
        var groups: [String: [UInt32]] = [:]
        for key in smc.allKeys() {
            let name = SMC.string(key)
            let group: String?
            if name.hasPrefix("Tp") { group = "P" }
            else if name.hasPrefix("Te") { group = "E" }
            else if name.hasPrefix("Tg") { group = "G" }
            else if name.hasPrefix("TB"), name.hasSuffix("T") { group = "B" }
            else if name == "TH0x" { group = "S" }
            else { group = nil }
            guard let group, let v = smc.float(key), v > 5, v < 130 else { continue }
            groups[group, default: []].append(key)
        }
        // Many sensors per group: a handful is plenty for an average and keeps each read cheap.
        for (g, keys) in groups { groups[g] = Array(keys.prefix(g == "P" ? 24 : 12)) }

        var fans: [(UInt32, UInt32)] = []
        if let n = smc.bytes(SMC.fourcc("FNum"))?.first {
            for i in 0..<Int(n) {
                fans.append((SMC.fourcc("F\(i)Ac"), SMC.fourcc("F\(i)Mx")))
            }
        }
        lock.lock()
        self.smc = smc
        self.groups = groups
        self.fans = fans
        self.ready = true
        lock.unlock()
    }

    func sample() -> ThermalSample {
        var s = ThermalSample(fans: [], state: ProcessInfo.processInfo.thermalState)
        lock.lock(); defer { lock.unlock() }
        guard ready, let smc else { return s }

        func values(_ g: String) -> [Double] {
            (groups[g] ?? []).compactMap { smc.float($0) }.filter { $0 > 5 && $0 < 130 }
        }
        func avg(_ v: [Double]) -> Double? { v.isEmpty ? nil : v.reduce(0, +) / Double(v.count) }
        let p = values("P"), e = values("E"), g = values("G")
        s.cpuP = avg(p)
        s.cpuE = avg(e)
        s.gpu = avg(g)
        s.hottest = (p + e + g).max()
        s.battery = avg(values("B"))
        s.ssd = avg(values("S"))
        s.fans = fans.compactMap { f in
            guard let rpm = smc.float(f.actual) else { return nil }
            return FanState(rpm: max(rpm, 0), maxRPM: smc.float(f.max) ?? 0)
        }
        return s
    }
}

/// Minimal AppleSMC client (the user client accepts reads from unprivileged processes).
/// SMCKeyData_t is 80 bytes: key @0, keyInfo.dataSize @28, keyInfo.dataType @32,
/// result @40, data8 (command) @42, data32 @44, bytes[32] @48.
final class SMC {
    private var connection: io_connect_t = 0

    init?() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    }

    deinit { IOServiceClose(connection) }

    static func fourcc(_ s: String) -> UInt32 { s.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }
    static func string(_ v: UInt32) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8((v >> $0) & 0xff) }, encoding: .ascii) ?? "????"
    }

    private func call(_ input: [UInt8]) -> [UInt8]? {
        var inp = input
        var out = [UInt8](repeating: 0, count: 80)
        var outSize = 80
        let r = IOConnectCallStructMethod(connection, 2, &inp, 80, &out, &outSize)
        return r == KERN_SUCCESS && out[40] == 0 ? out : nil
    }

    private static func put32(_ b: inout [UInt8], _ off: Int, _ v: UInt32) {
        for i in 0..<4 { b[off + i] = UInt8((v >> (8 * UInt32(i))) & 0xff) }
    }
    private static func get32(_ b: [UInt8], _ off: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(b[off + $1]) << (8 * UInt32($1)) }
    }

    private var infoCache: [UInt32: (size: UInt32, type: UInt32)] = [:]

    private func info(_ key: UInt32) -> (size: UInt32, type: UInt32)? {
        if let i = infoCache[key] { return i }
        var b = [UInt8](repeating: 0, count: 80)
        Self.put32(&b, 0, key)
        b[42] = 9                                   // kSMCGetKeyInfo
        guard let o = call(b) else { return nil }
        let i = (Self.get32(o, 28), Self.get32(o, 32))
        infoCache[key] = i
        return i
    }

    func bytes(_ key: UInt32) -> [UInt8]? {
        guard let (size, _) = info(key), size > 0, size <= 32 else { return nil }
        var b = [UInt8](repeating: 0, count: 80)
        Self.put32(&b, 0, key)
        Self.put32(&b, 28, size)
        b[42] = 5                                   // kSMCReadKey
        guard let o = call(b) else { return nil }
        return Array(o[48..<48 + Int(size)])
    }

    /// Apple Silicon reports temperatures and fan speeds as little-endian Float32 ("flt ").
    func float(_ key: UInt32) -> Double? {
        guard let (_, type) = info(key), type == Self.fourcc("flt "),
              let b = bytes(key), b.count == 4 else { return nil }
        return Double(b.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
    }

    func allKeys() -> [UInt32] {
        guard let countBytes = bytes(Self.fourcc("#KEY")) else { return [] }
        let count = countBytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        var keys: [UInt32] = []
        keys.reserveCapacity(Int(count))
        for i in 0..<count {
            var b = [UInt8](repeating: 0, count: 80)
            b[42] = 8                               // kSMCGetKeyFromIndex
            Self.put32(&b, 44, i)
            if let o = call(b) { keys.append(Self.get32(o, 0)) }
        }
        return keys
    }
}
