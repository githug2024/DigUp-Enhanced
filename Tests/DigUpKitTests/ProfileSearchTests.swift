import Foundation
import Testing
@testable import DigUpKit

/// Search-profile candidate filtering: `Searcher.search(roots:)` narrows candidates *before* scoring, so a file outside
/// the chosen folders can't crowd the profile's results out of the top-k. Runs without a model (FakeEmbedder).
@Suite struct ProfileSearchTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpProfileTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func store() throws -> IndexStore {
        try IndexStore(directory: folder.appendingPathComponent("index"))
    }

    @Test func rootsNarrowTheCandidatesBeforeScoring() throws {
        // Two folders, each with one distinctive document.
        let subA = folder.appendingPathComponent("Work")
        let subB = folder.appendingPathComponent("Games")
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)
        try Data("quarterly earnings report with regional figures".utf8).write(to: subA.appendingPathComponent("report.txt"))
        try Data("walkthrough of the final boss fight in the dungeon".utf8).write(to: subB.appendingPathComponent("guide.txt"))

        let store = try store()
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        _ = try indexer.sync([folder])
        _ = try indexer.run()

        let searcher = try Searcher(store: store, loadVectors: false)

        // Unscoped: both folders are candidates.
        let all = try searcher.search("earnings figures", queryVector: nil, roots: nil)
        #expect(!all.isEmpty)

        // Scoped to Work only: the Games document must not come back, whatever its score.
        let work = try searcher.search("boss fight dungeon", queryVector: nil, roots: [subA.path])
        #expect(work.allSatisfy { !$0.path.contains("Games") })
        #expect(work.allSatisfy { $0.path.contains("Work") })

        // Scoped to Games only: the Work document must not come back.
        let games = try searcher.search("earnings figures", queryVector: nil, roots: [subB.path])
        #expect(games.allSatisfy { !$0.path.contains("Work") })

        // A query for content that only exists in Games, scoped to Work, finds nothing from Games.
        let wrongScope = try searcher.search("boss fight dungeon", queryVector: nil, roots: [subA.path])
        #expect(wrongScope.allSatisfy { $0.path.contains("Work") })
    }
}
