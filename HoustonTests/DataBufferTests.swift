import XCTest
@testable import Houston

final class DataBufferTests: XCTestCase {

    func testParsesAllSupportedSeparators() {
        var buffer = DataBuffer()
        buffer.append(parsedFrom: "1.5, 2.5\n3.5;4\t5")
        XCTAssertEqual(buffer.values, [1.5, 2.5, 3.5, 4, 5])
    }

    func testParsesSingleValueWithoutSeparators() {
        var buffer = DataBuffer()
        buffer.append(parsedFrom: "42")
        XCTAssertEqual(buffer.values, [42.0])
    }

    func testTrimsWhitespaceAroundTokens() {
        var buffer = DataBuffer()
        buffer.append(parsedFrom: "  1.0 \t 2.0  \n")
        XCTAssertEqual(buffer.values, [1.0, 2.0])
    }

    func testIgnoresNonNumericAndEmptyTokens() {
        var buffer = DataBuffer()
        buffer.append(parsedFrom: "abc,,1.0,,xyz,,")
        XCTAssertEqual(buffer.values, [1.0])
    }

    func testParsesNegativesAndScientificNotation() {
        var buffer = DataBuffer()
        buffer.append(parsedFrom: "-1.5e2, +3.0, 1E-1")
        XCTAssertEqual(buffer.values, [-150.0, 3.0, 0.1])
    }

    func testEmptyTextAppendsNothing() {
        var buffer = DataBuffer()
        buffer.append(parsedFrom: "")
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertTrue(buffer.values.isEmpty)
    }

    func testAppendsAcrossMultipleChunks() {
        var buffer = DataBuffer()
        buffer.append(parsedFrom: "1.0, 2.0")
        buffer.append(parsedFrom: ", 3.0")
        XCTAssertEqual(buffer.values, [1.0, 2.0, 3.0])
    }

    func testCapsAtMaxPointsWithinSingleChunkDroppingOldest() {
        var buffer = DataBuffer()
        let count = DataBuffer.maxPoints + 50
        let text = (0..<count).map(String.init).joined(separator: ",")
        buffer.append(parsedFrom: text)

        XCTAssertEqual(buffer.values.count, DataBuffer.maxPoints)
        XCTAssertEqual(buffer.values.first, 50.0)
        XCTAssertEqual(buffer.values.last, Double(count - 1))
    }

    func testCapsAtMaxPointsAcrossChunksDroppingOldest() {
        var buffer = DataBuffer()
        buffer.append(parsedFrom: String(repeating: "1,", count: 600))
        buffer.append(parsedFrom: String(repeating: "2,", count: 600))

        XCTAssertEqual(buffer.values.count, DataBuffer.maxPoints)
        XCTAssertEqual(buffer.values.first, 1.0)
        XCTAssertEqual(buffer.values.last, 2.0)
    }

    func testRemoveAllClearsValues() {
        var buffer = DataBuffer()
        buffer.append(parsedFrom: "1.0, 2.0")
        buffer.removeAll()
        XCTAssertTrue(buffer.isEmpty)

        buffer.append(parsedFrom: "3.0")
        XCTAssertEqual(buffer.values, [3.0])
    }
}
