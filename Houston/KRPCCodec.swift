//
//  KRPCCodec.swift
//  Houston
//
//  kRPC values travel as raw `bytes` in Argument.value /
//  ProcedureResult.value (krpc.proto has no Value message). This codec
//  converts those bytes to and from Swift values per a Type's code,
//  following kRPC 0.9.0 client-spec/codec.html:
//
//    DOUBLE/FLOAT   8/4-byte little-endian IEEE 754
//    SINT32/SINT64  zigzag varint
//    UINT32/UINT64  varint
//    BOOL           varint 0 or 1
//    STRING/BYTES   varint byte length + payload
//    ENUMERATION    underlying integer as sint32 (zigzag varint)
//    CLASS          serialized Object message; a client sends the id
//                   alone, so id 0 serializes to zero bytes
//    STRUCT/TUPLE/LIST/SET/DICTIONARY  not implemented yet (stub)
//
//  Top-level nulls use Argument.is_null / ProcedureResult.is_null with
//  empty value bytes; encode(.none, _) returns empty Data for that use.

import Foundation

/// A reference to a kRPC class object. The client sends the id alone; the
/// server may also set serviceID/classID when the object's own class
/// differs from the class the value is declared as.
struct KRPCObjectValue: Sendable {
    var id: UInt64
    var serviceID: UInt32
    var classID: UInt32

    init(id: UInt64, serviceID: UInt32 = 0, classID: UInt32 = 0) {
        self.id = id
        self.serviceID = serviceID
        self.classID = classID
    }
}

/// A decoded kRPC value.
enum KRPCValue: Sendable {
    case none
    case double(Double)
    case float(Float)
    case sint32(Int32)
    case sint64(Int64)
    case uint32(UInt32)
    case uint64(UInt64)
    case bool(Bool)
    case string(String)
    case bytes(Data)
    case object(KRPCObjectValue)
    case enumeration(Int32)
}

extension KRPCValue: Equatable {
    /// Compares floats by bit pattern so NaN round-trips exactly.
    static func == (lhs: KRPCValue, rhs: KRPCValue) -> Bool {
        switch (lhs, rhs) {
        case (.none, .none): return true
        case (.double(let a), .double(let b)): return a.bitPattern == b.bitPattern
        case (.float(let a), .float(let b)): return a.bitPattern == b.bitPattern
        case (.sint32(let a), .sint32(let b)): return a == b
        case (.sint64(let a), .sint64(let b)): return a == b
        case (.uint32(let a), .uint32(let b)): return a == b
        case (.uint64(let a), .uint64(let b)): return a == b
        case (.bool(let a), .bool(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.bytes(let a), .bytes(let b)): return a == b
        case (.object(let a), .object(let b)):
            return a.id == b.id && a.serviceID == b.serviceID && a.classID == b.classID
        case (.enumeration(let a), .enumeration(let b)): return a == b
        default: return false
        }
    }
}

/// Errors from the kRPC value codec.
enum KRPCCodecError: Error, Equatable {
    /// Type code not implemented by this codec (collections, structs, etc.).
    case unsupportedType(Int)
    /// The KRPCValue case does not match the type's code.
    case valueDoesNotMatchType(Int)
    /// Input ended mid-encoding (including mid-varint).
    case truncatedData
    /// A declared length prefix exceeds the remaining bytes.
    case declaredLengthExceedsData(declared: UInt64, available: Int)
    /// A bool value was neither 0 nor 1.
    case invalidBool(UInt64)
    /// Bytes remained after decoding a complete value.
    case trailingBytes(Int)
    /// CLASS value bytes failed to parse as an Object message.
    case invalidObjectData
    /// A decoded integer exceeds the range of its declared type.
    case valueOutOfRange(Int)
}

/// Encodes and decodes kRPC values for a given schema `Type`.
enum KRPCCodec {
    // MARK: - Encode

