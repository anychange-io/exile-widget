import Combine
import Foundation

/// Fixed-length history for sparklines.
struct History {
    let capacity: Int
    private(set) var values: [Double] = []

    init(capacity: Int = 60) { self.capacity = capacity }

    mutating func push(_ v: Double) {
        values.append(v)
        if values.count > capacity { values.removeFirst(values.count - capacity) }
    }
}

@MainActor
final class Monitor: ObservableObject {
    @Published private(set) var cpu: CPUSample?
    @Published private(set) var memory: MemorySample?
    @Published private(set) var gpu: Double?
    @Published private(set) var disk: DiskSample?
    @Published private(set) var network: NetworkSample?
    @Published private(set) var power: PowerSample?
    @Published private(set) var load: (Double, Double, Double) = (0, 0, 0)
    @Published private(set) var uptime: TimeInterval = 0

    @Published private(set) var cpuHistory = History()
    @Published private(set) var gpuHistory = History()
    @Published private(set) var memHistory = History()
    @Published private(set) var netInHistory = History()
    @Published private(set) var netOutHistory = History()

    private let cpuSampler = CPUSampler()
    private let diskSampler = DiskSampler()
    private let netSampler = NetworkSampler()
    private var timer: Timer?
    private var tick = 0

    func start() {
        // Prime the delta-based samplers so the first visible frame has real numbers.
        _ = cpuSampler.sample()
        _ = diskSampler.sample()
        _ = netSampler.sample()
        refresh()

        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        t.tolerance = 0.15
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func refresh() {
        tick += 1

        if let c = cpuSampler.sample() {
            cpu = c
            cpuHistory.push(c.total)
        }
        if let m = MemorySampler.sample() {
            memory = m
            memHistory.push(m.usedFraction)
        }
        if let g = GPUSampler.sample() {
            gpu = g
            gpuHistory.push(g)
        }
        let n = netSampler.sample()
        network = n
        netInHistory.push(n.inPerSec)
        netOutHistory.push(n.outPerSec)

        disk = diskSampler.sample()

        // Slow-moving values: every 5 seconds is plenty.
        if tick % 5 == 1 {
            power = PowerSampler.sample()
            load = SystemInfo.loadAverage()
            uptime = SystemInfo.uptime
        }
    }
}

/// User-facing toggles, persisted in UserDefaults.
@MainActor
final class Settings: ObservableObject {
    enum Section: String, CaseIterable, Identifiable {
        case header, cpu, gpu, memory, disk, network, power
        var id: String { rawValue }
        var title: String {
            switch self {
            case .header: return "Sistem"
            case .cpu: return "CPU"
            case .gpu: return "GPU"
            case .memory: return "Memorija"
            case .disk: return "Disk"
            case .network: return "Mreža"
            case .power: return "Napajanje"
            }
        }
    }

    @Published var hidden: Set<String> {
        didSet { UserDefaults.standard.set(Array(hidden), forKey: "hiddenSections") }
    }
    @Published var brightness: Double {
        didSet { UserDefaults.standard.set(brightness, forKey: "brightness") }
    }

    init() {
        hidden = Set(UserDefaults.standard.stringArray(forKey: "hiddenSections") ?? [])
        let b = UserDefaults.standard.double(forKey: "brightness")
        brightness = b == 0 ? 1.0 : b
    }

    func isVisible(_ s: Section) -> Bool { !hidden.contains(s.rawValue) }

    func toggle(_ s: Section) {
        if hidden.contains(s.rawValue) { hidden.remove(s.rawValue) } else { hidden.insert(s.rawValue) }
    }
}
