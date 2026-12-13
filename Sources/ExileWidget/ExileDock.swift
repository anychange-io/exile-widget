import AppKit

// MARK: - Items

struct DockItem: Equatable {
    enum Kind: Equatable { case app, finder, trash, folder }
    let kind: Kind
    let url: URL
    let name: String
    var running = false
    var active = false
    var pinned = false
    var bundleID: String? { kind == .app || kind == .finder ? Bundle(url: url)?.bundleIdentifier : nil }
}

/// A thin white glyph for each app: SF Symbols for the ones we know, initials for the rest.
enum DockGlyphs {
    private static let byBundle: [String: String] = [
        "com.apple.finder": "macwindow",
        "com.apple.apps.launcher": "square.grid.3x3",
        "com.apple.launchpad.launcher": "square.grid.3x3",
        "com.apple.Notes": "note",
        "com.apple.AppStore": "bag",
        "com.apple.systempreferences": "gearshape",
        "com.apple.ScreenContinuity": "iphone",
        "com.apple.Safari": "safari",
        "com.apple.mail": "envelope",
        "com.apple.MobileSMS": "message",
        "com.apple.Music": "music.note",
        "com.apple.Photos": "photo",
        "com.apple.iCal": "calendar",
        "com.apple.Terminal": "terminal",
        "com.apple.ActivityMonitor": "waveform.path.ecg",
        "com.apple.Preview": "eye",
        "com.apple.calculator": "plus.forwardslash.minus",
        "com.apple.Maps": "map",
        "com.apple.FaceTime": "video",
        "com.apple.reminders": "checklist",
        "com.apple.AddressBook": "person.crop.circle",
        "com.apple.weather": "cloud.sun",
        "com.apple.clock": "clock",
        "com.apple.podcasts": "mic",
        "com.apple.TV": "tv",
        "com.apple.iBooksX": "book",
        "com.apple.Home": "house",
        "com.apple.freeform": "scribble",
        "com.apple.Passwords": "key",
        "com.apple.shortcuts": "square.on.square",
        "com.apple.dt.Xcode": "hammer",
        "com.apple.iphonesimulator": "iphone.gen3",
        "com.apple.configurator.ui": "gearshape.2",
        "com.google.Chrome": "globe",
        "com.microsoft.VSCode": "chevron.left.forwardslash.chevron.right",
        "com.anthropic.claudefordesktop": "sparkle",
        "com.openai.chat": "bubble.left.and.bubble.right",
        "com.openai.codex": "curlybraces",
        "com.todesktop.230313mzl4w4u92": "cursorarrow",
        "net.mullvad.vpn": "lock.shield",
        "com.electron.ollama": "brain",
        "org.videolan.vlc": "play",
        "org.m0k.transmission": "arrow.down.to.line",
        "org.wireshark.Wireshark": "waveform",
        "org.torproject.torbrowser": "network",
        "com.electron.exodus": "bitcoinsign.circle",
        "Electrum": "bitcoinsign.circle",
        "ch.threema.threema-desktop": "lock.rectangle.stack",
        "com.loki-project.messenger-desktop": "message",
        "com.google.android.studio": "hammer",
        "com.cocoatech.TheUnarchiver": "archivebox",
        "cx.c3.theunarchiver": "archivebox",
        "com.DigiDNA.iMazing3Mac": "iphone",
        "com.adobe.Photoshop": "paintbrush",
        "com.tinyspeck.slackmacgap": "number",
        "ru.keepcoder.Telegram": "paperplane",
        "net.whatsapp.WhatsApp": "phone.bubble",
        "com.spotify.client": "music.note",
        "com.hnc.Discord": "gamecontroller",
        "us.zoom.xos": "video",
        "com.figma.Desktop": "pencil.and.outline",
        "com.docker.docker": "shippingbox",
        "notion.id": "doc.text",
        "md.obsidian": "diamond",
        "com.googlecode.iterm2": "terminal",
        "dev.warp.Warp-Stable": "terminal",
        "org.mozilla.firefox": "flame",
    ]
    /// Name fragments, for apps whose bundle id varies (betas, wrappers).
    private static let byName: [(String, String)] = [
        ("youtube music", "music.note"), ("kicad", "cpu"), ("ltspice", "waveform.path"),
        ("electrum", "bitcoinsign.circle"), ("photoshop", "paintbrush"), ("ads editor", "megaphone"),
        ("developer", "hammer"), ("chatgpt", "bubble.left.and.bubble.right"), ("terminal", "terminal"),
    ]

