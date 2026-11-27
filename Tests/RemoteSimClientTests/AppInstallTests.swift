import Foundation
import GRPCCore
import Testing

@testable import remotesim

/// An app as the bytes an install sends, and what is said of an install.
@Suite
struct AppArchiveTests {

  /// A folder of the test's own, removed when the test is over.
  private final class Scratch {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("remotesim-tests-\(UUID().uuidString)")

    init() throws {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
      try? FileManager.default.removeItem(at: url)
    }

    /// A bundle with a file of `bytes` bytes, an executable and a link in it.
    func makeApp(named name: String = "My App.app", bytes: Int = 3_000_000) throws -> URL {
      let app = url.appendingPathComponent(name)
      try FileManager.default.createDirectory(at: app.appendingPathComponent("Assets"), withIntermediateDirectories: true)
      try Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: app.appendingPathComponent("Assets/data.bin"))
      let executable = app.appendingPathComponent("My App")
      try Data("#!/bin/sh\n".utf8).write(to: executable)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
      try FileManager.default.createSymbolicLink(atPath: app.appendingPathComponent("link").path, withDestinationPath: "Assets/data.bin")
      return app
    }
  }

  private func read(_ archive: AppArchive) async throws -> [Data] {
    var chunks: [Data] = []
    while let chunk = try await archive.next() {
      chunks.append(chunk)
    }
    return chunks
  }

  @Test
  func aBundleIsSentAsATarThatUnpacksToTheSameBundle() async throws {
    let scratch = try Scratch()
    let app = try scratch.makeApp()
    let archive = try AppArchive(path: app.path)
    #expect(archive.name == "My App.app")
    let chunks = try await read(archive)
    let tar = scratch.url.appendingPathComponent("sent.tar")
    try chunks.reduce(into: Data()) { $0.append($1) }.write(to: tar)

    let unpacked = scratch.url.appendingPathComponent("unpacked")
    try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: true)
    let untar = Process()
    untar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    untar.arguments = ["-xf", tar.path, "-C", unpacked.path]
    try untar.run()
    untar.waitUntilExit()
    #expect(untar.terminationStatus == 0)

    let copy = unpacked.appendingPathComponent("My App.app")
    #expect(try Data(contentsOf: copy.appendingPathComponent("Assets/data.bin")) == Data(contentsOf: app.appendingPathComponent("Assets/data.bin")))
    #expect(FileManager.default.isExecutableFile(atPath: copy.appendingPathComponent("My App").path))
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: copy.appendingPathComponent("link").path) == "Assets/data.bin")
    // Nothing beside the bundle, and none of the files tar adds for extended attributes.
    #expect(try FileManager.default.contentsOfDirectory(atPath: unpacked.path) == ["My App.app"])
    #expect(try FileManager.default.subpathsOfDirectory(atPath: copy.path).allSatisfy { !($0 as NSString).lastPathComponent.hasPrefix("._") })
  }

  @Test
  func theChunksAreWholeButForTheLast() async throws {
    let scratch = try Scratch()
    let chunks = try await read(AppArchive(path: scratch.makeApp().path))
    #expect(chunks.count >= 3)
    #expect(chunks.dropLast().allSatisfy { $0.count == AppArchive.chunkSize })
    #expect(chunks.last.map { $0.count <= AppArchive.chunkSize && !$0.isEmpty } == true)
  }

  @Test
  func theSizeToExpectIsTheSizeOfTheTar() async throws {
    let scratch = try Scratch()
    let archive = try AppArchive(path: scratch.makeApp().path)
    let sent = try await read(archive).reduce(0) { $0 + $1.count }
    #expect(archive.expectedBytes == Int64(sent))
  }

  @Test
  func anArchiveFileIsSentAsItIs() async throws {
    let scratch = try Scratch()
    let file = scratch.url.appendingPathComponent("App.zip")
    let contents = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    try contents.write(to: file)
    let archive = try AppArchive(path: file.path)
    #expect(archive.name == "App.zip")
    #expect(archive.expectedBytes == Int64(contents.count))
    #expect(try await read(archive).reduce(into: Data()) { $0.append($1) } == contents)
  }

  @Test
  func aLinkToABundleIsTheBundle() async throws {
    let scratch = try Scratch()
    let app = try scratch.makeApp(named: "Real.app", bytes: 10)
    let link = scratch.url.appendingPathComponent("Link.app")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
    #expect(try AppArchive(path: link.path).name == "Real.app")
  }

  @Test
  func whatIsNotThereOrIsNoBundleIsRefused() throws {
    let scratch = try Scratch()
    #expect(throws: AppArchive.Failure.self) { try AppArchive(path: scratch.url.appendingPathComponent("Missing.app").path) }
    // The scratch folder itself: a folder, and no bundle.
    #expect(throws: AppArchive.Failure.self) { try AppArchive(path: scratch.url.path) }
  }

  @Test
  func aBundleThatGoesAwayWhileItIsReadFailsTheRead() async throws {
    let scratch = try Scratch()
    let app = try scratch.makeApp(bytes: 10)
    // Unreadable: tar says so and exits unsuccessfully after what it could read.
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: app.appendingPathComponent("Assets").path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.appendingPathComponent("Assets").path) }
    let archive = try AppArchive(path: app.path)
    await #expect(throws: AppArchive.Failure.self) { _ = try await read(archive) }
  }
}

