//
//  KRPCCodecTests.swift
//  HoustonTests
//

import XCTest
@testable import Houston

final class KRPCCodecTests: XCTestCase {
    private func schemaType(_ code: Krpc_Schema_Type.TypeCode) -> Krpc_Schema_Type {
        var type = Krpc_Schema_Type()
        type.code = code
        return type
    }

    private func roundTrip(_ value: KRPCValue, _ code: Krpc_Schema_Type.TypeCode) throws {
        let type = schemaType(code)
        let encoded = try KRPCCodec.encode(value, type: type)
        let decoded = try KRPCCodec.decode(encoded, type: type)
        XCTAssertEqual(decoded, value)
    }

    // MARK: - Float round-trips

    func testDoubleRoundTrip() throws {
        for value in [0.0, -0.0, 1.0, -1.0, 0.5, 1.7976931348623157e308,
                      Double.leastNormalMagnitude, Double.leastNonzeroMagnitude,
                      Double.infinity, -Double.infinity, .nan] {
            try roundTrip(.double(value), .double)
        }
    }

    func testFloatRoundTrip() throws {
        for value in [0.0, -0.0, 1.0, -1.0, 0.5, Float.greatestFiniteMagnitude,
                      Float.leastNormalMagnitude, Float.leastNonzeroMagnitude,
                      Float.infinity, -Float.infinity, .nan] {
            try roundTrip(.float(value), .float)
        }
    }

