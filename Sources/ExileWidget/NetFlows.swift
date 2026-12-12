import Darwin
import Foundation

/// One socket of one process, from `nettop` (no root needed, it sees every process).
struct NetConnection: Identifiable {
    let id: String
    let pid: Int32
    let app: String
    let proto: String            // "tcp" / "udp"
    let localAddr: String
    let localPort: Int?
    let remoteAddr: String?      // nil: unconnected socket (wildcard)
    let remotePort: Int?
    let iface: String
    let state: String
    var inRate: Double
    var outRate: Double
    var rate: Double { inRate + outRate }
    var isLoopback: Bool { iface.hasPrefix("lo") }

    /// The port that names the service: the remote one for outgoing connections, the local one
    /// for unconnected sockets (mDNS, DHCP…).
    var servicePort: Int? { remotePort ?? localPort }
}

/// A socket waiting for others to connect: a TCP listener, or a UDP socket bound to a fixed port.
struct ListeningPort: Identifiable {
    let proto: String
    let port: Int
    let app: String
    let pid: Int32
    /// Bound to every interface (reachable from the network), not only to this Mac.
    let exposed: Bool
    var id: String { "\(proto)/\(port)" }
}

struct NetFlowSnapshot {
    var connections: [NetConnection] = []   // active ones, busiest first
    var listening: [ListeningPort] = []
    var established = 0
    var sockets = 0
    var vpn: String?                        // utun interface carrying app traffic
    var interfaces: [String] = []           // physical interfaces with traffic
}

/// Per-connection rates come from the difference between two cheap snapshots of cumulative byte
/// counters (`nettop -L 1`, about 40 ms), the same trick as NetProcessSampler.
final class NetFlowSampler: @unchecked Sendable {
    private var last: [String: (UInt64, UInt64)] = [:]
    private var lastTime: TimeInterval?
    private var smoothed: [String: (Double, Double)] = [:]
    private var lastActive: [String: TimeInterval] = [:]
    private var names = ProcessNames()
    let dns = ReverseDNS()

