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

/// Everything the widget shows, published as one value so a refresh is a single SwiftUI update.
struct MonitorState {
    var cpu: CPUSample?
    var memory: MemorySample?
    var gpu: Double?
    var disk: DiskSample?
    var network: NetworkSample?
    var power: PowerSample?
    var load: (Double, Double, Double) = (0, 0, 0)
    var uptime: TimeInterval = 0
    var processes: ProcessSnapshot?
    var metal: MetalSample?
    var cpuSoc: CPUSocSample?
    var thermal: ThermalSample?

    var cpuHistory = History()
    var gpuHistory = History()
    var memHistory = History()
    var netInHistory = History()
    var netOutHistory = History()
}

@MainActor
final class Monitor: ObservableObject {
    /// What the views render. Only updated while the widget is actually visible on screen.
    @Published private(set) var shown = MonitorState()
    /// Always kept current, so the graphs are complete the moment the desktop is revealed.
    private var state = MonitorState()
    var latest: MonitorState { state }

    /// Immediate per-core CPU sample, for the moment the CPU stage becomes visible.
    func sampleCPUNow() -> CPUSocSample? {
        let c = cpuSocSampler.sample()
        state.cpuSoc = c
        return c
    }

    /// Immediate GPU sample, for the moment the stage becomes visible.
    func sampleMetalNow() -> MetalSample {
        let m = metalSampler.sample()
        state.metal = m
        return m
    }

    var cpu: CPUSample? { shown.cpu }
    var memory: MemorySample? { shown.memory }
    var gpu: Double? { shown.gpu }
    var disk: DiskSample? { shown.disk }
    var network: NetworkSample? { shown.network }
    var power: PowerSample? { shown.power }
    var load: (Double, Double, Double) { shown.load }
    var uptime: TimeInterval { shown.uptime }
    var processes: ProcessSnapshot? { shown.processes }
    var thermal: ThermalSample? { shown.thermal }
    var cpuHistory: History { shown.cpuHistory }
    var gpuHistory: History { shown.gpuHistory }
    var memHistory: History { shown.memHistory }
    var netInHistory: History { shown.netInHistory }
    var netOutHistory: History { shown.netOutHistory }

    private let cpuSampler = CPUSampler()
    private let diskSampler = DiskSampler()
    private let netSampler = NetworkSampler()
    private let procSampler = ProcessSampler()
    private let netProcSampler = NetProcessSampler()
    private let flowSampler = NetFlowSampler()
    private let flowQueue = DispatchQueue(label: "exile.flows", qos: .utility)
    private var flowBusy = false
    /// Sample per-connection traffic (the right panel is visible).
    var sampleFlows = false
    var flowDNS = true { didSet { flowSampler.dns.enabled = flowDNS } }
    var flowResolver: ReverseDNS { flowSampler.dns }
    /// Called on the main thread with each new connection snapshot.
    var onFlows: ((NetFlowSnapshot?) -> Void)?
    let metalSampler = MetalSampler()
    private let cpuSocSampler = CPUSocSampler()
    private let thermalSampler = ThermalSampler()
    let history = HistoryStore()
    /// Per-core CPU detail for the CPU stage: sampled only while it is visible.
    var sampleCPU = false
    /// GPU detail for the center stage: sampled only while the stage is on.
    var sampleMetal = false {
        didSet { metalSampler.setPolling(sampleMetal) }
    }
    /// Called after every refresh with the complete state (the stage is plain Core Animation, not SwiftUI).
    var onRefresh: ((MonitorState) -> Void)?
    private let procQueue = DispatchQueue(label: "exile.processes", qos: .utility)
    private var procBusy = false
    private var timer: Timer?
    private var lastProcessSample: TimeInterval = -.infinity
    private var lastSlowSample: TimeInterval = -.infinity

    /// Spawning ps is the most expensive sampling we do: only when the section is shown.
    var sampleProcesses = true

    /// Set from the window's occlusion state. Redrawing SwiftUI is most of our cost,
    /// and the desktop is usually covered by windows.
    var isVisible = true {
        didSet { if isVisible && !oldValue { shown = state } }
    }

    func start(interval: TimeInterval) {
        // Prime the delta-based samplers so the first visible frame has real numbers.
        _ = cpuSampler.sample()
        _ = diskSampler.sample()
        _ = netSampler.sample()
        refresh()
        setInterval(interval)
    }