    func testDoubleEncodingIsLittleEndian() throws {
        let encoded = try KRPCCodec.encode(.double(1.0), type: schemaType(.double))
        XCTAssertEqual(encoded, Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x3F]))
    }

    func testFloatEncodingIsLittleEndian() throws {
        let encoded = try KRPCCodec.encode(.float(1.0), type: schemaType(.float))
        XCTAssertEqual(encoded, Data([0x00, 0x00, 0x80, 0x3F]))
    }

    // MARK: - Integer round-trips

    func testSint32RoundTrip() throws {
        for value in [Int32(0), 1, -1, 63, 64, -64, -65, 127, 128, -128, -129,
                      Int32.max, Int32.min, Int32.min + 1] {
            try roundTrip(.sint32(value), .sint32)
        }
    }

    func testSint64RoundTrip() throws {
        for value in [Int64(0), 1, -1, Int64.max, Int64.min, Int64.min + 1,
                      Int64(1) << 35, -(Int64(1) << 35), 300] {
            try roundTrip(.sint64(value), .sint64)
        }
    }

    func testUint32RoundTrip() throws {
        for value in [UInt32(0), 1, 127, 128, 16383, 16384, UInt32.max,
                      UInt32(1) << 31] {
            try roundTrip(.uint32(value), .uint32)
        }
    }

    func testUint64RoundTrip() throws {
        for value in [UInt64(0), 1, 127, 128, 16383, 16384, UInt64.max,
                      UInt64.max - 1, UInt64(1) << 63] {
            try roundTrip(.uint64(value), .uint64)
        }
    }

    func testBoolRoundTrip() throws {
        try roundTrip(.bool(true), .bool)
        try roundTrip(.bool(false), .bool)
    }

    func testKnownZigzagBytes() throws {
        // zigzag: 0 -> 0, -1 -> 1, 1 -> 2, Int32.min -> 0xFFFFFFFF
        XCTAssertEqual(try KRPCCodec.encode(.sint32(0), type: schemaType(.sint32)), Data([0x00]))
        XCTAssertEqual(try KRPCCodec.encode(.sint32(-1), type: schemaType(.sint32)), Data([0x01]))
        XCTAssertEqual(try KRPCCodec.encode(.sint32(1), type: schemaType(.sint32)), Data([0x02]))
        XCTAssertEqual(try KRPCCodec.encode(.sint32(Int32.min), type: schemaType(.sint32)),
                       Data([0xFF, 0xFF, 0xFF, 0xFF, 0x0F]))
        // plain varint: 300 -> 0xAC 0x02
        XCTAssertEqual(try KRPCCodec.encode(.uint32(300), type: schemaType(.uint32)),
                       Data([0xAC, 0x02]))
        // bool
        XCTAssertEqual(try KRPCCodec.encode(.bool(true), type: schemaType(.bool)), Data([0x01]))
        XCTAssertEqual(try KRPCCodec.encode(.bool(false), type: schemaType(.bool)), Data([0x00]))
    }

    // MARK: - String and bytes

    func testStringRoundTrip() throws {
        let strings = ["", "a", "hello world", "a\0b", "héllo", "世界", "🚀",
                       "\u{FEFF}bom", "\u{0}\u{1}\u{1F}control",
                       String(repeating: "x", count: 127),
                       String(repeating: "x", count: 128),
                       String(repeating: "x", count: 16383),
                       String(repeating: "x", count: 16384),
                       String(repeating: "y", count: 70000)]
        for value in strings {
            try roundTrip(.string(value), .string)
        }
    }

    func testStringKnownBytes() throws {
        // "hi" -> length 2 then 'h' 'i'
        XCTAssertEqual(try KRPCCodec.encode(.string("hi"), type: schemaType(.string)),
                       Data([0x02, 0x68, 0x69]))
        // empty string -> just length 0
        XCTAssertEqual(try KRPCCodec.encode(.string(""), type: schemaType(.string)),
                       Data([0x00]))
    }

    func testBytesRoundTrip() throws {
        let payloads = [Data(), Data([0x00]), Data([0xFF, 0xFE, 0x80]),
                        Data(repeating: 0xAB, count: 70000)]
        for value in payloads {
            try roundTrip(.bytes(value), .bytes)
        }
    }

    func testBytesPreservesInvalidUTF8() throws {
        let invalid = Data([0xFF, 0xFE])
        let encoded = try KRPCCodec.encode(.bytes(invalid), type: schemaType(.bytes))
        let decoded = try KRPCCodec.decode(encoded, type: schemaType(.bytes))
        XCTAssertEqual(decoded, .bytes(invalid))
    }

    // MARK: - Enumeration, class, none

    func testEnumerationRoundTrip() throws {
        for value in [Int32(0), 1, -1, Int32.max, Int32.min] {
            try roundTrip(.enumeration(value), .enumeration)
        }
    }

    func testClassRoundTrip() throws {
        try roundTrip(.object(KRPCObjectValue(id: 0)), .class)
        try roundTrip(.object(KRPCObjectValue(id: 1)), .class)
        try roundTrip(.object(KRPCObjectValue(id: UInt64.max)), .class)
        try roundTrip(.object(KRPCObjectValue(id: 42, serviceID: 7, classID: 3)), .class)
    }

    func testClassIdZeroSerializesToEmpty() throws {
        let encoded = try KRPCCodec.encode(.object(KRPCObjectValue(id: 0)),
                                           type: schemaType(.class))
        XCTAssertEqual(encoded, Data())
        // An empty message decodes back as id 0.
        let decoded = try KRPCCodec.decode(Data(), type: schemaType(.class))
        XCTAssertEqual(decoded, .object(KRPCObjectValue(id: 0)))
    }

    func testNoneEncodesToEmptyBytes() throws {
        for code in [Krpc_Schema_Type.TypeCode.sint32, .string, .class, .list] {
            XCTAssertEqual(try KRPCCodec.encode(.none, type: schemaType(code)), Data())
        }
        XCTAssertEqual(try KRPCCodec.decode(Data(), type: schemaType(.none)), .none)
    }

    // MARK: - Failure cases

    func testTruncatedScalarsFail() {
        XCTAssertThrowsError(try KRPCCodec.decode(Data([0x01, 0x02, 0x03, 0x04]),
                                                  type: schemaType(.double)))
        XCTAssertThrowsError(try KRPCCodec.decode(Data([0x01, 0x02]),
                                                  type: schemaType(.float)))
        for code in [Krpc_Schema_Type.TypeCode.sint32, .sint64, .uint32, .uint64,
                     .bool, .string, .bytes, .enumeration] {
            XCTAssertThrowsError(try KRPCCodec.decode(Data(), type: schemaType(code)),
                                 "empty data should not decode as \(code)")
        }
    }

    func testVarintTruncationFails() {
        // Continuation bit set but no following byte.
        XCTAssertThrowsError(try KRPCCodec.decode(Data([0x80]), type: schemaType(.sint64)))
        // Varint longer than 10 bytes is invalid.
        let eleven = Data(repeating: 0x80, count: 11)
        XCTAssertThrowsError(try KRPCCodec.decode(eleven, type: schemaType(.sint64)))
    }

    func testDeclaredLengthExceedsDataFails() {
        // Length 100, only 3 bytes present.
        let data = Data([0x64, 0x61, 0x62, 0x63])
        XCTAssertThrowsError(try KRPCCodec.decode(data, type: schemaType(.string))) { error in
            XCTAssertEqual(error as? KRPCCodecError,
                           .declaredLengthExceedsData(declared: 100, available: 3))
        }
    }

    func testInvalidBoolFails() {
        XCTAssertThrowsError(try KRPCCodec.decode(Data([0x02]), type: schemaType(.bool))) { error in
            XCTAssertEqual(error as? KRPCCodecError, .invalidBool(2))
        }
    }

    func testTrailingBytesFail() {
        var doubleBytes = Data(repeating: 0, count: 8)
        doubleBytes.append(0xFF)
        XCTAssertThrowsError(try KRPCCodec.decode(doubleBytes, type: schemaType(.double))) { error in
            XCTAssertEqual(error as? KRPCCodecError, .trailingBytes(1))
        }
        XCTAssertThrowsError(try KRPCCodec.decode(Data([0x01, 0x02]), type: schemaType(.sint32)))
    }

    func testZeroBytesFailForAllNonNoneTypes() {
        // .class is excluded: empty data is a valid id-0 object.
        for code in [Krpc_Schema_Type.TypeCode.double, .float, .sint32, .sint64,
                     .uint32, .uint64, .bool, .string, .bytes, .enumeration] {
            XCTAssertThrowsError(try KRPCCodec.decode(Data(), type: schemaType(code)),
                                 "empty data should not decode as \(code)")
        }
    }

    func testValueOutOfRangeFails() {
        // 2^32 as a varint exceeds sint32/uint32 range.
        let tooBig = Data([0x80, 0x80, 0x80, 0x80, 0x10])
        XCTAssertThrowsError(try KRPCCodec.decode(tooBig, type: schemaType(.sint32))) { error in
            XCTAssertEqual(error as? KRPCCodecError, .valueOutOfRange(3))
        }
        XCTAssertThrowsError(try KRPCCodec.decode(tooBig, type: schemaType(.uint32))) { error in
            XCTAssertEqual(error as? KRPCCodecError, .valueOutOfRange(5))
        }
    }

    func testInvalidObjectDataFails() {
        // 0xFF is an invalid protobuf tag/wire type.
        XCTAssertThrowsError(try KRPCCodec.decode(Data([0xFF]), type: schemaType(.class))) { error in
            XCTAssertEqual(error as? KRPCCodecError, .invalidObjectData)
        }
    }

    func testTypeMismatchFails() {
        XCTAssertThrowsError(try KRPCCodec.encode(.string("x"), type: schemaType(.double))) { error in
            XCTAssertEqual(error as? KRPCCodecError, .valueDoesNotMatchType(1))
        }
        XCTAssertThrowsError(try KRPCCodec.encode(.double(1.0), type: schemaType(.sint32))) { error in
            XCTAssertEqual(error as? KRPCCodecError, .valueDoesNotMatchType(3))
        }
        XCTAssertThrowsError(try KRPCCodec.encode(.object(KRPCObjectValue(id: 1)),
                                                  type: schemaType(.bool)))
        XCTAssertThrowsError(try KRPCCodec.decode(Data([0x01, 0x02]), type: schemaType(.none)))
    }

    func testUnsupportedTypesThrow() {
        let unsupported: [(Krpc_Schema_Type.TypeCode, Int)] = [
            (.struct, 102), (.tuple, 300), (.list, 301), (.set, 302),
            (.dictionary, 303), (.event, 200), (.procedureCall, 201),
        ]
        for (code, raw) in unsupported {
            XCTAssertThrowsError(try KRPCCodec.encode(.bool(true), type: schemaType(code))) { error in
                XCTAssertEqual(error as? KRPCCodecError, .unsupportedType(raw))
            }
            XCTAssertThrowsError(try KRPCCodec.decode(Data([0x01]), type: schemaType(code))) { error in
                XCTAssertEqual(error as? KRPCCodecError, .unsupportedType(raw))
            }
        }
    }
}
