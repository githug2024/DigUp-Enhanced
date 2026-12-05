import Foundation
import Testing
@testable import DigUpKit

/// Filename filtering (requirement §2): a second, AND-intersected pass over search results, with `*`/`?` globs and three
/// per-query toggles (case-sensitive, whole-word, match-path). These test the matcher directly, without a model or index.
@Suite struct FilenameFilterTests {
    func hit(path: String) -> SearchHit {
        SearchHit(path: path, kind: .doc, score: 1, z: nil, cosine: nil, keywordRank: nil, segment: .name,
                  segmentID: 1, loc: nil, locEnd: nil, excerpt: nil, modified: 0, size: 0, info: [:])
    }

    @Test func substringMatchesTheFileBasenameByDefault() {
        let h = hit(path: "/usr/home/docs/2024-invoice.pdf")
        #expect(Searcher.matchesFilename(h, pattern: "invoice", caseSensitive: false, wholeWord: false, matchPath: false))
        #expect(!Searcher.matchesFilename(h, pattern: "docs", caseSensitive: false, wholeWord: false, matchPath: false))
    }

    @Test func globStarQuestionWork() {
        let pdf = hit(path: "/a/report.pdf")
        let jpg = hit(path: "/a/photo.jpg")
        #expect(Searcher.matchesFilename(pdf, pattern: "*.pdf", caseSensitive: false, wholeWord: false, matchPath: false))
        #expect(!Searcher.matchesFilename(jpg, pattern: "*.pdf", caseSensitive: false, wholeWord: false, matchPath: false))
        // ? matches exactly one character.
        #expect(Searcher.matchesFilename(hit(path: "/a/abc.txt"), pattern: "a?c.txt", caseSensitive: false, wholeWord: false, matchPath: false))
    }

    @Test func wholeWordDoesNotMatchInsideLongerWord() {
        let h = hit(path: "/a/category.docx")
        #expect(Searcher.matchesFilename(h, pattern: "cat", caseSensitive: false, wholeWord: true, matchPath: false) == false)
        #expect(Searcher.matchesFilename(h, pattern: "categor", caseSensitive: false, wholeWord: true, matchPath: false) == false)
        #expect(Searcher.matchesFilename(hit(path: "/a/cat photo.jpg"), pattern: "cat", caseSensitive: false, wholeWord: true, matchPath: false))
    }

    @Test func caseSensitivityToggle() {
        let h = hit(path: "/a/Invoice.PDF")
        #expect(Searcher.matchesFilename(h, pattern: "invoice", caseSensitive: false, wholeWord: false, matchPath: false))
        #expect(!Searcher.matchesFilename(h, pattern: "invoice", caseSensitive: true, wholeWord: false, matchPath: false))
        #expect(Searcher.matchesFilename(h, pattern: "Invoice", caseSensitive: true, wholeWord: false, matchPath: false))
    }

    @Test func matchPathSearchesDirectoriesToo() {
        let h = hit(path: "/home/2024/invoices/photo.jpg")
        #expect(!Searcher.matchesFilename(h, pattern: "2024", caseSensitive: false, wholeWord: false, matchPath: false))
        #expect(Searcher.matchesFilename(h, pattern: "2024", caseSensitive: false, wholeWord: false, matchPath: true))
    }
}
