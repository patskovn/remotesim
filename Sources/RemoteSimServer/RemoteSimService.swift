import FBControlCore
import FBSimulatorControl
import FBSimulatorVideo
import FBVideoCore
import Foundation
import GRPCCore
import RemoteSimProtocol
import RemoteSimWire
import os

/// What `remotesimd` answers its clients with, for one simulator.
public struct RemoteSimService: Remotesim_RemoteSim.SimpleServiceProtocol {

  let simulator: Simulator
  let logger: any ControlCoreLogger

  public init(simulator: Simulator, logger: any ControlCoreLogger) {
    self.simulator = simulator
    self.logger = logger
  }

  // MARK: Describe

  public func describe(request: Remotesim_DescribeRequest, context: ServerContext) async throws -> Remotesim_DescribeResponse {
    var response = Remotesim_DescribeResponse()
    response.udid = simulator.udid
    response.name = simulator.name
    if let screen = simulator.screenInfo, screen.scale > 0 {
      response.screenWidthPoints = Double(screen.widthPixels) / Double(screen.scale)
      response.screenHeightPoints = Double(screen.heightPixels) / Double(screen.scale)
    }
    // A device type without a described body, or an Xcode without its description, has no buttons to place.
    if let chrome = try? simulator.chrome() {
      response.screenCornerRadius = chrome.screenCornerRadius
      response.buttons = chrome.buttons.map { button in
        .with {
          $0.name = button.name
          $0.title = button.title
          $0.start = button.start
          $0.length = button.length
          switch button.edge {
          case .left: $0.edge = .left
          case .right: $0.edge = .right
          case .top: $0.edge = .top
          case .bottom: $0.edge = .bottom
          }
        }
      }
    }
    return response
  }

  // MARK: Stream

