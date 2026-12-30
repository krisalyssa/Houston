import Foundation

/// Errors from the kRPC wire framing layer.
enum KRPCFramingError: LocalizedError {
    /// A frame header claimed a payload larger than the configured cap.
    case frameTooLarge(claimed: Int, limit: Int)
    /// The stream ended in the middle of a varint or payload.
    case truncatedFrame

    var errorDescription: String? {
        switch self {
        case .frameTooLarge(let claimed, let limit):
            return "kRPC frame claims \(claimed) bytes, over the \(limit)-byte limit."
        case .truncatedFrame:
            return "kRPC frame ended before the message was complete."
        }
    }
}

/// Encodes and decodes kRPC's message framing.
///
/// Every kRPC message on the wire is a protobuf `Message` serialized to
/// bytes, prefixed with its length encoded as an unsigned varint (the same
/// encoding protobuf uses for int32/int64 fields, but without zigzag).
enum KRPCFraming {

    /// Default cap on a single frame's payload. The kRPC server itself
    /// rejects first messages over 64 KiB; this limit only guards a client
    /// against a corrupt or hostile length prefix.
    static let defaultFrameLimit = 16 * 1024 * 1024

    /// Appends `value` to `data` as an unsigned varint.
    static func appendVarint(_ value: UInt64, to data: inout Data) {
        var remaining = value
        while remaining >= 0x80 {
            data.append(UInt8(remaining & 0x7F) | 0x80)
            remaining >>= 7
        }
        data.append(UInt8(remaining))
    }

    /// Encodes `value` as an unsigned varint.
    static func encodeVarint(_ value: UInt64) -> Data {
        var data = Data()
        appendVarint(value, to: &data)
        return data
    }

    /// Decodes one unsigned varint from the front of `data`.
    ///
    /// Returns the value and the number of bytes consumed, or `nil` if the
    /// buffer does not yet hold a complete varint (the caller should wait
    /// for more bytes) or holds an invalid one (longer than ten bytes, or a
    /// tenth byte carrying more than bit 63).
    static func decodeVarint(from data: Data) -> (value: UInt64, length: Int)? {
        var value: UInt64 = 0
        for position in 0..<min(10, data.count) {
            let byte = data[data.startIndex + position]
            if position == 9 {
                // The tenth byte may only carry bit 63; anything larger
                // overflows UInt64 and is invalid.
                guard byte <= 0x01 else { return nil }
            }
            value |= UInt64(byte & 0x7F) << (7 * position)
            if byte & 0x80 == 0 {
                return (value, position + 1)
            }
        }
        return nil // Continuation bit set past the tenth byte: invalid.
    }

    /// Encodes `payload` as a length-prefixed frame.
    static func encodeFrame(_ payload: Data) -> Data {
        var frame = Data()
        appendVarint(UInt64(payload.count), to: &frame)
        frame.append(payload)
        return frame
    }
}

/// Incremental decoder for length-prefixed kRPC frames.
///
/// Feed it received bytes in arbitrary chunk boundaries; it yields complete
/// frames as they arrive. A frame whose declared size exceeds the limit is
/// reported as an error and the buffered bytes are dropped, since the stream
/// can no longer be trusted to line up with frame boundaries.
struct KRPCFrameDecoder {

    let frameLimit: Int
    private var buffer = Data()

    init(frameLimit: Int = KRPCFraming.defaultFrameLimit) {
        self.frameLimit = frameLimit
    }

    /// Number of bytes buffered but not yet emitted as a full frame.
    var pendingByteCount: Int { buffer.count }

    /// Appends newly received bytes and returns every complete frame found.
    ///
    /// - Throws: `.frameTooLarge` when a length prefix exceeds `frameLimit`.
    mutating func append(_ data: Data) throws -> [Data] {
        buffer.append(data)
        var frames: [Data] = []

        while true {
            guard let (length, varintLength) = KRPCFraming.decodeVarint(from: buffer) else {
                // decodeVarint returns nil for both "incomplete" and "invalid".
                // With ten bytes buffered, nil can only mean an over-long
                // varint, which is fatal; otherwise wait for more bytes.
                if buffer.count >= 10 {
                    throw KRPCFramingError.truncatedFrame
                }
                break
            }
            guard length <= UInt64(frameLimit) else {
                buffer.removeAll(keepingCapacity: true)
                throw KRPCFramingError.frameTooLarge(claimed: Int(length), limit: frameLimit)
            }
            let totalLength = varintLength + Int(length)
            guard buffer.count >= totalLength else { break } // Payload incomplete.

            let start = buffer.startIndex + varintLength
            let end = start + Int(length)
            frames.append(buffer.subdata(in: start..<end))
            buffer.removeFirst(totalLength)
        }

        return frames
    }
}
