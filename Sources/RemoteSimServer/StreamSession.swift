import FBControlCore
import FBVideoCore
import Foundation
import Network
import RemoteSimWire
import os

/// Whether an Annex-B access unit starts a group of pictures: it carries parameter sets or an
/// IDR/IRAP slice. Stops at the first other slice, so a frame's payload is not scanned.
enum AnnexBKeyFrameDetector {
  static func isKeyFrame(_ data: Data, codec: VideoStreamCodec) -> Bool {
    var index = data.startIndex
    let end = data.endIndex
    while index + 3 < end {
      guard data[index] == 0, data[index + 1] == 0, data[index + 2] == 1 else {
        index += 1
        continue
      }
      let header = data[index + 3]
      switch codec {
      case .h264:
        let type = header & 0x1f
        if type == 5 || type == 7 {
          return true
        }
        if (1...4).contains(type) {
          return false
        }
      case .hevc:
        let type = (header >> 1) & 0x3f
        if (16...21).contains(type) || type == 32 || type == 33 {
          return true
        }
        if type < 32 {
          return false
        }
      @unknown default:
        return false
      }
      index += 3
    }
    return false
  }
}

enum StreamSessionError: Error, LocalizedError {
  case invalidPort(UInt32)
  case listenerFailed(String)

  var errorDescription: String? {
    switch self {
    case let .invalidPort(port):
      return "\(port) is not a UDP port"
    case let .listenerFailed(reason):
      return "The QUIC listener failed: \(reason)"
    }
  }
}

/// When the session asks the video stream to drop frames before encoding them.
///
/// Configurable for experiments with `REMOTESIM_QUIC_BACKPRESSURE`, e.g. `frames=8`, `age=150` or
/// `frames=8,age=150` (milliseconds): drop while more than `frames` frames are unacknowledged, or
/// while the oldest frame on the wire has waited longer than `age` for its acknowledgement. The
/// default, `frames=2`, is the stream's own threshold: more than two unacknowledged frames.
struct BackpressurePolicy: Equatable, CustomStringConvertible {
  var maxFrames: Int?
  var maxAgeNanos: UInt64?

  static let `default` = BackpressurePolicy(maxFrames: 2, maxAgeNanos: nil)

  static func parse(_ value: String?) -> BackpressurePolicy {
    guard let value, !value.isEmpty else {
      return .default
    }
    var policy = BackpressurePolicy(maxFrames: nil, maxAgeNanos: nil)
    for part in value.split(separator: ",") {
      let pair = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
      // Only finite, non-negative values are accepted: converting anything else to an integer traps.
      guard pair.count == 2, let number = Double(pair[1]), number.isFinite, number >= 0, number < 1e12 else {
        continue
      }
      switch pair[0] {
      case "frames":
        policy.maxFrames = Int(number)
      case "age":
        policy.maxAgeNanos = UInt64(number * 1_000_000)
      default:
        continue
      }
    }
    return policy.maxFrames == nil && policy.maxAgeNanos == nil ? .default : policy
  }

  /// The number to report as queued: the stream drops a frame before encoding it when this is
  /// more than two.
  func reportedQueue(outstanding: Int, oldestSentAt: UInt64?, now: UInt64) -> Int {
    if self == .default {
      return outstanding
    }
    var drop = false
    if let maxFrames, outstanding > maxFrames {
      drop = true
    }
    if let maxAgeNanos, let oldestSentAt, now > oldestSentAt, now - oldestSentAt > maxAgeNanos {
      drop = true
    }
    return drop ? max(outstanding, 3) : min(outstanding, 2)
  }

  var description: String {
    [maxFrames.map { "frames=\($0)" }, maxAgeNanos.map { "age=\($0 / 1_000_000)ms" }].compactMap { $0 }.joined(separator: ",")
  }
}

/// Sends a video stream's encoded frames to one client over QUIC.
///
/// A `DataConsumer`: the video stream hands it one Annex-B access unit per `consumeData`. Frames
/// sent but not yet acknowledged by the client are reported as `queued`, so the stream drops
/// frames before encoding them once the network falls behind, instead of letting latency build
/// up in buffers. A keyframe makes every frame still in flight useless, so sending one cancels
/// their streams.
///
/// @unchecked Sendable: every mutable property is confined to `queue`, on which Network.framework
/// also calls every handler; `outstanding` is read from the encoder's thread and is locked.
final class StreamSession: DataConsumer, @unchecked Sendable {

