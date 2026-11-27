import ArgumentParser
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import RemoteSimProtocol
import os

/// Shows a simulator's screen in this terminal and drives it from here: the video is streamed
/// from `remotesimd` over QUIC, decoded, and drawn with the kitty graphics protocol, the
/// terminal's mouse and keyboard are sent back as input, and the simulator's sound is played.
///
/// The stream is asked for over the server's gRPC port; the server answers with a QUIC endpoint,
/// the fingerprint of the certificate it will present and a token. The frames and the sound then
/// arrive over QUIC, and the gRPC call stays open to stop the stream.
@main
struct RemoteSim: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "remotesim",
    abstract: "Show a simulator that runs on another Mac in this terminal, drive it from here and install apps on it.",
    discussion: "Without a subcommand this is `remotesim show`, whose options `remotesim show --help` lists.",
    subcommands: [Show.self, Install.self],
    defaultSubcommand: Show.self)
}

/// Where the server is, for every subcommand.
struct ServerOptions: ParsableArguments {
  @Option(help: "Where remotesimd listens: host:port, or unix:<socket path>.")
  var server = "localhost:10900"

  /// The server as gRPC connects to it, and its host when it has one.
  func target() throws -> (any ResolvableTarget, String?) {
    if server.hasPrefix("unix:") {
      return (.unixDomainSocket(path: String(server.dropFirst("unix:".count))), nil)
    }
    guard let colon = server.lastIndex(of: ":"), let port = Int(server[server.index(after: colon)...]) else {
      throw ValidationError("--server must be host:port or unix:<path>, not \(server)")
    }
    var host = String(server[..<colon])
    if host.hasPrefix("["), host.hasSuffix("]") {
      host = String(host.dropFirst().dropLast())
    }
    return (.dns(host: host, port: port), host)
  }
}

