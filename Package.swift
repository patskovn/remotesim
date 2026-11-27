// swift-tools-version:6.0

import Foundation
import PackageDescription

// The client (`remotesim`) is pure Swift and builds anywhere. The server (`remotesimd`) drives a
// simulator through idb's libraries, which are not fetched from here: point REMOTESIM_IDB_LIBRARIES
// at an idb libraries package (see README), or put one, or a link to one, at ./idb-libraries. Without
// one the package holds the client alone.
let idbLibrariesPath = Context.environment["REMOTESIM_IDB_LIBRARIES"] ?? "idb-libraries"
let idbLibrariesURL = URL(fileURLWithPath: idbLibrariesPath, relativeTo: URL(fileURLWithPath: Context.packageDirectory)).standardizedFileURL
let hasIDBLibraries = FileManager.default.fileExists(atPath: idbLibrariesURL.appendingPathComponent("Package.swift").path)
// SwiftPM names a package at a path after its directory.
let idbPackage = idbLibrariesURL.lastPathComponent

let grpc: [Target.Dependency] = [
  .product(name: "GRPCCore", package: "grpc-swift-2"),
  .product(name: "GRPCNIOTransportHTTP2Posix", package: "grpc-swift-nio-transport"),
]

var products: [Product] = [
  .executable(name: "remotesim", targets: ["remotesim"])
]

var dependencies: [Package.Dependency] = [
  .package(url: "https://github.com/grpc/grpc-swift-2.git", exact: "2.4.3"),
  .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", exact: "2.9.2"),
  .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", exact: "2.4.1"),
  .package(url: "https://github.com/apple/swift-protobuf.git", exact: "1.38.1"),
  .package(url: "https://github.com/apple/swift-argument-parser.git", exact: "1.8.2"),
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
  // shm_open, which is variadic and so not callable from Swift.
  .target(name: "RemoteSimShm"),
  .executableTarget(
    name: "remotesim",
    dependencies: [
      "RemoteSimProtocol",
      "RemoteSimWire",
      "RemoteSimShm",
      .product(name: "ArgumentParser", package: "swift-argument-parser"),
    ] + grpc
  ),
  .testTarget(name: "RemoteSimWireTests", dependencies: ["RemoteSimWire"]),
  .testTarget(name: "RemoteSimClientTests", dependencies: ["remotesim", "RemoteSimProtocol", "RemoteSimWire"]),
]

if hasIDBLibraries {
  let idb: [Target.Dependency] = [
    .product(name: "FBArtifactStaging", package: idbPackage),
    .product(name: "FBControlCore", package: idbPackage),
    .product(name: "FBSimulatorControl", package: idbPackage),
    .product(name: "FBVideoCore", package: idbPackage),
    .product(name: "FBSimulatorVideo", package: idbPackage),
  ]
  products.append(.executable(name: "remotesimd", targets: ["remotesimd"]))
  dependencies.append(.package(path: idbLibrariesURL.path))
  targets += [
    .target(
      name: "RemoteSimServer",
      dependencies: ["RemoteSimProtocol", "RemoteSimWire"] + idb + grpc
    ),
    .executableTarget(
      name: "remotesimd",
      dependencies: ["RemoteSimServer", .product(name: "ArgumentParser", package: "swift-argument-parser")] + idb + grpc
    ),
    .testTarget(name: "RemoteSimServerTests", dependencies: ["RemoteSimServer", "RemoteSimWire"] + idb),
  ]
}

let package = Package(
  name: "remotesim",
  platforms: [.macOS(.v15)],
  products: products,
  dependencies: dependencies,
  targets: targets
)