@Suite
struct AppInstallLinesTests {

  @Test
  func sendingSaysHowMuchOfTheAppHasGone() {
    #expect(AppInstall.line(for: .sending(sent: 120_000_000, expected: 268_000_000), name: "My.app") == "Installing My.app: sending, 44% of 268 MB")
    #expect(AppInstall.line(for: .sending(sent: 70_000, expected: 71_680), name: "My.app") == "Installing My.app: sending, 97% of 72 kB")
  }

  @Test
  func moreSentThanExpectedIsStillAHundredPercent() {
    #expect(AppInstall.line(for: .sending(sent: 300_000_000, expected: 268_000_000), name: "My.app") == "Installing My.app: sending, 100% of 300 MB")
  }

  @Test
  func sendingWithNothingToExpectSaysWhatWasSent() {
    #expect(AppInstall.line(for: .sending(sent: 5_000_000, expected: 0), name: "My.app") == "Installing My.app: sent 5.0 MB")
  }

  @Test
  func sizesAreSaidInTheUnitThatSaysEnough() {
    #expect(AppInstall.megabytes(9_892) == "10 kB")
    #expect(AppInstall.megabytes(999_999) == "1000 kB")
    #expect(AppInstall.megabytes(1_000_000) == "1.0 MB")
    #expect(AppInstall.megabytes(9_940_000) == "9.9 MB")
    #expect(AppInstall.megabytes(419_512_320) == "420 MB")
  }

  @Test
  func eachStageHasItsLine() {
    #expect(AppInstall.line(for: .unpacking, name: "My.app") == "Installing My.app: unpacking on the server")
    #expect(AppInstall.line(for: .installing, name: "My.app") == "Installing My.app: installing on the simulator")
    #expect(AppInstall.line(for: .launching, name: "My.app") == "Installing My.app: launching")
  }

  private let installed = InstalledApp(
    name: "My", bundleID: "dev.example.my", sentBytes: 420_000_000, seconds: 2.04, sendSeconds: 1.44, unpackMilliseconds: 1440, installMilliseconds: 250,
    launchMilliseconds: 30)

  @Test
  func anInstallThatWorkedSaysWhatWasInstalledAndHowLongItTook() {
    #expect(AppInstall.summary(of: installed) == "Installed My (dev.example.my) in 2.04 s")
  }

  @Test
  func theBreakdownSaysWhereTheTimeWent() {
    #expect(AppInstall.breakdown(of: installed) == "420 MB sent in 1.44 s, unpacked 1.44 s after the first byte arrived, installed in 0.25 s, launched in 0.03 s")
    var notLaunched = installed
    notLaunched.launchMilliseconds = 0
    #expect(AppInstall.breakdown(of: notLaunched) == "420 MB sent in 1.44 s, unpacked 1.44 s after the first byte arrived, installed in 0.25 s")
  }

  @Test
  func aServerThatDoesNotKnowTheCallIsSaidToBeOlder() {
    #expect(AppInstall.failureText(RPCError(code: .unimplemented, message: "")) == "This server cannot install apps: it is older than this client")
  }

  @Test
  func theServersReasonIsPassedOn() {
    #expect(AppInstall.failureText(RPCError(code: .failedPrecondition, message: "No room")) == "No room")
  }

  @Test
  func aNoticeIsCutToTheRowAndFillsIt() {
    #expect(KittyTerminalOutput.noticeRow("abc", columns: 8) == "abc    ")
    #expect(KittyTerminalOutput.noticeRow("abcdefghij", columns: 8) == "abcdef…")
    #expect(KittyTerminalOutput.noticeRow("", columns: 8) == "       ")
    #expect(KittyTerminalOutput.noticeRow("abc", columns: 1) == "")
  }
}

