import Foundation

/// Accumulates numeric values parsed from received TCP data.
///
/// Text is split on commas, semicolons, tabs, and line breaks; whitespace-padded
/// tokens that parse as `Double` are kept, everything else is ignored. The buffer
/// holds at most `maxPoints` values, dropping the oldest when it overflows.
struct DataBuffer {
    static let maxPoints = 1000

    private static let separators = CharacterSet(charactersIn: ",\n\r\t;")

    private(set) var values: [Double] = []

    var isEmpty: Bool { values.isEmpty }

    /// Parses `text` and appends any numeric tokens to the buffer.
    mutating func append(parsedFrom text: String) {
        for token in text.components(separatedBy: Self.separators) {
            let trimmed = token.trimmingCharacters(in: .whitespaces)
            if let value = Double(trimmed) {
                values.append(value)
            }
        }
        trimToCapacity()
    }

    /// Appends a single value to the buffer.
    mutating func append(value: Double) {
        values.append(value)
        trimToCapacity()
    }

    mutating func removeAll() {
        values.removeAll()
    }

    private mutating func trimToCapacity() {
        if values.count > Self.maxPoints {
            values.removeFirst(values.count - Self.maxPoints)
        }
    }
}