  private(set) var port: UInt16 = 0
  let certificateSHA256: Data
  let token: Data

  private let codec: VideoStreamCodec
  private let logger: any ControlCoreLogger
  private let queue = DispatchQueue(label: "remotesim.stream-session")
  private let listener: NWListener
  private let frameStreamOptions: NWProtocolQUIC.Options
  private let onClientReady: @Sendable () -> Void
  private let onKeyFrameRequest: @Sendable () -> Void
  private let endedStream: AsyncStream<Void>
  private let endedContinuation: AsyncStream<Void>.Continuation
  /// Frames handed over by `consumeFrame` and not yet acknowledged, dropped or cancelled, and when
  /// each of those already on the wire was sent. Read from the encoder's thread.
  private struct Outstanding {
    var count = 0
    var sentAt: [UInt64: UInt64] = [:]
  }

  private let outstanding = OSAllocatedUnfairLock(initialState: Outstanding())
  private let backpressure = BackpressurePolicy.parse(ProcessInfo.processInfo.environment["REMOTESIM_QUIC_BACKPRESSURE"])
  /// `REMOTESIM_QUIC_KEYFRAME_MIN_INTERVAL_MS=N` ignores a client's keyframe request while a keyframe is
  /// still unacknowledged or one was sent less than N ms ago (0, the default, honours every request).
  private let keyFrameMinIntervalNanos = UInt64(ProcessInfo.processInfo.environment["REMOTESIM_QUIC_KEYFRAME_MIN_INTERVAL_MS"].flatMap(Double.init).flatMap { $0.isFinite && $0 >= 0 && $0 < 1e9 ? $0 : nil } ?? 0) * 1_000_000
  /// `REMOTESIM_QUIC_CANCEL_ON_KEYFRAME=0` keeps in-flight frames when a keyframe is sent.
  private let cancelOnKeyFrame = ProcessInfo.processInfo.environment["REMOTESIM_QUIC_CANCEL_ON_KEYFRAME"] != "0"

  // Confined to `queue`.
  private var listenerReady: CheckedContinuation<Void, any Error>?
  private var connecting: [ObjectIdentifier: NWConnectionGroup] = [:]
  private var client: NWConnectionGroup?
  private var controlStream: NWConnection?
  private var controlBuffer = Data()
  /// Frames on the wire; `stream` is the frame's own stream with per-frame framing, nil with
  /// single-stream framing.
  private var inFlight: [UInt64: (stream: NWConnection?, sentAt: UInt64)] = [:]
  /// The long-lived stream that carries every frame with single-stream framing.
  private var frameStream: NWConnection?
  /// `REMOTESIM_QUIC_FRAMING=stream` sends every frame on one long-lived stream instead of one stream per frame.
  private let streamFraming = ProcessInfo.processInfo.environment["REMOTESIM_QUIC_FRAMING"] == "stream"
  private var nextSequence: UInt64 = 0
  /// The long-lived stream that carries the audio, opened with the first packet.
  private var audioStream: NWConnection?
  private var nextAudioSequence: UInt64 = 0
  /// Audio packets handed to the stream and not yet taken by QUIC.
  private var audioUnsent = 0
  /// Set when a packet was dropped, so that the next one sent says it starts a run.
  private var audioBroken = false
  private var lastKeyFrameSentAt: UInt64 = 0
  private var keyFrameInFlight: UInt64?
  private var ignoredKeyFrameRequests = 0
  private var ended = false
  private var statsTimer: DispatchSourceTimer?
  private var window = Stats()
  private var total = Stats()

  private struct Stats {
    var frames = 0
    var keyFrames = 0
    var bytes = 0
    var acknowledged = 0
    var cancelled = 0
    var roundTripNanos: UInt64 = 0
    var roundTripMaxNanos: UInt64 = 0
    var audioPackets = 0
    var audioBytes = 0
    var audioDropped = 0
  }

  /// Listens on `port` (0 for any) and returns once the listener is ready.
  static func start(
    port: UInt32,
    codec: VideoStreamCodec,
    logger: any ControlCoreLogger,
    onClientReady: @escaping @Sendable () -> Void,
    onKeyFrameRequest: @escaping @Sendable () -> Void
  ) async throws -> StreamSession {
    guard port <= UInt32(UInt16.max) else {
      throw StreamSessionError.invalidPort(port)
    }
    let identity = try SessionIdentity.make()
    let session = try StreamSession(
      port: UInt16(port), identity: identity, codec: codec, logger: logger, onClientReady: onClientReady, onKeyFrameRequest: onKeyFrameRequest)
    try await session.startListening()
    return session
  }

