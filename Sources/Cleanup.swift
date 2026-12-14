import AVKit
import BackgroundTasks
import Photos
import PhotosUI
import SwiftUI
import Vision

/// Suggests clutter to delete: similar shots, screenshots already read into Notes, blurry photos,
/// very short videos and unpicked burst frames.
/// Everything runs on the phone, across the whole library. Anything not yet checksum-confirmed on the desktop is
/// set aside and only becomes a suggestion once it is. Once started, a run carries on after the app is left (iOS 26),
/// and its results are saved, so set-aside items move into suggestions by themselves as backups are confirmed.
@MainActor
final class Cleanup: ObservableObject {
    static let shared = Cleanup()

    /// Each group is ordered keeper first.
    @Published private(set) var similar: [[String]] = []
    @Published private(set) var screenshots: [String] = []
    @Published private(set) var shortVideos: [String] = []
    @Published private(set) var burstExtras: [String] = []
    /// Blurry photos with no sharper Live Photo frame to fall back on.
    @Published private(set) var blurry: [String] = []
    /// Blurry Live Photos → the time (seconds) of their sharpest frame.
    @Published private(set) var sharperFrames: [String: Double] = [:]
    @Published private(set) var savingFrames = false
    /// Sharpness already measured, so "Look again" doesn't redo the whole library. Photo id → score.
    private var sharpness: [String: Double] = [:]
    /// Saved results load in the background: they're large, and reading them first made the tab slow to open.
    private var loading: Task<Void, Never>?
    private nonisolated static var sharpnessURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("sharpness.json")
    }
    @Published private(set) var status: String?
    @Published private(set) var running = false
    @Published private(set) var scanned = false
    @Published private(set) var lastRun: Date?
    /// Set when iOS lets the run carry on outside the app.
    @Published private(set) var inBackground = false
    private(set) var sizes: [String: Int64] = [:]
    /// Why each similar set's keeper was picked ("sharpest", "eyes open"…), keyed by the keeper.
    @Published private(set) var bestReasons: [String: String] = [:]
    /// Photos in similar sets you chose to keep together: those sets stay out of Similar photos
    /// until a new look-alike joins them.
    @Published private(set) var keptSimilar: Set<String> = []
    private nonisolated static var keptURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("kept-similar.json")
    }

    func keepTogether(_ group: [String]) { keptSimilar.formUnion(group); saveKept() }
    func reviewAgain(_ group: [String]) { keptSimilar.subtract(group); saveKept() }
    private func saveKept() {
        refreshSummary(Uploader.shared)
        let snapshot = keptSimilar
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: Self.keptURL, options: .atomic) }
        }
    }
    private var task: Task<Void, Never>?
    private var continued: AnyObject? // BGContinuedProcessingTask, untyped because stored properties can't be availability-gated
    private var grace = UIBackgroundTaskIdentifier.invalid
    /// Where the run is: a stage, and how far through it. Turned into one progress figure that only goes up.
    private var stage = (stage: Stage.notes, done: 0, total: 1, text: "Getting ready…")
    private var units: Int64 = 0
    private static let totalUnits: Int64 = 10_000

    private enum Stage {
        case notes, sort, compare, blur, frames
        /// Each stage's share of the bar, out of 10,000.
        var range: (Int64, Int64) {
            switch self {
            case .notes: return (0, 0)
            case .sort: return (0, 1000)
            case .compare: return (1000, 6000)
            case .blur: return (6000, 9500)
            case .frames: return (9500, 9990)
            }
        }
    }
    private var lastTitle = Date.distantPast

    private struct Saved: Codable {
        var similar: [[String]]
        var screenshots: [String]
        var shortVideos: [String]
        var burstExtras: [String]
        var blurry: [String]
        var sharperFrames: [String: Double]
        var sizes: [String: Int64]
        var date: Date
        /// Why each similar set's keeper was picked, keyed by the keeper.
        var bestReasons: [String: String]?
    }
    private nonisolated static var savedURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("clutter.json")
    }

    private init() {
        loading = Task {
            let (saved, scores) = await Task.detached(priority: .userInitiated) { () -> (Saved?, [String: Double]) in
                (try? JSONDecoder().decode(Saved.self, from: Data(contentsOf: Self.savedURL)),
                 (try? JSONDecoder().decode([String: Double].self, from: Data(contentsOf: Self.sharpnessURL))) ?? [:])
            }.value
            sharpness = scores
            keptSimilar = await Task.detached(priority: .utility) {
                (try? JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: Self.keptURL))) ?? []
            }.value
            guard let saved else { return }
            (similar, screenshots, shortVideos, burstExtras, blurry, sharperFrames, sizes) =
                (saved.similar, saved.screenshots, saved.shortVideos, saved.burstExtras, saved.blurry, saved.sharperFrames, saved.sizes)
            bestReasons = saved.bestReasons ?? [:]
            lastRun = saved.date
            scanned = true
            refreshSummary(Uploader.shared)
        }
    }

    private func saveResults() {
        refreshSummary(Uploader.shared)
        let saved = Saved(similar: similar, screenshots: screenshots, shortVideos: shortVideos, burstExtras: burstExtras,
                          blurry: blurry, sharperFrames: sharperFrames, sizes: sizes, date: lastRun ?? Date(), bestReasons: bestReasons)
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(saved) { try? data.write(to: Self.savedURL, options: .atomic) }
        }
    }

    // MARK: Suggestions vs set aside

    /// Everything that looks like clutter, confirmed on the desktop or not. A similar set's keeper is never included.
    var candidates: Set<String> {
        Set(similar.flatMap { $0.dropFirst() } + screenshots + shortVideos + burstExtras + blurry)
    }
    /// What the screen shows, worked out off the main thread: across ~100,000 items, doing this on every
    /// redraw froze the app until iOS closed it.
    struct Summary: Sendable {
        var similar: [[String]] = []
        /// Similar sets you chose to keep, shown on their own so they can be looked at again.
        var similarKept: [[String]] = []
        var screenshots: [String] = []
        var blurry: [String] = []
        var shortVideos: [String] = []
        /// Backed-up videos over 200 MB, biggest first: a few of these free more space than thousands of photos.
        var largeVideos: [String] = []
        /// Backed-up screen recordings (iOS names them RPReplay_… or ScreenRecording_…).
        var screenRecordings: [String] = []
        var bursts: [String] = []
        /// Clutter still waiting to be sent or checked; it becomes a suggestion once confirmed on the desktop.
        var asideCount = 0
        var unsent: [String] = []
        /// Bytes each list would free, keyed by list; added up here rather than on every redraw.
        var bytes: [String: Int64] = [:]
    }
    @Published private(set) var summary = Summary()
    private var summaryGeneration = 0

    /// Call when the scan results or the backup state change.
    func refreshSummary(_ uploader: Uploader) {
        summaryGeneration += 1
        let generation = summaryGeneration
        // Only copies here (cheap); building sets of ~100,000 ids happens off the main thread.
        let (photos, videos, pending) = (uploader.deletablePhotos, uploader.deletableVideos, uploader.pendingIds)
        let (similar, screenshots, blurry, shortVideos, bursts, sizes) = (similar, screenshots, blurry, shortVideos, burstExtras, sizes)
        let keptSimilar = keptSimilar
        let library = uploader.media
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Summary in
                let backedUp = Set(photos).union(videos)
                let isKept = { (group: [String]) in group.allSatisfy(keptSimilar.contains) }
                let (keptSets, similar) = (similar.filter(isKept), similar.filter { !isKept($0) })
                let candidates = Set(similar.flatMap { $0.dropFirst() } + screenshots + shortVideos + bursts + blurry)
                let aside = candidates.subtracting(backedUp)
                var summary = Summary(
                    similar: similar.compactMap { group in
                        let kept = [group[0]] + group.dropFirst().filter(backedUp.contains)
                        return kept.count > 1 ? kept : nil
                    },
                    similarKept: keptSets.compactMap { group in
                        let kept = [group[0]] + group.dropFirst().filter(backedUp.contains)
                        return kept.count > 1 ? kept : nil
                    },
                    screenshots: screenshots.filter(backedUp.contains),
                    blurry: blurry.filter(backedUp.contains),
                    shortVideos: shortVideos.filter(backedUp.contains),
                    bursts: bursts.filter(backedUp.contains),
                    asideCount: aside.count,
                    unsent: aside.filter(pending.contains).sorted()
                )
                let total = { (ids: [String]) in ids.compactMap { sizes[$0] }.reduce(0, +) }
                let videoSet = Set(videos)
                let backedVideos = library.filter { videoSet.contains($0.id) }
                summary.largeVideos = backedVideos.filter { $0.size >= 200_000_000 }.sorted { $0.size > $1.size }.map(\.id)
                summary.screenRecordings = backedVideos.filter {
                    $0.filename.hasPrefix("RPReplay") || $0.filename.hasPrefix("ScreenRecording")
                }.sorted { $0.size > $1.size }.map(\.id)
                let videoSizes = Dictionary(backedVideos.map { ($0.id, $0.size) }, uniquingKeysWith: { a, _ in a })
                summary.bytes["largeVideos"] = summary.largeVideos.compactMap { videoSizes[$0] }.reduce(0, +)
                summary.bytes["screenRecordings"] = summary.screenRecordings.compactMap { videoSizes[$0] }.reduce(0, +)
                summary.bytes.merge([
                    "similar": total(summary.similar.flatMap { $0.dropFirst() }), "screenshots": total(summary.screenshots),
                    "blurry": total(summary.blurry), "shortVideos": total(summary.shortVideos), "bursts": total(summary.bursts),
                ]) { a, _ in a }
                return summary
            }.value
            if generation == summaryGeneration { summary = result }
        }
    }

    // MARK: Running

    /// Battery is fine to use when asked: this only stops when the phone is low, unless it's plugged in.
    private func pauseReason() -> String? {
        if Task.isCancelled { return "Paused. Tap Look again to carry on where it stopped." }
        let device = UIDevice.current
        guard device.batteryState != .charging, device.batteryState != .full else { return nil }
        if device.batteryLevel >= 0, device.batteryLevel < 0.2 { return "Paused to save battery (under 20%). Plug in or tap Look again to carry on." }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return "Paused because Low Power Mode is on. Tap Look again to carry on anyway." }
        return nil
    }

    func stop() { task?.cancel() }

    func scan(_ uploader: Uploader) {
        guard !running else { return }
        running = true
        let loaded = loading
        let library = uploader.media // a copy is cheap; going through ~100,000 items isn't, so that's off the main thread
        units = 0
        stage = (.sort, 0, 1, "Getting ready…")
        Diag.note("clutter: start, \(library.count) items")
        beginBackground()
        task = Task {
            let (sizeSnapshot, everything) = await Task.detached(priority: .utility) {
                (Dictionary(library.map { ($0.id, $0.size) }, uniquingKeysWith: { first, _ in first }), Set(library.map(\.id)))
            }.value
            sizes = sizeSnapshot
            await loaded?.value // saved blur scores, so finished photos aren't measured again
            // iOS ends, and marks failed, a background run whose progress stops moving, and some steps
            // (one screenshot through Apple's model, sorting 100,000 items) take a while. So it moves every few seconds.
            let heartbeat = Task {
                while !Task.isCancelled {
                    if stage.stage == .notes {
                        let notes = NotesStore.shared
                        stage.done = notes.readDone
                        stage.total = max(notes.readTotal, 1)
                        stage.text = notes.readTotal == 0 ? "Checking for new screenshots…" : "Reading screenshots: \(notes.readDone) of \(notes.readTotal)"
                    }
                    report()
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
            }
            defer { heartbeat.cancel(); finish() }
            // Notes are no longer made here: running Apple's model in the background got the run, and sends, stopped by iOS.
            // Screenshots already read into Notes are still suggested.

            status = "Sorting \(everything.count) items…"
            progress(.sort, 0, 1, "Sorting \(everything.count) items…")
            let readScreenshots = NotesStore.shared.readScreenshots
            let found = await Task.detached(priority: .utility) { Self.categorise(everything, readScreenshots: readScreenshots) }.value
            (screenshots, shortVideos, burstExtras) = (found.screenshots, found.shortVideos, found.bursts)
            let previousBlurry = blurry
            let keepBlurry = await Task.detached(priority: .utility) { previousBlurry.filter(Set(found.photos).contains) }.value
            lastRun = Date()
            scanned = true
            saveResults()

            // Comparing pictures is the slow part, so it only runs on photos taken within a minute of each other.
            // Runs already compared are kept on disk, so a run iOS ends carries on where it stopped
            // instead of starting the comparing again from the first photo.
            // Blur first: comparing similar shots takes much longer, and runs that iOS cut short during it
            // never got as far as blur, which left Blurry photos empty.
            blurry = keepBlurry
            await findBlurry(found.photos)
            saveResults()
            if let reason = pauseReason() { status = reason; return }
            var compared = await Task.detached(priority: .utility) { Self.loadCompared() }.value
            let comparedSoFar = compared
            let before = await Task.detached(priority: .utility) { found.runs.filter { comparedSoFar[Self.key($0)] != nil }.count }.value
            Diag.note("clutter: comparing, \(before) of \(found.runs.count) done before")
            var groups: [[String]] = []
            var reasons: [String: String] = [:]
            var sinceSave = 0
            for (index, run) in found.runs.enumerated() {
                await BackgroundJob.giveWayToSending()
                // Runs compared before are only looked up, with no waiting in between: thousands of them in a row
                // held the main thread long enough for iOS to kill the app. Let the screen draw every so often.
                if index % 100 == 0 { await Task.yield() }
                if let reason = pauseReason() {
                    status = reason
                    Diag.note("clutter: paused comparing at \(index) of \(found.runs.count): \(reason)")
                    let snapshot = compared
                    await Task.detached(priority: .utility) { Self.saveCompared(snapshot) }.value
                    return
                }
                if index % 20 == 0 { progress(.compare, index, found.runs.count, "Comparing photos: \(index) of \(found.runs.count)") }
                if let saved = compared[Self.key(run)] {
                    groups += saved.groups
                    reasons.merge(saved.reasons) { a, _ in a }
                    continue
                }
                let result = await Task.detached(priority: .utility) { Self.group(run, sizes: sizeSnapshot) }.value
                compared[Self.key(run)] = result
                groups += result.groups
                reasons.merge(result.reasons) { a, _ in a }
                sinceSave += 1
                if sinceSave >= 25 {
                    sinceSave = 0
                    let snapshot = compared
                    Task.detached(priority: .utility) { Self.saveCompared(snapshot) }
                }
            }
            let allCompared = compared
            await Task.detached(priority: .utility) {
                let current = Set(found.runs.map(Self.key))
                Self.saveCompared(allCompared.filter { current.contains($0.key) }) // runs since changed or deleted drop out
            }.value
            similar = groups
            bestReasons = reasons
            blurry = keepBlurry
            saveResults()
            await findBlurry(found.photos)
            saveResults()
            if status == nil || status?.hasPrefix("Checking") == true { status = nil }
            Diag.note("clutter: done")
        }
    }

    private func finish() {
        running = false
        inBackground = false
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = task.progress.totalUnitCount
            task.setTaskCompleted(success: true)
        }
        #endif
        continued = nil
        if grace != .invalid { UIApplication.shared.endBackgroundTask(grace); grace = .invalid }
    }

    /// Asks iOS to keep the run going after the app is left, with progress on the Lock Screen and Dynamic Island.
    private func beginBackground() {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            // Under the send prefix, which project.yml already permits; registered per run because iOS throws if an ID has no handler.
            let id = "\(Uploader.sendTaskId).clean-\(UUID().uuidString)"
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
                Task { @MainActor in Cleanup.shared.attach(task as! BGContinuedProcessingTask) }
            }
            if registered {
                let request = BGContinuedProcessingTaskRequest(identifier: id, title: "Looking for clutter", subtitle: "Getting ready…")
                request.strategy = .fail
                do { try BGTaskScheduler.shared.submit(request) } catch { Diag.note("clutter: background refused \(error)") }
            }
        }
        #endif
        // Before iOS 26, about 30 seconds after leaving the app; the run then pauses and "Look again" carries on.
        grace = UIApplication.shared.beginBackgroundTask {
            // Handed back at once, not from a task: late, iOS kills the app.
            let cleanup = Cleanup.shared
            if cleanup.grace != .invalid { UIApplication.shared.endBackgroundTask(cleanup.grace); cleanup.grace = .invalid }
            if cleanup.continued == nil { cleanup.task?.cancel() }
        }
    }

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    private func attach(_ task: BGContinuedProcessingTask) {
        guard running else { task.setTaskCompleted(success: true); return }
        continued = task
        inBackground = true
        task.expirationHandler = {
            Diag.note("clutter: iOS ended the background run")
            UserDefaults.standard.set(true, forKey: "clutterInterrupted")
            Task { @MainActor in Cleanup.shared.task?.cancel() }
        }
        report()
    }
    #endif

    private func progress(_ stage: Stage, _ done: Int, _ total: Int, _ text: String) {
        self.stage = (stage, done, max(total, 1), text)
        report()
    }

    /// Sends progress to iOS. It never goes backwards, and moves at least a little each time, up to the end of the stage.
    private func report() {
        let (start, end) = stage.stage.range
        let target = start + (end - start) * Int64(min(stage.done, stage.total)) / Int64(stage.total)
        units = min(max(target, units + 1), max(end - 1, units))
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.totalUnitCount = Self.totalUnits
            task.progress.completedUnitCount = units
            if Date().timeIntervalSince(lastTitle) > 1 {
                lastTitle = Date()
                task.updateTitle("Looking for clutter", subtitle: stage.text)
            }
        }
        #endif
    }

    /// Drops suggestions for items no longer on the phone.
    /// Drops deleted photos from the lists. Given what was deleted (a few), not what's left (~100,000):
    /// building that set on the main thread after every delete froze the screen.
    func prune(removed: Set<String>) {
        guard !removed.isEmpty else { return }
        let keep = { (id: String) in !removed.contains(id) }
        similar = similar.map { $0.filter(keep) }.filter { $0.count > 1 }
        screenshots = screenshots.filter(keep)
        shortVideos = shortVideos.filter(keep)
        burstExtras = burstExtras.filter(keep)
        blurry = blurry.filter(keep)
        sharperFrames = sharperFrames.filter { keep($0.key) }
        saveResults()
    }

    /// iOS ended the last run early (it does, sometimes, for no reason it gives): carry on when the app is back.
    func resumeIfInterrupted() {
        guard UserDefaults.standard.bool(forKey: "clutterInterrupted"), !running else { return }
        UserDefaults.standard.set(false, forKey: "clutterInterrupted")
        Diag.note("clutter: carrying on after iOS ended the last run")
        scan(Uploader.shared)
    }

    // MARK: Blurry photos

    // shortcut: fixed limits tuned by eye on a few photos; make them settings if they flag too much or too little.
    private nonisolated static let blurLimit = 45.0
    /// A Live Photo frame must be this much sharper than the photo to be worth saving instead.
    private nonisolated static let frameGain = 1.4

    /// Measures every photo not measured before; blurry Live Photos get their frames checked for a sharper one.
    private func findBlurry(_ photos: [String]) async {
        let todo = photos.filter { sharpness[$0] == nil }
        for (index, id) in todo.enumerated() {
            if let reason = pauseReason() {
                status = reason
                Diag.note("clutter: paused checking blur: \(reason)")
                break
            }
            // Counted across the whole library, so a run that carries on doesn't look like it started again at 0.
            let measured = photos.count - todo.count + index
            if index % 50 == 0 { status = "Checking for blur: \(measured) of \(photos.count) photos" }
            progress(.blur, measured, photos.count, "Checking for blur: \(measured) of \(photos.count) photos")
            guard let score = await Task.detached(priority: .utility, operation: { Self.photoSharpness(id) }).value else { continue }
            sharpness[id] = score
            if index % 200 == 199 { saveSharpness() }
        }
        saveSharpness()
        // Every photo measured so far counts, even if this run was paused: a pause used to leave the list empty,
        // because the frame check below stopped early and its (empty) result replaced the earlier one.
        var blurry: [String] = []
        let blurred = photos.filter { (sharpness[$0] ?? .infinity) < Self.blurLimit }
        var paused = false
        for (index, id) in blurred.enumerated() {
            guard let score = sharpness[id] else { continue }
            if sharperFrames[id] != nil { continue }
            if paused || pauseReason() != nil {
                paused = true
                blurry.append(id) // frames checked next time; listed as blurry meanwhile
                continue
            }
            progress(.frames, index, blurred.count, "Looking for sharper Live Photo frames: \(index) of \(blurred.count)")
            if let frame = await Self.bestLiveFrame(id), frame.score >= max(Self.blurLimit, score * Self.frameGain) {
                sharperFrames[id] = frame.time
            } else {
                blurry.append(id)
            }
        }
        self.blurry = blurry
        Diag.note("clutter: \(sharpness.count) photos measured for blur, \(blurry.count) blurry, \(sharperFrames.count) with a sharper Live Photo frame")
    }

    private func saveSharpness() {
        let snapshot = sharpness
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: Self.sharpnessURL, options: .atomic) }
        }
    }

    /// Saves each sharper frame as a new photo (same date and place), then offers the blurry originals for deletion.
    func saveSharperFrames() {
        guard !savingFrames else { return }
        savingFrames = true
        let frames = sharperFrames
        Task {
            var saved = 0
            for (id, time) in frames {
                status = "Saving sharper frames: \(saved) of \(frames.count)"
                if await Self.saveFrame(id, at: time) {
                    saved += 1
                    sharperFrames[id] = nil
                    blurry.append(id)
                }
            }
            status = saved == frames.count ? nil : "Saved \(saved) of \(frames.count) frames. The rest couldn't be read from this phone."
            savingFrames = false
        }
    }

    /// Variance of the Laplacian on a small grey copy: low means few sharp edges.
    nonisolated static func sharpness(of image: CGImage) -> Double {
        let width = 384
        let height = max(64, min(1024, width * image.height / max(image.width, 1)))
        var pixels = [UInt8](repeating: 0, count: width * height)
        return pixels.withUnsafeMutableBytes { buffer -> Double in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return .infinity }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let p = buffer.bindMemory(to: UInt8.self)
            var sum = 0.0, squares = 0.0
            for y in 1..<(height - 1) {
                for x in 1..<(width - 1) {
                    let i = y * width + x
                    let value = 4 * Double(p[i]) - Double(p[i - 1]) - Double(p[i + 1]) - Double(p[i - width]) - Double(p[i + width])
                    sum += value
                    squares += value * value
                }
            }
            let count = Double((width - 2) * (height - 2))
            return squares / count - (sum / count) * (sum / count)
        }
    }

    private nonisolated static func photoSharpness(_ id: String) -> Double? {
        autoreleasepool {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = false // iCloud-only photos are measured once they're on the phone
            var image: CGImage?
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 1024, height: 1024), contentMode: .aspectFit, options: options) { result, _ in
                image = result?.cgImage
            }
            return image.map(sharpness(of:))
        }
    }

    /// Copies a Live Photo's video to tmp; the caller removes it.
    private nonisolated static func liveVideo(_ asset: PHAsset) async -> URL? {
        guard asset.mediaSubtypes.contains(.photoLive),
              let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .pairedVideo }) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = false
        do { try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) } catch { return nil }
        return url
    }

    private nonisolated static func bestLiveFrame(_ id: String) async -> (time: Double, score: Double)? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject, let url = await liveVideo(asset) else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }
        let video = AVURLAsset(url: url)
        guard let duration = try? await video.load(.duration), duration.seconds > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: video)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = CGSize(width: 1024, height: 1024)
        var best: (time: Double, score: Double)?
        for step in 0..<12 {
            let seconds = duration.seconds * Double(step) / 11
            guard let frame = try? generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil) else { continue }
            let score = sharpness(of: frame)
            if score > (best?.score ?? -1) { best = (seconds, score) }
        }
        return best
    }

    private nonisolated static func saveFrame(_ id: String, at seconds: Double) async -> Bool {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject, let url = await liveVideo(asset) else { return false }
        defer { try? FileManager.default.removeItem(at: url) }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        guard let frame = try? generator.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil) else { return false }
        let image = UIImage(cgImage: frame)
        let (created, location) = (asset.creationDate, asset.location)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetChangeRequest.creationRequestForAsset(from: image)
                request.creationDate = created
                request.location = location
            }
            return true
        } catch {
            return false
        }
    }

    private struct Found: Sendable {
        var photos: [String] = []
        var screenshots: [String] = []
        var shortVideos: [String] = []
        var bursts: [String] = []
        var runs: [[String]] = []
    }

    private nonisolated static func categorise(_ library: Set<String>, readScreenshots: Set<String>) -> Found {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = false
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        var found = Found()
        var run: [String] = []
        var lastDate: Date?
        PHAsset.fetchAssets(with: options).enumerateObjects { asset, _, _ in
            let id = asset.localIdentifier
            guard library.contains(id) else { return }
            if asset.mediaType == .video {
                if asset.duration < 2 { found.shortVideos.append(id) }
                return
            }
            guard asset.mediaType == .image else { return }
            if asset.mediaSubtypes.contains(.photoScreenshot) {
                // Only once its text has been read: anything worth keeping is then in Notes.
                if readScreenshots.contains(id) { found.screenshots.append(id) }
                return
            }
            if asset.burstIdentifier != nil, asset.burstSelectionTypes.isEmpty {
                found.bursts.append(id)
                return
            }
            found.photos.append(id)
            if let lastDate, let date = asset.creationDate, date.timeIntervalSince(lastDate) <= 60 {
                run.append(id)
            } else {
                if run.count > 1 { found.runs.append(run) }
                run = [id]
            }
            lastDate = asset.creationDate
        }
        if run.count > 1 { found.runs.append(run) }
        return found
    }

    // MARK: Compared runs, kept between runs

    private nonisolated static var comparedURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("compared-2.json") // 2: groups now ranked by quality, with reasons
    }
    /// A run is the same run while it starts on the same photo and has the same photos in it.
    private nonisolated static func key(_ run: [String]) -> String { "\(run.first ?? "")|\(run.count)|\(run.last ?? "")" }
    struct Ranked: Codable, Sendable {
        var groups: [[String]]
        var reasons: [String: String]
    }
    private nonisolated static func loadCompared() -> [String: Ranked] {
        (try? JSONDecoder().decode([String: Ranked].self, from: Data(contentsOf: comparedURL))) ?? [:]
    }
    private nonisolated static func saveCompared(_ compared: [String: Ranked]) {
        if let data = try? JSONEncoder().encode(compared) { try? data.write(to: comparedURL, options: .atomic) }
    }

    /// Splits photos taken close together into groups that look alike, keeper first.
    private nonisolated static func group(_ run: [String], sizes: [String: Int64]) -> Ranked {
        var groups: [[String]] = []
        var current: [String] = []
        var previous: VNFeaturePrintObservation?
        for id in run {
            let print = featurePrint(id)
            var distance: Float = .infinity
            if let print, let previous { try? previous.computeDistance(&distance, to: print) }
            // shortcut: one fixed threshold, tuned by eye; make it a setting if it groups too much or too little.
            if distance < 0.45 {
                current.append(id)
            } else {
                if current.count > 1 { groups.append(current) }
                current = [id]
            }
            previous = print
        }
        if current.count > 1 { groups.append(current) }
        var reasons: [String: String] = [:]
        let ranked = groups.map { group -> [String] in
            let (order, reason) = rank(group, sizes: sizes)
            reasons[order[0]] = reason
            return order
        }
        return Ranked(groups: ranked, reasons: reasons)
    }

    // MARK: Picking the best of a similar set

    private struct Quality {
        var favourite = false
        /// Worst face in the shot (0 to 1): a group photo is only as good as its blinking person. nil: no faces.
        var faces: Double?
        /// Apple's overall look score (-1 to 1, iOS 18 and later), lowered for accidental shots.
        var look: Double?
        var sharpness = 0.0
        var size: Int64 = 0
    }

    /// Keeper first, then the rest. Favourite, then faces, then overall look, then sharpness, then file size:
    /// each step only keeps photos close to its best, and the step that settles it is the reason shown.
    private nonisolated static func rank(_ group: [String], sizes: [String: Int64]) -> ([String], String) {
        var quality: [String: Quality] = [:]
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: group, options: nil)
        assets.enumerateObjects { asset, _, _ in
            var q = measure(asset)
            q.size = sizes[asset.localIdentifier] ?? 0
            quality[asset.localIdentifier] = q
        }
        var left = group.filter { quality[$0] != nil }
        guard left.count > 1 else { return (group, "biggest file") }
        func narrow(_ value: (Quality) -> Double?, within margin: Double) -> Bool {
            let values = left.compactMap { id in value(quality[id]!).map { (id, $0) } }
            guard values.count == left.count, let best = values.map(\.1).max() else { return false }
            let kept = values.filter { $0.1 >= best - margin }.map(\.0)
            let narrowed = kept.count < left.count
            left = kept
            return narrowed && kept.count == 1
        }
        var reason = "biggest file"
        if narrow({ $0.favourite ? 1 : 0 }, within: 0.5) { reason = "favourite" }
        else if narrow({ $0.faces }, within: 0.08) { reason = "best faces" }
        else if narrow({ $0.look }, within: 0.1) { reason = "best looking" }
        else if narrow({ q in q.sharpness > 0 ? log(q.sharpness) : nil }, within: 0.15) { reason = "sharpest" }
        let keeper = left.max { (quality[$0]?.size ?? 0) < (quality[$1]?.size ?? 0) } ?? group[0]
        let rest = group.filter { $0 != keeper }.sorted { (quality[$0]?.size ?? 0) > (quality[$1]?.size ?? 0) }
        return ([keeper] + rest, reason)
    }

    private nonisolated static func measure(_ asset: PHAsset) -> Quality {
        autoreleasepool {
            var q = Quality(favourite: asset.isFavorite)
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false
            var image: CGImage?
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 768, height: 768), contentMode: .aspectFit, options: options) { result, _ in
                image = result?.cgImage
            }
            guard let image else { return q }
            q.sharpness = sharpness(of: image)
            let handler = VNImageRequestHandler(cgImage: image)
            let faces = VNDetectFaceCaptureQualityRequest()
            try? handler.perform([faces])
            let scores = (faces.results ?? []).compactMap { $0.faceCaptureQuality.map(Double.init) }
            q.faces = scores.min()
            if #available(iOS 18.0, *) { q.look = lookScore(image) }
            return q
        }
    }

    @available(iOS 18.0, *)
    private nonisolated static func lookScore(_ image: CGImage) -> Double? {
        let request = VNCalculateImageAestheticsScoresRequest()
        try? VNImageRequestHandler(cgImage: image).perform([request])
        guard let result = request.results?.first as? VNImageAestheticsScoresObservation else { return nil }
        return Double(result.overallScore) - (result.isUtility ? 1 : 0)
    }

    private nonisolated static func featurePrint(_ id: String) -> VNFeaturePrintObservation? {
        autoreleasepool {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.deliveryMode = .fastFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false // the phone's own preview is enough to compare
            var image: CGImage?
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 360, height: 360), contentMode: .aspectFit, options: options) { result, _ in
                image = result?.cgImage
            }
            guard let image else { return nil }
            let request = VNGenerateImageFeaturePrintRequest()
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return request.results?.first as? VNFeaturePrintObservation
        }
    }
}

