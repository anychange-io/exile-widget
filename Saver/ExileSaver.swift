import AppKit
import QuartzCore
import ScreenSaver

/// Exile as a screen saver: black, a thin clock, the date in spaced capitals, one soft point of
/// light per CPU core and a single line of live values. The whole group drifts very slowly so no
/// pixel stays lit in the same place. Built from the same samplers as the widget.
@objc(ExileSaverView)
final class ExileSaverView: ScreenSaverView {
    private let group = CALayer()
    private var clock = CATextLayer(), date = CATextLayer(), chip = CATextLayer(), stats = CATextLayer()
    private var cores: [CALayer] = []
    private let cpu = CPUSampler()
    private let net = NetworkSampler()
    private let thermal = ThermalSampler()
    private var k: CGFloat = 1                 // scale: 1 on a 1512 pt wide screen
    private var tick = 0
    private var built = false

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        animationTimeInterval = 1
        wantsLayer = true
        // Sonoma and later keep the legacy host process alive after the saver ends, stacking
        // instances: stop for real when macOS says the saver is going away.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(willStop), name: NSNotification.Name("com.apple.screensaver.willstop"), object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func willStop() {
        stopAnimation()
        if !isPreview { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !built else { return }
        built = true
        build()
        refresh()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        if built { arrange(); refresh() }
    }

    private var scale: CGFloat { window?.backingScaleFactor ?? 2 }

    private func makeText(_ align: CATextLayerAlignmentMode = .center) -> CATextLayer {
        let t = CATextLayer()
        t.contentsScale = scale
        t.alignmentMode = align
        t.actions = ["contents": NSNull(), "string": NSNull(), "bounds": NSNull(), "position": NSNull()]
        group.addSublayer(t)
        return t
    }

    private func build() {
        guard let root = layer else { return }
        root.backgroundColor = CGColor(gray: 0, alpha: 1)
        group.actions = ["position": NSNull()]
        root.addSublayer(group)
        chip = makeText(); clock = makeText(); date = makeText(); stats = makeText()
        let n = SystemInfo.performanceCores + SystemInfo.efficiencyCores
        for _ in 0..<max(n, 1) {
            let c = CALayer()
            c.contents = Self.glow
            c.opacity = 0.05
            c.actions = ["position": NSNull(), "bounds": NSNull()]   // opacity animates (1 s)
            group.addSublayer(c)
            cores.append(c)
        }
        arrange()
    }

    private func arrange() {
        k = max(bounds.width / 1512, 0.12)
        let w = bounds.width * 0.8, h = 380 * k
        group.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        group.position = CGPoint(x: bounds.midX, y: bounds.midY)
        // Top to bottom (layer y grows upwards here).
        chip.frame = CGRect(x: 0, y: h - 20 * k, width: w, height: 16 * k)
        clock.frame = CGRect(x: 0, y: h - 190 * k, width: w, height: 165 * k)
        date.frame = CGRect(x: 0, y: h - 222 * k, width: w, height: 18 * k)
        let step = 26 * k, size = 34 * k
        let pCount = SystemInfo.performanceCores
        let total = CGFloat(cores.count) * step + (pCount > 0 && pCount < cores.count ? step * 0.8 : 0)
        var x = w / 2 - total / 2 + step / 2
        // Kernel order is E then P on Apple silicon; draw P first, like the widget.
        let order = Array(SystemInfo.efficiencyCores..<cores.count) + Array(0..<min(SystemInfo.efficiencyCores, cores.count))
        for (n, i) in order.enumerated() {
            if n == pCount && n > 0 { x += step * 0.8 }
            cores[i].frame = CGRect(x: x - size / 2, y: h - 280 * k - size / 2, width: size, height: size)
            x += step
        }
        stats.frame = CGRect(x: 0, y: h - 340 * k, width: w, height: 18 * k)
    }

    override func startAnimation() {
        super.startAnimation()
        if built { refresh() }
    }

    override func animateOneFrame() { refresh() }

