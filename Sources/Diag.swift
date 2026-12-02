import Foundation

/// Step-by-step notes for a run that ends with no crash report: written as they happen,
/// sent to the laptop on the next launch (phone-diag.log there).
enum Diag {
    private static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("diag.log")
    private static let previousURL = url.deletingLastPathComponent().appendingPathComponent("diag-previous.log")
    /// Recent runs kept on the phone too, for Settings > Diagnostics: the copy sent to the laptop is deleted once sent.
    private static let historyURL = url.deletingLastPathComponent().appendingPathComponent("diag-history.log")
    private static let historyLimit = 400_000
    private static let lock = NSLock()

    /// Call once at launch: keeps the last run's notes for sending and catches Objective-C exceptions.
    static func start() {
        if let last = try? Data(contentsOf: url) {
            var history = (try? Data(contentsOf: historyURL)) ?? Data()
            history.append(last)
            if history.count > historyLimit { history = history.suffix(historyLimit) } // oldest runs go first
            try? history.write(to: historyURL, options: .atomic)
        }
        try? FileManager.default.removeItem(at: previousURL)
        try? FileManager.default.moveItem(at: url, to: previousURL)
        NSSetUncaughtExceptionHandler { exception in
            Diag.note("EXCEPTION \(exception.name.rawValue): \(exception.reason ?? "")\n" + exception.callStackSymbols.prefix(25).joined(separator: "\n"))
        }
        note("launch \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?")")
        noteStorage()
    }

    /// MB used by each top-level folder of the app's container (and tmp's largest files), to see what fills it.
    static func noteStorage() {
        let fm = FileManager.default
        func files(_ dir: URL) -> [(URL, Int)] {
            (fm.enumerator(at: dir, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])?.allObjects as? [URL] ?? [])
                .map { ($0, (try? $0.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0) }
        }
        let home = URL(fileURLWithPath: NSHomeDirectory())
        for dir in (try? fm.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)) ?? [] {
            let all = files(dir)
            let biggest = all.sorted { $0.1 > $1.1 }.prefix(3).map { "\($0.0.lastPathComponent) \($0.1 >> 20)MB" }
            note("storage \(dir.lastPathComponent): \(all.reduce(0) { $0 + $1.1 } >> 20)MB in \(all.count) files; \(biggest.joined(separator: ", "))")
        }
    }

    static func note(_ text: String) {
        let line = Data("\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) \(text)\n".utf8)
        lock.lock(); defer { lock.unlock() }
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        } else {
            try? line.write(to: url)
        }
    }

    /// Earlier runs and this one, oldest first, for showing on the phone.
    static func recent() -> String {
        lock.lock(); defer { lock.unlock() }
        let history = (try? Data(contentsOf: historyURL)) ?? Data()
        let current = (try? Data(contentsOf: url)) ?? Data()
        return String(decoding: history + current, as: UTF8.self)
    }

    /// The previous run's notes, once; nil if there were none.
    static func takePrevious() -> Data? {
        defer { try? FileManager.default.removeItem(at: previousURL) }
        return try? Data(contentsOf: previousURL)
    }
}

import SwiftUI

/// Settings > Diagnostics: the app's own notes, readable and shareable from the phone.
struct DiagnosticsView: View {
    @State private var text = ""
    @State private var backgroundOnly = true

    /// Lines about launches and background runs: sending, Look for clutter and notes.
    private static let markers = [
        "launch", "clutter:", "notes:", "start ", "register", "submit", "continued", "grace", "cancelled", "run error",
        "EXCEPTION", "background",
    ]

    var body: some View {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        let shown = (backgroundOnly ? lines.filter { line in Self.markers.contains { line.contains($0) } } : lines).suffix(400)
        List {
            Section {
                Toggle("Background runs only", isOn: $backgroundOnly)
                ShareLink(item: shown.joined(separator: "\n")) { Label("Share these lines", systemImage: "square.and.arrow.up") }
            } footer: {
                Text("Newest at the bottom. Times are in UTC. Each run starts with a launch line. Screenshot or share this to report a problem.")
            }
            Section {
                ForEach(Array(shown.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption.monospaced()).textSelection(.enabled)
                        .foregroundStyle(line.contains("launch") ? Color.accentColor : Color.primary)
                }
            }
        }
        .navigationTitle("Diagnostics")
        .task { text = await Task.detached(priority: .userInitiated) { Diag.recent() }.value }
        .refreshable { text = await Task.detached(priority: .userInitiated) { Diag.recent() }.value }
    }
}