/// What an install writes for a script or an agent to read.
@Suite
struct InstallProgressLinesTests {

  private func megabytes(_ count: Int64) -> Int64 { count * 1_000_000 }

  @Test
  func sendingIsALineForEveryTenthOfTheApp() {
    var lines = InstallProgressLines(name: "My.app")
    var written: [String] = []
    // A megabyte at a time of a 200 MB app, all within a second.
    for sent in 1...200 {
      if let line = lines.line(for: .sending(sent: megabytes(Int64(sent)), expected: megabytes(200)), at: Double(sent) / 200) {
        written.append(line)
      }
    }
    #expect(written.count == 11)
    #expect(written.first == "Installing My.app: sending, 0% of 200 MB")
    #expect(written[1] == "Installing My.app: sending, 10% of 200 MB")
    #expect(written.last == "Installing My.app: sending, 100% of 200 MB")
  }

  @Test
  func aSlowLinkGetsALineEveryCoupleOfSeconds() {
    var lines = InstallProgressLines(name: "My.app")
    var written: [String] = []
    // One percent a second: a tenth takes ten seconds, which is too long to say nothing.
    for second in 1...10 {
      if let line = lines.line(for: .sending(sent: megabytes(Int64(second) * 2), expected: megabytes(200)), at: Double(second)) {
        written.append(line)
      }
    }
    #expect(
      written == [
        "Installing My.app: sending, 1% of 200 MB", "Installing My.app: sending, 3% of 200 MB", "Installing My.app: sending, 5% of 200 MB",
        "Installing My.app: sending, 7% of 200 MB", "Installing My.app: sending, 9% of 200 MB", "Installing My.app: sending, 10% of 200 MB",
      ])
  }

  @Test
  func anAppThatGoesInOneChunkIsOneLine() {
    var lines = InstallProgressLines(name: "My.app")
    #expect(lines.line(for: .sending(sent: 71_680, expected: 71_680), at: 0) == "Installing My.app: sending, 100% of 72 kB")
  }

  @Test
  func eachStageIsOneLineHoweverOftenItIsReported() {
    var lines = InstallProgressLines(name: "My.app")
    #expect(lines.line(for: .unpacking, at: 0) == "Installing My.app: unpacking on the server")
    #expect(lines.line(for: .unpacking, at: 5) == nil)
    #expect(lines.line(for: .installing, at: 5) == "Installing My.app: installing on the simulator")
    #expect(lines.line(for: .launching, at: 5) == "Installing My.app: launching")
  }

  @Test
  func sendingWithNothingToExpectIsALineEveryCoupleOfSeconds() {
    var lines = InstallProgressLines(name: "My.app")
    #expect(lines.line(for: .sending(sent: megabytes(5), expected: 0), at: 0) == "Installing My.app: sent 5.0 MB")
    #expect(lines.line(for: .sending(sent: megabytes(6), expected: 0), at: 1) == nil)
    #expect(lines.line(for: .sending(sent: megabytes(9), expected: 0), at: 2) == "Installing My.app: sent 9.0 MB")
  }
}

@Suite
struct InstallReportTests {

  private let installed = InstalledApp(
    name: "My", bundleID: "dev.example.my", sentBytes: 419_512_320, seconds: 1.7304, sendSeconds: 1.4296, unpackMilliseconds: 1440, installMilliseconds: 250,
    launchMilliseconds: 24)

  @Test
  func anInstallThatWorkedIsOneLineOfJSON() {
    #expect(
      InstallReport(installed, launched: true).json
        == #"{"bundle_id":"dev.example.my","install_ms":250,"installed":true,"launch_ms":24,"launched":true,"name":"My","send_ms":1430,"sent_bytes":419512320,"total_ms":1730,"unpack_ms":1440}"#
    )
  }

  @Test
  func anAppThatWasNotLaunchedHasNoLaunchTime() {
    let json = InstallReport(installed, launched: false).json
    #expect(json.contains(#""launched":false"#))
    #expect(!json.contains("launch_ms"))
  }

  @Test
  func aFailureIsItsReason() {
    #expect(InstallReport(failure: "There is nothing at /nope/My.app").json == #"{"error":"There is nothing at /nope/My.app","installed":false}"#)
  }

  @Test
  func aReasonWithQuotesAndLineEndsIsStillOneLine() {
    let json = InstallReport(failure: "tar said \"no\"\nand stopped").json
    #expect(!json.contains("\n"))
    #expect(json == #"{"error":"tar said \"no\"\nand stopped","installed":false}"#)
  }
}
