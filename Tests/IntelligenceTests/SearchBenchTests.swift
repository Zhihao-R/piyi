import Testing
import Foundation
import CryptoKit
import Synchronization
@testable import Intelligence
@testable import Library

/// Search benchmark: runs the app's own search over the library in bench/search/corpus.json and saves what each query found.
///   SEARCH_BENCH=$PWD/bench/search SEARCH_STEP=understand swift test --filter SearchBench   # write titles, descriptions, key points for cards that lack them (cloud, costs money)
///   SEARCH_BENCH=$PWD/bench/search SEARCH_STEP=run SEARCH_MODE=local SEARCH_TAG=base swift test --filter SearchBench
///   SEARCH_BENCH=$PWD/bench/search SEARCH_STEP=run SEARCH_MODE=cloud SEARCH_TAG=base swift test --filter SearchBench
/// local: rules and local embeddings only, free. cloud: the judge model understands the sentence and reranks, as in the app; every answer is cached in cache/judge.json,
/// so a rerun only pays for questions not asked before. All cloud spending is added to spend.json and stops at SEARCH_CAP (USD, default 2)
@Suite struct SearchBench {
    static var env: [String: String] { ProcessInfo.processInfo.environment }

    @Test(.enabled(if: env["SEARCH_BENCH"] != nil), .timeLimit(.minutes(60)))
    func bench() async throws {
        let dir = URL(filePath: Self.env["SEARCH_BENCH"]!)
        let ledger = Ledger(file: dir.appending(path: "spend.json"), cap: Double(Self.env["SEARCH_CAP"] ?? "") ?? 2)
        switch Self.env["SEARCH_STEP"] ?? "run" {
        case "understand": try await understand(dir, ledger: ledger)
        case "probe": try await probe(dir)
        case "cost": try await cost(dir, ledger: ledger)
        default: try await run(dir, ledger: ledger, cloud: Self.env["SEARCH_MODE"] == "cloud", tag: Self.env["SEARCH_TAG"] ?? "run")
        }
    }

    // MARK: Library

    struct Entry: Decodable, Sendable {
        var key: String
        var kind: Kind
        var form: Form?
        var days: Int
        var title: String?
        var source: String?
        var url: String?
        var format: String?
        var text: String?
        var body: String?
        var cover: String?
        var generated: Written?
    }

    /// What understanding wrote, as stored in corpus.json (sample board) or generated.json (written by the understand step)
    struct Written: Codable, Sendable {
        var title: String
        var caption: String
        var detail: String?
        var tags: [String]
        var summary: String?
        /// Fingerprint of the text it was written from: written again if the text changed
        var basis: String?
    }

    static let now = Date(timeIntervalSince1970: 1_796_601_600)

    static func card(_ e: Entry, id: Int64) -> Card {
        var c = Card(kind: e.kind, collectedAt: now.addingTimeInterval(-Double(e.days) * 86_400))
        c.id = id
        (c.form, c.title, c.source, c.url, c.format, c.text, c.body, c.cover) = (e.form, e.title, e.source, e.url, e.format, e.text, e.body, e.cover.map(fileName))
        c.extraction = .complete
        if let g = e.generated { c.apply(Generated(title: g.title, caption: g.caption, detail: g.detail, tags: g.tags, summary: g.summary)) }
        return c
    }

    static func fileName(_ cover: String) -> String { String(cover.split(separator: "/").last!) }

    static func basis(_ e: Entry) -> String { FileStore.fingerprint(Data(((e.title ?? "") + (e.text ?? "") + (e.body ?? "")).utf8)) }

