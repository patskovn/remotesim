import FBControlCore
import FBSimulatorControl
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix

public enum RemoteSimServerError: Error, LocalizedError {
  case simulatorNotFound(udid: String, known: [String])
  case noBootedSimulator
  case severalBootedSimulators([String])
  case notBooted(udid: String, name: String)

  public var errorDescription: String? {
    switch self {
    case let .simulatorNotFound(udid, known):
      return "There is no simulator \(udid). The simulators here are: \(known.joined(separator: ", "))"
    case .noBootedSimulator:
      return "No simulator is booted. Boot one, or name one with --udid"
    case let .severalBootedSimulators(booted):
      return "Several simulators are booted, so name one with --udid: \(booted.joined(separator: ", "))"
    case let .notBooted(udid, name):
      return "The simulator \(name) (\(udid)) is not booted"
    }
  }
}

/// Serves one simulator to remotesim clients over gRPC.
public enum RemoteSimServer {

  /// The simulator with `udid`, or the only booted one for "booted". The set it comes from is
  /// returned with it: it keeps the simulator's state current for as long as it is held.
  public static func simulator(udid: String, logger: any ControlCoreLogger) throws -> (simulator: Simulator, set: SimulatorSet) {
    // The frameworks of Xcode that idb's libraries talk to simulators with.
    try SimulatorControlFrameworkLoader.essentialFrameworks.loadPrivateFrameworks(logger)
    try SimulatorControlFrameworkLoader.xcodeFrameworks.loadPrivateFrameworks(logger)
    let configuration = SimulatorControlConfiguration(deviceSetPath: nil, logger: logger, hidEventLogging: .redacted)
    let set = try SimulatorControlBootstrap(configuration: configuration).set
    let simulator: Simulator
    if udid.lowercased() == "booted" {
      let booted = set.allSimulators.filter { $0.state == .booted }
      guard let only = booted.first else {
        throw RemoteSimServerError.noBootedSimulator
      }
      guard booted.count == 1 else {
        throw RemoteSimServerError.severalBootedSimulators(booted.map { "\($0.name) (\($0.udid))" })
      }
      simulator = only
    } else {
      guard let named = set.simulator(withUDID: udid) else {
        throw RemoteSimServerError.simulatorNotFound(udid: udid, known: set.allSimulators.map { "\($0.name) (\($0.udid))" })
      }
      simulator = named
    }
    guard simulator.state == .booted else {
      throw RemoteSimServerError.notBooted(udid: simulator.udid, name: simulator.name)
    }
    return (simulator, set)
  }

  /// How much a client may send ahead of what the server has read, per call and per connection.
  static let receiveWindow = 16 << 20
  /// The most a client may put in one HTTP/2 frame: a chunk of an app as it sends them.
  static let largestFrame = 1 << 20

  /// Serves `simulator` on `port` of every interface until the task is cancelled. `listening` is
  /// called with the port once it is open.
  public static func serve(
    simulator: Simulator, port: Int, logger: any ControlCoreLogger, listening: @escaping @Sendable (Int) -> Void = { _ in }
  ) async throws {
    let transport = HTTP2ServerTransport.Posix(
      address: .ipv6(host: "::", port: port), transportSecurity: .plaintext,
      config: .defaults { config in
        // For an app being installed. HTTP/2's defaults let a client send 64 KiB before it must wait
        // to be told that they were read, which holds a wired link to a quarter of what it carries.
        config.http2.targetWindowSize = Self.receiveWindow
        config.http2.maxFrameSize = Self.largestFrame
      })
    let server = GRPCServer(transport: transport, services: [RemoteSimService(simulator: simulator, logger: logger)])
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        try await server.serve()
      }
      group.addTask {
        let address = try await transport.listeningAddress
        listening(address.ipv6?.port ?? address.ipv4?.port ?? port)
      }
      try await withTaskCancellationHandler {
        try await group.waitForAll()
      } onCancel: {
        server.beginGracefulShutdown()
      }
    }
  }
}
