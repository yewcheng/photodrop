import Photos
import SwiftUI
import UIKit
import Vision

/// What a screenshot is about, worked out on the phone from its text and layout. No AI model is used.
enum TopicKind: String, Codable, Sendable {
    case game, trading, junk, other
}

/// One sorted screenshot. Only what the topic screens need is kept, not the whole text.
struct ShotInfo: Codable, Sendable {
    let id: String
    let taken: Date?
    let topic: String
    let kind: TopicKind
    /// A win, rank-up, MVP or similar, for game montages.
    var achievement = false
    var instruments: [String] = []
    var websites: [String] = []
    var strategies: [String] = []
}

/// A topic and the words that give it away. Two or more hits (one for a game's own name) put a screenshot in it.
private struct TopicRule: Sendable {
    let name: String
    let kind: TopicKind
    let names: [String]
    let words: [String]
}

private enum Rules {
    // shortcut: word lists tuned by eye; add a game or topic here to have it recognised.
    static let topics: [TopicRule] = [
        // Words are matched inside the text, so short or everyday ones (rank, gold, ling) are left out on purpose.
        TopicRule(name: "Clash Royale", kind: .game, names: ["clash royale", "supercell", "pass royale"],
                  words: ["trophies", "trophy road", "elixir", "king tower", "princess tower", "arena", "clan", "crowns",
                          "chest", "2v2", "challenge", "legendary arena", "king level", "battle log", "deck",
                          // upgrades and rewards
                          "card level", "star level", "evolution", "evolved", "champion", "gems",
                          "magic item", "wild card", "book of", "elite wild", "star points", "lucky drop", "level up",
                          "mastery", "emote", "tower skin", "path of legends", "ultimate champion",
                          // cards that show up on upgrade screens
                          "hog rider", "mega knight", "pekka", "p.e.k.k.a", "goblin", "skeleton", "musketeer", "valkyrie",
                          "golem", "balloon", "princess", "electro", "inferno",
                          "lumberjack", "bandit", "royal ghost", "archer queen", "golden knight", "skeleton king",
                          "mighty miner", "little prince", "fireball", "the log", "tornado"]),
        TopicRule(name: "Mobile Legends", kind: .game, names: ["mobile legends", "mlbb", "moonton", "bang bang"],
                  words: ["mvp", "savage", "maniac", "mythic", "kda", "classic", "ranked", "grandmaster", "epic",
                          "legend", "emblem", "battle points", "diamonds", "hero", "lord", "turtle", "gold lane", "exp lane",
                          // skins, upgrades and rewards
                          "skin", "starlight", "collector", "lightborn", "zodiac", "fragments",
                          "elimination", "upgraded", "unlocked", "honor", "credit score", "winning streak",
                          "hero power", "glory", "immortal", "magic wheel", "lucky box",
                          // heroes
                          "layla", "miya", "alucard", "zilong", "tigreal", "franco", "fanny", "gusion", "lancelot",
                          "hayabusa", "granger", "kagura", "harith", "lesley", "beatrix",
                          "brody", "yve", "valentina", "xavier", "julian", "fredrinn", "aamon",
                          "esmeralda", "khufra", "mathilda", "angela", "rafaela", "floryn", "wanwan"]),
        TopicRule(name: "Clash of Clans", kind: .game, names: ["clash of clans"],
                  words: ["town hall", "builder", "gold mine", "elixir collector", "clan war", "barbarian", "attack log"]),
    ]

    static let achievementWords = [
        "victory", "mvp", "savage", "maniac", "rank up", "promoted", "new record", "personal best", "unlocked",
        "achievement", "champion", "3 crowns", "three crowns", "win streak", "winner", "legendary", "mythic glory",
        "new season", "reward", "level up", "new arena", "upgraded", "evolution", "new skin",
        "skin unlocked", "max level", "star level", "elite", "collector", "lightborn", "immortal", "glory",
    ]

