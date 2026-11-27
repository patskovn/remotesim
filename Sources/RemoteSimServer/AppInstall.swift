import FBArtifactStaging
import FBControlCore
import FBSimulatorControl
import Foundation
import GRPCCore
import RemoteSimProtocol
import os

extension RemoteSimService {

  // MARK: Install

  /// Unpacks the archive the client sends while it arrives, installs the app in it and, if asked,
  /// brings it to the front. The unpacking and the install are idb's; this feeds them the call's
  /// chunks and reports their stages.
  public func install(
    request: RPCAsyncSequence<Remotesim_InstallRequest, any Error>, response: RPCWriter<Remotesim_InstallResponse>, context: ServerContext
  ) async throws {
    let requests = RequestReader(request)
    guard case let .start(start)? = try await requests.next()?.payload else {
      throw RPCError(code: .failedPrecondition, message: "The first message of an install must be `start`")
    }
    // The stages are reported from the thread that unpacks, and written to the client from here.
    let (events, report) = AsyncStream<Remotesim_InstallResponse>.makeStream()
    async let reported: Void = {
      for await event in events {
        try await response.write(event)
      }
    }()
    let installed: Remotesim_InstallResponse.Installed
    do {
      installed = try await install(InstallChunks { try await requests.next() }, launch: start.launch) { stage in
        report.yield(.with { $0.progress = .with { $0.stage = stage } })
      }
    } catch {
      report.finish()
      try? await reported
      if error is RPCError {
        throw error
      }
      logger.log("The install failed: \(error)")
      throw RPCError(code: .failedPrecondition, message: Self.description(of: error))
    }
    report.yield(.with { $0.installed = installed })
    report.finish()
    try await reported
  }

  private func install(
    _ chunks: InstallChunks, launch: Bool, stageBegan: @escaping @Sendable (Remotesim_InstallResponse.Stage) -> Void
  ) async throws -> Remotesim_InstallResponse.Installed {
    struct Timings {
      var received = 0
      var unpackMilliseconds: Int64 = 0
      var installMilliseconds: Int64 = 0
    }
    let timings = OSAllocatedUnfairLock(initialState: Timings())
    let source = ChunkSource()
    async let pumped: Void = source.pump(chunks) { chunk in
      timings.withLock { $0.received += chunk.count }
    }
    let application: InstalledApplication
    do {
      application = try await simulator.application.install(
        from: .stream(source), temporaryDirectory: TemporaryDirectory(logger: logger), logger: logger
      ) { event in
        guard case let .progress(progress) = event else {
          return
        }
        switch progress {
        case .extractStarted:
          stageBegan(.unpacking)
        case let .extractCompleted(timing, _):
          timings.withLock { $0.unpackMilliseconds = timing.elapsedMs }
        case .installStarted:
          stageBegan(.installing)
        case let .installCompleted(timing, _, _):
          timings.withLock { $0.installMilliseconds = timing.elapsedMs }
        case .downloadStarted, .downloadProgress, .downloadCompleted:
          break
        @unknown default:
          break
        }
      }
    } catch {
      source.abandon()
      // A client that stops sending cuts the archive short, so the unpacking fails too: the cause
      // is then the client's failure. A pump stopped because nothing reads any more is not one.
      do {
        try await pumped
      } catch let clientFailure where !(clientFailure is ChunkSource.ReaderClosed) {
        throw clientFailure
      } catch {}
      throw error
    }
    // The unpacking can end before the client does; what is sent after the archive's end is not waited for.
    source.abandon()
    do {
      try await pumped
    } catch is ChunkSource.ReaderClosed {}

    var launchMilliseconds: Int64 = 0
    if launch {
      stageBegan(.launching)
      let started = Date()
      // Installing ended the app if it was running, so this starts the new one; asking to end it
      // first would look for its process, which takes as long again as the launch.
      _ = try await simulator.application.launch(
        ApplicationLaunchConfiguration(
          bundleID: application.bundle.identifier, bundleName: application.bundle.name, arguments: [], environment: [:], waitForDebugger: false,
          launchMode: .foregroundIfRunning))
      launchMilliseconds = Int64(Date().timeIntervalSince(started) * 1000)
    }
    let measured = timings.withLock { $0 }
    logger.log(
      "Installed \(application.bundle.identifier) from \(measured.received) bytes: unpacked in \(measured.unpackMilliseconds) ms, installed in \(measured.installMilliseconds) ms"
        + (launch ? ", launched in \(launchMilliseconds) ms" : ""))
    return .with {
      $0.bundleID = application.bundle.identifier
      $0.name = application.bundle.name
      $0.unpackMs = UInt64(max(0, measured.unpackMilliseconds))
      $0.installMs = UInt64(max(0, measured.installMilliseconds))
      $0.launchMs = UInt64(max(0, launchMilliseconds))
      $0.archiveBytes = UInt64(measured.received)
    }
  }

  /// What went wrong, for the person who asked for the install.
  static func description(of error: any Error) -> String {
    if case .noInstallableBundle? = error as? InstallError {
      // idb's own words name the server's temporary directory, which says nothing to the client.
      return "What was sent holds no app the simulator can install"
    }
    if let described = (error as? any LocalizedError)?.errorDescription {
      return described
    }
    return String(describing: error)
  }
}

/// The archive's bytes, out of the messages that follow an install's `start`.
struct InstallChunks: AsyncSequence {
  typealias Element = Data

  /// The call's next message, or nil once the client has ended its side.
  let nextMessage: @Sendable () async throws -> Remotesim_InstallRequest?

  struct AsyncIterator: AsyncIteratorProtocol {
    let nextMessage: @Sendable () async throws -> Remotesim_InstallRequest?

    func next() async throws -> Data? {
      while let message = try await nextMessage() {
        switch message.payload {
        case let .chunk(chunk):
          return chunk
        case .start:
          throw RPCError(code: .failedPrecondition, message: "An install has one `start`, before its first chunk")
        case nil:
          continue
        }
      }
      return nil
    }
  }

  func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(nextMessage: nextMessage)
  }
}
