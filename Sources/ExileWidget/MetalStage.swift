import AppKit
import QuartzCore

/// Center-of-desktop view of what the GPU is doing:
///
///   apps submitting Metal work  ──particles──▶  GPU (tiler → 14 cores → renderer)  ⇄  unified memory
///
/// Built from Core Animation layers only. Particles and shimmer run in the render server,
/// so the animation costs this process nothing between the periodic data updates.
///
/// macOS does not expose per-core GPU activity (not even to root), and the scheduler spreads
/// work over every core, so all cores light up together at the measured utilisation.
final class MetalStageView: NSView {
    static let size = CGSize(width: 860, height: 430)

    private let host = CALayer()
    /// All content lives here: AppKit manages the hosting layer's geometry and resets its flip.
    private let root = CALayer()
    private var brightness: CGFloat = 1

    // Layout (top-left coordinates, root is geometry-flipped).
    private let appsX: CGFloat = 0, appsW: CGFloat = 190
    private let gpuX: CGFloat = 331, gpuW: CGFloat = 198
    private let memX: CGFloat = 680
    private let rowTop: CGFloat = 100, rowStep: CGFloat = 34, rows = 5
    private let coreSize: CGFloat = 24, coreGap: CGFloat = 5, coresTop: CGFloat = 124
    private var coresMid: CGFloat { coresTop + coreSize + coreGap / 2 }

    private var title = CATextLayer()
    private var subtitle = CATextLayer()
    private var appNames: [CATextLayer] = []
    private var appShares: [CATextLayer] = []
    private var appEmitters: [CAEmitterLayer] = []
    private var appGuides: [CAShapeLayer] = []
    private var cores: [CALayer] = []
    private var tilerFill = CALayer(), rendererFill = CALayer()
    private var tilerValue = CATextLayer(), rendererValue = CATextLayer()
    private var utilText = CATextLayer(), freqText = CATextLayer(), gpuPowerText = CATextLayer()
    private var toMemory = CAEmitterLayer(), fromMemory = CAEmitterLayer()
    private var memBig = CATextLayer(), memSub = CATextLayer(), memDram = CATextLayer()
    private var stateBars: [CALayer] = []
    private var stateLow = CATextLayer(), stateHigh = CATextLayer()
    private var powerLine = CATextLayer()
    private var built = false
    private var active = true

    private let coreCount: Int
    private let stateCount: Int

    init(frame: NSRect, cores: Int, states: Int) {
        coreCount = max(cores, 1)
        stateCount = max(states, 1)
        super.init(frame: frame)
        layer = host
        wantsLayer = true
        host.backgroundColor = .clear
        root.frame = CGRect(origin: .zero, size: Self.size)
        root.isGeometryFlipped = true
        host.addSublayer(root)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, !built else { return }
        built = true
        scale = window.backingScaleFactor
        build()
    }

    private var scale: CGFloat = 2

    // MARK: Building

