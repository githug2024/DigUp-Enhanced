import Foundation

/// A file as the index knows it.
public struct FileRecord: Sendable {
    public let id: Int64
    public let path: String
    public let kind: FileKind
    public let size: Int64
    public let mtime: Double
    public let inode: UInt64
    public let device: UInt64
    public let state: String
    /// Why it was skipped or failed, or how far a long file has been read.
    public let detail: String?
    /// The content this file's bytes belong to (`files.content_id`); nil when it hasn't been linked yet (a just-synced
    /// file before indexing, or one whose content is still being determined). Defaults to nil so pre-de-dup callers
    /// that built a `FileRecord` by hand keep compiling.
    public var contentID: Int64? = nil
}

/// The on-disk index: one SQLite file with files, their segments (with fp16 vectors), and an FTS5 table.
///
/// Vectors live in the same database as everything else, so a crash can never leave them out of step with the
/// rows that describe them. At this scale (~20k vectors, ~30 MB) brute-force search over an in-memory copy is a
/// few milliseconds; no vector database needed.
public final class IndexStore {
    public let directory: URL
    public let db: Database
    static let schemaVersion: Int64 = 7

    /// Keyword search's tokenizer. Marks (M*) count as letters, so Bengali vowel signs and Arabic harakat stay inside
    /// their words: by default SQLite splits on them ("কলকাতায়" became "কলক", "ত", "য").
    static let tokenizer = "porter unicode61 remove_diacritics 2 categories 'L* N* Co M*'"
    /// Keyword search's table: words are matched in `body`, normalized (`SearchText`); `original` keeps the text as it's
    /// written when normalizing changed it (Arabic with hamza or harakat, Bengali with joiners), for showing it.
    static let ftsColumns = "name, body, original UNINDEXED, tokenize = \"\(tokenizer)\""

    /// When set, `pending`, `pendingCount` and `counts` see only files under these folders: the app's helper sets the
    /// folders that are connected right now, so files on an unplugged drive neither fail nor count as waiting.
    public var scope: [String]? {
        didSet {
            guard let scope else { (scopeSQL, scopeValues) = ("", []); return }
            let ranges = scope.flatMap(Self.pathRanges(under:))
            scopeSQL = ranges.isEmpty ? " AND 0"
                : " AND (" + ranges.map { _ in "(path >= ? AND path < ?)" }.joined(separator: " OR ") + ")"
            scopeValues = ranges.flatMap { [SQLValue.text($0.from), .text($0.to)] }
        }
    }
    private var scopeSQL = ""
    private var scopeValues: [SQLValue] = []

    /// The ranges of the UNIQUE path index that hold the files under `folder`. Paths are stored as a walk reports them,
    /// which isn't always how the folder is spelled here: `standardizedFileURL` says /var where the walk says
    /// /private/var, and decomposes a name with accents or Hangul that the disk keeps precomposed ("Café", Google
    /// Drive's "내 드라이브"). Swift's `==` takes those for the same folder; SQLite compares bytes. So: a range for the
    /// folder as given, and one for its real path when that's spelled differently.
    static func pathRanges(under folder: String) -> [(from: String, to: String)] {
        var spellings = [folder]
        let real = FolderSelection.realPath(folder)
        if !real.utf8.elementsEqual(folder.utf8) { spellings.append(real) }
        return spellings.map { path in
            let prefix = path.hasSuffix("/") ? path : path + "/"
            return (prefix, prefix + "\u{10FFFF}")
        }
    }

    /// The main index's file in the index folder.
    public static let mainFile = "index.sqlite"
    /// The code index (`IndexOptions.code`) is a file of its own beside it: code search never moves the rest (its
    /// meaning scale, its keyword results, the vectors search keeps in memory), and turning it off deletes one file.
    public static let codeFile = "code.sqlite"

    public let file: URL