    static let tradingWords = [
        "buy", "sell", "entry", "take profit", "stop loss", "tp1", "tp2", "sl ", "breakout", "support", "resistance",
        "trend", "long", "short", "pips", "chart", "candle", "rsi", "macd", "ema", "sma", "fibonacci", "volume",
        "tradingview", "forex", "stocks", "crypto", "signal", "setup", "risk", "reward", "lot size", "leverage",
        "bullish", "bearish", "market", "position", "profit", "drawdown", "backtest",
    ]

    static let strategies = [
        "breakout", "support and resistance", "trend following", "scalping", "swing trading", "supply and demand",
        "order block", "fair value gap", "fvg", "liquidity", "smc", "ict", "fibonacci", "divergence",
        "moving average", "ema cross", "macd", "rsi", "bollinger", "vwap", "price action", "head and shoulders",
        "double top", "double bottom", "pullback", "retest", "grid", "martingale", "hedging", "dca", "news trading",
        "break of structure", "bos", "choch", "london session", "new york session", "asian session", "copy trading",
    ]

    /// Tickers that appear as words: indices, metals, crypto.
    static let namedInstruments = [
        "XAUUSD", "XAGUSD", "GOLD", "SILVER", "NAS100", "US100", "US30", "SPX500", "US500", "SPX", "GER40", "DAX",
        "UK100", "JP225", "NIKKEI", "BTC", "BTCUSD", "BTCUSDT", "ETH", "ETHUSD", "ETHUSDT", "SOL", "XRP", "DOGE",
        "BNB", "OIL", "WTI", "USOIL", "BRENT", "DXY", "QQQ", "SPY", "TSLA", "NVDA", "AAPL",
    ]
    static let currencies = ["EUR", "USD", "GBP", "JPY", "AUD", "NZD", "CAD", "CHF", "XAU", "XAG", "SGD", "MYR"]

    static let weekdays = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"]
}

@MainActor
final class TopicSorter: ObservableObject {
    static let shared = TopicSorter()

    @Published private(set) var infos: [String: ShotInfo] = [:]
    @Published private(set) var running = false
    @Published private(set) var status: String?

    private static let rulesVersion = 2