    func sample() -> NetFlowSnapshot? {
        guard let text = Self.run() else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        let lines = text.split(separator: "\n")
        guard let header = lines.first else { return nil }
        let columns = header.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        func col(_ name: String) -> Int? { columns.firstIndex(of: name) }
        guard let cIface = col("interface"), let cState = col("state"),
              let cIn = col("bytes_in"), let cOut = col("bytes_out") else { return nil }

        struct Raw { var pid: Int32; var app: String; var proto: String; var local: (String, Int?); var remote: (String, Int?)?
                     var iface: String; var state: String; var bin: UInt64; var bout: UInt64 }
        var raws: [String: Raw] = [:]
        var listening: [String: ListeningPort] = [:]
        var pid: Int32 = -1
        var app = ""
        var sockets = 0

        for line in lines.dropFirst() {
            let f = line.split(separator: ",", omittingEmptySubsequences: false)
            guard f.count > max(cIface, cState, cIn, cOut) else { continue }
            let first = f[0]
            guard let socket = Self.socketLine(first) else {
                // Process line: "Code Helper.842"
                if let dot = first.lastIndex(of: "."), let p = Int32(first[first.index(after: dot)...]) {
                    pid = p
                    let fallback = String(first[..<dot])
                    app = p == 0 ? "kernel" : names.app(pid: p, fallback: fallback)
                }
                continue
            }
            guard pid >= 0 else { continue }
            sockets += 1
            let (proto, family, endpoints) = socket
            let parts = endpoints.components(separatedBy: "<->")
            guard parts.count == 2 else { continue }
            let local = Self.endpoint(parts[0], v6: family == "6")
            let remote = Self.endpoint(parts[1], v6: family == "6")
            let state = String(f[cState])
            let iface = String(f[cIface])

            let remoteKnown = remote.0 != "*" && (remote.1 ?? 0) != 0
            if !remoteKnown, let port = local.1, port > 0,
               state == "Listen" || (proto == "udp" && port < 49152) {
                let exposed = local.0 == "*" || !Self.isLoopback(local.0)
                // One row per port: several processes on 5353 (mDNS) become "a, b, c".
                let key = "\(proto)/\(port)"
                if let old = listening[key] {
                    let apps = old.app.components(separatedBy: ", ")
                    listening[key] = ListeningPort(proto: proto, port: port,
                                                   app: apps.contains(app) ? old.app : old.app + ", " + app,
                                                   pid: old.pid, exposed: exposed || old.exposed)
                } else {
                    listening[key] = ListeningPort(proto: proto, port: port, app: app, pid: pid, exposed: exposed)
                }
            }
            if state == "Listen" { continue }

            let bin = UInt64(f[cIn]) ?? 0, bout = UInt64(f[cOut]) ?? 0
            let key = "\(pid)|\(proto)\(family)|\(parts[0])|\(parts[1])"
            if var r = raws[key] {              // identical tuples (unbound UDP): sum
                r.bin += bin; r.bout += bout; raws[key] = r
            } else {
                raws[key] = Raw(pid: pid, app: app, proto: proto, local: local,
                                remote: remoteKnown ? remote : nil, iface: iface, state: state, bin: bin, bout: bout)
            }
        }

        let dt = lastTime.map { now - $0 } ?? 0
        defer {
            last = raws.mapValues { ($0.bin, $0.bout) }
            lastTime = now
        }

        var out = NetFlowSnapshot()
        out.sockets = sockets
        var ifaceTraffic: [String: Double] = [:]
        var next: [String: (Double, Double)] = [:]
        for (key, r) in raws {
            if r.state == "Established" { out.established += 1 }
            var rin = 0.0, rout = 0.0
            if dt > 0, let p = last[key], r.bin >= p.0, r.bout >= p.1 {
                rin = Double(r.bin - p.0) / dt
                rout = Double(r.bout - p.1) / dt
            }
            // Light smoothing so the diagram does not flicker between two snapshots.
            let s = smoothed[key] ?? (rin, rout)
            let sm = (s.0 * 0.35 + rin * 0.65, s.1 * 0.35 + rout * 0.65)
            next[key] = sm
            if rin + rout > 0 { lastActive[key] = now }
            ifaceTraffic[r.iface, default: 0] += rin + rout

            // Keep what moves, what moved in the last 20 s, and open TCP connections.
            let recent = now - (lastActive[key] ?? -100) < 20
            guard recent || r.state == "Established" else { continue }
            out.connections.append(NetConnection(
                id: key, pid: r.pid, app: r.app, proto: r.proto,
                localAddr: r.local.0, localPort: r.local.1,
                remoteAddr: r.remote?.0, remotePort: r.remote?.1,
                iface: r.iface, state: r.state,
                inRate: sm.0 < 1 ? 0 : sm.0, outRate: sm.1 < 1 ? 0 : sm.1))
        }
        smoothed = next
        lastActive = lastActive.filter { raws[$0.key] != nil }

        out.connections.sort { $0.rate != $1.rate ? $0.rate > $1.rate : $0.app < $1.app }
        out.listening = listening.values.sorted {
            $0.exposed != $1.exposed ? $0.exposed : ($0.port != $1.port ? $0.port < $1.port : $0.app < $1.app)
        }
        out.vpn = ifaceTraffic.filter { $0.key.hasPrefix("utun") && $0.value > 0 }.max { $0.value < $1.value }?.key
        out.interfaces = ifaceTraffic.filter { $0.value > 0 && ($0.key.hasPrefix("en") || $0.key.hasPrefix("bridge")) }
            .map(\.key).sorted()
        return out
    }

    /// "tcp4 1.2.3.4:5<->6.7.8.9:443" → ("tcp", "4", "1.2.3.4:5<->6.7.8.9:443")
    private static func socketLine(_ s: Substring) -> (String, String, String)? {
        guard s.count > 5 else { return nil }
        let head = s.prefix(5)
        guard head == "tcp4 " || head == "tcp6 " || head == "udp4 " || head == "udp6 " else { return nil }
        return (String(s.prefix(3)), String(s.dropFirst(3).prefix(1)), String(s.dropFirst(5)))
    }

    /// IPv4 is "addr:port", IPv6 is "addr.port"; "*" is a wildcard.
    private static func endpoint(_ s: String, v6: Bool) -> (String, Int?) {
        guard let sep = s.lastIndex(of: v6 ? "." : ":") else { return (s, nil) }
        var host = String(s[..<sep])
        let port = Int(s[s.index(after: sep)...])
        if let pct = host.firstIndex(of: "%") { host = String(host[..<pct]) }   // fe80::1%lo0
        if host.hasPrefix("::ffff:") { host = String(host.dropFirst(7)) }
        return (host, port)
    }

    static func isLoopback(_ ip: String) -> Bool { ip.hasPrefix("127.") || ip == "::1" }