struct Show: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "show",
    abstract: "Show a simulator's screen in this terminal and drive it from here.",
    discussion: "The screen is streamed from remotesimd over QUIC and drawn with the kitty graphics protocol through shared memory, so the terminal must be on this machine and support it, as kitty, Ghostty and Rex do. The mouse on the picture is a finger on the screen, the wheel or trackpad scrolls, a right click is the Home button, the buttons drawn beside the picture are pressed by clicking them, and what is typed is typed on the device's hardware keyboard. An app dropped on the terminal, as an .app bundle built for the simulator or an archive of one, is installed on the device and brought to the front. What the simulator plays is heard on this Mac, and not on the server's while it is.")

  enum Codec: String, ExpressibleByArgument {
    case hevc, h264
  }

  /// Why the stream stops when the person watching ends it.
  private static let interrupted = "interrupted"

  enum Chroma: String, ExpressibleByArgument {
    case subsampled = "420"
    case full = "444"
  }

  @OptionGroup var serverOptions: ServerOptions

  @Option(help: "The host to reach the QUIC endpoint on. Defaults to the server's host.")
  var quicHost: String?

  @Option(help: "The UDP port for the server to listen on. 0 lets it pick.")
  var quicPort: UInt32 = 0

  @Option(help: "Connect QUIC to this host:port instead of the endpoint the server offers, e.g. a network emulator in front of it.")
  var quicConnect: String?

  @Option(help: "Ask the server to send QUIC datagrams of at most this many bytes (QUIC max_udp_payload_size). 0 keeps Network.framework's default.")
  var quicMaxUDPPayload: Int = 0

  @Option(help: "How long a gap in the frame sequence may stay open before asking for a keyframe, in milliseconds.")
  var gapTimeoutMs: Int = 100

  @Flag(help: "Only show the screen: nothing done in the terminal is sent to the device, and no buttons are drawn.")
  var noControl = false

  @Option(help: "Append a line per thing done in the terminal, as it was read: the uptime in milliseconds, then the mouse report, key or text.")
  var inputLog: String?

  @Option(help: "Append a line per frame drawn: milliseconds to decode, to convert, to write to the terminal and from arrival to written, then 0, the size drawn and the uptime in nanoseconds.")
  var kittyLog: String?

  @Flag(help: "Do not play the device's sound. By default what the simulator plays is heard on this Mac instead of on the server's.")
  var noAudio = false

  @Option(help: "How long a sound waits before it plays, in milliseconds, for the rest of it to arrive in. Less is closer to the picture; too little and sound breaks up.")
  var audioBufferMs: Int = 40

  @Option(help: "Append a line per audio packet: uptime in nanoseconds, bytes, 1 when it starts a run, when it played on the server's Mac (its uptime in nanoseconds), its peak level, and the milliseconds of sound waiting once it was added.")
  var audioLog: String?

  @Option(help: "hevc or h264.")
  var codec: Codec = .hevc

  @Option(help: "HEVC colour detail. 420 is 4:2:0 at 8 bits, which every decoder plays. 444 is 4:4:4 at 10 bits (HEVC Main 4:4:4 10): coloured text and thin coloured lines stay sharp, for about the same bitrate, and needs a Mac that decodes the profile, as Apple silicon does.")
  var chroma: Chroma = .full

  @Option(help: "A fixed frame rate. Without it, frames are sent when the screen changes.")
  var fps: UInt64?

  @Option(help: "Scale the screen by this factor (0-1) before encoding.")
  var scale: Double?

  @Option(help: "Average bitrate in bits per second.")
  var bitrate: Double?

  @Option(help: "Seconds between periodic keyframes. There are none by default: the server sends a keyframe when this client asks for one, which it does when it connects and when it has lost a frame.")
  var keyFrameInterval: Double?

  @Option(help: "Stop after this many seconds.")
  var duration: Double?

  @Option(help: "Seconds between statistics lines on stderr. 0 turns them off.")
  var statsInterval: Double = 2

  @Option(help: "Append a line per frame handed to the decoder: uptime in nanoseconds, bytes, and 1 for a keyframe.")
  var frameLog: String?

  mutating func run() async throws {
    signal(SIGPIPE, SIG_IGN)
    let (target, defaultQUICHost) = try serverOptions.target()
    guard let quicHost = quicHost ?? defaultQUICHost else {
      throw ValidationError("--quic-host is required with a unix socket server")
    }
    guard isatty(STDOUT_FILENO) == 1 else {
      throw ValidationError("remotesim draws in the terminal, so stdout must be one")
    }
    let kittyOutput = try KittyTerminalOutput(isHEVC: codec == .hevc, showsButtons: !noControl && isatty(STDIN_FILENO) == 1, frameLogPath: kittyLog)
    kittyOutput.start()
    defer {
      kittyOutput.finish()
      // What was logged while the picture was up, now that there is room for it.
      TerminalLog.shared.release()
    }
    // The mouse and keyboard in the terminal drive the device, unless this is only for watching
    // or there is no terminal to read them from.
    var controller: DeviceController?
    var terminalInput: TerminalInput?
    // Apps dropped on the terminal, to install one after another.
    let (droppedApps, dropped) = AsyncStream<String>.makeStream()
    if !noControl {
      let deviceController = DeviceController(
        geometry: { kittyOutput.pictureGeometry }, buttonChanged: { kittyOutput.setPressed($0, $1) })
      let inputLog = try inputLog.map(InputLog.init(path:))
      let input = TerminalInput(
        write: { kittyOutput.writeControl($0) },
        handler: { events in
          inputLog?.record(events)
          let (apps, rest) = DroppedApps.split(events)
          apps.forEach { dropped.yield($0) }
          deviceController.handle(rest)
        })
      if input.start() {
        controller = deviceController
        terminalInput = input
      }
    }
    defer { terminalInput?.stop() }
    let frameLog = try frameLog.map(FrameLog.init(path:))
    let quicConnectOverride = try quicConnect.map(parseHostPort)
    let maxUDPPayload = quicMaxUDPPayload
    let gapTimeout = gapTimeoutMs
    let codec = codec
    let fullChroma = codec == .hevc && chroma == .full
    let wantsAudio = !noAudio
    let start = Remotesim_StreamRequest.with {
      $0.start = .with {
        $0.quicPort = quicPort
        $0.codec = codec == .hevc ? .hevc : .h264
        $0.fps = fps ?? 0
        $0.scaleFactor = scale ?? 0
        $0.averageBitrate = bitrate ?? 0
        $0.keyFrameInterval = keyFrameInterval ?? 0
        $0.chroma = fullChroma ? .chroma444 : .chroma420
        $0.audio = wantsAudio
      }
    }

    let audioBufferMs = audioBufferMs
    let audioLog = audioLog

    let (controlMessages, control) = AsyncStream<Remotesim_StreamRequest>.makeStream()
    control.yield(start)
    let stopping = OSAllocatedUnfairLock(initialState: false)
    let stop: @Sendable (String) -> Void = { reason in
      guard !stopping.withLock({ defer { $0 = true }; return $0 }) else {
        return
      }
      // A stop that was asked for needs no telling on the terminal it was asked in.
      if reason != Self.interrupted || !TerminalLog.shared.isHolding {
        log("stopping: \(reason)")
      }
      control.yield(.with { $0.stop = .init() })
      control.finish()
      // The server normally ends the call at once; after a network drop it never answers.
      DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
        TerminalLog.shared.release()
        log("the server did not end the stream within 5 s; exiting")
        Darwin.exit(1)
      }
    }
    let signals = installSignalHandlers {
      // A second Ctrl-C exits without waiting for the server.
      if stopping.withLock({ $0 }) {
        Darwin.exit(130)
      }
      stop(Self.interrupted)
    }
    defer { signals.forEach { $0.cancel() } }
    if let duration {
      Task {
        try? await Task.sleep(for: .seconds(duration))
        stop("--duration elapsed")
      }
    }

    // The picture fills the terminal that stderr usually also writes to.
    let statsInterval = isatty(STDERR_FILENO) == 1 ? 0 : statsInterval
    // No gRPC keepalive: a server that limits pings closes a connection that pings while no data
    // flows (a still screen). A dead network is noticed by the QUIC idle timeout instead, which
    // ends the receiver and so stops the call.
    let transport = try HTTP2ClientTransport.Posix(target: target, transportSecurity: .plaintext)
    try await withGRPCClient(transport: transport) { client in
      let service = Remotesim_RemoteSim.Client(wrapping: client)
      try await withThrowingTaskGroup(of: Void.self) { group in
        if let controller {
          // Each burst of input is an `Input` call of its own, made in turn on the connection the stream was asked for on.
          group.addTask {
            await controller.run { events in
              _ = try await service.input(requestProducer: { writer in
                for await event in events {
                  try await writer.write(event)
                }
              })
            }
          }
          // Touches are given in points of the device's screen, which only the server knows the size of,
          // and the buttons are drawn where they are on this device's body. A device with no body
          // described leaves them where they are by default.
          group.addTask {
            do {
              let device = try await service.describe(Remotesim_DescribeRequest())
              guard device.screenWidthPoints > 0, device.screenHeightPoints > 0 else {
                log("the server did not say how large the device's screen is, so input is not sent to it")
                return
              }
              controller.setScreen(widthPoints: device.screenWidthPoints, heightPoints: device.screenHeightPoints)
              kittyOutput.setBodyButtons(DeviceBodyButtons(device: device))
            } catch {
              log("cannot ask the server about the device, so input is not sent to it: \(error)")
            }
          }
        }
        group.addTask {
          var clearing: Task<Void, Never>?
          for await path in droppedApps {
            clearing?.cancel()
            await Self.install(path, on: service, showingProgressOn: kittyOutput)
            // How it went is left to be read, then the row is the notice's again. A drop that
            // follows takes the row over at once.
            clearing = Task {
              try? await Task.sleep(for: .seconds(6))
              if !Task.isCancelled {
                kittyOutput.setStatus(nil)
              }
            }
          }
        }
        // Ends the controller's task and the installs', which the group waits for.
        defer {
          controller?.finish()
          dropped.finish()
        }
        try await service.stream(
          request: StreamingClientRequest { writer in
            for await message in controlMessages {
              try await writer.write(message)
            }
          }
        ) { response in
          var receiver: SessionReceiver?
          var audio: AudioPlayer?
          defer {
            receiver?.stop()
            audio?.stop()
          }
          for try await message in response.messages {
            guard case let .session(session) = message.output, receiver == nil else {
              continue
            }
            guard var port = UInt16(exactly: session.port) else {
              throw ValidationError("The server offered an invalid QUIC port \(session.port)")
            }
            var quicHost = quicHost
            if let override = quicConnectOverride {
              (quicHost, port) = override
              log("connecting QUIC through \(quicHost):\(port) instead of the offered port \(session.port)")
            }
            log("QUIC session on \(quicHost):\(port), certificate sha256 \(session.certificateSha256.map { String(format: "%02x", $0) }.joined())")
            if wantsAudio {
              audio = Self.audioPlayer(for: session, bufferMilliseconds: audioBufferMs, packetLogPath: audioLog) { kittyOutput.setNotice($0) }
            }
            let newReceiver = SessionReceiver(
              host: quicHost, port: port, alpn: session.alpn, certificateSHA256: session.certificateSha256, token: session.token,
              output: kittyOutput, audio: audio, frameLog: frameLog, statsInterval: statsInterval, maxUDPPayloadSize: maxUDPPayload,
              gapTimeoutMilliseconds: gapTimeout, onEnd: stop)
            newReceiver.start()
            receiver = newReceiver
          }
        }
      }
    }
  }

  /// The player for the session's sound, or nil with the reason shown when there will be none.
  private static func audioPlayer(
    for session: Remotesim_StreamResponse.Session, bufferMilliseconds: Int, packetLogPath: String?, notice: (String) -> Void
  ) -> AudioPlayer? {
    guard session.hasAudio else {
      log("no sound: the server does not send audio")
      notice("No sound: this server does not send audio")
      return nil
    }
    guard session.audio.unavailableReason.isEmpty else {
      log("no sound: \(session.audio.unavailableReason)")
      notice("No sound: \(session.audio.unavailableReason)")
      return nil
    }
    do {
      let player = try AudioPlayer(
        sampleRate: Int(session.audio.sampleRate), channels: Int(session.audio.channels), framesPerPacket: Int(session.audio.framesPerPacket),
        bufferMilliseconds: bufferMilliseconds, packetLogPath: packetLogPath)
      try player.start()
      return player
    } catch {
      log("no sound: \(error.localizedDescription)")
      notice("No sound: \(error.localizedDescription)")
      return nil
    }
  }

  /// Installs an app that was dropped on the terminal and brings it to the front, saying how far it
  /// has got, and how it went, on the row under the picture.
  private static func install<Transport: ClientTransport>(
    _ path: String, on service: Remotesim_RemoteSim.Client<Transport>, showingProgressOn output: KittyTerminalOutput
  ) async {
    let name = (path as NSString).lastPathComponent
    let shown = OSAllocatedUnfairLock(initialState: "")
    let show: @Sendable (String) -> Void = { line in
      // A chunk sent changes the line only when it changes the percentage.
      guard shown.withLock({ last in
        defer { last = line }
        return last != line
      }) else {
        return
      }
      output.setStatus(line)
    }
    show("Installing \(name)")
    do {
      let installed = try await AppInstall.run(path: path, launch: true, service: service) { show(AppInstall.line(for: $0, name: name)) }
      show(AppInstall.summary(of: installed))
      // For a log that is kept; on the terminal the row under the picture has said it.
      if !TerminalLog.shared.isHolding {
        log("\(AppInstall.summary(of: installed)): \(AppInstall.breakdown(of: installed))")
      }
    } catch {
      show("Cannot install \(name): \(error)")
      if !TerminalLog.shared.isHolding {
        log("cannot install \(name): \(error)")
      }
    }
  }

  private func parseHostPort(_ value: String) throws -> (String, UInt16) {
    guard let colon = value.lastIndex(of: ":"), let port = UInt16(value[value.index(after: colon)...]) else {
      throw ValidationError("expected host:port, not \(value)")
    }
    var host = String(value[..<colon])
    if host.hasPrefix("["), host.hasSuffix("]") {
      host = String(host.dropFirst().dropLast())
    }
    return (host, port)
  }

  private func installSignalHandlers(_ handler: @escaping @Sendable () -> Void) -> [any DispatchSourceSignal] {
    [SIGINT, SIGTERM].map { number in
      signal(number, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
      source.setEventHandler(handler: handler)
      source.resume()
      return source
    }
  }
}