    /// corpus.json with generated.json laid over it
    static func library(_ dir: URL) throws -> [Entry] {
        var entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: dir.appending(path: "corpus.json")))
        let written = (try? JSONDecoder().decode([String: Written].self, from: Data(contentsOf: dir.appending(path: "generated.json")))) ?? [:]
        for i in entries.indices where entries[i].generated == nil {
            if let w = written[entries[i].key], w.basis == basis(entries[i]) { entries[i].generated = w }
        }
        return entries
    }

    static func cloud() -> Cloud {
        let key = env["OPENROUTER_API_KEY"] ?? KeyFile.key(for: Vendor.openRouter.rawValue)
        return Cloud(CloudSetup(), key: { $0 == .openRouter ? key : nil })
    }

    // MARK: Understand

    func understand(_ dir: URL, ledger: Ledger) async throws {
        let entries = try Self.library(dir)
        let file = dir.appending(path: "generated.json")
        let written = Shared((try? JSONDecoder().decode([String: Written].self, from: Data(contentsOf: file))) ?? [:])
        let todo = entries.enumerated().filter { $0.element.generated == nil }
        let cloud = Self.cloud()
        let store = try temporaryStore()
        let understander = Understander(store: store, gateway: Gateway(embedder: nil, generators: [cloud]), progress: {})
        print("理解：\(todo.count) 张待写，已花 \(ledger.total) 美元")
        let done = Shared(0)
        func save() throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(written.withLock { $0 }).write(to: file)
        }
        var pending = todo.makeIterator()
        try await withThrowingTaskGroup(of: Void.self) { group in
            func next() -> Bool {
                // Stop queuing when the next cards could go past the cap: leave room for what's still out
                guard ledger.total + cloud.spent < ledger.cap - 0.05, let (i, e) = pending.next() else { return false }
                group.addTask {
                    guard let g = try? await understander.write(Self.card(e, id: Int64(i + 1))) else { return }
                    written.withLock { $0[e.key] = Written(title: g.title, caption: g.caption, detail: g.detail, tags: g.tags, summary: g.summary, basis: Self.basis(e)) }
                    let n = done.withLock { $0 += 1; return $0 }
                    if n % 25 == 0 { print("\(n)/\(todo.count)，本次 \(cloud.spent) 美元") }
                }
                return true
            }
            for _ in 0..<8 { if !next() { break } }
            for try await _ in group {
                if done.withLock({ $0 }) % 25 == 0 { try save() }
                _ = next()
            }
        }
        try save()
        ledger.add(cloud.spent, for: "understand")
        print("理解完成 \(done.withLock { $0 })/\(todo.count)，本次 \(cloud.spent) 美元，累计 \(ledger.total)")
    }

    /// The library as the app would store it: colors from the covers, the card's vector and its passages' vectors (cached by the text they're computed from)
    static func rows(_ entries: [Entry], store: Store, seed: URL, embedder: LocalEmbedder, vectors: VectorCache) async throws -> [SearchRow] {
        var rows: [SearchRow] = []
        for (i, e) in entries.enumerated() {
            var card = Self.card(e, id: Int64(i + 1))
            if let cover = e.cover {
                let to = store.files.url(of: Self.fileName(cover))
                try? FileManager.default.copyItem(at: seed.appending(path: cover), to: to)
                card.colors = ColorAnalysis.json(ofImageAt: to)
            }
            let text = Prompt.vectorText(card)
            let v = try await vectors.vector(for: text) { try await embedder.embed(text, as: .card) }
            var passages: [[Float]] = []
            for text in Prompt.passageTexts(card) { passages.append(try await vectors.vector(for: text) { try await embedder.embed(text, as: .card) }) }
            let stored = Vector(cardID: card.id!, model: embedder.model, basis: "", values: v, passages: passages)
            rows.append(SearchRow(card: card, vector: stored.data, model: embedder.model, boards: [], passages: stored.passages))
        }
        try vectors.save()
        return rows
    }

    // MARK: Cost

    /// What one search really costs and how long each step takes: no judge cache, every query asked afresh, questions answered for real.
    /// Queries run one at a time with a pause after each, so background judging started while understanding lands on its own query
    func cost(_ dir: URL, ledger: Ledger) async throws {
        let entries = try Self.library(dir)
        let store = try temporaryStore()
        let seed = dir.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources/Piyi/Resources/Seed")
        let embedder = LocalEmbedder(file: LocalModel.file(in: Store.defaultRoot))
        defer { embedder.unload() }
        let vectors = VectorCache(file: dir.appending(path: "cache/vectors.plist"))
        let rows = try await Self.rows(entries, store: store, seed: seed, embedder: embedder, vectors: vectors)
        let cloudAPI = Self.cloud()
        let gateway = Gateway(embedder: embedder, generators: [cloudAPI], judges: [Jev(via: cloudAPI)], judging: [cloudAPI])
        let searcher = Searcher(store: store, gateway: gateway)
        await searcher.replaceCards(rows.map { Searcher.searchCard($0, model: embedder.model) })
        try #require(ledger.total < ledger.cap - 0.2, "离花费上限太近")
        _ = try await embedder.embed("预热", as: .query)

        struct Line: Encodable {
            var id: String, text: String, intent: String, visual: Bool, candidates: Int
            var understand: Double, coarse: Double, rerank: Double, answer: Double, usd: Double
        }
        var lines: [Line] = []
        for set in ["dev", "holdout"] {
            guard let data = try? Data(contentsOf: dir.appending(path: "queries/\(set).json")) else { continue }
            for spec in try JSONDecoder().decode([Spec].self, from: data) {
                guard ledger.total + cloudAPI.spent < ledger.cap - 0.1 else { break }
                var filters = Filters()
                filters.kinds = Set(spec.kinds ?? [])
                filters.days = spec.days
                filters.color = spec.color
                let before = cloudAPI.spent
                var t = Date.now
                let q = await searcher.interpret(spec.text, filters: filters, online: true)
                let understand = Date.now.timeIntervalSince(t)
                t = .now
                let found = await searcher.coarse(q)
                let coarse = Date.now.timeIntervalSince(t)
                var rerank = 0.0, answer = 0.0
                if q.intent == .find {
                    t = .now
                    _ = await searcher.find(q, online: true)
                    rerank = Date.now.timeIntervalSince(t) - coarse
                } else if q.intent == .ask {
                    t = .now
                    _ = await searcher.sources(q, online: true)
                    rerank = Date.now.timeIntervalSince(t)
                    t = .now
                    _ = await searcher.ask(q, online: true)
                    // ask() looks the sources up again; the second lookup is answered from the same judging and costs nothing
                    answer = Date.now.timeIntervalSince(t)
                }
                try await Task.sleep(for: .seconds(2))
                lines.append(Line(id: spec.id, text: spec.text, intent: q.intent.rawValue, visual: q.visual,
                                  candidates: Searcher.candidates(found.shown, found.ranked).count,
                                  understand: understand, coarse: coarse, rerank: max(rerank, 0), answer: answer, usd: cloudAPI.spent - before))
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try lines.map { String(decoding: try encoder.encode($0), as: UTF8.self) }.joined(separator: "\n")
            .write(to: dir.appending(path: "runs/cost.jsonl"), atomically: true, encoding: .utf8)
        ledger.add(cloudAPI.spent, for: "cost")
        print("成本实测：\(lines.count) 句，共 \(cloudAPI.spent) 美元，累计 \(ledger.total)")
    }

    // MARK: Probe

    /// What reranking would be shown for some cards: SEARCH_PROBE="句子|key1,key2". Local only, nothing is asked
    func probe(_ dir: URL) async throws {
        let parts = Self.env["SEARCH_PROBE"]!.split(separator: "|").map(String.init)
        let entries = try Self.library(dir)
        let q = QueryRules.parse(parts[0])
        print("理解：\(q.semantic) 词：\(q.tokens)")
        for key in parts[1].split(separator: ",").map(String.init) {
            guard let i = entries.firstIndex(where: { $0.key == key }) else { continue }
            let card = Self.searchCard(Self.card(entries[i], id: Int64(i + 1)))
            print("\(key)：\(card.brief)\n  要点：\(card.points ?? "无")\n  字面最接近的段落：\(Searcher.passage(in: card.text, for: q.tokens) ?? "无")（意思最接近的那段要有向量，这里不算）")
        }
    }

    static func searchCard(_ card: Card) -> SearchCard {
        Searcher.searchCard(SearchRow(card: card, vector: nil, model: nil, boards: []), model: nil)
    }

    // MARK: Run

    struct Spec: Decodable {
        var id: String
        var text: String
        var type: String
        /// Filter buttons pressed: kinds, days, color
        var kinds: [Kind]?
        var days: Int?
        var color: ColorName?
        /// 2 = exactly what's wanted, 1 = related
        var relevant: [String: Int]
    }

    struct Outcome: Encodable {
        var id: String
        var intent: String
        var semantic: String
        var kinds: [String]
        var days: Int?
        var colors: [String]
        var visual: Bool
        /// What gathers in front of you, in order (cards a question is based on, for questions)
        var shown: [String]
        /// Rough search order, for telling where a wanted card was lost
        var ranked: [String]
        /// Handed to reranking
        var candidates: [String]
        var seconds: Double
    }

    func run(_ dir: URL, ledger: Ledger, cloud online: Bool, tag: String) async throws {
        let entries = try Self.library(dir)
        let store = try temporaryStore()
        let seed = dir.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources/Piyi/Resources/Seed")
        let embedder = LocalEmbedder(file: LocalModel.file(in: Store.defaultRoot))
        try #require(embedder.isReady)
        defer { embedder.unload() }

        // Cards, their colors and covers, and embeddings (cached by the text they're computed from)
        let vectors = VectorCache(file: dir.appending(path: "cache/vectors.plist"))
        let rows = try await Self.rows(entries, store: store, seed: seed, embedder: embedder, vectors: vectors)
        let keys = Dictionary(uniqueKeysWithValues: entries.enumerated().map { (Int64($0.offset + 1), $0.element.key) })

        let cloudAPI = Self.cloud()
        let cache = JudgeCache(file: dir.appending(path: "cache/judge.json"))
        let judges: [any Judgment] = online ? [Cached(Jev(via: cloudAPI), cache: cache), Cached(GeneratedJudgment(generation: cloudAPI, careful: false), cache: cache)] : []
        let gateway = Gateway(embedder: embedder, generators: online ? [cloudAPI] : [], judges: judges, judging: [])
        let searcher = Searcher(store: store, gateway: gateway)
        await searcher.replaceCards(rows.map { Searcher.searchCard($0, model: embedder.model) })
        if online { try #require(ledger.total < ledger.cap, "云端花费已到上限 \(ledger.cap) 美元") }

        let decoder = JSONDecoder()
        for set in ["dev", "holdout"] {
            guard let data = try? Data(contentsOf: dir.appending(path: "queries/\(set).json")) else { continue }
            let specs = try decoder.decode([Spec].self, from: data)
            var outcomes: [Outcome] = []
            for spec in specs {
                if online, ledger.total + cloudAPI.spent >= ledger.cap { print("到达花费上限，停在 \(spec.id)"); break }
                var filters = Filters()
                filters.kinds = Set(spec.kinds ?? [])
                filters.days = spec.days
                filters.color = spec.color
                let start = Date.now
                let q = await searcher.interpret(spec.text, filters: filters, online: online)
                let found = await searcher.coarse(q)
                let shown: [Int64] = switch q.intent {
                // A question: the cards handed to the model to answer from (the answer itself isn't written here)
                case .ask: await searcher.sources(q, online: online).sources.map(\.id)
                case .find: await searcher.find(q, online: online)
                // Drawing a card and inspiration don't search: nothing gathers for a find
                case .draw, .inspire: []
                }
                outcomes.append(Outcome(id: spec.id, intent: q.intent.rawValue, semantic: q.semantic, kinds: q.kinds.map(\.rawValue).sorted(), days: q.days,
                                        colors: q.colors.map(\.rawValue), visual: q.visual, shown: shown.compactMap { keys[$0] },
                                        ranked: found.ranked.prefix(60).compactMap { keys[$0] },
                                        candidates: Searcher.candidates(found.shown, found.ranked).compactMap { keys[$0] },
                                        seconds: Date.now.timeIntervalSince(start)))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let out = dir.appending(path: "runs/\(tag)-\(online ? "cloud" : "local").\(set).jsonl")
            try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            try outcomes.map { String(decoding: try encoder.encode($0), as: UTF8.self) }.joined(separator: "\n").write(to: out, atomically: true, encoding: .utf8)
            print("\(set)：\(outcomes.count) 句 → \(out.lastPathComponent)")
        }
        try cache.save()
        if online { ledger.add(cloudAPI.spent, for: "run \(tag)") }
        print("本次云端 \(cloudAPI.spent) 美元，累计 \(ledger.total)")
    }
}

/// A value several tasks change
final class Shared<T: Sendable>: Sendable {
    private let value: Mutex<T>
    init(_ value: T) { self.value = Mutex(value) }
    func withLock<R: Sendable>(_ body: (inout T) -> R) -> R { value.withLock { body(&$0) } }
}

/// Running total of cloud spending across all benchmark runs
final class Ledger: Sendable {
    let file: URL
    let cap: Double
    private let state: Mutex<[String: Double]>

    init(file: URL, cap: Double) {
        self.file = file
        self.cap = cap
        state = Mutex((try? JSONDecoder().decode([String: Double].self, from: Data(contentsOf: file))) ?? [:])
    }

    var total: Double { state.withLock { $0.values.reduce(0, +) } }

    func add(_ usd: Double, for what: String) {
        let all = state.withLock { s in
            s["\(ISO8601DateFormatter().string(from: .now)) \(what)"] = usd
            return s
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(all).write(to: file)
    }
}

/// Embeddings by the fingerprint of their text
final class VectorCache: @unchecked Sendable {
    let file: URL
    private var vectors: [String: [Float]]

    init(file: URL) {
        self.file = file
        vectors = (try? PropertyListDecoder().decode([String: [Float]].self, from: Data(contentsOf: file))) ?? [:]
    }

    func vector(for text: String, compute: () async throws -> [Float]) async throws -> [Float] {
        let key = FileStore.fingerprint(Data(text.utf8))
        if let v = vectors[key] { return v }
        let v = try await compute()
        vectors[key] = v
        return v
    }

    func save() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(vectors).write(to: file)
    }
}

/// Judge answers by the exact question asked: who, facts, questions, options, images
final class JudgeCache: Sendable {
    let file: URL
    private let answers: Mutex<[String: [[Double]]]>

    init(file: URL) {
        self.file = file
        answers = Mutex((try? JSONDecoder().decode([String: [[Double]]].self, from: Data(contentsOf: file))) ?? [:])
    }

    /// Stored as [choice, confidence, probabilities...]; answers saved before round 13 have no probabilities
    func get(_ key: String) -> [Verdict]? {
        answers.withLock { $0[key] }?.map { Verdict(choice: Int($0[0]), confidence: $0[1], probabilities: $0.count > 2 ? Array($0.dropFirst(2)) : nil) }
    }
    func set(_ key: String, _ v: [Verdict]) { answers.withLock { $0[key] = v.map { [Double($0.choice), $0.confidence] + ($0.probabilities ?? []) } } }

    func save() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(answers.withLock { $0 }).write(to: file)
    }
}

struct Cached: Judgment {
    let inner: any Judgment
    let cache: JudgeCache

    init(_ inner: any Judgment, cache: JudgeCache) { (self.inner, self.cache) = (inner, cache) }

    var name: String { inner.name }
    var isReady: Bool { inner.isReady }
    var seesImages: Bool { inner.seesImages }
    var sureEnough: Double { inner.sureEnough }

    static func describe(_ q: Question) -> String {
        q.text + "|" + q.options.joined(separator: "/")
    }

    func key(_ parts: [String], images: [Data]) -> String {
        let text = ([inner.name] + parts + images.map { FileStore.fingerprint($0) }).joined(separator: "\u{1}")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func judge(_ facts: Facts, _ questions: [Question], images: [Data]) async throws -> [Verdict] {
        let k = key(facts.map { "\($0.name)=\($0.text)" } + questions.map(Self.describe), images: images)
        if let v = cache.get(k) { return v }
        let v = try await inner.judge(facts, questions, images: images)
        cache.set(k, v)
        return v
    }

    /// Cached item by item, so when the candidates change only new cards are asked (ones already judged keep their answer)
    func judge(each items: [String], _ question: Question, about facts: Facts, images: [Data]) async throws -> [Verdict] {
        let base = facts.map { "\($0.name)=\($0.text)" } + [Self.describe(question)]
        // With images attached, the numbering of "image n" depends on the whole batch: cache the batch as one
        guard images.isEmpty else {
            let k = key(base + items, images: images)
            if let v = cache.get(k) { return v }
            let v = try await inner.judge(each: items, question, about: facts, images: images)
            cache.set(k, v)
            return v
        }
        let keys = items.map { key(base + [$0], images: []) }
        // Graded answers from Jev saved before round 13 lack probabilities, which reranking now orders by: ask those again
        let graded = if case .grade = question.answers { inner.name.contains("Jev") } else { false }
        let known = keys.map { cache.get($0)?.first.flatMap { graded && $0.probabilities == nil ? nil : $0 } }
        let missing = items.indices.filter { known[$0] == nil }
        guard !missing.isEmpty else { return known.map { $0! } }
        let fresh = try await inner.judge(each: missing.map { items[$0] }, question, about: facts, images: [])
        for (i, v) in zip(missing, fresh) { cache.set(keys[i], [v]) }
        var out = known
        for (i, v) in zip(missing, fresh) { out[i] = v }
        return out.map { $0! }
    }
}
