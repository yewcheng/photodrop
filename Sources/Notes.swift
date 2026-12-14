#if canImport(FoundationModels)
import FoundationModels
#endif
import Photos
import Security
import SwiftUI
import UIKit
import Vision

/// What a screenshot was kept for.
enum NoteKind: String, Codable, CaseIterable, Sendable {
    case task, event, idea, link, info, game

    var title: String {
        switch self {
        case .task: return "Tasks"
        case .event: return "Events"
        case .idea: return "Ideas"
        case .link: return "Links"
        case .info: return "Info"
        case .game: return "Games"
        }
    }
    var symbol: String {
        switch self {
        case .task: return "checkmark.circle"
        case .event: return "calendar"
        case .idea: return "lightbulb"
        case .link: return "link"
        case .info: return "doc.text"
        case .game: return "gamecontroller"
        }
    }
}

/// One screenshot a note came from, kept so it can be looked at again after the screenshot is deleted.
struct NoteSource: Codable, Identifiable, Sendable {
    var id: String { assetId }
    let assetId: String
    let taken: Date?
    /// All the text read from the screenshot.
    let text: String
    /// File name of a smaller copy of the screenshot in the notes folder.
    let thumb: String?
}

struct NoteFact: Codable, Hashable, Sendable {
    var label: String
    var value: String
}

/// What was worth keeping from one or more screenshots on the same subject.
struct Note: Codable, Identifiable, Sendable {
    let id: UUID
    var kind: NoteKind
    var title: String
    var summary: String? = nil
    var points: [String]
    /// The important details, pulled out: prices, addresses, codes, times, names.
    var facts: [NoteFact]? = nil
    var due: String? = nil
    var sources: [NoteSource]
    var updated: Date
    var done = false
    /// File name of a montage of a game's screenshots.
    var montage: String? = nil
}

/// What read a screenshot, best last.
enum Reader: String, Codable, Comparable, Sendable {
    case rules, apple, claude
    static func < (a: Reader, b: Reader) -> Bool { order(a) < order(b) }
    private static func order(_ r: Reader) -> Int { r == .rules ? 0 : r == .apple ? 1 : 2 }
}

/// How a screenshot was read: which note it went into (nil when nothing was worth keeping), and by what.
struct ReadMark: Codable, Sendable {
    var note: UUID?
    var by: Reader
}

/// A screenshot after its text has been read on the phone.
private struct Shot: Sendable {
    let assetId: String
    let taken: Date?
    let lines: [String]
    var text: String { lines.joined(separator: "\n") }
    /// A smaller JPEG, sent to Claude and kept as the note's copy.
    let jpeg: Data?
}

/// One note-to-be, from Claude or from the on-device rules.
private struct Finding: Sendable {
    var kind: NoteKind
    var title: String
    var summary: String?
    var points: [String]
    var facts: [NoteFact]
    var due: String?
    /// Indexes into the batch of screenshots.
    var shots: [Int]
    var mergeInto: UUID?
}

/// Reads screenshots and keeps what's worth coming back to as notes: tasks, events, ideas, information and game moments.
/// Text is always read on the phone first. Then, best available first: Claude (only with an API key the owner adds),
/// Apple's free on-device model (iOS 26 with Apple Intelligence), or built-in keyword rules.
/// A screenshot that has been read can then be suggested for deletion.
@MainActor
final class NotesStore: ObservableObject {
    static let shared = NotesStore()

    @Published private(set) var notes: [Note] = []
    @Published private(set) var status: String?
    @Published private(set) var running = false
    @Published private(set) var lastError: String?
    @Published var useClaude: Bool { didSet { UserDefaults.standard.set(useClaude, forKey: "notesUseClaude") } }
    /// Off by default: Apple's on-device model turned out slow and often wrong.
    @Published var useApple: Bool { didSet { UserDefaults.standard.set(useApple, forKey: "notesUseApple") } }
    /// Off by default: reading on every open slowed the app and got background sends stopped.
    @Published var autoRead: Bool { didSet { UserDefaults.standard.set(autoRead, forKey: "notesAutoRead") } }
    @Published private(set) var hasKey = Keychain.read(Keychain.claudeKey) != nil
    private(set) var read: [String: ReadMark] = [:]

    var readScreenshots: Set<String> { Set(read.keys) }
    /// The best reader this phone can use right now.
    var bestReader: Reader {
        if useClaude && hasKey { return .claude }
        return useApple && AppleReader.available ? .apple : .rules
    }
    /// Screenshots read by something weaker than what's available now.
    var rereadableCount: Int { let best = bestReader; return read.values.filter { $0.by < best }.count }

    private nonisolated static var folder: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Notes")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private nonisolated static var notesURL: URL { folder.appendingPathComponent("notes.json") }
    private nonisolated static var readURL: URL { folder.appendingPathComponent("read.json") }
    nonisolated static func fileURL(_ name: String) -> URL { folder.appendingPathComponent(name) }

    private init() {
        useClaude = UserDefaults.standard.bool(forKey: "notesUseClaude")
        useApple = UserDefaults.standard.bool(forKey: "notesUseApple")
        autoRead = UserDefaults.standard.bool(forKey: "notesAutoRead")
        notes = (try? JSONDecoder().decode([Note].self, from: Data(contentsOf: Self.notesURL))) ?? []
        read = (try? JSONDecoder().decode([String: ReadMark].self, from: Data(contentsOf: Self.readURL))) ?? [:]
        // Version 1 merged most screenshots into one note and kept status-bar text and card numbers: start again once.
        if UserDefaults.standard.integer(forKey: "notesVersion") < 2 {
            // Moved aside in one step, then deleted off the main thread: thousands of old copies made the first launch hang.
            let old = Self.folder.deletingLastPathComponent().appendingPathComponent("Notes-old-\(UUID().uuidString)")
            try? FileManager.default.moveItem(at: Self.folder, to: old)
            Task.detached(priority: .background) { try? FileManager.default.removeItem(at: old) }
            (notes, read) = ([], [:])
            UserDefaults.standard.set(2, forKey: "notesVersion")
        }
    }

