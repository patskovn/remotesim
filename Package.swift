// swift-tools-version:6.0

import PackageDescription

var products: [Product] = []

var dependencies: [Package.Dependency] = [
  .package(url: "https://github.com/grpc/grpc-swift-2.git", exact: "2.4.3"),
  .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", exact: "2.4.1"),
  .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.38.1"),
]

var targets: [Target] = [
  // Generated from Proto/remotesim.proto by Scripts/generate-proto.sh, and checked in.
  .target(
    name: "RemoteSimProtocol",
    dependencies: [
      .product(name: "GRPCCore", package: "grpc-swift-2"),
      .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
      .product(name: "SwiftProtobuf", package: "swift-protobuf"),
    ],
    swiftSettings: [.swiftLanguageMode(.v5)]
  ),
  // The bytes of the QUIC session that carries the picture and the sound, for both ends.
  .target(name: "RemoteSimWire"),
  .testTarget(name: "RemoteSimWireTests", dependencies: ["RemoteSimWire"]),
]

let package = Package(
  name: "remotesim",
  platforms: [.macOS(.v15)],
  products: products,
  dependencies: dependencies,
  targets: targets
)
