import AppKit
import Combine
import ServiceManagement
import SwiftUI
import UserNotifications

/// Borderless, transparent window living just above the wallpaper.
/// It never takes focus, ignores the mouse, stays on every Space and survives Mission Control.
final class DesktopWindow: NSWindow {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        // Wallpaper sits at desktopWindow-1, Dock's fullscreen backdrop at desktopWindow+1,
        // Finder's desktop icons far above. +2 keeps us over both backdrops and under the icons.
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 2)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let monitor = Monitor()
    private let settings = Settings()
    private let alerts = AlertCenter()
    private lazy var historyWindow = HistoryWindowController(store: monitor.history)
    private let interaction = Interaction()
    private lazy var foldersWindow = LargestFoldersWindow()
    private var window: DesktopWindow!
    // Center-of-desktop animations, stacked CPU above GPU.
    private var cpuWindow: DesktopWindow?, cpuView: CPUStageView?, cpuVisible = false
    private var metalWindow: DesktopWindow?, metalView: MetalStageView?, metalVisible = false
    // Right side: network flows.
    private var netWindow: DesktopWindow?, netView: NetStageView?, netVisible = false
    private lazy var prefsWindow = PreferencesWindow(settings: settings) { [weak self] in self?.toggleLogin() }
    private var observers: Set<AnyCancellable> = []
    private let dock = ExileDock()
    private let controls = ControlPanel()
    private var vpnStatus: Mullvad.Status?
    private var vpnBusy = false
    private var statusMenu: NSMenu!
    // Top center: crypto tickers.
    private let crypto = CryptoModel()
    private var cryptoWindow: DesktopWindow?, cryptoVisible = false
    private static let cryptoHeight: CGFloat = 118
    private var sigterm: DispatchSourceSignal?
    private var lastHidden: Set<String> = []
    private var statusItem: NSStatusItem!
    private var contentHeight: CGFloat = 0
    private var coverageTicks = 0
    private let debug = ProcessInfo.processInfo.environment["EXILE_DEBUG"] != nil

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = DesktopWindow()
        let host = ClickThroughHostingView(rootView: WidgetRoot(monitor: monitor, settings: settings, alerts: alerts)
            .environmentObject(interaction)
            .environmentObject(settings))
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        window.contentView = host
        place()
        window.orderFrontRegardless()

        // Hold ⌥: the widget takes clicks. Let go: it is wallpaper again.
        interaction.onChange = { [weak self] active in
            self?.window.ignoresMouseEvents = !active
            self?.cryptoWindow?.ignoresMouseEvents = !active
        }
        interaction.openHistory = { [weak self] in self?.historyWindow.show() }
        interaction.showLargestFolders = { [weak self] in self?.foldersWindow.show() }
        // EXILE_OPEN=history|folders opens that window at launch (diagnostics).
        switch ProcessInfo.processInfo.environment["EXILE_OPEN"] {
        case "history": DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.historyWindow.show() }
        case "folders": DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.foldersWindow.show() }
        case "settings": DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.prefsWindow.show() }
        case "controls": DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            if let b = self.statusItem.button { self.statusClicked(b) }
        }
        default: break
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        setUpStatusItem()
        alerts.allows = { [weak self] item in self?.settings.isVisible(item) ?? true }
        alerts.enabled = settings.isVisible(.alerts)
        if alerts.enabled { alerts.requestPermission() }
        monitor.flowDNS = settings.isVisible(.flowDNS)
        applyDock()
        // pkill / launchctl stop send SIGTERM, which skips applicationWillTerminate: route it
        // through terminate so Apple's Dock always comes back.
        signal(SIGTERM, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        src.setEventHandler { NSApp.terminate(nil) }
        src.resume()
        sigterm = src
        updateSamplingFlags()
        monitor.onFlows = { [weak self] snap in
            guard let self, self.netVisible else { return }
            self.netView?.update(snap, network: self.monitor.latest.network, dns: self.monitor.flowResolver,
                                 loopback: self.settings.isVisible(.flowLoopback),
                                 brightness: CGFloat(self.settings.brightness))
        }
        // Every switch (menu or settings window) lands here.
        lastHidden = settings.hidden
        settings.$hidden.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.settingsChanged() }.store(in: &observers)
        settings.$brightness.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] v in self?.dock.brightness = CGFloat(v) }.store(in: &observers)
        settings.$cryptoSymbols.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyCrypto(); self?.placeStages() }.store(in: &observers)
        settings.$cryptoRange.dropFirst().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyCrypto() }.store(in: &observers)
        settings.$interval.dropFirst().removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] v in self?.monitor.setInterval(v) }.store(in: &observers)
        monitor.onRefresh = { [weak self] state in
            guard let self else { return }
            self.alerts.evaluate(state)
            self.pollVPN()
            self.updateStatusTitle(state)
            let b = CGFloat(self.settings.brightness)
            if self.metalVisible { self.metalView?.update(state.metal, gpuTemp: state.thermal?.gpu, brightness: b) }
            if self.cpuVisible {
                self.cpuView?.update(soc: state.cpuSoc, processes: state.processes, load: state.load,
                                     thermal: state.thermal, brightness: b)
            }
        }
        applyStageSettings()
        monitor.start(interval: settings.interval)

        // Twice a second is cheap (one window-list call) and makes the widget come alive
        // almost immediately when the desktop is revealed.
        updateCoverage()
        let coverage = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateCoverage() }
        }
        coverage.tolerance = 0.1
        RunLoop.main.add(coverage, forMode: .common)
    }

    /// Top-left of the primary display (the one with the menu bar), full height so
    /// toggling sections never needs a resize.
    private func place() {
        guard let screen = NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        window.setFrame(NSRect(x: vf.minX + WidgetLayout.windowInsetX, y: vf.minY,
                               width: WidgetLayout.windowWidth, height: vf.height - WidgetLayout.windowInsetY),
                        display: true)
    }

    @objc private func screensChanged() {
        place()
        placeStages()
        dock.place()
    }

    private func settingsChanged() {
        let changed = lastHidden.symmetricDifference(settings.hidden)
        lastHidden = settings.hidden
        contentHeight = 0
        if changed.contains(Settings.Section.alerts.rawValue) {
            alerts.enabled = settings.isVisible(.alerts)
            if alerts.enabled { alerts.requestPermission() }
        }
        monitor.flowDNS = settings.isVisible(.flowDNS)
        applyDock()
        applyStageSettings()
    }

    private var activeCryptoSymbols: [String] { settings.cryptoSymbols.filter { !$0.isEmpty } }

    private func applyCrypto() {
        let wantTickers = settings.isVisible(.crypto) && !activeCryptoSymbols.isEmpty
        let wantMenuBar = settings.isVisible(.mbCrypto) && !activeCryptoSymbols.isEmpty
        if wantTickers || wantMenuBar { crypto.start(symbols: activeCryptoSymbols, range: settings.cryptoRange) }
        else { crypto.stop() }
        if wantTickers {
            if cryptoWindow == nil {
                let w = DesktopWindow()
                let host = ClickThroughHostingView(rootView: AnyView(EmptyView()))
                host.wantsLayer = true
                host.layer?.backgroundColor = .clear
                w.contentView = host
                cryptoWindow = w
            }
            cryptoWindow?.orderFrontRegardless()
        } else {
            cryptoWindow?.orderOut(nil)
            cryptoVisible = false
            crypto.isVisible = false        // keep prices fresh for the menu bar without redrawing
        }
        updateStatusTitle(monitor.latest)
    }

    private func applyDock() {
        dock.autohide = settings.isVisible(.dockAutohide)
        dock.brightness = CGFloat(settings.brightness)
        dock.setEnabled(settings.isVisible(.dock))
    }

    func applicationWillTerminate(_ notification: Notification) {
        if dock.enabled { SystemDock.restore() }
    }

    // MARK: Center stages (CPU above, GPU below)

    private func applyStageSettings() {
        if settings.isVisible(.cpuStage) {
            if cpuWindow == nil {
                let w = DesktopWindow()
                let v = CPUStageView(performanceCores: SystemInfo.performanceCores,
                                     efficiencyCores: SystemInfo.efficiencyCores)
                w.contentView = v
                cpuWindow = w; cpuView = v
            }
            cpuWindow?.orderFrontRegardless()
        } else {
            cpuWindow?.orderOut(nil)
            cpuVisible = false
        }
        if settings.isVisible(.metal) {
            if metalWindow == nil {
                let w = DesktopWindow()
                let v = MetalStageView(cores: monitor.metalSampler.cores, states: monitor.metalSampler.stateCount)
                w.contentView = v
                metalWindow = w; metalView = v
            }
            metalWindow?.orderFrontRegardless()
        } else {
            metalWindow?.orderOut(nil)
            metalVisible = false
        }
        if settings.isVisible(.netFlows) {
            let parts = NetStageView.Parts(diagram: settings.isVisible(.flowDiagram),
                                           connections: settings.isVisible(.flowConnections),
                                           listening: settings.isVisible(.flowListening))
            if netWindow == nil {
                let w = DesktopWindow()
                let v = NetStageView(parts: parts)
                w.contentView = v
                netWindow = w; netView = v
            } else {
                netView?.configure(parts)
            }
            netWindow?.orderFrontRegardless()
        } else {
            netWindow?.orderOut(nil)
            netVisible = false
        }
        applyCrypto()
        placeStages()
        updateSamplingFlags()
    }

    /// Stacks the enabled stages around the vertical center of the primary display.
    private func placeStages() {
        guard let screen = NSScreen.screens.first else { return }
        let vf = screen.visibleFrame

        // Right panel: top-right, mirroring the widget's margins.
        var right = vf.maxX - 16
        if settings.isVisible(.netFlows), let w = netWindow, let v = netView {
            let size = CGSize(width: NetStageView.width, height: NetStageView.height(v.parts))
            let x = vf.maxX - WidgetLayout.left - size.width
            w.setFrame(NSRect(x: x, y: vf.maxY - WidgetLayout.top - size.height,
                              width: size.width, height: size.height), display: true)
            right = x - 18
        }
        // The center stages sit between the widget and the panel, scaled down if they do not fit.
        let left = vf.minX + WidgetLayout.left + WidgetLayout.contentWidth + 18
        var ceiling = vf.maxY
        if settings.isVisible(.crypto), let w = cryptoWindow, let host = w.contentView as? ClickThroughHostingView<AnyView> {
            // Tickers along the top, as wide as the space allows (columns up to 200 pt).
            let n = CGFloat(max(activeCryptoSymbols.count, 1))
            let gap = CryptoStrip.gap
            let column = min(200, ((right - left) - gap * (n - 1)) / n).rounded(.down)
            let width = column * n + gap * (n - 1)
            let frame = NSRect(x: ((left + right) / 2 - width / 2).rounded(), y: vf.maxY - WidgetLayout.top - Self.cryptoHeight,
                               width: width, height: Self.cryptoHeight)
            host.rootView = AnyView(CryptoStrip(model: crypto, settings: settings, columnWidth: column)
                .environmentObject(interaction))
            w.setFrame(frame, display: true)
            ceiling = frame.minY - 24
        }
        let gap: CGFloat = 40
        var stack: [(DesktopWindow, StageCanvas, CGSize)] = []
        if settings.isVisible(.cpuStage), let w = cpuWindow, let v = cpuView { stack.append((w, v, CPUStageView.size)) }
        if settings.isVisible(.metal), let w = metalWindow, let v = metalView { stack.append((w, v, MetalStageView.size)) }
        let widest = stack.map(\.2.width).max() ?? 1
        let tallest = stack.reduce(0) { $0 + $1.2.height } + gap * CGFloat(max(stack.count - 1, 0))
        // Keep clear of Exile Dock along the bottom.
        let floor = settings.isVisible(.dock) ? max(vf.minY, screen.frame.minY + DockView.height + 6) : vf.minY
        let room = ceiling - floor - 10
        let scale = min(1, (right - left) / widest, room / max(tallest, 1))
        let midX = (left + right) / 2
        // Centered on the screen when there is room, otherwise just under the tickers.
        var top = min(((ceiling + floor) / 2 + tallest * scale / 2).rounded(), ceiling)
        for (w, v, size) in stack {
            let s = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            v.setScale(scale)
            w.setFrame(NSRect(x: (midX - s.width / 2).rounded(), y: top - s.height,
                              width: s.width, height: s.height), display: true)
            top -= s.height + gap * scale
        }
    }

    /// Sample only what someone can see.
    private func updateSamplingFlags() {
        monitor.sampleMetal = metalVisible
        monitor.sampleCPU = cpuVisible
        monitor.sampleFlows = netVisible
        // Alerts need the process list too (runaway processes); hidden, it is sampled every 10 s.
        monitor.sampleProcesses = settings.isVisible(.processes) || cpuVisible || settings.isVisible(.alerts)
    }

    /// NSWindow.occlusionState is always .visible for desktop-level windows, so coverage is
    /// computed from the window list: hidden = one ordinary, opaque, on-screen window
    /// fully contains the area where the content is drawn.
    private func updateCoverage() {
        guard let host = window.contentView, let primary = NSScreen.screens.first else { return }

        // Ordinary, opaque, on-screen windows of other apps.
        var blockers: [CGRect] = []
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] {
            let me = ProcessInfo.processInfo.processIdentifier
            for info in list {
                guard (info[kCGWindowLayer as String] as? Int) == 0,
                      (info[kCGWindowOwnerPID as String] as? Int32) != me,
                      (info[kCGWindowAlpha as String] as? Double ?? 0) > 0.95,
                      let b = info[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: b) else { continue }
                blockers.append(rect)
            }
        }
        // Cocoa (bottom-left origin) → Quartz window coordinates (top-left origin).
        func quartz(_ f: CGRect, height: CGFloat? = nil) -> CGRect {
            CGRect(x: f.minX, y: primary.frame.maxY - f.maxY, width: f.width, height: height ?? f.height)
        }
        // EXILE_FORCE_VISIBLE=1: draw even when covered (screenshots / diagnostics).
        if ProcessInfo.processInfo.environment["EXILE_FORCE_VISIBLE"] != nil { blockers = [] }
        func covered(_ r: CGRect) -> Bool { Self.isCovered(r, by: blockers) }
        dock.updateOverlap(blockers)

        // fittingSize runs a SwiftUI layout pass: measure only every ~10 s.
        coverageTicks += 1
        if contentHeight == 0 || coverageTicks % 20 == 0 { contentHeight = host.fittingSize.height }
        let widgetTarget = quartz(window.frame, height: min(window.frame.height, contentHeight))
        monitor.isVisible = !covered(widgetTarget)
        interaction.setPolling(monitor.isVisible || cryptoVisible)

        let b = CGFloat(settings.brightness)
        if let w = cpuWindow, settings.isVisible(.cpuStage) {
            let visible = !covered(quartz(w.frame))
            if visible != cpuVisible {
                cpuVisible = visible
                cpuView?.setActive(visible)
                updateSamplingFlags()
                if visible {
                    let st = monitor.latest
                    cpuView?.update(soc: monitor.sampleCPUNow(), processes: st.processes, load: st.load,
                                    thermal: st.thermal, brightness: b)
                }
            }
        }
        if let w = cryptoWindow, settings.isVisible(.crypto), w.isVisible {
            let visible = !covered(quartz(w.frame))
            if visible != cryptoVisible {
                cryptoVisible = visible
                crypto.isVisible = visible
            }
        }
        if let w = netWindow, settings.isVisible(.netFlows) {
            let visible = !covered(quartz(w.frame))
            if visible != netVisible {
                netVisible = visible
                netView?.setActive(visible)
                updateSamplingFlags()
            }
        }
        if let w = metalWindow, settings.isVisible(.metal) {
            let visible = !covered(quartz(w.frame))
            if visible != metalVisible {
                metalVisible = visible
                metalView?.setActive(visible)
                updateSamplingFlags()       // no GPU polling while nobody can see it
                if visible { metalView?.update(monitor.sampleMetalNow(), gpuTemp: monitor.latest.thermal?.gpu, brightness: b) }
            }
        }
        if debug {
            FileHandle.standardError.write(Data("widget \(monitor.isVisible) cpu \(cpuVisible) metal \(metalVisible)\n".utf8))
        }
    }

    /// True when the union of `blockers` covers `target`. Apps like Chrome are built from several
    /// stacked windows, so no single one contains the target. Slivers under 3 pt are ignored.
    static func isCovered(_ target: CGRect, by blockers: [CGRect]) -> Bool {
        var open: [CGRect] = [target]
        for b in blockers {
            var next: [CGRect] = []
            for r in open {
                let i = r.intersection(b)
                if i.isNull || i.isEmpty { next.append(r); continue }
                // Up to four pieces of r outside b.
                let pieces = [
                    CGRect(x: r.minX, y: r.minY, width: r.width, height: i.minY - r.minY),         // above
                    CGRect(x: r.minX, y: i.maxY, width: r.width, height: r.maxY - i.maxY),         // below
                    CGRect(x: r.minX, y: i.minY, width: i.minX - r.minX, height: i.height),        // left
                    CGRect(x: i.maxX, y: i.minY, width: r.maxX - i.maxX, height: i.height),        // right
                ]
                next += pieces.filter { $0.width >= 3 && $0.height >= 3 }
            }
            open = next
            if open.isEmpty { return true }
        }
        return open.isEmpty
    }

    // MARK: Menu bar

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "ExileWidget"
        statusMenu = NSMenu()
        statusMenu.delegate = self
        // Left click: Exile's control panel. Right click (or ⌃ click): the menu.
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateStatusTitle(monitor.latest)
    }

    /// Mullvad's state for the menu bar, read in the background at most every few seconds.
    private var lastVPNPoll: TimeInterval = 0
    private func pollVPN() {
        guard settings.isVisible(.mbVPN), Mullvad.installed, !vpnBusy else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastVPNPoll >= 4.5 else { return }
        lastVPNPoll = now
        vpnBusy = true
        DispatchQueue.global(qos: .utility).async {
            let s = Mullvad.status()
            DispatchQueue.main.async { self.vpnStatus = s; self.vpnBusy = false }
        }
    }

    /// The menu bar item: live values in the widget's typography (small spaced labels, thin
    /// figures), or the pulse icon when every value is switched off.
    private func updateStatusTitle(_ s: MonitorState) {
        guard let button = statusItem?.button else { return }
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ink = dark ? NSColor.white : NSColor.black
        let on = { (i: Settings.Item) in self.settings.isVisible(i) }
        let out = NSMutableAttributedString()
        let figure = "\u{2007}"
        func pad(_ v: String, _ width: Int) -> String { String(repeating: figure, count: max(0, width - v.count)) + v }
        func add(_ label: String, _ value: String, alert: Bool = false) {
            // Compact on purpose: next to the notch macOS hides any item that does not fit.
            if out.length > 0 { out.append(NSAttributedString(string: "  ", attributes: [.kern: 2])) }
            if !label.isEmpty {
                out.append(NSAttributedString(string: label + " ", attributes: [
                    .font: NSFont.systemFont(ofSize: 8, weight: .semibold), .kern: 1.0,
                    .foregroundColor: ink.withAlphaComponent(0.5), .baselineOffset: 1.5]))
            }
            out.append(NSAttributedString(string: value, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .light),
                .foregroundColor: alert ? NSColor(red: 0.88, green: 0.36, blue: 0.33, alpha: 1) : ink.withAlphaComponent(0.88)]))
        }
        if on(.mbCPU), let c = s.cpu { add("CPU", pad("\(Int((c.total * 100).rounded()))%", 4), alert: c.total > 0.9) }
        if on(.mbGPU), let g = s.gpu { add("GPU", pad("\(Int((g * 100).rounded()))%", 4)) }
        if on(.mbMemory), let m = s.memory {
            add("MEM", String(format: "%.1f", Double(m.used) / 1_073_741_824), alert: m.pressure == .critical)
        }
        if on(.mbNetwork), let n = s.network {
            add("", "↓" + pad(NetStageView.short(n.inPerSec), 4) + " ↑" + pad(NetStageView.short(n.outPerSec), 4))
        }
        if on(.mbTemp), let t = s.thermal?.cpu { add("", "\(Int(t.rounded()))°", alert: t >= 95) }
        if on(.mbVPN), Mullvad.installed, let v = vpnStatus {
            add("VPN", v.secure ? (Mullvad.code(v) ?? "✓") : v.state == "connecting" ? "…" : "✕", alert: !v.secure && v.state != "connecting")
        }
        if on(.mbCrypto), let sym = activeCryptoSymbols.first, let q = crypto.latest(sym) {
            add(CryptoModel.split(sym).0, q.price >= 1000 ? CryptoModel.price(q.price).components(separatedBy: ".")[0]
                                                           : CryptoModel.price(q.price))
        }
        if out.length == 0 {
            button.attributedTitle = NSAttributedString()
            button.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Exile Widget")
        } else {
            button.image = nil
            button.attributedTitle = out
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let history = NSMenuItem(title: "Istorija…", action: #selector(showHistory), keyEquivalent: "h")
        history.target = self
        menu.addItem(history)
        let prefs = NSMenuItem(title: "Podešavanja…", action: #selector(showPrefs), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)
        menu.addItem(.separator())

        let title = NSMenuItem(title: "Prikaz", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        for section in Settings.Section.allCases {
            let item = NSMenuItem(title: section.title, action: #selector(toggleSection(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = section.rawValue
            item.state = settings.isVisible(section) ? .on : .off
            item.indentationLevel = 1
            menu.addItem(item)
        }

        menu.addItem(.separator())
        let brightness = NSMenuItem(title: "Jačina", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for level in [1.0, 0.8, 0.6, 0.4] {
            let item = NSMenuItem(title: "\(Int(level * 100))%", action: #selector(setBrightness(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = level
            item.state = abs(settings.brightness - level) < 0.01 ? .on : .off
            sub.addItem(item)
        }
        brightness.submenu = sub
        menu.addItem(brightness)

        let refresh = NSMenuItem(title: "Osvežavanje", action: nil, keyEquivalent: "")
        let refreshMenu = NSMenu()
        for seconds in [1.0, 2.0, 5.0] {
            let item = NSMenuItem(title: "\(Int(seconds)) s", action: #selector(setInterval(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = seconds
            item.state = settings.interval == seconds ? .on : .off
            refreshMenu.addItem(item)
        }
        refresh.submenu = refreshMenu
        menu.addItem(refresh)

        let test = NSMenuItem(title: "Pošalji probno upozorenje", action: #selector(sendTestAlert), keyEquivalent: "")
        test.target = self
        test.isEnabled = settings.isVisible(.alerts)
        menu.addItem(test)

        let login = NSMenuItem(title: "Pokreni pri prijavi", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Zatvori Exile Widget", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc private func toggleSection(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let s = Settings.Section(rawValue: raw) else { return }
        settings.toggle(s)          // settingsChanged() applies it
    }

    @objc private func sendTestAlert() { alerts.sendTest() }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true {
            controls.close()
            statusItem.menu = statusMenu
            statusItem.button?.performClick(nil)      // opens the menu
            statusItem.menu = nil
            return
        }
        controls.toggle(below: sender, monitor: monitor, actions: [
            ("ISTORIJA", { [weak self] in self?.historyWindow.show() }),
            ("PODEŠAVANJA", { [weak self] in self?.prefsWindow.show() }),
            ("MENI", { [weak self] in
                guard let self else { return }
                self.statusItem.menu = self.statusMenu
                self.statusItem.button?.performClick(nil)
                self.statusItem.menu = nil
            }),
        ])
    }

    @objc private func showHistory() { historyWindow.show() }

    @objc private func showPrefs() { prefsWindow.show() }

    @objc private func setInterval(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? Double else { return }
        settings.interval = v
    }

    @objc private func setBrightness(_ sender: NSMenuItem) {
        if let v = sender.representedObject as? Double { settings.brightness = v }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Pokretanje pri prijavi nije uspelo"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

@main
struct ExileWidgetMain {
    static func main() {
        // `ExileWidget --login on|off|status`: manage the Login Item without starting the UI.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--login") {
            let action = i + 1 < args.count ? args[i + 1] : "status"
            let service = SMAppService.mainApp
            do {
                switch action {
                case "on": try service.register()
                case "off": try service.unregister()
                default: break
                }
            } catch {
                FileHandle.standardError.write(Data("login \(action) failed: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
            let names: [SMAppService.Status: String] = [
                .enabled: "enabled", .notRegistered: "notRegistered",
                .requiresApproval: "requiresApproval", .notFound: "notFound",
            ]
            print("login item: \(names[service.status] ?? "unknown")")
            exit(0)
        }

        // `ExileWidget --metal-dump`: print two seconds of GPU data and exit (diagnostics).
        if args.contains("--metal-dump") {
            let sampler = MetalSampler()
            _ = sampler.sample()
            Thread.sleep(forTimeInterval: 2)
            let m = sampler.sample()
            print("\(m.model) · \(m.cores) cores")
            print(String(format: "device %.0f%%  renderer %.0f%%  tiler %.0f%%", m.device * 100, m.renderer * 100, m.tiler * 100))
            print("memory in use \(m.memoryInUse / 1_048_576) MB, allocated \(m.memoryAllocated / 1_048_576) MB")
            print("frequency", m.frequencyMHz.map { String(format: "%.0f MHz", $0) } ?? "–",
                  "max", m.maxFrequencyMHz.map { String(format: "%.0f", $0) } ?? "–")
            print("residency", m.stateResidency.map { String(format: "%.2f", $0) }.joined(separator: " "))
            print(String(format: "power W  gpu %.3f  cpu %.3f  ane %.3f  dram %.3f",
                         m.gpuWatts ?? -1, m.cpuWatts ?? -1, m.aneWatts ?? -1, m.dramWatts ?? -1))
            for c in m.clients.prefix(8) { print(String(format: "  %5.1f%%  %@", c.share * 100, c.name)) }
            exit(0)
        }

        // `ExileWidget --notify-status`: whether macOS lets us post notifications.
        if args.contains("--notify-status") {
            let done = DispatchSemaphore(value: 0)
            if args.contains("--request") {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
                    print("request granted:", granted, "error:", error.map { "\($0)" } ?? "none")
                    done.signal()
                }
                done.wait()
            }
            UNUserNotificationCenter.current().getNotificationSettings { s in
                let names: [UNAuthorizationStatus: String] = [.notDetermined: "notDetermined", .denied: "denied",
                    .authorized: "authorized", .provisional: "provisional"]
                print("notifications:", names[s.authorizationStatus] ?? "\(s.authorizationStatus.rawValue)",
                      "alert style:", s.alertStyle.rawValue)
                done.signal()
            }
            done.wait()
            exit(0)
        }

        // `ExileWidget --net-dump`: which apps used the network over 2 s.
        if args.contains("--net-dump") {
            let n = NetProcessSampler()
            _ = n.sample(top: 10)
            Thread.sleep(forTimeInterval: 2)
            for e in n.sample(top: 10) { print(String(format: "%-28@ ↓ %@  ↑ %@", e.name as NSString, Fmt.rate(e.inPerSec), Fmt.rate(e.outPerSec))) }
            exit(0)
        }

        // `ExileWidget --dock-restore`: put Apple's Dock back as it was (used by the uninstaller).
        if args.contains("--dock-restore") {
            MainActor.assumeIsolated { SystemDock.restore() }
            exit(0)
        }

        // `ExileWidget --flow-dump`: connections and listening ports over 2 s.
        if args.contains("--flow-dump") {
            let s = NetFlowSampler()
            _ = s.sample()
            Thread.sleep(forTimeInterval: 2)
            guard let f = s.sample() else { print("nettop failed"); exit(1) }
            for c in f.connections { if let r = c.remoteAddr { _ = s.dns.name(r) } }
            Thread.sleep(forTimeInterval: 1.5)     // let reverse DNS answer
            print("sockets \(f.sockets)  established \(f.established)  vpn \(f.vpn ?? "-")  ifaces \(f.interfaces)")
            for c in f.connections.prefix(25) {
                let host = c.remoteAddr.map { s.dns.name($0) ?? $0 } ?? "*"
                print(String(format: "%-26@ %@ %@ %@:%@  %@  ↓ %@  ↑ %@", c.app as NSString, c.proto, c.iface, host,
                             Services.label(c.servicePort, proto: c.proto), c.state, Fmt.rate(c.inRate), Fmt.rate(c.outRate)))
            }
            print("listening:")
            for l in f.listening { print("  \(l.proto) \(l.port) \(Services.name(l.port, proto: l.proto))  \(l.app) (\(l.pid))  \(l.exposed ? "SVE MREŽE" : "lokalno")") }
            exit(0)
        }

        // `ExileWidget --thermal-dump`: temperatures and fans from the SMC.
        if args.contains("--thermal-dump") {
            let t = ThermalSampler()
            Thread.sleep(forTimeInterval: 2)       // discovery runs in the background
            let s = t.sample()
            func f(_ v: Double?) -> String { v.map { String(format: "%.1f°", $0) } ?? "–" }
            print("CPU P \(f(s.cpuP))  E \(f(s.cpuE))  GPU \(f(s.gpu))  hottest \(f(s.hottest))  battery \(f(s.battery))  SSD \(f(s.ssd))")
            print("fans", s.fans.map { String(format: "%.0f/%.0f rpm", $0.rpm, $0.maxRPM) }, "state", s.state.rawValue)
            exit(0)
        }

        // `ExileWidget --cpu-dump`: per-core CPU activity, frequency and power over 2 s.
        if args.contains("--cpu-dump") {
            let sampler = CPUSocSampler()
            _ = sampler.sample()
            Thread.sleep(forTimeInterval: 2)
            guard let c = sampler.sample() else { print("IOReport unavailable"); exit(1) }
            for core in c.cores {
                print(String(format: "%@%d  active %5.1f%%  %@  %@", String(core.cluster), core.index, core.active * 100,
                             core.mhz.map { String(format: "%4.0f MHz", $0) } ?? "   – MHz",
                             core.watts.map { String(format: "%.3f W", $0) } ?? "–"))
            }
            for cl in c.clusters {
                print(String(format: "%@-cluster  active %.1f%%  %@  %@  max %.0f", String(cl.cluster), cl.active * 100,
                             cl.mhz.map { String(format: "%.0f MHz", $0) } ?? "–",
                             cl.watts.map { String(format: "%.3f W", $0) } ?? "–", cl.maxMHz ?? 0))
            }
            print("CPU", c.cpuWatts.map { String(format: "%.3f W", $0) } ?? "–")
            exit(0)
        }

        // One instance only.
        let me = ProcessInfo.processInfo.processIdentifier
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != me }) {
            exit(0)
        }

        let app = NSApplication.shared
        let delegate = MainActor.assumeIsolated { AppDelegate() }
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
