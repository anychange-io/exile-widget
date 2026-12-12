import AppKit
import QuartzCore

/// Base for the center-of-desktop animations: a layer-hosting view whose content lives in a
/// geometry-flipped layer (top-left coordinates), plus the shared drawing vocabulary: text, labels,
/// soft glowing points, dashed guides and particle streams. Everything is white at different
/// opacities on nothing, with no boxes or edges.
class StageCanvas: NSView {
    private let host = CALayer()
    /// All content lives here: AppKit manages the hosting layer's geometry and resets its flip.
    let root = CALayer()
    var brightness: CGFloat = 1
    var scale: CGFloat = 2
    private(set) var built = false

    init(size: CGSize) {
        super.init(frame: CGRect(origin: .zero, size: size))
        layer = host
        wantsLayer = true
        host.backgroundColor = .clear
        root.frame = CGRect(origin: .zero, size: size)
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

    /// Subclasses create their layers here (called once, with the backing scale known).
    func build() {}

    /// Draw everything at `s` × its size (the window is resized by the caller). Used when the
    /// space between the left widget and the right panel is narrower than the stage.
    func setScale(_ s: CGFloat) {
        let size = root.bounds.size
        root.anchorPoint = .zero
        root.position = .zero
        root.bounds = CGRect(origin: .zero, size: size)
        root.setAffineTransform(CGAffineTransform(scaleX: s, y: s))
    }

    func white(_ a: CGFloat) -> CGColor { CGColor(gray: 1, alpha: a * brightness) }

    func text(at frame: CGRect, size: CGFloat = 12, weight: NSFont.Weight = .regular,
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

    func addLabel(_ s: String, _ frame: CGRect, size: CGFloat = 9.5, align: CATextLayerAlignmentMode = .left) {
        let t = text(at: frame, align: align)
        set(t, s.uppercased(), size: size, weight: .semibold, alpha: 0.34, kern: size * 0.25)
    }

    func set(_ t: CATextLayer, _ s: String, size: CGFloat, weight: NSFont.Weight = .regular,
                     alpha: CGFloat, kern: CGFloat = 0, color: NSColor? = nil) {
        let font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: (color ?? .white).withAlphaComponent(alpha * brightness),
            .kern: kern,
        ]
        // CATextLayer draws nothing at all when an attributed string overflows, whatever the
        // truncation mode, so shorten it here: keep both ends, ellipsis in the middle.
        var text = s
        let maxWidth = t.bounds.width
        if maxWidth > 0, NSAttributedString(string: text, attributes: attrs).size().width > maxWidth {
            let chars = Array(s)
            var keep = chars.count - 1
            while keep > 2 {
                let head = keep / 2 + keep % 2, tail = keep / 2
                text = String(chars.prefix(head)) + "…" + String(chars.suffix(tail))
                if NSAttributedString(string: text, attributes: attrs).size().width <= maxWidth { break }
                keep -= 1
            }
        }
        t.string = NSAttributedString(string: text, attributes: attrs)
    }

    /// A core is a soft point of light, no outline: a faint resting dot plus a glow whose
    /// opacity follows utilisation and flickers on its own clock.
    func glowPoint(at frame: CGRect) -> CALayer {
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

    func guide(from a: CGPoint, to b: CGPoint) -> CAShapeLayer {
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

    static let particle: CGImage = {
        let px = 16
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let colors = [CGColor(gray: 1, alpha: 1), CGColor(gray: 1, alpha: 0)] as CFArray
        let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
        let c = CGPoint(x: px / 2, y: px / 2)
        ctx.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: CGFloat(px) / 2, options: [])
        return ctx.makeImage()!
    }()

    func emitter(from a: CGPoint, to b: CGPoint, alpha: CGFloat) -> CAEmitterLayer {
        let e = CAEmitterLayer()
        e.frame = root.bounds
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
