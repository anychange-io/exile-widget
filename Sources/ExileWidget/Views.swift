import SwiftUI

// MARK: - Palette
//
// Everything is drawn straight onto the wallpaper: no cards, no blur, no borders,
// no shadows. Hierarchy comes only from white at different opacities.

struct Palette {
    var brightness: Double
    var value: Color { .white.opacity(0.88 * brightness) }
    var secondary: Color { .white.opacity(0.52 * brightness) }
    var label: Color { .white.opacity(0.34 * brightness) }
    var faint: Color { .white.opacity(0.10 * brightness) }
    var track: Color { .white.opacity(0.06 * brightness) }
    var warn: Color { Color(red: 0.86, green: 0.66, blue: 0.30).opacity(brightness) }
    var crit: Color { Color(red: 0.88, green: 0.36, blue: 0.33).opacity(brightness) }
}

private let bigFont = Font.system(size: 38, weight: .ultraLight).monospacedDigit()
private let midFont = Font.system(size: 22, weight: .ultraLight).monospacedDigit()
private let smallFont = Font.system(size: 11, weight: .regular).monospacedDigit()
private let labelFont = Font.system(size: 9.5, weight: .semibold)

// MARK: - Formatting

enum Fmt {
    static func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))" }

    /// Memory: binary units, as Activity Monitor shows them.
    static func gib(_ bytes: UInt64, digits: Int = 1) -> String {
        String(format: "%.\(digits)f", Double(bytes) / 1_073_741_824)
    }

    /// Disk capacity: decimal units, as Finder shows them.
    static func capacity(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1e9
        return gb >= 1000 ? String(format: "%.2f TB", gb / 1000) : String(format: "%.0f GB", gb)
    }

    static func rate(_ bytesPerSec: Double) -> String {
        let v = bytesPerSec
        if v < 1e3 { return String(format: "%.0f B/s", v) }
        if v < 1e6 { return String(format: "%.0f KB/s", v / 1e3) }
        if v < 1e9 { return String(format: v < 1e7 ? "%.1f MB/s" : "%.0f MB/s", v / 1e6) }
        return String(format: "%.2f GB/s", v / 1e9)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }

    /// Per-process CPU, percent of one core.
    static func cpu(_ v: Double) -> String { v < 10 ? String(format: "%.1f%%", v) : String(format: "%.0f%%", v) }

    /// Per-process memory, binary units.
    static func mem(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / 1_048_576
        if mb < 1024 { return String(format: "%.0f MB", mb) }
        return String(format: "%.1f GB", mb / 1024)
    }

    static func fans(_ fans: [FanState]) -> String {
        let spinning = fans.filter { $0.rpm > 100 }
        if fans.isEmpty { return "" }
        if spinning.isEmpty { return "ventilator miruje" }
        let avg = spinning.reduce(0) { $0 + $1.rpm } / Double(spinning.count)
        return String(format: "ventilator %.0f rpm", avg)
    }

    static func minutes(_ m: Int) -> String { m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m" }
}

// MARK: - Building blocks

struct SectionLabel: View {
    let text: String
    let p: Palette
    var body: some View {
        Text(text.uppercased())
            .font(labelFont)
            .tracking(2.4)
            .foregroundStyle(p.label)
    }
}

/// Line + fading fill. The fill reaches zero opacity at the baseline, so the graph has no hard edge.
struct Sparkline: View {
    let values: [Double]
    let capacity: Int
    var maxValue: Double = 1
    var inverted = false
    let p: Palette

    var body: some View {
        Canvas { ctx, size in
            guard values.count > 1 else { return }
            let step = size.width / CGFloat(max(capacity - 1, 1))
            let startX = size.width - step * CGFloat(values.count - 1)
            func point(_ i: Int) -> CGPoint {
                let v = min(max(values[i] / max(maxValue, .ulpOfOne), 0), 1)
                let y = inverted ? CGFloat(v) * size.height : size.height - CGFloat(v) * size.height
                return CGPoint(x: startX + CGFloat(i) * step, y: y)
            }
            var line = Path()
            line.move(to: point(0))
            for i in 1..<values.count { line.addLine(to: point(i)) }

            var fill = line
            let baseY = inverted ? 0 : size.height
            fill.addLine(to: CGPoint(x: point(values.count - 1).x, y: baseY))
            fill.addLine(to: CGPoint(x: startX, y: baseY))
            fill.closeSubpath()

            let gradient = Gradient(colors: [.white.opacity(0.09 * p.brightness), .white.opacity(0)])
            ctx.fill(fill, with: .linearGradient(
                gradient,
                startPoint: CGPoint(x: 0, y: inverted ? size.height : 0),
                endPoint: CGPoint(x: 0, y: baseY)))
            ctx.stroke(line, with: .color(.white.opacity(0.42 * p.brightness)), lineWidth: 1)
        }
    }
}

