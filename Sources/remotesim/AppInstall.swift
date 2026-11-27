import Foundation
import GRPCCore
import RemoteSimProtocol
import os

/// How far an install has got.
enum InstallProgress: Equatable, Sendable {
  case sending(sent: Int64, expected: Int64)
  /// Everything is sent, and the server has yet to say it has the whole bundle.
  case unpacking
  case installing
  case launching
}

/// An install that worked, and what it took.
struct InstalledApp: Equatable, Sendable {
  var name: String
  var bundleID: String
  var sentBytes: Int64
  /// From the first byte read here to the server's last word.
  var seconds: Double
  /// Until the last byte was handed to the connection.
  var sendSeconds: Double
  var unpackMilliseconds: UInt64
  var installMilliseconds: UInt64
  var launchMilliseconds: UInt64
}

struct InstallFailure: Error, CustomStringConvertible {
  var description: String
}

enum AppInstall {
  /// Sends the app at `path` to the server as it is read and waits for it to be installed there.
  /// `progress` is called for every chunk sent and every stage the server begins.
  static func run<Transport: ClientTransport>(
    path: String, launch: Bool, service: Remotesim_RemoteSim.Client<Transport>, progress: @escaping @Sendable (InstallProgress) -> Void
  ) async throws -> InstalledApp {
    let archive = try AppArchive(path: path)
    defer { archive.close() }
    let started = DispatchTime.now().uptimeNanoseconds
    let sent = OSAllocatedUnfairLock(initialState: (bytes: Int64(0), seconds: 0.0))
    do {
      return try await service.install(
        requestProducer: { writer in
          try await writer.write(.with { $0.start = .with { $0.launch = launch } })
          var bytes: Int64 = 0
          while let chunk = try await archive.next() {
            try await writer.write(.with { $0.chunk = chunk })
            bytes += Int64(chunk.count)
            progress(.sending(sent: bytes, expected: archive.expectedBytes))
          }
          let total = (bytes: bytes, seconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9)
          sent.withLock { $0 = total }
          progress(.unpacking)
        },
        onResponse: { response in
          var installed: Remotesim_InstallResponse.Installed?
          for try await message in response.messages {
            switch message.event {
            case let .progress(stage):
              switch stage.stage {
              case .installing: progress(.installing)
              case .launching: progress(.launching)
              case .unpacking, .UNRECOGNIZED: break
              }
            case let .installed(done):
              installed = done
            case nil:
              break
            }
          }
          guard let installed else {
            throw InstallFailure(description: "The server ended the install without saying how it went")
          }
          let (bytes, sendSeconds) = sent.withLock { $0 }
          return InstalledApp(
            name: installed.name, bundleID: installed.bundleID, sentBytes: bytes,
            seconds: Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9, sendSeconds: sendSeconds,
            unpackMilliseconds: installed.unpackMs, installMilliseconds: installed.installMs, launchMilliseconds: installed.launchMs)
        })
    } catch let error as RPCError {
      throw InstallFailure(description: failureText(error))
    }
  }

  /// Why the server, or the way to it, failed an install.
  static func failureText(_ error: RPCError) -> String {
    switch error.code {
    case .unimplemented:
      return "This server cannot install apps: it is older than this client"
    case .unavailable:
      return "The server cannot be reached\(error.message.isEmpty ? "" : ": \(error.message)")"
    default:
      return error.message.isEmpty ? "The install failed (\(error.code))" : error.message
    }
  }

  /// A line for how far the install of `name` has got.
  static func line(for progress: InstallProgress, name: String) -> String {
    switch progress {
    case let .sending(sent, expected):
      guard expected > 0 else {
        return "Installing \(name): sent \(megabytes(sent))"
      }
      return "Installing \(name): sending, \(min(100, sent * 100 / expected))% of \(megabytes(max(sent, expected)))"
    case .unpacking:
      return "Installing \(name): unpacking on the server"
    case .installing:
      return "Installing \(name): installing on the simulator"
    case .launching:
      return "Installing \(name): launching"
    }
  }

  /// A line for an install that worked.
  static func summary(of app: InstalledApp) -> String {
    "Installed \(app.name) (\(app.bundleID)) in \(seconds(app.seconds))"
  }

