import Darwin
import Foundation

/// An app as the bytes an install sends: a tar of the `.app` bundle, made while it is read, or an
/// archive file as it is. Nothing is written to disk on the way.
///
/// @unchecked Sendable: the descriptor is read on `queue` alone, and `closed` is behind `lock`.
final class AppArchive: @unchecked Sendable {
  enum Failure: Error, CustomStringConvertible, Equatable {
    case missing(String)
    case notAnApp(String)
    case cannotRead(String, reason: String)
    case tarFailed(status: Int32, message: String)

    var description: String {
      switch self {
      case let .missing(path): return "There is nothing at \(path)"
      case let .notAnApp(path): return "\(path) is a folder but not an .app bundle"
      case let .cannotRead(path, reason): return "Cannot read \(path): \(reason)"
      case let .tarFailed(status, message): return "tar could not read the app (status \(status))\(message.isEmpty ? "" : ": \(message)")"
      }
    }
  }

  /// What is installed from a path: a bundle, which is sent as a tar, or a file, which is taken to
  /// be an archive of one.
  enum Kind: Equatable {
    case bundle
    case archive
  }

  static let chunkSize = 1 << 20

  /// The last component of the path, such as `MyApp.app`.
  let name: String
  /// About how many bytes there are to send: exact for an archive file, and for a bundle the size
  /// its tar comes to, give or take the headers of long names.
  let expectedBytes: Int64

  private let queue = DispatchQueue(label: "remotesim.app-archive")
  private let descriptor: Int32
  private let process: Process?
  private let errors = TarErrors()
  private let lock = NSLock()
  private var closed = false

  /// What a path holds, as far as an install goes; throws for nothing, and for a folder that is not a bundle.
  static func kind(ofItemAt path: String) throws -> Kind {
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
      throw Failure.missing(path)
    }
    guard isDirectory.boolValue else {
      return .archive
    }
    guard path.hasSuffix(".app") || path.hasSuffix(".app/") else {
      throw Failure.notAnApp(path)
    }
    return .bundle
  }

  init(path: String) throws {
    let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    name = url.lastPathComponent
    switch try Self.kind(ofItemAt: url.path) {
    case .archive:
      let opened = open(url.path, O_RDONLY | O_CLOEXEC)
      guard opened >= 0 else {
        throw Failure.cannotRead(url.path, reason: String(cString: strerror(errno)))
      }
      var status = stat()
      expectedBytes = fstat(opened, &status) == 0 ? Int64(status.st_size) : 0
      descriptor = opened
      process = nil
    case .bundle:
      expectedBytes = Self.tarSize(ofTreeAt: url)
      let tar = Process()
      tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
      // Without the AppleDouble files tar adds for extended attributes, which a simulator has no use for.
      tar.environment = ProcessInfo.processInfo.environment.merging(["COPYFILE_DISABLE": "1"]) { $1 }
      tar.arguments = ["-cf", "-", "-C", url.deletingLastPathComponent().path, "--", name]
      let output = Pipe()
      let errorOutput = Pipe()
      tar.standardInput = FileHandle.nullDevice
      tar.standardOutput = output
      tar.standardError = errorOutput
      let errors = errors
      errorOutput.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        if data.isEmpty {
          handle.readabilityHandler = nil
        } else {
          errors.append(data)
        }
      }
      do {
        try tar.run()
      } catch {
        throw Failure.cannotRead(url.path, reason: "tar did not start: \(error.localizedDescription)")
      }
      // A descriptor of our own: the pipe's is closed with the `Pipe`.
      descriptor = dup(output.fileHandleForReading.fileDescriptor)
      try? output.fileHandleForReading.close()
      try? output.fileHandleForWriting.close()
      process = tar
    }
  }

  deinit {
    close()
    // Here and not in `close`, which may be called while a read is under way: a read holds on to
    // this object, so none is by now.
    Darwin.close(descriptor)
  }

  /// The next bytes, `chunkSize` of them unless they are the last; nil once there are no more.
  func next() async throws -> Data? {
    try await withCheckedThrowingContinuation { continuation in
      queue.async {
        continuation.resume(with: Result { try self.read() })
      }
    }
  }

  /// Stops reading: there are no more bytes, and a tar still running is ended.
  func close() {
    lock.withLock { closed = true }
    if let process, process.isRunning {
      process.terminate()
    }
  }

  private var isClosed: Bool {
    lock.withLock { closed }
  }

  private func read() throws -> Data? {
    guard !isClosed else {
      return nil
    }
    var chunk = Data(count: Self.chunkSize)
    var filled = 0
    // A pipe gives what it holds, far less than a chunk: read on until the chunk is whole.
    while filled < Self.chunkSize {
      let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress! + filled, Self.chunkSize - filled) }
      if count < 0 {
        if errno == EINTR { continue }
        throw Failure.cannotRead(name, reason: String(cString: strerror(errno)))
      }
      if count == 0 {
        break
      }
      filled += count
    }
    guard filled == 0 else {
      chunk.removeSubrange(filled...)
      return chunk
    }
    if let process {
      process.waitUntilExit()
      // A tar that `close` ended did not fail.
      guard process.terminationStatus == 0 || isClosed else {
        throw Failure.tarFailed(status: process.terminationStatus, message: errors.text)
      }
    }
    return nil
  }

  /// The size of the tar of a tree: a 512-byte header for everything in it, files' contents filled
  /// up to 512 bytes, and two empty blocks at the end, the whole filled up to tar's 10240-byte record.
  static func tarSize(ofTreeAt root: URL) -> Int64 {
    var total: Int64 = 512
    let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
    if let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: []) {
      for case let file as URL in files {
        total += 512
        if let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true, let size = values.fileSize {
          total += (Int64(size) + 511) / 512 * 512
        }
      }
    }
    total += 1024
    return (total + 10239) / 10240 * 10240
  }
}

/// What tar wrote to its standard error, of which the end is kept.
private final class TarErrors: @unchecked Sendable {
  private let lock = NSLock()
  private var data = Data()

  func append(_ more: Data) {
    lock.withLock {
      data.append(more)
      if data.count > 4096 {
        data.removeSubrange(..<(data.count - 4096))
      }
    }
  }

  var text: String {
    lock.withLock { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
  }
}
