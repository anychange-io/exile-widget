import AppKit
import QuartzCore

/// Right side of the desktop: where the network traffic goes. Processes on the left, the ports
/// (services) they talk to on the right, linked by curves along which particles flow the way the
/// data does: downloads towards the process, uploads towards the port. Below: the open
/// connections, and the ports this Mac listens on.
final class NetStageView: StageCanvas {
    static let width: CGFloat = 380

    struct Parts: Equatable {
        var diagram = true, connections = true, listening = true
    }

    private(set) var parts = Parts()
    private static let rows = 7, rowH: CGFloat = 32, listRows = 10, listH: CGFloat = 17

    static func height(_ p: Parts) -> CGFloat {
        var h: CGFloat = 72
        if p.diagram { h += 26 + 20 + CGFloat(rows) * rowH }
        if p.connections { h += 26 + 20 + CGFloat(listRows) * listH }
        if p.listening { h += 26 + 20 + CGFloat(listRows) * listH }
        return h
    }

    // Header
    private var ifaceText: CATextLayer!, downText: CATextLayer!, upText: CATextLayer!, countText: CATextLayer!
    // Diagram
    private var appName: [CATextLayer] = [], appRate: [CATextLayer] = []
    private var portName: [CATextLayer] = [], portHosts: [CATextLayer] = []
    private var diagramTop: CGFloat = 0
    private let links = CALayer()
    private var linkSignature = ""
    private var emptyText: CATextLayer?
    // Lists
    private var connApp: [CATextLayer] = [], connHost: [CATextLayer] = [], connRate: [CATextLayer] = []
    private var listenPort: [CATextLayer] = [], listenApp: [CATextLayer] = [], listenScope: [CATextLayer] = []