    private nonisolated static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("topics.json")
    }

    private init() {
        Task {
            let loaded = await Task.detached(priority: .utility) {
                (try? JSONDecoder().decode([String: ShotInfo].self, from: Data(contentsOf: Self.url))) ?? [:]
            }.value
            var kept = loaded
            // Rules changed: screenshots left unsorted or marked "little text" are looked at again.
            if UserDefaults.standard.integer(forKey: "topicRules") < Self.rulesVersion {
                kept = kept.filter { $0.value.kind != .other && $0.value.topic != "Little or no text" }
                UserDefaults.standard.set(Self.rulesVersion, forKey: "topicRules")
            }
            if infos.isEmpty { infos = kept }
        }
    }

    private func save() {
        let snapshot = infos
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: Self.url, options: .atomic) }
        }
    }

    /// Topics with their screenshots, biggest first; junk last.
    var groups: [(topic: String, kind: TopicKind, ids: [String])] {
        Dictionary(grouping: infos.values.filter { $0.kind != .other }, by: \.topic)
            .map { (topic: $0.key, kind: $0.value[0].kind, ids: $0.value.sorted { ($0.taken ?? .distantPast) > ($1.taken ?? .distantPast) }.map(\.id)) }
            .sorted { ($0.kind == .junk ? 1 : 0, -$0.ids.count) < ($1.kind == .junk ? 1 : 0, -$1.ids.count) }
    }
    var otherCount: Int { infos.values.filter { $0.kind == .other }.count }

    func shots(in topic: String) -> [ShotInfo] {
        infos.values.filter { $0.topic == topic }.sorted { ($0.taken ?? .distantPast) > ($1.taken ?? .distantPast) }
    }

    /// Sorts screenshots not sorted before. Carries on after the app is left, and waits while photos are sending.
    func sortNew() {
        guard !running, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        running = true
        let done = Set(infos.keys)
        Task {
            let job = BackgroundJob(title: "Sorting screenshots") {}
            defer { job.finish(); running = false }
            let (ids, all) = await Task.detached(priority: .utility) { Self.screenshots(skipping: done) }.value
            infos = infos.filter { all.contains($0.key) } // deleted screenshots drop out
            Diag.note("topics: sorting \(ids.count) screenshots")
            var failed = 0
            for (index, id) in ids.enumerated() {
                await BackgroundJob.giveWayToSending()
                if job.ended {
                    status = "Paused at \(index) of \(ids.count). Tap Sort to carry on."
                    save()
                    return
                }
                status = "Sorting screenshots: \(index + 1) of \(ids.count)"
                job.update(index, of: ids.count, "\(index + 1) of \(ids.count)")
                if let info = await Task.detached(priority: .utility, operation: { Self.sort(id) }).value { infos[id] = info } else { failed += 1 }
                if index % 50 == 49 { save() }
            }
            Diag.note("topics: done, \(failed) could not be read")
            // Screenshots with too little readable text often look just like ones already recognised (same game screens).
            let games = Dictionary(grouping: infos.values.filter { $0.kind == .game }, by: \.topic).mapValues { $0.map(\.id) }
            let unsure = infos.values.filter { $0.kind == .other || $0.topic == "Little or no text" }.map(\.id)
            if !games.isEmpty, !unsure.isEmpty, !job.ended {
                status = "Matching screenshots that look like your games…"
                job.update(ids.count, of: ids.count, "Matching look-alike screenshots")
                let matched = await Task.detached(priority: .utility) { Self.lookAlikes(unsure, games: games) }.value
                for (id, game) in matched {
                    guard let old = infos[id] else { continue }
                    infos[id] = ShotInfo(id: id, taken: old.taken, topic: game, kind: .game, achievement: old.achievement)
                }
                Diag.note("topics: \(matched.count) of \(unsure.count) matched by look")
            }
            status = nil
            save()
        }
    }

    /// Each unsure screenshot's game, when it looks close to that game's recognised screenshots.
    private nonisolated static func lookAlikes(_ unsure: [String], games: [String: [String]]) -> [String: String] {
        // Up to 40 examples per game keeps this quick.
        var examples: [(String, VNFeaturePrintObservation)] = []
        for (game, ids) in games {
            for id in ids.prefix(40) { if let print = featurePrint(id) { examples.append((game, print)) } }
        }
        guard !examples.isEmpty else { return [:] }
        var found: [String: String] = [:]
        for id in unsure {
            guard let print = featurePrint(id) else { continue }
            var best: (String, Float)?
            for (game, example) in examples {
                var distance: Float = .infinity
                try? example.computeDistance(&distance, to: print)
                if distance < (best?.1 ?? .infinity) { best = (game, distance) }
            }
            // shortcut: threshold tuned by eye; lower it if other screenshots get pulled into a game.
            if let best, best.1 < 0.5 { found[id] = best.0 }
        }
        return found
    }

    private nonisolated static func featurePrint(_ id: String) -> VNFeaturePrintObservation? {
        autoreleasepool {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.deliveryMode = .fastFormat
            options.isNetworkAccessAllowed = false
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

    /// Screenshots not sorted yet, and every screenshot still on the phone.
    private nonisolated static func screenshots(skipping done: Set<String>) -> ([String], Set<String>) {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "(mediaSubtypes & %d) != 0", PHAssetMediaSubtype.photoScreenshot.rawValue)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)] // newest first
        var ids: [String] = []
        var all = Set<String>()
        PHAsset.fetchAssets(with: .image, options: options).enumerateObjects { asset, _, _ in
            all.insert(asset.localIdentifier)
            if !done.contains(asset.localIdentifier) { ids.append(asset.localIdentifier) }
        }
        return (ids, all)
    }

    // MARK: Sorting one screenshot

    private nonisolated static func sort(_ id: String) -> ShotInfo? {
        autoreleasepool {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
            let options = PHImageRequestOptions()
            options.isSynchronous = true
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true // screenshots kept only in iCloud would otherwise never sort
            var image: CGImage?
            PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 1600, height: 1600), contentMode: .aspectFit, options: options) { result, _ in
                image = result?.cgImage
            }
            guard let image else { return nil } // only in iCloud for now; tried again next time
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false // tickers and game words aren't dictionary words
            try? VNImageRequestHandler(cgImage: image).perform([request])
            let observations = (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
            let all = observations.compactMap { $0.topCandidates(1).first?.string }
            // The status bar's clock and battery aren't part of the screenshot's subject.
            let body = observations.filter { $0.boundingBox.midY < 0.955 }.compactMap { $0.topCandidates(1).first?.string }
            return classify(id: id, taken: asset.creationDate, lines: body, allLines: all)
        }
    }

    nonisolated static func classify(id: String, taken: Date?, lines: [String], allLines: [String]) -> ShotInfo {
        let text = lines.joined(separator: "\n")
        let lower = text.lowercased()
        let words = lines.reduce(0) { $0 + $1.split(separator: " ").count }

        // Games first: their own name, or two of their words.
        var best: (rule: TopicRule, score: Int)?
        for rule in Rules.topics {
            let score = rule.names.filter(lower.contains).count * 2 + rule.words.filter(lower.contains).count
            if score >= 2, score > (best?.score ?? 0) { best = (rule, score) }
        }
        if let best {
            return ShotInfo(id: id, taken: taken, topic: best.rule.name, kind: best.rule.kind,
                            achievement: Rules.achievementWords.contains(where: lower.contains))
        }

        // Trading: instruments, trading words and the sites they came from.
        let instruments = findInstruments(text)
        let tradingHits = Rules.tradingWords.filter(lower.contains).count
        if tradingHits >= 3 || (!instruments.isEmpty && tradingHits >= 1) {
            return ShotInfo(id: id, taken: taken, topic: "Trading ideas", kind: .trading,
                            instruments: instruments, websites: findWebsites(text),
                            strategies: Rules.strategies.filter { lower.contains($0) })
        }

        // Home and lock screens, and screenshots with next to no text.
        if isLockScreen(allLines) { return ShotInfo(id: id, taken: taken, topic: "Lock and home screens", kind: .junk) }
        if isHomeScreen(lines) { return ShotInfo(id: id, taken: taken, topic: "Lock and home screens", kind: .junk) }
        if words < 3 { return ShotInfo(id: id, taken: taken, topic: "Little or no text", kind: .junk) }
        return ShotInfo(id: id, taken: taken, topic: "Other", kind: .other)
    }

    private nonisolated static func findInstruments(_ text: String) -> [String] {
        let upper = text.uppercased()
        var found = Set<String>()
        let tokens = upper.split { !$0.isLetter && !$0.isNumber && $0 != "/" && $0 != "$" }.map(String.init)
        for token in tokens {
            let plain = token.replacingOccurrences(of: "/", with: "")
            if Rules.namedInstruments.contains(plain) { found.insert(plain == "GOLD" ? "XAUUSD" : plain) }
            // Currency pairs such as EURUSD or GBP/JPY.
            if plain.count == 6, Rules.currencies.contains(String(plain.prefix(3))), Rules.currencies.contains(String(plain.suffix(3))),
               plain.prefix(3) != plain.suffix(3) {
                found.insert(plain)
            }
            // Stock tickers written as $TSLA.
            if token.hasPrefix("$"), (2...6).contains(token.count), token.dropFirst().allSatisfy(\.isLetter) { found.insert(String(token.dropFirst())) }
        }
        return found.sorted()
    }

    private nonisolated static func findWebsites(_ text: String) -> [String] {
        var found = Set<String>()
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                if let host = match.url?.host?.lowercased() {
                    found.insert(host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
                }
            }
        }
        return found.filter { $0.contains(".") && $0.count >= 5 }.sorted()
    }

    /// A big clock, a weekday and little else.
    private nonisolated static func isLockScreen(_ lines: [String]) -> Bool {
        let clock = lines.contains { $0.trimmingCharacters(in: .whitespaces).range(of: "^\\d{1,2}:\\d{2}$", options: .regularExpression) != nil }
        let weekday = lines.contains { line in Rules.weekdays.contains { line.lowercased().contains($0) } }
        let words = lines.reduce(0) { $0 + $1.split(separator: " ").count }
        return clock && weekday && words <= 25
    }

    /// Rows of one- or two-word app names.
    private nonisolated static func isHomeScreen(_ lines: [String]) -> Bool {
        guard lines.count >= 8 else { return false }
        let short = lines.filter { $0.split(separator: " ").count <= 2 && $0.count <= 14 }.count
        return Double(short) / Double(lines.count) >= 0.85
    }

    // MARK: Montages

    /// Up to 12 screenshots in a grid, achievements first.
    nonisolated static func montage(_ ids: [String]) -> UIImage? {
        let images: [UIImage] = ids.prefix(12).compactMap { id in
            autoreleasepool {
                guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
                let options = PHImageRequestOptions()
                options.isSynchronous = true
                options.deliveryMode = .highQualityFormat
                options.isNetworkAccessAllowed = true
                var image: UIImage?
                PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 900, height: 900), contentMode: .aspectFit, options: options) { result, _ in
                    image = result
                }
                return image
            }
        }
        guard images.count >= 2 else { return images.first }
        let columns = images.count <= 4 ? 2 : 3
        let rows = Int((Double(images.count) / Double(columns)).rounded(.up))
        let landscape = images.filter { $0.size.width > $0.size.height }.count * 2 > images.count
        let tile = landscape ? CGSize(width: 640, height: 360) : CGSize(width: 360, height: 780)
        let gap: CGFloat = 8
        let size = CGSize(width: CGFloat(columns) * tile.width + CGFloat(columns + 1) * gap,
                          height: CGFloat(rows) * tile.height + CGFloat(rows + 1) * gap)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            for (index, image) in images.enumerated() {
                let frame = CGRect(x: gap + CGFloat(index % columns) * (tile.width + gap), y: gap + CGFloat(index / columns) * (tile.height + gap),
                                   width: tile.width, height: tile.height)
                let scale = max(tile.width / image.size.width, tile.height / image.size.height)
                let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                context.cgContext.saveGState()
                UIBezierPath(roundedRect: frame, cornerRadius: 12).addClip()
                image.draw(in: CGRect(x: frame.midX - drawn.width / 2, y: frame.midY - drawn.height / 2, width: drawn.width, height: drawn.height))
                context.cgContext.restoreGState()
            }
        }
    }
}

