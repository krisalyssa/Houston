# Houston

Houston is a macOS app for watching telemetry from a [kRPC](https://github.com/krpc/krpc)
server: connect to a host and port, and received values are parsed into a line chart
above a scrolling table.

## Protobuf code generation

The kRPC wire-protocol messages live in this repo as generated Swift code:

- `Houston/Generated/krpc.proto` — pinned copy of kRPC's
  [`protobuf/krpc.proto`](https://github.com/krpc/krpc/blob/f217c19c50bc62be79b719d8fb1761d74175f0c7/protobuf/krpc.proto)
  (upstream commit `f217c19`), kept byte-identical for provenance.
- `Houston/Generated/krpc.pb.swift` — generated from the proto; do not edit by hand.

To regenerate after updating the schema:

1. Build `protoc-gen-swift` from the swift-protobuf version pinned in
   `Package.resolved` (currently **1.44.0** — keep the plugin version matched to
   the pin so the generated code stays compatible with the linked runtime):

   ```sh
   git clone --depth 1 --branch 1.44.0 https://github.com/apple/swift-protobuf.git
   cd swift-protobuf
   swift build -c release --product protoc-gen-swift
   cd ..
   ```

2. Regenerate with `protoc` (37.1 was used here), from the repo root:

   ```sh
   protoc \
     --proto_path=Houston/Generated \
     --plugin=protoc-gen-swift=/path/to/swift-protobuf/.build/release/protoc-gen-swift \
     --swift_out=Houston/Generated \
     krpc.proto
   ```

   This overwrites `Houston/Generated/krpc.pb.swift` in place.