    init(parts: Parts) {
        self.parts = parts
        super.init(size: CGSize(width: Self.width, height: Self.height(parts)))
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Show or hide parts: the layers are rebuilt for the new height.
    func configure(_ p: Parts) {
        guard p != parts else { return }
        parts = p
        let size = CGSize(width: Self.width, height: Self.height(p))
        setFrameSize(size)
        root.frame = CGRect(origin: .zero, size: size)
        guard built else { return }
        root.sublayers?.forEach { $0.removeFromSuperlayer() }
        links.sublayers?.forEach { $0.removeFromSuperlayer() }
        linkSignature = ""
        appName = []; appRate = []; portName = []; portHosts = []
        connApp = []; connHost = []; connRate = []
        listenPort = []; listenApp = []; listenScope = []
        build()
    }

    override func build() {
        let w = Self.width
        addLabel("Mrežni tokovi", CGRect(x: 0, y: 0, width: 160, height: 14))
        ifaceText = text(at: CGRect(x: 150, y: 0, width: w - 150, height: 14), align: .right)
        downText = text(at: CGRect(x: 0, y: 20, width: 185, height: 26))
        upText = text(at: CGRect(x: 190, y: 20, width: w - 190, height: 26))
        countText = text(at: CGRect(x: 0, y: 50, width: w, height: 15))
        var y: CGFloat = 72

        if parts.diagram {
            y += 26
            addLabel("Proces  ↔  port", CGRect(x: 0, y: y, width: 200, height: 14))
            y += 20
            diagramTop = y
            links.frame = root.bounds
            root.addSublayer(links)
            for i in 0..<Self.rows {
                let ry = y + CGFloat(i) * Self.rowH
                appName.append(text(at: CGRect(x: 0, y: ry, width: 118, height: 15), align: .right))
                appRate.append(text(at: CGRect(x: 0, y: ry + 15, width: 118, height: 13), align: .right))
                portName.append(text(at: CGRect(x: 258, y: ry, width: w - 258, height: 15)))
                portHosts.append(text(at: CGRect(x: 258, y: ry + 15, width: w - 258, height: 13)))
            }
            emptyText = text(at: CGRect(x: 0, y: y + 2 * Self.rowH, width: w, height: 15), align: .center)
            y += CGFloat(Self.rows) * Self.rowH
        }
        if parts.connections {
            y += 26
            addLabel("Aktivne veze", CGRect(x: 0, y: y, width: 200, height: 14))
            y += 20
            for i in 0..<Self.listRows {
                let ry = y + CGFloat(i) * Self.listH
                connApp.append(text(at: CGRect(x: 0, y: ry, width: 96, height: 15)))
                connHost.append(text(at: CGRect(x: 100, y: ry, width: 190, height: 15)))
                connRate.append(text(at: CGRect(x: 290, y: ry, width: w - 290, height: 15), align: .right))
            }
            y += CGFloat(Self.listRows) * Self.listH
        }
        if parts.listening {
            y += 26
            addLabel("Otvoreni portovi", CGRect(x: 0, y: y, width: 200, height: 14))
            y += 20
            for i in 0..<Self.listRows {
                let ry = y + CGFloat(i) * Self.listH
                listenPort.append(text(at: CGRect(x: 0, y: ry, width: 112, height: 15)))
                listenApp.append(text(at: CGRect(x: 116, y: ry, width: 160, height: 15)))
                listenScope.append(text(at: CGRect(x: 276, y: ry, width: w - 276, height: 15), align: .right))
            }
        }
    }

    func setActive(_ on: Bool) { links.isHidden = !on }

    // MARK: Update

    private struct Node { var key: String; var label: String; var inRate = 0.0; var outRate = 0.0; var count = 0
                          var hosts: [String: Double] = [:] ; var rate: Double { inRate + outRate } }

    func update(_ snap: NetFlowSnapshot?, network: NetworkSample?, dns: ReverseDNS,
                loopback: Bool, brightness b: CGFloat) {
        guard built else { return }
        brightness = b
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        // Header
        var where_: [String] = []
        if let s = snap {
            where_ += s.interfaces.map { $0 == "en0" ? "Wi-Fi en0" : $0 }
            if let v = s.vpn { where_.append("VPN \(v)") }
        }
        set(ifaceText, where_.joined(separator: " · "), size: 10.5, alpha: 0.45)
        set(downText, "↓ " + Fmt.rate(network?.inPerSec ?? 0), size: 19, weight: .light, alpha: 0.92)
        set(upText, "↑ " + Fmt.rate(network?.outPerSec ?? 0), size: 19, weight: .light, alpha: 0.92)
        guard let snap else {
            set(countText, "čekam nettop…", size: 11, alpha: 0.4)
            return
        }
        let exposed = snap.listening.filter(\.exposed).count
        set(countText, "\(snap.established) veza · \(snap.sockets) socketa · \(snap.listening.count) portova otvoreno"
            + (exposed > 0 ? " (\(exposed) ka mreži)" : ""), size: 11, alpha: 0.5)

        let conns = snap.connections.filter { loopback || !$0.isLoopback }
        func host(_ c: NetConnection, short: Bool) -> String {
            guard let ip = c.remoteAddr else { return c.isLoopback ? "ovaj Mac" : "bez veze" }
            if NetFlowSampler.isLoopback(ip) { return "ovaj Mac" }
            if NetFlowSampler.isPrivate(ip) { return ip }
            if let n = dns.name(ip) { return short ? ReverseDNS.shortDomain(n) : n }
            return ip
        }

        if parts.diagram { diagram(conns, host: host) }
        if parts.connections { connectionList(conns, host: host) }
        if parts.listening { listeningList(snap.listening) }
    }

    private func diagram(_ conns: [NetConnection], host: (NetConnection, Bool) -> String) {
        var apps: [String: Node] = [:], ports: [String: Node] = [:]
        var pairs: [String: (app: String, port: String, inRate: Double, outRate: Double)] = [:]
        for c in conns {
            let pk = "\(c.proto)/\(c.servicePort ?? 0)"
            var a = apps[c.app] ?? Node(key: c.app, label: c.app)
            a.inRate += c.inRate; a.outRate += c.outRate; a.count += 1
            apps[c.app] = a
            var p = ports[pk] ?? Node(key: pk, label: Services.label(c.servicePort, proto: c.proto))
            p.inRate += c.inRate; p.outRate += c.outRate; p.count += 1
            if c.remoteAddr != nil { p.hosts[host(c, true), default: 0] += c.rate + 0.001 }
            ports[pk] = p
            let key = c.app + "|" + pk
            var pair = pairs[key] ?? (c.app, pk, 0, 0)
            pair.inRate += c.inRate; pair.outRate += c.outRate
            pairs[key] = pair
        }
        func rank(_ n: [String: Node]) -> [Node] {
            n.values.sorted { $0.rate != $1.rate ? $0.rate > $1.rate : ($0.count != $1.count ? $0.count > $1.count : $0.key < $1.key) }
        }
        let topApps = Array(rank(apps).prefix(Self.rows)), topPorts = Array(rank(ports).prefix(Self.rows))
        let maxRate = max(topApps.map(\.rate).max() ?? 0, 1)

        // Center the columns vertically on the diagram area.
        func rowY(_ i: Int, of n: Int) -> CGFloat {
            diagramTop + CGFloat(Self.rows - n) * Self.rowH / 2 + CGFloat(i) * Self.rowH
        }
        for i in 0..<Self.rows {
            if i < topApps.count {
                let a = topApps[i], y = rowY(i, of: topApps.count)
                move(appName[i], y: y); move(appRate[i], y: y + 15)
                let share = a.rate / maxRate
                set(appName[i], a.label, size: 11.5, alpha: 0.5 + 0.4 * share)
                set(appRate[i], a.rate > 0 ? "↓\(Self.short(a.inRate))  ↑\(Self.short(a.outRate))" : "\(a.count) veza",
                    size: 9.5, alpha: 0.38)
            } else {
                set(appName[i], "", size: 11.5, alpha: 0); set(appRate[i], "", size: 9.5, alpha: 0)
            }
            if i < topPorts.count {
                let p = topPorts[i], y = rowY(i, of: topPorts.count)
                move(portName[i], y: y); move(portHosts[i], y: y + 15)
                set(portName[i], p.label + (p.rate > 0 ? "   " + Self.short(p.rate) + "/s" : ""),
                    size: 11.5, alpha: 0.5 + 0.4 * p.rate / max(topPorts[0].rate, 1))
                let hosts = p.hosts.sorted { $0.value > $1.value }.map(\.key)
                let shown = hosts.prefix(2).joined(separator: ", ")
                set(portHosts[i], hosts.count > 2 ? shown + " +\(hosts.count - 2)" : shown, size: 9.5, alpha: 0.38)
            } else {
                set(portName[i], "", size: 11.5, alpha: 0); set(portHosts[i], "", size: 9.5, alpha: 0)
            }
        }
        if let e = emptyText {
            set(e, topApps.isEmpty ? "nema aktivnih veza" : "", size: 11, alpha: 0.35)
        }

        // Links, rebuilt only when the picture changes (rebuilding restarts the particle streams).
        let appIndex = Dictionary(uniqueKeysWithValues: topApps.enumerated().map { ($1.key, $0) })
        let portIndex = Dictionary(uniqueKeysWithValues: topPorts.enumerated().map { ($1.key, $0) })
        var drawn: [(Int, Int, Int, Int, Int)] = []
        for pair in pairs.values {
            guard let ai = appIndex[pair.app], let pi = portIndex[pair.port] else { continue }
            drawn.append((ai, pi, Self.level(pair.inRate), Self.level(pair.outRate),
                          Int(((pair.inRate + pair.outRate) / maxRate * 3).rounded())))
        }
        drawn.sort { ($0.0, $0.1) < ($1.0, $1.1) }
        let signature = "\(topApps.count)/\(topPorts.count)/\(brightness):" + drawn.map { "\($0)" }.joined()
        guard signature != linkSignature else { return }
        linkSignature = signature
        links.sublayers?.forEach { $0.removeFromSuperlayer() }

        for (ai, pi, inLevel, outLevel, weight) in drawn {
            let a = CGPoint(x: 124, y: rowY(ai, of: topApps.count) + 9)
            let b = CGPoint(x: 252, y: rowY(pi, of: topPorts.count) + 9)
            let path = CGMutablePath()
            path.move(to: a)
            path.addCurve(to: b, control1: CGPoint(x: 188, y: a.y), control2: CGPoint(x: 188, y: b.y))

            let line = CAShapeLayer()
            line.path = path
            line.fillColor = nil
            line.strokeColor = white(0.07 + 0.08 * CGFloat(weight))
            line.lineWidth = 0.8 + 0.4 * CGFloat(weight)
            links.addSublayer(line)

            if outLevel > 0 { links.addSublayer(stream(path, level: outLevel, alpha: 0.55)) }
            if inLevel > 0 {
                let back = CGMutablePath()
                back.move(to: b)
                back.addCurve(to: a, control1: CGPoint(x: 188, y: b.y), control2: CGPoint(x: 188, y: a.y))
                links.addSublayer(stream(back, level: inLevel, alpha: 0.9))
            }
        }
    }

    /// Particles travelling along `path`, evenly spaced: a replicator of one animated dot.
    private func stream(_ path: CGPath, level: Int, alpha: CGFloat) -> CALayer {
        let counts = [0, 2, 3, 5, 7], durations = [0, 2.8, 2.1, 1.5, 1.05]
        let n = counts[level], d = durations[level]
        let r = CAReplicatorLayer()
        r.frame = root.bounds
        r.instanceCount = n
        r.instanceDelay = d / Double(n)

        let dot = CALayer()
        dot.bounds = CGRect(x: 0, y: 0, width: 6, height: 6)
        dot.contents = Self.particle
        dot.opacity = 0
        dot.compositingFilter = "plusL"

        let move = CAKeyframeAnimation(keyPath: "position")
        move.path = path
        move.calculationMode = .paced
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, Float(alpha * brightness), Float(alpha * brightness), 0]
        fade.keyTimes = [0, 0.12, 0.85, 1]
        let g = CAAnimationGroup()
        g.animations = [move, fade]
        g.duration = d
        g.repeatCount = .infinity
        dot.add(g, forKey: "flow")
        r.addSublayer(dot)
        return r
    }