  public func stream(
    request: RPCAsyncSequence<Remotesim_StreamRequest, any Error>, response: RPCWriter<Remotesim_StreamResponse>, context: ServerContext
  ) async throws {
    let requests = RequestReader(request)
    guard case let .start(start)? = try await requests.next()?.control else {
      throw RPCError(code: .failedPrecondition, message: "The first message of a stream must be `start`")
    }
    let configuration = Self.configuration(from: start)
    guard case let .compressedVideo(codec, _) = configuration.format else {
      throw RPCError(code: .invalidArgument, message: "A stream carries H.264 or HEVC, not \(configuration.format)")
    }

    // The session can ask for a keyframe before the video stream exists, so requests go through a
    // relay the stream is attached to once it does.
    let keyFrames = KeyFrameRelay()
    let session: StreamSession
    do {
      session = try await StreamSession.start(
        port: start.quicPort, codec: codec, logger: logger, onClientReady: { keyFrames.request() }, onKeyFrameRequest: { keyFrames.request() })
    } catch {
      throw RPCError(code: .unavailable, message: "Failed to start the QUIC session: \(error)")
    }
    // Started before the answer, which says whether there will be sound. It takes a few
    // milliseconds: nothing is asked of the user, see `SystemAudioCapturePermission`.
    let audio = start.audio ? startAudio(to: session) : nil
    defer {
      audio?.stream?.stop()
      // The session's callbacks hold the relay, the relay holds the stream, and the stream's encoder
      // holds the session as its consumer: detaching breaks that cycle so all of it is freed.
      keyFrames.detach()
      session.close()
    }

    try await response.write(
      .with {
        $0.session = .with {
          $0.port = UInt32(session.port)
          $0.certificateSha256 = session.certificateSHA256
          $0.token = session.token
          $0.alpn = SessionWire.alpn
          if let audio {
            $0.audio = audio.description
          }
        }
      })
    logger.log("Stream session listening on UDP port \(session.port) for \(configuration)")
    let framebuffer = try await simulator.framebuffer.connect(display: configuration.display)
    let videoStream = try await SimulatorVideoStream.start(framebuffer: framebuffer, configuration: configuration, to: session, logger: logger)
    keyFrames.attach(videoStream)

    // Until the client says stop or goes away, the video stream ends, or the session does.
    let ended = await withTaskGroup(of: (any Error)?.self) { group -> (any Error)? in
      group.addTask {
        do {
          while let message = try await requests.next() {
            if case .stop = message.control {
              return nil
            }
          }
          return nil
        } catch {
          return error
        }
      }
      group.addTask {
        await videoStream.awaitCompletion()
        return nil
      }
      group.addTask {
        await session.waitUntilEnded()
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
    session.close()
    try await videoStream.stopStreaming()
    logger.log("The stream has ended")
    // A client that went away without saying stop is not this call's failure.
    if let ended, !(ended is CancellationError), !(ended is RPCError) {
      throw ended
    }
  }

  /// The encoder's settings for a request. Zero is unset on the wire: a frame rate or bitrate left
  /// out is the stream's own choice, and a keyframe interval left out is none at all, because the
  /// client asks for the keyframes it needs.
  static func configuration(from start: Remotesim_StreamRequest.Start) -> VideoStreamConfiguration {
    VideoStreamConfiguration(
      format: .compressedVideo(withCodec: start.codec == .h264 ? .h264 : .hevc, transport: .annexB),
      framesPerSecond: start.fps > 0 ? Int(start.fps) : nil,
      rateControl: start.averageBitrate > 0 ? .bitrate(Int(start.averageBitrate)) : nil,
      scaleFactor: start.scaleFactor > 0 && start.scaleFactor < 1 ? start.scaleFactor : nil,
      keyFrameRate: max(0, start.keyFrameInterval),
      chroma: start.chroma == .chroma444 ? .full : .subsampled)
  }

  /// Starts sending what the simulator plays to `session`. When it cannot, the stream is nil and the
  /// description says why.
  private func startAudio(to session: StreamSession) -> (stream: SimulatorAudioStream?, description: Remotesim_StreamResponse.Audio) {
    do {
      let stream = SimulatorAudioStream(simulator: simulator, logger: logger) { [weak session] packet in
        session?.sendAudio(packet.data, playedAtUptimeNanos: packet.playedAtUptimeNanos, startsRun: packet.startsRun)
      }
      try stream.start()
      return (
        stream,
        .with {
          $0.sampleRate = UInt32(SimulatorAudioStream.sampleRate)
          $0.channels = UInt32(SimulatorAudioStream.channels)
          $0.framesPerPacket = UInt32(SimulatorAudioStream.framesPerPacket)
        }
      )
    } catch {
      logger.log("No audio in this stream: \(error.localizedDescription)")
      return (nil, .with { $0.unavailableReason = error.localizedDescription })
    }
  }

  // MARK: Input

  public func input(request: RPCAsyncSequence<Remotesim_InputEvent, any Error>, context: ServerContext) async throws -> Remotesim_InputResponse {
    let hid = try await simulator.hid.connect()
    try await hid.send(events: InputEvents(messages: RequestReader(request), simulator: simulator), logger: logger)
    return .init()
  }

  /// The simulator input a stream of messages asks for, each worked out as it is asked for.
  struct InputEvents: AsyncSequence, AsyncIteratorProtocol {
    let messages: RequestReader<Remotesim_InputEvent>
    let simulator: Simulator

    func makeAsyncIterator() -> Self {
      self
    }

    func next() async throws -> SimulatorHIDEvent? {
      while let message = try await messages.next() {
        if let event = try await RemoteSimService.event(for: message, simulator: simulator) {
          return event
        }
      }
      return nil
    }
  }

  /// What a message asks of the simulator, or nil for one that names nothing this server knows.
  static func event(for message: Remotesim_InputEvent, simulator: Simulator) async throws -> SimulatorHIDEvent? {
    switch message.event {
    case let .touch(touch):
      return .touch(direction: direction(touch.direction), x: touch.x, y: touch.y, edge: .none)
    case let .button(press):
      guard let button = button(press.button) else {
        return nil
      }
      return .button(direction: direction(press.direction), button: button)
    case let .key(key):
      return .keyboard(direction: direction(key.direction), keyCode: key.keycode)
    case let .text(text):
      do {
        return try await simulator.keyboard.typingEvent(for: text.text)
      } catch SimulatorHIDError.characterNotOnKeyboardLayout, SimulatorHIDError.unknownKeyboardLayout {
        // Text the simulator's keyboard cannot type is the request's fault, and one character of
        // it is no reason to end the call that carries the rest of the input.
        return nil
      }
    case .none:
      return nil
    }
  }

  static func direction(_ direction: Remotesim_InputEvent.Direction) -> SimulatorHIDDirection {
    direction == .up ? .up : .down
  }

  static func button(_ button: Remotesim_InputEvent.Button) -> SimulatorHIDButton? {
    switch button {
    case .home: return .homeButton
    case .lock: return .lock
    case .volumeUp: return .volumeUp
    case .volumeDown: return .volumeDown
    case .sideButton: return .sideButton
    case .siri: return .siri
    case .UNRECOGNIZED: return nil
    }
  }
}

/// The one reader of a call's request stream.
///
/// An `RPCAsyncSequence` may be iterated only once, so the iterator is made once, where the stream
/// arrives, and whoever reads next is handed this instead. Being a reference lets the read position
/// reach a child task. Reads are handed from one task to the next, never made by two at once.
///
/// @unchecked Sendable: the iterator is only ever used by one task at a time.
final class RequestReader<Element: Sendable>: @unchecked Sendable {
  private var iterator: RPCAsyncSequence<Element, any Error>.AsyncIterator

  init(_ stream: RPCAsyncSequence<Element, any Error>) {
    iterator = stream.makeAsyncIterator()
  }

  func next() async throws -> Element? {
    try await iterator.next()
  }
}

/// Passes requests for a keyframe to a video stream that is attached after they may start
/// arriving. One asked for before then is passed on when the stream is attached.
final class KeyFrameRelay: Sendable {
  private struct State: Sendable {
    var stream: SimulatorVideoStream?
    var detached = false
    var requestedBeforeAttach = false
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  /// Lets go of the stream once the call is over; later requests do nothing.
  func detach() {
    state.withLock { state in
      state.stream = nil
      state.detached = true
    }
  }

  func attach(_ stream: SimulatorVideoStream) {
    let requested = state.withLock { state -> Bool in
      guard !state.detached else {
        return false
      }
      state.stream = stream
      defer { state.requestedBeforeAttach = false }
      return state.requestedBeforeAttach
    }
    if requested {
      stream.requestKeyFrame()
    }
  }

  func request() {
    let stream = state.withLock { state -> SimulatorVideoStream? in
      if state.stream == nil {
        state.requestedBeforeAttach = true
      }
      return state.stream
    }
    stream?.requestKeyFrame()
  }
}