    private func build() {
        let W = Self.size.width

        title = text(at: CGRect(x: 0, y: 0, width: W, height: 14), align: .center)
        subtitle = text(at: CGRect(x: 0, y: 18, width: W, height: 16), align: .center)

        // Apps column.
        addLabel("APLIKACIJE", CGRect(x: appsX, y: 70, width: appsW, height: 12))
        let input = CGPoint(x: gpuX - 10, y: coresMid)
        for i in 0..<rows {
            let y = rowTop + CGFloat(i) * rowStep
            appNames.append(text(at: CGRect(x: appsX, y: y, width: appsW - 50, height: 16)))
            appShares.append(text(at: CGRect(x: appsX + appsW - 50, y: y, width: 50, height: 16), align: .right))
            let start = CGPoint(x: appsX + appsW + 8, y: y + 8)
            appGuides.append(guide(from: start, to: input))
            appEmitters.append(emitter(from: start, to: input, alpha: 0.8))
        }

        // GPU block.
        addLabel("GPU", CGRect(x: gpuX, y: 70, width: 60, height: 12))
        addLabel("TILER", CGRect(x: gpuX, y: 94, width: 80, height: 10), size: 8)
        tilerValue = text(at: CGRect(x: gpuX + gpuW - 40, y: 92, width: 40, height: 12), size: 9, align: .right)
        tilerFill = bar(y: 108)

        for i in 0..<coreCount {
            let perRow = Int(ceil(Double(coreCount) / 2))
            let row = i / perRow, col = i % perRow
            let x = gpuX + CGFloat(col) * (coreSize + coreGap)
            let y = coresTop + CGFloat(row) * (coreSize + coreGap)
            cores.append(core(at: CGRect(x: x, y: y, width: coreSize, height: coreSize)))
        }

        let renTop = coresTop + 2 * (coreSize + coreGap) + 8
        addLabel("RENDERER", CGRect(x: gpuX, y: renTop, width: 80, height: 10), size: 8)
        rendererValue = text(at: CGRect(x: gpuX + gpuW - 40, y: renTop - 2, width: 40, height: 12), size: 9, align: .right)
        rendererFill = bar(y: renTop + 14)

        utilText = text(at: CGRect(x: gpuX, y: renTop + 30, width: 110, height: 48), size: 40, weight: .ultraLight)
        freqText = text(at: CGRect(x: gpuX + 100, y: renTop + 38, width: gpuW - 100, height: 16), align: .right)
        gpuPowerText = text(at: CGRect(x: gpuX + 100, y: renTop + 56, width: gpuW - 100, height: 16), align: .right)

        // GPU ⇄ memory.
        let outStart = CGPoint(x: gpuX + gpuW + 12, y: coresMid - 5)
        let outEnd = CGPoint(x: memX - 14, y: coresMid - 5)
        _ = guide(from: outStart, to: outEnd)
        toMemory = emitter(from: outStart, to: outEnd, alpha: 0.75)
        let backStart = CGPoint(x: memX - 14, y: coresMid + 5)
        let backEnd = CGPoint(x: gpuX + gpuW + 12, y: coresMid + 5)
        _ = guide(from: backStart, to: backEnd)
        fromMemory = emitter(from: backStart, to: backEnd, alpha: 0.45)

        // Memory column.
        addLabel("DELJENA MEMORIJA", CGRect(x: memX, y: 70, width: 180, height: 12))
        memBig = text(at: CGRect(x: memX, y: 92, width: 180, height: 40), size: 32, weight: .ultraLight)
        memSub = text(at: CGRect(x: memX, y: 136, width: 180, height: 16))
        memDram = text(at: CGRect(x: memX, y: 156, width: 180, height: 16))

        // P-state residency strip.
        let n = stateCount
        let barW: CGFloat = 10, gap: CGFloat = 4
        let stripW = CGFloat(n) * barW + CGFloat(n - 1) * gap
        let stripX = (W - stripW) / 2
        addLabel("FREKVENCIJE GPU-A (udeo vremena)", CGRect(x: 0, y: 312, width: W, height: 12), align: .center)
        for i in 0..<n {
            let b = CALayer()
            b.anchorPoint = CGPoint(x: 0.5, y: 1)
            b.bounds = CGRect(x: 0, y: 0, width: barW, height: 1)
            b.position = CGPoint(x: stripX + CGFloat(i) * (barW + gap) + barW / 2, y: 370)
            b.backgroundColor = white(0.5)
            root.addSublayer(b)
            stateBars.append(b)
            let track = CALayer()
            track.frame = CGRect(x: stripX + CGFloat(i) * (barW + gap), y: 370, width: barW, height: 1)
            track.backgroundColor = white(0.12)
            root.addSublayer(track)
        }
        stateLow = text(at: CGRect(x: stripX - 90, y: 362, width: 84, height: 12), size: 9, align: .right)
        stateHigh = text(at: CGRect(x: stripX + stripW + 6, y: 362, width: 90, height: 12), size: 9)

        powerLine = text(at: CGRect(x: 0, y: 398, width: W, height: 16), align: .center)
    }

    // MARK: Updating