/// Thin vertical bars, one per core, Performance cores then Efficiency cores.
struct CoreBars: View {
    let perCore: [Double]
    let p: Palette

    var body: some View {
        let groups = SystemInfo.coreGroups(perCore)
        HStack(alignment: .bottom, spacing: 9) {
            ForEach(groups.indices, id: \.self) { g in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .bottom, spacing: 3) {
                        ForEach(groups[g].values.indices, id: \.self) { i in
                            bar(groups[g].values[i])
                        }
                    }
                    Text(groups[g].label)
                        .font(.system(size: 8, weight: .semibold))
                        .tracking(1.5)
                        .foregroundStyle(p.label)
                }
            }
        }
    }

    private func bar(_ v: Double) -> some View {
        ZStack(alignment: .bottom) {
            Rectangle().fill(p.track)
            Rectangle()
                .fill(.white.opacity((0.22 + 0.48 * v) * p.brightness))
                .frame(height: max(1, 30 * v))
        }
        .frame(width: 3, height: 30)
    }
}

/// Stacked memory bar: app, wired, compressed on a barely visible track.
struct MemoryBar: View {
    let m: MemorySample
    let p: Palette

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let total = Double(max(m.total, 1))
            HStack(spacing: 1) {
                Rectangle().fill(.white.opacity(0.58 * p.brightness))
                    .frame(width: w * Double(m.app) / total)
                Rectangle().fill(.white.opacity(0.34 * p.brightness))
                    .frame(width: w * Double(m.wired) / total)
                Rectangle().fill(.white.opacity(0.18 * p.brightness))
                    .frame(width: w * Double(m.compressed) / total)
                Spacer(minLength: 0)
            }
            .background(p.track)
        }
        .frame(height: 3)
    }
}

struct ThinBar: View {
    let fraction: Double
    let p: Palette
    var tint: Color? = nil
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(p.track)
                Rectangle().fill(tint ?? .white.opacity(0.36 * p.brightness))
                    .frame(width: geo.size.width * min(max(fraction, 0), 1))
            }
        }
        .frame(height: 2)
    }
}

struct BigValue: View {
    let number: String
    let unit: String
    var color: Color
    let p: Palette
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(number).font(bigFont).foregroundStyle(color)
            Text(unit).font(.system(size: 13, weight: .light)).foregroundStyle(p.secondary)
        }
    }
}

// MARK: - Sections

struct HeaderSection: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject var settings: Settings
    let p: Palette
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
          if settings.isVisible(.headerSystem) {
            Text("\(SystemInfo.chip) · \(SystemInfo.performanceCores)P + \(SystemInfo.efficiencyCores)E · \(Fmt.gib(SystemInfo.memory, digits: 0)) GB")
                .font(labelFont).tracking(1.6)
                .foregroundStyle(p.label)
            let l = monitor.load
            Text("up \(Fmt.duration(monitor.uptime))   load \(String(format: "%.2f  %.2f  %.2f", l.0, l.1, l.2))")
                .font(smallFont)
                .foregroundStyle(p.secondary)
          }
            if settings.isVisible(.headerThermal), let t = monitor.thermal, t.cpu != nil || !t.fans.isEmpty {
                HStack(spacing: 10) {
                    if let c = t.cpu { temp("CPU", c) }
                    if let g = t.gpu { temp("GPU", g) }
                    Text(Fmt.fans(t.fans)).foregroundStyle(p.label)
                    if t.throttling {
                        Text("USPORAVA").font(labelFont).tracking(1.6).foregroundStyle(p.crit)
                    } else if t.state == .fair {
                        Text("TOPLO").font(labelFont).tracking(1.6).foregroundStyle(p.warn)
                    }
                }
                .font(smallFont)
            }
        }
    }
}

