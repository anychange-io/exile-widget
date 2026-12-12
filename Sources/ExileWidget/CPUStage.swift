import AppKit
import QuartzCore

/// Center-of-desktop view of the CPU:
///
///   busiest processes ──particles──▶  P cores · E cores (each one's real load and clock)  ·  power
///
/// Unlike the GPU, per-core activity is real here: IOReport gives every core's idle/active
/// residency and its frequency steps. Which core a given process runs on is not exposed,
/// so process streams flow into the CPU as a whole.
final class CPUStageView: StageCanvas {
    static let size = CGSize(width: 860, height: 320)

    private let procX: CGFloat = 0, procW: CGFloat = 190
    private let coresX: CGFloat = 320, coresW: CGFloat = 220
    private let powerX: CGFloat = 660
    private let rows = 5, rowTop: CGFloat = 92, rowStep: CGFloat = 30
    private let pTop: CGFloat = 92, eTop: CGFloat = 176
    private var input: CGPoint { CGPoint(x: coresX - 18, y: 150) }

    private let pCount: Int, eCount: Int
    private var title = CATextLayer(), subtitle = CATextLayer()
    private var procNames: [CATextLayer] = [], procValues: [CATextLayer] = []
    private var procEmitters: [CAEmitterLayer] = [], procGuides: [CAShapeLayer] = []
    private var pLabel = CATextLayer(), eLabel = CATextLayer()
    private var pCores: [CALayer] = [], eCores: [CALayer] = []
    private var pFreq: [CATextLayer] = [], eFreq: [CATextLayer] = []
    private var powerBig = CATextLayer(), powerSplit = CATextLayer(), tempLine = CATextLayer()
    private var pBars: [CALayer] = [], eBars: [CALayer] = []
    private var pRange = CATextLayer(), eRange = CATextLayer()
    private var footer = CATextLayer()
    private var active = true