    public init(directory: URL, file name: String = IndexStore.mainFile) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        file = directory.appendingPathComponent(name)
        db = try Database(path: file.path)
        try migrate()
    }

    /// Bytes on disk: the database and its write-ahead log.
    public static func size(of file: URL) -> Int64 {
        [file.path, file.path + "-wal"].reduce(0) { total, path in
            total + ((try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? 0)
        }
    }

    /// Schema changes ship as one migration each, and the layout below was designed to need as few as possible
    /// (every forced migration is paid for by every user).
    private func migrate() throws {
        var version: Int64 = 0
        try db.query("PRAGMA user_version") { version = $0.int(0) }
        guard version <= Self.schemaVersion else {
            throw Database.Failure(message: "this index was made by a newer DigUp (schema \(version))")
        }
        guard version < Self.schemaVersion else { return }
        // A schema change is irreversible to older DigUp builds: keep a byte-for-byte copy under index.sqlite.bak (its
        // write-ahead log folded in first) so a failed migration can roll back and an older binary can still open it.
        try backupBeforeMigration()
        // The app and its helper can open the index at the same moment: one migrates while the other waits for it (up
        // to a minute, not the usual 5 s), then sees it done.
        try db.execute("PRAGMA busy_timeout = 60000")
        defer { try? db.execute("PRAGMA busy_timeout = 5000") }
        try db.transaction {
            try db.query("PRAGMA user_version") { version = $0.int(0) }
            if version == 0 { try create() }
            if version == 1 { try migrateKeywordSearch() }
            if (1...2).contains(version) { try migrateScreenshotText() }
            if (1...3).contains(version) { try migrateVectorNames() }
            if (1...4).contains(version) { try migrateLongFiles() }
            if (1...5).contains(version) { try migrateContent() }
            if (1...6).contains(version) { try migrateMissing() }
        }
    }

    /// Copies the index to `<file>.bak` before a schema migration. The write-ahead log is folded into the main file first
    /// (`wal_checkpoint(TRUNCATE)`), so the single `.bak` copy is complete and self-contained; a migration that throws is
    /// already rolled back by its transaction, and this `.bak` also lets an older DigUp reopen the pre-migration layout.
    private func backupBeforeMigration() throws {
        let backup = URL(fileURLWithPath: file.path + ".bak")
        guard !FileManager.default.fileExists(atPath: backup.path) else { return }   // a previous backup survives; don't clobber it
        try db.execute("PRAGMA wal_checkpoint(TRUNCATE)")
        try FileManager.default.copyItem(at: file, to: backup)
    }

    private func create() throws {
        try db.execute("""
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE content(
                id INTEGER PRIMARY KEY,
                content_hash BLOB NOT NULL UNIQUE,   -- 16-byte XXH3-128, or a migration placeholder (hash_algo says which)
                hash_algo TEXT NOT NULL,             -- 'xxh3-128' | 'migrated' (content_hash not yet computed)
                size INTEGER NOT NULL,
                created_at INTEGER NOT NULL
            );
            CREATE TABLE files(
                id INTEGER PRIMARY KEY,
                path TEXT NOT NULL UNIQUE,
                kind TEXT NOT NULL,
                size INTEGER NOT NULL,
                mtime REAL NOT NULL,
                inode INTEGER NOT NULL,
                device INTEGER NOT NULL,
                state TEXT NOT NULL DEFAULT 'pending',   -- pending | done | partial | skipped | failed
                missing INTEGER NOT NULL DEFAULT 0,       -- 1: the path's folder vanished (a drive unplugged); index kept
                detail TEXT,                              -- why skipped/failed, or how far a long file has been read
                info TEXT,                                -- JSON: pixels, pages, duration, date taken; read_to/read_end
                indexed_at REAL,
                content_id INTEGER REFERENCES content(id)
            );
            CREATE INDEX files_inode ON files(device, inode);
            CREATE INDEX files_state ON files(state, kind);
            CREATE INDEX files_content ON files(content_id);
            CREATE INDEX files_missing ON files(missing);
            CREATE TABLE segments(
                id INTEGER PRIMARY KEY,
                file INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE,
                kind TEXT NOT NULL,       -- SegmentKind
                modality TEXT NOT NULL,   -- Modality of the vector ('none' when there is no vector)
                loc REAL,                 -- PDF page number, or start second for audio/video
                loc_end REAL,
                excerpt TEXT,
                vec BLOB,                 -- 768 × float16, L2-normalized
                content INTEGER REFERENCES content(id)
            );
            CREATE INDEX segments_file ON segments(file);
            CREATE INDEX segments_content ON segments(content);
            CREATE VIRTUAL TABLE fts USING fts5(\(Self.ftsColumns));
            PRAGMA user_version = \(Self.schemaVersion);
            """)
    }

    /// Schema 1 → 2: keyword search with whole Bengali and Arabic words (`tokenizer`) over normalized text
    /// (`SearchText`). The words are rebuilt from what's stored, without reading any file. PDFs whose text layer came
    /// out garbled (`PageTextProblem`) are queued again, to be read as pictures or by OCR.
    private func migrateKeywordSearch() throws {
        try db.execute("CREATE VIRTUAL TABLE fts_new USING fts5(\(Self.ftsColumns))")
        // Row by row: an index can hold tens of megabytes of text, and the app may be the one migrating.
        try db.query("SELECT rowid, name, body FROM fts") { row in
            let body = row.text(2) ?? ""
            try db.run("INSERT INTO fts_new(rowid, name, body, original) VALUES(?, ?, ?, ?)",
                       [.int(row.int(0)), .text(SearchText.normalized(row.text(1) ?? ""))] + Self.keywordText(body))
        }
        var garbled = Set<Int64>()
        try db.query("""
            SELECT s.file, fts.body FROM fts JOIN segments s ON s.id = fts.rowid JOIN files f ON f.id = s.file
            WHERE f.kind = 'pdf' AND s.kind IN ('page', 'page_image')
            """) { row in
            if PageTextProblem.check(row.text(1) ?? "") != nil { garbled.insert(row.int(0)) }
        }
        try db.execute("DROP TABLE fts; ALTER TABLE fts_new RENAME TO fts; PRAGMA user_version = 2;")
        for file in garbled { try requeue(file) }
    }

    /// Schema 2 → 3: a screenshot's OCR text is for keyword search only, and its meaning comes from the picture. The
    /// text vectors made screenshots outrank better matches in the evals; they go, nothing is read again.
    private func migrateScreenshotText() throws {
        try db.execute("UPDATE segments SET vec = NULL, modality = 'none' WHERE kind = 'ocr'; PRAGMA user_version = 3;")
    }

    /// Schema 3 → 4: indexes name their vectors by a vector version, not by the llama.cpp build that made them, so a
    /// llama.cpp update that leaves the vectors alone keeps the index (`LlamaEmbedder.vectorVersion`). Every index so
    /// far comes from b11461, which made version 1. Nothing is embedded again.
    private func migrateVectorNames() throws {
        try db.execute("""
            UPDATE meta SET value = replace(value, ' llama.cpp-b11461-metal ', ' llama.cpp-vectors1 ')
            WHERE key IN ('fingerprint', 'vector_source');
            PRAGMA user_version = 4;
            """)
    }

    /// Schema 4 → 5: long files are finished after the first pass (`Indexer.finishLongFiles`), from where they stopped,
    /// which until now was always page 30 of a PDF over 50 pages (already `partial`) and chunk 40 of a document (`done`,
    /// with 40 chunks). Those documents become `partial`; how many chunks they have is guessed from their length until
    /// the later pass counts them. And text that's mostly digits loses its vectors (`SearchText.hasWords`), as it
    /// would if it were indexed now. Nothing is read or embedded here.
    private func migrateLongFiles() throws {
        var digits: [Int64] = []
        try db.query("""
            SELECT s.id, coalesce(fts.original, fts.body) FROM segments s JOIN fts ON fts.rowid = s.id
            WHERE s.kind IN ('page', 'chunk') AND s.vec IS NOT NULL
            """) { row in
            if !SearchText.hasWords(row.text(1) ?? "") { digits.append(row.int(0)) }
        }
        for id in digits { try db.run("UPDATE segments SET vec = NULL, modality = 'none' WHERE id = ?", [.int(id)]) }
        let limits = IndexOptions()
        try db.execute("""
            UPDATE files SET detail = 'read to page 30', info = json_set(info, '$.read_to', '30', '$.read_end',
                CAST(MIN(CAST(json_extract(info, '$.pages') AS INTEGER), \(limits.maxPages)) AS TEXT))
            WHERE kind = 'pdf' AND state = 'partial' AND info IS NOT NULL;
            UPDATE files SET state = 'partial', detail = 'read to chunk 40', info = json_set(info, '$.read_to', '40',
                '$.read_end', CAST(MIN(MAX(41, (CAST(json_extract(info, '$.chars') AS INTEGER) + 1599) / 1600),
                                       \(limits.maxChunks)) AS TEXT))
            WHERE kind = 'doc' AND state = 'done' AND json_extract(info, '$.chunks') = '40';
            PRAGMA user_version = 5;
            """)
    }

    /// Schema 5 → 6: global content de-duplication. Adds the `content` table, an `files.content_id` pointer and a
    /// `segments.content` pointer.
    ///
    /// The migration itself never reads a file's bytes (that would make a huge index's upgrade read every file, and
    /// could never be interruptible): each existing file gets a *placeholder* `content` row — `hash_algo` "migrated",
    /// `content_hash` a unique 16-byte value derived from the file id — so its segments keep one owner and search keeps
    /// finding everything exactly as before. The first sync afterwards computes the real XXH3-128 and, where two files
    /// turn out to share bytes, merges them onto one content (see `Indexer.sync` / `IndexStore.contentID`).
    private func migrateContent() throws {
        // Idempotent DDL: an index opened by a newer DigUp then downgraded (or a test that fakes an old schema by editing
        // `user_version`) may already carry the content table and its columns. Only add what's missing, so re-entering this
        // migration never fails on "already exists". (A genuine v5 index has none of these.)
        var hasContent = false
        try db.query("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'content'") { _ in hasContent = true }
        if !hasContent {
            try db.execute("""
                CREATE TABLE content(
                    id INTEGER PRIMARY KEY,
                    content_hash BLOB NOT NULL UNIQUE,
                    hash_algo TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    created_at INTEGER NOT NULL
                );
                """)
        }
        if !hasContent { try db.run("ALTER TABLE files ADD COLUMN content_id INTEGER REFERENCES content(id)") }
        if !hasContent { try db.run("ALTER TABLE segments ADD COLUMN content INTEGER REFERENCES content(id)") }

        // One placeholder content per existing file that isn't linked yet. The hash is 16 bytes: 2 magic bytes + the file
        // id (big-endian), unique because the id is. `files.id` keeps counting, so no placeholder collides with a real
        // XXH3-128 (which carries no such magic prefix).
        try db.query("SELECT id, size FROM files WHERE content_id IS NULL") { row in
            let id = row.int(0)
            var hash = [UInt8](repeating: 0, count: 16)
            hash[0] = 0xAC; hash[1] = 0x11   // "migrated" magic; a real XXH3-128 never starts with these here
            for byte in 0..<8 { hash[8 + byte] = UInt8(truncatingIfNeeded: UInt64(bitPattern: id) >> UInt64(8 * byte)) }
            try db.run("INSERT INTO content(content_hash, hash_algo, size, created_at) VALUES(?, 'migrated', ?, ?)",
                       [.blob(Data(hash)), .int(row.int(1)), .int(Int64(Date().timeIntervalSince1970))])
            let contentID = db.lastInsertID
            try db.run("UPDATE files SET content_id = ? WHERE id = ?", [.int(contentID), .int(id)])
            try db.run("UPDATE segments SET content = ? WHERE file = ? AND content IS NULL", [.int(contentID), .int(id)])
        }
        try db.execute("""
            CREATE INDEX IF NOT EXISTS files_content ON files(content_id);
            CREATE INDEX IF NOT EXISTS segments_content ON segments(content);
            PRAGMA user_version = 6;
            """)
    }

    /// Schema 6 → 7: a `missing` flag on files, so a folder that vanished (a drive unplugged, a folder deleted) keeps its
    /// index — marked missing, shown in a separate "left-behind" tree — rather than being silently dropped or rebuilt.
    private func migrateMissing() throws {
        try db.run("ALTER TABLE files ADD COLUMN missing INTEGER NOT NULL DEFAULT 0")
        try db.execute("CREATE INDEX IF NOT EXISTS files_missing ON files(missing); PRAGMA user_version = 7;")
    }

    // MARK: Meta

    public func meta(_ key: String) throws -> String? {
        var value: String?
        try db.query("SELECT value FROM meta WHERE key = ?", [.text(key)]) { value = $0.text(0) }
        return value
    }

    public func setMeta(_ key: String, _ value: String?) throws {
        if let value {
            try db.run("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                       [.text(key), .text(value)])
        } else {
            try db.run("DELETE FROM meta WHERE key = ?", [.text(key)])
        }
    }

    // MARK: Files

    static let fileColumns = "id, path, kind, size, mtime, inode, device, state, detail, content_id"

    static func record(_ row: Statement) -> FileRecord {
        FileRecord(id: row.int(0), path: row.text(1) ?? "", kind: FileKind(rawValue: row.text(2) ?? "") ?? .doc,
                   size: row.int(3), mtime: row.double(4), inode: UInt64(bitPattern: row.int(5)),
                   device: UInt64(bitPattern: row.int(6)), state: row.text(7) ?? "pending", detail: row.text(8),
                   contentID: row.isNull(9) ? nil : row.int(9))
    }

    /// Every file under one of `roots`.
    public func files(under roots: [String]) throws -> [FileRecord] {
        var out: [FileRecord] = []
        var seen = Set<Int64>()   // each file once, also where two spellings of a folder meet
        // A folder inside another one listed is already covered.
        for root in roots where !roots.contains(where: { FolderSelection.isInside(root, $0) }) {
            for range in Self.pathRanges(under: root) {
                try db.query("SELECT \(Self.fileColumns) FROM files WHERE path >= ? AND path < ?",
                             [.text(range.from), .text(range.to)]) { row in
                    let record = Self.record(row)
                    if seen.insert(record.id).inserted { out.append(record) }
                }
            }
        }
        return out
    }

    /// Adds a file (pending) and returns its id. `content` optionally links it to an already-resolved content (when the
    /// caller hashed the file and found or created the content row); otherwise the linkage is filled in during embedding.
    @discardableResult
    public func insert(_ file: Candidate, content: Int64? = nil) throws -> Int64 {
        try db.transaction {   // the row and its name entry together
            try db.run("INSERT INTO files(path, kind, size, mtime, inode, device, content_id) VALUES(?, ?, ?, ?, ?, ?, ?)",
                       [.text(file.path), .text(file.kind.rawValue), .int(file.size), .double(file.mtime),
                        .int(Int64(bitPattern: file.inode)), .int(Int64(bitPattern: file.device)), .optionalInt(content)])
            let id = db.lastInsertID
            try addNameRow(file: id, path: file.path)
            return id
        }
    }

    /// The file changed on disk: drop what was extracted from it and queue it again. Its content pointer is cleared so the
    /// next sync re-hashes the new bytes and links it to the right (possibly shared) content. The now-unpointed content is
    /// NOT deleted here — the caller links the file to its new content first and cleans up orphans afterwards, so a content
    /// created for this very file moments ago can't be mistaken for an orphan.
    public func requeue(_ id: Int64, as file: Candidate) throws {
        try db.transaction {
            try deleteSegments(of: id, keepingName: true)
            try db.run("""
                UPDATE files SET kind = ?, size = ?, mtime = ?, inode = ?, device = ?, state = 'pending', detail = NULL,
                    info = NULL, indexed_at = NULL, content_id = NULL WHERE id = ?
                """, [.text(file.kind.rawValue), .int(file.size), .double(file.mtime),
                      .int(Int64(bitPattern: file.inode)), .int(Int64(bitPattern: file.device)), .int(id)])
        }
    }

    /// Extract and embed the file again, as it is (after a better way to read it arrived).
    func requeue(_ id: Int64) throws {
        try db.transaction {
            try deleteSegments(of: id, keepingName: true)
            try db.run("UPDATE files SET state = 'pending', detail = NULL, info = NULL, indexed_at = NULL WHERE id = ?",
                       [.int(id)])
        }
    }

    /// Same inode, size and date at a new path: a move or rename. Only the path changes; nothing is re-embedded.
    /// (Screenshot tools move screenshots into project folders all the time.)
    public func move(_ id: Int64, to path: String) throws {
        try db.transaction {   // the path and its name entry together
            try db.run("UPDATE files SET path = ? WHERE id = ?", [.text(path), .int(id)])
            try db.run("""
                UPDATE fts SET name = ?, body = ? WHERE rowid IN (SELECT id FROM segments WHERE file = ? AND kind = 'name')
                """, [.text(SearchText.normalized(Self.nameText(path))), .text(SearchText.normalized(Self.folderText(path))),
                      .int(id)])
        }
    }

    /// Marks every file under `roots` as missing (`missing` = flag) or present (`missing` = 0). A missing file is one
    /// whose folder vanished (a drive unplugged, a folder deleted) but whose index is kept for the "left-behind" tree.
    public func setMissing(_ flag: Bool, under roots: [String]) throws {
        let prefixes = roots.flatMap { Self.pathRanges(under: $0).map(\.from) }
        guard !prefixes.isEmpty else { return }
        let value = flag ? 1 : 0
        for prefix in prefixes {
            try db.run("UPDATE files SET missing = ? WHERE path >= ? AND path < ?",
                       [.int(Int64(value)), .text(prefix), .text(prefix + "\u{10FFFF}")])
        }
    }

    /// The paths whose folder has vanished but whose index is kept (the "left-behind" tree).
    public func missingPaths() throws -> [String] {
        var out: [String] = []
        try db.query("SELECT path FROM files WHERE missing = 1 ORDER BY path") { out.append($0.text(0) ?? "") }
        return out
    }

    public func delete(_ id: Int64) throws {
        try db.transaction {
            try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE file = ?)", [.int(id)])
            try db.run("DELETE FROM files WHERE id = ?", [.int(id)])
            try deleteOrphanContents()
        }
    }

    /// Removes `content` rows no file points at any more, along with their segments (a content's bytes now exist nowhere
    /// in the index). Call this AFTER a sync has (re)linked every file, so a content freshly created for a file being
    /// added isn't mistaken for an orphan before it's linked. `content`/`segments` carry `ON DELETE CASCADE` for `file`,
    /// but `content` is referenced without cascade, so its segments and FTS rows are deleted first, explicitly.
    public func deleteOrphanContents() throws {
        try db.execute("""
            DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE content IN
                (SELECT c.id FROM content c LEFT JOIN files f ON f.content_id = c.id WHERE f.id IS NULL));
            DELETE FROM segments WHERE content IN
                (SELECT c.id FROM content c LEFT JOIN files f ON f.content_id = c.id WHERE f.id IS NULL);
            DELETE FROM content WHERE id IN
                (SELECT c.id FROM content c LEFT JOIN files f ON f.content_id = c.id WHERE f.id IS NULL);
            """)
    }

    // MARK: Content

    /// The existing content row for a 16-byte XXH3-128 fingerprint, or nil. (`hash_algo` is implied by the hash width,
    /// but a caller may also ask for a specific algorithm; a `migrated` placeholder is never returned as a match.)
    public func contentID(hash: Data) throws -> Int64? {
        var found: Int64?
        try db.query("SELECT id FROM content WHERE content_hash = ? AND hash_algo = 'xxh3-128'", [.blob(hash)]) {
            found = $0.int(0)
        }
        return found
    }

    /// Inserts a new content row, or returns the existing id when another indexer already inserted the same fingerprint
    /// (two folders scanning in parallel). The UNIQUE constraint on `content_hash` plus `ON CONFLICT DO NOTHING` makes the
    /// race safe: whichever transaction commits first wins, and both callers end up with the same content id.
    @discardableResult
    public func insertContent(hash: Data, size: Int64) throws -> Int64 {
        try db.run("""
            INSERT INTO content(content_hash, hash_algo, size, created_at) VALUES(?, 'xxh3-128', ?, ?)
            ON CONFLICT(content_hash) DO NOTHING
            """, [.blob(hash), .int(size), .int(Int64(Date().timeIntervalSince1970))])
        if db.changes > 0 { return db.lastInsertID }
        // Another writer won the unique insert: take its id.
        return try contentID(hash: hash) ?? 0
    }

    /// Points a file at its content, and migrates its segments to that content. A file that already pointed at another
    /// content (it changed on disk) leaves that old content to `deleteOrphanContents`.
    public func link(_ file: Int64, to content: Int64) throws {
        try db.transaction {
            try db.run("UPDATE files SET content_id = ? WHERE id = ?", [.int(content), .int(file)])
            try db.run("UPDATE segments SET content = ? WHERE file = ? AND kind != 'name'", [.int(content), .int(file)])
        }
    }

    /// Every path a content exists at, in the order they were added. The first is the "primary" path, whose `files` row
    /// carries the kind/info/mtime shown for the whole content in search results.
    public func paths(of content: Int64) throws -> [String] {
        var out: [String] = []
        try db.query("SELECT path FROM files WHERE content_id = ? ORDER BY id", [.int(content)]) { out.append($0.text(0) ?? "") }
        return out
    }

    // MARK: Slice (export / import / forget)

    /// Exports every file under `roots` — with the contents it references and those contents' segments and keyword text —
    /// into a self-contained, current-schema slice at `to`. A content shared by a chosen and an unchosen folder travels
    /// with the slice, but the slice's path list for it only holds the chosen folders' paths. Returns the number of files
    /// exported. The slice carries the same `vector_source`/`fingerprint`, so `importSlice` can check compatibility.
    @discardableResult
    public func exportSlice(roots: [String], to url: URL) throws -> Int {
        try? FileManager.default.removeItem(at: url)
        let slice = try IndexStore(directory: url.deletingLastPathComponent(), file: url.lastPathComponent)
        if let fingerprint = try meta("fingerprint") { try slice.setMeta("fingerprint", fingerprint) }
        if let source = try meta("vector_source") { try slice.setMeta("vector_source", source) }

        let chosen = try files(under: roots)
        let ids = chosen.map(\.id)
        guard !ids.isEmpty else { return 0 }
        let idList = ids.map(String.init).joined(separator: ",")

        // Read every row from THIS index and write it into the slice, keeping ids so FKs and segment pointers line up.
        // Order matters: content first (files.content_id → content), then files, then segments, then FTS5.
        try slice.db.transaction {
            // Every content the chosen files reference, once.
            try db.query("SELECT id, content_hash, hash_algo, size, created_at FROM content WHERE id IN (SELECT DISTINCT content_id FROM files WHERE content_id IS NOT NULL AND id IN (\(idList)))") { row in
                try slice.db.run("INSERT INTO content(id, content_hash, hash_algo, size, created_at) VALUES(?, ?, ?, ?, ?)",
                    [.int(row.int(0)), .blob(row.blob(1) ?? Data()), .text(row.text(2) ?? ""), .int(row.int(3)), .int(row.int(4))])
            }
            // Each chosen file's full row.
            try db.query("SELECT id, path, kind, size, mtime, inode, device, state, detail, info, indexed_at, content_id FROM files WHERE id IN (\(idList))") { row in
                try slice.db.run("""
                    INSERT INTO files(id, path, kind, size, mtime, inode, device, state, detail, info, indexed_at, content_id)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.int(row.int(0)), .text(row.text(1) ?? ""), .text(row.text(2) ?? ""), .int(row.int(3)),
                          .double(row.double(4)), .int(row.int(5)), .int(row.int(6)), .text(row.text(7) ?? ""),
                          .optional(row.text(8)), .optional(row.text(9)),
                          row.isNull(10) ? .null : .optional(row.double(10)), .optionalInt(row.isNull(11) ? nil : row.int(11))])
            }
            // Segments of those files.
            try db.query("SELECT id, file, kind, modality, loc, loc_end, excerpt, vec, content FROM segments WHERE file IN (\(idList))") { row in
                try slice.db.run("""
                    INSERT INTO segments(id, file, kind, modality, loc, loc_end, excerpt, vec, content)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, [.int(row.int(0)), .int(row.int(1)), .text(row.text(2) ?? ""), .text(row.text(3) ?? ""),
                          .optional(row.isNull(4) ? nil : row.double(4)), .optional(row.isNull(5) ? nil : row.double(5)),
                          .optional(row.text(6)), row.blob(7).map { .blob($0) } ?? .null,
                          .optionalInt(row.isNull(8) ? nil : row.int(8))])
            }
            // FTS5 rows mirroring those segments.
            try db.query("SELECT rowid, name, body, original FROM fts WHERE rowid IN (SELECT id FROM segments WHERE file IN (\(idList)))") { row in
                try slice.db.run("INSERT INTO fts(rowid, name, body, original) VALUES(?, ?, ?, ?)",
                    [.int(row.int(0)), .text(row.text(1) ?? ""), .text(row.text(2) ?? ""), .optional(row.text(3))])
            }
        }
        return chosen.count
    }

    /// Imports a slice made by `exportSlice`, merging it into this index. A content whose fingerprint already exists here
    /// is reused (its paths join the existing content, nothing is re-embedded); a content that is new here is copied with
    /// its segments and vectors. `remap` rewrites path prefixes (a slice made on another machine or drive). Throws if the
    /// slice's `vector_source` differs from this index's, so vectors from different models are never mixed.
    @discardableResult
    public func importSlice(from url: URL, remap: [String: String] = [:]) throws -> Int {
        let slice = try IndexStore(directory: url.deletingLastPathComponent(), file: url.lastPathComponent)
        if let source = try meta("vector_source"), let sliceSource = try slice.meta("vector_source"),
           source != sliceSource {
            throw Database.Failure(message: "slice vectors come from \(sliceSource), this index from \(source)")
        }

        // slice content id → this index's content id (reuse by hash where the fingerprint matches).
        var contentMap: [Int64: Int64] = [:]
        try slice.db.query("SELECT id, content_hash, size FROM content") { row in
            let id = row.int(0), size = row.int(2)
            let hash = row.blob(1) ?? Data()
            contentMap[id] = try self.contentID(hash: hash) ?? self.insertContent(hash: hash, size: size)
        }

        var imported = 0
        try db.transaction {
            try slice.db.query("SELECT id, path, kind, size, mtime, inode, device, content_id FROM files") { row in
                var path = row.text(1) ?? ""
                for (from, to) in remap where path.hasPrefix(from) { path = to + path.dropFirst(from.count) }
                let kind = FileKind(rawValue: row.text(2) ?? "") ?? .doc
                let contentTarget = row.isNull(7) ? nil : contentMap[row.int(7)]

                var existing: Int64?
                try db.query("SELECT id FROM files WHERE path = ?", [.text(path)]) { existing = $0.int(0) }
                if let existing, let contentTarget {
                    // The path already exists here but points elsewhere: the slice's (newer) content takes it over.
                    try link(existing, to: contentTarget)
                } else if existing == nil {
                    let candidate = Candidate(path: path, kind: kind, size: row.int(3), mtime: row.double(4),
                                              inode: UInt64(bitPattern: row.int(5)), device: UInt64(bitPattern: row.int(6)))
                    let newID = try insert(candidate, content: contentTarget)
                    // Copy this slice file's segments verbatim (blobs and keyword text) onto the new file and its content.
                    try slice.db.query("SELECT id, kind, modality, loc, loc_end, excerpt, vec FROM segments WHERE file = ?",
                                       [.int(row.int(0))]) { seg in
                        let segmentID = seg.int(0)
                        let modality = Modality(rawValue: seg.text(2) ?? "") ?? .none
                        let segmentKind = SegmentKind(rawValue: seg.text(1) ?? "") ?? .chunk
                        let vectorBlob = seg.blob(6)
                        try db.run("""
                            INSERT INTO segments(file, content, kind, modality, loc, loc_end, excerpt, vec)
                            VALUES(?, ?, ?, ?, ?, ?, ?, ?)
                            """, [.int(newID), .optionalInt(contentTarget), .text(segmentKind.rawValue),
                                  .text(vectorBlob == nil ? Modality.none.rawValue : modality.rawValue),
                                  .optional(seg.isNull(3) ? nil : seg.double(3)),
                                  .optional(seg.isNull(4) ? nil : seg.double(4)),
                                  .optional(seg.text(5)), vectorBlob.map { .blob($0) } ?? .null])
                        let newSegmentID = db.lastInsertID
                        try slice.db.query("SELECT name, body, original FROM fts WHERE rowid = ?", [.int(segmentID)]) { ftsRow in
                            try db.run("INSERT INTO fts(rowid, name, body, original) VALUES(?, ?, ?, ?)",
                                       [.int(newSegmentID), .text(ftsRow.text(0) ?? ""),
                                        .text(ftsRow.text(1) ?? ""), .optional(ftsRow.text(2))])
                        }
                    }
                }
                imported += 1
            }
        }
        try deleteOrphanContents()
        return imported
    }

    /// Removes every file under `roots`, then drops any content no path still points at. The inverse of `exportSlice`.
    @discardableResult
    public func forget(roots: [String]) throws -> Int {
        let chosen = try files(under: roots)
        guard !chosen.isEmpty else { return 0 }
        try db.transaction {
            for file in chosen { try delete(file.id) }
            try deleteOrphanContents()
        }
        return chosen.count
    }

    private func hasSegments(for content: Int64) throws -> Bool {
        var found = false
        try db.query("SELECT 1 FROM segments WHERE content = ? AND kind != 'name' LIMIT 1", [.int(content)]) { _ in found = true }
        return found
    }

    /// Removes every file that isn't under one of `roots` (folders taken out of the app). Returns how many went.
    @discardableResult
    public func prune(keepingUnder roots: [String]) throws -> Int {
        // Files to keep are those under any root (its path range). Everything else leaves in bulk, not one `delete(id)`
        // per file — a dropped drive or folder can leave hundreds of thousands of files behind, and removing them one
        // transaction at a time would take hours. Each statement below uses an index (segments.file, files.path) rather
        // than a join, so even a large leftover set clears in seconds.
        let ranges = roots.flatMap { Self.pathRanges(under: $0) }
        let keep = ranges.isEmpty ? "0"
            : ranges.map { _ in "path >= ? AND path < ?" }.joined(separator: " OR ")
        let values: [SQLValue] = ranges.flatMap { [.text($0.from), .text($0.to)] }
        var removed = 0
        try db.transaction {
            // FTS5 rows point at segments, which cascade from files; delete their rows first (FTS has no foreign keys).
            try db.query("""
                DELETE FROM fts WHERE rowid IN (
                    SELECT s.id FROM segments s WHERE s.file IN (
                        SELECT id FROM files WHERE NOT (\(keep))))
                """, values)
            // Segments go with their files (ON DELETE CASCADE on segments.file).
            try db.query("DELETE FROM files WHERE NOT (\(keep))", values)
            removed = db.changes
            try deleteOrphanContents()
        }
        return removed
    }

    /// Queues every file again and forgets the fingerprint (after the model or settings changed). Content rows are dropped
    /// too: every file will be re-hashed and re-linked on the next sync, so stale contents can't be reused across the model
    /// change.
    public func resetAll() throws {
        try db.transaction {
            try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE kind != 'name')")
            try db.run("DELETE FROM segments WHERE kind != 'name'")
            try db.execute("DELETE FROM content; UPDATE files SET content_id = NULL;")
            try db.run("UPDATE files SET state = 'pending', detail = NULL, info = NULL, indexed_at = NULL")
            try setMeta("fingerprint", nil)
        }
    }

    /// Files waiting to be embedded, in indexing order; `only` narrows it to some files (just-added ones).
    public func pending(limit: Int?, only ids: Set<Int64>? = nil) throws -> [FileRecord] {
        var out: [FileRecord] = []
        if let ids, ids.isEmpty { return out }
        let filter = ids.map { " AND id IN (\($0.map(String.init).joined(separator: ",")))" } ?? ""
        try db.query("""
            SELECT \(Self.fileColumns) FROM files WHERE state = 'pending'\(filter)\(scopeSQL)
            ORDER BY \(FileKind.indexingOrderSQL), mtime DESC LIMIT ?
            """, scopeValues + [.int(Int64(limit ?? -1))]) { out.append(Self.record($0)) }
        return out
    }

    public func pendingCount() throws -> Int {
        var count = 0
        try db.query("SELECT COUNT(*) FROM files WHERE state = 'pending'\(scopeSQL)", scopeValues) {
            count = Int($0.int(0))
        }
        return count
    }

    /// Long files with pages or chunks still to read after their first step, in indexing order (`pending`'s).
    public func unfinished() throws -> [FileRecord] {
        var out: [FileRecord] = []
        try db.query("""
            SELECT \(Self.fileColumns) FROM files WHERE state = 'partial'\(scopeSQL)
            ORDER BY \(FileKind.indexingOrderSQL), mtime DESC
            """, scopeValues) { out.append(Self.record($0)) }
        return out
    }

    /// How many long files are unfinished, and how many of their pages and chunks are left to read.
    public func unfinishedCount() throws -> (files: Int, left: Int) {
        var count = (files: 0, left: 0)
        try db.query("""
            SELECT COUNT(*), SUM(MAX(0, CAST(json_extract(info, '$.read_end') AS INTEGER)
                                      - CAST(json_extract(info, '$.read_to') AS INTEGER)))
            FROM files WHERE state = 'partial'\(scopeSQL)
            """, scopeValues) { count = (Int($0.int(0)), Int($0.int(1))) }
        return count
    }

    /// What indexing learned about a file (`finish`'s `info`).
    public func info(of id: Int64) throws -> [String: String] {
        var info: [String: String] = [:]
        try db.query("SELECT info FROM files WHERE id = ?", [.int(id)]) { row in
            if let json = row.text(0)?.data(using: .utf8) {
                info = (try? JSONSerialization.jsonObject(with: json) as? [String: String]) ?? [:]
            }
        }
        return info
    }

    /// The last page or chunk stored for a file (where a long file's reading got to, when its info doesn't say).
    func lastPlace(of id: Int64) throws -> Int? {
        var last: Int?
        try db.query("SELECT MAX(loc) FROM segments WHERE file = ? AND kind IN ('page', 'page_image', 'chunk')",
                     [.int(id)]) { last = $0.isNull(0) ? nil : Int($0.double(0)) }
        return last
    }

    public func finish(_ id: Int64, state: String, detail: String? = nil, info: [String: String] = [:]) throws {
        let json = info.isEmpty ? nil : (try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) }
        try db.run("UPDATE files SET state = ?, detail = ?, info = ?, indexed_at = ? WHERE id = ?",
                   [.text(state), .optional(detail), .optional(json), .double(Date().timeIntervalSince1970), .int(id)])
    }

    /// Files read once more because DigUp reads them better now, each kind once per index (the schema stays as it was,
    /// so an older DigUp still opens the index): PDFs with pages read as pictures, whose words come from OCR now
    /// (`meta` "scans_ocr"), and pictures that couldn't be read at all, like SVGs, which AppKit draws now
    /// ("pictures_drawn"). Only where this machine does either. Returns how many files.
    @discardableResult
    public func readAgainOnce() throws -> Int {
        var files = Set<Int64>(), flags: [String] = []
        if OCR.isAvailable, try meta("scans_ocr") == nil {
            try db.query("SELECT DISTINCT file FROM segments WHERE kind = 'page_image'") { files.insert($0.int(0)) }
            flags.append("scans_ocr")
        }
        if ImageExtractor.drawsVectorPictures, try meta("pictures_drawn") == nil {
            try db.query("SELECT id FROM files WHERE kind = 'image' AND state = 'skipped' AND detail = ?",
                         [.text(ExtractError.tooSmall(0, 0).description)]) { files.insert($0.int(0)) }
            flags.append("pictures_drawn")
        }
        guard !flags.isEmpty else { return 0 }
        try db.transaction {
            for file in files { try requeue(file) }
            for flag in flags { try setMeta(flag, "1") }
        }
        return files.count
    }

    /// A file the indexing helper had to stop on (reading it ran away): it isn't read again until it changes. A long
    /// file that was being finished keeps what was read of it. False when no file has that path.
    @discardableResult
    public func markStopped(_ path: String, why: String) throws -> Bool {
        var found: (id: Int64, state: String)?
        try db.query("SELECT id, state FROM files WHERE path = ?", [.text(path)]) { found = ($0.int(0), $0.text(1) ?? "") }
        guard let found else { return false }
        if found.state == "partial" {
            try finish(found.id, state: "done", detail: "The rest couldn't be read: it \(why)")
        } else {
            try finish(found.id, state: "failed", detail: "It \(why)")
        }
        return true
    }

    // MARK: Segments

    /// Adds a segment; `text` goes into keyword search (normalized, see `SearchText`), `vector` into meaning search. The
    /// segment is attributed to the file's content (`files.content_id`), so two paths with the same bytes share one set of
    /// segments — the `file` column keeps pointing at whichever path first brought the content in, for name/info lookups.
    public func addSegment(file: Int64, kind: SegmentKind, modality: Modality, loc: Double? = nil, locEnd: Double? = nil,
                           excerpt: String? = nil, text: String? = nil, vector: [Float]? = nil) throws {
        let content = try contentID(ofFile: file)
        try db.transaction {   // the segment and its keyword text together
            try db.run("INSERT INTO segments(file, content, kind, modality, loc, loc_end, excerpt, vec) VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
                       [.int(file), .optionalInt(content), .text(kind.rawValue),
                        .text(vector == nil ? Modality.none.rawValue : modality.rawValue),
                        .optional(loc), .optional(locEnd), .optional(excerpt),
                        vector.map { .blob(Vectors.half($0)) } ?? .null])
            if let text, !text.isEmpty {
                try db.run("INSERT INTO fts(rowid, name, body, original) VALUES(?, '', ?, ?)",
                           [.int(db.lastInsertID)] + Self.keywordText(text))
            }
        }
    }

    /// A file's content id, or nil while it isn't linked yet.
    private func contentID(ofFile file: Int64) throws -> Int64? {
        var found: Int64?
        try db.query("SELECT content_id FROM files WHERE id = ?", [.int(file)]) { found = $0.isNull(0) ? nil : $0.int(0) }
        return found
    }

    /// `body` and `original` for keyword search: the normalized text, and the text as written if that differs.
    static func keywordText(_ text: String) -> [SQLValue] {
        let normalized = SearchText.normalized(text)
        return [.text(normalized), normalized == text ? .null : .text(text)]
    }

    private func addNameRow(file: Int64, path: String) throws {
        try db.run("INSERT INTO segments(file, kind, modality) VALUES(?, 'name', 'none')", [.int(file)])
        try db.run("INSERT INTO fts(rowid, name, body) VALUES(?, ?, ?)",
                   [.int(db.lastInsertID), .text(SearchText.normalized(Self.nameText(path))),
                    .text(SearchText.normalized(Self.folderText(path)))])
    }

    private func deleteSegments(of file: Int64, keepingName: Bool) throws {
        let filter = keepingName ? "AND kind != 'name'" : ""
        try db.run("DELETE FROM fts WHERE rowid IN (SELECT id FROM segments WHERE file = ? \(filter))", [.int(file)])
        try db.run("DELETE FROM segments WHERE file = ? \(filter)", [.int(file)])
    }

    /// "Screenshot 2026-10-01 at 9.41.07 PM.png" → searchable words.
    static func nameText(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// The folders a file sits in, relative to the home folder ("Downloads Invoices"), as low-weight keywords.
    static func folderText(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var folder = (path as NSString).deletingLastPathComponent
        if folder.hasPrefix(home) { folder = String(folder.dropFirst(home.count)) }
        return folder.split(separator: "/").joined(separator: " ")
    }

    // MARK: Stats

    public struct Counts: Sendable {
        public var byKindAndState: [String: [String: Int]] = [:]
        public var vectors = 0
        public var segments = 0
        /// Long files still being read (`unfinishedCount`), and their pages and chunks left.
        public var unfinished = 0
        public var left = 0
    }

    public func counts() throws -> Counts {
        var counts = Counts()
        try db.query("SELECT kind, state, COUNT(*) FROM files WHERE 1\(scopeSQL) GROUP BY kind, state", scopeValues) {
            counts.byKindAndState[$0.text(0) ?? "?", default: [:]][$0.text(1) ?? "?"] = Int($0.int(2))
        }
        (counts.unfinished, counts.left) = try unfinishedCount()
        let inScope = scope == nil ? "" : " AND file IN (SELECT id FROM files WHERE 1\(scopeSQL))"
        try db.query("SELECT COUNT(*), COUNT(vec) FROM segments WHERE kind != 'name'\(inScope)", scopeValues) {
            counts.segments = Int($0.int(0))
            counts.vectors = Int($0.int(1))
        }
        return counts
    }
}