  /// Where the time of an install went.
  static func breakdown(of app: InstalledApp) -> String {
    var parts = [
      "\(megabytes(app.sentBytes)) sent in \(seconds(app.sendSeconds))",
      "unpacked \(seconds(Double(app.unpackMilliseconds) / 1000)) after the first byte arrived",
      "installed in \(seconds(Double(app.installMilliseconds) / 1000))",
    ]
    if app.launchMilliseconds > 0 {
      parts.append("launched in \(seconds(Double(app.launchMilliseconds) / 1000))")
    }
    return parts.joined(separator: ", ")
  }

  /// A size as it is said: in kB under a megabyte, where a tenth of a megabyte says too little.
  static func megabytes(_ bytes: Int64) -> String {
    if bytes < 1_000_000 {
      return String(format: "%.0f kB", Double(bytes) / 1000)
    }
    let megabytes = Double(bytes) / 1_000_000
    return megabytes < 10 ? String(format: "%.1f MB", megabytes) : String(format: "%.0f MB", megabytes)
  }

  static func seconds(_ seconds: Double) -> String {
    seconds < 10 ? String(format: "%.2f s", seconds) : String(format: "%.1f s", seconds)
  }
}

/// The lines an install writes where there is no terminal to change one line on, as a script or
/// an agent reads them: one when a stage begins, and while the app is sent one for every tenth of
/// it, or every couple of seconds on a link slow enough for that to come first.
struct InstallProgressLines {
  /// The longest the sending goes without a line.
  static let quietSeconds = 2.0

  let name: String
  private var last: String?
  private var lastTenth = -1
  private var lastSendingAt: Double?

  init(name: String) {
    self.name = name
  }

  /// The line to write for `progress` at `now`, in seconds on any clock; nil when it says nothing new.
  mutating func line(for progress: InstallProgress, at now: Double) -> String? {
    let line = AppInstall.line(for: progress, name: name)
    guard line != last else {
      return nil
    }
    if case let .sending(sent, expected) = progress {
      let tenth = expected > 0 ? Int(min(100, sent * 100 / expected)) / 10 : lastTenth
      let quiet = lastSendingAt.map { now - $0 >= Self.quietSeconds } ?? true
      guard tenth > lastTenth || quiet else {
        return nil
      }
      lastTenth = max(lastTenth, tenth)
      lastSendingAt = now
    }
    last = line
    return line
  }
}

/// How an install went, as `remotesim install --json` prints it: one object on one line.
struct InstallReport: Encodable, Equatable {
  var installed: Bool
  /// Why not, when it was not.
  var error: String?
  var name: String?
  var bundleID: String?
  var launched: Bool?
  var sentBytes: Int64?
  /// From the first byte read here to the server's last word.
  var totalMilliseconds: Int?
  var sendMilliseconds: Int?
  /// On the server, from the first byte arriving to the last file written.
  var unpackMilliseconds: Int?
  var installMilliseconds: Int?
  var launchMilliseconds: Int?

  enum CodingKeys: String, CodingKey {
    case installed, error, name, launched
    case bundleID = "bundle_id"
    case sentBytes = "sent_bytes"
    case totalMilliseconds = "total_ms"
    case sendMilliseconds = "send_ms"
    case unpackMilliseconds = "unpack_ms"
    case installMilliseconds = "install_ms"
    case launchMilliseconds = "launch_ms"
  }

  init(_ app: InstalledApp, launched: Bool) {
    installed = true
    name = app.name
    bundleID = app.bundleID
    self.launched = launched
    sentBytes = app.sentBytes
    totalMilliseconds = Int((app.seconds * 1000).rounded())
    sendMilliseconds = Int((app.sendSeconds * 1000).rounded())
    unpackMilliseconds = Int(app.unpackMilliseconds)
    installMilliseconds = Int(app.installMilliseconds)
    launchMilliseconds = launched ? Int(app.launchMilliseconds) : nil
  }

  init(failure: String) {
    installed = false
    error = failure
  }

  var json: String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{\"installed\":\(installed)}"
  }
}
