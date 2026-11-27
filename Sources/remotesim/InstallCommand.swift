import ArgumentParser
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import RemoteSimProtocol
import os

struct Install: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "install",
    abstract: "Install an app on the simulator and bring it to the front.",
    discussion: "The app is sent to remotesimd as it is read, unpacked there as it arrives and installed on the simulator the server shows. An app that was running is started again. The same happens when an app is dropped on the terminal `remotesim show` runs in. How far the install has got is written to stderr: on a terminal as one line that changes, and anywhere else as a line when a stage begins and, while the app is sent, a line for every tenth of it. How it went is written to stdout, and the exit status is 0 only if the app was installed.")

  @OptionGroup var serverOptions: ServerOptions

  @Argument(
    help: "The .app bundle, built for the simulator, or an archive of one: a zip or a tar, the tar plain or compressed with gzip or zstd.",
    completion: .file())
  var app: String

  @Flag(help: "Only install the app: leave what is on the device's screen as it is.")
  var noLaunch = false

  @Flag(help: "Write how it went to stdout as one JSON object on one line: `installed`, and then `name`, `bundle_id`, `launched`, `sent_bytes` and the times `total_ms`, `send_ms`, `unpack_ms`, `install_ms` and `launch_ms`, or `error` with the reason.")
  var json = false

  func run() async throws {
    signal(SIGPIPE, SIG_IGN)
    let (target, _) = try serverOptions.target()
    let path = app
    let launch = !noLaunch
    let name = (path as NSString).lastPathComponent
    // On a terminal the progress is one line that changes; anywhere else, a line per stage.
    let terminal = isatty(STDERR_FILENO) == 1
    let shown = OSAllocatedUnfairLock(initialState: (last: "", lines: InstallProgressLines(name: name)))
    let show: @Sendable (InstallProgress) -> Void = { progress in
      let line: String? = shown.withLock { state in
        if terminal {
          let line = AppInstall.line(for: progress, name: name)
          defer { state.last = line }
          return line != state.last ? line : nil
        }
        let line = state.lines.line(for: progress, at: Double(DispatchTime.now().uptimeNanoseconds) / 1e9)
        state.last = line ?? state.last
        return line
      }
      if let line {
        FileHandle.standardError.write(Data((terminal ? "\r\u{1b}[2K\(line)" : "\(line)\n").utf8))
      }
    }
    let json = json
    do {
      let transport = try HTTP2ClientTransport.Posix(target: target, transportSecurity: .plaintext)
      let installed = try await withGRPCClient(transport: transport) { client in
        try await AppInstall.run(path: path, launch: launch, service: Remotesim_RemoteSim.Client(wrapping: client), progress: show)
      }
      if terminal {
        FileHandle.standardError.write(Data("\r\u{1b}[2K".utf8))
      }
      if json {
        print(InstallReport(installed, launched: launch).json)
      } else {
        print(AppInstall.summary(of: installed))
        print(AppInstall.breakdown(of: installed))
      }
    } catch {
      if terminal, !shown.withLock({ $0.last.isEmpty }) {
        FileHandle.standardError.write(Data("\r\u{1b}[2K".utf8))
      }
      log("cannot install \(name): \(error)")
      if json {
        print(InstallReport(failure: "\(error)").json)
      }
      throw ExitCode.failure
    }
  }
}
