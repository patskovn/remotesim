import Foundation

/// The bytes of the QUIC session that carries a simulator's picture and sound from `remotesimd` to
/// the client. Both ends build on this one definition.
///
/// - The client opens one bidirectional *control stream* and writes the session token on it. Until
///   it has, the server sends nothing.
/// - Each encoded frame then arrives on a unidirectional stream of its own, opened by the server:
///   a 20-byte header followed by the frame's Annex-B bytes, ended by the stream's FIN.
///   Header: version 1 (UInt8), flags (UInt8, bit 0 = keyframe), reserved (UInt16), sequence
///   (UInt64), capture time (UInt64): the server host's uptime in nanoseconds
///   (`DispatchTime.now().uptimeNanoseconds`) when the encoded frame was handed over. Integers are
///   big-endian.
/// - With single-stream framing (`REMOTESIM_QUIC_FRAMING=stream` on the server) every frame goes on
///   one long-lived unidirectional stream instead, each preceded by a 24-byte header: version 2
///   (UInt8), flags (UInt8), reserved (UInt16), payload length (UInt32), sequence (UInt64), capture
///   time (UInt64).
/// - The client writes control messages on the control stream: `ack` + sequence when it has
///   received a frame, `keyFrame` to ask for one, `ping` to keep an idle session open.
/// - A session asked for audio also carries what the simulator plays, on one more unidirectional
///   stream the server opens with the first packet and keeps open. Each Opus packet is preceded by a
///   24-byte header: version 3 (UInt8), flags (UInt8, bit 0 = the packet starts a run: it does not
///   continue the one before it, because silence in between was not sent or packets were dropped),
///   reserved (UInt16), payload length (UInt32), sequence (UInt64), and the uptime in nanoseconds at
///   which the packet's first frame played, on the clock of a frame's capture time. The response
///   that names the session gives the sample rate, channels and frames per packet.
///
/// The first byte of a stream the server opens says which of the three it is.
public enum SessionWire {
  public static let alpn = "remotesim/1"
  /// QUIC closes a connection after this long without packets; the client pings well inside it.
  public static let idleTimeoutMilliseconds = 30_000

  // MARK: Control messages

  public enum Control: UInt8, Sendable {
    case ack = 1
    case keyFrame = 2
    case ping = 3

    /// The bytes that follow the message's own.
    public var payloadLength: Int {
      switch self {
      case .ack: return 8
      case .keyFrame, .ping: return 0
      }
    }
  }

  // MARK: Frames

  public static let frameVersion: UInt8 = 1
  public static let frameHeaderLength = 20
  public static let keyFrameFlag: UInt8 = 1 << 0
  public static let streamFrameVersion: UInt8 = 2
  public static let streamFrameHeaderLength = 24

  /// The header of a frame on a stream of its own.
  public static func frameHeader(sequence: UInt64, isKeyFrame: Bool, capturedAtUptimeNanos: UInt64) -> Data {
    var header = Data(capacity: frameHeaderLength)
    header.append(frameVersion)
    header.append(isKeyFrame ? keyFrameFlag : 0)
    header.append(contentsOf: [0, 0])
    header.append(contentsOf: bigEndianBytes(sequence))
    header.append(contentsOf: bigEndianBytes(capturedAtUptimeNanos))
    return header
  }

  /// The header of a frame on the one stream of single-stream framing.
  public static func streamFrameHeader(length: Int, sequence: UInt64, isKeyFrame: Bool, capturedAtUptimeNanos: UInt64) -> Data {
    var header = Data(capacity: streamFrameHeaderLength)
    header.append(streamFrameVersion)
    header.append(isKeyFrame ? keyFrameFlag : 0)
    header.append(contentsOf: [0, 0])
    header.append(contentsOf: bigEndianBytes(UInt64(length)).suffix(4))
    header.append(contentsOf: bigEndianBytes(sequence))
    header.append(contentsOf: bigEndianBytes(capturedAtUptimeNanos))
    return header
  }

  // MARK: Audio

  public static let audioVersion: UInt8 = 3
  public static let audioPacketHeaderLength = 24
  public static let audioStartsRunFlag: UInt8 = 1 << 0

  public static func audioPacketHeader(length: Int, sequence: UInt64, startsRun: Bool, playedAtUptimeNanos: UInt64) -> Data {
    var header = Data(capacity: audioPacketHeaderLength)
    header.append(audioVersion)
    header.append(startsRun ? audioStartsRunFlag : 0)
    header.append(contentsOf: [0, 0])
    header.append(contentsOf: bigEndianBytes(UInt64(length)).suffix(4))
    header.append(contentsOf: bigEndianBytes(sequence))
    header.append(contentsOf: bigEndianBytes(playedAtUptimeNanos))
    return header
  }

  /// One packet off the front of an audio stream's bytes.
  public struct AudioPacket: Equatable, Sendable {
    public let sequence: UInt64
    public let startsRun: Bool
    public let playedAtUptimeNanos: UInt64
    public let payload: Data

    public init(sequence: UInt64, startsRun: Bool, playedAtUptimeNanos: UInt64, payload: Data) {
      self.sequence = sequence
      self.startsRun = startsRun
      self.playedAtUptimeNanos = playedAtUptimeNanos
      self.payload = payload
    }
  }

  /// Takes every complete audio packet off the front of `buffer`. Returns nil, leaving the buffer
  /// as it was, when the bytes are not an audio stream's.
  public static func takeAudioPackets(from buffer: inout Data) -> [AudioPacket]? {
    var packets: [AudioPacket] = []
    var offset = buffer.startIndex
    while buffer.endIndex - offset >= audioPacketHeaderLength {
      let header = [UInt8](buffer[offset..<(offset + audioPacketHeaderLength)])
      guard header[0] == audioVersion else {
        return nil
      }
      let length = Int(uint64(bigEndian: header[4..<8]))
      let end = offset + audioPacketHeaderLength + length
      guard buffer.endIndex >= end else {
        break
      }
      packets.append(
        AudioPacket(
          sequence: uint64(bigEndian: header[8..<16]), startsRun: header[1] & audioStartsRunFlag != 0,
          playedAtUptimeNanos: uint64(bigEndian: header[16..<24]), payload: buffer.subdata(in: (offset + audioPacketHeaderLength)..<end)))
      offset = end
    }
    buffer = Data(buffer[offset...])
    return packets
  }

  // MARK: Integers

  public static func bigEndianBytes(_ value: UInt64) -> [UInt8] {
    (0..<8).map { UInt8(truncatingIfNeeded: value >> (56 - 8 * $0)) }
  }

  public static func uint64(bigEndian bytes: some Collection<UInt8>) -> UInt64 {
    bytes.reduce(0) { ($0 << 8) | UInt64($1) }
  }
}
