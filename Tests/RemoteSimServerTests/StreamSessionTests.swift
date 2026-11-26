@testable import RemoteSimServer
import CryptoKit
import FBVideoCore
import Foundation
import Security
import Testing

@Suite
struct SessionIdentityTests {

  @Test
  func theCertificateParsesAndIsSignedByItsOwnKey() throws {
    let key = P256.Signing.PrivateKey()
    let der = try SessionIdentity.selfSignedCertificate(for: key, commonName: "remotesimd", lifetime: 3600)
    let certificate = try #require(SecCertificateCreateWithData(nil, Data(der) as CFData))
    #expect(SecCertificateCopySubjectSummary(certificate) as String? == "remotesimd")

    let publicKey = try #require(SecCertificateCopyKey(certificate))
    var error: Unmanaged<CFError>?
    let exported = try #require(unsafe SecKeyCopyExternalRepresentation(publicKey, &error) as Data?)
    #expect(exported == key.publicKey.x963Representation)
  }

  @Test
  func eachIdentityIsNewAndReportsItsFingerprint() throws {
    let first = try SessionIdentity.make()
    let second = try SessionIdentity.make()
    #expect(first.certificateSHA256.count == 32)
    #expect(first.certificateSHA256 != second.certificateSHA256)
  }

  @Test
  func derLengthsUseTheLongFormFrom128Bytes() {
    #expect(DER.length(127) == [0x7f])
    #expect(DER.length(128) == [0x81, 0x80])
    #expect(DER.length(300) == [0x82, 0x01, 0x2c])
  }

  @Test
  func derObjectIdentifiersEncodeMultiByteArcs() {
    // ecdsa-with-SHA256
    #expect(DER.objectIdentifier([1, 2, 840, 10045, 4, 3, 2]) == [0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02])
  }

  @Test
  func derIntegersStayPositive() {
    #expect(DER.integer([0x80]) == [0x02, 0x02, 0x00, 0x80])
    #expect(DER.integer([0x00, 0x00, 0x05]) == [0x02, 0x01, 0x05])
  }
}

@Suite
struct AnnexBKeyFrameDetectorTests {

  private func accessUnit(_ nalHeaders: [UInt8]) -> Data {
    Data(nalHeaders.flatMap { [0, 0, 0, 1, $0, 0xaa, 0xbb] })
  }

  @Test
  func hevcParameterSetsAndIRAPSlicesAreKeyFrames() {
    // VPS (32) first, as the Annex-B writer puts the parameter sets ahead of a keyframe.
    #expect(AnnexBKeyFrameDetector.isKeyFrame(accessUnit([32 << 1, 33 << 1, 34 << 1, 19 << 1]), codec: .hevc))
    // IDR_W_RADL on its own.
    #expect(AnnexBKeyFrameDetector.isKeyFrame(accessUnit([19 << 1]), codec: .hevc))
  }

  @Test
  func hevcTrailingSlicesAreNotKeyFrames() {
    #expect(!AnnexBKeyFrameDetector.isKeyFrame(accessUnit([1 << 1]), codec: .hevc))
    // A prefix SEI (39) before the slice does not change that.
    #expect(!AnnexBKeyFrameDetector.isKeyFrame(accessUnit([39 << 1, 1 << 1]), codec: .hevc))
  }

  @Test
  func h264SPSAndIDRAreKeyFramesAndOtherSlicesAreNot() {
    #expect(AnnexBKeyFrameDetector.isKeyFrame(accessUnit([0x67, 0x68, 0x65]), codec: .h264))
    #expect(!AnnexBKeyFrameDetector.isKeyFrame(accessUnit([0x06, 0x41]), codec: .h264))
  }
}

@Suite
struct BackpressurePolicyTests {

  @Test
  func unsetOrUnparseableMeansTheStreamsOwnThreshold() {
    #expect(BackpressurePolicy.parse(nil) == .default)
    #expect(BackpressurePolicy.parse("nonsense") == .default)
    // The default reports the real count, so the stream's "more than two" rule applies unchanged.
    #expect(BackpressurePolicy.default.reportedQueue(outstanding: 3, oldestSentAt: nil, now: 0) == 3)
  }

  @Test
  func aFrameCapDropsOnlyAboveTheCap() {
    let policy = BackpressurePolicy.parse("frames=8")
    #expect(policy.maxFrames == 8 && policy.maxAgeNanos == nil)
    #expect(policy.reportedQueue(outstanding: 5, oldestSentAt: nil, now: 0) <= 2)
    #expect(policy.reportedQueue(outstanding: 9, oldestSentAt: nil, now: 0) > 2)
  }

  @Test
  func anAgeLimitDropsWhileTheOldestFrameWaitsTooLong() {
    let policy = BackpressurePolicy.parse("frames=8,age=150")
    #expect(policy.maxAgeNanos == 150_000_000)
    #expect(policy.reportedQueue(outstanding: 1, oldestSentAt: 1_000_000_000, now: 1_100_000_000) <= 2)
    #expect(policy.reportedQueue(outstanding: 1, oldestSentAt: 1_000_000_000, now: 1_200_000_000) > 2)
  }
}
