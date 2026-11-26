#!/bin/bash
# Regenerates Sources/RemoteSimProtocol from Proto/remotesim.proto. Needs protoc (brew install protobuf).
# The Swift plugins are built from this package's own pinned dependencies, so the generated code
# matches the runtime it is compiled against.
set -euo pipefail
cd "$(dirname "$0")/.."

command -v protoc >/dev/null || { echo "error: protoc is not installed (brew install protobuf)" >&2; exit 1; }
swift build -c release --product protoc-gen-swift
swift build -c release --product protoc-gen-grpc-swift-2
plugins="$(swift build -c release --show-bin-path)"

protoc \
  --proto_path=Proto \
  --swift_out=Visibility=Public:Sources/RemoteSimProtocol \
  --grpc-swift_out=Visibility=Public,Client=true,Server=true:Sources/RemoteSimProtocol \
  --plugin=protoc-gen-swift="$plugins/protoc-gen-swift" \
  --plugin=protoc-gen-grpc-swift="$plugins/protoc-gen-grpc-swift-2" \
  Proto/remotesim.proto
echo "Generated Sources/RemoteSimProtocol"