    static func encode(_ value: KRPCValue, type: Krpc_Schema_Type) throws -> Data {
        // A .none value encodes as empty bytes; pair with is_null at the
        // call site for null arguments/results of any type.
        if case .none = value {
            return Data()
        }
        switch type.code {
        case .double:
            guard case .double(let v) = value else { throw mismatch(type) }
            return littleEndianBytes(v.bitPattern)
        case .float:
            guard case .float(let v) = value else { throw mismatch(type) }
            return littleEndianBytes(v.bitPattern)
        case .sint32:
            guard case .sint32(let v) = value else { throw mismatch(type) }
            return KRPCFraming.encodeVarint(UInt64(zigzag32(v)))
        case .sint64:
            guard case .sint64(let v) = value else { throw mismatch(type) }
            return KRPCFraming.encodeVarint(zigzag64(v))
        case .uint32:
            guard case .uint32(let v) = value else { throw mismatch(type) }
            return KRPCFraming.encodeVarint(UInt64(v))
        case .uint64:
            guard case .uint64(let v) = value else { throw mismatch(type) }
            return KRPCFraming.encodeVarint(v)
        case .bool:
            guard case .bool(let v) = value else { throw mismatch(type) }
            return KRPCFraming.encodeVarint(v ? 1 : 0)
        case .string:
            guard case .string(let v) = value else { throw mismatch(type) }
            let utf8 = Data(v.utf8)
            return KRPCFraming.encodeVarint(UInt64(utf8.count)) + utf8
        case .bytes:
            guard case .bytes(let v) = value else { throw mismatch(type) }
            return KRPCFraming.encodeVarint(UInt64(v.count)) + v
        case .enumeration:
            guard case .enumeration(let v) = value else { throw mismatch(type) }
            return KRPCFraming.encodeVarint(UInt64(zigzag32(v)))
        case .class:
            guard case .object(let o) = value else { throw mismatch(type) }
            var object = Krpc_Schema_Object()
            object.id = o.id
            object.serviceID = o.serviceID
            object.classID = o.classID
            return try object.serializedData()
        case .none:
            throw mismatch(type)
        case .struct, .tuple, .list, .set, .dictionary, .event, .procedureCall:
            throw KRPCCodecError.unsupportedType(type.code.rawValue)
        case .UNRECOGNIZED(let raw):
            throw KRPCCodecError.unsupportedType(raw)
        }
    }

    // MARK: - Decode

    static func decode(_ data: Data, type: Krpc_Schema_Type) throws -> KRPCValue {
        var offset = 0
        switch type.code {
        case .none:
            guard data.isEmpty else { throw KRPCCodecError.trailingBytes(data.count) }
            return .none
        case .double:
            let bits = try readLittleEndian(UInt64.self, from: data, offset: &offset)
            try finish(offset: offset, data: data)
            return .double(Double(bitPattern: bits))
        case .float:
            let bits = try readLittleEndian(UInt32.self, from: data, offset: &offset)
            try finish(offset: offset, data: data)
            return .float(Float(bitPattern: bits))
        case .sint32:
            let zz = try readVarint(from: data, offset: &offset)
            try finish(offset: offset, data: data)
            guard zz <= UInt64(UInt32.max) else { throw KRPCCodecError.valueOutOfRange(type.code.rawValue) }
            return .sint32(unzigzag32(zz))
        case .sint64:
            let zz = try readVarint(from: data, offset: &offset)
            try finish(offset: offset, data: data)
            return .sint64(unzigzag64(zz))
        case .uint32:
            let v = try readVarint(from: data, offset: &offset)
            try finish(offset: offset, data: data)
            guard v <= UInt64(UInt32.max) else { throw KRPCCodecError.valueOutOfRange(type.code.rawValue) }
            return .uint32(UInt32(truncatingIfNeeded: v))
        case .uint64:
            let v = try readVarint(from: data, offset: &offset)
            try finish(offset: offset, data: data)
            return .uint64(v)
        case .bool:
            let v = try readVarint(from: data, offset: &offset)
            try finish(offset: offset, data: data)
            guard v <= 1 else { throw KRPCCodecError.invalidBool(v) }
            return .bool(v == 1)
        case .string:
            let (slice, _) = try readLengthPrefixed(from: data, offset: &offset)
            try finish(offset: offset, data: data)
            return .string(String(decoding: slice, as: UTF8.self))
        case .bytes:
            let (slice, _) = try readLengthPrefixed(from: data, offset: &offset)
            try finish(offset: offset, data: data)
            return .bytes(slice)
        case .enumeration:
            let zz = try readVarint(from: data, offset: &offset)
            try finish(offset: offset, data: data)
            guard zz <= UInt64(UInt32.max) else { throw KRPCCodecError.valueOutOfRange(type.code.rawValue) }
            return .enumeration(unzigzag32(zz))
        case .class:
            let object: Krpc_Schema_Object
            do {
                object = try Krpc_Schema_Object(serializedBytes: data)
            } catch {
                throw KRPCCodecError.invalidObjectData
            }
            return .object(KRPCObjectValue(id: object.id, serviceID: object.serviceID, classID: object.classID))
        case .struct, .tuple, .list, .set, .dictionary, .event, .procedureCall:
            throw KRPCCodecError.unsupportedType(type.code.rawValue)
        case .UNRECOGNIZED(let raw):
            throw KRPCCodecError.unsupportedType(raw)
        }
    }

