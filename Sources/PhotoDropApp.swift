import BackgroundTasks
import AVKit
import Photos
import SwiftUI

@main
struct PhotoDropApp: App {
    init() {
        Diag.start()
        // Copies being sent live in tmp and are removed after sending; if iOS kills the app mid-send they stay behind.
        let tmp = FileManager.default.temporaryDirectory
        for file in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: file)
        }
        Diag.note("tmp cleared")
        Diag.noteStorage()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Uploader.backgroundTaskId, using: nil) { task in
            Task { @MainActor in await Uploader.shared.handleBackground(task as! BGProcessingTask) }
        }
    }

    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

private func fileSize(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

private func monthTitle(_ month: String) -> String {
    let input = DateFormatter()
    input.locale = Locale(identifier: "en_US_POSIX")
    input.dateFormat = "yyyyMM"
    guard let date = input.date(from: month) else { return month }
    let output = DateFormatter()
    output.dateFormat = "MMMM yyyy"
    return output.string(from: date)
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var uploader = Uploader.shared
    /// A pairing QR code scanned with the Camera app opens PhotoDrop with this link.
    @State private var pairLink: String?

    var body: some View {
        TabView {
            BackupTab(uploader: uploader)
                .tabItem { Label("Backup", systemImage: "arrow.up.circle") }
            LibraryTab(uploader: uploader)
                .tabItem { Label("Library", systemImage: "photo.on.rectangle") }
            CleanupTab(uploader: uploader)
                .tabItem { Label("Clean up", systemImage: "sparkles") }
            HistoryTab(uploader: uploader)
                .tabItem { Label("History", systemImage: "clock") }
            SettingsTab(uploader: uploader)
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        // On the TabView, which never leaves the screen: inside a tab this restarts on every back-navigation.
        .task {
            // The laptop check runs alongside the library read: one after the other kept "Send everything" greyed out for a long time.
            Task {
                await uploader.loadLibrary()
                NotesStore.shared.readNewScreenshots() // only if automatic notes are on
            }
            // Keeps "waiting on laptop" moving to "on desktop" while the app is open.
            while !Task.isCancelled {
                await uploader.refresh()
                uploader.autoTick()
                try? await Task.sleep(nanoseconds: 20_000_000_000)
            }
        }
        .confirmationDialog("Delete transferred media from this phone?", isPresented: $uploader.showDeletePrompt, titleVisibility: .visible) {
            DeleteButtons(uploader: uploader)
            Button("Keep everything", role: .cancel) {}
        } message: {
            Text(DeleteButtons.warning(uploader))
        }
        // SideStore opens the app with its own URL after an update; only pairing links open the sheet.
        .onOpenURL { if Pairing.parse($0.absoluteString) != nil { pairLink = $0.absoluteString } }
        .sheet(isPresented: Binding(get: { pairLink != nil }, set: { if !$0 { pairLink = nil } })) {
            PairSheet(scanned: pairLink) { Task { await uploader.refresh() } }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .background { Uploader.scheduleBackground() }
            if phase == .active {
                uploader.resumeIfInterrupted()
                Cleanup.shared.resumeIfInterrupted()
                Task {
                    await uploader.loadLibrary()
                    NotesStore.shared.readNewScreenshots()
                }
            }
        }
    }
}

private struct BackupTab: View {
    @AppStorage("serverURL") private var serverURL = ""
    @AppStorage("autoBackup") private var autoBackup = false
    @ObservedObject var uploader: Uploader

    var body: some View {
        NavigationStack {
            Form {
                Section("Your library") {
                    HStack(alignment: .top) {
                        Stat(label: "On phone", value: uploader.media.count)
                        Stat(label: "On desktop", value: uploader.counts[.desktop] ?? 0)
                        Stat(label: "On laptop", value: uploader.counts[.laptop] ?? 0)
                        Stat(label: "To send", value: uploader.counts[.pending] ?? 0)
                    }
                }
                connection
                send
                if autoBackup {
                    let blockers = uploader.autoBlockers
                    Section {
                        InfoRow(
                            title: "Automatic backup",
                            value: blockers.isEmpty ? "Ready" : "Waiting",
                            info: blockers.isEmpty ? "Sends while the app is open, and when iOS allows it in the background." : "Waiting for: \(blockers.joined(separator: ", "))",
                            isWarning: false)
                    }
                }
            }
            .compactForm()
            .navigationTitle("Backup")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder private var connection: some View {
        Section("Connection") {
            if let manifest = uploader.manifest {
                // One row instead of four: free space on each end, the desktop, and the route.
                HStack(alignment: .top) {
                    MiniStat(label: "Phone free", value: uploader.phoneFreeBytes.map(fileSize) ?? "–")
                    MiniStat(label: "Laptop free", value: fileSize(manifest.laptop_free_bytes))
                    MiniStat(label: "Desktop", value: manifest.desktop_online ? "Reachable" : "Offline",
                             colour: manifest.desktop_online ? .primary : .orange)
                    MiniStat(label: "Route", value: manifest.route.map(Self.routeShort) ?? "–",
                             colour: manifest.route?.hasPrefix("relay") == true ? .orange : .primary)
                }
                if let note = connectionNote(manifest) {
                    InfoRow(title: "Connection", value: note.short, info: note.long, isWarning: note.warning)
                }
                if manifest.desktop_online, uploader.moveTotal > 0 {
                    let done = uploader.moveTotal - manifest.holding.count
                    ProgressView(value: Double(done), total: Double(uploader.moveTotal)) {
                        // Files, not photos: a Live Photo or an edited photo is more than one file.
                        Text("Copying to desktop: \(done) of \(uploader.moveTotal) files").font(.caption)
                    }
                }
            } else if serverURL.isEmpty {
                phoneFree
                InfoRow(title: "Laptop", value: "Not set up", info: "Add the laptop address in Settings.")
            } else if uploader.connecting {
                phoneFree
                HStack {
                    Text("Laptop")
                    Spacer()
                    ProgressView().controlSize(.small)
                    Text("Connecting…").foregroundStyle(.secondary)
                }
                .font(.subheadline)
            } else {
                phoneFree
                let seen = uploader.lastContact.map { " · last seen \($0.formatted(.relative(presentation: .named)))" } ?? ""
                InfoRow(title: "Laptop", value: "Not connected" + seen,
                        info: (uploader.lastError ?? "Check that the laptop is on and connected to Tailscale.") + " PhotoDrop keeps trying every few seconds while it's open.")
            }
        }
    }

    /// Shown whether or not the laptop answers: it's about this phone, not the laptop.
    @ViewBuilder private var phoneFree: some View {
        if let free = uploader.phoneFreeBytes {
            InfoRow(title: "Phone", value: "\(fileSize(free)) free")
        }
    }

    /// Anything worth a line of its own: a slow route or a desktop problem. Nothing when all is well.
    private func connectionNote(_ manifest: Manifest) -> (short: String, long: String, warning: Bool)? {
        if let route = manifest.route, route.hasPrefix("relay") {
            return ("Slow route", "Tailscale is passing the traffic through one of its relay servers, which caps the speed at about 1–2 MB/s. "
                + (Pairing.token == nil
                    ? "To skip Tailscale on the same Wi-Fi, pair once with the QR code on the laptop's pairing page; PhotoDrop then switches to your home network by itself."
                    : "On the same Wi-Fi as the laptop, PhotoDrop switches to your home network by itself. Turning Tailscale off and on again on both can also get a direct link."), true)
        }
        if let desktop = desktopInfo(manifest) { return ("Desktop", desktop, true) }
        return nil
    }

    static func routeShort(_ route: String) -> String {
        if route == "direct" { return "Direct" }
        if route.hasPrefix("relay") { return "Relay" }
        if route == "home network" { return "Home Wi-Fi" }
        return "Unknown"
    }

    static func routeLabel(_ route: String) -> String {
        if route == "direct" { return "Tailscale, direct" }
        if route.hasPrefix("relay") { return "Tailscale, via relay (slow)" }
        if route == "home network" { return "Home Wi-Fi" }
        return "Unknown"
    }

    private func desktopInfo(_ manifest: Manifest) -> String? {
        var notes: [String] = []
        if !manifest.desktop_online { notes.append("Files wait on the laptop until the desktop is back.") }
        if !manifest.archive_indexed { notes.append("The desktop hasn't been checked yet, so files already there may be sent again. The laptop won't duplicate them on the desktop.") }
        if let error = manifest.move_error { notes.append("Moving to the desktop: \(error)") }
        return notes.isEmpty ? nil : notes.joined(separator: "\n\n")
    }

    /// Measured from this batch's own speed, so it includes time spent fetching from iCloud.
    private var timeLeft: String {
        let elapsed = Date().timeIntervalSince(uploader.batchStarted)
        guard elapsed > 5, uploader.bytesDone > 0 else { return "" }
        let seconds = Double(max(uploader.bytesTotal - uploader.bytesDone, 0)) / (Double(uploader.bytesDone) / elapsed)
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return (formatter.string(from: seconds) ?? "") + " left"
    }

    private var send: some View {
        Section("Send") {
            if uploader.running {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("\(uploader.batchDone) of \(uploader.batchTotal) files").monospacedDigit()
                        Spacer()
                        Text("\(fileSize(uploader.bytesDone)) of \(fileSize(uploader.bytesTotal))").foregroundStyle(.secondary).monospacedDigit()
                    }
                    .font(.footnote)
                    ProgressView(value: Double(min(uploader.bytesDone, uploader.bytesTotal)), total: Double(max(uploader.bytesTotal, 1)))
                }
                HStack(spacing: 10) {
                    SpeedText(speed: uploader.speed)
                    Text(timeLeft).foregroundStyle(.secondary)
                    if uploader.iCloudDownloads > 0 {
                        Label("\(uploader.iCloudDownloads)", systemImage: "icloud.and.arrow.down").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Stop", role: .destructive) { uploader.stop() }.buttonStyle(.borderless)
                }
                .font(.subheadline)
            } else {
                Button("Send everything not sent yet") {
                    let ids = uploader.media.filter { uploader.state(of: $0) == .pending }.map(\.id)
                    uploader.resumeAuto()
                    uploader.start(ids: Set(ids))
                }
                .disabled(uploader.manifest == nil || uploader.media.isEmpty) // the saved list is enough; the library check only adds new items
                if !uploader.failed.isEmpty {
                    Button("Retry \(uploader.failed.count) failed") {
                        uploader.start(ids: Set(uploader.failed.keys))
                    }
                }
            }
            InfoRow(title: "Status", value: uploader.status,
                    info: [uploader.lastError, uploader.running ? uploader.backgroundNote : nil].compactMap { $0 }.joined(separator: "\n\n").nilIfEmpty,
                    isWarning: uploader.lastError != nil)
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Current send speed, coloured: green fast, orange medium, red slow.
private struct SpeedText: View {
    let speed: Double?

    var body: some View {
        if let speed {
            let megabytes = speed / 1_000_000
            Text("\(ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file))/s")
                .foregroundStyle(megabytes >= 5 ? Color.green : megabytes >= 1 ? Color.orange : Color.red)
                .monospacedDigit()
        } else {
            Text("Measuring…").foregroundStyle(.secondary)
        }
    }
}

private struct MiniStat: View {
    let label: String
    let value: String
    var colour: Color = .primary

    var body: some View {
        VStack(spacing: 2) {
            Text(value).font(.footnote.weight(.semibold)).foregroundStyle(colour).minimumScaleFactor(0.6).lineLimit(1)
            Text(label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private struct Stat: View {
    let label: String
    let value: Int

    var body: some View {
        VStack(spacing: 2) {
            Text("\(value)").font(.subheadline.monospacedDigit().weight(.semibold)).minimumScaleFactor(0.6).lineLimit(1)
            Text(label).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// One line, with any longer explanation behind a tappable icon so warnings don't take up the screen.
private struct InfoRow: View {
    let title: String
    let value: String
    var info: String? = nil
    var isWarning = true
    @State private var showing = false

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            if let info {
                Button { showing = true } label: {
                    Image(systemName: isWarning ? "exclamationmark.circle.fill" : "info.circle")
                        .foregroundStyle(isWarning ? Color.orange : Color.accentColor)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("More about \(title)")
                .alert(title, isPresented: $showing) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(info)
                }
            }
        }
        .font(.subheadline)
    }
}

private extension View {
    @ViewBuilder func compactForm() -> some View {
        let tight = environment(\.defaultMinListRowHeight, 34)
        if #available(iOS 17.0, *) {
            tight.listSectionSpacing(.compact)
        } else {
            tight
        }
    }
}

/// Separate bars for count and size: one big video can move them very differently.
private struct TransferProgress: View {
    @ObservedObject var uploader: Uploader

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("Files", value: "\(uploader.batchDone) of \(uploader.batchTotal)").font(.footnote)
            ProgressView(value: Double(min(uploader.batchDone, uploader.batchTotal)), total: Double(max(uploader.batchTotal, 1)))
            LabeledContent("Size", value: "\(fileSize(uploader.bytesDone)) of \(fileSize(uploader.bytesTotal))").font(.footnote)
            ProgressView(value: Double(min(uploader.bytesDone, uploader.bytesTotal)), total: Double(max(uploader.bytesTotal, 1)))
        }
    }
}

struct DeleteButtons: View {
    @ObservedObject var uploader: Uploader

    static func warning(_ uploader: Uploader) -> String {
        "Only items confirmed by checksum on the desktop are offered. They go to Recently Deleted for 30 days. With iCloud Photos on, this also removes them from iCloud and your other devices."
    }

    var body: some View {
        let photos = uploader.deletablePhotos.count
        let videos = uploader.deletableVideos.count
        if photos > 0, videos > 0 {
            Button("Delete all \(photos + videos)", role: .destructive) { delete(photos: true, videos: true) }
        }
        if photos > 0 {
            Button("Delete \(videos > 0 ? "only " : "")\(photos) photos", role: .destructive) { delete(photos: true, videos: false) }
        }
        if videos > 0 {
            Button("Delete \(photos > 0 ? "only " : "")\(videos) videos", role: .destructive) { delete(photos: false, videos: true) }
        }
    }

    private func delete(photos: Bool, videos: Bool) {
        Task { await uploader.deleteFromPhone(photos: photos, videos: videos) }
    }
}

private struct LibraryTab: View {
    @ObservedObject var uploader: Uploader
    @State private var showAlbums = false
    @State private var albumMessage: String?

    private func isSynced(_ month: String) -> Bool {
        let stats = uploader.monthStats[month] ?? [:]
        return (stats[.pending] ?? 0) == 0 && (stats[.laptop] ?? 0) == 0 && !stats.isEmpty
    }

    private func rows(_ groups: [(month: String, items: [Media])]) -> some View {
        ForEach(groups, id: \.month) { group in
            NavigationLink {
                MonthView(uploader: uploader, month: group.month, items: group.items)
            } label: {
                MonthRow(uploader: uploader, month: group.month, count: group.items.count)
            }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Picker("View", selection: $showAlbums) {
                    Text("Months").tag(false)
                    Text("Albums").tag(true)
                }
                .pickerStyle(.segmented)
                if uploader.scanning {
                    HStack {
                        ProgressView()
                        Text(uploader.status).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if showAlbums {
                    Section {
                        ForEach(uploader.albums) { album in
                            Button {
                                let added = uploader.selectAlbum(album.id)
                                albumMessage = added == 0 ? "\(album.title): nothing left to send." : "\(album.title): selected \(added) not sent yet."
                            } label: {
                                LabeledContent(album.title, value: "\(album.count)")
                            }
                        }
                    } header: {
                        Text("Tap an album to select it")
                    } footer: {
                        if let albumMessage { Text(albumMessage) }
                    }
                } else {
                    let synced = uploader.months.filter { isSynced($0.month) }
                    let toSend = uploader.months.filter { !isSynced($0.month) }
                    if !toSend.isEmpty { Section("To send") { rows(toSend) } }
                    if !synced.isEmpty { Section("Fully on desktop") { rows(synced) } }
                }
            }
            .navigationTitle("Library")
            .task { await uploader.loadAlbums() }
        }
        // On the stack, not the list, so it also shows inside a month.
        .safeAreaInset(edge: .bottom) {
                if uploader.running {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(uploader.batchTotal == 0 ? uploader.status : "Sending")
                                .font(.footnote)
                            Spacer()
                            Button("Stop", role: .destructive) { uploader.stop() }
                        }
                        if uploader.batchTotal == 0 {
                            ProgressView()
                        } else {
                            TransferProgress(uploader: uploader)
                        }
                    }
                    .padding()
                    .background(.bar)
                } else if !uploader.selected.isEmpty {
                    HStack {
                        Button("Clear") { uploader.selected.removeAll() }
                        Spacer()
                        Button("Send \(uploader.selected.count) selected") {
                            uploader.start(ids: uploader.selected)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(uploader.manifest == nil || uploader.running)
                    }
                    .padding()
                    .background(.bar)
                }
        }
    }
}

private struct HistoryTab: View {
    @ObservedObject var uploader: Uploader

    var body: some View {
        NavigationStack {
            List {
                if !uploader.failed.isEmpty {
                    Section("Failed") {
                        ForEach(uploader.media.filter { uploader.failed[$0.id] != nil }) { item in
                            VStack(alignment: .leading) {
                                Text(item.filename)
                                Text(uploader.failed[item.id] ?? "").font(.caption).foregroundStyle(.red)
                            }
                        }
                        Button("Retry all") { uploader.start(ids: Set(uploader.failed.keys)) }
                            .disabled(uploader.running)
                    }
                }
                Section("Latest transfers") {
                    if uploader.history.isEmpty { Text("Nothing transferred yet.").foregroundStyle(.secondary) }
                    ForEach(uploader.history) { row in
                        NavigationLink {
                            TransferredMediaView(row: row, uploader: uploader)
                        } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(row.name)
                                Spacer()
                                Text(row.state == "verified" ? "Verified" : "On laptop")
                                    .font(.caption)
                                    .foregroundStyle(row.state == "verified" ? .green : .orange)
                            }
                            Text("\(fileSize(row.size)) · \(Date(timeIntervalSince1970: row.verified_at ?? row.received_at).formatted())")
                                .font(.caption).foregroundStyle(.secondary)
                            if let path = row.dest_path { Text(path).font(.caption2).foregroundStyle(.secondary) }
                            if let error = row.error { Text(error).font(.caption2).foregroundStyle(.red) }
                        }
                        }
                    }
                }
            }
            .navigationTitle("History")
            .task { await uploader.loadHistory() }
            .refreshable { await uploader.loadHistory() }
        }
    }
}

/// Loads from the laptop or desktop, not the phone, so it still works after the phone's copy is deleted.
private struct TransferredMediaView: View {
    let row: HistoryRow
    @ObservedObject var uploader: Uploader
    @State private var file: URL?
    @State private var image: UIImage?
    @State private var failure: String?

    private var isVideo: Bool {
        ["mov", "mp4", "m4v"].contains((row.name as NSString).pathExtension.lowercased())
    }

    var body: some View {
        Group {
            if uploader.mediaURL(key: row.key) == nil {
                Text("Add the laptop address in Settings.")
            } else if let failure {
                Text(failure).padding()
            } else if let file, isVideo {
                VideoPlayer(player: AVPlayer(url: file))
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                ProgressView("Loading from the laptop…")
            }
        }
        .task(id: row.key) {
            do {
                let downloaded = try await uploader.downloadMedia(key: row.key, name: row.name)
                file = downloaded
                if !isVideo {
                    image = await Task.detached(priority: .userInitiated) { UIImage(contentsOfFile: downloaded.path) }.value
                    if image == nil { failure = "This file couldn't be shown on the phone." }
                }
            } catch let error as URLError {
                failure = "Couldn't reach the laptop: \(error.localizedDescription)"
            } catch is MediaMissing {
                failure = "Not available. If it's on the desktop, the laptop must be able to reach it."
            } catch {
                // A refusal or laptop error says why.
                failure = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
        .toolbar {
            // The original file from the laptop, to AirDrop, save to Files, or send in a message.
            if let file {
                ShareLink(item: file) { Image(systemName: "square.and.arrow.up") }
                    .accessibilityLabel("Share \(row.name)")
            }
        }
        .onDisappear { if let file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) } }
        .navigationTitle(row.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SettingsTab: View {
    @AppStorage("serverURL") private var serverURL = ""
    @AppStorage("batchLimit") private var batchLimit = 500
    @AppStorage("wifiOnly") private var wifiOnly = true
    @AppStorage("hideDeletePrompt") private var hideDeletePrompt = false
    @AppStorage("autoBackup") private var autoBackup = false
    @AppStorage("coolMode") private var coolMode = false
    @ObservedObject var uploader: Uploader
    @State private var pairing = false
    @AppStorage("pinnedCert") private var pinnedCert = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button(pinnedCert.isEmpty ? "Pair with laptop" : "Pair again") { pairing = true }
                    if !pinnedCert.isEmpty {
                        Button("Unpair", role: .destructive) {
                            Pairing.unpair()
                            pinnedCert = ""
                            Task { await uploader.refresh() }
                        }
                    }
                } header: {
                    Text("Laptop")
                } footer: {
                    Text(pinnedCert.isEmpty
                         ? "Scan the code from the laptop's pairing page. Works on home Wi-Fi without Tailscale."
                         : "Paired. Everything sent is encrypted, and only this laptop is trusted.")
                }
                Section {
                    TextField("https://laptop.tailnet.ts.net:5443", text: $serverURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { Task { await uploader.refresh() } }
                } header: {
                    Text("Laptop address")
                } footer: {
                    Text(uploader.manifest == nil ? "Not connected" : "Connected")
                }
                Section {
                    Text(uploader.manifest?.destination ?? "Not connected")
                        .font(.callout)
                        .textSelection(.enabled)
                } header: {
                    Text("Photos go to")
                } footer: {
                    Text("To change it, open PhotoDrop's page on the laptop (http://127.0.0.1:8860/pair) and choose a folder there.")
                }
                Section("Sending") {
                    Picker("Most files per batch", selection: $batchLimit) {
                        Text("100").tag(100)
                        Text("500").tag(500)
                        Text("1,000").tag(1000)
                        Text("5,000").tag(5000)
                        Text("No limit").tag(Int.max)
                    }
                    Toggle("Only send on Wi-Fi", isOn: $wifiOnly)
                    Toggle("Cool mode (one file at a time, slower)", isOn: $coolMode)
                    // The Free up phone space buttons on Backup stay either way.
                    Toggle("Offer to delete after sending", isOn: Binding(get: { !hideDeletePrompt }, set: { hideDeletePrompt = !$0 }))
                }
                Section {
                    Toggle("Automatic backup", isOn: $autoBackup)
                        .onChange(of: autoBackup) { on in
                            if on {
                                uploader.resumeAuto()
                                Uploader.scheduleBackground()
                            }
                        }
                } footer: {
                    Text("Sends when the phone is charging, on Wi-Fi, and the desktop is reachable. It starts within seconds while the app is open. In the background, iOS decides when it runs, which may be overnight or not at all.")
                }
                Section {
                    NavigationLink { DiagnosticsView() } label: { Label("Diagnostics", systemImage: "stethoscope") }
                } footer: {
                    Text("What the app did in recent runs, including why a background run stopped.")
                }
            }
            .navigationTitle("Settings")
            // On the Form, not its row: a sheet on a row stopped responding when the row changed after pairing.
            .sheet(isPresented: $pairing) {
                PairSheet { Task { await uploader.refresh() } }
            }
        }
    }
}

private struct MonthRow: View {
    @ObservedObject var uploader: Uploader
    let month: String
    let count: Int

    var body: some View {
        let stats = uploader.monthStats[month] ?? [:]
        VStack(alignment: .leading, spacing: 2) {
            Text(monthTitle(month))
            Text("\(count) items · \(stats[.desktop] ?? 0) on desktop · \(stats[.laptop] ?? 0) waiting · \(stats[.pending] ?? 0) to send")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private enum MediaFilter: String, CaseIterable, Identifiable {
    case all = "All", photos = "Photos", videos = "Videos", raw = "RAW"
    var id: String { rawValue }

    func includes(_ item: Media) -> Bool {
        switch self {
        case .all: return true
        case .photos: return !item.isVideo
        case .videos: return item.isVideo
        case .raw: return item.isRaw
        }
    }
}

private struct MonthView: View {
    @ObservedObject var uploader: Uploader
    let month: String
    let items: [Media]
    @State private var filter = MediaFilter.all

    var body: some View {
        let shown = items.filter(filter.includes)
        ScrollView {
            Picker("Show", selection: $filter) {
                ForEach(MediaFilter.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 2)], spacing: 2) {
                ForEach(shown) { item in
                    Thumbnail(id: item.id, side: 300)
                        .overlay(alignment: .topTrailing) { badge(for: item) }
                        .accessibilityLabel(item.filename)
                        .accessibilityAddTraits(uploader.selected.contains(item.id) ? [.isButton, .isSelected] : .isButton)
                        .onTapGesture { toggle(item) }
                        .contextMenu {
                            Text(item.filename)
                            Text(item.created?.formatted() ?? "")
                            Text(fileSize(item.size))
                        } preview: {
                            Thumbnail(id: item.id, side: 1200).frame(width: 320, height: 320)
                        }
                }
            }
        }
        .navigationTitle(monthTitle(month))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu("Select") {
                Button("Everything not sent yet") {
                    uploader.selected.formUnion(shown.filter { uploader.state(of: $0) == .pending }.map(\.id))
                }
                Button("All") { uploader.selected.formUnion(shown.map(\.id)) }
                Button("None") { uploader.selected.subtract(shown.map(\.id)) }
            }
        }
    }

    private func toggle(_ item: Media) {
        if uploader.selected.remove(item.id) == nil { uploader.selected.insert(item.id) }
    }

    @ViewBuilder private func badge(for item: Media) -> some View {
        Group {
            if uploader.selected.contains(item.id) {
                Image(systemName: "circle.inset.filled").foregroundStyle(.blue)
            } else if uploader.failed[item.id] != nil {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            } else {
                switch uploader.state(of: item) {
                case .desktop: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .laptop: Image(systemName: "clock.fill").foregroundStyle(.orange)
                case .pending: EmptyView()
                }
            }
        }
        .padding(4)
        .background(.ultraThinMaterial, in: Circle())
        .padding(4)
    }
}

struct Thumbnail: View {
    /// Photos already looked up, so scrolling back and forth doesn't ask the library again for each one.
    private static let assets: NSCache<NSString, PHAsset> = {
        let cache = NSCache<NSString, PHAsset>()
        cache.countLimit = 2_000
        return cache
    }()

    let id: String
    let side: CGFloat
    @State private var image: UIImage?
    @State private var live = false
    /// Bumped to ask again: after the app has been away, iOS can drop a request without ever answering it.
    @State private var attempt = 0

    var body: some View {
        Color.gray.opacity(0.2)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                }
            }
            .overlay(alignment: .topLeading) {
                if live {
                    Image(systemName: "livephoto").font(.caption).foregroundStyle(.white)
                        .padding(3).background(Circle().fill(Color.black.opacity(0.35))).padding(4) // no shadow: slow when scrolling
                        .accessibilityLabel("Live Photo")
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                if image == nil { attempt += 1 }
            }
            .task(id: "\(id)#\(attempt)") {
                // The lookup runs off the main thread, the preview comes from the phone (not iCloud), and the
                // request is cancelled when scrolled away: thousands of these on the main thread made long lists lag.
                let id = id
                let found = await Task.detached(priority: .userInitiated) { () -> PHAsset? in
                    if let cached = Thumbnail.assets.object(forKey: id as NSString) { return cached }
                    let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
                    if let asset { Thumbnail.assets.setObject(asset, forKey: id as NSString) }
                    return asset
                }.value
                guard let asset = found, !Task.isCancelled else { return }
                live = asset.mediaSubtypes.contains(.photoLive)
                let options = PHImageRequestOptions()
                options.deliveryMode = .opportunistic
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = false
                let requestID = PHImageManager.default().requestImage(
                    for: asset, targetSize: CGSize(width: side, height: side), contentMode: .aspectFill, options: options
                ) { result, _ in
                    guard let result else { return }
                    // Decoded off the main thread: drawing a not-yet-decoded image while scrolling is what stutters.
                    Task.detached(priority: .userInitiated) {
                        let ready = result.preparingForDisplay() ?? result
                        await MainActor.run { image = ready }
                    }
                }
                await withTaskCancellationHandler {
                    // No picture after a few seconds: ask again (a few times), rather than stay grey for good.
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    if image == nil, attempt < 5, !Task.isCancelled {
                        PHImageManager.default().cancelImageRequest(requestID)
                        attempt += 1
                        return
                    }
                    try? await Task.sleep(nanoseconds: 120_000_000_000) // held while on screen
                } onCancel: {
                    PHImageManager.default().cancelImageRequest(requestID)
                }
            }
    }
}
