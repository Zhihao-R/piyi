import Testing
import Foundation
import Synchronization
@testable import Intelligence
@testable import Library

/// Records the questions sorting would send to the judge, answering "no" to all: the benchmark asks the real models afterwards
final class RecordingJudge: Judgment, Sendable {
    let name = "记录", seesImages = false, sureEnough = 0.85
    let asked = Mutex<[String]>([])
    var isReady: Bool { true }

    func judge(_ facts: Facts, _ questions: [Question], images: [Data]) async throws -> [Verdict] {
        asked.withLock { $0 = questions.map(\.text) }
        return questions.map { _ in Verdict(choice: 1, confidence: 1) }
    }
}

/// Sorting benchmark, step one: SORT_BENCH=bench/sorting swift test --filter SortBench
/// Reads boards.json and cards.json there, computes real local embeddings, lets sorting pick candidate boards and write its questions, and saves them to tasks.json.
/// No cloud model is called here; bench/sorting/run.py asks the models
@Suite struct SortBench {
    struct Spec: Decodable {
        struct Board: Decodable { var name: String; var rule: String?; var have: [String]; var new: [String] }
        var boards: [Board]
        var also: [String: [String]]
        var maybe: [String: [String]]
        var none: [String]
    }
    struct Page: Decodable { var title: String; var text: String }
    struct Task: Encodable {
        struct Candidate: Encodable { var board: String; var question: String; var label: String }
        var card: String
        var brief: String
        var belongs: [String]
        var candidates: [Candidate]
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SORT_BENCH"] != nil))
    func writesTasks() async throws {
        let dir = URL(filePath: ProcessInfo.processInfo.environment["SORT_BENCH"]!)
        let spec = try JSONDecoder().decode(Spec.self, from: Data(contentsOf: dir.appending(path: "boards.json")))
        let pages = try JSONDecoder().decode([String: Page].self, from: Data(contentsOf: dir.appending(path: "cards.json")))
        let embedder = LocalEmbedder(file: LocalModel.file(in: Store.defaultRoot))
        try #require(embedder.isReady)
        let judge = RecordingJudge()
        let gateway = Gateway(embedder: embedder, generators: [], judges: [judge])

        var boards: [Board] = [], cards: [SearchCard] = [], titles: [Int64: String] = [:], fresh: [Int64] = []
        var truth: [String: Set<String>] = [:]
        func add(_ title: String, on board: Int64?, sortable: Bool) async throws {
            guard let page = pages[title] else { return }
            let id = Int64(cards.count + 1)
            // Same text the app embeds and shows the model for a card with no generated description: title and the start of the body
            let vector = try await embedder.embed("\(page.title)。\(page.text.prefix(600))", as: .card)
            let brief = Searcher.brief(label: "网页", title: page.title, caption: nil, detail: nil, tags: [], excerpt: page.text)
            cards.append(SearchCard(id: id, kind: .web, collectedAt: .now, text: "", colors: nil, vector: vector, boards: board.map { [$0] } ?? [], brief: brief))
            titles[id] = title
            if sortable { fresh.append(id) }
        }
        for (n, b) in spec.boards.enumerated() {
            var board = Board(name: b.name)
            board.id = Int64(n + 1)
            board.rule = b.rule
            boards.append(board)
            for title in b.have { try await add(title, on: board.id, sortable: false) }
            for title in b.new {
                truth[title, default: []].insert(b.name)
                try await add(title, on: nil, sortable: true)
            }
        }
        for title in spec.none { try await add(title, on: nil, sortable: true) }
        for (title, names) in spec.also where truth[title] != nil { truth[title]!.formUnion(names) }

        let snapshot = Sorter.Snapshot(cards: cards, boards: boards, entries: [:], model: embedder.model)
        let sorter = Sorter(store: try temporaryStore(), gateway: gateway, placer: OriginPlacer()) { _ in }
        var tasks: [Task] = []
        for id in fresh {
            let title = titles[id]!
            let scored = try #require(await sorter.score(id, in: snapshot))
            let questions = scored.isEmpty ? [] : judge.asked.withLock { $0 }
            let belongs = truth[title] ?? []
            tasks.append(Task(card: title, brief: snapshot.cards[id]!.brief, belongs: belongs.sorted(), candidates: zip(scored, questions).map { s, q in
                let name = snapshot.boards[s.board]!.name
                return .init(board: name, question: q, label: belongs.contains(name) ? "yes" : spec.maybe[title]?.contains(name) == true ? "maybe" : "no")
            }))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
        try encoder.encode(tasks).write(to: dir.appending(path: "tasks.json"))
        embedder.unload()
        print("分拣测试集：\(tasks.count) 张待分拣，\(tasks.map(\.candidates.count).reduce(0, +)) 个判断")
    }
}
