import AppKit
import Foundation
import XCTest
@testable import PasteClone

final class SearchAndValidationTests: XCTestCase {
    private var tempDir: URL!
    private var store: LocalStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PasteCloneTests-Search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = LocalStore(baseDirectory: tempDir)
    }

    override func tearDownWithError() throws {
        store = nil
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        try super.tearDownWithError()
    }

    @MainActor
    func testFTS5TokencharsAndAliasTitleSearch() throws {
        let colorItem = ClipboardItem(
            kinds: [.color],
            preview: "#FF5733",
            colorHex: "#FF5733",
            contentHash: "fts-color"
        )
        let configItem = ClipboardItem(
            kinds: [.text],
            preview: "Load app.config.json from $HOME_DIR",
            plainText: "Load app.config.json from $HOME_DIR",
            contentHash: "fts-config"
        )
        let aliasedItem = ClipboardItem(
            kinds: [.text],
            title: "prod_stripe_secret",
            preview: "sk_live_opaque_token",
            plainText: "sk_live_opaque_token",
            contentHash: "fts-alias"
        )

        try store.insertItem(colorItem)
        try store.insertItem(configItem)
        try store.insertItem(aliasedItem)

        let suggester = VocabularySuggester(store: store)
        let service = SearchService(store: store, suggester: suggester)

        let hexHits = service.search(SearchQuery(text: "#FF5733"), limit: 20)
        XCTAssertEqual(hexHits.map(\.item.id), [colorItem.id])

        let dottedHits = service.search(SearchQuery(text: "app.config.json"), limit: 20)
        XCTAssertEqual(dottedHits.map(\.item.id), [configItem.id])

        let envHits = service.search(SearchQuery(text: "$HOME_DIR"), limit: 20)
        XCTAssertEqual(envHits.map(\.item.id), [configItem.id])

        // ⌘R alias search
        let aliasHits = service.search(SearchQuery(text: "prod_stripe_secret"), limit: 20)
        XCTAssertEqual(aliasHits.map(\.item.id), [aliasedItem.id])
        XCTAssertEqual(aliasHits.first?.matchedTerms, ["prod_stripe_secret"])
    }

    @MainActor
    func testMultiPinboardCombinedFilteringAndInlineQueryTokens() throws {
        let boardA = try store.createPinboard(name: "Design")
        let boardB = try store.createPinboard(name: "Engineering Specs")
        let boardC = try store.createPinboard(name: "Archive")

        let itemA = ClipboardItem(
            sourceBundleID: "com.apple.Safari",
            sourceAppName: "Safari",
            kinds: [.link],
            preview: "https://swift.org",
            plainText: "https://swift.org",
            webURLString: "https://swift.org",
            contentHash: "mp-a",
            isFavorite: true,
            pinboardID: boardA.id
        )
        let itemB = ClipboardItem(
            sourceBundleID: "com.apple.dt.Xcode",
            sourceAppName: "Xcode",
            kinds: [.text],
            preview: "Architecture note",
            plainText: "Architecture note",
            contentHash: "mp-b",
            isFavorite: false,
            pinboardID: boardB.id
        )
        let itemC = ClipboardItem(
            sourceBundleID: "com.apple.Notes",
            sourceAppName: "Notes",
            kinds: [.text],
            preview: "Old note",
            plainText: "Old note",
            contentHash: "mp-c",
            isFavorite: true,
            pinboardID: boardC.id
        )
        let unpinned = ClipboardItem(
            kinds: [.image],
            preview: "100 × 100",
            contentHash: "mp-unpinned"
        )

        try store.insertItem(itemA)
        try store.insertItem(itemB)
        try store.insertItem(itemC)
        try store.insertItem(unpinned)

        let service = SearchService(store: store, suggester: VocabularySuggester(store: store))

        // Multi-pinboard filter (boardA + boardB)
        let multiResults = service.search(SearchQuery(pinboardIDs: [boardA.id, boardB.id]), limit: 20)
        let multiIDs = Set(multiResults.map(\.item.id))
        XCTAssertEqual(multiIDs, [itemA.id, itemB.id])

        // SearchQueryParser inline tokens
        let parsed = SearchQueryParser.parse(
            "type:link date:today pin:\"Engineering Specs\" app:Safari is:fav swift docs",
            pinboards: [boardA, boardB, boardC]
        )
        XCTAssertEqual(parsed.kinds, [.link])
        XCTAssertEqual(parsed.dateFilter, .today)
        XCTAssertEqual(parsed.pinboardIDs, [boardB.id])
        XCTAssertEqual(parsed.sourceAppQuery, "Safari")
        XCTAssertTrue(parsed.favoritesOnly)
        XCTAssertEqual(parsed.freeText, "swift docs")

        // Hints include defaults and quoted multi-word pinboards
        let hints = SearchQueryParser.hints(for: [boardA, boardB])
        XCTAssertTrue(hints.contains(where: { $0.token == "type:image" }))
        XCTAssertTrue(hints.contains(where: { $0.token == "pin:\"Engineering Specs\"" }))

        // Empty freeText after stripping inline tokens must NOT trigger FTS5 syntax errors
        let tokenOnlyResults = service.search(SearchQuery(text: "type:link is:fav date:today"), limit: 20)
        XCTAssertEqual(tokenOnlyResults.map(\.item.id), [itemA.id])

        let appTokenResults = service.search(SearchQuery(text: "app:Xcode"), limit: 20)
        XCTAssertEqual(appTokenResults.map(\.item.id), [itemB.id])

        // Empty / whitespace / quotes-only queries do not fail FTS5
        XCTAssertEqual(service.search(SearchQuery(text: "   "), limit: 20).count, 4)
        XCTAssertEqual(service.search(SearchQuery(text: "\"\""), limit: 20).count, 0)
    }

    @MainActor
    func testFTS5SnippetAndSearchHighlightContextLocalization() throws {
        var lines: [String] = []
        for idx in 1...22 {
            lines.append("Line \(idx): filler clipboard payload content without target token")
        }
        lines[18] = "Line 19: critical diagnostic NeedleMarker appeared in stderr log"
        let longText = lines.joined(separator: "\n")

        let longItem = ClipboardItem(
            kinds: [.text],
            preview: String(longText.prefix(200)),
            plainText: longText,
            contentHash: "long-highlight-hash"
        )
        try store.insertItem(longItem)

        let service = SearchService(store: store, suggester: VocabularySuggester(store: store))
        let results = service.search(SearchQuery(text: "NeedleMarker"), limit: 10)
        XCTAssertEqual(results.count, 1)

        let hit = try XCTUnwrap(results.first)
        XCTAssertEqual(hit.matchedTerms, ["NeedleMarker"])
        XCTAssertNotNil(hit.snippet)
        XCTAssertTrue(hit.snippet?.contains("⟪") == true)
        XCTAssertTrue(hit.snippet?.contains("⟫") == true)

        // Excerpt localization for far-down multi-line match
        let excerptAttr = SearchHighlight.attributedExcerpt(
            for: longText,
            terms: hit.matchedTerms,
            maxLines: 4
        )
        let excerptStr = excerptAttr.string
        XCTAssertTrue(excerptStr.hasPrefix("…"), "Expected leading ellipsis for localized excerpt, got: \(excerptStr)")
        XCTAssertTrue(excerptStr.contains("NeedleMarker"))

        let nsStr = excerptStr as NSString
        let matchRange = nsStr.range(of: "NeedleMarker")
        XCTAssertNotEqual(matchRange.location, NSNotFound)

        var effectiveRange = NSRange()
        let bgAttr = excerptAttr.attribute(.backgroundColor, at: matchRange.location, effectiveRange: &effectiveRange)
        XCTAssertNotNil(bgAttr, "Matched term must have highlight background color")
        XCTAssertEqual(effectiveRange, matchRange)

        // Also verify single-line long text context localization
        let singleLine = String(repeating: "alpha ", count: 90) + "TargetKeyword" + String(repeating: " omega", count: 40)
        let singleExcerpt = SearchHighlight.attributedExcerpt(for: singleLine, terms: ["targetkeyword"], maxLines: 3)
        XCTAssertTrue(singleExcerpt.string.hasPrefix("…"))
        XCTAssertTrue(singleExcerpt.string.contains("TargetKeyword"))
        let singleRange = (singleExcerpt.string as NSString).range(of: "TargetKeyword")
        XCTAssertNotNil(singleExcerpt.attribute(.backgroundColor, at: singleRange.location, effectiveRange: nil))
    }

    func testURLValidatorValidAndInvalidCases() {
        switch URLValidator.validate("https://example.com") {
        case .valid(let url):
            XCTAssertEqual(url.absoluteString, "https://example.com")
        case .invalid(let reason):
            XCTFail("Expected valid URL, got error: \(reason)")
        }

        switch URLValidator.validate("  http://localhost:8080/api/v1?ok=true  ") {
        case .valid(let url):
            XCTAssertEqual(url.host, "localhost")
            XCTAssertEqual(url.port, 8080)
        case .invalid(let reason):
            XCTFail("Expected valid URL, got error: \(reason)")
        }

        let invalidInputs = [
            "",
            "   \n  ",
            "example.com",
            "ftp://example.com/file",
            "javascript:alert(1)",
            "https://",
            "http://.",
            "https://exa mple.com",
            "https://example.com/with space",
        ]
        for bad in invalidInputs {
            if case .valid(let url) = URLValidator.validate(bad) {
                XCTFail("Expected '\(bad)' to be invalid, but parsed \(url)")
            }
        }
    }
}
