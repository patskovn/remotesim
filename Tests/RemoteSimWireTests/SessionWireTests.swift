import Foundation
import Testing

@testable import RemoteSimWire

@Suite
struct FrameHeaderTests {

  @Test
  func theFrameHeaderIsTwentyBigEndianBytes() {
    let header = SessionWire.frameHeader(sequence: 0x0102, isKeyFrame: true, capturedAtUptimeNanos: 0x0a0b)
    #expect(header.count == SessionWire.frameHeaderLength)
    #expect(Array(header) == [1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0x01, 0x02, 0, 0, 0, 0, 0, 0, 0x0a, 0x0b])
    #expect(SessionWire.uint64(bigEndian: Array(header)[4..<12]) == 0x0102)
  }

  @Test
  func aDeltaFrameHasNoKeyFrameFlag() {
    #expect(SessionWire.frameHeader(sequence: 1, isKeyFrame: false, capturedAtUptimeNanos: 0)[1] == 0)
  }

  @Test
  func theStreamHeaderCarriesTheLengthInTwentyFourBytes() {
    let header = SessionWire.streamFrameHeader(length: 0x01_0203, sequence: 7, isKeyFrame: false, capturedAtUptimeNanos: 9)
    #expect(header.count == SessionWire.streamFrameHeaderLength)
    #expect(Array(header.prefix(8)) == [2, 0, 0, 0, 0x00, 0x01, 0x02, 0x03])
    #expect(SessionWire.uint64(bigEndian: Array(header)[8..<16]) == 7)
    #expect(SessionWire.uint64(bigEndian: Array(header)[16..<24]) == 9)
  }
}

@Suite
struct AudioPacketHeaderTests {

  @Test
  func anAudioPacketHeaderCarriesItsLengthSequenceAndWhenItPlayed() {
    let header = SessionWire.audioPacketHeader(length: 0x0141, sequence: 7, startsRun: true, playedAtUptimeNanos: 0x0a0b)
    #expect(header.count == SessionWire.audioPacketHeaderLength)
    #expect(Array(header.prefix(8)) == [3, 1, 0, 0, 0, 0, 0x01, 0x41])
    #expect(SessionWire.uint64(bigEndian: Array(header)[8..<16]) == 7)
    #expect(SessionWire.uint64(bigEndian: Array(header)[16..<24]) == 0x0a0b)
  }

  @Test
  func aPacketThatContinuesARunHasNoFlag() {
    #expect(SessionWire.audioPacketHeader(length: 1, sequence: 1, startsRun: false, playedAtUptimeNanos: 0)[1] == 0)
  }

  @Test
  func theFirstByteTellsTheThreeKindsOfStreamApart() {
    let audio = SessionWire.audioPacketHeader(length: 1, sequence: 0, startsRun: true, playedAtUptimeNanos: 0)[0]
    let frame = SessionWire.frameHeader(sequence: 0, isKeyFrame: true, capturedAtUptimeNanos: 0)[0]
    let streamFrame = SessionWire.streamFrameHeader(length: 1, sequence: 0, isKeyFrame: true, capturedAtUptimeNanos: 0)[0]
    #expect(Set([audio, frame, streamFrame]).count == 3)
  }

  @Test
  func whatTheServerWritesTheClientReadsBack() throws {
    var buffer = SessionWire.audioPacketHeader(length: 3, sequence: 41, startsRun: true, playedAtUptimeNanos: 77) + Data([9, 8, 7])
    let packets = try #require(SessionWire.takeAudioPackets(from: &buffer))
    #expect(packets == [SessionWire.AudioPacket(sequence: 41, startsRun: true, playedAtUptimeNanos: 77, payload: Data([9, 8, 7]))])
    #expect(buffer.isEmpty)
  }
}

@Suite
struct AudioPacketParsingTests {

  /// A packet as the server writes it.
  private func packet(sequence: UInt64, startsRun: Bool, playedAt: UInt64, payload: [UInt8]) -> Data {
    var bytes: [UInt8] = [3, startsRun ? 1 : 0, 0, 0]
    bytes += SessionWire.bigEndianBytes(UInt64(payload.count)).suffix(4)
    bytes += SessionWire.bigEndianBytes(sequence)
    bytes += SessionWire.bigEndianBytes(playedAt)
    return Data(bytes + payload)
  }

  @Test
  func wholePacketsAreTakenAndAPartialOneIsLeft() throws {
    let first = packet(sequence: 4, startsRun: true, playedAt: 1000, payload: [1, 2, 3])
    let second = packet(sequence: 5, startsRun: false, playedAt: 2000, payload: [4, 5])
    var buffer = first + second.prefix(20)

    let packets = try #require(SessionWire.takeAudioPackets(from: &buffer))
    #expect(packets == [SessionWire.AudioPacket(sequence: 4, startsRun: true, playedAtUptimeNanos: 1000, payload: Data([1, 2, 3]))])
    #expect(buffer == second.prefix(20))

    // The rest of the second arrives.
    buffer.append(second.dropFirst(20))
    let rest = try #require(SessionWire.takeAudioPackets(from: &buffer))
    #expect(rest == [SessionWire.AudioPacket(sequence: 5, startsRun: false, playedAtUptimeNanos: 2000, payload: Data([4, 5]))])
    #expect(buffer.isEmpty)
  }

  @Test
  func severalPacketsInOneReadAreAllTaken() throws {
    var buffer = Data()
    for sequence in 0..<5 {
      buffer.append(packet(sequence: UInt64(sequence), startsRun: sequence == 0, playedAt: UInt64(sequence) * 10, payload: [UInt8(sequence)]))
    }
    let packets = try #require(SessionWire.takeAudioPackets(from: &buffer))
    #expect(packets.map(\.sequence) == [0, 1, 2, 3, 4])
    #expect(packets.map(\.startsRun) == [true, false, false, false, false])
  }

  @Test
  func bytesThatAreNotAnAudioStreamAreRefusedAndLeftAlone() {
    var buffer = packet(sequence: 0, startsRun: true, playedAt: 0, payload: [1]) + Data(repeating: 9, count: 30)
    let before = buffer
    #expect(SessionWire.takeAudioPackets(from: &buffer) == nil)
    #expect(buffer == before)
  }

  @Test
  func aBufferThatDoesNotStartAtZeroIsReadFromItsStart() throws {
    let data = Data([0xff, 0xff]) + packet(sequence: 9, startsRun: false, playedAt: 7, payload: [8])
    var buffer = data.dropFirst(2)
    let packets = try #require(SessionWire.takeAudioPackets(from: &buffer))
    #expect(packets.map(\.sequence) == [9])
    #expect(buffer.isEmpty)
  }
}
