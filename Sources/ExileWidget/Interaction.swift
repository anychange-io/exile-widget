import AppKit
import SwiftUI

/// Hold ⌥ (Option) and the widget becomes clickable; let go and it is part of the wallpaper again.
///
/// The modifier state is polled (NSEvent.modifierFlags) rather than observed with a global event
/// monitor, which would need Accessibility / Input Monitoring permission.
@MainActor
final class Interaction: ObservableObject {
    @Published private(set) var active = false

    var onChange: ((Bool) -> Void)?
    var openHistory: (() -> Void)?
    var showLargestFolders: (() -> Void)?

    private var timer: Timer?

    /// Poll only while something clickable can be seen.
    func setPolling(_ on: Bool) {
        if on, timer == nil {
            let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.poll() }
            }
            t.tolerance = 0.03
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !on {
            timer?.invalidate()
            timer = nil
            set(false)
        }
    }

    /// EXILE_FORCE_OPTION=1 acts as if ⌥ were held (screenshots / diagnostics).
    private let forced = ProcessInfo.processInfo.environment["EXILE_FORCE_OPTION"] != nil

    private func poll() {
        let flags = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        set(forced || flags == .option)
    }

    private func set(_ v: Bool) {
        guard v != active else { return }
        active = v
        onChange?(v)
    }

    // MARK: Menus

    func processMenu(_ p: ProcEntry) {
        let menu = NSMenu()
        menu.addItem(header("\(p.name) · PID \(p.pid)"))
        add(menu, "Prikaži u Finderu") { Self.reveal(pid: p.pid) }
        add(menu, "Kopiraj putanju") { Self.copy(Self.path(pid: p.pid) ?? p.name) }
        add(menu, "Kopiraj PID") { Self.copy("\(p.pid)") }
        add(menu, "Otvori Activity Monitor") { Self.openActivityMonitor() }
        menu.addItem(.separator())
        add(menu, "Završi proces…") { Self.signal(p, SIGTERM, verb: "Završi") }
        add(menu, "Ubij odmah (SIGKILL)…") { Self.signal(p, SIGKILL, verb: "Ubij") }
        pop(menu)
    }

    func appMenu(_ name: String) {
        let menu = NSMenu()
        menu.addItem(header(name))
        // The widget groups helpers under the app's display name, which can differ from
        // localizedName ("Visual Studio Code" vs "Code"), so match the bundle file name too.
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.localizedName == name || $0.bundleURL?.deletingPathExtension().lastPathComponent == name
        }
        if let app = running.first {
            add(menu, "Prikaži aplikaciju") { app.activate() }
            add(menu, "Prikaži u Finderu") {
                if let url = app.bundleURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            menu.addItem(.separator())
            add(menu, "Zatvori aplikaciju") { running.forEach { $0.terminate() } }
        }
        add(menu, "Otvori Activity Monitor") { Self.openActivityMonitor() }
        pop(menu)
    }

    func diskMenu() {
        let menu = NSMenu()
        menu.addItem(header("Disk"))
        add(menu, "Najveći folderi u ~…") { [weak self] in self?.showLargestFolders?() }
        add(menu, "Podešavanja skladišta") {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!)
        }
        pop(menu)
    }

    func headerMenu() {
        let menu = NSMenu()
        add(menu, "Istorija…") { [weak self] in self?.openHistory?() }
        add(menu, "Otvori Activity Monitor") { Self.openActivityMonitor() }
        pop(menu)
    }

    // MARK: Helpers

    private final class Action: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func fire() { run() }
    }

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func add(_ menu: NSMenu, _ title: String, _ run: @escaping () -> Void) {
        let action = Action(run)
        let item = NSMenuItem(title: title, action: #selector(Action.fire), keyEquivalent: "")
        item.target = action
        item.representedObject = action        // keeps the target alive
        menu.addItem(item)
    }

    private func pop(_ menu: NSMenu) {
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    static func path(pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    private static func reveal(pid: Int32) {
        guard let p = path(pid: pid) else { return }
        // Prefer the enclosing .app bundle when there is one.
        var url = URL(fileURLWithPath: p)
        if let range = p.range(of: ".app/") { url = URL(fileURLWithPath: String(p[..<range.lowerBound]) + ".app") }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    private static func openActivityMonitor() {
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"),
                                           configuration: NSWorkspace.OpenConfiguration())
    }

    private static func signal(_ p: ProcEntry, _ sig: Int32, verb: String) {
        NSApp.activate(ignoringOtherApps: true)
        let confirm = NSAlert()
        confirm.messageText = "\(verb) \(p.name) (PID \(p.pid))?"
        confirm.informativeText = sig == SIGKILL
            ? "Proces se gasi odmah, bez čuvanja podataka."
            : "Procesu se šalje zahtev da se uredno ugasi (SIGTERM)."
        confirm.addButton(withTitle: verb)
        confirm.addButton(withTitle: "Otkaži")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        if kill(p.pid, sig) != 0 {
            let err = errno
            let alert = NSAlert()
            alert.messageText = "Nije uspelo: \(String(cString: strerror(err)))"
            alert.informativeText = err == EPERM
                ? "Proces pripada sistemu (\(p.owner ?? "drugi korisnik")). Može samo administrator: sudo kill \(sig == SIGKILL ? "-9 " : "")\(p.pid)"
                : "PID \(p.pid)"
            alert.runModal()
        }
    }
}

/// Adds a click action that exists only while ⌥ is held, with a faint highlight under the pointer.
struct OptionClick: ViewModifier {
    @EnvironmentObject var interaction: Interaction
    let action: () -> Void
    @State private var hover = false

    func body(content: Content) -> some View {
        if interaction.active {
            content
                .contentShape(Rectangle())
                .background(Color.white.opacity(hover ? 0.07 : 0))
                .onHover { hover = $0 }
                .onTapGesture { action() }
        } else {
            content
        }
    }
}

extension View {
    func optionClick(_ action: @escaping () -> Void) -> some View {
        modifier(OptionClick(action: action))
    }
}

/// NSHostingView that takes the first click (the widget window is never key).
final class ClickThroughHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