struct CleanupTab: View {
    @ObservedObject var uploader: Uploader
    @ObservedObject private var cleanup = Cleanup.shared
    @ObservedObject private var notes = NotesStore.shared
    @ObservedObject private var topics = TopicSorter.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink { NotesView() } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Notes from screenshots", systemImage: "note.text")
                            Text(notes.status ?? "\(notes.notes.filter { !$0.done }.count) open · tasks, ideas and things to read")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink { TopicsView(uploader: uploader) } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Screenshots by topic", systemImage: "square.grid.2x2")
                            Text(topics.status ?? "Games, trading ideas, and screenshots that are probably safe to delete")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    if cleanup.running {
                        Button("Stop looking", role: .destructive) { cleanup.stop() }
                    } else {
                        Button(cleanup.scanned ? "Look again" : "Look for clutter") { cleanup.scan(uploader) }
                            .disabled(uploader.media.isEmpty)
                    }
                    if let status = cleanup.status ?? notes.status { Text(status).foregroundStyle(.secondary) }
                    if cleanup.inBackground { Text("Carries on if you leave the app. Progress shows on the Lock Screen.").font(.caption).foregroundStyle(.secondary) }
                    if let last = cleanup.lastRun, !cleanup.running {
                        Text("Last looked \(last.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Looks through the whole library on battery too, pausing only when the battery is under 20% or Low Power Mode is on. It keeps going after you leave the app. Only items confirmed on the desktop are suggested, and you choose what goes.")
                }
                Section {
                    if uploader.confirming {
                        Button("Stop checking", role: .destructive) { uploader.stopConfirming() }
                    } else {
                        Button("Check older backups (\(uploader.unconfirmedCount) not confirmed)") { uploader.confirmArchive() }
                            .disabled(uploader.unconfirmedCount == 0 || uploader.running)
                    }
                    if let status = uploader.confirmStatus { Text(status).foregroundStyle(.secondary) }
                    if !uploader.confirming, uploader.unconfirmedCount > 0 {
                        Button("Send these \(uploader.unconfirmedCount) again") { uploader.resendUnconfirmed() }
                            .disabled(uploader.running)
                    }
                    if !uploader.missingParts.isEmpty, !uploader.confirming {
                        Button("Send missing files of \(uploader.missingParts.count) items") {
                            uploader.sendMissingParts(ids: Set(uploader.missingParts))
                        }
                        .disabled(uploader.running)
                    }
                    if !uploader.confirming, uploader.confirmStatus?.contains("before") == true {
                        Button("Check all again") { uploader.checkAllAgain() }
                            .disabled(uploader.running)
                    }
                } header: {
                    Text("Older backups")
                } footer: {
                    Text("These were already on the desktop before PhotoDrop, matched only by name and size. Checking compares checksums without sending anything again; matches can then be deleted. The number counts every item not confirmed yet, including ones already checked that came out different from the desktop copy or are only in iCloud, so it won't reach zero by checking again: the line above says how many are which. Send these again sends the phone's own copies so the desktop gets verified ones; a file already there with the same name is kept.")
                }
                if cleanup.scanned {
                    let summary = cleanup.summary
                    let unsent = summary.unsent
                    if summary.asideCount > 0 {
                        Section {
                            LabeledContent("Waiting to be sent", value: "\(unsent.count)")
                            LabeledContent("Waiting for a checksum check", value: "\(summary.asideCount - unsent.count)")
                            if !unsent.isEmpty {
                                Button("Send \(unsent.count) to the laptop now") { uploader.start(ids: Set(unsent)) }
                                    .disabled(uploader.running)
                            }
                        } header: {
                            Text("Waiting for backup: \(summary.asideCount) items")
                        } footer: {
                            Text("Clutter PhotoDrop found (similar shots, blurry photos, screenshots...) that it won't suggest deleting yet, because the desktop doesn't have a confirmed copy. Each moves to Suggestions by itself once it's sent and confirmed, or, for photos already on the desktop before PhotoDrop, once the older-backups check confirms it.")
                        }
                    }
                    Section("Suggestions") {
                        link("Similar photos", summary.similarKept.isEmpty ? "Best of each set is labelled" : "\(summary.similarKept.count) kept sets at the end",
                             groups: summary.similar + summary.similarKept, grouped: true, bytes: summary.bytes["similar"], mode: .review,
                             counted: summary.similar)
                        link("Screenshots already read", "Anything worth keeping is in Notes", groups: [summary.screenshots], grouped: false, bytes: summary.bytes["screenshots"])
                        link("Blurry photos", "No sharper Live Photo frame", groups: [summary.blurry], grouped: false, bytes: summary.bytes["blurry"])
                        if !cleanup.sharperFrames.isEmpty {
                            Button(cleanup.savingFrames ? "Saving sharper frames…" : "Save sharper frames for \(cleanup.sharperFrames.count) blurry Live Photos") {
                                cleanup.saveSharperFrames()
                            }
                            .disabled(cleanup.savingFrames)
                        }
                        link("Videos under 2 seconds", "Usually accidental", groups: [summary.shortVideos], grouped: false, bytes: summary.bytes["shortVideos"])
                        link("Large videos", "Over 200 MB, biggest first", groups: [summary.largeVideos], grouped: false, bytes: summary.bytes["largeVideos"])
                        link("Screen recordings", "Biggest first", groups: [summary.screenRecordings], grouped: false, bytes: summary.bytes["screenRecordings"])
                        link("Unpicked burst photos", "The burst's chosen photo stays", groups: [summary.bursts], grouped: false, bytes: summary.bytes["bursts"])
                    }
                }
                if let message = uploader.deleteMessage {
                    Section { Text(message) }
                }
                if !uploader.deletablePhotos.isEmpty || !uploader.deletableVideos.isEmpty {
                    Section {
                        DeleteButtons(uploader: uploader)
                    } header: {
                        Text("Everything already on the desktop")
                    } footer: {
                        Text(DeleteButtons.warning(uploader))
                    }
                }
            }
            .navigationTitle("Clean up")
            .onAppear { cleanup.refreshSummary(uploader) }
            .onChange(of: uploader.counts) { _ in cleanup.refreshSummary(uploader) }
        }
    }

    private func link(_ title: String, _ detail: String?, groups: [[String]], grouped: Bool, bytes: Int64?, mode: PickView.SimilarMode? = nil,
                      counted: [[String]]? = nil) -> some View {
        let counting = counted ?? groups
        let count = grouped ? counting.reduce(0) { $0 + max($1.count - 1, 0) } : counting.reduce(0) { $0 + $1.count }
        let bytes = bytes ?? 0
        return NavigationLink {
            PickView(uploader: uploader, title: title, groups: groups, grouped: grouped, mode: mode)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text("\(count) items · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))\(detail.map { " · \($0)" } ?? "")")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(groups.isEmpty || groups.allSatisfy(\.isEmpty))
    }
}

