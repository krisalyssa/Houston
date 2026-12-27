import Foundation
import SwiftProtobuf
import GRPCCore
import GRPCNIOTransportHTTP2
import GRPCProtobuf

/// Temporary compile-time check that the SwiftProtobuf and gRPC Swift packages
/// are wired into the app target: the imports must resolve, and a protobuf
/// message must serialize and round-trip. Removed after the first successful
/// build once real gRPC code lands.
enum GRPCSmokeTest {
    static func run() throws {
        var message = Google_Protobuf_StringValue()
        message.value = "houston"

        let bytes = try message.serializedData()
        let roundTripped = try Google_Protobuf_StringValue(serializedBytes: bytes)

        precondition(roundTripped.value == message.value, "protobuf round-trip failed")
    }
}
