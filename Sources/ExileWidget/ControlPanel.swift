import AppKit
import AudioToolbox
import CoreAudio
import CoreWLAN
import SwiftUI

// MARK: - System controls

/// Volume and mute of the default output device (CoreAudio).
enum SoundControl {
    private static func device() -> AudioObjectID? {
        var id = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }
        return id
    }
    private static var volumeAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    private static var muteAddr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)

    static var volume: Double? {
        get {
            guard let d = device() else { return nil }
            var v = Float32(0); var size = UInt32(MemoryLayout<Float32>.size)
            return AudioObjectGetPropertyData(d, &volumeAddr, 0, nil, &size, &v) == noErr ? Double(v) : nil
        }
        set {
            guard let d = device(), var v = newValue.map({ Float32(min(max($0, 0), 1)) }) else { return }
            AudioObjectSetPropertyData(d, &volumeAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
            if v > 0, muted == true { muted = false }
        }
    }

    static var muted: Bool? {
        get {
            guard let d = device() else { return nil }
            var v = UInt32(0); var size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(d, &muteAddr, 0, nil, &size, &v) == noErr ? v != 0 : nil
        }
        set {
            guard let d = device(), let m = newValue else { return }
            var v = UInt32(m ? 1 : 0)
            AudioObjectSetPropertyData(d, &muteAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v)
        }
    }
}

/// Built-in display brightness through DisplayServices (private, the same one System Settings uses).
enum BrightnessControl {
    private typealias Get = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (UInt32, Float) -> Int32
    private static let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getFn = lib.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: Get.self) }
    private static let setFn = lib.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: Set.self) }

    private static var display: UInt32? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8); var n: UInt32 = 0
        CGGetOnlineDisplayList(8, &ids, &n)
        return ids.prefix(Int(n)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    static var value: Double? {
        get {
            guard let d = display, let getFn else { return nil }
            var v: Float = 0
            return getFn(d, &v) == 0 ? Double(v) : nil
        }
        set {
            guard let d = display, let setFn, let v = newValue else { return }
            _ = setFn(d, Float(min(max(v, 0), 1)))
        }
    }
}

/// Bluetooth power through IOBluetooth's preference functions (what `blueutil` uses).
enum BluetoothControl {
    private typealias Get = @convention(c) () -> Int32
    private typealias Set = @convention(c) (Int32) -> Void
    private static let lib = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY)
    private static let getFn = lib.flatMap { dlsym($0, "IOBluetoothPreferenceGetControllerPowerState") }.map { unsafeBitCast($0, to: Get.self) }
    private static let setFn = lib.flatMap { dlsym($0, "IOBluetoothPreferenceSetControllerPowerState") }.map { unsafeBitCast($0, to: Set.self) }

    static var on: Bool? {
        get { getFn.map { $0() != 0 } }
        set { if let v = newValue { setFn?(v ? 1 : 0) } }
    }
}

enum WiFiControl {
    static var interface: CWInterface? { CWWiFiClient.shared().interface() }
    static var on: Bool? { interface?.powerOn() }
    static func set(_ on: Bool) { try? interface?.setPower(on) }
}

// MARK: - Model

@MainActor
final class ControlModel: ObservableObject {
    @Published var volume: Double = 0
    @Published var muted = false
    @Published var brightness: Double?
    @Published var wifi: Bool?
    @Published var bluetooth: Bool?
    @Published var now = Date()

    func reload() {
        volume = SoundControl.volume ?? 0
        muted = SoundControl.muted ?? false
        brightness = BrightnessControl.value
        wifi = WiFiControl.on
        bluetooth = BluetoothControl.on
        now = Date()
    }

    func setVolume(_ v: Double) { volume = v; SoundControl.volume = v; muted = SoundControl.muted ?? false }
    func toggleMute() { SoundControl.muted = !muted; muted = SoundControl.muted ?? !muted }
    func setBrightness(_ v: Double) { brightness = v; BrightnessControl.value = v }
    func toggleWiFi() {
        guard let w = wifi else { return }
        WiFiControl.set(!w)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.wifi = WiFiControl.on }
    }
    func toggleBluetooth() {
        guard let b = bluetooth else { return }
        BluetoothControl.on = !b
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.bluetooth = BluetoothControl.on }
    }
}

// MARK: - View

/// A line, not a control: the track is a faint hairline, the value a brighter one, and a small
/// point marks where it ends. Drag or click anywhere on it.
struct ThinSlider: View {
    let value: Double
    let onChange: (Double) -> Void
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, x = w * CGFloat(min(max(value, 0), 1))
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.white.opacity(0.1)).frame(height: 1)
                Rectangle().fill(Color.white.opacity(0.6)).frame(width: x, height: 1)
                Circle().fill(Color.white.opacity(0.9)).frame(width: 7, height: 7).offset(x: x - 3.5)
            }
            .frame(height: g.size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { onChange(Double(min(max($0.location.x / w, 0), 1))) })
        }
        .frame(height: 18)
    }
}

struct ControlPanelView: View {
    @ObservedObject var model: ControlModel
    @ObservedObject var monitor: Monitor
    let vpn: MullvadModel
    let actions: [(String, () -> Void)]

