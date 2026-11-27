import Testing

@testable import remotesim

/// What a terminal types for files dropped on it is told from typing and from other pastes.
@Suite
struct DroppedAppsTests {

  /// The disk as the tests have it: folders and files by path.
  private let disk: [String: Bool] = [
    "/Builds/My App.app": true,
    "/Builds/Other.app": true,
    "/Builds/App.zip": false,
    "/Builds/App.tar.zst": false,
    "/Builds/Photos": true,
    "/Builds/notes.txt": false,
  ]

  private func apps(_ text: String) -> [String]? {
    DroppedApps.apps(in: text) { disk[$0] }
  }

  @Test
  func aPathAsItStandsIsAnApp() {
    #expect(apps("/Builds/My App.app") == ["/Builds/My App.app"])
  }

  @Test
  func aPathEscapedForAShellIsAnApp() {
    #expect(apps("/Builds/My\\ App.app ") == ["/Builds/My App.app"])
  }

  @Test
  func aQuotedPathIsAnApp() {
    #expect(apps("'/Builds/My App.app'") == ["/Builds/My App.app"])
    #expect(apps("\"/Builds/My App.app\"") == ["/Builds/My App.app"])
  }

  @Test
  func aFileURLIsAnApp() {
    #expect(apps("file:///Builds/My%20App.app/") == ["/Builds/My App.app"])
  }

  @Test
  func aBundleNamedWithItsSlashIsAnApp() {
    #expect(apps("/Builds/Other.app/") == ["/Builds/Other.app"])
  }

  @Test
  func severalDroppedTogetherAreAllInstalled() {
    #expect(apps("/Builds/My\\ App.app /Builds/Other.app\n") == ["/Builds/My App.app", "/Builds/Other.app"])
    #expect(apps("/Builds/Other.app\n/Builds/App.zip") == ["/Builds/Other.app", "/Builds/App.zip"])
  }

  @Test
  func anArchiveIsAnApp() {
    #expect(apps("/Builds/App.zip") == ["/Builds/App.zip"])
    #expect(apps("/Builds/App.tar.zst") == ["/Builds/App.tar.zst"])
  }

  @Test
  func whatIsNotThereIsText() {
    #expect(apps("/Builds/Missing.app") == nil)
    #expect(apps("hello there") == nil)
    #expect(apps("") == nil)
    #expect(apps("   ") == nil)
  }

  @Test
  func aFolderOrFileThatIsNoAppIsText() {
    #expect(apps("/Builds/Photos") == nil)
    #expect(apps("/Builds/notes.txt") == nil)
  }

  @Test
  func anAppAmongOtherThingsIsText() {
    #expect(apps("/Builds/Other.app /Builds/notes.txt") == nil)
    #expect(apps("open /Builds/Other.app") == nil)
  }

  @Test
  func aPathThatDoesNotStartAtTheRootIsText() {
    #expect(DroppedApps.apps(in: "Other.app") { _ in true } == nil)
  }

  @Test
  func theWordsOfALineAreSplitAsAShellSplitsThem() {
    #expect(DroppedApps.shellWords(in: "a b") == ["a", "b"])
    #expect(DroppedApps.shellWords(in: "a\\ b  c") == ["a b", "c"])
    #expect(DroppedApps.shellWords(in: "'a b' \"c d\"") == ["a b", "c d"])
    #expect(DroppedApps.shellWords(in: "\"a \\\" b\"") == ["a \" b"])
    #expect(DroppedApps.shellWords(in: "'it''s'") == ["its"])
    #expect(DroppedApps.shellWords(in: "''") == [""])
  }

  @Test
  func droppedAppsAreTakenOutOfWhatTheTerminalSent() {
    let events: [TerminalInputEvent] = [
      .text("a"), .paste("/Builds/Other.app"), .key(.enter), .text("/Builds/My\\ App.app "), .paste("hello"),
    ]
    let split = DroppedApps.split(events) { disk[$0] }
    #expect(split.apps == ["/Builds/Other.app", "/Builds/My App.app"])
    #expect(split.rest == [.text("a"), .key(.enter), .paste("hello")])
  }
}