    private func refresh() {
        guard built else { return }
        tick += 1
        let now = Date()
        let tf = DateFormatter()
        tf.locale = Locale(identifier: "sr_Latn_RS")
        tf.dateFormat = "HH:mm"
        set(clock, tf.string(from: now), font: .systemFont(ofSize: 150 * k, weight: .ultraLight), alpha: 0.9)
        tf.dateFormat = "EEEE  ·  d. MMMM"
        set(date, tf.string(from: now).uppercased(), font: .systemFont(ofSize: 11 * k, weight: .semibold), alpha: 0.4, kern: 3.2 * k)
        set(chip, "\(SystemInfo.chip)  ·  \(SystemInfo.performanceCores)P + \(SystemInfo.efficiencyCores)E".uppercased(),
            font: .systemFont(ofSize: 9.5 * k, weight: .semibold), alpha: 0.26, kern: 2.4 * k)

        let c = cpu.sample()
        if let c {
            for (i, layer) in cores.enumerated() where i < c.perCore.count {
                layer.opacity = Float(0.06 + 0.94 * min(max(c.perCore[i], 0), 1))
            }
        }
        // One line of values: small spaced labels, thin figures.
        let line = NSMutableAttributedString()
        let label: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9 * k, weight: .semibold),
                                                    .foregroundColor: NSColor(white: 1, alpha: 0.32), .kern: 2 * k]
        let value: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 13 * k, weight: .light),
                                                    .foregroundColor: NSColor(white: 1, alpha: 0.62)]
        func add(_ l: String, _ v: String) {
            if line.length > 0 { line.append(NSAttributedString(string: "      ", attributes: value)) }
            if !l.isEmpty { line.append(NSAttributedString(string: l + "  ", attributes: label)) }
            line.append(NSAttributedString(string: v, attributes: value))
        }
        if let c { add("CPU", "\(Int((c.total * 100).rounded()))%") }
        if let m = MemorySampler.sample() {
            add("MEMORIJA", String(format: "%.1f / %.0f GB", Double(m.used) / 1_073_741_824, Double(m.total) / 1_073_741_824))
        }
        let n = net.sample()
        add("MREŽA", "↓ \(Self.rate(n.inPerSec))   ↑ \(Self.rate(n.outPerSec))")
        if let t = thermal.sample().cpu { add("", "\(Int(t.rounded()))°") }
        if let p = PowerSampler.sample() { add(p.charging ? "PUNI SE" : p.onAC ? "STRUJA" : "BATERIJA", "\(p.percent)%") }
        stats.string = line

        // Drift: a new resting place every two minutes, reached over 40 seconds.
        if tick % 120 == 1 && !isPreview {
            let dx = CGFloat.random(in: -1...1) * bounds.width * 0.12
            let dy = CGFloat.random(in: -1...1) * bounds.height * 0.12
            let to = CGPoint(x: bounds.midX + dx, y: bounds.midY + dy)
            let a = CABasicAnimation(keyPath: "position")
            a.fromValue = group.presentation()?.position ?? group.position
            a.toValue = to
            a.duration = 40
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            group.position = to
            group.add(a, forKey: "drift")
        }
    }

    private func set(_ t: CATextLayer, _ s: String, font: NSFont, alpha: CGFloat, kern: CGFloat = 0) {
        t.string = NSAttributedString(string: s, attributes: [
            .font: font, .foregroundColor: NSColor(white: 1, alpha: alpha), .kern: kern])
    }

    private static func rate(_ v: Double) -> String {
        if v < 1e3 { return String(format: "%.0f B/s", v) }
        if v < 1e6 { return String(format: "%.0f KB/s", v / 1e3) }
        return String(format: "%.1f MB/s", v / 1e6)
    }

    private static let glow: CGImage = {
        let px = 64
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let colors = [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0.25), CGColor(gray: 1, alpha: 0)] as CFArray
        let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.12, 1])!
        let c = CGPoint(x: px / 2, y: px / 2)
        ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: CGFloat(px) / 2, options: [])
        return ctx.makeImage()!
    }()

    override var hasConfigureSheet: Bool { false }
    override var configureSheet: NSWindow? { nil }
}