    func update(_ m: MetalSample?, brightness: CGFloat) {
        guard built, let m else { return }
        self.brightness = brightness
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        set(title, "METAL", size: 10, weight: .semibold, alpha: 0.34, kern: 3)
        set(subtitle, "\(m.model) GPU · \(m.cores) jezgara" + (m.maxFrequencyMHz.map { String(format: " · do %.0f MHz", $0) } ?? ""),
            size: 11, alpha: 0.4)

        // Apps.
        for i in 0..<rows {
            if i < m.clients.count {
                let c = m.clients[i]
                set(appNames[i], c.name, size: 12, alpha: 0.72)
                set(appShares[i], Self.percent(c.share), size: 12, alpha: 0.5)
                appEmitters[i].setValue(Float(rate(c.share)), forKeyPath: "emitterCells.p.birthRate")
                appGuides[i].strokeColor = white(0.07)
            } else {
                set(appNames[i], i == 0 ? "—" : "", size: 12, alpha: 0.3)
                set(appShares[i], "", size: 12, alpha: 0.5)
                appEmitters[i].setValue(Float(0), forKeyPath: "emitterCells.p.birthRate")
                appGuides[i].strokeColor = nil
            }
        }

        // GPU text.
        set(tilerValue, Self.percent(m.tiler), size: 9, alpha: 0.4)
        set(rendererValue, Self.percent(m.renderer), size: 9, alpha: 0.4)
        set(utilText, Self.percent(m.device), size: 40, weight: .ultraLight, alpha: m.device > 0.9 ? 0.95 : 0.88)
        set(freqText, m.frequencyMHz.map { String(format: "%.0f MHz", $0) } ?? "– MHz", size: 12, alpha: 0.55)
        set(gpuPowerText, m.gpuWatts.map { Self.watts($0) } ?? "– W", size: 12, alpha: 0.55)

        // Memory text.
        set(memBig, Self.bytes(m.memoryInUse), size: 32, weight: .ultraLight, alpha: 0.88)
        set(memSub, "rezidentno · \(Self.bytes(m.memoryAllocated)) alocirano", size: 11, alpha: 0.45)
        set(memDram, "DRAM " + (m.dramWatts.map { Self.watts($0) } ?? "–"), size: 11, alpha: 0.45)

        if let lo = m.stateMHz.first, let hi = m.stateMHz.max() {
            set(stateLow, String(format: "%.0f MHz", lo), size: 9, alpha: 0.35)
            set(stateHigh, String(format: "%.0f MHz", hi), size: 9, alpha: 0.35)
        }
        var parts: [String] = []
        if let w = m.cpuWatts { parts.append("CPU " + Self.watts(w)) }
        if let w = m.gpuWatts { parts.append("GPU " + Self.watts(w)) }
        if let w = m.aneWatts { parts.append("ANE " + Self.watts(w)) }
        if let w = m.dramWatts { parts.append("DRAM " + Self.watts(w)) }
        set(powerLine, parts.joined(separator: "     "), size: 11, alpha: 0.45)
        CATransaction.commit()

        // Animated changes.
        CATransaction.begin()
        CATransaction.setAnimationDuration(1.6)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        setBar(tilerFill, m.tiler)
        setBar(rendererFill, m.renderer)
        // All cores together: macOS reports utilisation for the whole GPU only.
        for c in cores {
            guard let glow = c.sublayers?.first else { continue }
            glow.opacity = Float(min(m.device, 1) > 0.005 ? 0.12 + 0.88 * min(m.device, 1) : 0)
        }
        for (i, b) in stateBars.enumerated() {
            let share = i < m.stateResidency.count ? m.stateResidency[i] : 0
            b.bounds.size.height = max(1, 44 * CGFloat(sqrt(share)))
            b.backgroundColor = white(share > 0.001 ? 0.55 : 0.12)
        }
        CATransaction.commit()

        let totalShare = m.clients.reduce(0) { $0 + $1.share }
        let flow = Float(totalShare > 0.0005 ? rate(totalShare) : 0)
        toMemory.setValue(flow, forKeyPath: "emitterCells.p.birthRate")
        fromMemory.setValue(flow * 0.7, forKeyPath: "emitterCells.p.birthRate")
    }

    /// Stops new particles while windows cover the stage.
    func setActive(_ on: Bool) {
        active = on
        let r: Float = on ? 1 : 0
        for e in appEmitters + [toMemory, fromMemory] { e.birthRate = r }
    }

    private func rate(_ share: Double) -> Double {
        share > 0.0005 ? 4 + 90 * sqrt(min(share, 1.5)) : 0
    }

    // MARK: Layer factories

    private func white(_ a: CGFloat) -> CGColor { CGColor(gray: 1, alpha: a * brightness) }

    private func text(at frame: CGRect, size: CGFloat = 12, weight: NSFont.Weight = .regular,
                      align: CATextLayerAlignmentMode = .left) -> CATextLayer {
        let t = CATextLayer()
        t.frame = frame
        t.contentsScale = scale
        t.alignmentMode = align
        t.isWrapped = false
        t.truncationMode = .middle
        // Text redraws in the display pass, outside our transactions: without this the
        // old and new numbers cross-fade and leave a ghost.
        t.actions = ["contents": NSNull(), "string": NSNull()]
        root.addSublayer(t)
        return t
    }

    private func addLabel(_ s: String, _ frame: CGRect, size: CGFloat = 9.5, align: CATextLayerAlignmentMode = .left) {
        let t = text(at: frame, align: align)
        set(t, s.uppercased(), size: size, weight: .semibold, alpha: 0.34, kern: size * 0.25)
    }

