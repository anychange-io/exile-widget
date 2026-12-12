import Foundation
import UserNotifications

/// Turns sustained bad states into macOS notifications, each with its own cool-down, so a
/// problem is reported once rather than every refresh:
///
/// - a process above one full core (100% CPU) for 10 minutes, once per process
/// - critical memory pressure for 30 s (every 30 min at most)
/// - under 5 GB or under 2% disk space free (every 6 h at most)
/// - thermal throttling for 60 s (every 30 min at most)
@MainActor
final class AlertCenter: ObservableObject {
    /// Which kinds are switched on (set by the app from Settings).
    var allows: (Settings.Item) -> Bool = { _ in true }

    var enabled = true {
        didSet { if !enabled { active = [] } }
    }
    /// Conditions that are true right now, shown at the top of the widget as well, so they are
    /// seen even when notifications are turned off for the app.
    @Published private(set) var active: [String] = []
    private(set) var authorized: Bool?

    private var highCPUSince: [Int32: Date] = [:]
    private var reportedPIDs: Set<Int32> = []
    private var pressureSince: Date?
    private var throttleSince: Date?
    private var lastSent: [String: Date] = [:]

    /// UNUserNotificationCenter throws (and kills the process) outside an .app bundle,
    /// e.g. when running the bare binary from .build during development.
    static let notificationsAvailable = Bundle.main.bundleURL.pathExtension == "app"

    func requestPermission() {
        guard Self.notificationsAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            DispatchQueue.main.async { self.authorized = granted }
        }
    }

    func evaluate(_ s: MonitorState, now: Date = Date()) {
        guard enabled else { return }
        var current: [String] = []
        defer { if current != active { active = current } }

        // Runaway processes.
        if allows(.alertRunaway), let procs = s.processes?.topCPU {
            let hot = Set(procs.filter { $0.cpu >= 100 }.map(\.pid))
            for p in procs where p.cpu >= 100 {
                let since = highCPUSince[p.pid] ?? now
                highCPUSince[p.pid] = since
                if now.timeIntervalSince(since) >= 600 {
                    current.append("\(p.name) \(Fmt.cpu(p.cpu)) · \(Fmt.duration(now.timeIntervalSince(since)))")
                }
                if now.timeIntervalSince(since) >= 600, !reportedPIDs.contains(p.pid) {
                    reportedPIDs.insert(p.pid)
                    send(id: "cpu-\(p.pid)",
                         title: "\(p.name) troši \(Fmt.cpu(p.cpu)) CPU-a",
                         body: "Već \(Fmt.duration(now.timeIntervalSince(since))) bez prestanka (PID \(p.pid)).")
                }
            }
            for pid in highCPUSince.keys where !hot.contains(pid) { highCPUSince[pid] = nil }
            reportedPIDs.formIntersection(Set(procs.map(\.pid)))
        }

        // Memory pressure.
        if allows(.alertMemory), let m = s.memory, m.pressure == .critical {
            let since = pressureSince ?? now
            pressureSince = since
            if now.timeIntervalSince(since) >= 30 {
                current.append("memorija pod kritičnim pritiskom")
                send(id: "memory", cooldown: 1800,
                     title: "Memorija je pod kritičnim pritiskom",
                     body: "Zauzeto \(Fmt.gib(m.used)) od \(Fmt.gib(m.total, digits: 0)) GB, swap \(Fmt.gib(m.swapUsed)) GB. Zatvori nešto od: \(topMemory(s)).")
            }
        } else {
            pressureSince = nil
        }

        // Disk space.
        if allows(.alertDisk), let d = s.disk, d.isCritical {
            current.append("disk: još \(Fmt.capacity(d.available)) slobodno")
            send(id: "disk", cooldown: 6 * 3600,
                 title: "Disk je skoro pun",
                 body: "Slobodno je još \(Fmt.capacity(d.available)) od \(Fmt.capacity(d.total)). macOS-u treba mesta za swap i ažuriranja.")
        }

        // Thermal throttling.
        if allows(.alertThermal), let t = s.thermal, t.throttling {
            let since = throttleSince ?? now
            throttleSince = since
            if now.timeIntervalSince(since) >= 60 {
                current.append("pregrevanje: macOS usporava CPU")
                var body = "macOS usporava procesor da bi ga ohladio."
                if let c = t.cpu { body += String(format: " CPU %.0f°", c) }
                if let f = t.fans.first, f.rpm > 100 { body += String(format: ", ventilator %.0f rpm", f.rpm) }
                send(id: "thermal", cooldown: 1800, title: "Mac se pregreva", body: body)
            }
        } else {
            throttleSince = nil
        }
    }

    private func topMemory(_ s: MonitorState) -> String {
        (s.processes?.topMemory ?? []).prefix(3).map { "\($0.name) \(Fmt.mem($0.memory))" }.joined(separator: ", ")
    }

    private func send(id: String, cooldown: TimeInterval = 0, title: String, body: String) {
        let now = Date()
        if cooldown > 0, let last = lastSent[id], now.timeIntervalSince(last) < cooldown { return }
        lastSent[id] = now
        guard Self.notificationsAvailable, allows(.alertNotify) else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: "\(id)-\(Int(now.timeIntervalSince1970))", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// For checking that notifications reach the user.
    func sendTest() {
        send(id: "test", title: "Exile Widget upozorenja rade", body: "Ovako će izgledati upozorenja o procesima, memoriji, disku i toploti.")
    }
}