    static func symbol(for item: DockItem) -> String? {
        switch item.kind {
        case .finder: return "macwindow"
        case .trash: return "trash"
        case .folder: return item.url.lastPathComponent == "Downloads" ? "arrow.down.to.line" : "folder"
        case .app:
            if let id = item.bundleID, let s = byBundle[id] { return s }
            let n = item.name.lowercased()
            return byName.first { n.contains($0.0) }?.1
        }
    }

    static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { $0 == " " || $0 == "-" }).filter { $0.first?.isLetter == true }
        if words.count >= 2 { return String(words[0].prefix(1) + words[1].prefix(1)).uppercased() }
        return String(name.prefix(2)).capitalized
    }
}

// MARK: - The system Dock

/// Hides Apple's Dock (autohide with a very long delay) and puts it back exactly as it was.
enum SystemDock {
    private static let saved = "savedSystemDock"

    static func hide() {
        let d = UserDefaults.standard
        if d.dictionary(forKey: saved) == nil {
            var s: [String: Any] = [:]
            for k in ["autohide", "autohide-delay"] {
                if let v = CFPreferencesCopyAppValue(k as CFString, "com.apple.dock" as CFString) { s[k] = v }
            }
            s["_saved"] = true
            d.set(s, forKey: saved)
        }
        if (dockValue("autohide") as? Bool) == true, (dockValue("autohide-delay") as? Double ?? 0) >= 999 { return }
        run(["write", "com.apple.dock", "autohide", "-bool", "true"])
        run(["write", "com.apple.dock", "autohide-delay", "-float", "1000"])
        restartDock()
    }

    static func restore() {
        let d = UserDefaults.standard
        guard let s = d.dictionary(forKey: saved) else { return }
        if let v = s["autohide"] as? Bool { run(["write", "com.apple.dock", "autohide", "-bool", v ? "true" : "false"]) }
        else { run(["delete", "com.apple.dock", "autohide"]) }
        if let v = s["autohide-delay"] as? Double { run(["write", "com.apple.dock", "autohide-delay", "-float", "\(v)"]) }
        else { run(["delete", "com.apple.dock", "autohide-delay"]) }
        d.removeObject(forKey: saved)
        restartDock()
    }

    static var pinnedApps: [URL] {
        guard let apps = CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString) as? [[String: Any]]
        else { return [] }
        return apps.compactMap { entry in
            guard let tile = entry["tile-data"] as? [String: Any],
                  let file = tile["file-data"] as? [String: Any],
                  let s = file["_CFURLString"] as? String else { return nil }
            return URL(string: s)
        }
    }

    private static func dockValue(_ k: String) -> Any? {
        CFPreferencesAppSynchronize("com.apple.dock" as CFString)
        return CFPreferencesCopyAppValue(k as CFString, "com.apple.dock" as CFString)
    }

    private static func run(_ args: [String], tool: String = "/usr/bin/defaults") {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardError = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    private static func restartDock() { run(["Dock"], tool: "/usr/bin/killall") }
}

// MARK: - View

final class DockView: NSView {
    static let slot: CGFloat = 46, glyph: CGFloat = 22, labelZone: CGFloat = 26, iconZone: CGFloat = 44, bottom: CGFloat = 10
    static let sidePad: CGFloat = 90

