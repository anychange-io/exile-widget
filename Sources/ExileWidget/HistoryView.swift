import AppKit
import Charts
import SwiftUI

@MainActor
final class HistoryModel: ObservableObject {
    enum Span: String, CaseIterable, Identifiable {
        case h1 = "1 h", h6 = "6 h", h24 = "24 h", d7 = "7 dana"
        var id: String { rawValue }
        var seconds: TimeInterval {
            switch self {
            case .h1: return 3600
            case .h6: return 6 * 3600
            case .h24: return 86400
            case .d7: return 7 * 86400
            }
        }
    }

    @Published var span: Span = .h24 { didSet { reload() } }
    @Published private(set) var points: [HistoryPoint] = []
    @Published private(set) var top: [HistoryTopProcess] = []
    private let store: HistoryStore
    private var timer: Timer?

    init(store: HistoryStore) {
        self.store = store
        reload()
    }

    func reload() {
        points = store.points(span: span.seconds)
        top = store.topProcesses(span: span.seconds)
    }

    func startAutoReload() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    func stopAutoReload() { timer?.invalidate(); timer = nil }
}

struct HistoryView: View {
    @ObservedObject var model: HistoryModel

    private let label = Font.system(size: 9.5, weight: .semibold)
    private let small = Font.system(size: 11).monospacedDigit()

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Text("ISTORIJA").font(label).tracking(2.4).foregroundStyle(.white.opacity(0.34))
                Spacer()
                Picker("", selection: $model.span) {
                    ForEach(HistoryModel.Span.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 260)
            }

            if model.points.count < 2 {
                Spacer()
                Text("Još nema dovoljno podataka: tačka se upisuje svakih 30 s.")
                    .font(small).foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                HStack(alignment: .top, spacing: 36) {
                    Grid(horizontalSpacing: 30, verticalSpacing: 22) {
                        GridRow {
                            chart("CPU", unit: "%", { $0.cpu * 100 }, max: 100)
                            chart("GPU", unit: "%", { $0.gpu * 100 }, max: 100)
                        }
                        GridRow {
                            chart("Memorija", unit: "GB", { $0.memUsed }, second: { $0.swap }, secondName: "swap",
                                  max: Double(SystemInfo.memory) / 1_073_741_824)
                            chart("Temperatura CPU", unit: "°", { $0.cpuTemp })
                        }
                        GridRow {
                            chart("Mreža ↓ / ↑", unit: "MB/s", { $0.netIn / 1e6 }, second: { $0.netOut / 1e6 }, secondName: "↑")
                            chart("Disk čitanje / pisanje", unit: "MB/s", { $0.diskRead / 1e6 }, second: { $0.diskWrite / 1e6 }, secondName: "pisanje")
                        }
                        GridRow {
                            chart("Potrošnja sistema", unit: "W", { $0.watts })
                            Color.clear.frame(height: 1)
                        }
                    }
                    topList.frame(width: 230)
                }
            }
        }
        .padding(28)
        .frame(minWidth: 960, minHeight: 700)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    // MARK: Pieces

    private func chart(_ title: String, unit: String, _ value: @escaping (HistoryPoint) -> Double,
                       second: ((HistoryPoint) -> Double)? = nil, secondName: String = "",
                       max: Double? = nil) -> some View {
        let values = model.points.map(value)
        let avg = values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
        let peak = values.max() ?? 0
        // The scale must hold the second series too (upload, swap, writes), or it draws off the chart.
        let top = Swift.max(peak, second.map { f in model.points.map(f).max() ?? 0 } ?? 0)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title.uppercased()).font(label).tracking(2).foregroundStyle(.white.opacity(0.34))
                Spacer()
                Text("prosek \(fmt(avg)) · max \(fmt(peak)) \(unit)").font(small).foregroundStyle(.white.opacity(0.45))
            }
            Chart {
                ForEach(model.points) { p in
                    AreaMark(x: .value("t", p.t), y: .value(title, value(p)), series: .value("s", "a"))
                        .foregroundStyle(.linearGradient(colors: [.white.opacity(0.16), .white.opacity(0)],
                                                         startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.monotone)
                    LineMark(x: .value("t", p.t), y: .value(title, value(p)), series: .value("s", "a"))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                        .interpolationMethod(.monotone)
                    if let second {
                        LineMark(x: .value("t", p.t), y: .value(secondName, second(p)), series: .value("s", "b"))
                            .foregroundStyle(.white.opacity(0.35))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            .interpolationMethod(.monotone)
                    }
                }
            }
            .chartYScale(domain: 0...(max ?? Swift.max(top * 1.15, 0.001)))
            .chartPlotStyle { $0.clipped() }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                    AxisValueLabel(format: model.span == .d7 ? .dateTime.weekday(.abbreviated).day() : .dateTime.hour().minute())
                        .foregroundStyle(.white.opacity(0.35))
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine().foregroundStyle(.white.opacity(0.06))
                    AxisValueLabel().foregroundStyle(.white.opacity(0.35))
                }
            }
            .frame(height: 110)
        }
    }

    private var topList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("NAJAKTIVNIJI PROCESI").font(label).tracking(2).foregroundStyle(.white.opacity(0.34))
            Text("koliko je dugo bio na vrhu po CPU-u").font(small).foregroundStyle(.white.opacity(0.3))
            ForEach(model.top) { p in
                HStack {
                    Text(p.name).lineLimit(1).truncationMode(.middle).foregroundStyle(.white.opacity(0.72))
                    Spacer(minLength: 6)
                    Text(p.windows * Int(HistoryStore.window) < 60
                         ? "\(p.windows * Int(HistoryStore.window))s"
                         : Fmt.duration(TimeInterval(p.windows) * HistoryStore.window))
                        .foregroundStyle(.white.opacity(0.45))
                    Text(Fmt.cpu(p.avgCPU)).foregroundStyle(.white.opacity(0.3))
                        .frame(width: 48, alignment: .trailing)
                }
                .font(small)
            }
            if model.top.isEmpty {
                Text("—").font(small).foregroundStyle(.white.opacity(0.3))
            }
        }
    }

    private func fmt(_ v: Double) -> String {
        v >= 100 ? String(format: "%.0f", v) : v >= 10 ? String(format: "%.1f", v) : String(format: "%.2f", v)
    }
}

/// The history window: an ordinary window opened from the menu bar icon.
@MainActor
final class HistoryWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: HistoryModel

    init(store: HistoryStore) {
        model = HistoryModel(store: store)
    }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 720),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Exile Widget: istorija"
            w.titlebarAppearsTransparent = true
            w.backgroundColor = .black
            w.appearance = NSAppearance(named: .darkAqua)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: HistoryView(model: model))
            w.delegate = self
            w.center()
            window = w
        }
        model.reload()
        model.startAutoReload()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.stopAutoReload()
    }
}