    private func set(_ t: CATextLayer, _ s: String, size: CGFloat, weight: NSFont.Weight = .regular,
                     alpha: CGFloat, kern: CGFloat = 0) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        t.string = NSAttributedString(string: s, attributes: [
            .font: font,
            .foregroundColor: NSColor(white: 1, alpha: alpha * brightness),
            .kern: kern,
        ])
    }

    private func bar(y: CGFloat) -> CALayer {
        let track = CALayer()
        track.frame = CGRect(x: gpuX, y: y, width: gpuW, height: 2)
        track.backgroundColor = white(0.07)
        root.addSublayer(track)
        let fill = CALayer()
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)
        fill.bounds = CGRect(x: 0, y: 0, width: 0, height: 2)
        fill.position = CGPoint(x: gpuX, y: y + 1)
        fill.backgroundColor = white(0.55)
        root.addSublayer(fill)
        return fill
    }

    private func setBar(_ fill: CALayer, _ v: Double) {
        fill.bounds.size.width = gpuW * CGFloat(min(max(v, 0), 1))
    }

    /// A core is a soft point of light, no outline: a faint resting dot plus a glow whose
    /// opacity follows utilisation and flickers on its own clock.
    private func core(at frame: CGRect) -> CALayer {
        let c = CALayer()
        c.frame = frame

        let dot = CALayer()
        dot.bounds = CGRect(x: 0, y: 0, width: 3, height: 3)
        dot.position = CGPoint(x: frame.width / 2, y: frame.height / 2)
        dot.cornerRadius = 1.5
        dot.backgroundColor = white(0.22)

        let glow = CALayer()
        glow.bounds = CGRect(x: 0, y: 0, width: frame.width * 1.5, height: frame.height * 1.5)
        glow.position = dot.position
        glow.opacity = 0
        let fill = CALayer()
        fill.frame = glow.bounds
        fill.contents = Self.particle
        let a = CAKeyframeAnimation(keyPath: "opacity")
        a.values = (0..<6).map { _ in Float.random(in: 0.4...1) } + [1]
        a.duration = Double.random(in: 0.7...1.8)
        a.repeatCount = .infinity
        a.calculationMode = .cubic
        fill.add(a, forKey: "shimmer")
        glow.addSublayer(fill)

        c.addSublayer(glow)     // sublayers.first = glow (driven by update)
        c.addSublayer(dot)
        root.addSublayer(c)
        return c
    }

    private func guide(from a: CGPoint, to b: CGPoint) -> CAShapeLayer {
        let s = CAShapeLayer()
        let p = CGMutablePath()
        p.move(to: a)
        p.addLine(to: b)
        s.path = p
        s.strokeColor = white(0.06)
        s.lineWidth = 1
        s.lineDashPattern = [2, 4]
        s.fillColor = nil
        root.addSublayer(s)
        return s
    }

    private static let particle: CGImage = {
        let px = 16
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let colors = [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)] as CFArray
        let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
        let c = CGPoint(x: px / 2, y: px / 2)
        ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: CGFloat(px) / 2, options: [])
        return ctx.makeImage()!
    }()

    private func emitter(from a: CGPoint, to b: CGPoint, alpha: CGFloat) -> CAEmitterLayer {
        let e = CAEmitterLayer()
        e.frame = root.bounds.isEmpty ? CGRect(origin: .zero, size: Self.size) : root.bounds
        e.emitterPosition = a
        e.emitterShape = .point
        e.renderMode = .additive

        let dx = b.x - a.x, dy = b.y - a.y
        let distance = sqrt(dx * dx + dy * dy)
        let velocity: CGFloat = 110

        let cell = CAEmitterCell()
        cell.name = "p"
        cell.contents = Self.particle
        cell.birthRate = 0
        cell.lifetime = Float(distance / velocity)
        cell.velocity = velocity
        cell.emissionLongitude = atan2(dy, dx)
        cell.emissionRange = 0.015
        cell.scale = 0.28
        cell.scaleRange = 0.08
        cell.color = CGColor(gray: 1, alpha: alpha * brightness)
        cell.alphaSpeed = -Float(alpha) / cell.lifetime * 0.6
        e.emitterCells = [cell]
        root.addSublayer(e)
        return e
    }

    // MARK: Formatting

    static func percent(_ v: Double) -> String {
        let p = v * 100
        return p < 10 && p > 0 ? String(format: "%.1f%%", p) : String(format: "%.0f%%", p)
    }

    static func watts(_ w: Double) -> String {
        w < 1 ? String(format: "%.0f mW", w * 1000) : String(format: "%.1f W", w)
    }

    static func bytes(_ b: UInt64) -> String {
        let mb = Double(b) / 1_048_576
        return mb < 1024 ? String(format: "%.0f MB", mb) : String(format: "%.2f GB", mb / 1024)
    }
}