    var items: [DockItem] = [] { didSet { if items != oldValue { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    var brightness: CGFloat = 1 { didSet { needsDisplay = true } }
    var onClick: ((DockItem) -> Void)?
    var onMenu: ((DockItem, NSEvent) -> Void)?
    var onDrop: ((DockItem, [URL]) -> Bool)?
    private var hover: Int? { didSet { if hover != oldValue { needsDisplay = true } } }
    private var dropTarget: Int? { didSet { if dropTarget != oldValue { needsDisplay = true } } }
    private var pressed: Int?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Separators sit between pinned apps, running-only apps and the trash/folders.
    private var layout: [(index: Int, x: CGFloat)] {
        var out: [(Int, CGFloat)] = []
        var x = Self.sidePad
        for (i, item) in items.enumerated() {
            if i > 0 {
                let prev = items[i - 1]
                let group = { (d: DockItem) -> Int in d.kind == .trash || d.kind == .folder ? 2 : (d.pinned || d.kind == .finder ? 0 : 1) }
                if group(prev) != group(item) { x += 14 }
            }
            out.append((i, x))
            x += Self.slot
        }
        return out
    }

    var contentWidth: CGFloat { (layout.last.map { $0.x + Self.slot } ?? Self.sidePad) + Self.sidePad }
    static var height: CGFloat { labelZone + iconZone + bottom }

    private func index(at p: NSPoint) -> Int? {
        guard p.y >= Self.labelZone - 4 else { return nil }
        return layout.first { p.x >= $0.x && p.x < $0.x + Self.slot }?.index
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) { hover = index(at: convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { hover = nil }

    override func mouseDown(with event: NSEvent) {
        pressed = index(at: convert(event.locationInWindow, from: nil))
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        let i = index(at: convert(event.locationInWindow, from: nil))
        defer { pressed = nil; needsDisplay = true }
        if let i, i == pressed, i < items.count {
            if event.modifierFlags.contains(.control) { onMenu?(items[i], event) } else { onClick?(items[i]) }
        }
    }
    override func rightMouseDown(with event: NSEvent) {
        if let i = index(at: convert(event.locationInWindow, from: nil)), i < items.count { onMenu?(items[i], event) }
    }

    // Drag files onto an app (open with it) or onto the trash.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropTarget = index(at: convert(sender.draggingLocation, from: nil))
        guard let t = dropTarget else { return [] }
        return items[t].kind == .trash ? .move : .generic
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropTarget = nil }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { dropTarget = nil }
        guard let t = dropTarget,
              let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty else { return false }
        return onDrop?(items[t], urls) ?? false
    }

    private static var glyphCache: [String: NSImage] = [:]

    /// A white, monochrome version of the symbol, cached.
    static func glyphImage(_ name: String) -> NSImage? {
        if let c = glyphCache[name] { return c }
        // Every layer white gives clean outlines, except for the few symbols whose secondary
        // layer is a solid fill (device screens): there it is made transparent.
        let solidFill: Set<String> = ["iphone", "iphone.gen3", "tv"]
        let palette: [NSColor] = solidFill.contains(name) ? [.white, .clear, .clear] : [.white, .white, .white]
        guard let white = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: glyph, weight: .light)
                .applying(.init(paletteColors: palette))) else { return nil }
        glyphCache[name] = white
        return white
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        // A soft dark pool under the icons, fading out on every side: readable over windows,
        // invisible on a black wallpaper, no edge anywhere.
        ctx.saveGState()
        let center = CGPoint(x: bounds.midX, y: bounds.maxY)
        ctx.translateBy(x: center.x, y: center.y)
        ctx.scaleBy(x: bounds.width / 2, y: bounds.height * 0.95)
        let colors = [CGColor(gray: 0, alpha: 0.82), CGColor(gray: 0, alpha: 0.6), CGColor(gray: 0, alpha: 0)] as CFArray
        let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: colors, locations: [0, 0.55, 1])!
        ctx.drawRadialGradient(g, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
        ctx.restoreGState()

        let positions = layout
        // Separators: a short faint vertical line, no box.
        for (n, entry) in positions.enumerated() where n > 0 && entry.x - positions[n - 1].x > Self.slot + 1 {
            let x = entry.x - 7
            NSColor(white: 1, alpha: 0.12 * brightness).setFill()
            NSRect(x: x, y: Self.labelZone + 10, width: 1, height: Self.iconZone - 20).fill()
        }

        for (i, x) in positions {
            let item = items[i]
            let isHover = hover == i || dropTarget == i
            var alpha: CGFloat = item.active ? 0.95 : item.running ? 0.68 : 0.42
            if isHover { alpha = 1 }
            if pressed == i { alpha = 0.55 }
            alpha *= brightness
            let box = NSRect(x: x, y: Self.labelZone, width: Self.slot, height: Self.iconZone)

            if let name = DockGlyphs.symbol(for: item), let img = Self.glyphImage(name) {
                // Monochrome line drawing (palette/hierarchical modes fill some symbols' backgrounds),
                // tinted by drawing white over its own alpha.
                let s = img.size
                let r = NSRect(x: box.midX - s.width / 2, y: box.midY - s.height / 2, width: s.width, height: s.height)
                img.draw(in: r, from: .zero, operation: .sourceOver, fraction: alpha, respectFlipped: true, hints: nil)
            } else {
                let t = NSAttributedString(string: DockGlyphs.initials(item.name), attributes: [
                    .font: NSFont.systemFont(ofSize: 17, weight: .light),
                    .foregroundColor: NSColor(white: 1, alpha: alpha), .kern: 0.5,
                ])
                let s = t.size()
                t.draw(at: NSPoint(x: box.midX - s.width / 2, y: box.midY - s.height / 2))
            }
            if item.running {
                NSColor(white: 1, alpha: (item.active ? 0.85 : 0.45) * brightness).setFill()
                NSBezierPath(ovalIn: NSRect(x: box.midX - 1.5, y: box.maxY + 2, width: 3, height: 3)).fill()
            }
            if isHover {
                let label = NSAttributedString(string: item.name.uppercased(), attributes: [
                    .font: NSFont.systemFont(ofSize: 9.5, weight: .semibold),
                    .foregroundColor: NSColor(white: 1, alpha: 0.75 * brightness), .kern: 2.0,
                ])
                let s = label.size()
                let lx = min(max(box.midX - s.width / 2, 4), bounds.width - s.width - 4)
                label.draw(at: NSPoint(x: lx, y: Self.labelZone - s.height - 4))
            }
        }
    }
}

// MARK: - Controller

/// Our own Dock along the bottom edge, above windows like Apple's. It steps aside when a window
/// reaches into it and comes back when the pointer touches the bottom of the screen.
@MainActor
final class ExileDock: NSObject {
    private var window: NSPanel?
    private let view = DockView(frame: .zero)
    private var timer: Timer?
    private var shown = false
    private var overlapped = false
    private var lastNearEdge: TimeInterval = 0
    private var pinned: [URL] {
        get { (UserDefaults.standard.stringArray(forKey: "dockPinned") ?? []).map { URL(fileURLWithPath: $0) } }
        set { UserDefaults.standard.set(newValue.map(\.path), forKey: "dockPinned") }
    }
    var autohide = true
    var brightness: CGFloat = 1 { didSet { view.brightness = brightness } }
    private(set) var enabled = false

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        if on {
            if UserDefaults.standard.stringArray(forKey: "dockPinned") == nil {
                pinned = SystemDock.pinnedApps.filter { $0.path != "/System/Library/CoreServices/Finder.app" }
            }
            SystemDock.hide()
            build()
            let ws = NSWorkspace.shared.notificationCenter
            for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                      NSWorkspace.didActivateApplicationNotification] {
                ws.addObserver(self, selector: #selector(appsChanged), name: n, object: nil)
            }
            refreshItems()
            let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            t.tolerance = 0.05
            RunLoop.main.add(t, forMode: .common)
            timer = t
            setShown(true)
        } else {
            NSWorkspace.shared.notificationCenter.removeObserver(self)
            timer?.invalidate(); timer = nil
            window?.orderOut(nil)
            SystemDock.restore()
        }
    }