extension HeaderSection {
    fileprivate func temp(_ label: String, _ c: Double) -> some View {
        HStack(spacing: 3) {
            Text(label).foregroundStyle(p.label)
            Text("\(Int(c.rounded()))°").foregroundStyle(c >= 95 ? p.crit : c >= 85 ? p.warn : p.secondary)
        }
    }
}

struct CPUSection: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject var settings: Settings
    let p: Palette
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: "CPU", p: p)
            HStack(alignment: .bottom) {
                let v = monitor.cpu?.total ?? 0
                BigValue(number: Fmt.percent(v), unit: "%", color: v > 0.9 ? p.warn : p.value, p: p)
                Spacer(minLength: 12)
                if settings.isVisible(.cpuCores), let c = monitor.cpu {
                    CoreBars(perCore: c.perCore, p: p).padding(.bottom, 6)
                }
            }
            if settings.isVisible(.cpuGraph) {
                Sparkline(values: monitor.cpuHistory.values, capacity: monitor.cpuHistory.capacity, p: p)
                    .frame(height: 26)
            }
        }
    }
}

struct GPUSection: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject var settings: Settings
    let p: Palette
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: "GPU", p: p)
            HStack(alignment: .lastTextBaseline, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(Fmt.percent(monitor.gpu ?? 0)).font(midFont).foregroundStyle(p.value)
                    Text("%").font(.system(size: 11, weight: .light)).foregroundStyle(p.secondary)
                }
                .frame(width: 62, alignment: .leading)
                if settings.isVisible(.gpuGraph) {
                    Sparkline(values: monitor.gpuHistory.values, capacity: monitor.gpuHistory.capacity, p: p)
                        .frame(height: 20)
                }
            }
        }
    }
}

struct MemorySection: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject var settings: Settings
    let p: Palette

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                SectionLabel(text: "Memorija", p: p)
                if let m = monitor.memory, m.pressure != .normal {
                    Text(m.pressure == .critical ? "KRITIČNO" : "PRITISAK")
                        .font(labelFont).tracking(1.8)
                        .foregroundStyle(m.pressure == .critical ? p.crit : p.warn)
                }
            }
            if let m = monitor.memory {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(Fmt.gib(m.used)).font(bigFont).foregroundStyle(color(m))
                    Text("/ \(Fmt.gib(m.total, digits: 0)) GB")
                        .font(.system(size: 13, weight: .light)).foregroundStyle(p.secondary)
                    Spacer()
                    Text("\(Fmt.percent(m.usedFraction))%")
                        .font(smallFont).foregroundStyle(p.secondary)
                }
                if settings.isVisible(.memoryBar) { MemoryBar(m: m, p: p) }
                if settings.isVisible(.memoryDetail) {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 2) {
                    GridRow {
                        stat("app", m.app)
                        stat("wired", m.wired)
                        stat("compr", m.compressed)
                    }
                    GridRow {
                        stat("keš", m.cached)
                        stat("swap", m.swapUsed)
                        Color.clear.frame(width: 1, height: 1)
                    }
                }
                }
            }
        }
    }

    private func color(_ m: MemorySample) -> Color {
        switch m.pressure {
        case .normal: return p.value
        case .warning: return p.warn
        case .critical: return p.crit
        }
    }

    private func stat(_ name: String, _ bytes: UInt64) -> some View {
        HStack(spacing: 4) {
            Text(name).foregroundStyle(p.label)
            Text(Fmt.gib(bytes)).foregroundStyle(p.secondary)
        }
        .font(smallFont)
    }
}

struct DiskSection: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject var settings: Settings
    let p: Palette
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                SectionLabel(text: "Disk", p: p)
                if let d = monitor.disk, d.isLow {
                    Text(d.isCritical ? "KRITIČNO" : "MALO PROSTORA")
                        .font(labelFont).tracking(1.8)
                        .foregroundStyle(d.isCritical ? p.crit : p.warn)
                }
            }
            if let d = monitor.disk {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(Fmt.capacity(d.available)).font(midFont)
                        .foregroundStyle(d.isCritical ? p.crit : d.isLow ? p.warn : p.value)
                    Text("slobodno od \(Fmt.capacity(d.total))")
                        .font(smallFont).foregroundStyle(p.secondary)
                }
                if settings.isVisible(.diskBar) {
                    ThinBar(fraction: d.usedFraction, p: p,
                            tint: d.isCritical ? p.crit.opacity(0.6) : d.isLow ? p.warn.opacity(0.6) : nil)
                }
                if settings.isVisible(.diskIO) {
                    HStack(spacing: 14) {
                        rate("R", d.readPerSec)
                        rate("W", d.writePerSec)
                    }
                }
            }
        }
    }

    private func rate(_ label: String, _ v: Double) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(p.label)
            Text(Fmt.rate(v)).foregroundStyle(p.secondary)
        }
        .font(smallFont)
    }
}