    private func save() {
        let (notes, read) = (notes, read)
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(notes) { try? data.write(to: Self.notesURL, options: .atomic) }
            if let data = try? JSONEncoder().encode(read) { try? data.write(to: Self.readURL, options: .atomic) }
        }
    }

    func setKey(_ key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { Keychain.delete(Keychain.claudeKey) } else { Keychain.write(Keychain.claudeKey, trimmed) }
        hasKey = !trimmed.isEmpty
        if !hasKey { useClaude = false } // saving a key doesn't turn Claude on; that's the toggle's job
        lastError = nil
    }

    /// Lets the best available reader look again at screenshots a weaker one read. Notes made from them are kept.
    func reread() {
        let best = bestReader
        read = read.filter { $0.value.by >= best }
        save()
        readNewScreenshots()
    }

    // MARK: Reading screenshots

    /// Progress of the current read, for the clean-up run's Lock Screen progress.
    private(set) var readDone = 0
    private(set) var readTotal = 0

    /// Called when the app opens: reads new screenshots only if automatic notes are on.
    func readNewScreenshots() {
        guard autoRead else { return }
        readNow()
    }

    /// Reads any screenshots not read before. Safe to call often: it does nothing while already running.
    func readNow() {
        Task { await readAll() }
    }

    /// Returns when reading is finished, or at once if a read is already running.
    func readAll() async {
        guard !running, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        running = true
        let done = readScreenshots
        do {
            defer { running = false; status = nil }
            let ids = await Task.detached(priority: .utility) { Self.unreadScreenshots(skipping: done) }.value
            (readDone, readTotal) = (0, ids.count)
            guard !ids.isEmpty else { return }
            // Carries on after the app is left. Apple's model may still be stopped by iOS in the background.
            let job = BackgroundJob(title: "Reading screenshots") {}
            defer { job.finish() }
            Diag.note("notes: reading \(ids.count) screenshots, claude=\(useClaude && hasKey)")
            var batch: [Shot] = []
            var finished = 0
            for id in ids {
                // Apple's model is heavy, so it waits for sending; the rules reader runs alongside.
                while useApple, Uploader.shared.running, !job.ended, !Task.isCancelled {
                    status = "Waiting for sending to finish (\(finished + batch.count) of \(ids.count) read)"
                    job.update(finished + batch.count, of: ids.count, "Waiting for sending to finish")
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
                await BackgroundJob.giveWayToSending()
                if job.ended || Task.isCancelled {
                    lastError = "Paused. Tap Read new screenshots to carry on."
                    break
                }
                job.update(finished + batch.count, of: ids.count, "\(finished + batch.count + 1) of \(ids.count)")
                readDone = finished + batch.count
                status = "Reading screenshots: \(finished + batch.count + 1) of \(ids.count)"
                guard let shot = await Task.detached(priority: .utility, operation: { Self.readShot(id) }).value else { continue }
                // Screenshots taken within ten minutes of each other usually belong together: one game, one article, one booking.
                if let last = batch.last, batch.count >= Self.batchSize || !Self.together(last.taken, shot.taken) {
                    guard await handle(batch) else { break }
                    finished += batch.count
                    batch = []
                }
                batch.append(shot)
            }
            if !batch.isEmpty, !job.ended, !(useApple && Uploader.shared.running) { _ = await handle(batch) }
            save()
        }
    }

    private nonisolated static let batchSize = 6

    private nonisolated static func together(_ a: Date?, _ b: Date?) -> Bool {
        guard let a, let b else { return false }
        return abs(b.timeIntervalSince(a)) <= 600
    }

    /// False when reading should stop for now (e.g. Claude couldn't be reached), so the batch is tried again next time.
    private func handle(_ batch: [Shot]) async -> Bool {
        var findings: [Finding]
        var reader = Reader.rules
        let existing = notes.filter { !$0.done }.sorted { $0.updated > $1.updated }
        if bestReader == .apple {
            // One screenshot at a time: the small on-device model lumps a batch together, and merging is decided here by shared words.
            findings = []
            reader = .apple
            for index in batch.indices {
                status = "Making notes on this phone…"
                if let found = await AppleReader.read(batch[index]) {
                    findings += found.map { var finding = $0; finding.shots = [index]; return finding }
                } else {
                    // The model declined or failed; the rules still keep something.
                    findings += Self.classify(batch[index].lines).map {
                        [Finding(kind: $0.kind, title: $0.title, summary: nil, points: $0.points, facts: [], due: nil, shots: [index], mergeInto: nil)]
                    } ?? []
                }
            }
        } else if useClaude, let key = Keychain.read(Keychain.claudeKey) {
            status = "Asking Claude about \(batch.count) screenshot\(batch.count == 1 ? "" : "s")…"
            do {
                findings = try await ClaudeReader.read(batch, existing: existing.prefix(60).map { ($0.id, $0.kind, $0.title) }, key: key)
                reader = .claude
                lastError = nil
            } catch {
                lastError = error.localizedDescription
                Diag.note("notes: claude failed: \(error.localizedDescription)")
                return false
            }
        } else {
            findings = rulesFindings(batch)
        }
        absorb(findings.map(Self.cleaned), from: batch, by: reader)
        save()
        return true
    }

    private func rulesFindings(_ batch: [Shot]) -> [Finding] {
        batch.indices.compactMap { index in
            Self.classify(batch[index].lines).map {
                Finding(kind: $0.kind, title: $0.title, summary: nil, points: $0.points, facts: [], due: nil, shots: [index], mergeInto: nil)
            }
        }
    }

    /// Screenshots, plus any photo you've put in an album called "Notes" (a sign, a whiteboard, a page...).
    private nonisolated static func unreadScreenshots(skipping done: Set<String>) -> [String] {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoScreenshot.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)] // oldest first, so merged notes grow in order
        var ids: [String] = []
        var seen = Set<String>()
        PHAsset.fetchAssets(with: .image, options: options).enumerateObjects { asset, _, _ in
            if !done.contains(asset.localIdentifier) { ids.append(asset.localIdentifier); seen.insert(asset.localIdentifier) }
        }
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        albums.enumerateObjects { album, _, _ in
            guard album.localizedTitle?.trimmingCharacters(in: .whitespaces).lowercased() == "notes" else { return }
            let inAlbum = PHFetchOptions()
            inAlbum.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            PHAsset.fetchAssets(in: album, options: inAlbum).enumerateObjects { asset, _, _ in
                if !done.contains(asset.localIdentifier), seen.insert(asset.localIdentifier).inserted { ids.append(asset.localIdentifier) }
            }
        }
        return ids
    }

    /// Nil when the screenshot can't be loaded right now (e.g. only in iCloud); it is tried again next time.
    private nonisolated static func readShot(_ id: String) -> Shot? {
        autoreleasepool {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = false
            var image: UIImage?
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 2000, height: 2000), contentMode: .aspectFit, options: options) { result, _ in
                image = result
            }
            guard let image, let cgImage = image.cgImage else { return nil }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            try? VNImageRequestHandler(cgImage: cgImage).perform([request])
            let lines = (request.results ?? [])
                // Clock, carrier and battery along the top, and the home indicator strip at the bottom, say nothing about the screenshot.
                .filter { $0.boundingBox.midY < 0.955 && $0.boundingBox.midY > 0.02 }
                .sorted { $0.boundingBox.midY > $1.boundingBox.midY } // top of the screen first
                .compactMap { $0.topCandidates(1).first?.string }
            // About 1100 px on the long side: enough for Claude to read small print, small enough to keep.
            let scale = min(1, 1100 / max(image.size.width, image.size.height))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let jpeg = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
                .jpegData(compressionQuality: 0.7)
            return Shot(assetId: id, taken: asset.creationDate, lines: lines, jpeg: jpeg)
        }
    }

    // MARK: Built-in rules, used without a Claude key

    private nonisolated static let taskWords = [
        "todo", "to do", "to-do", "remind", "reminder", "deadline", "due", "by tomorrow", "buy", "pay", "call", "book",
        "submit", "renew", "register", "sign up", "appointment", "reservation", "booking", "confirmation",
        "rsvp", "follow up", "don't forget", "pick up", "collect", "return by", "expires", "schedule",
    ]
    private nonisolated static let eventWords = ["event", "concert", "tickets", "doors open", "venue", "meeting", "flight", "check-in", "boarding"]
    private nonisolated static let ideaWords = [
        "idea", "what if", "could ", "should try", "try ", "tip", "tips", "how to", "recipe", "inspiration", "quote",
        "build", "project", "concept", "design", "learn", "trick", "hack", "recommend", "worth", "must-see", "must try",
    ]
    private nonisolated static let gameWords = ["level", "score", "victory", "defeat", "achievement", "unlocked", "high score", "xp", "rank", "quest"]
    /// Screen furniture that says nothing about why the screenshot was taken.
    private nonisolated static let chrome: Set<String> = [
        "search", "cancel", "done", "back", "share", "edit", "reply", "send", "more", "follow", "following", "like",
        "comment", "comments", "home", "settings", "menu", "close", "next", "ok", "lte", "5g", "4g", "wi-fi", "messages",
    ]

    private nonisolated static func isChrome(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count < 3 || chrome.contains(trimmed.lowercased()) { return true }
        return trimmed.unicodeScalars.allSatisfy { !CharacterSet.letters.contains($0) } // clock, battery, counters
    }

    private nonisolated static func hasDate(_ text: String) -> Bool {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return false }
        return detector.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    // shortcut: keyword rules tuned by eye; Claude does this properly when a key is added.
    nonisolated static func classify(_ lines: [String]) -> (kind: NoteKind, title: String, points: [String])? {
        let useful = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !isChrome($0) }
        let wordCount = useful.reduce(0) { $0 + $1.split(separator: " ").count }
        guard wordCount >= 4 else { return nil }
        let lower = useful.joined(separator: "\n").lowercased()
        let hits = { (words: [String]) in words.filter(lower.contains).count }
        let taskHits = hits(taskWords) + (hasDate(lower) ? 1 : 0)
        let kind: NoteKind
        if hits(gameWords) >= 2 { kind = .game }
        else if wordCount < 8 { return nil }
        else if hits(eventWords) >= 1 && hasDate(lower) { kind = .event }
        else if taskHits >= 2 || (taskHits == 1 && taskHits >= hits(ideaWords)) { kind = .task }
        else if hits(ideaWords) >= 1 { kind = .idea }
        else if wordCount >= 25 { kind = .info }
        else { return nil }
        let title = useful.first { $0.split(separator: " ").count >= 3 } ?? useful[0]
        let cues = kind == .task ? taskWords : kind == .idea ? ideaWords : []
        var points = useful.filter { line in
            line != title && line.split(separator: " ").count >= 4 && (cues.isEmpty || cues.contains { line.lowercased().contains($0) } || hasDate(line))
        }
        if points.isEmpty { points = useful.filter { $0 != title && $0.split(separator: " ").count >= 4 } }
        return (kind, String(title.prefix(90)), Array(points.prefix(6)).map { String($0.prefix(200)) })
    }

    // MARK: Cleaning what readers return

    /// Phone status and screen furniture a reader sometimes mistakes for details.
    private nonisolated static let junkLabels: Set<String> = ["percentage", "battery", "carrier", "signal", "wifi", "wi-fi", "network", "time last seen", "last seen"]
    private nonisolated static let secretLabels = ["card", "security", "cvv", "cvc", "pin", "password", "passcode", "otp", "one-time", "account number"]

    /// Keeps only the last four digits, e.g. "•••• 9010".
    nonisolated static func masked(_ value: String) -> String {
        let digits = value.filter(\.isNumber)
        guard digits.count > 4 else { return "••••" }
        return "•••• " + String(digits.suffix(4))
    }

    /// Long runs of digits that look like card numbers (13 to 19 digits, spaces or dashes allowed).
    nonisolated static func maskCardNumbers(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "(?:\\d[ -]?){12,18}\\d") else { return text }
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: masked(String(result[range])))
        }
        return result
    }

    private nonisolated static func cleaned(_ finding: Finding) -> Finding {
        var finding = finding
        finding.facts = finding.facts.compactMap { fact in
            let label = fact.label.lowercased().trimmingCharacters(in: .whitespaces)
            if junkLabels.contains(label) || fact.value.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
            if secretLabels.contains(where: label.contains) { return NoteFact(label: fact.label, value: masked(fact.value)) }
            return NoteFact(label: fact.label, value: maskCardNumbers(fact.value))
        }
        var seen = Set<String>()
        finding.points = finding.points.map(maskCardNumbers).filter { point in
            let key = point.lowercased()
            // Bare numbers, handles and times are copied screen text, not points.
            guard point.split(separator: " ").count >= 3, seen.insert(key).inserted else { return false }
            return true
        }
        finding.title = maskCardNumbers(finding.title)
        finding.summary = finding.summary.map(maskCardNumbers)
        return finding
    }

    // MARK: Merging

    private nonisolated static let stopWords: Set<String> = [
        "this", "that", "with", "from", "have", "your", "will", "they", "their", "there", "what", "when", "where", "which",
        "about", "would", "could", "should", "been", "were", "more", "just", "like", "into", "than", "then", "them", "also",
        "only", "some", "very", "here", "over", "after", "before", "because", "these", "those", "make", "made", "today",
    ]

    nonisolated static func keywords(_ text: String) -> Set<String> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 4 && !stopWords.contains($0) })
    }

    nonisolated static func similarity(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        return Double(a.intersection(b).count) / Double(a.union(b).count)
    }

    private func words(_ note: Note) -> Set<String> {
        Self.keywords(([note.title, note.summary ?? ""] + note.points).joined(separator: " "))
    }

    private func absorb(_ findings: [Finding], from batch: [Shot], by reader: Reader) {
        var used = Set<Int>()
        for finding in findings {
            let shots = finding.shots.filter(batch.indices.contains)
            guard !shots.isEmpty else { continue }
            used.formUnion(shots)
            let sources = shots.map { index -> NoteSource in
                let shot = batch[index]
                var thumb: String?
                if let jpeg = shot.jpeg {
                    let name = UUID().uuidString + ".jpg"
                    if (try? jpeg.write(to: Self.fileURL(name), options: .atomic)) != nil { thumb = name }
                }
                return NoteSource(assetId: shot.assetId, taken: shot.taken, text: Self.maskCardNumbers(String(shot.text.prefix(4000))), thumb: thumb)
            }
            let incoming = Self.keywords(([finding.title, finding.summary ?? ""] + finding.points).joined(separator: " "))
            // Claude names the note to merge into; otherwise the closest open note of the same kind by shared words.
            // shortcut: one fixed overlap threshold, tuned by eye; high so unrelated screenshots stay apart.
            let index = finding.mergeInto.flatMap { id in notes.firstIndex { $0.id == id } }
                ?? (reader == .claude ? nil : notes.indices
                    .filter { notes[$0].kind == finding.kind && !notes[$0].done }
                    .map { ($0, Self.similarity(incoming, words(notes[$0]))) }
                    .filter { $0.1 >= 0.4 }
                    .max { $0.1 < $1.1 }?.0)
            let noteId: UUID
            if let index {
                var note = notes[index]
                for point in finding.points where !note.points.contains(where: { Self.similarity(Self.keywords($0), Self.keywords(point)) >= 0.7 }) {
                    note.points.append(point)
                }
                var facts = note.facts ?? []
                for fact in finding.facts where !facts.contains(fact) { facts.append(fact) }
                note.facts = facts
                if let summary = finding.summary, !summary.isEmpty { note.summary = summary } // Claude's summary covers the merged note
                if let due = finding.due, !due.isEmpty { note.due = due }
                note.sources += sources
                note.updated = Date()
                note.done = false
                notes[index] = note
                noteId = note.id
            } else {
                let note = Note(id: UUID(), kind: finding.kind, title: finding.title, summary: finding.summary, points: finding.points,
                                facts: finding.facts, due: finding.due, sources: sources, updated: Date())
                notes.insert(note, at: 0)
                noteId = note.id
            }
            refreshMontage(noteId)
            for index in shots { read[batch[index].assetId] = ReadMark(note: noteId, by: reader) }
        }
        for index in batch.indices where !used.contains(index) {
            read[batch[index].assetId] = ReadMark(note: nil, by: reader)
        }
    }

    // MARK: Montages

    /// Games with two or more screenshots get a montage, rebuilt as screenshots are added.
    private func refreshMontage(_ id: UUID) {
        guard let index = notes.firstIndex(where: { $0.id == id }), notes[index].kind == .game else { return }
        let thumbs = notes[index].sources.compactMap(\.thumb)
        guard thumbs.count >= 2, let data = Self.montage(thumbs) else { return }
        let name = "montage-\(id.uuidString).jpg"
        if (try? data.write(to: Self.fileURL(name), options: .atomic)) != nil { notes[index].montage = name }
    }

    /// Up to 12 screenshots in a grid, each cropped to fill its tile.
    private nonisolated static func montage(_ thumbs: [String]) -> Data? {
        let images = thumbs.suffix(12).compactMap { UIImage(contentsOfFile: fileURL($0).path) }
        guard images.count >= 2 else { return nil }
        let columns = images.count <= 4 ? 2 : 3
        let rows = Int((Double(images.count) / Double(columns)).rounded(.up))
        let landscape = images.filter { $0.size.width > $0.size.height }.count * 2 > images.count
        let tile = landscape ? CGSize(width: 640, height: 360) : CGSize(width: 360, height: 780)
        let gap: CGFloat = 8
        let size = CGSize(width: CGFloat(columns) * tile.width + CGFloat(columns + 1) * gap,
                          height: CGFloat(rows) * tile.height + CGFloat(rows + 1) * gap)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let result = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for (index, image) in images.enumerated() {
                let origin = CGPoint(x: gap + CGFloat(index % columns) * (tile.width + gap), y: gap + CGFloat(index / columns) * (tile.height + gap))
                let frame = CGRect(origin: origin, size: tile)
                let scale = max(tile.width / image.size.width, tile.height / image.size.height)
                let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                context.cgContext.saveGState()
                UIBezierPath(roundedRect: frame, cornerRadius: 12).addClip()
                image.draw(in: CGRect(x: frame.midX - drawn.width / 2, y: frame.midY - drawn.height / 2, width: drawn.width, height: drawn.height))
                context.cgContext.restoreGState()
            }
        }
        return result.jpegData(compressionQuality: 0.85)
    }

    func saveMontageToPhotos(_ id: UUID) async -> Bool {
        guard let name = notes.first(where: { $0.id == id })?.montage, let image = UIImage(contentsOfFile: Self.fileURL(name).path) else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.creationRequestForAsset(from: image) }
            return true
        } catch {
            return false
        }
    }

    // MARK: Editing

    func update(_ note: Note) {
        guard let index = notes.firstIndex(where: { $0.id == note.id }) else { return }
        notes[index] = note
        notes[index].updated = Date()
        save()
    }

    func toggleDone(_ id: UUID) {
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[index].done.toggle()
        save()
    }

    /// The screenshots stay marked as read, so the note doesn't come back.
    func delete(_ id: UUID) {
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        let note = notes[index]
        for name in note.sources.compactMap(\.thumb) + [note.montage].compactMap({ $0 }) {
            try? FileManager.default.removeItem(at: Self.fileURL(name))
        }
        notes.remove(at: index)
        save()
    }
}

