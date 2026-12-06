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

    /// How much of this run's notes each place (laptop, GitHub) already has.
    private static var sentOffset: [String: UInt64] = [:]
    /// Words that mean something went wrong; their lines are sent to the laptop straight away.
    private static let issueWords = ["ended", "failed", "refused", "paused", "EXCEPTION", "error", "Can't", "could not", "time ran out"]

    static func note(_ text: String) {
        defer {
            if issueWords.contains(where: text.contains) {
                Task { @MainActor in await Uploader.shared.sendDiag() }
                Task { await ProblemLog.send() }
            }
        }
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

    /// This run's notes the laptop hasn't had yet, marked as sent; nil if there are none.
    static func takeUnsent(for place: String = "laptop") -> (data: Data, mark: UInt64)? {
        lock.lock(); defer { lock.unlock() }
        let from = sentOffset[place] ?? 0
        guard let all = try? Data(contentsOf: url), UInt64(all.count) > from else { return nil }
        return (all.suffix(from: Int(from)), UInt64(all.count))
    }

    /// Call once that place has the notes up to `mark`.
    static func markSent(_ mark: UInt64, for place: String = "laptop") {
        lock.lock(); defer { lock.unlock() }
        sentOffset[place] = max(sentOffset[place] ?? 0, mark)
    }

    /// The previous run's notes, once; nil if there were none.
    static func takePrevious() -> Data? {
        defer { try? FileManager.default.removeItem(at: previousURL) }
        return try? Data(contentsOf: previousURL)
    }
}

import SwiftUI

/// Problem logs sent to the PhotoDrop log relay (a Cloudflare Worker), which adds them to an issue
/// the developer reads. The app holds no key; users can turn it off in Settings > Diagnostics.
enum ProblemLog {
    static let relay = URL(string: "https://photodrop-logs.yewcheng-lee1.workers.dev/log")!
    private static let offKey = "problemLogsOff"
    private static let deviceKey = "problemLogsDevice"
    private static let lock = NSLock()
    private static var sending = false

    static var enabled: Bool {
        get { !UserDefaults.standard.bool(forKey: offKey) }
        set { UserDefaults.standard.set(!newValue, forKey: offKey) }
    }

    /// A random tag per install, so logs from one phone can be told apart; says nothing about who it is.
    private static var device: String {
        if let tag = UserDefaults.standard.string(forKey: deviceKey) { return tag }
        let tag = String(UUID().uuidString.prefix(8))
        UserDefaults.standard.set(tag, forKey: deviceKey)
        return tag
    }

    /// Sends what's new since the last send; `everything` sends recent runs too, for a problem from before.
    static func send(everything: Bool = false) async {
        guard enabled else { return }
        lock.lock()
        if sending { lock.unlock(); return }
        sending = true
        lock.unlock()
        defer { lock.lock(); sending = false; lock.unlock() }
        let unsent = Diag.takeUnsent(for: "relay")
        let notes = everything ? Data(Diag.recent().utf8) : unsent?.data
        guard let notes, !notes.isEmpty else { return }
        let grace = await UIApplication.shared.beginBackgroundTask(withName: "problem-log") {}
        defer { if grace != .invalid { Task { @MainActor in UIApplication.shared.endBackgroundTask(grace) } } }
        let system = await UIDevice.current.systemVersion
        var request = URLRequest(url: relay)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("PhotoDrop", forHTTPHeaderField: "User-Agent")
        request.setValue(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?", forHTTPHeaderField: "X-PhotoDrop-Version")
        request.setValue(system, forHTTPHeaderField: "X-PhotoDrop-iOS")
        request.setValue(device, forHTTPHeaderField: "X-PhotoDrop-Device")
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        guard let (_, response) = try? await URLSession.shared.upload(for: request, from: Data(notes.suffix(60_000))),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return } // tried again with the next problem
        if let unsent { Diag.markSent(unsent.mark, for: "relay") }
    }
}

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
            ProblemLogSettings()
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

/// The switch for sending problem logs.
struct ProblemLogSettings: View {
    @State private var enabled = ProblemLog.enabled
    @State private var sent = false

    var body: some View {
        Section {
            Toggle("Send problem logs", isOn: $enabled)
                .onChange(of: enabled) { ProblemLog.enabled = $0 }
            if enabled {
                Button("Send these logs now") { Task { await ProblemLog.send(everything: true); sent = true } }
                if sent { Text("Sent.").font(.caption).foregroundStyle(.secondary) }
            }
        } footer: {
            Text("When something goes wrong, PhotoDrop sends this log to its developer to help fix it. Only the app's status lines are sent, never photos or screenshot text.")
        }
    }
}