    func setInterval(_ interval: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        t.tolerance = interval * 0.15
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func refresh() {
        if let c = cpuSampler.sample() {
            state.cpu = c
            state.cpuHistory.push(c.total)
        }
        if let m = MemorySampler.sample() {
            state.memory = m
            state.memHistory.push(m.usedFraction)
        }
        if let g = GPUSampler.sample() {
            state.gpu = g
            state.gpuHistory.push(g)
        }
        let n = netSampler.sample()
        state.network = n
        state.netInHistory.push(n.inPerSec)
        state.netOutHistory.push(n.outPerSec)

        state.disk = diskSampler.sample()

        let now = ProcessInfo.processInfo.systemUptime

        // Processes: every 2 s while visible, every 10 s while hidden (so the first
        // visible frame already has CPU deltas). Off the main thread: it spawns /bin/ps.
        let processEvery: TimeInterval = isVisible ? 1.9 : 9.9
        if sampleProcesses && now - lastProcessSample >= processEvery && !procBusy {
            procBusy = true
            lastProcessSample = now
            let sampler = procSampler, netSampler = netProcSampler
            procQueue.async { [weak self] in
                var snapshot = sampler.sample()
                snapshot?.network = netSampler.sample()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.procBusy = false
                    if let snapshot {
                        self.state.processes = snapshot
                        if self.isVisible { self.shown.processes = snapshot }
                    }
                }
            }
        }

        // Slow-moving values: every 5 seconds is plenty.
        if now - lastSlowSample >= 4.9 {
            lastSlowSample = now
            state.power = PowerSampler.sample()
            state.load = SystemInfo.loadAverage()
            state.uptime = SystemInfo.uptime
            state.thermal = thermalSampler.sample()
        }

        if sampleFlows && !flowBusy {
            flowBusy = true
            let sampler = flowSampler
            flowQueue.async { [weak self] in
                let snap = sampler.sample()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.flowBusy = false
                    self.onFlows?(snap)
                }
            }
        }

        if sampleMetal { state.metal = metalSampler.sample() }
        if sampleCPU { state.cpuSoc = cpuSocSampler.sample() }

        if isVisible { shown = state }
        history.record(state)
        onRefresh?(state)
    }
}