struct PickView: View {
    @ObservedObject var uploader: Uploader
    let title: String
    let groups: [[String]]
    /// Grouped: the first of each group is the suggested keeper.
    let grouped: Bool
    enum SimilarMode { case review }
    /// Similar sets: Keep all moves a set to the end of the list, where it can still be reviewed.
    var mode: SimilarMode? = nil
    /// Not observed: the clutter check publishes progress every few seconds, and each redraw of thousands of sets
    /// made scrolling lag. Only the kept list is followed, below.
    private var cleanup: Cleanup { Cleanup.shared }
    @State private var kept: Set<String> = []
    /// The sets in display order, worked out only when the order, dates or kept sets change, not on every tap.
    @State private var ordered: [[String]] = []
    /// Where the kept sets start in `ordered`, worked out with it.
    @State private var keptStart = Int.max
    /// When each set was taken, by its first photo.
    @State private var dates: [String: Date] = [:]

    private func isKept(_ group: [String]) -> Bool { mode == .review && group.allSatisfy(kept.contains) }
    enum Order: String, CaseIterable { case newest = "Newest first", oldest = "Oldest first", biggest = "Most space" }
    @AppStorage("similarOrder") private var order: Order = .newest
    enum Kind: String, CaseIterable { case all = "All sets", people = "With people", scenery = "No people (scenery)" }
    @AppStorage("similarKind") private var kind: Kind = .all
    /// Whether each set (by its first photo) has people in it, worked out once with Vision and saved.
    @State private var people: [String: Bool] = [:]
    @State private var peopleProgress: (done: Int, total: Int)?