struct NetworkSection: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject var interaction: Interaction
    @EnvironmentObject var settings: Settings
    let p: Palette
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(text: "Mreža", p: p)
            if let n = monitor.network {
                HStack(spacing: 18) {
                    rate("↓", n.inPerSec)
                    rate("↑", n.outPerSec)
                }
                // Download draws upwards, upload mirrors downwards, on a shared scale.
                let scale = max(
                    (monitor.netInHistory.values + monitor.netOutHistory.values).max() ?? 0,
                    64_000)
                if settings.isVisible(.netApps), let apps = monitor.processes?.network, !apps.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(apps) { app in
                            HStack(spacing: 6) {
                                Text(app.name).lineLimit(1).truncationMode(.middle).foregroundStyle(p.secondary)
                                Spacer(minLength: 4)
                                Text("↓ " + Fmt.rate(app.inPerSec)).foregroundStyle(p.label)
                                    .frame(width: 76, alignment: .trailing)
                                Text("↑ " + Fmt.rate(app.outPerSec)).foregroundStyle(p.label)
                                    .frame(width: 70, alignment: .trailing)
                            }
                            .font(smallFont)
                            .optionClick { interaction.appMenu(app.name) }
                        }
                    }
                }
                if settings.isVisible(.netGraph) {
                VStack(spacing: 1) {
                    Sparkline(values: monitor.netInHistory.values, capacity: monitor.netInHistory.capacity,
                              maxValue: scale, p: p)
                        .frame(height: 14)
                    Sparkline(values: monitor.netOutHistory.values, capacity: monitor.netOutHistory.capacity,
                              maxValue: scale, inverted: true, p: p)
                        .frame(height: 9)
                }
                }
            }
        }
    }

    private func rate(_ arrow: String, _ v: Double) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(arrow).font(.system(size: 12, weight: .light)).foregroundStyle(p.label)
            Text(Fmt.rate(v)).font(.system(size: 17, weight: .light).monospacedDigit()).foregroundStyle(p.value)
        }
    }
}

struct PowerSection: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject var settings: Settings
    let p: Palette
    var body: some View {
        if let pw = monitor.power {
            VStack(alignment: .leading, spacing: 6) {
                SectionLabel(text: "Napajanje", p: p)
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text("\(pw.percent)").font(midFont).foregroundStyle(pw.percent <= 15 && !pw.onAC ? p.crit : p.value)
                        Text("%").font(.system(size: 11, weight: .light)).foregroundStyle(p.secondary)
                    }
                    Text(status(pw)).font(smallFont).foregroundStyle(p.secondary)
                    Spacer()
                    if let w = pw.systemWatts {
                        Text(String(format: "%.1f W", w)).font(smallFont).foregroundStyle(p.secondary)
                    }
                }
                if settings.isVisible(.powerBar) { ThinBar(fraction: Double(pw.percent) / 100, p: p) }
            }
        }
    }

    private func status(_ pw: PowerSample) -> String {
        if pw.charging { return pw.minutesRemaining.map { "puni se · \(Fmt.minutes($0))" } ?? "puni se" }
        if pw.onAC { return "na punjaču" }
        return pw.minutesRemaining.map { "baterija · \(Fmt.minutes($0))" } ?? "baterija"
    }
}

struct ProcessSection: View {
    @ObservedObject var monitor: Monitor
    @EnvironmentObject var interaction: Interaction
    @EnvironmentObject var settings: Settings
    let p: Palette

