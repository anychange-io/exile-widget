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
        monitor.start()
    }

    /// Top-left of the primary display (the one with the menu bar), full height so
    /// toggling sections never needs a resize.
    private func place() {
        guard let screen = NSScreen.screens.first else { return }
        let vf = screen.visibleFrame
        window.setFrame(NSRect(x: vf.minX, y: vf.minY, width: WidgetLayout.windowWidth, height: vf.height),
                        display: true)
    }

    @objc private func screensChanged() { place() }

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