    private nonisolated static var peopleURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("people-sets.json")
    }

    /// People in the photo: a body or a face, found on a small copy so it's quick.
    /// nil when the picture couldn't be had in time: not saved, so it's checked again next time.
    private nonisolated static func hasPeople(_ id: String) -> Bool? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .fastFormat
        options.isNetworkAccessAllowed = false
        let lock = NSLock()
        var image: CGImage?
        let done = DispatchSemaphore(value: 0)
        // Asked with a time limit: after the app has been away, iOS sometimes never answers, which left
        // "Looking for people" stuck at 0.
        let request = PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 512, height: 512), contentMode: .aspectFit, options: options) { result, _ in
            lock.lock(); image = result?.cgImage; lock.unlock()
            done.signal()
        }
        if done.wait(timeout: .now() + 5) == .timedOut {
            PHImageManager.default().cancelImageRequest(request)
            return nil
        }
        lock.lock(); let picture = image; lock.unlock()
        guard let image = picture else { return nil }
        let bodies = VNDetectHumanRectanglesRequest()
        let faces = VNDetectFaceRectanglesRequest()
        try? VNImageRequestHandler(cgImage: image).perform([bodies, faces])
        let body = (bodies.results ?? []).contains { $0.confidence > 0.5 }
        return body || !(faces.results ?? []).isEmpty
    }

    /// Checks the sets not checked before, in the background, a batch at a time so the list fills in as it goes.
    private func checkPeople() async {
        if people.isEmpty {
            people = await Task.detached(priority: .utility) {
                (try? JSONDecoder().decode([String: Bool].self, from: Data(contentsOf: Self.peopleURL))) ?? [:]
            }.value
            reorder()
        }
        let missing = groups.compactMap(\.first).filter { people[$0] == nil }
        guard !missing.isEmpty else { peopleProgress = nil; return }
        for start in stride(from: 0, to: missing.count, by: 40) {
            if Task.isCancelled { break }
            peopleProgress = (start, missing.count)
            let chunk = Array(missing[start..<min(start + 40, missing.count)])
            let found = await Task.detached(priority: .utility) {
                Dictionary(uniqueKeysWithValues: chunk.compactMap { id in Self.hasPeople(id).map { (id, $0) } })
            }.value
            people.merge(found) { $1 }
            reorder()
            let snapshot = people
            Task.detached(priority: .utility) { try? JSONEncoder().encode(snapshot).write(to: Self.peopleURL, options: .atomic) }
        }
        peopleProgress = nil
    }

    private func sorted(_ sets: [[String]]) -> [[String]] {
        switch order {
        case .newest: return sets.sorted { (dates[$0[0]] ?? .distantPast) > (dates[$1[0]] ?? .distantPast) }
        case .oldest: return sets.sorted { (dates[$0[0]] ?? .distantFuture) < (dates[$1[0]] ?? .distantFuture) }
        case .biggest:
            let sizes = cleanup.sizes
            let freed = { (set: [String]) in set.dropFirst().compactMap { sizes[$0] }.reduce(0, +) }
            return sets.sorted { freed($0) > freed($1) }
        }
    }

    /// Kept sets last, so the ones still to decide on come first; each part in the chosen order.
    private func reorder() {
        guard mode == .review else { ordered = groups; keptStart = groups.count; return }
        // With people / no people: sets not checked yet are left out until they are.
        let base = kind == .all ? groups : groups.filter { set in
            set.first.flatMap { people[$0] }.map { $0 == (kind == .people) } ?? false
        }
        let open = sorted(base.filter { !isKept($0) })
        ordered = open + sorted(base.filter(isKept))
        keptStart = open.count
    }
    private var shown: [[String]] { ordered.isEmpty && kind == .all ? groups : ordered }
    /// Nothing is marked until you mark it.
    @State private var chosen: Set<String> = []
    @State private var viewing: Viewing?
    @State private var confirming = false
    /// Extras that are exact copies of their group's keeper: same pixel size and same file size.
    @State private var duplicates: Set<String> = []

    private struct Viewing: Identifiable { let id: String }

    private func keepBest(_ group: [String]) { chosen.formUnion(group.dropFirst()) }
    private func isKeptBest(_ group: [String]) -> Bool { group.count > 1 && chosen.isSuperset(of: group.dropFirst()) && !chosen.contains(group[0]) }

    private nonisolated static func findDuplicates(_ groups: [[String]], sizes: [String: Int64]) -> Set<String> {
        var found = Set<String>()
        for group in groups where group.count > 1 {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: group, options: nil)
            var dims: [String: (Int, Int)] = [:]
            assets.enumerateObjects { asset, _, _ in dims[asset.localIdentifier] = (asset.pixelWidth, asset.pixelHeight) }
            guard let keeper = dims[group[0]], let keeperSize = sizes[group[0]], keeperSize > 0 else { continue }
            for id in group.dropFirst() where dims[id].map({ $0 == keeper }) == true && sizes[id] == keeperSize {
                found.insert(id)
            }
        }
        return found
    }

    // Split into small pieces: as one expression it was too much for the compiler to type-check.
    @ViewBuilder private func header(_ group: [String], kept: Bool) -> some View {
        let copies = group.dropFirst().filter(duplicates.contains).count
        let copyText = copies > 0 ? " · \(copies) exact \(copies == 1 ? "copy" : "copies")" : ""
        let line = "\(group.count) photos" + copyText + (kept ? " · kept" : "")
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                if let date = dates[group[0]] {
                    Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption.bold())
                }
                Text(line).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if mode == .review {
                Button(kept ? "Review again" : "Keep all") { toggleKept(group, kept: kept) }
                    .buttonStyle(.borderless) // in a list row, plain buttons all fire on any tap in the row
                    .font(.caption.bold())
                    .padding(.trailing, 8)
            }
            Button(isKeptBest(group) ? "Undo" : "Keep best") { toggleBest(group) }
                .buttonStyle(.borderless)
                .font(.caption.bold())
        }
        .padding(.horizontal)
    }

    /// The tapped photo's own set, so the viewer's count means something; elsewhere, the photos around it.
    private func viewerIds(_ id: String) -> [String] {
        if grouped, let set = shown.first(where: { $0.contains(id) }), set.count > 1 { return set }
        return MediaViewer.around(id, in: shown.flatMap { $0 })
    }

    private func toggleKept(_ group: [String], kept: Bool) {
        if kept { cleanup.reviewAgain(group) } else { chosen.subtract(group); cleanup.keepTogether(group) }
    }

    private func toggleBest(_ group: [String]) {
        if isKeptBest(group) { chosen.subtract(group) } else { keepBest(group) }
    }

    @ViewBuilder private func bestLabel(_ id: String, in group: [String]) -> some View {
        if grouped && id == group.first {
            let text: String = Cleanup.shared.bestReasons[id].map { "Best: \($0)" } ?? "Best"
            Text(text).font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.black.opacity(0.55), in: Capsule()).foregroundStyle(.white).padding(4) // no live blur per set
        }
    }

    private func tile(_ id: String, in group: [String]) -> some View {
        Thumbnail(id: id, side: 300)
            .opacity(chosen.contains(id) ? 0.5 : 1)
            .overlay(alignment: .topTrailing) { MarkButton(id: id, chosen: $chosen) }
            .overlay(alignment: .bottomLeading) { bestLabel(id, in: group) }
            .onTapGesture { viewing = Viewing(id: id) }
            .accessibilityAddTraits(.isButton)
    }

    /// Fixed columns: adaptive ones are measured again for every set as it scrolls into view.
    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 4)

    @ViewBuilder private func row(_ group: [String], index: Int, keptFrom: Int) -> some View {
        if grouped, group.count > 1 {
            if mode == .review, index == keptFrom {
                Text("Kept sets").font(.headline).padding(.horizontal).padding(.top, 8)
            }
            header(group, kept: index >= keptFrom)
        }
        // Plain rows of four: a lazy grid inside each list row was laid out again and again while scrolling.
        let rows = stride(from: 0, to: group.count, by: 4).map { Array(group[$0..<min($0 + 4, group.count)]) }
        VStack(spacing: 2) {
            ForEach(rows, id: \.first) { row in
                HStack(spacing: 2) {
                    ForEach(row, id: \.self) { id in tile(id, in: group) }
                    ForEach(row.count..<4, id: \.self) { _ in Color.clear.aspectRatio(1, contentMode: .fit) }
                }
            }
        }
        if grouped { Divider() }
    }

    private var scroller: some View {
        let list = shown
        let keptFrom: Int = mode == .review && !ordered.isEmpty ? keptStart : list.count
        return Group {
            if grouped {
                // A list reuses rows as they scroll off; a stack kept every set it had shown in memory,
                // so scrolling a few years down got slower and slower.
                List {
                    ForEach(list.indices, id: \.self) { index in
                        VStack(alignment: .leading, spacing: 6) {
                            row(list[index], index: index, keptFrom: keptFrom)
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
            } else {
                ScrollView {
                    LazyVGrid(columns: Self.columns, spacing: 2) {
                        ForEach(list.first ?? [], id: \.self) { id in tile(id, in: list.first ?? []) }
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top) {
            // The result of the last delete, here too: otherwise a refusal is only shown a screen back.
            Text(uploader.deleteMessage ?? peopleProgress.map { "Looking for people: \($0.done) of \($0.total) sets. The list fills in as it goes." }
                 ?? (grouped ? "Keep best marks the rest of a group. Select does every group at once." : "Tap to view. Tap the circle to mark for deletion."))
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(6).background(.bar)
        }
        .toolbar {
            if grouped {
                ToolbarItem(placement: .navigationBarLeading) {
                    Menu("Select") {
                        if mode == .review {
                            Picker("Order", selection: $order) {
                                ForEach(Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                            Picker("Show", selection: $kind) {
                                ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                        }
                        Button("Keep best in every group") { groups.filter { !isKept($0) }.forEach(keepBest) }
                        Button("Exact copies only (\(duplicates.count))") { chosen.formUnion(duplicates) }
                            .disabled(duplicates.isEmpty)
                        Button("Clear", role: .destructive) { chosen = [] }
                    }
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("Delete \(chosen.count)", role: .destructive) {
                    confirming = true
                    // Anything not confirmed yet is checked while the question is on screen, not after it.
                    let marked = chosen
                    Task { await uploader.precheck(ids: marked) }
                }
                    .disabled(chosen.isEmpty)
            }
        }
    }

    var body: some View {
        scroller
        .onChange(of: chosen) { _ in
            if uploader.deleteMessage != nil, uploader.waitingDelete.isEmpty { uploader.deleteMessage = nil }
        }
        .onChange(of: uploader.media.count) { _ in
            // A delete that ran by itself once the laptop was back: unmark what's gone.
            guard !chosen.isEmpty else { return }
            let marked = Array(chosen)
            var still = Set<String>()
            PHAsset.fetchAssets(withLocalIdentifiers: marked, options: nil).enumerateObjects { asset, _, _ in still.insert(asset.localIdentifier) }
            if still.count != chosen.count { chosen = still }
        }
        .task(id: chosen) {
            // Check the marked photos with the laptop while you look, so Delete is quick.
            try? await Task.sleep(nanoseconds: 1_500_000_000) // once you've paused, not between taps
            guard !chosen.isEmpty else { return }
            await uploader.precheck(ids: chosen)
        }
        .onAppear { kept = cleanup.keptSimilar; reorder() }
        .onReceive(Cleanup.shared.$keptSimilar.dropFirst()) { kept = $0; reorder() }
        .onChange(of: order) { _ in reorder() }
        .onChange(of: kind) { _ in reorder() }
        .task(id: kind) { if mode == .review, kind != .all { await checkPeople() } }
        .onChange(of: dates.count) { _ in reorder() }
        .onChange(of: groups.count) { _ in reorder() }
        .task(id: groups.count) {
            guard grouped else { return }
            let firsts = groups.compactMap(\.first)
            dates = await Task.detached(priority: .userInitiated) { () -> [String: Date] in
                var found: [String: Date] = [:]
                PHAsset.fetchAssets(withLocalIdentifiers: firsts, options: nil).enumerateObjects { asset, _, _ in
                    found[asset.localIdentifier] = asset.creationDate
                }
                return found
            }.value
            let (groups, sizes) = (groups, Cleanup.shared.sizes)
            duplicates = await Task.detached(priority: .userInitiated) { Self.findDuplicates(groups, sizes: sizes) }.value
        }
        .fullScreenCover(item: $viewing) { start in
            MediaViewer(ids: viewerIds(start.id), current: start.id, chosen: $chosen,
                        inSet: grouped && shown.contains { $0.count > 1 && $0.contains(start.id) })
        }
        .confirmationDialog("Delete \(chosen.count) items from this phone?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Delete \(chosen.count)", role: .destructive) {
                let ids = chosen
                Task {
                    // Exact copies (same size and pixels as their set's kept photo) can go without the laptop,
                    // once the phone confirms they're byte-for-byte the same and the kept one stays.
                    var copies: [String: String] = [:]
                    for group in groups where group.count > 1 {
                        for id in group.dropFirst() where ids.contains(id) && duplicates.contains(id) { copies[id] = group[0] }
                    }
                    let gone = await uploader.deleteFromPhone(ids: ids, identicalTo: copies)
                    Cleanup.shared.prune(removed: gone)
                    chosen.subtract(gone) // anything not deleted (laptop away, cancelled) stays marked
                }
            }
        } message: {
            Text("Only items confirmed by checksum on the desktop are shown. They go to Recently Deleted for 30 days. With iCloud Photos on, this also removes them from iCloud.")
        }
    }
}

private struct MarkButton: View {
    let id: String
    @Binding var chosen: Set<String>

    var body: some View {
        let marked = chosen.contains(id)
        Button {
            if chosen.remove(id) == nil { chosen.insert(id) }
        } label: {
            // A dark backing instead of a shadow: a shadow on every tile is redrawn off-screen while scrolling.
            Image(systemName: marked ? "trash.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(marked ? Color.red : Color.white)
                .background(Circle().fill(Color.black.opacity(0.3)))
                .padding(6)
        }
        .buttonStyle(.borderless) // so it gets its own tap inside a list row
        .accessibilityLabel(marked ? "Marked for deletion" : "Mark for deletion")
    }
}

/// Full-screen swipe-through view, with the same mark button.
private struct MediaViewer: View {
    let ids: [String]
    @State var current: String
    @Binding var chosen: Set<String>
    var inSet = false
    @Environment(\.dismiss) private var dismiss

    /// A page for every photo in a long list (thousands) made opening slow, so only those near the tapped one.
    static func around(_ id: String, in all: [String]) -> [String] {
        guard let index = all.firstIndex(of: id) else { return [id] }
        return Array(all[max(0, index - 15)..<min(all.count, index + 16)])
    }

    var body: some View {
        let marked = chosen.contains(current)
        NavigationStack {
            TabView(selection: $current) {
                ForEach(ids, id: \.self) { id in
                    FullMedia(id: id).tag(id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Color.black)
            .navigationTitle("\((ids.firstIndex(of: current) ?? 0) + 1) of \(ids.count)" + (inSet ? " in this set" : ""))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    if chosen.remove(current) == nil { chosen.insert(current) }
                } label: {
                    Label(marked ? "Marked for deletion: tap to keep" : "Mark for deletion", systemImage: marked ? "trash.fill" : "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(marked ? .red : .gray)
                .padding()
            }
        }
        .preferredColorScheme(.dark)
        // Black from the first frame: the cover used to slide up white and only then turn dark.
        .background(Color.black.ignoresSafeArea())
        .modifier(BlackPresentation())
    }
}

private struct BlackPresentation: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) { content.presentationBackground(.black) } else { content }
    }
}

/// A photo at screen size, or a playable video.
/// Plays a Live Photo: touch and hold it, or tap the LIVE button.
private struct LivePhotoView: UIViewRepresentable {
    let livePhoto: PHLivePhoto
    let playToken: Int

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        return view
    }

    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        if view.livePhoto !== livePhoto { view.livePhoto = livePhoto }
        if context.coordinator.played != playToken {
            context.coordinator.played = playToken
            if playToken > 0 { view.startPlayback(with: .full) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var played = 0 }
}

private struct FullMedia: View {
    let id: String
    @State private var image: UIImage?
    @State private var player: AVPlayer?
    @State private var livePhoto: PHLivePhoto?
    @State private var playToken = 0

    // Nothing is loaded in init: every page's init ran again on each swipe, which made swiping go frame by frame.

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
            } else if let livePhoto {
                LivePhotoView(livePhoto: livePhoto, playToken: playToken)
                    .overlay(alignment: .topLeading) {
                        Button { playToken += 1 } label: {
                            Label("LIVE", systemImage: "livephoto.play").font(.caption.bold())
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Color.black.opacity(0.55), in: Capsule()).foregroundStyle(.white)
                        }
                        .padding(12)
                        .accessibilityLabel("Play Live Photo")
                    }
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: id) {
            let id = id
            let found = await Task.detached(priority: .userInitiated) {
                PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
            }.value
            guard let asset = found else { return }
            if asset.mediaType == .video {
                let options = PHVideoRequestOptions()
                options.isNetworkAccessAllowed = true
                PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                    guard let item else { return }
                    Task { @MainActor in player = AVPlayer(playerItem: item) }
                }
            } else if asset.mediaSubtypes.contains(.photoLive) {
                // Shown as a Live Photo: hold it, or tap LIVE, to see the moments around the shot.
                let options = PHLivePhotoRequestOptions()
                options.deliveryMode = .opportunistic
                options.isNetworkAccessAllowed = true
                let side = UIScreen.main.bounds.height * UIScreen.main.scale
                PHImageManager.default().requestLivePhoto(for: asset, targetSize: CGSize(width: side, height: side), contentMode: .aspectFit, options: options) { result, _ in
                    guard let result else { return }
                    DispatchQueue.main.async { livePhoto = result }
                }
            } else {
                let options = PHImageRequestOptions()
                options.deliveryMode = .opportunistic
                options.isNetworkAccessAllowed = true
                let side = UIScreen.main.bounds.height * UIScreen.main.scale
                PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: side, height: side), contentMode: .aspectFit, options: options) { result, _ in
                    guard let result else { return }
                    // Decode off the main thread, so the picture doesn't hold up the swipe.
                    DispatchQueue.global(qos: .userInitiated).async {
                        let ready = result.preparingForDisplay() ?? result
                        DispatchQueue.main.async { image = ready }
                    }
                }
            }
        }
        .onDisappear { player?.pause() }
    }
}
