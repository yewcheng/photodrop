import Foundation
import MetricKit
import os

/// Step-by-step notes for a run that ends with no crash report: written as they happen,
/// sent to the laptop on the next launch (phone-diag.log there).
enum Diag {
    private static let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("diag.log")
    private static let previousURL = url.deletingLastPathComponent().appendingPathComponent("diag-previous.log")
    /// Recent runs kept on the phone too, for Settings > Diagnostics: the copy sent to the laptop is deleted once sent.
    private static let historyURL = url.deletingLastPathComponent().appendingPathComponent("diag-history.log")
    private static let historyLimit = 400_000
    private static let lock = NSLock()
    /// What the app is in the middle of; still there at the next launch means the app was killed mid-work.
    private static let busyURL = url.deletingLastPathComponent().appendingPathComponent("diag-busy.txt")
    private static var busyNow: [String: Date] = [:]

    /// Call once at launch: keeps the last run's notes for sending and catches Objective-C exceptions.
    static func start() {
        if let last = try? Data(contentsOf: url) {
            var history = (try? Data(contentsOf: historyURL)) ?? Data()
            history.append(last)
            if history.count > historyLimit { history = history.suffix(historyLimit) } // oldest runs go first
            try? history.write(to: historyURL, options: .atomic)
        }
        let lastRun = (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let wasBusy = (try? String(contentsOf: busyURL, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: busyURL)
        try? FileManager.default.removeItem(at: previousURL)
        try? FileManager.default.moveItem(at: url, to: previousURL)
        NSSetUncaughtExceptionHandler { exception in
            Diag.note("EXCEPTION \(exception.name.rawValue): \(exception.reason ?? "")\n" + exception.callStackSymbols.prefix(25).joined(separator: "\n"))
        }
        note("launch \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "?")")
        if !wasBusy.isEmpty {
            // No line can be written when iOS kills a suspended or background app (memory, time, watchdog),
            // so the kill shows up here instead, with the last lines before it.
            let tail = lastRun.split(separator: "\n").suffix(15).joined(separator: "\n    ")
            note("previous run ended unfinished (killed by iOS, or swiped away) while: \(wasBusy.split(separator: "\n").joined(separator: ", ")). Last lines:\n    \(tail)")
        }
        MetricKitLog.shared.start()
        MainWatch.shared.start()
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
    private static let issueWords = ["ended", "failed", "expired", "killed", "refused", "paused", "EXCEPTION", "error", "Can't", "could not", "time ran out"]

    /// Local date and time, so lines can be read and sorted without working out the time zone.
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    /// Words that mark a line as a problem, for Settings > Diagnostics.
    static let problemWords = ["ended", "failed", "fail ", "expired", "killed", "refused", "paused", "Paused", "EXCEPTION", "error", "Can't", "could not",
                               "time ran out", "Stopped", "trying again", "Lost", "stuck"]

    /// Marks work as started (`true`) or finished (`false`), kept on disk so a kill is noticed next launch.
    static func busy(_ what: String, _ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        if on { busyNow[what] = Date() } else { busyNow[what] = nil }
        if busyNow.isEmpty { try? FileManager.default.removeItem(at: busyURL); return }
        let text = busyNow.map { "\($0.key) since \(stamp.string(from: $0.value))" }.sorted().joined(separator: "\n")
        try? Data(text.utf8).write(to: busyURL, options: .atomic)
    }

    static func note(_ text: String) {
        defer {
            if issueWords.contains(where: text.contains) {
                Task { @MainActor in await Uploader.shared.sendDiag() }
                Task { await ProblemLog.send() }
            }
        }
        if Thread.isMainThread { MainWatch.shared.lastMainLine = text }
        let line = Data("\(stamp.string(from: Date())) [\(os_proc_available_memory() >> 20)MB free] \(text)\n".utf8)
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
        // No lock, and only the last part of each file: reading is safe while lines are added, and a
        // long night of retries can make this run's file big. Waiting on the lock could hang the screen.
        func tail(_ file: URL, _ limit: UInt64) -> Data {
            guard let handle = try? FileHandle(forReadingFrom: file) else { return Data() }
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            try? handle.seek(toOffset: size > limit ? size - limit : 0)
            return (try? handle.readToEnd()) ?? Data()
        }
        return String(decoding: tail(historyURL, 400_000) + tail(url, 600_000), as: UTF8.self)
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

/// iOS's own reports of crashes, hangs and kills (including in the background), delivered at a later launch.
final class MetricKitLog: NSObject, MXMetricManagerSubscriber {
    static let shared = MetricKitLog()

    /// The blamed thread's call stack, innermost first, as library name + offset: enough to see whether the
    /// main thread was stuck in Photos, Vision, SwiftUI, file reading, or PhotoDrop's own code.
    static func frames(_ json: Data) -> String {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]] else { return "(no stack)" }
        let stack = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks.first
        var chain: [String] = []
        var frame = (stack?["callStackRootFrames"] as? [[String: Any]])?.first
        while let current = frame, chain.count < 60 {
            chain.append("\(current["binaryName"] as? String ?? "?")+\(current["offsetIntoBinaryTextSegment"] as? Int ?? 0)")
            frame = (current["subFrames"] as? [[String: Any]])?.first
        }
        // Outermost first in the JSON; show the innermost (where it was stuck) first, and collapse repeats.
        var out: [String] = []
        for item in chain.reversed() where out.last != item { out.append(item) }
        return out.prefix(30).joined(separator: " < ")
    }
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            guard let bg = payload.applicationExitMetrics?.backgroundExitData else { continue }
            let kinds: [(String, Int)] = [
                ("memory", bg.cumulativeMemoryResourceLimitExitCount), ("memory pressure", bg.cumulativeMemoryPressureExitCount),
                ("cpu", bg.cumulativeCPUResourceLimitExitCount), ("watchdog", bg.cumulativeAppWatchdogExitCount),
                ("background time", bg.cumulativeBackgroundTaskAssertionTimeoutExitCount), ("locked file", bg.cumulativeSuspendedWithLockedFileExitCount),
                ("crash", bg.cumulativeBadAccessExitCount + bg.cumulativeIllegalInstructionExitCount + bg.cumulativeAbnormalExitCount),
            ].filter { $0.1 > 0 }
            if !kinds.isEmpty {
                Diag.note("iOS report: background runs killed \(payload.timeStampBegin.formatted()) to \(payload.timeStampEnd.formatted()): " +
                          kinds.map { "\($0.0) \($0.1)" }.joined(separator: ", "))
            }
        }
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for crash in payload.crashDiagnostics ?? [] {
                Diag.note("iOS report: crash failed at \(payload.timeStampEnd.formatted()): \(crash.terminationReason ?? "") exception \(crash.exceptionType?.stringValue ?? "-") signal \(crash.signal?.stringValue ?? "-")")
                Diag.note("iOS report: crashed thread: " + Self.frames(crash.callStackTree.jsonRepresentation()))
            }
            for hang in payload.hangDiagnostics ?? [] {
                Diag.note("iOS report: hang failed, \(hang.hangDuration.formatted()) at \(payload.timeStampEnd.formatted())")
                Diag.note("iOS report: hung thread: " + Self.frames(hang.callStackTree.jsonRepresentation()))
            }
            for cpu in payload.cpuExceptionDiagnostics ?? [] {
                Diag.note("iOS report: cpu limit failed, \(cpu.totalCPUTime.formatted()) in \(cpu.totalSampledTime.formatted())")
            }
            for disk in payload.diskWriteExceptionDiagnostics ?? [] {
                Diag.note("iOS report: disk writes failed, \(disk.totalWritesCaused.formatted())")
            }
        }
    }
}

