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

    // MARK: - append(value:)

    func testAppendValueAddsSingleValue() {
        var buffer = DataBuffer()
        buffer.append(value: 42.0)
        XCTAssertEqual(buffer.values, [42.0])
        XCTAssertFalse(buffer.isEmpty)
    }

    func testAppendValueAccumulatesAcrossCalls() {
        var buffer = DataBuffer()
        buffer.append(value: 1.0)
        buffer.append(value: 2.0)
        buffer.append(value: 3.0)
        XCTAssertEqual(buffer.values, [1.0, 2.0, 3.0])
    }

    func testAppendValueCapsAtMaxPointsDroppingOldest() {
        var buffer = DataBuffer()
        let count = DataBuffer.maxPoints + 50
        for i in 0..<count {
            buffer.append(value: Double(i))
        }

        XCTAssertEqual(buffer.values.count, DataBuffer.maxPoints)
        XCTAssertEqual(buffer.values.first, 50.0)
        XCTAssertEqual(buffer.values.last, Double(count - 1))
    }

    func testAppendValueAtCapacityDoesNotTrim() {
        var buffer = DataBuffer()
        for i in 0..<DataBuffer.maxPoints {
            buffer.append(value: Double(i))
        }

        XCTAssertEqual(buffer.values.count, DataBuffer.maxPoints)
        XCTAssertEqual(buffer.values.first, 0.0)
        XCTAssertEqual(buffer.values.last, Double(DataBuffer.maxPoints - 1))
    }

    func testAppendValueInterleavesWithParsedAppends() {
        var buffer = DataBuffer()
        buffer.append(parsedFrom: "1.0, 2.0")
        buffer.append(value: 3.0)
        buffer.append(parsedFrom: "4.0")
        buffer.append(value: 5.0)
        XCTAssertEqual(buffer.values, [1.0, 2.0, 3.0, 4.0, 5.0])
    }

    func testCapacityTrimmingSpansBothAppendMethods() {
        var buffer = DataBuffer()
        for i in 0..<(DataBuffer.maxPoints - 1) {
            buffer.append(value: Double(i))
        }
        // Two parsed values push the buffer one past capacity; the oldest
        // value-appended entry must be dropped.
        buffer.append(parsedFrom: "9001, 9002")

        XCTAssertEqual(buffer.values.count, DataBuffer.maxPoints)
        XCTAssertEqual(buffer.values.first, 1.0)
        XCTAssertEqual(buffer.values.last, 9002.0)
    }
}
