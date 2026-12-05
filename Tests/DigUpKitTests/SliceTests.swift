import Foundation
import Testing
@testable import DigUpKit

/// Index slice export/import/forget (requirement §4): a chosen subfolder's index can be pulled out into a self-contained
/// `.sqlite` slice, merged into another index (de-dup, no re-embedding), or dropped from this one. Runs without a model.
@Suite struct SliceTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpSliceTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    func write(_ name: String, bytes: Data) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }

    func store(in folder: URL) throws -> IndexStore {
        try IndexStore(directory: folder.appendingPathComponent("index"))
    }

    @Test func exportCarriesOnlyTheChosenFolder() throws {
        let doc = Data("A quarterly earnings report with regional figures and customer growth analysis.".utf8)
        let subA = folder.appendingPathComponent("A")
        let subB = folder.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)
        try doc.write(to: subA.appendingPathComponent("x.txt"))
        try doc.write(to: subB.appendingPathComponent("x.txt"))

        let store = try store(in: folder)
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        _ = try indexer.sync([folder])
        _ = try indexer.run()

        // Export only A: 1 file, 1 content (the content's B path must not come along).
        let sliceURL = folder.appendingPathComponent("slice.sqlite")
        let exported = try store.exportSlice(roots: [subA.path], to: sliceURL)
        #expect(exported == 1)

        let slice = try IndexStore(directory: sliceURL.deletingLastPathComponent(), file: sliceURL.lastPathComponent)
        var files = 0, contents = 0
        try slice.db.query("SELECT COUNT(*) FROM files") { files = Int($0.int(0)) }
        try slice.db.query("SELECT COUNT(*) FROM content") { contents = Int($0.int(0)) }
        #expect(files == 1)
        #expect(contents == 1)

        // The vector came along.
        var vectors = 0
        try slice.db.query("SELECT COUNT(*) FROM segments WHERE vec IS NOT NULL") { vectors = Int($0.int(0)) }
        #expect(vectors == 1)
    }

    @Test func importMergesWithoutDuplicatingContent() throws {
        let doc = Data("Meeting notes about the marketing campaign and its launch timeline.".utf8)
        let src = folder.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try doc.write(to: src.appendingPathComponent("note.txt"))

        let srcStore = try store(in: folder.appendingPathComponent("srcindex"))
        let srcIndexer = try Indexer(store: srcStore, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        _ = try srcIndexer.sync([src])
        _ = try srcIndexer.run()
        let sliceURL = folder.appendingPathComponent("slice.sqlite")
        _ = try srcStore.exportSlice(roots: [src.path], to: sliceURL)

        // Import into a fresh index: 1 content, 1 file, 1 vector.
        let dstStore = try store(in: folder.appendingPathComponent("dstindex"))
        let imported = try dstStore.importSlice(from: sliceURL)
        #expect(imported == 1)
        var contents = 0, files = 0, vectors = 0
        try dstStore.db.query("SELECT COUNT(*) FROM content") { contents = Int($0.int(0)) }
        try dstStore.db.query("SELECT COUNT(*) FROM files") { files = Int($0.int(0)) }
        try dstStore.db.query("SELECT COUNT(*) FROM segments WHERE vec IS NOT NULL") { vectors = Int($0.int(0)) }
        #expect(contents == 1)
        #expect(files == 1)
        #expect(vectors == 1)

        // Import the same slice again: content reused, the path already exists so it's re-pointed, not duplicated.
        let again = try dstStore.importSlice(from: sliceURL)
        var contents2 = 0, files2 = 0
        try dstStore.db.query("SELECT COUNT(*) FROM content") { contents2 = Int($0.int(0)) }
        try dstStore.db.query("SELECT COUNT(*) FROM files") { files2 = Int($0.int(0)) }
        #expect(contents2 == 1)
        #expect(files2 == 1)
    }

    @Test func forgetDropsFilesAndOrphanContents() throws {
        let doc = Data("A design document describing the component architecture.".utf8)
        let subA = folder.appendingPathComponent("A")
        let subB = folder.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)
        try doc.write(to: subA.appendingPathComponent("d.txt"))
        try Data("Unrelated notes in folder B.".utf8).write(to: subB.appendingPathComponent("e.txt"))

        let store = try store(in: folder)
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        _ = try indexer.sync([folder])
        _ = try indexer.run()
        var before = 0
        try store.db.query("SELECT COUNT(*) FROM content") { before = Int($0.int(0)) }
        #expect(before == 2)

        // Forget A: its file goes, its content (unreferenced now) goes too; B stays.
        let gone = try store.forget(roots: [subA.path])
        #expect(gone == 1)
        var files = 0, contents = 0
        try store.db.query("SELECT COUNT(*) FROM files") { files = Int($0.int(0)) }
        try store.db.query("SELECT COUNT(*) FROM content") { contents = Int($0.int(0)) }
        #expect(files == 1)
        #expect(contents == 1)
    }
}
