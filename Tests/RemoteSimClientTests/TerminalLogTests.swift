import Foundation
import Testing

@testable import remotesim

/// What is logged while the picture has the terminal waits until it is gone.
@Suite
struct TerminalLogTests {

  private final class Written: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
      lock.withLock { lines.append(line) }
    }

    var all: [String] {
      lock.withLock { lines }
    }
  }

  @Test
  func aLineIsWrittenAsItIsLoggedWhileNothingIsHeld() {
    let written = Written()
    let log = TerminalLog { written.append($0) }
    log.write("one\n")
    #expect(written.all == ["one\n"])
    #expect(!log.isHolding)
  }

  @Test
  func linesLoggedWhileThePictureIsUpAreWrittenOnceItIsGone() {
    let written = Written()
    let log = TerminalLog { written.append($0) }
    log.write("before\n")
    log.hold()
    log.write("one\n")
    log.write("two\n")
    #expect(log.isHolding)
    #expect(written.all == ["before\n"])
    log.release()
    #expect(written.all == ["before\n", "one\n", "two\n"])
    log.write("after\n")
    #expect(written.all == ["before\n", "one\n", "two\n", "after\n"])
  }

  @Test
  func holdingAgainKeepsWhatIsHeld() {
    let written = Written()
    let log = TerminalLog { written.append($0) }
    log.hold()
    log.write("one\n")
    log.hold()
    log.release()
    #expect(written.all == ["one\n"])
  }

  @Test
  func onlyTheLastLinesAreKept() {
    let written = Written()
    let log = TerminalLog { written.append($0) }
    log.hold()
    for number in 0..<(TerminalLog.mostHeld + 5) {
      log.write("\(number)\n")
    }
    log.release()
    #expect(written.all.count == TerminalLog.mostHeld)
    #expect(written.all.first == "5\n")
    #expect(written.all.last == "\(TerminalLog.mostHeld + 4)\n")
  }
}