// MARK: Claude

/// Sends a batch of screenshots to the Claude API and gets back structured notes.
private enum ClaudeReader {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let model = "claude-opus-5-5"

    static let system = """
    You help someone clear out the screenshots on their phone. They took each screenshot to come back to something later. \
    You get a batch of screenshots taken around the same time, numbered from 0, with the text the phone read from each. \
    Work out why each one was kept and save what matters, so the screenshot itself can be deleted.

    Kinds:
    - task: something they need to do (pay, book, reply, buy, renew), with any deadline.
    - event: something happening at a time and place (flight, booking, concert, appointment).
    - idea: something to try, make, cook, learn, buy or visit someday, including their own half-formed thoughts.
    - link: a page, post, video, product or place they saved to look at later. Put the address in facts if it shows; \
    otherwise name the site or app and what to search for.
    - info: information worth keeping (an article, instructions, a price comparison, an address, a code, a receipt).
    - game: moments from a game (scores, wins, characters, achievements). Group a game's screenshots into one item.

    For each item:
    - title: short and specific, like a note title (e.g. "Renew passport", "Sourdough recipe", "Tokyo hotel booking").
    - summary: one or two sentences on what this is and why it matters.
    - points: the key points, rewritten to stand alone, not copied screen text. Leave out ads, menus and UI.
    - facts: exact details someone would otherwise need the screenshot for: dates, times, prices, amounts, addresses, \
    booking or order numbers, phone numbers, links, names. Copy these values exactly. Never copy the phone's own status \
    bar (clock, battery, carrier, signal) or ads. Never copy a full card number, security code, CVV, PIN or password: \
    give only the last four digits.
    - due: the deadline or event date as written, or "" if none.
    - screenshots: the numbers of the screenshots it came from. Screenshots of the same thing go in one item.
    - merge_into: if it continues one of the existing notes listed, that note's id; otherwise "".

    Some images are photos, not screenshots (a sign, a whiteboard, a page, a product): treat them the same way. \
    Be strict: most phones hold many random captures. Put anything with nothing worth keeping in skip: a home or lock \
    screen, a chat with nothing to act on, a meme or joke, a game screen with no lasting achievement, an accidental or \
    blank capture, a photo of a scene with no information in it. Only make a note when there is something to do, \
    remember, look up or try. \
    Every screenshot number goes in exactly one item or in skip.
    """