/// User-facing toggles, persisted in UserDefaults.
@MainActor
final class Settings: ObservableObject {
    enum Section: String, CaseIterable, Identifiable {
        case header, cpu, gpu, memory, disk, network, power, processes, cpuStage, metal, netFlows, crypto, dock, menuBar, alerts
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
            case .processes: return "Procesi"
            case .cpuStage: return "CPU animacija (centar)"
            case .metal: return "Metal animacija (centar)"
            case .netFlows: return "Mrežni tokovi (desno)"
            case .dock: return "Exile Dock (dole, umesto Apple-ovog)"
            case .crypto: return "Kripto tickeri (gore u centru)"
            case .menuBar: return "Vrednosti u traci menija"
            case .alerts: return "Upozorenja"
            }
        }
        var items: [Item] { Item.allCases.filter { $0.section == self } }
    }

    /// Finer switches inside a section. Stored in the same `hidden` set as the sections.
    enum Item: String, CaseIterable, Identifiable {
        case headerSystem, headerThermal
        case cpuCores, cpuGraph
        case gpuGraph
        case memoryBar, memoryDetail
        case diskBar, diskIO
        case netApps, netGraph
        case powerBar
        case procTopCPU, procTopMemory
        case flowDiagram, flowConnections, flowListening, flowLoopback, flowDNS
        case dockAutohide
        case cryptoChart, cryptoChange, cryptoHighLow, cryptoColors
        case mbCPU, mbGPU, mbMemory, mbNetwork, mbTemp, mbCrypto, mbVPN
        case alertRunaway, alertMemory, alertDisk, alertThermal, alertNotify
        var id: String { rawValue }
        var section: Section {
            switch self {
            case .headerSystem, .headerThermal: return .header
            case .cpuCores, .cpuGraph: return .cpu
            case .gpuGraph: return .gpu
            case .memoryBar, .memoryDetail: return .memory
            case .diskBar, .diskIO: return .disk
            case .netApps, .netGraph: return .network
            case .powerBar: return .power
            case .procTopCPU, .procTopMemory: return .processes
            case .flowDiagram, .flowConnections, .flowListening, .flowLoopback, .flowDNS: return .netFlows
            case .dockAutohide: return .dock
            case .cryptoChart, .cryptoChange, .cryptoHighLow, .cryptoColors: return .crypto
            case .mbCPU, .mbGPU, .mbMemory, .mbNetwork, .mbTemp, .mbCrypto, .mbVPN: return .menuBar
            case .alertRunaway, .alertMemory, .alertDisk, .alertThermal, .alertNotify: return .alerts
            }
        }
        var title: String {
            switch self {
            case .headerSystem: return "čip, uptime, load"
            case .headerThermal: return "temperatura i ventilator"
            case .cpuCores: return "jezgra (P i E)"
            case .cpuGraph: return "grafik 60 s"
            case .gpuGraph: return "grafik 60 s"
            case .memoryBar: return "traka"
            case .memoryDetail: return "app, wired, compressed, keš, swap"
            case .diskBar: return "traka popunjenosti"
            case .diskIO: return "čitanje i pisanje"
            case .netApps: return "aplikacije koje koriste mrežu"
            case .netGraph: return "grafik 60 s"
            case .powerBar: return "traka baterije"
            case .procTopCPU: return "najviše CPU-a"
            case .procTopMemory: return "najviše memorije"
            case .flowDiagram: return "dijagram proces ↔ port"
            case .flowConnections: return "aktivne veze"
            case .flowListening: return "otvoreni portovi na ovom Mac-u"
            case .flowLoopback: return "lokalni saobraćaj (loopback)"
            case .flowDNS: return "imena servera (reverse DNS)"
            case .dockAutohide: return "skloni se kad prozor uđe u njega"
            case .cryptoChart: return "grafikon"
            case .cryptoChange: return "promena za 24 h"
            case .cryptoHighLow: return "maksimum, minimum i promet 24 h"
            case .cryptoColors: return "zeleno i crveno za rast i pad"
            case .mbCPU: return "CPU"
            case .mbGPU: return "GPU"
            case .mbMemory: return "memorija"
            case .mbNetwork: return "mreža ↓ ↑"
            case .mbTemp: return "temperatura CPU-a"
            case .mbCrypto: return "prvi kripto par"
            case .mbVPN: return "Mullvad VPN (zemlja izlaza)"
            case .alertRunaway: return "proces iznad 100% CPU-a 10 min"
            case .alertMemory: return "kritičan pritisak memorije"
            case .alertDisk: return "skoro pun disk"
            case .alertThermal: return "usporavanje zbog toplote"
            case .alertNotify: return "i kao obaveštenje sistema"
            }
        }
        /// Off until switched on.
        var defaultOff: Bool { self == .flowLoopback || self == .cryptoColors || self == .mbGPU }
    }

    @Published var hidden: Set<String> {
        didSet { UserDefaults.standard.set(Array(hidden), forKey: "hiddenSections") }
    }
    @Published var brightness: Double {
        didSet { UserDefaults.standard.set(brightness, forKey: "brightness") }
    }
    @Published var interval: Double {
        didSet { UserDefaults.standard.set(interval, forKey: "interval") }
    }
    /// Four slots, "" = empty. Binance pairs such as BTCUSDT.
    @Published var cryptoSymbols: [String] {
        didSet { UserDefaults.standard.set(cryptoSymbols, forKey: "cryptoSymbols") }
    }
    @Published var cryptoRange: CryptoRange {
        didSet { UserDefaults.standard.set(cryptoRange.rawValue, forKey: "cryptoRange") }
    }

    init() {
        var h = Set(UserDefaults.standard.stringArray(forKey: "hiddenSections") ?? [])
        // Switches that start off: stored once as hidden, after that the user decides. Saved here
        // explicitly: didSet does not run in init, and without this they came back on next launch.
        let seeded = Set(UserDefaults.standard.stringArray(forKey: "seededDefaults") ?? [])
        let fresh = Item.allCases.filter { $0.defaultOff && !seeded.contains($0.rawValue) }
        if !fresh.isEmpty {
            for item in fresh { h.insert(item.rawValue) }
            UserDefaults.standard.set(Array(h), forKey: "hiddenSections")
            UserDefaults.standard.set(Array(seeded) + fresh.map(\.rawValue), forKey: "seededDefaults")
        }
        hidden = h
        let b = UserDefaults.standard.double(forKey: "brightness")
        brightness = b == 0 ? 1.0 : b
        let i = UserDefaults.standard.double(forKey: "interval")
        interval = i == 0 ? 2.0 : i
        var syms = UserDefaults.standard.stringArray(forKey: "cryptoSymbols") ?? ["BTCUSDT", "ETHUSDT", "SOLUSDT", ""]
        while syms.count < CryptoModel.maxPairs { syms.append("") }
        cryptoSymbols = Array(syms.prefix(CryptoModel.maxPairs))
        cryptoRange = CryptoRange(rawValue: UserDefaults.standard.string(forKey: "cryptoRange") ?? "") ?? .h24
    }

    func isVisible(_ s: Section) -> Bool { !hidden.contains(s.rawValue) }

    /// An item counts only when its section is on too.
    func isVisible(_ i: Item) -> Bool { isVisible(i.section) && !hidden.contains(i.rawValue) }
    func isChecked(_ i: Item) -> Bool { !hidden.contains(i.rawValue) }

    func toggle(_ s: Section) { set(s.rawValue, !isVisible(s)) }

    func set(_ key: String, _ on: Bool) {
        if on { hidden.remove(key) } else { hidden.insert(key) }
    }
}
