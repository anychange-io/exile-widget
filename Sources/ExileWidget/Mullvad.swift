import Foundation
import SwiftUI

/// Mullvad VPN through its own command line client (`mullvad`, shipped with the app and talking
/// to the same daemon the app uses). Nothing of Mullvad is copied or rebuilt here.
enum Mullvad {
    static let cli: String? = ["/usr/local/bin/mullvad", "/Applications/Mullvad VPN.app/Contents/Resources/mullvad"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
    static var installed: Bool { cli != nil }

    struct Status: Equatable {
        var state: String              // connected, connecting, disconnected, disconnecting, error
        var country: String?
        var city: String?
        var hostname: String?
        var ip: String?
        var features: [String] = []
        var secure: Bool { state == "connected" }
    }

    struct Country: Identifiable, Equatable { let name: String; let code: String; var id: String { code } }

    @discardableResult
    static func run(_ args: [String]) -> String? {
        guard let cli else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    static func status() -> Status? {
        guard let text = run(["status", "--json"]),
              let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let state = obj["state"] as? String else { return nil }
        let details = obj["details"] as? [String: Any]
        let loc = details?["location"] as? [String: Any]
        return Status(state: state, country: loc?["country"] as? String, city: loc?["city"] as? String,
                      hostname: loc?["hostname"] as? String, ip: loc?["ipv4"] as? String ?? loc?["ipv6"] as? String,
                      features: details?["feature_indicators"] as? [String] ?? [])
    }

    /// "Albania (al)" lines of `mullvad relay list`.
    static func countries() -> [Country] {
        guard let text = run(["relay", "list"]) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard !line.hasPrefix("\t"), let open = line.lastIndex(of: "("), line.hasSuffix(")") else { return nil }
            let name = line[..<open].trimmingCharacters(in: .whitespaces)
            let code = line[line.index(after: open)..<line.index(before: line.endIndex)]
            return Country(name: name, code: String(code))
        }
    }

    static var lockdown: Bool? {
        run(["lockdown-mode", "get"]).map { $0.contains(": on") }
    }

    /// Short country code of the exit, for the menu bar: "Tallinn" → "EE" from the hostname.
    static func code(_ s: Status) -> String? {
        s.hostname?.split(separator: "-").first.map { $0.uppercased() }
    }
}

@MainActor
final class MullvadModel: ObservableObject {
    @Published var status: Mullvad.Status?
    @Published var countries: [Mullvad.Country] = []
    @Published var lockdown: Bool?
    @Published var picking = false
    @Published var busy = false
    private var timer: Timer?

    func start() {
        guard Mullvad.installed else { return }
        refresh()
        if countries.isEmpty {
            DispatchQueue.global(qos: .utility).async {
                let list = Mullvad.countries()
                DispatchQueue.main.async { self.countries = list }
            }
        }
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() { timer?.invalidate(); timer = nil; picking = false }

    func refresh() {
        DispatchQueue.global(qos: .utility).async {
            let s = Mullvad.status(), l = Mullvad.lockdown
            DispatchQueue.main.async {
                if s != self.status { self.status = s }
                if l != self.lockdown { self.lockdown = l }
            }
        }
    }

    private func act(_ args: [[String]]) {
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            for a in args { Mullvad.run(a) }
            DispatchQueue.main.async { self.busy = false; self.refresh() }
        }
    }

    func toggleConnection() {
        guard let s = status else { return }
        act([s.secure || s.state == "connecting" ? ["disconnect"] : ["connect"]])
    }
    func choose(_ c: Mullvad.Country) {
        picking = false
        act([["relay", "set", "location", c.code], ["connect"]])
    }
    func toggleLockdown() { act([["lockdown-mode", "set", lockdown == true ? "off" : "on"]]) }
}

/// The VPN part of the control panel: state, where the traffic exits, country list, lockdown.
struct MullvadSection: View {
    @ObservedObject var model: MullvadModel
    private let label = Font.system(size: 9.5, weight: .semibold)
    private let small = Font.system(size: 11).monospacedDigit()

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Text("MULLVAD VPN").font(label).tracking(2.2).foregroundStyle(.white.opacity(0.36))
                Spacer()
                Text(stateText).font(small)
                    .foregroundStyle(stateColor)
                    .onTapGesture { model.toggleConnection() }
            }
            if let s = model.status, s.secure || s.state == "connecting" {
                VStack(alignment: .leading, spacing: 2) {
                    Text([s.city, s.country].compactMap { $0 }.joined(separator: ", "))
                        .font(.system(size: 17, weight: .light)).foregroundStyle(.white.opacity(0.88))
                    Text([s.hostname, s.ip].compactMap { $0 }.joined(separator: "  ·  "))
                        .font(small).foregroundStyle(.white.opacity(0.4))
                    if !s.features.isEmpty {
                        Text(s.features.map(Self.feature).joined(separator: " · "))
                            .font(.system(size: 10)).foregroundStyle(.white.opacity(0.3))
                    }
                }
                .onTapGesture { model.picking.toggle() }
            }
            HStack(spacing: 16) {
                Button(model.picking ? "ZATVORI LISTU" : "PROMENI ZEMLJU") { model.picking.toggle() }
                Button(model.lockdown == true ? "BLOKADA: DA" : "BLOKADA: NE") { model.toggleLockdown() }
            }
            .buttonStyle(.plain).font(.system(size: 9, weight: .semibold)).tracking(1.6)
            .foregroundStyle(.white.opacity(0.5))
            if model.picking {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(model.countries) { c in
                            HStack {
                                Text(c.name).font(small).foregroundStyle(.white.opacity(current(c) ? 0.95 : 0.6))
                                Spacer()
                                Text(c.code.uppercased()).font(.system(size: 9.5, weight: .semibold)).tracking(1.4)
                                    .foregroundStyle(.white.opacity(0.3))
                            }
                            .contentShape(Rectangle())
                            .onTapGesture { model.choose(c) }
                        }
                    }
                }
                .frame(height: 170)
                .scrollIndicators(.never)
            }
        }
        .opacity(model.busy ? 0.6 : 1)
    }

    private func current(_ c: Mullvad.Country) -> Bool {
        model.status.flatMap(Mullvad.code)?.lowercased() == c.code
    }

    private var stateText: String {
        guard let s = model.status else { return "—" }
        switch s.state {
        case "connected": return "zaštićen"
        case "connecting": return "povezuje se…"
        case "disconnecting": return "prekida…"
        case "error": return "greška"
        default: return "nije zaštićen"
        }
    }

    private var stateColor: Color {
        guard let s = model.status else { return .white.opacity(0.4) }
        if s.secure { return .white.opacity(0.9) }
        if s.state == "connecting" || s.state == "disconnecting" { return .white.opacity(0.55) }
        return Color(red: 0.88, green: 0.36, blue: 0.33)      // traffic is not protected: the one warning here
    }

    static func feature(_ f: String) -> String {
        switch f {
        case "QuantumResistance": return "kvantno otporan"
        case "LanSharing": return "lokalna mreža dozvoljena"
        case "Daita": return "DAITA"
        case "Multihop": return "multihop"
        case "LockdownMode": return "blokada"
        default: return f
        }
    }
}