  private init(
    port: UInt16,
    identity: SessionIdentity,
    codec: VideoStreamCodec,
    logger: any ControlCoreLogger,
    onClientReady: @escaping @Sendable () -> Void,
    onKeyFrameRequest: @escaping @Sendable () -> Void
  ) throws {
    self.certificateSHA256 = identity.certificateSHA256
    var token = Data(count: 32)
    for index in token.indices {
      token[index] = UInt8.random(in: 0...255)
    }
    self.token = token
    self.codec = codec
    self.logger = logger
    self.onClientReady = onClientReady
    self.onKeyFrameRequest = onKeyFrameRequest
    (endedStream, endedContinuation) = AsyncStream<Void>.makeStream()

    let quic = NWProtocolQUIC.Options(alpn: [SessionWire.alpn])
    quic.idleTimeout = SessionWire.idleTimeoutMilliseconds
    sec_protocol_options_set_local_identity(quic.securityProtocolOptions, identity.identity)
    let parameters = NWParameters(quic: quic)
    if let serviceClass = Self.serviceClass(named: ProcessInfo.processInfo.environment["REMOTESIM_QUIC_SERVICE_CLASS"]) {
      parameters.serviceClass = serviceClass
    }
    if port == 0 {
      listener = try NWListener(using: parameters)
    } else {
      listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
    }

    frameStreamOptions = NWProtocolQUIC.Options(alpn: [SessionWire.alpn])
    frameStreamOptions.direction = .unidirectional
  }

  // MARK: DataConsumer

  func consumeData(_ data: Data) {
    // The frame's time is when the encoder handed it over: a few milliseconds after the screen was read.
    let capturedAt = DispatchTime.now().uptimeNanoseconds
    let isKeyFrame = AnnexBKeyFrameDetector.isKeyFrame(data, codec: codec)
    outstanding.withLock { $0.count += 1 }
    queue.async { self.send(frame: data, isKeyFrame: isKeyFrame, capturedAtUptimeNanos: capturedAt) }
  }

  func consumeEndOfFile() {
    queue.async { self.end("the video stream ended") }
  }

  /// Sends one packet of the target's audio. Packets handed over before the client has connected
  /// are dropped, as are packets the network is not taking: sound that arrives late is worse than
  /// a gap.
  func sendAudio(_ packet: Data, playedAtUptimeNanos: UInt64, startsRun: Bool) {
    queue.async { self.send(audio: packet, playedAtUptimeNanos: playedAtUptimeNanos, startsRun: startsRun) }
  }

  var consumption: DataConsumption {
    let now = DispatchTime.now().uptimeNanoseconds
    return .queued(
      unprocessed: outstanding.withLock { state -> Int in
        return backpressure.reportedQueue(outstanding: state.count, oldestSentAt: state.sentAt.values.min(), now: now)
      })
  }

  static func serviceClass(named name: String?) -> NWParameters.ServiceClass? {
    switch name {
    case "interactiveVideo": return .interactiveVideo
    case "interactiveVoice": return .interactiveVoice
    case "responsiveData": return .responsiveData
    case "signaling": return .signaling
    case "background": return .background
    case "bestEffort": return .bestEffort
    default: return nil
    }
  }

  // MARK: Lifecycle

  /// Returns once the session has ended: closed, its client gone, or its listener failed.
  func waitUntilEnded() async {
    for await _ in endedStream {}
  }

  func close() {
    queue.async { self.end("the session was stopped") }
  }