    private let cpuWidth: CGFloat = 44
    private let memWidth: CGFloat = 56

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
          if settings.isVisible(.procTopCPU) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    SectionLabel(text: "Procesi", p: p)
                    Spacer()
                    if let snap = monitor.processes {
                        Text("\(snap.count)").font(smallFont).foregroundStyle(p.label)
                    }
                }
                if let snap = monitor.processes {
                    if snap.topCPU.isEmpty {
                        Text("—").font(smallFont).foregroundStyle(p.label)
                    }
                    ForEach(snap.topCPU) { proc in
                        HStack(spacing: 6) {
                            Text(proc.name)
                                .lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(proc.cpu >= 50 ? p.value : p.secondary)
                            if let owner = proc.owner {
                                Text(owner)
                                    .font(.system(size: 8, weight: .semibold)).tracking(1)
                                    .foregroundStyle(p.label)
                            }
                            Spacer(minLength: 4)
                            Text(Fmt.cpu(proc.cpu))
                                .foregroundStyle(proc.cpu >= 90 ? p.warn : p.secondary)
                                .frame(width: cpuWidth, alignment: .trailing)
                            Text(Fmt.mem(proc.memory))
                                .foregroundStyle(p.label)
                                .frame(width: memWidth, alignment: .trailing)
                        }
                        .font(smallFont)
                        .optionClick { interaction.processMenu(proc) }
                    }
                }
            }

          }
            if settings.isVisible(.procTopMemory), let snap = monitor.processes, !snap.topMemory.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    SectionLabel(text: "Najviše memorije", p: p)
                    ForEach(snap.topMemory) { app in
                        HStack(spacing: 6) {
                            Text(app.name)
                                .lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(p.secondary)
                            if app.processes > 1 {
                                Text("×\(app.processes)").foregroundStyle(p.label)
                            }
                            Spacer(minLength: 4)
                            Text(Fmt.mem(app.memory))
                                .foregroundStyle(p.secondary)
                                .frame(width: memWidth, alignment: .trailing)
                        }
                        .font(smallFont)
                        .optionClick { interaction.appMenu(app.name) }
                    }
                }
            }
        }
    }
}

// MARK: - Root

struct AlertLines: View {
    @ObservedObject var alerts: AlertCenter
    let p: Palette
    var body: some View {
        if !alerts.active.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(alerts.active, id: \.self) { line in
                    HStack(spacing: 6) {
                        Circle().fill(p.crit).frame(width: 5, height: 5)
                        Text(line).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            .font(smallFont)
            .foregroundStyle(p.crit)
        }
    }
}

struct WidgetRoot: View {
    @ObservedObject var monitor: Monitor
    @ObservedObject var settings: Settings
    let alerts: AlertCenter
    @EnvironmentObject var interaction: Interaction

    var body: some View {
        let p = Palette(brightness: settings.brightness)
        VStack(alignment: .leading, spacing: 17) {
            AlertLines(alerts: alerts, p: p)
            if interaction.active {
                Text("⌥  klik na proces, aplikaciju, disk ili zaglavlje")
                    .font(smallFont).foregroundStyle(p.secondary)
            }
            if settings.isVisible(.headerSystem) || settings.isVisible(.headerThermal) {
                HeaderSection(monitor: monitor, p: p).optionClick { interaction.headerMenu() }
            }
            if settings.isVisible(.cpu) { CPUSection(monitor: monitor, p: p) }
            if settings.isVisible(.gpu) { GPUSection(monitor: monitor, p: p) }
            if settings.isVisible(.memory) { MemorySection(monitor: monitor, p: p) }
            if settings.isVisible(.disk) {
                DiskSection(monitor: monitor, p: p).optionClick { interaction.diskMenu() }
            }
            if settings.isVisible(.network) { NetworkSection(monitor: monitor, p: p) }
            if settings.isVisible(.power) { PowerSection(monitor: monitor, p: p) }
            if settings.isVisible(.procTopCPU) || settings.isVisible(.procTopMemory) {
                ProcessSection(monitor: monitor, p: p)
            }
        }
        .frame(width: WidgetLayout.contentWidth, alignment: .leading)
        .padding(.leading, WidgetLayout.leftMargin)
        .padding(.top, WidgetLayout.topMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

enum WidgetLayout {
    static let contentWidth: CGFloat = 248
    /// Where the content starts, measured from the top-left of the visible screen area.
    static let left: CGFloat = 28
    static let top: CGFloat = 22
    /// The window itself starts this far in, so the rounded corners of a window covering the
    /// desktop do not leave a few pixels of it uncovered (that would count as "visible").
    static let windowInsetX: CGFloat = 24
    static let windowInsetY: CGFloat = 18
    static var leftMargin: CGFloat { left - windowInsetX }
    static var topMargin: CGFloat { top - windowInsetY }
    static var windowWidth: CGFloat { leftMargin + contentWidth + 8 }
}