// MARK: Screens

struct TopicsView: View {
    @ObservedObject var uploader: Uploader
    @ObservedObject private var sorter = TopicSorter.shared

    var body: some View {
        List {
            Section {
                Button(sorter.running ? "Sorting…" : sorter.infos.isEmpty ? "Sort my screenshots" : "Sort new screenshots") { sorter.sortNew() }
                    .disabled(sorter.running)
                if let status = sorter.status { Text(status).font(.caption).foregroundStyle(.secondary) }
            } footer: {
                Text("Works out what each screenshot is about from its text and layout, on this phone, without AI. Runs while the app is open and pauses while photos are sending.")
            }
            let groups = sorter.groups
            if !groups.isEmpty {
                Section("Topics") {
                    ForEach(groups, id: \.topic) { group in
                        NavigationLink { TopicDetail(uploader: uploader, topic: group.topic, kind: group.kind) } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(group.topic)
                                    Text(caption(group.kind, group.ids.count)).font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: group.kind == .game ? "gamecontroller" : group.kind == .trading ? "chart.line.uptrend.xyaxis" : "trash")
                            }
                        }
                    }
                }
            }
            if sorter.otherCount > 0 {
                Section {
                    Text("\(sorter.otherCount) other screenshots didn't match a topic.").foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Screenshots by topic")
    }

    private func caption(_ kind: TopicKind, _ count: Int) -> String {
        switch kind {
        case .game: return "\(count) screenshots · montage of your best moments"
        case .trading: return "\(count) screenshots · instruments, websites and strategies"
        case .junk: return "\(count) screenshots · probably safe to delete"
        case .other: return "\(count) screenshots"
        }
    }
}