  private func startListening() async throws {
    listener.stateUpdateHandler = { [weak self] state in
      self?.listenerStateChanged(state)
    }
    listener.newConnectionGroupHandler = { [weak self] group in
      self?.accept(group)
    }
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
      queue.async {
        self.listenerReady = continuation
        self.listener.start(queue: self.queue)
      }
    }
  }

  private func listenerStateChanged(_ state: NWListener.State) {
    switch state {
    case .ready:
      port = listener.port?.rawValue ?? 0
      listenerReady?.resume()
      listenerReady = nil
      // Without a client the video stream would keep encoding into nothing until stopped.
      queue.asyncAfter(deadline: .now() + .seconds(Self.clientWaitSeconds)) { [weak self] in
        guard let self, self.client == nil else {
          return
        }
        self.end("no client presented the session token within \(Self.clientWaitSeconds) s")
      }
    case let .failed(error):
      listenerReady?.resume(throwing: StreamSessionError.listenerFailed("\(error)"))
      listenerReady = nil
      end("the QUIC listener failed: \(error)")
    case .cancelled:
      listenerReady?.resume(throwing: StreamSessionError.listenerFailed("cancelled"))
      listenerReady = nil
    default:
      break
    }
  }

  private func end(_ reason: String) {
    guard !ended else {
      return
    }
    ended = true
    statsTimer?.cancel()
    statsTimer = nil
    for entry in inFlight.values {
      entry.stream?.forceCancel()
    }
    inFlight.removeAll()
    frameStream?.forceCancel()
    frameStream = nil
    audioStream?.forceCancel()
    audioStream = nil
    outstanding.withLock { $0 = Outstanding() }
    controlStream?.cancel()
    client?.cancel()
    for group in connecting.values {
      group.cancel()
    }
    connecting.removeAll()
    listener.cancel()
    accumulate(window)
    window = Stats()
    logger.log("Stream session ended (\(reason)): \(summary(of: total)), \(ignoredKeyFrameRequests) keyframe requests ignored")
    endedContinuation.finish()
  }

  // MARK: Accepting the client

  /// How long the session waits for a client to present its token before ending.
  static let clientWaitSeconds = 30
  /// Connection groups that have not presented the token yet, at most.
  static let maxConnecting = 8

  private func accept(_ group: NWConnectionGroup) {
    guard !ended, client == nil, connecting.count < Self.maxConnecting else {
      group.cancel()
      return
    }
    let id = ObjectIdentifier(group)
    connecting[id] = group
    group.newConnectionHandler = { [weak self, weak group] stream in
      guard let self, let group else {
        stream.cancel()
        return
      }
      self.acceptStream(stream, on: group)
    }
    group.stateUpdateHandler = { [weak self, weak group] state in
      guard let self, let group else { return }
      switch state {
      case let .failed(error):
        self.groupEnded(group, reason: "failed: \(error)")
      case .cancelled:
        self.groupEnded(group, reason: "closed")
      default:
        break
      }
    }
    group.start(queue: queue)
  }

  private func groupEnded(_ group: NWConnectionGroup, reason: String) {
    if group === client {
      end("the client connection \(reason)")
    } else {
      connecting.removeValue(forKey: ObjectIdentifier(group))
    }
  }

  /// The first stream a connection opens must carry the token; any other is refused.
  private func acceptStream(_ stream: NWConnection, on group: NWConnectionGroup) {
    guard client == nil, controlStream == nil else {
      stream.cancel()
      return
    }
    stream.start(queue: queue)
    readToken(from: stream, on: group, received: Data())
  }

  private func readToken(from stream: NWConnection, on group: NWConnectionGroup, received: Data) {
    stream.receive(minimumIncompleteLength: 1, maximumLength: token.count - received.count) { [weak self] content, _, isComplete, error in
      guard let self, !self.ended else { return }
      var received = received
      if let content {
        received.append(content)
      }
      if received.count < self.token.count {
        if isComplete || error != nil {
          group.cancel()
        } else {
          self.readToken(from: stream, on: group, received: received)
        }
        return
      }
      guard Self.constantTimeEqual(received, self.token), self.client == nil else {
        self.logger.log("Stream: refused a connection from \(stream.endpoint) that did not present the session token")
        group.cancel()
        return
      }
      self.connecting.removeValue(forKey: ObjectIdentifier(group))
      self.client = group
      self.controlStream = stream
      self.logger.log(
        "Stream: client connected from \(stream.endpoint); backpressure \(self.backpressure), cancel on keyframe \(self.cancelOnKeyFrame), framing \(self.streamFraming ? "single stream" : "stream per frame")")
      self.startStatsTimer()
      self.readControl(from: stream)
      self.onClientReady()
    }
  }

  private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
    guard lhs.count == rhs.count else {
      return false
    }
    return zip(lhs, rhs).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
  }

  // MARK: Control messages

  private func readControl(from stream: NWConnection) {
    stream.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] content, _, isComplete, error in
      guard let self, !self.ended else { return }
      if let content {
        self.controlBuffer.append(content)
        self.processControlMessages()
      }
      if let error {
        self.end("the control stream failed: \(error)")
      } else if isComplete {
        self.end("the client closed its control stream")
      } else {
        self.readControl(from: stream)
      }
    }
  }

  private func processControlMessages() {
    while let first = controlBuffer.first {
      guard let message = SessionWire.Control(rawValue: first) else {
        end("the client sent an unknown control message \(first)")
        return
      }
      let length = 1 + message.payloadLength
      guard controlBuffer.count >= length else {
        return
      }
      let payload = controlBuffer.dropFirst().prefix(message.payloadLength)
      switch message {
      case .ack:
        acknowledge(sequence: SessionWire.uint64(bigEndian: payload))
      case .keyFrame:
        requestKeyFrameFromClient()
      case .ping:
        break
      }
      controlBuffer = Data(controlBuffer.dropFirst(length))
    }
  }

  private func requestKeyFrameFromClient() {
    if keyFrameMinIntervalNanos > 0 {
      let now = DispatchTime.now().uptimeNanoseconds
      if keyFrameInFlight != nil || now - lastKeyFrameSentAt < keyFrameMinIntervalNanos {
        ignoredKeyFrameRequests += 1
        return
      }
    }
    onKeyFrameRequest()
  }

  private func acknowledge(sequence: UInt64) {
    guard let entry = inFlight.removeValue(forKey: sequence) else {
      return
    }
    if keyFrameInFlight == sequence {
      keyFrameInFlight = nil
    }
    release(sequence: sequence)
    entry.stream?.cancel()
    let roundTrip = DispatchTime.now().uptimeNanoseconds - entry.sentAt
    window.acknowledged += 1
    window.roundTripNanos += roundTrip
    window.roundTripMaxNanos = max(window.roundTripMaxNanos, roundTrip)
  }

  // MARK: Sending frames

  private func send(frame: Data, isKeyFrame: Bool, capturedAtUptimeNanos: UInt64) {
    guard !ended, let client else {
      release()
      return
    }
    // Frames on the single stream cannot be withdrawn; only per-frame streams can be cancelled.
    if isKeyFrame && cancelOnKeyFrame && !streamFraming {
      cancelInFlight()
    }
    let stream: NWConnection
    if streamFraming, let frameStream {
      stream = frameStream
    } else {
      guard let newStream = NWConnection(from: client, using: frameStreamOptions) else {
        release()
        return
      }
      newStream.start(queue: queue)
      stream = newStream
      if streamFraming {
        frameStream = newStream
      }
    }
    let now = DispatchTime.now().uptimeNanoseconds
    let sequence = nextSequence
    nextSequence += 1
    var message =
      streamFraming
      ? SessionWire.streamFrameHeader(length: frame.count, sequence: sequence, isKeyFrame: isKeyFrame, capturedAtUptimeNanos: capturedAtUptimeNanos)
      : SessionWire.frameHeader(sequence: sequence, isKeyFrame: isKeyFrame, capturedAtUptimeNanos: capturedAtUptimeNanos)
    message.append(frame)
    inFlight[sequence] = (streamFraming ? nil : stream, now)
    outstanding.withLock { $0.sentAt[sequence] = now }
    let context: NWConnection.ContentContext = streamFraming ? .defaultStream : .finalMessage
    stream.send(content: message, contentContext: context, isComplete: !streamFraming, completion: .contentProcessed { [weak self] error in
      guard let self, let error, self.inFlight.removeValue(forKey: sequence) != nil else { return }
      if self.keyFrameInFlight == sequence {
        self.keyFrameInFlight = nil
      }
      self.release(sequence: sequence)
      self.logger.log("Stream: failed to send frame \(sequence): \(error)")
    })
    window.frames += 1
    window.bytes += message.count
    if isKeyFrame {
      lastKeyFrameSentAt = now
      keyFrameInFlight = sequence
      window.keyFrames += 1
    }
  }

  // MARK: Sending audio

  /// Packets QUIC has not taken yet, at most: half a second of sound.
  static let maxAudioUnsent = 50

  private func send(audio packet: Data, playedAtUptimeNanos: UInt64, startsRun: Bool) {
    guard !ended, let client else {
      audioBroken = true
      return
    }
    guard audioUnsent < Self.maxAudioUnsent else {
      audioBroken = true
      window.audioDropped += 1
      return
    }
    let stream: NWConnection
    if let audioStream {
      stream = audioStream
    } else {
      guard let newStream = NWConnection(from: client, using: frameStreamOptions) else {
        audioBroken = true
        return
      }
      newStream.start(queue: queue)
      audioStream = newStream
      stream = newStream
    }
    var message = SessionWire.audioPacketHeader(
      length: packet.count, sequence: nextAudioSequence, startsRun: startsRun || audioBroken, playedAtUptimeNanos: playedAtUptimeNanos)
    message.append(packet)
    nextAudioSequence += 1
    audioBroken = false
    audioUnsent += 1
    stream.send(content: message, contentContext: .defaultStream, isComplete: false, completion: .contentProcessed { [weak self, weak stream] error in
      guard let self else { return }
      self.audioUnsent -= 1
      guard error != nil else { return }
      self.audioBroken = true
      // A stream that failed carries nothing more; the next packet opens another.
      if let stream, self.audioStream === stream {
        stream.cancel()
        self.audioStream = nil
      }
    })
    window.audioPackets += 1
    window.audioBytes += message.count
  }

  /// Cancels the streams of frames the client has not acknowledged: after a keyframe it can
  /// decode without them.
  private func cancelInFlight() {
    for (sequence, entry) in inFlight {
      entry.stream?.forceCancel()
      release(sequence: sequence)
    }
    window.cancelled += inFlight.count
    inFlight.removeAll()
    keyFrameInFlight = nil
  }

  /// One handed-over frame is done: acknowledged, cancelled, failed, or never sent (no sequence).
  private func release(sequence: UInt64? = nil) {
    outstanding.withLock { state in
      state.count = max(0, state.count - 1)
      if let sequence {
        state.sentAt.removeValue(forKey: sequence)
      }
    }
  }

  // MARK: Stats

  private func startStatsTimer() {
    let timer = DispatchSource.makeTimerSource(queue: queue)
    let interval = 5.0
    timer.schedule(deadline: .now() + interval, repeating: interval)
    timer.setEventHandler { [weak self] in
      guard let self else { return }
      if self.window.frames > 0 || self.window.cancelled > 0 || self.window.audioPackets > 0 {
        self.logger.log("Stream: \(self.summary(of: self.window, over: interval)), \(self.inFlight.count) in flight")
      }
      self.accumulate(self.window)
      self.window = Stats()
    }
    statsTimer = timer
    timer.resume()
  }

  private func accumulate(_ stats: Stats) {
    total.frames += stats.frames
    total.keyFrames += stats.keyFrames
    total.bytes += stats.bytes
    total.acknowledged += stats.acknowledged
    total.cancelled += stats.cancelled
    total.roundTripNanos += stats.roundTripNanos
    total.roundTripMaxNanos = max(total.roundTripMaxNanos, stats.roundTripMaxNanos)
    total.audioPackets += stats.audioPackets
    total.audioBytes += stats.audioBytes
    total.audioDropped += stats.audioDropped
  }

  private func summary(of stats: Stats, over seconds: Double? = nil) -> String {
    let averageRoundTrip = stats.acknowledged > 0 ? Double(stats.roundTripNanos) / Double(stats.acknowledged) / 1e6 : 0
    var parts = ["\(stats.frames) frames (\(stats.keyFrames) key)"]
    if let seconds {
      parts.append(String(format: "%.1f fps", Double(stats.frames) / seconds))
      parts.append(String(format: "%.0f kbit/s", Double(stats.bytes) * 8 / seconds / 1000))
    } else {
      parts.append("\(stats.bytes) bytes")
    }
    parts.append(String(format: "ack RTT avg %.1f ms max %.1f ms", averageRoundTrip, Double(stats.roundTripMaxNanos) / 1e6))
    parts.append("\(stats.cancelled) stale cancelled")
    if stats.audioPackets > 0 || stats.audioDropped > 0 {
      if let seconds {
        parts.append(String(format: "audio %d packets, %.0f kbit/s, %d dropped", stats.audioPackets, Double(stats.audioBytes) * 8 / seconds / 1000, stats.audioDropped))
      } else {
        parts.append("audio \(stats.audioPackets) packets, \(stats.audioBytes) bytes, \(stats.audioDropped) dropped")
      }
    }
    return parts.joined(separator: ", ")
  }
}