/// Writes a line to stderr, or keeps it while the picture is on the terminal stderr writes to.
func log(_ message: String) {
  TerminalLog.shared.write("remotesim: \(message)\n")
}

/// What is logged while the picture has the terminal. Stderr is usually that same terminal, where
/// a line would be written across the picture, so the lines are kept until the picture is gone
/// and written then. A stderr that goes anywhere else gets every line as it is logged.
final class TerminalLog: Sendable {
  static let shared = TerminalLog()

  /// The most lines kept; the ones before them are dropped.
  static let mostHeld = 200

  private let held = OSAllocatedUnfairLock<[String]?>(initialState: nil)
  private let output: @Sendable (String) -> Void

  init(output: @escaping @Sendable (String) -> Void = { FileHandle.standardError.write(Data($0.utf8)) }) {
    self.output = output
  }

  /// Whether lines are being kept, which is while a line written would land on the picture.
  var isHolding: Bool {
    held.withLock { $0 != nil }
  }

  func write(_ line: String) {
    let kept = held.withLock { lines -> Bool in
      guard lines != nil else {
        return false
      }
      lines?.append(line)
      if let count = lines?.count, count > Self.mostHeld {
        lines?.removeFirst(count - Self.mostHeld)
      }
      return true
    }
    if !kept {
      output(line)
    }
  }

  /// The picture is on the terminal: keeps the lines from here on.
  func hold() {
    held.withLock { $0 = $0 ?? [] }
  }

  /// The picture is gone: writes the lines that were kept, and every line after as it is logged.
  func release() {
    let lines = held.withLock { lines -> [String] in
      defer { lines = nil }
      return lines ?? []
    }
    lines.forEach(output)
  }
}