    private func connectionList(_ conns: [NetConnection], host: (NetConnection, Bool) -> String) {
        let rows = conns.filter { $0.remoteAddr != nil }
        for i in 0..<Self.listRows {
            guard i < rows.count else {
                set(connApp[i], i == 0 ? "—" : "", size: 11, alpha: 0.35)
                set(connHost[i], "", size: 11, alpha: 0); set(connRate[i], "", size: 10.5, alpha: 0)
                continue
            }
            let c = rows[i]
            let more = i == Self.listRows - 1 && rows.count > Self.listRows
            if more {
                set(connApp[i], "+\(rows.count - i) još", size: 11, alpha: 0.35)
                set(connHost[i], "", size: 11, alpha: 0); set(connRate[i], "", size: 10.5, alpha: 0)
                continue
            }
            set(connApp[i], c.app, size: 11, alpha: 0.5)
            let port = c.remotePort.map { "\($0) \(Services.name($0, proto: c.proto))" } ?? c.proto
            set(connHost[i], "\(host(c, false))  ·  \(port)", size: 11, alpha: c.rate > 0 ? 0.8 : 0.5)
            let rate = c.rate > 0 ? "↓\(Self.short(c.inRate))  ↑\(Self.short(c.outRate))"
                                  : (c.state == "Established" ? "otvorena" : c.state.lowercased())
            set(connRate[i], rate, size: 10.5, alpha: c.rate > 0 ? 0.6 : 0.3)
        }
    }

