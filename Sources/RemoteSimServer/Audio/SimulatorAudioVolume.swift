import Foundation

/// The simulated device's volume, applied to what its processes play.
///
/// A simulator's processes play into the Mac's audio system at full level whatever the device's
/// volume is: its volume buttons move the level SpringBoard shows and publishes, and nothing turns
/// the sound down. A stream of the simulator's sound does it here, so the buttons are heard.
enum SimulatorAudioVolume {

  /// How much to scale samples by at a device volume of `0...1`.
  ///
  /// The square of the volume, so that the steps of the buttons sound even: half volume is 12 dB
  /// down, the lowest of the sixteen steps 48 dB down and still audible, and zero is silence.
  static func gain(forVolume volume: Double) -> Float {
    let clamped = min(max(volume, 0), 1)
    return Float(clamped * clamped)
  }

  /// Scales interleaved `samples`, moving from the gain `from` at the first frame to `to` after the
  /// last, so that a press of a volume button is a short slide and not a click.
  static func apply(to samples: inout [Float], channels: Int, from: Float, to: Float) {
    guard channels > 0, from != 1 || to != 1 else {
      return
    }
    let frames = samples.count / channels
    guard from != to, frames > 0 else {
      for index in samples.indices {
        samples[index] *= to
      }
      return
    }
    let step = (to - from) / Float(frames)
    for frame in 0..<frames {
      let gain = from + step * Float(frame + 1)
      for channel in 0..<channels {
        samples[frame * channels + channel] *= gain
      }
    }
  }
}
