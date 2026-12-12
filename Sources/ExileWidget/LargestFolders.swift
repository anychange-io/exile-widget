import AppKit
import SwiftUI

struct FolderSize: Identifiable {
    let path: String
    let bytes: UInt64
    var id: String { path }
}

@MainActor
final class FolderScan: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var results: [FolderSize] = []
    @Published private(set) var finishedAt: Date?
    private var task: Process?

    /// `du -x -k -d 2 ~`: two levels deep, same volume, kilobytes. Unreadable folders (privacy-protected
    /// ones, if not allowed) are skipped. Runs in the background, can take a minute on a full disk.
    func start() {
        guard !running else { return }
        running = true
        results = []
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/du")
        p.arguments = ["-x", "-k", "-d", "2", home]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        task = p
        DispatchQueue.global(qos: .utility).async {
            do { try p.run() } catch {
                DispatchQueue.main.async { self.running = false }
                return
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            var rows: [FolderSize] = []
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                let parts = line.split(separator: "\t", maxSplits: 1)
                guard parts.count == 2, let kb = UInt64(parts[0]) else { continue }
                let path = String(parts[1])
                if path == home { continue }
                rows.append(FolderSize(path: path, bytes: kb * 1024))
            }
            // Both levels are listed (a parent and its biggest children), which is what you want
            // when hunting for space: the parent says where, the child says what.
            rows.sort { $0.bytes > $1.bytes }
            let top = Array(rows.prefix(24))
            DispatchQueue.main.async {
                self.results = top
                self.running = false
                self.finishedAt = Date()
            }
        }
    }
}

struct LargestFoldersView: View {
    @ObservedObject var scan: FolderScan
    private let label = Font.system(size: 9.5, weight: .semibold)
    private let small = Font.system(size: 12).monospacedDigit()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("NAJVEĆI FOLDERI U ~").font(label).tracking(2.4).foregroundStyle(.white.opacity(0.34))
                Spacer()
                if scan.running {
                    ProgressView().controlSize(.small)
                    Text("skeniram…").font(small).foregroundStyle(.white.opacity(0.45))
                } else {
                    Button("Skeniraj ponovo") { scan.start() }
                }
            }
            Text("Klik na red otvara folder u Finderu. Brisanje radiš sam, ovde se ništa ne briše.")
                .font(.system(size: 11)).foregroundStyle(.white.opacity(0.35))
            let maxBytes = Double(scan.results.first?.bytes ?? 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(scan.results) { f in
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: f.path)])
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(f.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                        .lineLimit(1).truncationMode(.middle)
                                        .foregroundStyle(.white.opacity(0.75))
                                    Spacer()
                                    Text(Fmt.capacity(f.bytes)).foregroundStyle(.white.opacity(0.55))
                                }
                                GeometryReader { g in
                                    Rectangle().fill(.white.opacity(0.3))
                                        .frame(width: g.size.width * Double(f.bytes) / maxBytes, height: 2)
                                }
                                .frame(height: 2)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .font(small)
                    }
                }
            }
        }
        .padding(26)
        .frame(minWidth: 620, minHeight: 560)
        .background(Color.black)
        .preferredColorScheme(.dark)
    }
}

@MainActor
final class LargestFoldersWindow {
    private var window: NSWindow?
    private let scan = FolderScan()

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 620),
                             styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Exile Widget: najveći folderi"
            w.titlebarAppearsTransparent = true
            w.backgroundColor = .black
            w.appearance = NSAppearance(named: .darkAqua)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: LargestFoldersView(scan: scan))
            w.center()
            window = w
        }
        if scan.results.isEmpty { scan.start() }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
