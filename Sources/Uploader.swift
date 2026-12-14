import BackgroundTasks
import CryptoKit
import Network
import Photos
import UIKit
import UniformTypeIdentifiers

/// A problem that would fail every remaining file too, so the run stops rather than churning through iCloud downloads.
private struct StopRun: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The laptop has no copy it can reach right now (e.g. only on a desktop it can't see).
struct MediaMissing: Error {}

private struct FileRejected: LocalizedError {
    let code: Int
    var errorDescription: String? { "The laptop rejected this file (\(code))." }
}

struct Manifest: Decodable {
    let verified: [String]
    let holding: [String]
    let archive: [String]
    let archive_indexed: Bool
    let desktop_online: Bool
    let destination: String
    let holding_bytes: Int64
    let move_error: String?
    let laptop_free_bytes: Int64
    /// "direct", "relay …", "home network" or "unknown"; missing from older receivers.
    let route: String?
    let lan: String?
    let lan_cert: String?
}

struct HistoryRow: Decodable, Identifiable {
    let key: String
    let name: String
    let size: Int64
    let state: String
    let dest_path: String?
    let received_at: Double
    let verified_at: Double?
    let error: String?
    var id: String { key }
}

private struct PutReply: Decodable {
    let key: String
    let state: String
}

/// What the app remembers about one library item. Saved between launches, because
/// reading names and sizes from iOS takes minutes across a whole library.
struct Media: Identifiable, Codable {
    let id: String
    let modified: Date?
    let created: Date?
    let month: String
    let filename: String
    let isVideo: Bool
    let isRaw: Bool
    let keys: [String?]
    let sizes: [Int64?]
    var size: Int64 { sizes.compactMap { $0 }.reduce(0, +) }
}

enum MediaState { case pending, laptop, desktop }

struct AlbumInfo: Identifiable {
    let id: String
    let title: String
    let count: Int
}

@MainActor
final class Uploader: ObservableObject {
    static let shared = Uploader()
    // Built from the installed ID, which SideStore changes; each form is listed in project.yml.
    nonisolated static let backgroundTaskId = (Bundle.main.bundleIdentifier ?? "com.photodrop.backup") + ".process"
    static let sendTaskId = (Bundle.main.bundleIdentifier ?? "com.photodrop.backup") + ".send"
    /// iOS 26's BGContinuedProcessingTask, kept untyped because stored properties can't be availability-gated.
    private var continuedTask: AnyObject?

    @Published var media: [Media] = [] { didSet { months = Self.groupByMonth(media) } }
    @Published private(set) var months: [(month: String, items: [Media])] = []
    @Published private(set) var counts: [MediaState: Int] = [:]
    @Published private(set) var monthStats: [String: [MediaState: Int]] = [:]
    @Published private(set) var deletablePhotos: [String] = []
    @Published private(set) var deletableVideos: [String] = []
    /// Items not on the laptop or desktop yet, worked out with the counts so screens don't have to.
    private(set) var pendingIds = Set<String>()
    @Published private(set) var phoneFreeBytes: Int64?
    @Published private(set) var albums: [AlbumInfo] = []
    @Published var showDeletePrompt = false
    @Published var deleteMessage: String?
    @Published var manifest: Manifest?
    @Published var history: [HistoryRow] = []
    @Published var selected: Set<String> = []
    @Published var failed: [String: String] = [:]
    @Published var running = false
    @Published var scanning = false
    @Published var status = "Ready"
    @Published var batchDone = 0 { didSet { reportContinued() } }
    @Published var batchTotal = 0
    @Published var bytesDone: Int64 = 0 { didSet { reportContinued(); sampleSpeed() } }
    /// Bytes a second over the last 10 seconds, updated at most once a second; nil until there's enough to tell.
    @Published private(set) var speed: Double?
    private var speedSamples: [(Date, Int64)] = []

    private func sampleSpeed() {
        let now = Date()
        if let last = speedSamples.last, now.timeIntervalSince(last.0) < 1, bytesDone >= last.1 { return }
        if let last = speedSamples.last, bytesDone < last.1 { speedSamples = [] } // a new send started
        speedSamples.append((now, bytesDone))
        speedSamples.removeAll { now.timeIntervalSince($0.0) > 10 }
        guard let first = speedSamples.first, now.timeIntervalSince(first.0) >= 3 else { speed = nil; return }
        let measured = Double(bytesDone - first.1) / now.timeIntervalSince(first.0)
        speed = measured
        if running, homeReachable {
            routeSpeed[usingHomeNetwork] = routeSpeed[usingHomeNetwork].map { $0 * 0.8 + measured * 0.2 } ?? measured
        }
    }
    @Published var bytesTotal: Int64 = 0
    @Published var batchStarted = Date()
    @Published var lastError: String?
    @Published private(set) var onWiFi = false

    private var desktopKeys = Set<String>()
    private var laptopKeys = Set<String>()
    /// Most files seen waiting on the laptop since it was last empty, for the laptop-to-desktop bar.
    @Published private(set) var moveTotal = 0
    private var verifiedKeys = Set<String>()
    private var countGeneration = 0
    private var task: Task<Void, Never>?
    private var stoppedByUser = false
    private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi) // tells Wi-Fi apart even with Tailscale's VPN on
    private var sessionCache: (token: String?, session: URLSession)?
    /// Rebuilt when pairing changes the token, which every request carries.
    private var session: URLSession {
        let token = Pairing.token
        if let sessionCache, sessionCache.token == token { return sessionCache.session }
        sessionCache?.session.finishTasksAndInvalidate()
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true // ride out Wi-Fi handoffs while walking around
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 6 * 3600
        if let token { config.httpAdditionalHeaders = ["X-PhotoDrop-Token": token] }
        let session = URLSession(configuration: config, delegate: CertPin(), delegateQueue: nil)
        sessionCache = (token, session)
        return session
    }

    private var quickCache: (token: String?, session: URLSession)?
    /// For short questions (status, still on the desktop?, history): its own connections, so they never
    /// queue behind five large uploads. iOS allows only a few connections per host in one session.
    private var quickSession: URLSession {
        let token = Pairing.token
        if let quickCache, quickCache.token == token { return quickCache.session }
        quickCache?.session.finishTasksAndInvalidate()
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        if let token { config.httpAdditionalHeaders = ["X-PhotoDrop-Token": token] }
        let session = URLSession(configuration: config, delegate: CertPin(), delegateQueue: nil)
        quickCache = (token, session)
        return session
    }

    private init() {
        UserDefaults.standard.register(defaults: ["wifiOnly": true, "batchLimit": 500])
        UIDevice.current.isBatteryMonitoringEnabled = true
        wifiMonitor.pathUpdateHandler = { path in
            let available = path.status == .satisfied
            Task { @MainActor in Uploader.shared.onWiFi = available }
        }
        wifiMonitor.start(queue: .global(qos: .utility))
    }

    private var server: String { UserDefaults.standard.string(forKey: "serverURL") ?? "" }
    private var pairedURL: URL? {
        guard let url = URL(string: server.trimmingCharacters(in: .whitespaces)), url.host != nil else { return nil }
        return url
    }
    /// The laptop's home-network address, used instead of Tailscale while it answers: same Wi-Fi, no relay.
    @Published private(set) var usingHomeNetwork = false
    private var baseURL: URL? {
        if usingHomeNetwork, let lan = UserDefaults.standard.string(forKey: "lanURL").flatMap(URL.init(string:)) { return lan }
        return pairedURL
    }

    /// On Wi-Fi with a paired phone, try the laptop's home-network address; drop back to the paired one if it fails.
    private func pickRoute(_ latest: Manifest) async {
        guard let lan = latest.lan, let cert = latest.lan_cert, let lanURL = URL(string: lan),
              Pairing.token != nil, lan != pairedURL?.absoluteString else { usingHomeNetwork = false; return }
        // Learned over the already-trusted connection, so pinning this certificate is safe.
        UserDefaults.standard.set(lan, forKey: "lanURL")
        UserDefaults.standard.set(lanURL.host, forKey: "lanHost")
        UserDefaults.standard.set(cert, forKey: "lanCert")
        guard onWiFi else { usingHomeNetwork = false; homeReachable = false; return }
        if !usingHomeNetwork {
            var probe = URLRequest(url: lanURL.appendingPathComponent("manifest"))
            probe.timeoutInterval = 4
            let answered = (try? await quickSession.data(for: probe)).map { ($0.1 as? HTTPURLResponse)?.statusCode == 200 } ?? false
            homeReachable = answered
            // Home Wi-Fi is the default; Tailscale is kept only when it measured faster, or while it's being tried.
            if answered, !preferPaired, routeTrialUntil == nil {
                usingHomeNetwork = true
                Diag.note("route: home network")
            }
        } else {
            homeReachable = true
        }
        await compareRoutes()
    }

    // MARK: Route speed check

    /// Whether the laptop's home-network address answered the last time it was tried.
    private var homeReachable = false
    /// Measured send speed on each route (true = home network), averaged while sending.
    private var routeSpeed: [Bool: Double] = [:]
    /// Tailscale measured clearly faster than home Wi-Fi, so it's used even at home.
    @Published private(set) var preferPaired = false
    private var routeTrialUntil: Date?
    private var lastRouteTrial = Date.distantPast

    /// While sending with both routes available, tries the other one for a minute every 10 minutes and keeps
    /// whichever sent faster. Called after each laptop check (every 20 seconds).
    private func compareRoutes() async {
        guard running, homeReachable else { routeTrialUntil = nil; return }
        let now = Date()
        if let until = routeTrialUntil {
            guard now >= until else { return }
            routeTrialUntil = nil
            let home = routeSpeed[true] ?? 0, tailscale = routeSpeed[false] ?? 0
            // Switch only for a clear win, so it doesn't flip back and forth on noise.
            preferPaired = tailscale > home * 1.15
            usingHomeNetwork = !preferPaired
            speedSamples = []
            Diag.note("route: home \(Int(home / 1_000))KB/s, Tailscale \(Int(tailscale / 1_000))KB/s, using \(usingHomeNetwork ? "home network" : "Tailscale")")
        } else if now.timeIntervalSince(lastRouteTrial) > 600 {
            lastRouteTrial = now
            // Only try Tailscale if it answers: with it off (LocalDevVPN on, say), the trial would just stall sending.
            if usingHomeNetwork, let paired = pairedURL {
                var probe = URLRequest(url: paired.appendingPathComponent("manifest"))
                probe.timeoutInterval = 4
                let answered = (try? await quickSession.data(for: probe)).map { ($0.1 as? HTTPURLResponse)?.statusCode == 200 } ?? false
                guard answered else { return }
            }
            routeTrialUntil = now.addingTimeInterval(60)
            usingHomeNetwork.toggle()
            routeSpeed[usingHomeNetwork] = nil // measured afresh
            speedSamples = []
            Diag.note("route: trying \(usingHomeNetwork ? "home network" : "Tailscale") for a minute to compare speed")
        }
    }

    // MARK: Library

    /// Originals plus any edited versions. Thumbnails and internal edit data are skipped.
    nonisolated static let wanted: Set<PHAssetResourceType> = [
        .photo, .alternatePhoto, .fullSizePhoto, .video, .fullSizeVideo, .pairedVideo, .fullSizePairedVideo, .audio,
    ]

    /// In Application Support, not Caches: iOS empties Caches when the phone runs low on space,
    /// which forced a full re-read of the library on the next open.
    private nonisolated static var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("library.json")
    }
    private nonisolated static var oldCacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("library.json")
    }
    /// Items with nothing to send (no photo or video resource), so they aren't re-read on every open.
    private nonisolated static var skippedURL: URL { cacheURL.deletingLastPathComponent().appendingPathComponent("library-skipped.json") }

    private nonisolated static func saveCache(_ media: [Media]) {
        if let data = try? JSONEncoder().encode(media) { try? data.write(to: cacheURL, options: .atomic) }
    }

    private nonisolated static func loadCache() -> [Media] {
        if !FileManager.default.fileExists(atPath: cacheURL.path), FileManager.default.fileExists(atPath: oldCacheURL.path) {
            try? FileManager.default.moveItem(at: oldCacheURL, to: cacheURL)
        }
        guard let data = try? Data(contentsOf: cacheURL) else { return [] }
        return (try? JSONDecoder().decode([Media].self, from: data)) ?? []
    }

    /// Shows the saved list straight away, then catches up with whatever changed since.
    func loadLibrary() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        if media.isEmpty {
            // Last known desktop and laptop lists first, so the counts are right before the laptop answers.
            if manifest == nil, let saved = try? Data(contentsOf: Self.manifestURL) {
                try? await applyManifest(saved)
                lastContact = nil // not heard from the laptop yet in this run
            }
            let cached = await Task.detached(priority: .userInitiated) { Self.loadCache() }.value
            if !cached.isEmpty {
                media = cached
                updateCounts()
            }
        }
        guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else {
            status = "PhotoDrop needs Full Access: Settings > Privacy & Security > Photos > PhotoDrop."
            return
        }
        let known = Dictionary(media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if known.isEmpty { status = "Reading your photo library for the first time…" }
        media = await Task.detached(priority: .utility) {
            Self.scanLibrary(known: known) { done, total in
                Task { @MainActor in Uploader.shared.status = "Reading your photo library: \(done) of \(total) new items" }
            } partial: { items in
                // Newest first, so the latest months appear long before the read finishes.
                Task { @MainActor in
                    let shelf = Uploader.shared
                    if shelf.scanning, shelf.media.count < items.count {
                        shelf.media = items
                        shelf.updateCounts()
                    }
                }
            }
        }.value
        updateCounts()
        if !running { status = "Ready" }
    }

    private nonisolated static func scanLibrary(known: [String: Media], progress: @escaping @Sendable (Int, Int) -> Void, partial: @escaping @Sendable ([Media]) -> Void) -> [Media] {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)] // newest months first
        let assets = PHAsset.fetchAssets(with: options)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMM"
        let oldSkipped = (try? JSONDecoder().decode([String: Date?].self, from: Data(contentsOf: skippedURL))) ?? [:]
        var skipped: [String: Date?] = [:]
        let newCount = max(assets.count - known.count - oldSkipped.count, 1)
        var read = 0, changed = 0
        var seen = Set<String>()
        var result: [Media] = []
        result.reserveCapacity(assets.count)
        let started = Date()
        assets.enumerateObjects { asset, _, _ in
            let id = asset.localIdentifier
            seen.insert(id)
            if let saved = known[id], saved.modified == asset.modificationDate {
                result.append(saved)
                return
            }
            if let date = oldSkipped[id], date == asset.modificationDate {
                skipped[id] = date
                return
            }
            read += 1
            if known[id] != nil { changed += 1 }
            if read % 200 == 0 { progress(read, max(newCount, read)) }
            if known.isEmpty, read == 200 || read % 2000 == 0 { partial(result) }
            // A long read survives being closed partway. Items not reached yet keep their saved
            // entries; saving only `result` used to drop them, so the next open re-read them all.
            if read % 5000 == 0 { saveCache(result + known.values.filter { !seen.contains($0.id) }) }
            let resources = PHAssetResource.assetResources(for: asset).filter { wanted.contains($0.type) }
            guard !resources.isEmpty else {
                skipped[id] = asset.modificationDate
                return
            }
            let date = asset.creationDate ?? asset.modificationDate ?? Date()
            let sizes = resources.map(size(of:))
            let keys = zip(resources, sizes).map { resource, size in key(remoteName(resource, in: resources), size) }
            result.append(Media(
                id: asset.localIdentifier, modified: asset.modificationDate, created: asset.creationDate,
                month: formatter.string(from: date), filename: resources[0].originalFilename,
                isVideo: asset.mediaType == .video,
                isRaw: resources.contains { UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) == true },
                keys: keys, sizes: sizes))
        }
        saveCache(result)
        if let data = try? JSONEncoder().encode(skipped) { try? data.write(to: skippedURL, options: .atomic) }
        Diag.note("library: \(assets.count) items, \(known.count) saved, read \(read) (\(changed) changed) in \(Int(Date().timeIntervalSince(started)))s")
        return result
    }

    private static func groupByMonth(_ media: [Media]) -> [(month: String, items: [Media])] {
        Dictionary(grouping: media, by: \.month).map { (month: $0.key, items: $0.value) }.sorted { $0.month > $1.month }
    }

    private func updateCounts() {
        // Off the main thread: at 97,000 items this would otherwise stall scrolling and taps.
        countGeneration += 1
        let generation = countGeneration
        let (items, desktop, verified, laptop) = (media, desktopKeys, verifiedKeys, laptopKeys)
        phoneFreeBytes = (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        Task {
            let result = await Task.detached(priority: .utility) { () -> ([MediaState: Int], [String: [MediaState: Int]], [String], [String], Set<String>) in
                var counts: [MediaState: Int] = [:]
                var pending = Set<String>()
                var months: [String: [MediaState: Int]] = [:]
                var photos: [String] = []
                var videos: [String] = []
                for item in items {
                    let state = Self.state(keys: item.keys, desktop: desktop, laptop: laptop)
                    counts[state, default: 0] += 1
                    if state == .pending { pending.insert(item.id) }
                    months[item.month, default: [:]][state, default: 0] += 1
                    // Only a checksum match counts here. A name and size match with the old archive isn't proof enough to delete.
                    if item.keys.allSatisfy({ $0.map(verified.contains) == true }) {
                        if item.isVideo { videos.append(item.id) } else { photos.append(item.id) }
                    }
                }
                return (counts, months, photos, videos, pending)
            }.value
            guard generation == countGeneration else { return }
            (counts, monthStats, deletablePhotos, deletableVideos, pendingIds) = result
            offerDeleteIfNew()
        }
    }

    private func offerDeleteIfNew() {
        let total = deletablePhotos.count + deletableVideos.count
        let offered = UserDefaults.standard.integer(forKey: "deleteOfferedCount")
        if total < offered { UserDefaults.standard.set(total, forKey: "deleteOfferedCount") }
        // Wait until the laptop has finished copying, so the offer covers the whole batch.
        guard total > offered, !UserDefaults.standard.bool(forKey: "hideDeletePrompt"), !running, laptopKeys.isEmpty, UIApplication.shared.applicationState == .active else { return }
        UserDefaults.standard.set(total, forKey: "deleteOfferedCount")
        showDeletePrompt = true
    }

    // MARK: Deleting from the phone

    func deleteFromPhone(photos: Bool, videos: Bool) async {
        await deleteFromPhone(ids: Set((photos ? deletablePhotos : []) + (videos ? deletableVideos : [])))
    }

    /// Checksum-confirmed on the desktop, so safe to offer for deletion.
    var backedUp: Set<String> { Set(deletablePhotos).union(deletableVideos) }

    /// Desktop copies confirmed present just now, by key: marking photos checks them ahead,
    /// so pressing Delete can go straight to iOS's prompt instead of waiting on the laptop.
    private var presentAt: [String: Date] = [:]

    /// Asks the laptop about these items' copies, ahead of a delete. Quiet if it can't be reached.
    /// How long a desktop copy counts as confirmed: long enough to review many sets, then press Delete without a wait.
    static let presentFor: TimeInterval = 15 * 60

    func precheck(ids: Set<String>) async {
        // Searching ~100,000 items happens off the main thread: on it, each Keep best made scrolling stall.
        let all = media
        let keys = await Task.detached(priority: .utility) {
            all.filter { ids.contains($0.id) }.flatMap { $0.keys.compactMap { $0 } }
        }.value
        let stale = keys.filter { (presentAt[$0].map { Date().timeIntervalSince($0) > Self.presentFor }) ?? true }
        guard !stale.isEmpty else { return }
        _ = try? await checkPresent(stale)
    }

    @discardableResult
    private func checkPresent(_ keys: [String], waiting: ((String) -> Void)? = nil) async throws -> Set<String> {
        guard let base = baseURL else { throw URLError(.notConnectedToInternet) }
        var request = URLRequest(url: base.appendingPathComponent("still-there"))
        request.httpMethod = "POST"
        request.httpBody = try JSONEncoder().encode(keys)
        // A quick question: 20 seconds, not the 5 minutes a send gets, or a stuck one kept "Checking…" up for ages.
        request.timeoutInterval = 20
        let (data, response) = try await Self.retrying("still-there", waiting: waiting) { try await self.quickSession.data(for: request) }
        try Self.check(response)
        let present = Set(try JSONDecoder().decode([String].self, from: data))
        let now = Date()
        for key in keys { if present.contains(key) { presentAt[key] = now } else { presentAt[key] = nil } }
        return present
    }

    /// Marked items the laptop couldn't confirm because it couldn't be reached; asked about again when it's back.
    @Published private(set) var waitingDelete: Set<String> = []

    /// Returns the items actually deleted, so the screen only unmarks those.
    /// `identicalTo` maps a marked photo to the one it duplicates (its set's kept photo). If the two are
    /// byte-for-byte the same on this phone, and the other one stays, it can go without asking the laptop:
    /// nothing is lost, so this works with the laptop and desktop switched off.
    @discardableResult
    func deleteFromPhone(ids: Set<String>, identicalTo: [String: String] = [:]) async -> Set<String> {
        guard baseURL != nil || !identicalTo.isEmpty else { return [] }
        // Searching the whole library happens off the main thread, so pressing Delete doesn't freeze.
        let all = media
        let items = await Task.detached(priority: .userInitiated) { all.filter { ids.contains($0.id) } }.value
        do {
            var identical = Set<String>()
            // Exact duplicates whose original stays on the phone: compared file by file here, no laptop needed.
            let duplicates = identicalTo.filter { ids.contains($0.key) && !ids.contains($0.value) }
            if !duplicates.isEmpty {
                deleteMessage = "Comparing \(duplicates.count) duplicate\(duplicates.count == 1 ? "" : "s") with the photo kept…"
                let same = await Task.detached(priority: .userInitiated) { () -> [String] in
                    var same: [String] = []
                    for (copy, original) in duplicates {
                        if let a = await Uploader.localFingerprint(copy), let b = await Uploader.localFingerprint(original), a == b { same.append(copy) }
                    }
                    return same
                }.value
                Diag.note("delete: \(same.count) of \(duplicates.count) duplicates identical to the photo kept")
                identical = Set(same)
            }
            // Ask again: the database says it was verified, this says it's still there.
            // Copies confirmed while marking, in the last 15 minutes, aren't asked about again.
            // Identical duplicates aren't asked about: they don't need the laptop.
            let keys = items.filter { !identical.contains($0.id) }.flatMap { $0.keys.compactMap { $0 } }
            let stale = keys.filter { (presentAt[$0].map { Date().timeIntervalSince($0) > Self.presentFor }) ?? true }
            Diag.note("delete: \(items.count) items, asking laptop about \(stale.count) keys")
            // Not heard from the laptop in the last minute (it's checked every 20 seconds): don't wait half a
            // minute of retries on it, go straight to what it last confirmed.
            var unreachable = !stale.isEmpty && (lastContact.map { Date().timeIntervalSince($0) > 60 } ?? true)
            if !stale.isEmpty, baseURL != nil, !unreachable {
                deleteMessage = "Checking the desktop still has \(stale.count == keys.count ? "them" : "\(stale.count) of them")…"
                do {
                    _ = try await checkPresent(stale, waiting: { [weak self] _ in
                        self?.deleteMessage = "The laptop isn't answering. Trying again…"
                    })
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Couldn't ask: still delete those confirmed in the last 15 minutes, and say what was kept.
                    Diag.note("delete: check failed, \(error.localizedDescription)")
                    unreachable = true
                }
            }
            // Laptop off or away: fall back on what it last confirmed. A file it verified by checksum on the
            // desktop counts, so similar shots can still be cleared while it's switched off.
            let laptopAway = unreachable || baseURL == nil
            let present = Set(keys.filter { presentAt[$0] != nil || (laptopAway && verifiedKeys.contains($0)) })
            let safe = items.filter { identical.contains($0.id) || $0.keys.allSatisfy { $0.map(present.contains) == true } }.map(\.id)
            if laptopAway { Diag.note("delete: laptop away, using its last confirmation for \(safe.count - identical.count) items") }
            // Couldn't ask the laptop: keep the rest marked and bring the delete prompt up when it's back.
            waitingDelete = unreachable ? Set(items.map(\.id)).subtracting(safe) : []
            if unreachable, !safe.isEmpty { deleteMessage = nil }
            guard !safe.isEmpty else {
                deleteMessage = unreachable
                    ? "Waiting for the laptop. The delete prompt comes up by itself when it's back."
                    : "Nothing deleted: the desktop doesn't have confirmed copies of these."
                return []
            }
            Diag.note("delete: laptop confirmed \(safe.count), asking iOS")
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: safe, options: nil)
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
            Diag.note("delete: iOS finished")
            let kept = items.count - safe.count
            deleteMessage = "Moved \(safe.count) to Recently Deleted." + (kept > 0
                ? (waitingDelete.isEmpty ? " Kept \(kept) not confirmed on the desktop." : " \(kept) more wait for the laptop and come up when it's back.")
                : "")
            // Only drop what was deleted: re-reading the whole library here took minutes on a big one.
            let gone = Set(safe)
            media.removeAll { gone.contains($0.id) }
            updateCounts()
            let snapshot = media
            Task.detached(priority: .utility) { Self.saveCache(snapshot) }
            return gone
        } catch let error as NSError where error.domain == PHPhotosErrorDomain && error.code == PHPhotosError.userCancelled.rawValue {
            deleteMessage = "Nothing deleted."
            waitingDelete = []
        } catch {
            deleteMessage = "Nothing deleted: \(error.localizedDescription)"
        }
        return []
    }

    /// Called when the laptop answers again: brings up the delete prompt for items that were waiting on it.
    private func resumeWaitingDelete() {
        guard !waitingDelete.isEmpty, UIApplication.shared.applicationState == .active else { return }
        let ids = waitingDelete
        waitingDelete = []
        Diag.note("delete: laptop is back, asking about \(ids.count) waiting items")
        Task { await deleteFromPhone(ids: ids) }
    }

    // MARK: Confirming older backups

    @Published private(set) var confirming = false
    @Published private(set) var confirmStatus: String?
    private var confirmTask: Task<Void, Never>?

    /// On the desktop by name and size only, from backups made before PhotoDrop: not yet safe to delete.
    private var unconfirmed: [Media] {
        media.filter { state(of: $0) == .desktop && !$0.keys.allSatisfy { $0.map(verifiedKeys.contains) == true } }
    }
    /// Every fully checksum-confirmed item counts as on the desktop, so the rest of that count is unconfirmed.
    var unconfirmedCount: Int { max(0, (counts[.desktop] ?? 0) - deletablePhotos.count - deletableVideos.count) }

    /// Keys already checked that didn't confirm (different from the desktop, or only in iCloud), so a new
    /// run carries on with the rest instead of starting again at the same photos.
    private nonisolated static var checkedURL: URL { cacheURL.deletingLastPathComponent().appendingPathComponent("confirm-checked.json") }
    private lazy var checkedKeys: Set<String> = (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: Self.checkedURL))) ?? []
    /// Of the checked keys, those found only in iCloud (the rest differed from the desktop copy).
    private lazy var icloudKeys: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "confirmICloud") ?? [])
    /// Items whose files on the phone aren't on the desktop at all, found by the last check.
    @Published private(set) var missingParts: [String] = []

    /// Forget earlier results so every unconfirmed photo is checked again.
    func checkAllAgain() {
        checkedKeys = []
        icloudKeys = []
        UserDefaults.standard.removeObject(forKey: "confirmICloud")
        saveChecked()
        confirmArchive()
    }
    private func saveChecked() {
        let snapshot = checkedKeys
        Task.detached(priority: .utility) { if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: Self.checkedURL, options: .atomic) } }
    }

    func confirmArchive() {
        guard !confirming, !running, let base = baseURL else { return }
        confirming = true
        let checked = checkedKeys
        let (library, desktop, laptop, verified, cloud) = (media, desktopKeys, laptopKeys, verifiedKeys, icloudKeys)
        confirmTask = Task {
            // Worked out off the main thread: going through ~100,000 items here froze the screen ("confirm: item 0").
            let (items, earlier, earlierCloud, earlierDifferent) = await Task.detached(priority: .userInitiated) { () -> ([Media], Int, Int, Int) in
                let unconfirmed = library.filter {
                    Self.state(keys: $0.keys, desktop: desktop, laptop: laptop) == .desktop
                        && !$0.keys.allSatisfy { $0.map(verified.contains) == true }
                }
                // Photos already checked without a match are left out, so each run picks up where the last stopped.
                let items = unconfirmed.filter { item in item.keys.contains { $0.map { !checked.contains($0) } ?? false } }
                let earlierKeys = Set(unconfirmed.flatMap { $0.keys.compactMap { $0 } }).intersection(checked)
                return (items, unconfirmed.count - items.count, earlierKeys.intersection(cloud).count, earlierKeys.subtracting(cloud).count)
            }.value
            // Keeps going after the app is left, like the other long jobs.
            let job = BackgroundJob(title: "Checking older backups") { Uploader.shared.stopConfirming() }
            defer { job.finish() }
            var (confirmed, different, skipped) = (0, 0, 0)
            var (unreadable, waitingOnLaptop) = (0, 0)
            var notOnDesktop: Set<String> = []
            var batch: [[String: String]] = []
            var batchBytes: Int64 = 0
            do {
                Diag.note("confirm: start \(items.count) items")
                // Four items at a time in the app, so one slow photo doesn't hold up the rest; one at a time
                // out of the app, where fingerprinting several at once got PhotoDrop stopped by iOS (cpu limit).
                var chunkStart = 0
                while chunkStart < items.count {
                    await BackgroundJob.giveWayToSending()
                    try Task.checkCancellation()
                    let width = UIApplication.shared.applicationState == .active ? 4 : 1
                    defer { chunkStart += width }
                    if chunkStart % 100 < width { Diag.note("confirm: item \(chunkStart), \(confirmed) confirmed") }
                    confirmStatus = "Checking \(chunkStart + 1) of \(items.count) · \(confirmed) confirmed" + (earlier > 0 ? " · \(earlier) checked before" : "")
                    job.update(chunkStart, of: items.count, "\(chunkStart + 1) of \(items.count) · \(confirmed) confirmed")
                    var jobs: [(key: String, resource: PHAssetResource)] = []
                    for item in items[chunkStart..<min(chunkStart + width, items.count)] {
                        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil).firstObject else { continue }
                        let resources = PHAssetResource.assetResources(for: asset).filter { Self.wanted.contains($0.type) }
                        for resource in resources {
                            guard let key = Self.key(Self.remoteName(resource, in: resources), Self.size(of: resource)) else { continue }
                            // The phone's file isn't on the desktop under this name and size (edited since, or never sent).
                            guard desktopKeys.contains(key) else { notOnDesktop.insert(item.id); continue }
                            guard !verifiedKeys.contains(key) else { continue }
                            // Items only in iCloud are skipped rather than downloaded: they take no room on the phone anyway.
                            guard Self.isOnPhone(resource) else { skipped += 1; checkedKeys.insert(key); icloudKeys.insert(key); continue }
                            jobs.append((key, resource))
                        }
                    }
                    let sums = await withTaskGroup(of: (String, String?).self) { group in
                        for job in jobs {
                            group.addTask { (job.key, try? await Self.libraryChecksum(job.resource)) }
                        }
                        var sums: [String: String?] = [:]
                        for await (key, sha) in group { sums[key] = sha }
                        return sums
                    }
                    for job in jobs {
                        guard let sha = sums[job.key] ?? nil else { skipped += 1; continue }
                        batch.append(["key": job.key, "sha256": sha])
                        batchBytes += Self.size(of: job.resource) ?? 0
                    }
                    // Small batches: the laptop reads each one back from the desktop before answering.
                    if batch.count >= 50 || batchBytes > 1_000_000_000 {
                        let reply = try await postConfirm(batch, base: base)
                        (confirmed, different) = (confirmed + reply.confirmed.count, different + reply.different.count)
                    unreadable += reply.unreadable?.count ?? 0
                    waitingOnLaptop += reply.waiting?.count ?? 0
                        checkedKeys.formUnion(reply.different)
                        saveChecked()
                        (batch, batchBytes) = ([], 0)
                    }
                }
                if !batch.isEmpty {
                    let reply = try await postConfirm(batch, base: base)
                    (confirmed, different) = (confirmed + reply.confirmed.count, different + reply.different.count)
                    unreadable += reply.unreadable?.count ?? 0
                    waitingOnLaptop += reply.waiting?.count ?? 0
                    checkedKeys.formUnion(reply.different)
                }
                saveChecked()
                confirmStatus = items.isEmpty ? "Nothing new to check" : "Done: \(confirmed) confirmed"
            } catch is CancellationError {
                saveChecked()
                confirmStatus = "Stopped: \(confirmed) confirmed. Tap again to carry on where it stopped."
            } catch {
                confirmStatus = "Stopped: \(error.localizedDescription). \(confirmed) confirmed so far."
            }
            if different > 0 { confirmStatus! += " · \(different) differ from the desktop copy and stay on the phone" }
            if skipped > 0 { confirmStatus! += " · \(skipped) only in iCloud or unreadable on this phone, skipped" }
            if unreadable > 0 { confirmStatus! += " · \(unreadable) couldn't be read on the desktop (is it on and reachable?), tried again next time" }
            if waitingOnLaptop > 0 { confirmStatus! += " · \(waitingOnLaptop) still on the laptop, waiting to reach the desktop" }
            if !notOnDesktop.isEmpty { confirmStatus! += " · \(notOnDesktop.count) have files not on the desktop yet" }
            if earlierDifferent > 0 { confirmStatus! += " · \(earlierDifferent) found different from the desktop copy before" }
            if earlierCloud > 0 { confirmStatus! += " · \(earlierCloud) only in iCloud before" }
            missingParts = notOnDesktop.sorted()
            UserDefaults.standard.set(Array(icloudKeys), forKey: "confirmICloud")
            Diag.note("confirm: ended: \(confirmStatus ?? "")")
            confirming = false
            await refresh()
        }
    }

    func stopConfirming() { confirmTask?.cancel() }

    private struct ConfirmReply: Decodable {
        let confirmed: [String]
        let different: [String]
        /// Missing from older receivers.
        let unreadable: [String]?
        let waiting: [String]?
    }

    /// iOS drops open connections for a moment when the app is left (and when Wi-Fi or a VPN switches),
    /// which showed as "connection lost". Those blips are tried again a few times before giving up.
    /// Long jobs (sending, the older-backups check) pass `forever`: they wait for the laptop to come back,
    /// trying every 15 seconds, until it does or you tap Stop; nothing fails on its own.
    static func retrying<T>(_ what: String, forever: Bool = false, waiting: ((String) -> Void)? = nil,
                            _ work: () async throws -> T) async throws -> T {
        let blips: Set<URLError.Code> = [.networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet,
                                         .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .resourceUnavailable,
                                         .internationalRoamingOff, .dataNotAllowed, .callIsActive]
        var attempt = 0
        while true {
            do {
                return try await work()
            } catch let error as URLError where error.code == .networkConnectionLost && attempt == 0 {
                // Usually a kept-open connection the laptop had already closed: a fresh one works at once, no wait.
                attempt = 1
                continue
            } catch let error as URLError where blips.contains(error.code) && (forever || attempt < 5) {
                attempt += 1
                if attempt == 1 || attempt % 20 == 0 { Diag.note("\(what): \(error.code.rawValue), trying again (\(attempt))") }
                if attempt > 3 { waiting?("Can't reach the laptop right now. Trying again every 15 seconds…") }
                try await Task.sleep(nanoseconds: UInt64(min((attempt - 1) * 3, 15)) * 1_000_000_000) // 3, 6, 9, 12, then every 15 seconds
            }
        }
    }

    private func postConfirm(_ batch: [[String: String]], base: URL) async throws -> ConfirmReply {
        var request = URLRequest(url: base.appendingPathComponent("confirm-archive"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(batch)
        let (data, response) = try await Self.retrying("confirm", forever: true,
                                                               waiting: { [weak self] in self?.confirmStatus = $0 }) {
            try await self.session.data(for: request)
        }
        try Self.check(response)
        let reply = try JSONDecoder().decode(ConfirmReply.self, from: data)
        verifiedKeys.formUnion(reply.confirmed)
        updateCounts()
        return reply
    }

    private final class Hasher: @unchecked Sendable {
        var sha = SHA256()
        var requestID: PHAssetResourceDataRequestID = 0
    }

    /// Whether the original is stored on the phone rather than only in iCloud. Not public API, like fileSize: unknown counts as on the phone.
    private nonisolated static func isOnPhone(_ resource: PHAssetResource) -> Bool {
        guard resource.responds(to: Selector(("locallyAvailable"))) else { return true }
        return (resource.value(forKey: "locallyAvailable") as? Bool) ?? true
    }

    /// Streams the original from the library through SHA-256, with no copy on disk: the phone may be nearly full.
    /// Every file of a photo (the picture, a Live Photo's video, an edit), fingerprinted from the phone itself.
    /// nil if any of it is only in iCloud or can't be read.
    nonisolated static func localFingerprint(_ id: String) async -> [String]? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        let resources = PHAssetResource.assetResources(for: asset).filter { wanted.contains($0.type) }
            .sorted { $0.type.rawValue < $1.type.rawValue }
        guard !resources.isEmpty else { return nil }
        var prints: [String] = []
        for resource in resources {
            guard isOnPhone(resource), let sha = try? await libraryChecksum(resource) else { return nil }
            prints.append("\(resource.type.rawValue):\(sha)")
        }
        return prints
    }

    private nonisolated static func libraryChecksum(_ resource: PHAssetResource) async throws -> String {
        let hasher = Hasher()
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        let manager = PHAssetResourceManager.default()
        // iOS sometimes never answers for an item it can't read; cancelling makes it report an error so the check moves on.
        let watchdog = Task {
            try await Task.sleep(nanoseconds: 15_000_000_000)
            Diag.note("confirm: gave up waiting on \(resource.originalFilename)")
            manager.cancelDataRequest(hasher.requestID)
        }
        defer { watchdog.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            hasher.requestID = manager.requestData(for: resource, options: options) { chunk in
                hasher.sha.update(data: chunk)
            } completionHandler: { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        return hasher.sha.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Albums

    func loadAlbums() async {
        albums = await Task.detached(priority: .userInitiated) { () -> [AlbumInfo] in
            var result: [AlbumInfo] = []
            for type in [PHAssetCollectionType.album, .smartAlbum] {
                PHAssetCollection.fetchAssetCollections(with: type, subtype: .any, options: nil).enumerateObjects { album, _, _ in
                    let count = PHAsset.fetchAssets(in: album, options: nil).count
                    if count > 0 { result.append(AlbumInfo(id: album.localIdentifier, title: album.localizedTitle ?? "Album", count: count)) }
                }
            }
            return result.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        }.value
    }

    /// Adds the album's unsent items to the selection and says how many that was.
    func selectAlbum(_ id: String) -> Int {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return 0 }
        var ids = Set<String>()
        PHAsset.fetchAssets(in: album, options: nil).enumerateObjects { asset, _, _ in ids.insert(asset.localIdentifier) }
        let unsent = media.filter { ids.contains($0.id) && state(of: $0) == .pending }.map(\.id)
        selected.formUnion(unsent)
        return unsent.count
    }

    /// PhotoKit has no public file size. Without it a file just gets sent, and the laptop spots the duplicate.
    nonisolated static func size(of resource: PHAssetResource) -> Int64? {
        guard resource.responds(to: Selector(("fileSize"))) else { return nil }
        return (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value
    }

    nonisolated static func key(_ name: String, _ size: Int64?) -> String? {
        size.map { "\(name.lowercased())|\($0)" }
    }

    /// The original filename, except edited versions, which all arrive named "FullSizeRender".
    nonisolated static func remoteName(_ resource: PHAssetResource, in resources: [PHAssetResource]) -> String {
        var name = resource.originalFilename
        if resource.type == .fullSizePhoto || resource.type == .fullSizeVideo || resource.type == .fullSizePairedVideo {
            let base = resources.first { $0.type == .photo || $0.type == .video }?.originalFilename ?? name
            name = (base as NSString).deletingPathExtension + "_edited." + (name as NSString).pathExtension
        }
        return safeName(name)
    }

    nonisolated static func safeName(_ name: String) -> String {
        String(name.map { "\\/:*?\"<>|".contains($0) || $0.isNewline ? "_" : $0 })
    }

    private func isKnown(_ key: String?) -> Bool {
        key.map { desktopKeys.contains($0) || laptopKeys.contains($0) } ?? false
    }

    func state(of item: Media) -> MediaState {
        Self.state(keys: item.keys, desktop: desktopKeys, laptop: laptopKeys)
    }

    private nonisolated static func state(keys: [String?], desktop: Set<String>, laptop: Set<String>) -> MediaState {
        if keys.allSatisfy({ $0.map(desktop.contains) == true }) { return .desktop }
        if keys.allSatisfy({ $0.map { desktop.contains($0) || laptop.contains($0) } == true }) { return .laptop }
        return .pending
    }

    // MARK: Laptop

    /// True while asking the laptop how things stand, so the screen can say it's trying.
    @Published private(set) var connecting = false
    /// When the laptop last answered.
    @Published private(set) var lastContact: Date?

    private var lastManifestData: Data?

    private nonisolated static var manifestURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("manifest.json")
    }

    /// Decoded off the main thread: the list holds every file on the laptop and desktop.
    private func applyManifest(_ data: Data) async throws {
        lastManifestData = data
        let decoded = try await Task.detached(priority: .utility) { () -> (Manifest, Set<String>, Set<String>, Set<String>) in
            let latest = try JSONDecoder().decode(Manifest.self, from: data)
            let verified = Set(latest.verified)
            return (latest, verified.union(latest.archive), Set(latest.holding), verified)
        }.value
        let latest = decoded.0
        manifest = latest
        desktopKeys = decoded.1
        laptopKeys = decoded.2
        verifiedKeys = decoded.3
        moveTotal = latest.holding.isEmpty ? 0 : max(moveTotal, latest.holding.count)
        updateCounts()
    }

    func refresh() async {
        guard let base = baseURL else { return }
        connecting = true
        defer { connecting = false }
        do {
            let (data, response) = try await Self.retrying("manifest") { try await self.quickSession.data(from: base.appendingPathComponent("manifest")) }
            try Self.check(response)
            lastContact = Date()
            // This runs every 20 seconds and the list holds every file (several MB). Unchanged, it's skipped;
            // changed, it's decoded off the main thread. Both used to stall scrolling and redraw every screen.
            if data != lastManifestData || manifest == nil {
                try await applyManifest(data)
                // Kept on the phone, so the next launch shows what's on the desktop at once instead of starting at zero.
                Task.detached(priority: .utility) { try? data.write(to: Self.manifestURL, options: .atomic) }
            }
            if let manifest { await pickRoute(manifest) }
            resumeWaitingDelete()
            if let notes = Diag.takePrevious() {
                var request = URLRequest(url: base.appendingPathComponent("diag"))
                request.httpMethod = "POST"
                _ = try? await session.upload(for: request, from: notes)
            }
            await sendDiag()
            if !running { lastError = nil }
        } catch is CancellationError {
            return
        } catch let error as URLError where error.code == .cancelled {
            return // the view went away, which says nothing about the laptop
        } catch {
            if usingHomeNetwork {
                // Left home, or the laptop's address changed: go back to the paired route and ask again.
                usingHomeNetwork = false
                homeReachable = false
                Diag.note("route: home network lost, back to the paired address")
                await refresh()
                return
            }
            manifest = nil
            if !running { lastError = "Can't reach the laptop: \(error.localizedDescription)" }
        }
    }

    private var sendingDiag = false

    /// Sends this run's new notes to the laptop (phone-diag.log there): at once when something goes wrong,
    /// and on every refresh, so a problem in the background reaches the laptop without asking.
    func sendDiag() async {
        guard !sendingDiag, let base = baseURL, let (notes, mark) = Diag.takeUnsent() else { return }
        sendingDiag = true
        defer { sendingDiag = false }
        // A little time to send even when the problem happened in the background.
        let grace = Grace("diag") // handed back when it runs out, even if the laptop never answers
        defer { grace.end() }
        var request = URLRequest(url: base.appendingPathComponent("diag"))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        for chunk in stride(from: 0, to: notes.count, by: 60_000) {
            let part = notes.subdata(in: notes.startIndex + chunk ..< notes.startIndex + min(chunk + 60_000, notes.count))
            guard let (_, response) = try? await session.upload(for: request, from: part),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return } // tried again on the next refresh
        }
        Diag.markSent(mark)
    }

    /// Downloads a transferred file for History, through the app's own connection: it carries the pairing
    /// key and trusts the laptop's certificate, which a plain image loader doesn't, so the laptop refused it.
    func downloadMedia(key: String, name: String) async throws -> URL {
        guard let url = mediaURL(key: key) else { throw URLError(.badURL) }
        let (temp, response) = try await Self.retrying("media") { try await self.session.download(from: url) }
        if (response as? HTTPURLResponse)?.statusCode == 404 { throw MediaMissing() }
        try Self.check(response)
        // Its own folder, so the file keeps its original name when shared.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("view-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = folder.appendingPathComponent((name as NSString).lastPathComponent)
        try FileManager.default.moveItem(at: temp, to: dest)
        return dest
    }

    func mediaURL(key: String) -> URL? {
        guard let base = baseURL else { return nil }
        guard var components = URLComponents(url: base.appendingPathComponent("media"), resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [URLQueryItem(name: "key", value: key)]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    func loadHistory() async {
        guard let base = baseURL else { return }
        if let (data, response) = try? await Self.retrying("history", { try await self.quickSession.data(from: base.appendingPathComponent("history")) }),
           (try? Self.check(response)) != nil,
           let rows = try? JSONDecoder().decode([HistoryRow].self, from: data) {
            history = rows
        }
    }

    // MARK: Automatic backup

    /// Why an automatic backup can't start right now; empty means it can.
    /// "Desktop reachable" stands in for "on home Wi-Fi": reading the network's name needs an Apple entitlement this signing doesn't get.
    var autoBlockers: [String] {
        var blockers: [String] = []
        if !onWiFi { blockers.append("Wi-Fi") }
        let battery = UIDevice.current.batteryState
        if battery != .charging && battery != .full { blockers.append("charging") }
        if manifest == nil { blockers.append("the laptop") }
        if manifest?.desktop_online != true { blockers.append("the desktop") }
        // Starting before the archive is known would re-send everything already there.
        if manifest?.archive_indexed != true { blockers.append("the desktop check to finish") }
        return blockers
    }

    /// Ids still to send. Failed items wait for a manual retry so one bad file can't loop forever.
    private var autoQueue: Set<String> {
        pendingIds.filter { failed[$0] == nil } // worked out in the background by updateCounts, not again every 20 seconds
    }

    /// Called every 20 seconds while the app is open.
    func autoTick() {
        // Automatic backup, or a send that was cut off when the app last closed.
        let reopened = UserDefaults.standard.bool(forKey: "sendOpen")
        guard UserDefaults.standard.bool(forKey: "autoBackup") || reopened, !running, !media.isEmpty, !scanning, !stoppedByUser,
              reopened || autoBlockers.isEmpty, lastContact != nil else { return }
        if reopened { Diag.note("carrying on the send from before the app closed") }
        let ids = autoQueue
        if ids.isEmpty { UserDefaults.standard.set(false, forKey: "sendOpen") } else { start(ids: ids) }
    }

    func resumeAuto() { stoppedByUser = false }

    /// iOS picks the moment, and only considers it while charging and online.
    nonisolated static func scheduleBackground() {
        guard UserDefaults.standard.bool(forKey: "autoBackup") else { return }
        let request = BGProcessingTaskRequest(identifier: backgroundTaskId)
        request.requiresExternalPower = true
        request.requiresNetworkConnectivity = true
        try? BGTaskScheduler.shared.submit(request)
    }

    func handleBackground(_ background: BGProcessingTask) async {
        Self.scheduleBackground()
        Diag.busy("background run", true)
        Diag.note("background: run started by iOS")
        background.expirationHandler = {
            Diag.note("background: iOS expired the run")
            Task { @MainActor in Uploader.shared.task?.cancel() }
        }
        await loadLibrary()
        await refresh()
        if !autoBlockers.isEmpty {
            Diag.note("background: nothing sent, waiting for \(autoBlockers.joined(separator: ", "))")
        } else if running {
            Diag.note("background: a send was already running")
        } else {
            let ids = autoQueue
            Diag.note("background: \(ids.count) to send")
            if !ids.isEmpty {
                start(ids: ids)
                stoppedByUser = false
                await task?.value
            }
        }
        Diag.note("background: run done")
        Diag.busy("background run", false)
        await sendDiag()
        background.setTaskCompleted(success: true)
    }

    // MARK: Sending

    /// Set when iOS suspended a send because the app left the screen; it carries on when the app returns.
    private var interruptedIds: Set<String>?

    func resumeIfInterrupted() {
        guard let ids = interruptedIds else { return }
        interruptedIds = nil
        start(ids: ids, resume: true)
    }

    /// Items whose files on the phone don't match what the list remembered; sent by looking at the phone's files.
    private var freshIds: Set<String> = []

    /// Sends whatever files of these items the desktop and laptop don't have, judged from the phone's current files
    /// rather than the saved list: for photos that changed (edited, or a Live Photo part never sent).
    func sendMissingParts(ids: Set<String>) {
        freshIds = ids
        start(ids: ids)
    }

    /// Older-backup items sent again as fresh copies: the laptop stores and verifies them the normal way
    /// (keeping any same-named file already on the desktop), so they end up confirmed by checksum.
    private var forceIds: Set<String> = []
    private var resendOutdatedNoted = false

    /// A file still to send: normally not on the laptop or desktop; for a re-send, not verified yet.
    private func needsSending(_ key: String?, of item: Media) -> Bool {
        forceIds.contains(item.id) ? !(key.map(verifiedKeys.contains) ?? false) : !isKnown(key)
    }

    func resendUnconfirmed() {
        guard !running, !confirming else { return }
        let (library, desktop, laptop, verified) = (media, desktopKeys, laptopKeys, verifiedKeys)
        Task {
            let ids = await Task.detached(priority: .userInitiated) { () -> Set<String> in
                Set(library.filter {
                    Self.state(keys: $0.keys, desktop: desktop, laptop: laptop) == .desktop
                        && !$0.keys.allSatisfy { $0.map(verified.contains) == true }
                }.map(\.id))
            }.value
            guard !ids.isEmpty else { return }
            Diag.note("resend: \(ids.count) older-backup items")
            resendOutdatedNoted = false
            forceIds = ids
            freshIds = ids
            start(ids: ids)
        }
    }

    func start(ids: Set<String>, resume: Bool = false) {
        guard !running, let base = baseURL else { return }
        // Clean-up jobs carry on alongside: they only read photos on the phone, and each keeps its progress moving.
        running = true
        // Remembered across launches: if the app is closed mid-send (an update, iOS, a crash), it carries on when reopened.
        UserDefaults.standard.set(true, forKey: "sendOpen")
        Diag.busy("sending", true)
        Diag.note("start \(ids.count) items resume=\(resume) cool=\(UserDefaults.standard.bool(forKey: "coolMode"))")
        lastError = nil
        status = "Getting ready…"
        if !resume { (batchDone, batchTotal, bytesDone, bytesTotal, batchStarted) = (0, 0, 0, 0, Date()) }
        // Before iOS 26 a locked screen stops sending; after, the screen can sleep and save battery.
        if #unavailable(iOS 26.0) { UIApplication.shared.isIdleTimerDisabled = true }
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            // Asks iOS to keep sending after the app is left, with its own progress on the Lock Screen and Dynamic Island.
            // Registered per send: iOS throws an uncatchable exception if the exact ID has no handler.
            let id = "\(Self.sendTaskId).\(UUID().uuidString)"
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
                Diag.note("continued task launched: \(type(of: task))")
                Task { @MainActor in Uploader.shared.attachContinued(task as! BGContinuedProcessingTask) }
            }
            let request = BGContinuedProcessingTaskRequest(identifier: id, title: "Sending to laptop", subtitle: "Getting ready…")
            request.strategy = .fail
            continuedIds = ids
            backgroundNote = "Waiting for iOS to accept background sending…"
            Diag.note("register \(registered)")
            if !registered {
                backgroundNote = "iOS wouldn't register background sending, so keep PhotoDrop open (app ID \(Bundle.main.bundleIdentifier ?? "?"))."
            } else { do { try BGTaskScheduler.shared.submit(request); Diag.note("submitted") } catch {
                Diag.note("submit failed \(error)")
                backgroundNote = "iOS refused background sending, so keep PhotoDrop open: \(error.localizedDescription) (\((error as NSError).code), app ID \(Bundle.main.bundleIdentifier ?? "?"))"
            } }
        }
        #endif
        // Fallback before iOS 26: iOS allows about 30 seconds after leaving the app, then suspends it; this asks for that time.
        let grace = Grace("send") {
            Diag.note("grace expired")
            // With iOS 26's background send running, this short grace ending must not stop it.
            if Uploader.shared.continuedTask == nil {
                Uploader.shared.interruptedIds = ids
                Uploader.shared.task?.cancel()
            }
        }
        let limit = UserDefaults.standard.integer(forKey: "batchLimit")
        heartbeat = 0
        let beat = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                Uploader.shared.heartbeat += 1
                Uploader.shared.reportContinued()
            }
        }
        task = Task {
            defer { beat.cancel() }
            do {
                // The 20-second refresh keeps this current; waiting on another here delays the first file.
                if manifest == nil { await refresh() }
                guard manifest != nil else { throw StopRun(message: lastError ?? "Can't reach the laptop.") }
                try await run(base: base, ids: ids, limit: limit, resume: resume)
                status = failed.isEmpty ? "Batch finished" : "Batch finished with \(failed.count) failed"
                UserDefaults.standard.set(false, forKey: "sendOpen")
            } catch is CancellationError {
                Diag.note("cancelled")
                status = interruptedIds == nil ? "Stopped. Nothing is lost: send again to continue." : "Paused while PhotoDrop was in the background. It continues when you come back."
            } catch {
                Diag.note("run error \(error)")
                if UIApplication.shared.applicationState != .active {
                    interruptedIds = ids
                    status = "Paused while PhotoDrop was in the background. It continues when you come back."
                } else {
                    status = "Paused. Send again to continue."
                    lastError = error.localizedDescription
                    UserDefaults.standard.set(false, forKey: "sendOpen") // an error you saw: don't retry it by itself
                }
            }
            updateCounts()
            selected.subtract(media.filter { state(of: $0) != .pending }.map(\.id))
            running = false
            Diag.busy("sending", false)
            freshIds = []
            forceIds = []
            UIApplication.shared.isIdleTimerDisabled = false
            finishContinued(success: interruptedIds == nil)
            await refresh()
            grace.end()
        }
    }

    private var continuedIds: Set<String> = []
    /// Whether iOS took the background send, shown in the app because a refusal is otherwise invisible.
    @Published private(set) var backgroundNote: String?

    private var lastContinuedTitle = Date.distantPast

    /// Nudges the background progress while no bytes move: getting ready, an original downloading from iCloud,
    /// a large video being checksummed. iOS ends (and marks failed) a background task whose progress stalls.
    private var heartbeat: Int64 = 0
    private static let heartbeatRoom: Int64 = 200_000

    private func reportContinued() {
        #if compiler(>=6.2)
        guard #available(iOS 26.0, *), let task = continuedTask as? BGContinuedProcessingTask else { return }
        // Counts bytes, since they move during a long video and files don't, plus the heartbeat for the quiet spells.
        task.progress.totalUnitCount = max(bytesTotal, 1) + Self.heartbeatRoom
        task.progress.completedUnitCount = min(bytesDone, bytesTotal) + min(heartbeat, Self.heartbeatRoom - 1)
        guard batchTotal > 0 else { return }
        // Byte updates arrive many times a second; the title only needs one.
        guard Date().timeIntervalSince(lastContinuedTitle) > 1 else { return }
        lastContinuedTitle = Date()
        task.updateTitle("Sending to laptop", subtitle: "\(batchDone) of \(batchTotal) files · \(ByteCountFormatter.string(fromByteCount: bytesDone, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: bytesTotal, countStyle: .file))")
        #endif
    }

    private func finishContinued(success: Bool) {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let task = continuedTask as? BGContinuedProcessingTask {
            task.setTaskCompleted(success: success)
        }
        #endif
        continuedTask = nil
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    func attachContinued(_ task: BGContinuedProcessingTask) {
        guard running else { task.setTaskCompleted(success: true); return }
        continuedTask = task
        Diag.note("continued task attached")
        backgroundNote = "Sending continues in other apps. Progress shows on the Lock Screen and Dynamic Island."
        let ids = continuedIds
        // The system's Stop button, or iOS needing the resources back: pause, and carry on when the app is opened.
        task.expirationHandler = {
            Diag.note("continued task expired")
            Task { @MainActor in
                Uploader.shared.interruptedIds = ids
                Uploader.shared.task?.cancel()
            }
        }
        reportContinued()
    }
    #endif

    func stop() {
        UserDefaults.standard.set(false, forKey: "sendOpen")
        stoppedByUser = true // otherwise automatic backup would restart it 20 seconds later
        task?.cancel()
    }

    private func run(base: URL, ids: Set<String>, limit: Int, resume: Bool) async throws {
        // A resumed send finishes the original batch instead of starting a new full-size one on top.
        let limit = resume ? max(0, batchTotal - batchDone) : limit
        // Whole items only, so a limit never splits a Live Photo's two halves.
        var plan: [Media] = []
        var files = 0
        var total: Int64 = 0
        for item in media where ids.contains(item.id) {
            let missing = item.keys.indices.filter { needsSending(item.keys[$0], of: item) }
            if missing.isEmpty, !freshIds.contains(item.id) { continue } // fresh ones are counted as their files are found
            if files >= limit { break }
            plan.append(item)
            files += missing.count
            total += missing.compactMap { item.sizes[$0] }.reduce(0, +)
        }
        // A resumed send keeps its counts and clock, so the bars carry on instead of starting again.
        let (doneBefore, bytesBefore) = resume ? (batchDone, bytesDone) : (0, 0)
        (batchDone, batchTotal, bytesDone, bytesTotal) = (doneBefore, doneBefore + files, bytesBefore, bytesBefore + total)
        if !resume { batchStarted = Date() }
        (bytesFinished, bytesInFlight) = (bytesDone, [:])

        // Photos are looked up only as they're about to be sent: thousands up front froze the app until iOS closed it.
        var items = plan.makeIterator()
        var queued: [(item: Media, resource: PHAssetResource, name: String)] = []
        deferred = []
        typealias FileInfo = (resource: PHAssetResource, name: String, key: String?)
        var looked: [(item: Media, files: [FileInfo]?)] = []
        // Photos are looked up 100 at a time, off the main thread: one at a time cost a lot of processor time
        // over thousands of iCloud-only photos, and iOS kills a background app that uses too much (cpu limit).
        func refill() async {
            var chunk: [Media] = []
            while chunk.count < 100, let item = items.next() { chunk.append(item) }
            guard !chunk.isEmpty else { return }
            let ids = chunk.map(\.id)
            let byId: [String: [FileInfo]] = await Task.detached(priority: .utility) {
                var out: [String: [FileInfo]] = [:]
                PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
                    let resources = PHAssetResource.assetResources(for: asset).filter { Uploader.wanted.contains($0.type) }
                    out[asset.localIdentifier] = resources.map { resource in
                        let name = Uploader.remoteName(resource, in: resources)
                        return (resource, name, Uploader.key(name, Uploader.size(of: resource)))
                    }
                }
                return out
            }.value
            looked = chunk.map { ($0, byId[$0.id]) }
        }
        func nextLocal() async -> (item: Media, resource: PHAssetResource, name: String)? {
            while queued.isEmpty {
                if looked.isEmpty { await refill() }
                guard !looked.isEmpty else { break }
                let (item, files) = looked.removeFirst()
                // The total was counted from the saved library list; the photo may have changed since
                // (deleted, edited, or a file already sent). Keep "X of Y" honest so it ends at Y of Y.
                let expected = item.keys.filter { needsSending($0, of: item) }.count
                guard let files else {
                    batchDone += expected
                    continue
                }
                // Only when there's something to clear: setting it at all redraws every screen watching the
                // uploader, and doing that for thousands of photos in a row froze the app until iOS killed it.
                if failed[item.id] != nil { failed[item.id] = nil }
                var found = 0
                for file in files where needsSending(file.key, of: item) {
                    queued.append((item, file.resource, file.name)); found += 1
                }
                if found < expected { batchDone += expected - found } else if found > expected { batchTotal += found - expected }
            }
            return queued.isEmpty ? nil : queued.removeFirst()
        }
        // Files already on the phone go first; ones stored only in iCloud wait until those are done,
        // so slow iCloud downloads don't hold the whole send up.
        func nextJob() async -> (item: Media, resource: PHAssetResource, name: String, iCloud: Bool)? {
            if let local = await nextLocal() { return (local.item, local.resource, local.name, false) }
            guard !deferred.isEmpty else { return nil }
            let later = deferred.removeFirst()
            return (later.item, later.resource, later.name, true)
        }
        // Several files at once, so one being prepared or checksummed never leaves the link (and iOS's progress) idle.
        try await withThrowingTaskGroup(of: Void.self) { group in
            // Cool mode: one at a time, for less heat and battery at the cost of speed.
            var inFlight = 0
            for _ in 0..<sendWidth {
                guard let job = await nextJob() else { break }
                inFlight += 1
                group.addTask { try await self.sendOne(job.resource, name: job.name, item: job.item, base: base, iCloud: job.iCloud) }
            }
            while inFlight > 0, try await group.next() != nil {
                inFlight -= 1
                // A file found to be in iCloud goes back on the later list, so check again after each finishes.
                while inFlight < sendWidth, let job = await nextJob() {
                    inFlight += 1
                    group.addTask { try await self.sendOne(job.resource, name: job.name, item: job.item, base: base, iCloud: job.iCloud) }
                }
            }
        }
    }

    /// Files in flight at once. Each one reads, fingerprints and then sends, so more of them keep the link busy.
    private static let parallelSends = 3
    /// Files this big are copied out of Photos and fingerprinted one at a time: several multi-GB videos at once
    /// filled 5 GB of the phone's temporary space and kept the processor busy enough for iOS to stop the app.
    private static let bigFile: Int64 = 300_000_000
    private var bigInFlight = 0

    /// Files in flight right now: fewer once the app is left, where iOS kills an app that uses too much processor time.
    private var sendWidth: Int {
        if UserDefaults.standard.bool(forKey: "coolMode") { return 1 }
        return UIApplication.shared.applicationState == .active ? Self.parallelSends : 1
    }

    /// Files found to be stored only in iCloud, sent after everything already on the phone.
    private var deferred: [(item: Media, resource: PHAssetResource, name: String)] = []
    /// iCloud downloads under way, shown next to the speed (which only counts bytes sent).
    @Published private(set) var iCloudDownloads = 0
    private struct StoredInICloud: Error {}

    private func sendOne(_ resource: PHAssetResource, name: String, item: Media, base: URL, iCloud: Bool = true) async throws {
        try Task.checkCancellation()
        // Wi-Fi only: wait for Wi-Fi to come back rather than stopping the send.
        while UserDefaults.standard.bool(forKey: "wifiOnly"), !onWiFi {
            status = "Waiting for Wi-Fi to carry on (Wi-Fi only is on in Settings)…"
            try await Task.sleep(nanoseconds: 5_000_000_000)
        }
        // Not on the quick first pass: thousands of iCloud-only photos skipped in a row redrew the screen for each one.
        if iCloud { status = "Preparing \(resource.originalFilename)" }
        let big = (Self.size(of: resource) ?? 0) > Self.bigFile
        if big {
            while bigInFlight > 0 { try await Task.sleep(nanoseconds: 1_000_000_000) }
            bigInFlight += 1
        }
        defer { if big { bigInFlight -= 1 } }
        do {
            try await Self.retrying("send \(resource.originalFilename)", forever: true,
                                    waiting: { [weak self] in self?.status = $0 }) {
                try await self.upload(resource, name: name, item: item, base: base, iCloud: iCloud)
            }
        } catch is StoredInICloud {
            deferred.append((item, resource, name))
            return // not done yet: it comes round again once the files on the phone are sent
        } catch let error as StopRun {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError {
            try Task.checkCancellation() // Stop cancels the request; that isn't a lost connection
            throw StopRun(message: "Lost the laptop: \(error.localizedDescription)")
        } catch {
            Diag.note("file failed \(resource.originalFilename): \(error)")
            failed[item.id] = error.localizedDescription
            lastError = "\(resource.originalFilename): \(error.localizedDescription)"
        }
        batchDone += 1
    }

    /// Bytes of finished files, plus bytes so far of each file still sending; bytesDone is their sum.
    private var bytesFinished: Int64 = 0
    private var bytesInFlight: [UUID: Int64] = [:]

    private func setSent(_ token: UUID, _ sent: Int64?) {
        guard bytesInFlight[token] != nil else { return } // a late update after the file finished
        bytesInFlight[token] = sent
        // Each change redraws the whole list; unthrottled, that kept the CPU busy enough for iOS to flag it.
        guard sent == nil || Date().timeIntervalSince(lastBytesPublish) > 0.25 else { return }
        lastBytesPublish = Date()
        bytesDone = bytesFinished + bytesInFlight.values.reduce(0, +)
    }
    private var lastBytesPublish = Date.distantPast

    private func upload(_ resource: PHAssetResource, name: String, item: Media, base: URL, iCloud: Bool = true) async throws {
        let base = baseURL ?? base // follows a switch between home network and Tailscale mid-send
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }

        // writeData hands back the stored bytes untouched, and fetches from iCloud when needed.
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = iCloud // first pass: only what's already on the phone
        let label = resource.originalFilename
        if iCloud { iCloudDownloads += 1 }
        defer { if iCloud { iCloudDownloads -= 1 } }
        Diag.note("read \(label) \(Self.size(of: resource) ?? -1)")
        options.progressHandler = { fraction in
            Task { @MainActor in Uploader.shared.status = "Downloading \(label) from iCloud: \(Int(fraction * 100))%" }
        }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: resource, toFile: file, options: options) { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        } catch where !iCloud {
            throw StoredInICloud() // tried again later, with iCloud downloads allowed
        }

        Diag.note("read done \(label)")
        let date = item.created ?? item.modified ?? Date()
        var components = URLComponents(url: base.appendingPathComponent("file"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "name", value: name),
            URLQueryItem(name: "month", value: item.month),
            URLQueryItem(name: "sha256", value: try await Self.sha256(of: file)),
            URLQueryItem(name: "mtime", value: String(date.timeIntervalSince1970)),
            URLQueryItem(name: "force", value: forceIds.contains(item.id) ? "true" : "false"),
        ]
        // URLComponents leaves "+" alone, and the server would read it as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: components.url!)
        request.httpMethod = "PUT"
        status = "Sending \(label)"
        // Counts bytes as they go, so a large video moves the bar instead of sitting at zero.
        let token = UUID()
        bytesInFlight[token] = 0
        defer { setSent(token, nil) }
        let (data, response) = try await session.upload(for: request, fromFile: file, delegate: SentBytes { sent in
            Task { @MainActor in Uploader.shared.setSent(token, sent) }
        })
        Diag.note("sent \(label)")
        try Self.check(response)
        let reply = try JSONDecoder().decode(PutReply.self, from: data)
        if reply.state == "holding" { laptopKeys.insert(reply.key) } else { desktopKeys.insert(reply.key) }
        if forceIds.contains(item.id), reply.state == "archive", !resendOutdatedNoted {
            // A receiver from before "send again" answers as it always did and stores nothing.
            resendOutdatedNoted = true
            Diag.note("resend: the laptop's receiver is out of date and didn't store the copy; update server.py and restart it")
            confirmStatus = "Nothing was stored: the receiver on the laptop is out of date. Update its server.py, restart it, then tap Send these again."
        }
        let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        bytesFinished += Int64(size ?? 0)
    }

    private static func check(_ response: URLResponse) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200: return
        case 403: throw StopRun(message: "The laptop refused this device. Is the iPhone signed in to your own tailnet?")
        case 507: throw StopRun(message: "The laptop's disk is nearly full. It frees up as files reach the desktop.")
        case 500...: throw StopRun(message: "The laptop reported an error (\(code)). Is the receiver running?")
        default: throw FileRejected(code: code) // e.g. a checksum mismatch: only this file failed
        }
    }

    private nonisolated static func sha256(of file: URL) async throws -> String {
        try await Task.detached {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hasher = SHA256()
            // Each chunk is released as it goes; without the pool a 7.6 GB video piled up in memory until iOS killed the app.
            while try autoreleasepool(invoking: {
                guard let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty else { return false }
                hasher.update(data: chunk)
                return true
            }) {}
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }.value
    }
}

private final class SentBytes: NSObject, URLSessionTaskDelegate {
    let onSent: @Sendable (Int64) -> Void
    init(_ onSent: @escaping @Sendable (Int64) -> Void) { self.onSent = onSent }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        onSent(totalBytesSent)
    }
}