    static let schema: [String: Any] = [
        "type": "object",
        "additionalProperties": false,
        "required": ["items", "skip"],
        "properties": [
            "items": [
                "type": "array",
                "items": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": ["kind", "title", "summary", "points", "facts", "due", "screenshots", "merge_into"],
                    "properties": [
                        "kind": ["type": "string", "enum": NoteKind.allCases.map(\.rawValue)],
                        "title": ["type": "string"],
                        "summary": ["type": "string"],
                        "points": ["type": "array", "items": ["type": "string"]],
                        "facts": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "additionalProperties": false,
                                "required": ["label", "value"],
                                "properties": ["label": ["type": "string"], "value": ["type": "string"]],
                            ],
                        ],
                        "due": ["type": "string"],
                        "screenshots": ["type": "array", "items": ["type": "integer"]],
                        "merge_into": ["type": "string"],
                    ],
                ],
            ],
            "skip": ["type": "array", "items": ["type": "integer"]],
        ],
    ]

    private struct Reply: Decodable {
        struct Block: Decodable {
            let type: String
            let text: String?
        }
        let content: [Block]
        let stop_reason: String?
    }

    private struct Result: Decodable {
        struct Item: Decodable {
            let kind: String
            let title: String
            let summary: String
            let points: [String]
            let facts: [NoteFact]
            let due: String
            let screenshots: [Int]
            let merge_into: String
        }
        let items: [Item]
        let skip: [Int]
    }

    static func read(_ batch: [Shot], existing: [(UUID, NoteKind, String)], key: String) async throws -> [Finding] {
        var content: [[String: Any]] = []
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM yyyy, HH:mm"
        for (index, shot) in batch.enumerated() {
            let taken = shot.taken.map(formatter.string(from:)) ?? "unknown time"
            content.append(["type": "text", "text": "Screenshot \(index), taken \(taken). Text read from it:\n\(shot.text.isEmpty ? "(none)" : String(shot.text.prefix(3000)))"])
            if let jpeg = shot.jpeg {
                content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": jpeg.base64EncodedString()]])
            }
        }
        let list = existing.map { "\($0.0.uuidString) | \($0.1.rawValue) | \($0.2)" }.joined(separator: "\n")
        content.append(["type": "text", "text": "Existing notes (id | kind | title):\n\(list.isEmpty ? "(none)" : list)"])

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 8000,
            "system": system,
            "output_config": ["effort": "low", "format": ["type": "json_schema", "schema": schema]],
            // On a safety decline, the API re-runs the request on a fallback model instead of returning nothing.
            "fallbacks": "default",
            "messages": [["role": "user", "content": content]],
        ]
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200: break
        case 401, 403: throw Failure(message: "Claude didn't accept the API key. Check it in Notes > Claude.")
        case 429: throw Failure(message: "Claude is rate-limiting this key. Reading carries on next time the app opens.")
        case 400:
            let detail = String(data: data, encoding: .utf8).map { String($0.prefix(300)) } ?? ""
            throw Failure(message: "Claude rejected the request (400). \(detail)")
        default: throw Failure(message: "Claude couldn't be reached (\(code)). Reading carries on next time.")
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        if reply.stop_reason == "refusal" {
            // Declined even after the fallback: treat the batch as having nothing to keep.
            return []
        }
        guard let text = reply.content.first(where: { $0.type == "text" })?.text, let json = text.data(using: .utf8) else {
            throw Failure(message: "Claude's reply had no notes in it.")
        }
        let result = try JSONDecoder().decode(Result.self, from: json)
        return result.items.map { item in
            Finding(
                kind: NoteKind(rawValue: item.kind) ?? .info,
                title: String(item.title.prefix(120)),
                summary: item.summary.isEmpty ? nil : item.summary,
                points: item.points,
                facts: item.facts.filter { !$0.value.isEmpty },
                due: item.due.isEmpty ? nil : item.due,
                shots: item.screenshots,
                mergeInto: UUID(uuidString: item.merge_into)
            )
        }
    }
}

