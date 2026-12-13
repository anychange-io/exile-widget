import AppKit
import ServiceManagement
import SwiftUI

/// Every switch in one window: what the widget, the center and the right side show, and which
/// alerts fire. Changes apply at once.
struct PreferencesView: View {
    @ObservedObject var settings: Settings
    let toggleLogin: () -> Void
    @State private var loginOn = SMAppService.mainApp.status == .enabled

    private let label = Font.system(size: 9.5, weight: .semibold)

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 36) {
                VStack(alignment: .leading, spacing: 22) {
                    group("Levo · widget", [.header, .cpu, .gpu, .memory, .disk, .network, .power, .processes])
                }
                VStack(alignment: .leading, spacing: 22) {
                    group("Gore", [.crypto])
                    cryptoPairs
                    group("Centar", [.cpuStage, .metal])
                    group("Desno", [.netFlows])
                    group("Dole", [.dock])
                    group("Traka menija", [.menuBar])
                    group("Upozorenja", [.alerts])
                    general
                }
            }
            .padding(.horizontal, 30)
            .padding(.top, 34)
            .padding(.bottom, 26)
        }
        .frame(minWidth: 640, minHeight: 600)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    private func heading(_ s: String) -> some View {
        Text(s.uppercased()).font(label).tracking(2.2).foregroundStyle(.white.opacity(0.36))
    }

    private func group(_ title: String, _ sections: [Settings.Section]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            heading(title)
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 5) {
                    Toggle(section.title, isOn: binding(section.rawValue))
                        .font(.system(size: 13))
                    ForEach(section.items) { item in
                        Toggle(item.title, isOn: binding(item.rawValue))
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.7))
                            .padding(.leading, 20)
                            .disabled(!settings.isVisible(section))
                    }
                }
            }
        }
        .toggleStyle(.checkbox)
    }

    private var cryptoPairs: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Parovi sa Binance-a (do 4). Upiši npr. BTC, ETH, SOLUSDT, pa Enter.")
                .font(.system(size: 11)).foregroundStyle(.white.opacity(0.4))
            ForEach(0..<CryptoModel.maxPairs, id: \.self) { i in
                CryptoPairField(symbol: Binding(
                    get: { settings.cryptoSymbols[i] },
                    set: { settings.cryptoSymbols[i] = $0 }))
            }
            HStack {
                Text("Grafikon").frame(width: 90, alignment: .leading)
                Picker("", selection: $settings.cryptoRange) {
                    ForEach(CryptoRange.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 230)
            }
            .font(.system(size: 13))
        }
        .padding(.leading, 20)
        .disabled(!settings.isVisible(.crypto))
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 12) {
            heading("Opšte")
            HStack {
                Text("Jačina").frame(width: 90, alignment: .leading)
                Picker("", selection: $settings.brightness) {
                    ForEach([1.0, 0.8, 0.6, 0.4], id: \.self) { Text("\(Int($0 * 100))%").tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 200)
            }
            HStack {
                Text("Osvežavanje").frame(width: 90, alignment: .leading)
                Picker("", selection: $settings.interval) {
                    ForEach([1.0, 2.0, 5.0], id: \.self) { Text("\(Int($0)) s").tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 150)
            }
            Toggle("Pokreni pri prijavi", isOn: Binding(
                get: { loginOn },
                set: { _ in toggleLogin(); loginOn = SMAppService.mainApp.status == .enabled }))
                .toggleStyle(.checkbox)
            Text("Dok držiš ⌥, widget prima klikove.")
                .font(.system(size: 11)).foregroundStyle(.white.opacity(0.35))
        }
        .font(.system(size: 13))
    }

    private func binding(_ key: String) -> Binding<Bool> {
        Binding(get: { !settings.hidden.contains(key) }, set: { settings.set(key, $0) })
    }
}

@MainActor
final class PreferencesWindow {
    private var window: NSWindow?
    private let settings: Settings
    private let toggleLogin: () -> Void

    init(settings: Settings, toggleLogin: @escaping () -> Void) {
        self.settings = settings
        self.toggleLogin = toggleLogin
    }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 820),
                             styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Exile Widget: podešavanja"
            w.titlebarAppearsTransparent = true
            w.backgroundColor = .black
            w.appearance = NSAppearance(named: .darkAqua)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: PreferencesView(settings: settings, toggleLogin: toggleLogin))
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