    private func build() {
        guard window == nil else { return }
        let w = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isFloatingPanel = true       // before the level: it resets the level to .floating
        w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.becomesKeyOnlyIfNeeded = true
        w.hidesOnDeactivate = false
        w.contentView = view
        view.onClick = { [weak self] in self?.open($0) }
        view.onMenu = { [weak self] item, event in self?.menu(for: item, event: event) }
        view.onDrop = { [weak self] in self?.drop($1, on: $0) ?? false }
        window = w
    }

    @objc private func appsChanged() { refreshItems() }

    func refreshItems() {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let front = NSWorkspace.shared.frontmostApplication
        func state(_ url: URL) -> (Bool, Bool) {
            let r = running.filter { $0.bundleURL?.standardizedFileURL == url.standardizedFileURL }
            return (!r.isEmpty, r.contains { $0 == front })
        }
        let finderURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        var items = [DockItem(kind: .finder, url: finderURL, name: "Finder", running: true,
                              active: front?.bundleIdentifier == "com.apple.finder", pinned: true)]
        var seen: Set<String> = [finderURL.path]
        for url in pinned where FileManager.default.fileExists(atPath: url.path) {
            let (r, a) = state(url)
            items.append(DockItem(kind: .app, url: url, name: Self.name(url), running: r, active: a, pinned: true))
            seen.insert(url.standardizedFileURL.path)
        }
        for app in running.sorted(by: { ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast) }) {
            guard let url = app.bundleURL, !seen.contains(url.standardizedFileURL.path) else { continue }
            seen.insert(url.standardizedFileURL.path)
            items.append(DockItem(kind: .app, url: url, name: app.localizedName ?? Self.name(url),
                                  running: true, active: app == front))
        }
        let downloads = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        items.append(DockItem(kind: .folder, url: downloads, name: "Preuzimanja"))
        items.append(DockItem(kind: .trash, url: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash"),
                              name: "Smeće"))
        view.items = items
        place()
    }

    private static func name(_ url: URL) -> String {
        FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }

    func place() {
        guard let w = window, let screen = NSScreen.screens.first else { return }
        let size = CGSize(width: view.contentWidth, height: DockView.height)
        let frame = NSRect(x: (screen.frame.midX - size.width / 2).rounded(), y: screen.frame.minY,
                           width: size.width, height: size.height)
        if w.frame != frame { w.setFrame(frame, display: true) }
    }

    /// The part where the icons are, in window-list (top-left) coordinates.
    private var iconRect: CGRect? {
        guard let w = window, let screen = NSScreen.screens.first else { return nil }
        let f = w.frame.insetBy(dx: DockView.sidePad - 10, dy: 0)
        return CGRect(x: f.minX, y: screen.frame.maxY - f.maxY + DockView.labelZone, width: f.width,
                      height: f.height - DockView.labelZone)
    }

    /// Called with the window-list blockers from the coverage pass (twice a second).
    func updateOverlap(_ blockers: [CGRect]) {
        guard enabled, let r = iconRect else { return }
        overlapped = autohide && blockers.contains { $0.intersects(r) }
    }

    private func tick() {
        guard let w = window, let screen = NSScreen.screens.first else { return }
        let m = NSEvent.mouseLocation
        let now = ProcessInfo.processInfo.systemUptime
        let atEdge = m.y <= screen.frame.minY + 2 && m.x >= screen.frame.minX && m.x <= screen.frame.maxX
        let inside = shown && w.frame.insetBy(dx: 0, dy: -6).contains(m)
        if atEdge || inside { lastNearEdge = now }
        // Stay up for a moment after the pointer leaves, like Apple's Dock.
        setShown(!overlapped || now - lastNearEdge < 0.7)
    }

    private func setShown(_ on: Bool) {
        guard let w = window else { return }
        if on == shown && w.isVisible { return }
        shown = on
        w.ignoresMouseEvents = !on
        if on { w.orderFrontRegardless() }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = on ? 0.16 : 0.22
            w.animator().alphaValue = on ? 1 : 0
        }
    }

    // MARK: Actions

    private func open(_ item: DockItem) {
        switch item.kind {
        case .app, .finder:
            // Like the Dock: launch, or bring forward and reopen a window if it has none.
            NSWorkspace.shared.openApplication(at: item.url, configuration: NSWorkspace.OpenConfiguration())
        case .trash, .folder:
            NSWorkspace.shared.open(item.url)
        }
    }

    private func drop(_ urls: [URL], on item: DockItem) -> Bool {
        switch item.kind {
        case .trash:
            for u in urls { try? FileManager.default.trashItem(at: u, resultingItemURL: nil) }
            return true
        case .app, .finder:
            NSWorkspace.shared.open(urls, withApplicationAt: item.url, configuration: NSWorkspace.OpenConfiguration())
            return true
        case .folder:
            for u in urls { try? FileManager.default.moveItem(at: u, to: item.url.appendingPathComponent(u.lastPathComponent)) }
            return true
        }
    }

    private final class Action: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func fire() { run() }
    }

    private func menu(for item: DockItem, event: NSEvent) {
        let menu = NSMenu()
        func add(_ title: String, _ run: @escaping () -> Void) {
            let a = Action(run)
            let i = NSMenuItem(title: title, action: #selector(Action.fire), keyEquivalent: "")
            i.target = a; i.representedObject = a
            menu.addItem(i)
        }
        let header = NSMenuItem(title: item.name, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        switch item.kind {
        case .app, .finder:
            let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.standardizedFileURL == item.url.standardizedFileURL }
            add(item.running ? "Prikaži" : "Otvori") { [weak self] in self?.open(item) }
            if let app = apps.first {
                add("Sakrij") { app.hide() }
            }
            add("Prikaži u Finderu") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            if item.kind == .app {
                menu.addItem(.separator())
                if item.pinned {
                    add("Ukloni iz Docka") { [weak self] in
                        guard let self else { return }
                        self.pinned.removeAll { $0.standardizedFileURL == item.url.standardizedFileURL }
                        self.refreshItems()
                    }
                } else {
                    add("Zadrži u Docku") { [weak self] in
                        guard let self else { return }
                        self.pinned.append(item.url)
                        self.refreshItems()
                    }
                }
            }
            if !apps.isEmpty, item.kind == .app {
                menu.addItem(.separator())
                add("Zatvori") { apps.forEach { $0.terminate() } }
            }
        case .trash, .folder:
            add("Otvori") { NSWorkspace.shared.open(item.url) }
        }
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }
}
