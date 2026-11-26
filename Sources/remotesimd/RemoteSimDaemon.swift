import ArgumentParser
import FBControlCore
import Foundation
import RemoteSimServer

/// Runs beside a simulator and serves it to `remotesim` clients: its screen and sound over QUIC,
/// and input back.
@main
struct RemoteSimDaemon: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "remotesimd",
    abstract: "Serve a simulator's screen, sound and input to remotesim clients.",
    discussion: "Start it on the Mac the simulator runs on, from a terminal application: for the simulator's sound to be sent, the application that starts it must be allowed to record system audio (System Settings > Privacy & Security > Screen & System Audio Recording > System Audio Recording Only). One started over SSH sends the picture without sound.")

  @Option(help: "The simulator to serve: its UDID, or `booted` for the only booted one.")
  var udid = "booted"

  @Option(help: "The TCP port clients ask for a stream on. The stream itself goes over UDP, on a port chosen for each.")
  var port = 10900

  func run() async throws {
    signal(SIGPIPE, SIG_IGN)
    let logger = ConsumerLogger(fileDescriptor: STDERR_FILENO, closeOnEndOfFile: false).withDateFormatEnabled(true)
    let (simulator, set) = try RemoteSimServer.simulator(udid: udid, logger: logger)
    defer { withExtendedLifetime(set) {} }
    let name = simulator.name
    let simulatorUDID = simulator.udid

    let serving = Task {
      try await RemoteSimServer.serve(simulator: simulator, port: port, logger: logger) { port in
        logger.log("Serving \(name) (\(simulatorUDID)) on port \(port)")
      }
    }
    let signals = [SIGINT, SIGTERM].map { number in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler { serving.cancel() }
      source.resume()
      return source
    }
    defer { signals.forEach { $0.cancel() } }
    do {
      try await serving.value
    } catch is CancellationError {
    }
  }
}