/// Notices when the main thread (which also draws the screen) stops answering, and logs it while it happens:
/// iOS kills an app whose main thread is stuck for 10 seconds (0x8BADF00D), with no chance to log after.
final class MainWatch: @unchecked Sendable {
    static let shared = MainWatch()
    private let lock = NSLock()
    private var lastTick = Date()
    private var started = false
    /// The last line logged from the main thread: what it was doing just before getting stuck.
    var lastMainLine: String {
        get { lock.lock(); defer { lock.unlock() }; return _lastMainLine }
        set { lock.lock(); _lastMainLine = newValue; lock.unlock() }
    }
    private var _lastMainLine = ""

    func start() {
        guard !started else { return }
        started = true
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); self.lastTick = Date(); self.lock.unlock()
        }
        Thread.detachNewThread { [weak self] in
            var stuckSince: Date?
            var woke = Date()
            while let self {
                Thread.sleep(forTimeInterval: 1)
                // If this thread itself slept far longer than a second, the whole app was suspended, not stuck.
                let now = Date()
                defer { woke = now }
                if now.timeIntervalSince(woke) > 2.5 {
                    self.lock.lock(); self.lastTick = now; self.lock.unlock()
                    stuckSince = nil
                    continue
                }
                self.lock.lock(); let last = self.lastTick; self.lock.unlock()
                let gap = Date().timeIntervalSince(last)
                if gap > 3, stuckSince == nil {
                    stuckSince = last
                    Diag.note("main thread stuck for \(Int(gap))s (iOS kills the app at 10). Last line from it: \(self.lastMainLine)")
                } else if gap <= 3, let since = stuckSince {
                    Diag.note("main thread free again after \(Int(Date().timeIntervalSince(since)))s")
                    stuckSince = nil
                }
            }
        }
    }
}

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
    @State private var loaded = false
    @State private var show: Show = .problems
    @State private var copied: Int?

    enum Show: String, CaseIterable { case problems = "Problems", background = "Background runs", everything = "Everything" }

    /// Lines about launches and background runs: sending, clutter, notes, sorting, the older-backups check.
    private static let markers = [
        "launch", "clutter:", "notes:", "topics:", "confirm:", "delete:", "job", "start ", "register", "submit", "continued",
        "grace", "cancelled", "run error", "EXCEPTION", "background", "Checking older backups", "Sorting screenshots",
        "Reading screenshots",
    ]

    private func keep(_ line: Substring) -> Bool {
        switch show {
        case .everything: return true
        case .background: return Self.markers.contains { line.contains($0) }
        case .problems: return line.contains("launch") || Diag.problemWords.contains { line.contains($0) }
        }
    }

    var body: some View {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        // Newest first.
        let shown = Array(lines.filter(keep).suffix(400).reversed())
        List {
            Section {
                Picker("Show", selection: $show) {
                    ForEach(Show.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                ShareLink(item: shown.joined(separator: "\n")) { Label("Share these lines", systemImage: "square.and.arrow.up") }
            } footer: {
                Text("Newest at the top, in your local date and time (older lines may show the time only). Each run starts with a launch line. Tap a line to copy it.")
            }
            ProblemLogSettings()
            Section {
                if !loaded {
                    HStack { ProgressView(); Text("Reading the log…").foregroundStyle(.secondary) }
                } else if shown.isEmpty {
                    Text(lines.isEmpty ? "The log is empty: this phone has no saved lines from earlier runs." : show == .problems ? "No problems logged." : "Nothing of this kind logged.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(shown.enumerated()), id: \.offset) { index, line in
                    Button {
                        UIPasteboard.general.string = String(line)
                        copied = index
                        Task { try? await Task.sleep(nanoseconds: 1_500_000_000); if copied == index { copied = nil } }
                    } label: {
                        HStack(alignment: .top) {
                            Text(line).font(.caption.monospaced())
                                .foregroundStyle(line.contains("launch") ? Color.accentColor
                                                 : Diag.problemWords.contains(where: line.contains) ? Color.red : Color.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if copied == index {
                                Label("Copied", systemImage: "checkmark").font(.caption2).foregroundStyle(.green).labelStyle(.titleAndIcon)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .navigationTitle("Diagnostics")
        .task { text = await Task.detached(priority: .userInitiated) { Diag.recent() }.value; loaded = true }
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
