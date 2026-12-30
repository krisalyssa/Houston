#!/bin/bash
# Regenerates Houston/Generated/krpc.pb.swift from Houston/Generated/krpc.proto.
#
# The generated file is checked in so that builds and CI never need protoc;
# run this script only when the kRPC schema changes.
#
# Requirements:
#   brew install protobuf swift-protobuf
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
proto_dir="$repo_root/Houston/Generated"
out_dir="$repo_root/Houston/Generated"

if ! command -v protoc >/dev/null 2>&1; then
    echo "error: protoc not found. Install with: brew install protobuf" >&2
    exit 1
fi
if ! command -v protoc-gen-swift >/dev/null 2>&1; then
    echo "error: protoc-gen-swift not found. Install with: brew install swift-protobuf" >&2
    exit 1
fi

# The file argument is resolved relative to the -I directory, so pass the
# bare name and let protoc find it under $proto_dir.
protoc -I"$proto_dir" --swift_out="$out_dir" krpc.proto

echo "Generated $out_dir/krpc.pb.swift"
