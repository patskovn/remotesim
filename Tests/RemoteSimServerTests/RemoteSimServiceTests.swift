import FBSimulatorControl
import FBVideoCore
import RemoteSimProtocol
import Testing

@testable import RemoteSimServer

/// What a client's messages ask of idb's libraries.
@Suite
struct StreamRequestTests {

  @Test
  func aRequestThatNamesNothingStreamsHEVCWhenTheScreenChangesWithNoPeriodicKeyFrames() {
    let configuration = RemoteSimService.configuration(from: Remotesim_StreamRequest.Start())
    #expect(configuration.format == .compressedVideo(withCodec: .hevc, transport: .annexB))
    #expect(configuration.framesPerSecond == nil)
    #expect(configuration.rateControl == .automatic)
    #expect(configuration.scaleFactor == nil)
    #expect(configuration.keyFrameRate == 0)
    #expect(configuration.chroma == .subsampled)
  }

  @Test
  func whatARequestNamesIsPassedOn() {
    let configuration = RemoteSimService.configuration(
      from: .with {
        $0.codec = .h264
        $0.fps = 30
        $0.scaleFactor = 0.5
        $0.averageBitrate = 2_000_000
        $0.keyFrameInterval = 2
        $0.chroma = .chroma444
      })
    #expect(configuration.format == .compressedVideo(withCodec: .h264, transport: .annexB))
    #expect(configuration.framesPerSecond == 30)
    #expect(configuration.rateControl == .bitrate(2_000_000))
    #expect(configuration.scaleFactor == 0.5)
    #expect(configuration.keyFrameRate == 2)
    #expect(configuration.chroma == .full)
  }

  @Test
  func aScaleOfOneOrMoreIsNoScaling() {
    #expect(RemoteSimService.configuration(from: .with { $0.scaleFactor = 1 }).scaleFactor == nil)
    #expect(RemoteSimService.configuration(from: .with { $0.scaleFactor = 3 }).scaleFactor == nil)
  }
}

@Suite
struct InputEventTests {

  @Test
  func eachButtonIsTheSimulatorsOwn() {
    #expect(RemoteSimService.button(.home) == .homeButton)
    #expect(RemoteSimService.button(.lock) == .lock)
    #expect(RemoteSimService.button(.volumeUp) == .volumeUp)
    #expect(RemoteSimService.button(.volumeDown) == .volumeDown)
    #expect(RemoteSimService.button(.sideButton) == .sideButton)
    #expect(RemoteSimService.button(.siri) == .siri)
  }

  @Test
  func aButtonThisServerDoesNotKnowIsNotPressed() {
    #expect(RemoteSimService.button(.UNRECOGNIZED(99)) == nil)
  }

  @Test
  func downAndUpAreTheSimulatorsDownAndUp() {
    #expect(RemoteSimService.direction(.down) == .down)
    #expect(RemoteSimService.direction(.up) == .up)
  }
}
