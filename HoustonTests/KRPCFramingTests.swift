//
//  KRPCFramingTests.swift
//  HoustonTests
//

import XCTest
@testable import Houston

final class KRPCFramingTests: XCTestCase {

    // MARK: - Varint encoding

    func testVarintKnownEncodings() {
        XCTAssertEqual(KRPCFraming.encodeVarint(0), Data([0x00]))
        XCTAssertEqual(KRPCFraming.encodeVarint(1), Data([0x01]))
        XCTAssertEqual(KRPCFraming.encodeVarint(127), Data([0x7F]))
        XCTAssertEqual(KRPCFraming.encodeVarint(128), Data([0x80, 0x01]))
        XCTAssertEqual(KRPCFraming.encodeVarint(300), Data([0xAC, 0x02]))
        XCTAssertEqual(KRPCFraming.encodeVarint(16383), Data([0xFF, 0x7F]))
        XCTAssertEqual(KRPCFraming.encodeVarint(16384), Data([0x80, 0x80, 0x01]))
        XCTAssertEqual(KRPCFraming.encodeVarint(UInt64.max),
                       Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01]))
    }

    func testVarintRoundTrip() throws {
        let values: [UInt64] = [0, 1, 63, 64, 127, 128, 255, 256, 300,
                                16383, 16384, UInt64(1) << 35,
                                (UInt64(1) << 63) - 1, UInt64(1) << 63,
                                UInt64.max - 1, UInt64.max]
        for value in values {
            let encoded = KRPCFraming.encodeVarint(value)
            let (decoded, length) = try XCTUnwrap(KRPCFraming.decodeVarint(from: encoded),
                                                  "varint \(value) failed to decode")
            XCTAssertEqual(decoded, value)
            XCTAssertEqual(length, encoded.count)
        }
    }

    func testAppendVarintAccumulates() {
        var data = Data([0xAA])
        KRPCFraming.appendVarint(300, to: &data)
        XCTAssertEqual(data, Data([0xAA, 0xAC, 0x02]))
    }

    func testVarintDecodeStopsAtTerminator() throws {
        // decodeVarint consumes only the varint itself; the caller uses the
        // returned length to find what follows.
        let (value, length) = try XCTUnwrap(KRPCFraming.decodeVarint(from: Data([0xAC, 0x02, 0xFF])))
        XCTAssertEqual(value, 300)
        XCTAssertEqual(length, 2)
    }

    // MARK: - Varint decode failure and incompleteness

    func testVarintDecodeIncompleteReturnsNil() {
        // A continuation bit with no following byte means "wait for more".
        XCTAssertNil(KRPCFraming.decodeVarint(from: Data([0x80])))
        XCTAssertNil(KRPCFraming.decodeVarint(from: Data([0x80, 0x80])))
        // Nine continuation bytes could still complete at a tenth byte.
        XCTAssertNil(KRPCFraming.decodeVarint(from: Data(repeating: 0x80, count: 9)))
    }

    func testVarintTenthByteRules() throws {
        // The tenth byte may carry only bit 63: 0x01 terminates a varint
        // whose value has bit 63 set.
        var data = Data(repeating: 0x80, count: 9)
        data.append(0x01)
        let (value, length) = try XCTUnwrap(KRPCFraming.decodeVarint(from: data))
        XCTAssertEqual(value, UInt64(1) << 63)
        XCTAssertEqual(length, 10)

        // A tenth byte carrying the continuation bit (or any other bit)
        // would need an eleventh byte, overflowing UInt64: invalid.
        data[9] = 0x80
        XCTAssertNil(KRPCFraming.decodeVarint(from: data))
        data[9] = 0x81
        XCTAssertNil(KRPCFraming.decodeVarint(from: data))
    }

    // MARK: - Frame encoding

    func testEncodeFrameKnownBytes() {
        XCTAssertEqual(KRPCFraming.encodeFrame(Data()), Data([0x00]))
        XCTAssertEqual(KRPCFraming.encodeFrame(Data([0xAA, 0xBB])),
                       Data([0x02, 0xAA, 0xBB]))
        // A 300-byte payload gets the two-byte varint prefix 0xAC 0x02.
        let payload = Data(repeating: 0x42, count: 300)
        var expected = Data([0xAC, 0x02])
        expected.append(payload)
        XCTAssertEqual(KRPCFraming.encodeFrame(payload), expected)
    }

    // MARK: - Incremental decoder

    func testDecoderSingleFrame() throws {
        var decoder = KRPCFrameDecoder()
        let frames = try decoder.append(KRPCFraming.encodeFrame(Data([0x01, 0x02, 0x03])))
        XCTAssertEqual(frames, [Data([0x01, 0x02, 0x03])])
        XCTAssertEqual(decoder.pendingByteCount, 0)
    }

    func testDecoderMultipleFramesInOneChunk() throws {
        var decoder = KRPCFrameDecoder()
        let chunk = KRPCFraming.encodeFrame(Data([0x01])) +
                    KRPCFraming.encodeFrame(Data([0x02, 0x02])) +
                    KRPCFraming.encodeFrame(Data())
        let frames = try decoder.append(chunk)
        XCTAssertEqual(frames, [Data([0x01]), Data([0x02, 0x02]), Data()])
    }

    func testDecoderEmptyFrame() throws {
        var decoder = KRPCFrameDecoder()
        XCTAssertEqual(try decoder.append(Data([0x00])), [Data()])
    }

    func testDecoderEmptyAppend() throws {
        var decoder = KRPCFrameDecoder()
        XCTAssertEqual(try decoder.append(Data()), [])
        XCTAssertEqual(decoder.pendingByteCount, 0)
    }

    func testDecoderWaitsForIncompleteFrame() throws {
        var decoder = KRPCFrameDecoder()
        let payload = Data(repeating: 0x01, count: 300) // two-byte length prefix
        let frame = KRPCFraming.encodeFrame(payload)
        // Length prefix plus part of the payload: nothing complete yet.
        XCTAssertEqual(try decoder.append(Data(frame.prefix(3))), [])
        XCTAssertEqual(decoder.pendingByteCount, 3)
        // The remainder completes the frame.
        XCTAssertEqual(try decoder.append(Data(frame.dropFirst(3))), [payload])
        XCTAssertEqual(decoder.pendingByteCount, 0)
    }

    func testDecoderFrameSplitByteByByte() throws {
        // Every chunk boundary, including inside the length varint, must
        // defer emission until the final payload byte arrives.
        var decoder = KRPCFrameDecoder()
        let payload = Data(repeating: 0x7E, count: 300)
        var emitted: [Data] = []
        for byte in KRPCFraming.encodeFrame(payload) {
            emitted.append(contentsOf: try decoder.append(Data([byte])))
        }
        XCTAssertEqual(emitted, [payload])
        XCTAssertEqual(decoder.pendingByteCount, 0)
    }

    // MARK: - Decoder error paths

    func testDecoderEnforcesFrameLimit() {
        var decoder = KRPCFrameDecoder(frameLimit: 4)
        let frame = KRPCFraming.encodeFrame(Data(repeating: 0, count: 5))
        XCTAssertThrowsError(try decoder.append(frame)) { error in
            guard case KRPCFramingError.frameTooLarge(let claimed, let limit) = error else {
                return XCTFail("expected frameTooLarge, got \(error)")
            }
            XCTAssertEqual(claimed, 5)
            XCTAssertEqual(limit, 4)
        }
        // The untrustworthy buffer is dropped after an oversized frame.
        XCTAssertEqual(decoder.pendingByteCount, 0)
    }

    func testDecoderAcceptsFrameExactlyAtLimit() throws {
        var decoder = KRPCFrameDecoder(frameLimit: 4)
        let payload = Data(repeating: 0xAB, count: 4)
        let frames = try decoder.append(KRPCFraming.encodeFrame(payload))
        XCTAssertEqual(frames, [payload])
    }

    func testDecoderOverlongVarintIsFatal() {
        var decoder = KRPCFrameDecoder()
        // Eleven continuation bytes: no valid varint can be this long.
        XCTAssertThrowsError(try decoder.append(Data(repeating: 0x80, count: 11))) { error in
            guard case KRPCFramingError.truncatedFrame = error else {
                return XCTFail("expected truncatedFrame, got \(error)")
            }
        }
    }

    func testDecoderWaitsForLongVarintUntilTenthByte() throws {
        var decoder = KRPCFrameDecoder()
        // Nine continuation bytes could still complete: wait.
        XCTAssertEqual(try decoder.append(Data(repeating: 0x80, count: 9)), [])
        // A tenth continuation byte overflows UInt64: fatal.
        XCTAssertThrowsError(try decoder.append(Data([0x80]))) { error in
            guard case KRPCFramingError.truncatedFrame = error else {
                return XCTFail("expected truncatedFrame, got \(error)")
            }
        }
    }
}