// MARK: Apple Intelligence

/// Apple's on-device model (iOS 26, Apple Intelligence iPhones): free, offline, private. It reads the text the phone
/// recognised, not the images, and has a small context, so the batch is trimmed to fit.
private enum AppleReader {
    static var available: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    static var unavailableReason: String {
        #if canImport(FoundationModels)
        if #available(iOS 26, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return ""
            case .unavailable(.deviceNotEligible): return "This iPhone can't run Apple Intelligence (it needs an iPhone 15 Pro or newer)."
            case .unavailable(.appleIntelligenceNotEnabled): return "Turn on Apple Intelligence in Settings > Apple Intelligence & Siri."
            case .unavailable(.modelNotReady): return "Apple Intelligence is still downloading its model; it'll be used once ready."
            case .unavailable: return "Apple Intelligence isn't available right now."
            }
        }
        #endif
        return "Apple Intelligence needs iOS 26."
    }

    /// Nil when the model can't help with this screenshot (declined, out of room, or unavailable).
    static func read(_ shot: Shot) async -> [Finding]? {
        #if canImport(FoundationModels)
        if #available(iOS 26, *), available {
            return await AppleModel.read(shot)
        }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
@available(iOS 26, *)
private enum AppleModel {
    @Generable
    struct Fact {
        @Guide(description: "What the value is, e.g. Price, Address, Booking number, Date")
        var label: String
        @Guide(description: "The exact value copied from the screenshot")
        var value: String
    }