    private let label = Font.system(size: 9.5, weight: .semibold)
    private let small = Font.system(size: 11).monospacedDigit()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.now, format: .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
                    .font(.system(size: 44, weight: .ultraLight).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))
                Text(Self.dateLine(model.now))
                    .font(label).tracking(2.6).foregroundStyle(.white.opacity(0.4))
            }
            slider("Zvuk", model.muted ? 0 : model.volume, right: model.muted ? "isključen" : "\(Int((model.volume * 100).rounded()))%",
                   tap: model.toggleMute, change: model.setVolume)
            if let b = model.brightness {
                slider("Osvetljenje", b, right: "\(Int((b * 100).rounded()))%", tap: nil, change: model.setBrightness)
            }
            VStack(alignment: .leading, spacing: 9) {
                toggle("Wi-Fi", model.wifi, detail: wifiDetail, action: model.toggleWiFi)
                toggle("Bluetooth", model.bluetooth, detail: nil, action: model.toggleBluetooth)
                if let p = monitor.power {
                    row("Baterija", "\(p.percent)%" + (p.charging ? " · puni se" : p.onAC ? " · na struji" : "")
                        + (p.systemWatts.map { String(format: " · %.1f W", $0) } ?? ""))
                }
            }
            if Mullvad.installed { MullvadSection(model: vpn) }
            HStack(spacing: 16) {
                ForEach(Array(actions.enumerated()), id: \.offset) { _, a in
                    Button(a.0, action: a.1).buttonStyle(.plain)
                        .font(label).tracking(1.8).foregroundStyle(.white.opacity(0.55))
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 20)
        .frame(width: 300, alignment: .leading)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    private var wifiDetail: String? {
        guard model.wifi == true else { return nil }
        var parts: [String] = []
        if let i = WiFiControl.interface {
            if let s = i.ssid() { parts.append(s) }
            if i.rssiValue() != 0 { parts.append("\(i.rssiValue()) dBm") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func slider(_ title: String, _ v: Double, right: String, tap: (() -> Void)?, change: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title.uppercased()).font(label).tracking(2.2).foregroundStyle(.white.opacity(0.36))
                Spacer()
                Text(right).font(small).foregroundStyle(.white.opacity(0.55))
                    .onTapGesture { tap?() }
            }
            ThinSlider(value: v, onChange: change)
        }
    }

    private func toggle(_ title: String, _ state: Bool?, detail: String?, action: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title.uppercased()).font(label).tracking(2.2).foregroundStyle(.white.opacity(0.36))
                .frame(width: 92, alignment: .leading)
            Text(state == nil ? "—" : state! ? "uključen" : "isključen")
                .font(small).foregroundStyle(.white.opacity(state == true ? 0.85 : 0.4))
            if let detail { Text(detail).font(small).foregroundStyle(.white.opacity(0.35)).lineLimit(1) }
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title.uppercased()).font(label).tracking(2.2).foregroundStyle(.white.opacity(0.36))
                .frame(width: 92, alignment: .leading)
            Text(value).font(small).foregroundStyle(.white.opacity(0.6))
            Spacer()
        }
    }

    static func dateLine(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "sr_Latn_RS")
        f.dateFormat = "EEEE · d. MMMM"
        return f.string(from: d).uppercased()
    }
}

// MARK: - Panel

/// Drops from Exile's menu bar item: black, no glass, closes on any click elsewhere.
@MainActor
final class ControlPanel {
    private var panel: NSPanel?
    private let model = ControlModel()
    private let vpn = MullvadModel()
    private var outsideMonitor: Any?
    private var clock: Timer?
    private var top: CGFloat = 0
    private var resizeObserver: Any?
    var isShown: Bool { panel?.isVisible == true }

    func toggle(below button: NSStatusBarButton, monitor: Monitor, actions: [(String, () -> Void)]) {
        if isShown { close(); return }
        model.reload()
        vpn.start()
        let host = NSHostingController(rootView: ControlPanelView(model: model, monitor: monitor, vpn: vpn, actions: actions.map { a in
            (a.0, { [weak self] in self?.close(); a.1() })
        }))
        // The panel follows its content (VPN details arrive later, the country list opens).
        host.sizingOptions = [.preferredContentSize]
        let size = host.view.fittingSize
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .popUpMenu
            p.isOpaque = true
            p.backgroundColor = .black
            p.hasShadow = false
            p.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]
            p.becomesKeyOnlyIfNeeded = true
            return p
        }()
        p.contentViewController = host
        if let bw = button.window {
            let r = bw.convertToScreen(button.convert(button.bounds, to: nil))
            let screen = bw.screen ?? NSScreen.main
            var x = r.midX - size.width / 2
            if let s = screen { x = min(max(x, s.frame.minX + 6), s.frame.maxX - size.width - 6) }
            p.setFrame(NSRect(x: x, y: r.minY - size.height - 4, width: size.width, height: size.height), display: true)
            top = r.minY - 4
        }
        // Grow downwards: keep the top edge under the menu bar whatever the height.
        if resizeObserver == nil {
            resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: p, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let p = self.panel, abs(p.frame.maxY - self.top) > 0.5 else { return }
                    p.setFrameTopLeftPoint(NSPoint(x: p.frame.minX, y: self.top))
                }
            }
        }
        p.orderFrontRegardless()
        panel = p
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.model.now = Date() } }
        RunLoop.main.add(t, forMode: .common)
        clock = t
    }

    func close() {
        vpn.stop()
        panel?.orderOut(nil)
        if let m = outsideMonitor { NSEvent.removeMonitor(m); outsideMonitor = nil }
        clock?.invalidate(); clock = nil
    }
}