    private func listeningList(_ ports: [ListeningPort]) {
        for i in 0..<Self.listRows {
            guard i < ports.count else {
                set(listenPort[i], i == 0 ? "—" : "", size: 11, alpha: 0.35)
                set(listenApp[i], "", size: 11, alpha: 0); set(listenScope[i], "", size: 10.5, alpha: 0)
                continue
            }
            if i == Self.listRows - 1 && ports.count > Self.listRows {
                set(listenPort[i], "+\(ports.count - i) još", size: 11, alpha: 0.35)
                set(listenApp[i], "", size: 11, alpha: 0); set(listenScope[i], "", size: 10.5, alpha: 0)
                continue
            }
            let l = ports[i]
            // A TCP server reachable from the network is the one worth noticing.
            let notable = l.exposed && l.proto == "tcp"
            set(listenPort[i], "\(l.proto) \(l.port) \(Services.name(l.port, proto: l.proto))", size: 11,
                alpha: notable ? 0.85 : 0.6, color: notable ? Self.warn : nil)
            set(listenApp[i], l.app, size: 11, alpha: 0.5)
            set(listenScope[i], l.exposed ? "ka mreži" : "samo ovaj Mac", size: 10.5,
                alpha: l.exposed ? 0.7 : 0.3, color: notable ? Self.warn : nil)
        }
    }

    // MARK: Helpers

    static let warn = NSColor(red: 1.0, green: 0.68, blue: 0.32, alpha: 1)

    private func move(_ t: CATextLayer, y: CGFloat) {
        if t.frame.minY != y { t.frame.origin.y = y }
    }

    /// 0: nothing worth drawing; 1–4: more and faster particles.
    private static func level(_ rate: Double) -> Int {
        switch rate {
        case ..<200: return 0
        case ..<20_000: return 1
        case ..<300_000: return 2
        case ..<3_000_000: return 3
        default: return 4
        }
    }

    static func short(_ bytesPerSec: Double) -> String {
        let v = bytesPerSec
        if v < 1000 { return String(format: "%.0fB", v) }
        if v < 1_000_000 { return String(format: v < 10_000 ? "%.1fK" : "%.0fK", v / 1000) }
        if v < 1_000_000_000 { return String(format: v < 10_000_000 ? "%.1fM" : "%.0fM", v / 1_000_000) }
        return String(format: "%.1fG", v / 1_000_000_000)
    }
}