    init(performanceCores: Int, efficiencyCores: Int) {
        pCount = max(performanceCores, 1)
        eCount = max(efficiencyCores, 1)
        super.init(size: Self.size)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Building

    override func build() {
        let W = Self.size.width
        title = text(at: CGRect(x: 0, y: 0, width: W, height: 14), align: .center)
        subtitle = text(at: CGRect(x: 0, y: 18, width: W, height: 16), align: .center)

        // Processes.
        addLabel("Procesi", CGRect(x: procX, y: 66, width: procW, height: 12))
        for i in 0..<rows {
            let y = rowTop + CGFloat(i) * rowStep
            procNames.append(text(at: CGRect(x: procX, y: y, width: procW - 56, height: 16)))
            procValues.append(text(at: CGRect(x: procX + procW - 56, y: y, width: 56, height: 16), align: .right))
            let start = CGPoint(x: procX + procW + 8, y: y + 8)
            procGuides.append(guide(from: start, to: input))
            procEmitters.append(emitter(from: start, to: input, alpha: 0.8))
        }

        // Cores: two rows, each core a glow whose strength is that core's real activity.
        pLabel = text(at: CGRect(x: coresX, y: 66, width: coresW + 40, height: 12))
        eLabel = text(at: CGRect(x: coresX, y: eTop - 26, width: coresW + 40, height: 12))
        (pCores, pFreq) = coreRow(count: pCount, top: pTop, size: 30)
        (eCores, eFreq) = coreRow(count: eCount, top: eTop, size: 26)

        // Power and frequency residency per cluster.
        addLabel("Potrošnja", CGRect(x: powerX, y: 66, width: 200, height: 12))
        powerBig = text(at: CGRect(x: powerX, y: 84, width: 200, height: 40))
        powerSplit = text(at: CGRect(x: powerX, y: 126, width: 200, height: 16))
        tempLine = text(at: CGRect(x: powerX, y: 142, width: 200, height: 16))
        addLabel("P frekvencije", CGRect(x: powerX, y: 164, width: 200, height: 10), size: 8)
        (pBars, pRange) = strip(top: 174, steps: max(PMGR.table("voltage-states5-sram").count, 1))
        addLabel("E frekvencije", CGRect(x: powerX, y: 222, width: 200, height: 10), size: 8)
        (eBars, eRange) = strip(top: 236, steps: max(PMGR.table("voltage-states1-sram").count, 1))

        footer = text(at: CGRect(x: 0, y: 296, width: W, height: 16), align: .center)
    }

    private func coreRow(count: Int, top: CGFloat, size: CGFloat) -> ([CALayer], [CATextLayer]) {
        let step = coresW / CGFloat(count)
        var cores: [CALayer] = [], labels: [CATextLayer] = []
        for i in 0..<count {
            let cx = coresX + step * (CGFloat(i) + 0.5)
            cores.append(glowPoint(at: CGRect(x: cx - size / 2, y: top, width: size, height: size)))
            labels.append(text(at: CGRect(x: cx - 22, y: top + size + 2, width: 44, height: 12), align: .center))
        }
        return (cores, labels)
    }

    private func strip(top: CGFloat, steps: Int) -> ([CALayer], CATextLayer) {
        let width: CGFloat = 196
        let gap: CGFloat = steps > 12 ? 3 : 5
        let barW = (width - gap * CGFloat(steps - 1)) / CGFloat(steps)
        var bars: [CALayer] = []
        for i in 0..<steps {
            let x = powerX + CGFloat(i) * (barW + gap)
            let track = CALayer()
            track.frame = CGRect(x: x, y: top + 30, width: barW, height: 1)
            track.backgroundColor = white(0.12)
            root.addSublayer(track)
            let b = CALayer()
            b.anchorPoint = CGPoint(x: 0.5, y: 1)
            b.bounds = CGRect(x: 0, y: 0, width: barW, height: 1)
            b.position = CGPoint(x: x + barW / 2, y: top + 30)
            b.backgroundColor = white(0.5)
            root.addSublayer(b)
            bars.append(b)
        }
        let range = text(at: CGRect(x: powerX, y: top + 33, width: width, height: 11))
        return (bars, range)
    }

    // MARK: Updating

    func update(soc: CPUSocSample?, processes: ProcessSnapshot?, load: (Double, Double, Double),
                thermal: ThermalSample?, brightness: CGFloat) {
        guard built else { return }
        self.brightness = brightness
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let p = soc?.clusters.first { $0.cluster == "P" }
        let e = soc?.clusters.first { $0.cluster == "E" }
        set(title, "CPU", size: 10, weight: .semibold, alpha: 0.34, kern: 3)
        var sub = "\(SystemInfo.chip) · \(pCount)P + \(eCount)E"
        if let m = p?.maxMHz { sub += String(format: " · P do %.0f MHz", m) }
        if let m = e?.maxMHz { sub += String(format: " · E do %.0f MHz", m) }
        set(subtitle, sub, size: 11, alpha: 0.4)

        // Processes and their streams.
        let top = Array((processes?.topCPU ?? []).prefix(rows))
        for i in 0..<rows {
            if i < top.count {
                let proc = top[i]
                set(procNames[i], proc.name, size: 12, alpha: 0.72)
                set(procValues[i], Fmt.cpu(proc.cpu), size: 12, alpha: 0.5)
                procEmitters[i].setValue(Float(rate(proc.cpu / 100)), forKeyPath: "emitterCells.p.birthRate")
                procGuides[i].strokeColor = white(0.07)
            } else {
                set(procNames[i], i == 0 ? "—" : "", size: 12, alpha: 0.3)
                set(procValues[i], "", size: 12, alpha: 0.5)
                procEmitters[i].setValue(Float(0), forKeyPath: "emitterCells.p.birthRate")
                procGuides[i].strokeColor = nil
            }
        }

        set(pLabel, clusterLine("Performance", p), size: 9.5, weight: .semibold, alpha: 0.34, kern: 1.5)
        set(eLabel, clusterLine("Efficiency", e), size: 9.5, weight: .semibold, alpha: 0.34, kern: 1.5)

        let cores = soc?.cores ?? []
        let pc = cores.filter { $0.cluster == "P" }, ec = cores.filter { $0.cluster == "E" }
        for (i, l) in pFreq.enumerated() { set(l, i < pc.count ? ghz(pc[i]) : "", size: 9, alpha: 0.42) }
        for (i, l) in eFreq.enumerated() { set(l, i < ec.count ? ghz(ec[i]) : "", size: 9, alpha: 0.42) }

        if let w = soc?.cpuWatts {
            set(powerBig, Self.watts(w), size: 32, weight: .ultraLight, alpha: 0.88)
        }
        var split: [String] = []
        if let w = p?.watts { split.append("P " + Self.watts(w)) }
        if let w = e?.watts { split.append("E " + Self.watts(w)) }
        set(powerSplit, split.joined(separator: "  ·  "), size: 11, alpha: 0.45)
        var temps: [String] = []
        if let t = thermal?.cpuP { temps.append(String(format: "P %.0f°", t)) }
        if let t = thermal?.cpuE { temps.append(String(format: "E %.0f°", t)) }
        if let f = thermal?.fans, !f.isEmpty { temps.append(Fmt.fans(f)) }
        set(tempLine, temps.joined(separator: "  ·  "), size: 11, alpha: 0.45)
        if let p { set(pRange, String(format: "%.0f – %.0f MHz", p.stepsMHz.first ?? 0, p.maxMHz ?? 0), size: 8.5, alpha: 0.3) }
        if let e { set(eRange, String(format: "%.0f – %.0f MHz", e.stepsMHz.first ?? 0, e.maxMHz ?? 0), size: 8.5, alpha: 0.3) }

        var foot = String(format: "load %.2f  %.2f  %.2f", load.0, load.1, load.2)
        if let n = processes?.count { foot += "   ·   \(n) procesa" }
        set(footer, foot, size: 11, alpha: 0.4)
        CATransaction.commit()

        CATransaction.begin()
        CATransaction.setAnimationDuration(1.4)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        for (i, c) in pCores.enumerated() { glow(c, i < pc.count ? pc[i].active : 0) }
        for (i, c) in eCores.enumerated() { glow(c, i < ec.count ? ec[i].active : 0) }
        bars(pBars, p?.residency ?? [])
        bars(eBars, e?.residency ?? [])
        CATransaction.commit()
    }

    func setActive(_ on: Bool) {
        active = on
        for e in procEmitters { e.birthRate = on ? 1 : 0 }
    }

    private func glow(_ core: CALayer, _ v: Double) {
        core.sublayers?.first?.opacity = Float(v > 0.003 ? 0.1 + 0.9 * min(v, 1) : 0)
    }

    private func bars(_ layers: [CALayer], _ residency: [Double]) {
        for (i, b) in layers.enumerated() {
            let share = i < residency.count ? residency[i] : 0
            b.bounds.size.height = max(1, 30 * CGFloat(sqrt(share)))
            b.backgroundColor = white(share > 0.001 ? 0.55 : 0.12)
        }
    }

    private func clusterLine(_ name: String, _ c: ClusterState?) -> String {
        guard let c else { return name.uppercased() }
        var s = name.uppercased() + String(format: "  %.0f%%", c.active * 100)
        if let m = c.mhz { s += String(format: "  ·  %.2f GHz", m / 1000) }
        return s
    }

    private func ghz(_ c: CoreState) -> String {
        guard c.active > 0.003, let m = c.mhz else { return "·" }
        return String(format: "%.1f", m / 1000)
    }

    /// Processes report percent of one core; 100% = one full core.
    private func rate(_ cores: Double) -> Double {
        cores > 0.002 ? 4 + 55 * sqrt(min(cores, 4)) : 0
    }
}