private struct TopicDetail: View {
    @ObservedObject var uploader: Uploader
    let topic: String
    let kind: TopicKind
    @ObservedObject private var sorter = TopicSorter.shared
    @State private var montage: UIImage?
    @State private var making = false
    @State private var saved: Bool?
    @State private var filter: String?

    var body: some View {
        let shots = sorter.shots(in: topic)
        let backedUp = uploader.backedUp
        List {
            switch kind {
            case .game:
                let best = shots.filter(\.achievement)
                Section {
                    if let montage {
                        Image(uiImage: montage).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 8))
                        Button(saved == true ? "Saved to Photos" : saved == false ? "Couldn't save. Try again" : "Save montage to Photos") {
                            Task { saved = await save(montage) }
                        }
                        .disabled(saved == true)
                    } else {
                        Button(making ? "Making montage…" : "Make a montage") { make((best.isEmpty ? shots : best + shots.filter { !$0.achievement }).map(\.id)) }
                            .disabled(making || shots.count < 2)
                    }
                } footer: {
                    Text(best.isEmpty
                         ? "No wins or rank-ups spotted, so it uses your latest screenshots."
                         : "Starts with \(best.count) screenshot\(best.count == 1 ? "" : "s") that look like wins, MVPs or rank-ups.")
                }
            case .trading:
                tally("Instruments", shots.flatMap(\.instruments))
                tally("Strategies and indicators", shots.flatMap(\.strategies))
                let sites = count(shots.flatMap(\.websites))
                if !sites.isEmpty {
                    Section("Websites") {
                        ForEach(sites, id: \.0) { site, number in
                            if let url = URL(string: "https://\(site)") {
                                Link(destination: url) { LabeledContent(site, value: "\(number)") }
                            }
                        }
                    }
                }
            case .junk, .other:
                EmptyView()
            }
            Section {
                let ids = shots.filter { filter == nil || $0.instruments.contains(filter!) || $0.strategies.contains(filter!) }.map(\.id)
                NavigationLink {
                    PickView(uploader: uploader, title: filter ?? topic, groups: [ids], grouped: false)
                } label: {
                    Label(kind == .junk ? "Review and delete \(ids.count)" : "See all \(ids.count) screenshots\(filter.map { " about \($0)" } ?? "")",
                          systemImage: kind == .junk ? "trash" : "photo.on.rectangle")
                }
                if filter != nil { Button("Show all") { filter = nil } }
            } footer: {
                let unconfirmed = shots.filter { !backedUp.contains($0.id) }.count
                if unconfirmed > 0 {
                    Text("\(unconfirmed) of these aren't confirmed on the desktop yet, so they can't be deleted until they're sent and checked.")
                }
            }
        }
        .navigationTitle(topic)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func count(_ items: [String]) -> [(String, Int)] {
        Dictionary(grouping: items, by: { $0 }).map { ($0.key, $0.value.count) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
    }

    @ViewBuilder private func tally(_ title: String, _ items: [String]) -> some View {
        let counted = count(items)
        if !counted.isEmpty {
            Section(title) {
                ForEach(counted.prefix(15), id: \.0) { name, number in
                    Button { filter = name } label: {
                        LabeledContent(name.uppercased() == name ? name : name.capitalized, value: "\(number)")
                    }
                    .tint(.primary)
                }
            }
        }
    }

    private func make(_ ids: [String]) {
        making = true
        Task {
            montage = await Task.detached(priority: .userInitiated) { TopicSorter.montage(ids) }.value
            making = false
        }
    }

    private func save(_ image: UIImage) async -> Bool {
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.creationRequestForAsset(from: image) }
            return true
        } catch {
            return false
        }
    }
}