    @Generable
    struct Reading {
        @Guide(description: "False if the screenshot has nothing worth keeping: a home screen, a game or app screen with no lasting information, an accidental capture")
        var worthKeeping: Bool
        @Guide(description: "One of: task, event, idea, info, game")
        var kind: String
        @Guide(description: "A short, specific note title, like Renew passport or Sourdough recipe")
        var title: String
        @Guide(description: "One sentence on what this is and why it matters")
        var summary: String
        @Guide(description: "Up to four key points, each a full sentence that stands alone. Not copied screen text, not repeating the details", .maximumCount(4))
        var points: [String]
        @Guide(description: "Exact details someone would need later: dates, prices, addresses, booking or order numbers, phone numbers, links, names", .maximumCount(6))
        var facts: [Fact]
        @Guide(description: "Deadline or event date as written, or empty")
        var due: String
    }

    static let instructions = """
    You turn one phone screenshot into a note, so the screenshot can be deleted. You get the text the phone read from it. \
    Work out what the screenshot is mainly about and why someone kept it; describe only that one thing. \
    Kinds: task (something to do, with any deadline), event (something at a time and place), idea (something to try, make, \
    learn, buy or visit), info (information worth keeping), game (a moment from a game). \
    Ignore the phone's status bar (clock, battery, carrier), ads, menus and buttons. \
    Never copy a full card number, security code, CVV, PIN or password; give only the last four digits. \
    If there is nothing worth keeping, set worthKeeping to false.
    """

