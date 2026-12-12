import AppKit
import ServiceManagement
import SwiftUI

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
    private var window: DesktopWindow!
    private var stageWindow: DesktopWindow?
    private var stage: MetalStageView?
    private var stageVisible = false
    private var statusItem: NSStatusItem!
    private var contentHeight: CGFloat = 0
    private var coverageTicks = 0
    private let debug = ProcessInfo.processInfo.environment["EXILE_DEBUG"] != nil

    func applicationDidFinishLaunching(_ notification: Notification) {
        window = DesktopWindow()
        let host = NSHostingView(rootView: WidgetRoot(monitor: monitor, settings: settings))
        host.wantsLayer = true
        host.layer?.backgroundColor = .clear
        window.contentView = host
        place()
        window.orderFrontRegardless()

        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        setUpStatusItem()
        monitor.sampleProcesses = settings.isVisible(.processes)
        monitor.onRefresh = { [weak self] state in
            guard let self, self.stageVisible, let stage = self.stage else { return }
            stage.update(state.metal, brightness: CGFloat(self.settings.brightness))
        }
        applyStageSetting()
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
        placeStage()
    }

    // MARK: Metal stage (center of the desktop)

    private func applyStageSetting() {
        let on = settings.isVisible(.metal)
        if !on { monitor.sampleMetal = false }
        if on {
            if stageWindow == nil {
                let w = DesktopWindow()
                let view = MetalStageView(frame: CGRect(origin: .zero, size: MetalStageView.size),
                                          cores: monitor.metalSampler.cores,
                                          states: monitor.metalSampler.stateCount)
                w.contentView = view
                stageWindow = w
                stage = view
            }
            placeStage()
            stageWindow?.orderFrontRegardless()
        } else {
            stageWindow?.orderOut(nil)
            stageVisible = false
        }
    }

    private func placeStage() {
        guard let w = stageWindow, let screen = NSScreen.screens.first else { return }
        let vf = screen.visibleFrame, size = MetalStageView.size
        w.setFrame(NSRect(x: (vf.midX - size.width / 2).rounded(), y: (vf.midY - size.height / 2).rounded(),
                          width: size.width, height: size.height), display: true)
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

        // fittingSize runs a SwiftUI layout pass: measure only every ~10 s.
        coverageTicks += 1
        if contentHeight == 0 || coverageTicks % 20 == 0 { contentHeight = host.fittingSize.height }
        let widgetTarget = quartz(window.frame, height: min(window.frame.height, contentHeight))
        monitor.isVisible = !covered(widgetTarget)

        if let w = stageWindow, settings.isVisible(.metal) {
            let visible = !covered(quartz(w.frame))
            if visible != stageVisible {
                stageVisible = visible
                stage?.setActive(visible)
                monitor.sampleMetal = visible     // no GPU polling while nobody can see it
                if visible { stage?.update(monitor.sampleMetalNow(), brightness: CGFloat(settings.brightness)) }
            }
        }
        if debug {
            FileHandle.standardError.write(Data("widget visible \(monitor.isVisible) stage visible \(stageVisible)\n".utf8))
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
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Exile Widget")
        }
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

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
        settings.toggle(s)
        contentHeight = 0
        if s == .metal { applyStageSetting() }
        monitor.sampleProcesses = settings.isVisible(.processes)
    }

    @objc private func setInterval(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? Double else { return }
        settings.interval = v
        monitor.setInterval(v)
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
