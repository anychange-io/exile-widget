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

    @objc private func screensChanged() { place() }

    /// NSWindow.occlusionState is always .visible for desktop-level windows, so coverage is
    /// computed from the window list: hidden = one ordinary, opaque, on-screen window
    /// fully contains the area where the content is drawn.
    private func updateCoverage() {
        guard let host = window.contentView, let primary = NSScreen.screens.first else { return }
        let frame = window.frame
        // fittingSize runs a SwiftUI layout pass: measure only every ~10 s.
        coverageTicks += 1
        if contentHeight == 0 || coverageTicks % 20 == 0 { contentHeight = host.fittingSize.height }
        let contentHeight = min(frame.height, self.contentHeight)
        // Cocoa (bottom-left origin) → Quartz window coordinates (top-left origin).
        let target = CGRect(x: frame.minX, y: primary.frame.maxY - frame.maxY,
                            width: frame.width, height: contentHeight)

        var covered = false
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] {
            let me = ProcessInfo.processInfo.processIdentifier
            for info in list {
                guard (info[kCGWindowLayer as String] as? Int) == 0,
                      (info[kCGWindowOwnerPID as String] as? Int32) != me,
                      (info[kCGWindowAlpha as String] as? Double ?? 0) > 0.95,
                      let b = info[kCGWindowBounds as String] as? NSDictionary,
                      let rect = CGRect(dictionaryRepresentation: b) else { continue }
                if rect.contains(target) { covered = true; break }
            }
        }
        monitor.isVisible = !covered
        if debug { FileHandle.standardError.write(Data("target \(target) covered \(covered)\n".utf8)) }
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
