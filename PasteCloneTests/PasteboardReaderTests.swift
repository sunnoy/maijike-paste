import XCTest
@testable import PasteClone

final class PasteboardReaderTests: XCTestCase {
    func testContentHashStable() {
        let a = PasteboardReader.contentHash(
            plainText: "hello",
            rtfData: nil,
            htmlData: nil,
            imageFullData: nil,
            fileURLs: [],
            webURL: nil,
            colorHex: nil
        )
        let b = PasteboardReader.contentHash(
            plainText: "hello",
            rtfData: nil,
            htmlData: nil,
            imageFullData: nil,
            fileURLs: [],
            webURL: nil,
            colorHex: nil
        )
        XCTAssertEqual(a, b)
        XCTAssertFalse(a.isEmpty)
    }

    func testContentHashChangesWithText() {
        let a = PasteboardReader.contentHash(
            plainText: "hello", rtfData: nil, htmlData: nil, imageFullData: nil,
            fileURLs: [], webURL: nil, colorHex: nil
        )
        let b = PasteboardReader.contentHash(
            plainText: "world", rtfData: nil, htmlData: nil, imageFullData: nil,
            fileURLs: [], webURL: nil, colorHex: nil
        )
        XCTAssertNotEqual(a, b)
    }
}