    static func read(_ shot: Shot) async -> [Finding]? {
        let text = shot.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        do {
            let session = LanguageModelSession(instructions: instructions)
            // The on-device model has a small context: the first 2,500 characters carry what a screenshot is about.
            let reading = try await session.respond(to: "Screenshot text:\n" + String(text.prefix(2500)), generating: Reading.self).content
            guard reading.worthKeeping else { return [] }
            return [Finding(
                kind: NoteKind(rawValue: reading.kind.lowercased()) ?? .info,
                title: String(reading.title.prefix(120)),
                summary: reading.summary.isEmpty ? nil : reading.summary,
                points: reading.points,
                facts: reading.facts.map { NoteFact(label: $0.label, value: $0.value) },
                due: reading.due.isEmpty ? nil : reading.due,
                shots: [0],
                mergeInto: nil
            )]
        } catch {
            Diag.note("notes: apple model failed: \(error)")
            return nil
        }
    }
}
#endif

// MARK: Keychain

/// The API key stays in the iPhone's Keychain, never in the app's files or settings.
enum Keychain {
    static let claudeKey = "claude-api-key"

    static func read(_ account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func write(_ account: String, _ value: String) {
        delete(account)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account,
                                    kSecValueData as String: Data(value.utf8),
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func delete(_ account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account] as CFDictionary)
    }
}

// MARK: Screens

struct NotesView: View {
    @ObservedObject private var store = NotesStore.shared
    @State private var kind: NoteKind?
    @State private var showDone = false

    var body: some View {
        let shown = store.notes
            .filter { kind == nil || $0.kind == kind }
            .filter { showDone || !$0.done }
            .sorted { $0.updated > $1.updated }
        List {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        chip("All", selected: kind == nil) { kind = nil }
                        ForEach(NoteKind.allCases, id: \.self) { item in
                            chip(item.title, selected: kind == item) { kind = item }
                        }
                    }
                }
                Toggle("Show finished", isOn: $showDone)
                Button(store.running ? "Reading screenshots…" : "Read new screenshots") { store.readNow() }
                    .disabled(store.running)
                if let status = store.status { Text(status).font(.caption).foregroundStyle(.secondary) }
                if let error = store.lastError { Text(error).font(.caption).foregroundStyle(.red) }
            }
            if shown.isEmpty {
                Text(store.running ? "Reading screenshots…" : "Nothing here yet.").foregroundStyle(.secondary)
            }
            ForEach(shown) { note in
                NavigationLink { NoteDetail(id: note.id) } label: { NoteRow(note: note) }
                    .swipeActions {
                        Button(note.done ? "Not done" : "Done") { store.toggleDone(note.id) }.tint(.green)
                        Button("Delete", role: .destructive) { store.delete(note.id) }
                    }
            }
        }
        .navigationTitle("Notes")
        .toolbar {
            NavigationLink { ReadingSettings() } label: { Label("How notes are made", systemImage: "sparkles") }
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .tint(selected ? .accentColor : .secondary)
            .font(.subheadline)
    }
}

private struct ReadingSettings: View {
    @ObservedObject private var store = NotesStore.shared
    @State private var key = ""

    var body: some View {
        Form {
            Section {
                Toggle("Read new screenshots when the app opens", isOn: $store.autoRead)
            } footer: {
                Text("Off by default. Reading slows the app while it runs, and it pauses while photos are sending. You can always tap Read new screenshots in Notes.")
            }
            Section {
                LabeledContent("Apple Intelligence", value: AppleReader.available ? "Ready" : "Not available")
                Toggle("Use Apple Intelligence", isOn: $store.useApple).disabled(!AppleReader.available)
            } header: {
                Text("On this phone, free")
            } footer: {
                Text(AppleReader.available
                     ? "Free and private, but slow and often wrong. Off, simple built-in rules make the notes; Claude below is the most accurate."
                     : "\(AppleReader.unavailableReason) Simple built-in rules make the notes instead.")
            }
            Section {
                SecureField(store.hasKey ? "Key saved. Paste a new one to replace it" : "Claude API key (sk-ant-…)", text: $key)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save key") { store.setKey(key); key = "" }.disabled(key.isEmpty)
                if store.hasKey { Button("Remove key", role: .destructive) { store.setKey("") } }
                Toggle("Read screenshots with Claude", isOn: $store.useClaude).disabled(!store.hasKey)
            } header: {
                Text("Claude (optional, paid)")
            } footer: {
                Text("Better at picking out what matters, and reads the images, not just the text. Get a key at platform.claude.com. With this on, screenshots and their text are sent to Anthropic's API to be read; nothing else from your library is, except photos you put in an album called \"Notes\" (a sign, a whiteboard, a page you want noted). A batch of up to six screenshots costs roughly 2 to 5 US cents, billed to the key's account. The key stays in this phone's Keychain.")
            }
            if store.rereadableCount > 0 {
                Section {
                    Button("Re-read \(store.rereadableCount) screenshots with \(store.bestReader == .claude ? "Claude" : "Apple Intelligence")") { store.reread() }
                        .disabled(store.running)
                } footer: {
                    Text("These were read by something simpler before this was set up. Existing notes are kept and may be added to.")
                }
            }
        }
        .navigationTitle("How notes are made")
    }
}

