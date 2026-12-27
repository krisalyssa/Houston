import XCTest
@testable import Houston

final class StringNilIfEmptyTests: XCTestCase {

    func testReturnsNilForEmptyString() {
        XCTAssertNil("".nilIfEmpty)
    }

    func testReturnsStringForNonEmptyString() {
        XCTAssertEqual("127.0.0.1".nilIfEmpty, "127.0.0.1")
    }

    func testWhitespaceOnlyStringIsNotConsideredEmpty() {
        // Only the truly empty string maps to nil; trimming is the caller's job.
        XCTAssertEqual("   ".nilIfEmpty, "   ")
    }
}
