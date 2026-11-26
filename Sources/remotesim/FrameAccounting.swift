import Foundation

/// Appends a line per frame written, for measuring delivery offline. Columns: write time, bytes,
/// keyframe (1/0), sequence, capture time, receive time. Times are host uptime in nanoseconds
/// (`DispatchTime.now().uptimeNanoseconds`). The capture time is the server's, from the frame's
/// header, so `receive - capture` is the latency only when both run on one host.
final class FrameLog: @unchecked Sendable {
  private let handle: FileHandle
  private let lock = NSLock()

  init(path: String) throws {
    guard FileManager.default.createFile(atPath: path, contents: nil) else {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
    }
    handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
  }

  func record(bytes: Int, isKeyFrame: Bool, sequence: UInt64, capturedAt: UInt64, receivedAt: UInt64) {
    let line = "\(DispatchTime.now().uptimeNanoseconds) \(bytes) \(isKeyFrame ? 1 : 0) \(sequence) \(capturedAt) \(receivedAt)\n"
    lock.withLock {
      handle.write(Data(line.utf8))
    }
  }
}

/// Appends a line per thing done in the terminal, as it was read from it, for seeing what a terminal
/// reports. Columns: host uptime in milliseconds, then the event.
final class InputLog: @unchecked Sendable {
  private let handle: FileHandle
  private let lock = NSLock()

  init(path: String) throws {
    guard FileManager.default.createFile(atPath: path, contents: nil) else {
      throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: path])
    }
    handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
  }

  func record(_ events: [TerminalInputEvent]) {
    let now = DispatchTime.now().uptimeNanoseconds / 1_000_000
    let lines = events.map { "\(now) \($0)\n" }.joined()
    lock.withLock {
      handle.write(Data(lines.utf8))
    }
  }
}