private struct NoteRow: View {
    let note: Note

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: note.done ? "checkmark.circle.fill" : note.kind.symbol)
                .foregroundStyle(note.done ? Color.green : Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text(note.title).font(.body.weight(.medium)).lineLimit(2).strikethrough(note.done)
                if let summary = note.summary {
                    Text(summary).font(.caption).lineLimit(2)
                } else {
                    ForEach(note.points.prefix(2), id: \.self) { Text("• " + $0).font(.caption).lineLimit(1) }
                }
                Text(detail).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var detail: String {
        var parts: [String] = []
        if let due = note.due { parts.append("Due " + due) }
        parts.append(note.sources.count == 1 ? "1 screenshot" : "\(note.sources.count) screenshots")
        if let first = note.sources.compactMap(\.taken).min() { parts.append(first.formatted(date: .abbreviated, time: .omitted)) }
        return parts.joined(separator: " · ")
    }
}

private struct NoteDetail: View {
    let id: UUID
    @ObservedObject private var store = NotesStore.shared
    @State private var newPoint = ""
    @State private var montageSaved: Bool?

    var body: some View {
        if let note = store.notes.first(where: { $0.id == id }) {
            List {
                if let montage = note.montage, let image = UIImage(contentsOfFile: NotesStore.fileURL(montage).path) {
                    Section {
                        Image(uiImage: image).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 8))
                        Button(montageSaved == true ? "Saved to Photos" : montageSaved == false ? "Couldn't save. Try again" : "Save montage to Photos") {
                            Task { montageSaved = await store.saveMontageToPhotos(id) }
                        }
                        .disabled(montageSaved == true)
                    }
                }
                Section {
                    TextField("Title", text: binding(note, \.title), axis: .vertical).font(.headline)
                    if note.summary != nil {
                        TextField("Summary", text: Binding(get: { note.summary ?? "" }, set: { var copy = note; copy.summary = $0; store.update(copy) }), axis: .vertical)
                    }
                    Picker("Kind", selection: binding(note, \.kind)) {
                        ForEach(NoteKind.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol).tag($0) }
                    }
                    if let due = note.due { LabeledContent("Due", value: due) }
                    Toggle("Finished", isOn: binding(note, \.done))
                }
                if let facts = note.facts, !facts.isEmpty {
                    Section("Details") {
                        ForEach(facts, id: \.self) { fact in
                            LabeledContent(fact.label) { Text(fact.value).textSelection(.enabled).multilineTextAlignment(.trailing) }
                        }
                    }
                }
                Section("Points") {
                    ForEach(note.points.indices, id: \.self) { index in
                        TextField("Point", text: Binding(
                            get: { note.points.indices.contains(index) ? note.points[index] : "" },
                            set: { var copy = note; copy.points[index] = $0; store.update(copy) }
                        ), axis: .vertical)
                    }
                    .onDelete { offsets in var copy = note; copy.points.remove(atOffsets: offsets); store.update(copy) }
                    TextField("Add a point", text: $newPoint)
                        .onSubmit {
                            guard !newPoint.isEmpty else { return }
                            var copy = note; copy.points.append(newPoint); store.update(copy); newPoint = ""
                        }
                }
                Section("From \(note.sources.count == 1 ? "this screenshot" : "these \(note.sources.count) screenshots")") {
                    ForEach(note.sources) { SourceRow(source: $0) }
                }
            }
            .navigationTitle(note.kind.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ShareLink(item: shareText(note)) }
        } else {
            Text("This note was deleted.").foregroundStyle(.secondary)
        }
    }

    private func shareText(_ note: Note) -> String {
        var lines = [note.title]
        if let summary = note.summary { lines.append(summary) }
        if let due = note.due { lines.append("Due: " + due) }
        lines += (note.facts ?? []).map { "\($0.label): \($0.value)" }
        lines += note.points.map { "• " + $0 }
        return lines.joined(separator: "\n")
    }

    private func binding<Value>(_ note: Note, _ path: WritableKeyPath<Note, Value>) -> Binding<Value> {
        Binding(get: { note[keyPath: path] }, set: { var copy = note; copy[keyPath: path] = $0; store.update(copy) })
    }
}

private struct SourceRow: View {
    let source: NoteSource
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let thumb = source.thumb, let image = UIImage(contentsOfFile: NotesStore.fileURL(thumb).path) {
                Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: expanded ? 600 : 220)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            if let taken = source.taken {
                Text(taken.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            Text(source.text).font(.caption).lineLimit(expanded ? nil : 4).textSelection(.enabled)
        }
        .contentShape(Rectangle())
        .onTapGesture { expanded.toggle() }
    }
}
