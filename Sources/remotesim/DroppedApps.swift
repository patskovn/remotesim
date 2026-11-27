import Foundation

/// Files dropped on the terminal, which it types the paths of: told from typing, and from a paste
/// of anything else, by being paths to apps that are there.
enum DroppedApps {
  /// Archives an app may be dropped as. A folder has to be an `.app` bundle.
  static let archiveExtensions: Set<String> = ["zip", "ipa", "tar", "tgz", "gz", "zst"]

  /// The apps to install if `text` is what a terminal types for files dropped on it, and every one
  /// of them is an app; nil for anything else, which is text for the device.
  ///
  /// `isDirectory` says whether a path is a folder, or nil for one that is not there.
  static func apps(in text: String, isDirectory: (String) -> Bool? = isDirectory) -> [String]? {
    for candidate in candidates(in: text) {
      let paths = candidate.map { ($0 as NSString).expandingTildeInPath }
      let installable = paths.allSatisfy { path in
        guard path.hasPrefix("/"), let directory = isDirectory(path) else {
          return false
        }
        let pathExtension = (path as NSString).pathExtension.lowercased()
        return directory ? pathExtension == "app" : archiveExtensions.contains(pathExtension)
      }
      if !paths.isEmpty, installable {
        return paths
      }
    }
    return nil
  }

  /// The ways `text` may be read as paths, likeliest first: one path as it stands, as a terminal
  /// that changes nothing types it, and then the words of a shell command line, as most do so that
  /// the paths can be given to a command.
  static func candidates(in text: String) -> [[String]] {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      return []
    }
    var candidates = [[path(from: trimmed)]]
    let words = shellWords(in: trimmed).map(path(from:))
    if words != candidates[0] {
      candidates.append(words)
    }
    return candidates
  }

  /// A path, or the path of a `file:` URL.
  private static func path(from word: String) -> String {
    if word.hasPrefix("file://"), let url = URL(string: word), url.isFileURL {
      return url.path
    }
    return word.count > 1 && word.hasSuffix("/") ? String(word.dropLast()) : word
  }

  /// The words of a line as a shell reads them: split at spaces and line ends, except inside quotes
  /// and after a backslash.
  static func shellWords(in line: String) -> [String] {
    var words: [String] = []
    var word = ""
    var inWord = false
    var quote: Character?
    var escaped = false
    for character in line {
      if escaped {
        word.append(character)
        escaped = false
      } else if let open = quote {
        if character == open {
          quote = nil
        } else if character == "\\", open == "\"" {
          escaped = true
        } else {
          word.append(character)
        }
      } else if character == "\\" {
        escaped = true
        inWord = true
      } else if character == "'" || character == "\"" {
        quote = character
        inWord = true
      } else if character.isWhitespace {
        if inWord {
          words.append(word)
          word = ""
          inWord = false
        }
      } else {
        word.append(character)
        inWord = true
      }
    }
    if inWord {
      words.append(word)
    }
    return words
  }

  private static func isDirectory(_ path: String) -> Bool? {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) ? isDirectory.boolValue : nil
  }

  /// Takes the dropped apps out of what was read from the terminal. What is left is for the
  /// device, with a paste of anything else as the text it is.
  static func split(_ events: [TerminalInputEvent], isDirectory: (String) -> Bool? = isDirectory) -> (apps: [String], rest: [TerminalInputEvent]) {
    var apps: [String] = []
    var rest: [TerminalInputEvent] = []
    for event in events {
      switch event {
      case let .paste(text), let .text(text):
        // A terminal that does not mark what it pastes types a dropped path as text, all of it at once.
        if let dropped = DroppedApps.apps(in: text, isDirectory: isDirectory) {
          apps += dropped
        } else {
          rest.append(event)
        }
      default:
        rest.append(event)
      }
    }
    return (apps, rest)
  }
}
