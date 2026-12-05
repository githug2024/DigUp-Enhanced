#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Testing
@testable import DigUpKit

/// Global content de-duplication (requirement §11): the store and indexer treat files with identical bytes as one
/// content — embedded once, many paths — while moves, in-place edits and re-scans behave as before. These tests run
/// without a model (`FakeEmbedder`) and against real files in a scratch folder.
@Suite struct ContentDedupTests {
    let folder: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("DigUpDedupTests-\(UUID().uuidString)")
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

    // MARK: §11.1 — copies share one content, embedded once

    @Test func copiesOfTheSameBytesShareOneContent() throws {
        // A document with enough prose that it gets a vector chunk, not just keyword search.
        let bytes = Data("A detailed report on the quarterly earnings and customer growth strategy. Revenue increased steadily across all regions during the recent period.".utf8)
        _ = try write("a.txt", bytes: bytes)
        _ = try write("b.txt", bytes: bytes)

        let store = try store(in: folder)
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })

        // Two files, identical bytes: one content, two paths, embedded once.
        _ = try indexer.sync([folder])
        _ = try indexer.run()

        var contents = 0, paths = 0, segments = 0
        try store.db.query("SELECT COUNT(*) FROM content") { contents = Int($0.int(0)) }
        try store.db.query("SELECT COUNT(*) FROM files") { paths = Int($0.int(0)) }
        try store.db.query("SELECT COUNT(*) FROM segments WHERE kind != 'name' AND vec IS NOT NULL") { segments = Int($0.int(0)) }
        #expect(contents == 1)
        #expect(paths == 2)
        #expect(segments == 1)   // one set of vectors, not two
    }

    // MARK: §11.2 — move keeps the content, only the path changes

    @Test func movingAFileKeepsItsContent() throws {
        let bytes = Data("move me".utf8)
        let a = try write("a.txt", bytes: bytes)
        let store = try store(in: folder)
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        _ = try indexer.sync([folder])
        _ = try indexer.run()

        var before: Int64 = 0
        try store.db.query("SELECT content_id FROM files") { before = $0.int(0) }

        // Rename within the indexed folder (same inode, same size/mtime): a move, not a new content.
        let moved = folder.appendingPathComponent("renamed.txt")
        try FileManager.default.moveItem(at: a, to: moved)
        let second = try indexer.sync([folder])
        #expect(second.moved == 1)
        #expect(second.added == 0)

        var contents = 0, after: Int64 = 0
        try store.db.query("SELECT COUNT(*) FROM content") { contents = Int($0.int(0)) }
        try store.db.query("SELECT content_id FROM files") { after = $0.int(0) }
        #expect(contents == 1)
        #expect(after == before)
    }

    // MARK: §11.3 — an edit makes a new content; the old one becomes orphan and is cleaned up

    @Test func editingAFileCreatesANewContentAndCleansUpTheOld() throws {
        let url = try write("a.txt", bytes: Data("version one".utf8))
        let store = try store(in: folder)
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        _ = try indexer.sync([folder])
        _ = try indexer.run()
        var before = 0
        try store.db.query("SELECT COUNT(*) FROM content") { before = Int($0.int(0)) }
        #expect(before == 1)

        // Change the bytes and re-scan: requeued, re-hashed, a new content; the old one (no file points at it) is removed.
        try Data("version two!!".utf8).write(to: url)
        _ = try indexer.sync([folder])
        _ = try indexer.run()
        var after = 0
        try store.db.query("SELECT COUNT(*) FROM content") { after = Int($0.int(0)) }
        #expect(after == 1)
    }

    // MARK: §11.4 — idempotence: a second scan adds no content or segments

    @Test func rescanningIsIdempotent() throws {
        _ = try write("a.txt", bytes: Data("stable".utf8))
        let store = try store(in: folder)
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        _ = try indexer.sync([folder])
        _ = try indexer.run()
        var contents = 0, segments = 0
        try store.db.query("SELECT COUNT(*) FROM content") { contents = Int($0.int(0)) }
        try store.db.query("SELECT COUNT(*) FROM segments WHERE kind != 'name'") { segments = Int($0.int(0)) }

        let again = try indexer.sync([folder])
        #expect(again.added == 0 && again.changed == 0 && again.unchanged == 1)
        var contents2 = 0, segments2 = 0
        try store.db.query("SELECT COUNT(*) FROM content") { contents2 = Int($0.int(0)) }
        try store.db.query("SELECT COUNT(*) FROM segments WHERE kind != 'name'") { segments2 = Int($0.int(0)) }
        #expect(contents2 == contents && segments2 == segments)
    }

    // MARK: §11.5 — migration: search + paths survive an upgrade from a v5 database

    @Test func migrationBackfillsEveryFileWithAContent() throws {
        // Build a v5-shaped index by hand (simulating an old database), then reopen it and let migrateContent run.
        let dir = folder.appendingPathComponent("old-index")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try Database(path: dir.appendingPathComponent(IndexStore.mainFile).path)
        try db.execute("""
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE files(
                id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, kind TEXT NOT NULL, size INTEGER NOT NULL,
                mtime REAL NOT NULL, inode INTEGER NOT NULL, device INTEGER NOT NULL,
                state TEXT NOT NULL DEFAULT 'pending', detail TEXT, info TEXT, indexed_at REAL
            );
            CREATE INDEX files_inode ON files(device, inode);
            CREATE INDEX files_state ON files(state, kind);
            CREATE TABLE segments(
                id INTEGER PRIMARY KEY, file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE, kind TEXT NOT NULL,
                modality TEXT NOT NULL, loc REAL, loc_end REAL, excerpt TEXT, vec BLOB
            );
            CREATE INDEX segments_file ON segments(file);
            CREATE VIRTUAL TABLE fts USING fts5(name, body, original UNINDEXED, tokenize = "porter unicode61 remove_diacritics 2 categories 'L* N* Co M*'");
            INSERT INTO files(path, kind, size, mtime, inode, device, state) VALUES('/old/a.txt', 'doc', 4, 1.0, 1, 1, 'done');
            INSERT INTO segments(file, kind, modality) VALUES(1, 'chunk', 'text');
            PRAGMA user_version = 5;
            """)

        // Reopen with the current store: migration v5 → v6 runs, and the pre-existing file gains a content, its
        // segments a content pointer, and search paths still resolve.
        let store = try IndexStore(directory: dir)
        #expect(store.file.lastPathComponent == IndexStore.mainFile)
        var contents = 0, files = 0
        try store.db.query("SELECT COUNT(*) FROM content") { contents = Int($0.int(0)) }
        try store.db.query("SELECT COUNT(*) FROM files") { files = Int($0.int(0)) }
        #expect(contents == 1)
        #expect(files == 1)
        var algo = ""
        try store.db.query("SELECT hash_algo FROM content") { algo = $0.text(0) ?? "" }
        #expect(algo == "migrated")   // placeholder until the next sync re-hashes
        var contentID: Int64? = nil
        try store.db.query("SELECT content_id FROM files") { contentID = $0.int(0) }
        #expect(contentID != nil)
    }

    // MARK: §11.7 — streaming hashing doesn't buffer the whole file

    @Test func contentHashIsStreaming() throws {
        // 2 MB, a size a naive whole-file hash would want to buffer; the streaming hasher only ever holds one block.
        let chunk = Data(repeating: 0x5a, count: 1 << 20)
        let url = folder.appendingPathComponent("big.bin")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var whole = Data()
        whole.append(chunk)
        whole.append(chunk)
        try whole.write(to: url)

        let small = try ContentHasher.of(url, blockBytes: 64 << 10)
        #expect(small.bytes.count == 16)
        // Same bytes, larger block → same fingerprint (streaming is independent of block size).
        let large = try ContentHasher.of(url, blockBytes: 1 << 20)
        #expect(small.bytes == large.bytes)
        #expect(small.hex.count == 32)
    }

    // MARK: §11.8 — two folders with the same file converge on one content

    @Test func parallelScansOfTheSameFileConverge() throws {
        let subA = folder.appendingPathComponent("A")
        let subB = folder.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)
        try Data("twin".utf8).write(to: subA.appendingPathComponent("x.txt"))
        try Data("twin".utf8).write(to: subB.appendingPathComponent("x.txt"))

        let store = try store(in: folder)
        let indexer = try Indexer(store: store, options: IndexOptions(), makeEmbedder: { FakeEmbedder() })
        _ = try indexer.sync([subA])
        _ = try indexer.run()
        let second = try indexer.sync([subA, subB])
        #expect(second.dedupHits == 1)

        var contents = 0
        try store.db.query("SELECT COUNT(*) FROM content") { contents = Int($0.int(0)) }
        #expect(contents == 1)   // no unique-constraint crash, one content
    }
}