    // MARK: - Helpers

    private static func mismatch(_ type: Krpc_Schema_Type) -> KRPCCodecError {
        KRPCCodecError.valueDoesNotMatchType(type.code.rawValue)
    }

    private static func finish(offset: Int, data: Data) throws {
        guard offset == data.count else {
            throw KRPCCodecError.trailingBytes(data.count - offset)
        }
    }

    private static func littleEndianBytes<T: FixedWidthInteger>(_ value: T) -> Data {
        var host = value.littleEndian
        var data = Data(capacity: MemoryLayout<T>.size)
        withUnsafeBytes(of: &host) { buffer in
            data.append(contentsOf: buffer)
        }
        return data
    }

    private static func readLittleEndian<T: FixedWidthInteger>(
        _ type: T.Type, from data: Data, offset: inout Int
    ) throws -> T {
        let size = MemoryLayout<T>.size
        guard offset + size <= data.count else { throw KRPCCodecError.truncatedData }
        var value: T = 0
        for i in 0..<size {
            let byte = T(truncatingIfNeeded: data[data.startIndex + offset + i])
            value |= byte << T(clamping: 8 * i)
        }
        offset += size
        return value
    }

    private static func readVarint(from data: Data, offset: inout Int) throws -> UInt64 {
        guard offset < data.count else { throw KRPCCodecError.truncatedData }
        guard let (value, length) =
            KRPCFraming.decodeVarint(from: data.subdata(in: offset..<data.count))
        else {
            throw KRPCCodecError.truncatedData
        }
        offset += length
        return value
    }

    private static func readLengthPrefixed(
        from data: Data, offset: inout Int
    ) throws -> (Data, Int) {
        let length = try readVarint(from: data, offset: &offset)
        let remaining = data.count - offset
        guard length <= UInt64(remaining) else {
            let declared = min(length, UInt64(Int.max))
            throw KRPCCodecError.declaredLengthExceedsData(declared: declared, available: remaining)
        }
        let end = offset + Int(length)
        let slice = data.subdata(in: offset..<end)
        offset = end
        return (slice, Int(length))
    }

    // Zigzag encoding: signed -> unsigned so small negative numbers stay
    // short in varint form. Uses &<< so overflow wraps instead of trapping.
    private static func zigzag32(_ value: Int32) -> UInt32 {
        UInt32(truncatingIfNeeded: zigzag64(Int64(value)))
    }

    private static func unzigzag32(_ zigzag: UInt64) -> Int32 {
        Int32(truncatingIfNeeded: unzigzag64(zigzag))
    }

    private static func zigzag64(_ value: Int64) -> UInt64 {
        UInt64(bitPattern: value &<< 1) ^ UInt64(bitPattern: value >> 63)
    }

    private static func unzigzag64(_ zigzag: UInt64) -> Int64 {
        Int64(bitPattern: zigzag >> 1) ^ -Int64(bitPattern: zigzag & 1)
    }
}