    /// Addresses that never leave this Mac or the local network: no reverse DNS for these.
    static func isPrivate(_ ip: String) -> Bool {
        if isLoopback(ip) || ip.hasPrefix("10.") || ip.hasPrefix("192.168.") || ip.hasPrefix("169.254.")
            || ip.hasPrefix("fe80:") || ip.hasPrefix("fd") || ip.hasPrefix("fc") { return true }
        let o = ip.split(separator: ".").compactMap { Int($0) }
        if o.count == 4 {
            if o[0] == 172, (16...31).contains(o[1]) { return true }
            if o[0] == 100, (64...127).contains(o[1]) { return true }       // CGNAT
            if o[0] >= 224 { return true }                                  // multicast
        }
        return ip.hasPrefix("ff")
    }

    private static func run() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        task.arguments = ["-L", "1", "-x", "-n", "-J", "interface,state,bytes_in,bytes_out"]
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

/// Names for remote addresses, looked up in the background (the system resolver, so the same DNS
/// the Mac already uses) and cached. Until an answer arrives the address itself is shown.
final class ReverseDNS: @unchecked Sendable {
    private var cache: [String: String] = [:]      // "" = no name
    private var pending: Set<String> = []
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "exile.rdns", qos: .utility, attributes: .concurrent)
    private let slots = DispatchSemaphore(value: 4)
    var enabled = true

    func name(_ ip: String) -> String? {
        guard enabled, !NetFlowSampler.isPrivate(ip) else { return nil }
        lock.lock(); defer { lock.unlock() }
        if let n = cache[ip] { return n.isEmpty ? nil : n }
        if !pending.contains(ip), pending.count < 64 {
            pending.insert(ip)
            queue.async { [weak self] in self?.lookup(ip) }
        }
        return nil
    }

    private func lookup(_ ip: String) {
        slots.wait(); defer { slots.signal() }
        var hints = addrinfo(ai_flags: AI_NUMERICHOST, ai_family: AF_UNSPEC, ai_socktype: 0, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        var result = ""
        if getaddrinfo(ip, nil, &hints, &res) == 0, let ai = res {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(ai.pointee.ai_addr, ai.pointee.ai_addrlen, &host, socklen_t(host.count), nil, 0, NI_NAMEREQD) == 0 {
                result = String(cString: host)
            }
            freeaddrinfo(ai)
        }
        lock.lock()
        if cache.count > 4000 { cache.removeAll() }
        cache[ip] = result
        pending.remove(ip)
        lock.unlock()
    }

    /// "lb-140-82-113-25-iad.github.com" → "github.com"; "x.y.co.uk" → "y.co.uk".
    static func shortDomain(_ name: String) -> String {
        let labels = name.split(separator: ".")
        guard labels.count > 2 else { return name }
        let tld = labels[labels.count - 1], second = labels[labels.count - 2]
        let keep = tld.count == 2 && second.count <= 3 ? 3 : 2
        return labels.suffix(keep).joined(separator: ".")
    }
}

enum Services {
    private static let known: [Int: String] = [
        20: "ftp", 21: "ftp", 22: "ssh", 25: "smtp", 53: "dns", 67: "dhcp", 68: "dhcp", 80: "http",
        88: "kerberos", 110: "pop3", 123: "ntp", 137: "netbios", 138: "netbios", 139: "smb", 143: "imap",
        161: "snmp", 389: "ldap", 443: "https", 445: "smb", 465: "smtps", 500: "ipsec", 514: "syslog",
        548: "afp", 587: "smtp", 631: "ipp", 853: "dns-tls", 993: "imaps", 995: "pop3s", 1194: "openvpn",
        1900: "ssdp", 3000: "dev", 3306: "mysql", 3389: "rdp", 3478: "stun", 4070: "spotify", 4500: "ipsec",
        5000: "airplay", 5173: "vite", 5222: "xmpp", 5223: "apns", 5228: "fcm", 5353: "mdns", 5432: "postgres",
        5900: "vnc", 6379: "redis", 7000: "airplay", 8000: "http-dev", 8080: "http-alt", 8081: "metro",
        8443: "https-alt", 9418: "git", 11434: "ollama", 19302: "stun", 27017: "mongodb", 51820: "wireguard",
    ]

    static func name(_ port: Int, proto: String) -> String {
        if port == 443 && proto == "udp" { return "quic" }
        if let n = known[port] { return n }
        if let s = getservbyport(Int32(UInt16(port).bigEndian), proto), let n = s.pointee.s_name {
            return String(cString: n)
        }
        return proto
    }

    static func label(_ port: Int?, proto: String) -> String {
        guard let port else { return proto }
        return "\(port) \(name(port, proto: proto))"
    }
}
