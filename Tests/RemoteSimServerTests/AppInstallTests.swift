import FBArtifactStaging
import Foundation
import GRPCCore
import RemoteSimProtocol
import Testing
import os

@testable import RemoteSimServer

/// What an install's messages are read as, and what its failures are told as.
@Suite
struct AppInstallTests {

  private func chunks(_ messages: [Remotesim_InstallRequest]) -> InstallChunks {
    let left = OSAllocatedUnfairLock(initialState: messages[...])
    return InstallChunks { left.withLock { $0.popFirst() } }
  }

  @Test
  func theArchiveIsTheChunksInTheOrderTheyCame() async throws {
    var archive = Data()
    for try await chunk in chunks([.with { $0.chunk = Data("one".utf8) }, .with { $0.chunk = Data("two".utf8) }]) {
      archive.append(chunk)
    }
    #expect(archive == Data("onetwo".utf8))
  }

  @Test
  func aMessageWithNothingInItIsPassedOver() async throws {
    var archive = Data()
    for try await chunk in chunks([.with { $0.chunk = Data("one".utf8) }, Remotesim_InstallRequest(), .with { $0.chunk = Data("two".utf8) }]) {
      archive.append(chunk)
    }
    #expect(archive == Data("onetwo".utf8))
  }

  @Test
  func aSecondStartFailsTheInstall() async {
    await #expect(throws: RPCError.self) {
      for try await _ in chunks([.with { $0.chunk = Data("one".utf8) }, .with { $0.start = .init() }]) {}
    }
  }

  @Test
  func anArchiveWithoutAnAppIsToldWithoutTheServersPaths() {
    struct NoBundle: Error {}
    let error = InstallError.noInstallableBundle(inDirectory: "/var/folders/xy/T/IDB/1234", underlying: NoBundle())
    #expect(RemoteSimService.description(of: error) == "What was sent holds no app the simulator can install")
  }

  @Test
  func aFailureThatDescribesItselfIsToldInItsOwnWords() {
    struct Described: LocalizedError {
      var errorDescription: String? { "The simulator has no room left" }
    }
    #expect(RemoteSimService.description(of: Described()) == "The simulator has no room left")
  }
}
