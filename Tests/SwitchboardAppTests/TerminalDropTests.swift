import AppKit
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

/// A drop on a Switchboard terminal pastes what a native terminal pastes: the escaped paths of dropped files, or a
/// dragged string. A file name that holds a control character would type keys into claude or the shell, so a drop
/// of such a name pastes nothing.
enum TerminalDropTests {
  /// Every Unicode Cc scalar: C0, DEL, and C1.
  static let controlScalars: [UInt32] = Array(0x00...0x1F) + [0x7F] + Array(0x80...0x9F)

  static let injections: [(String, String)] = [
    ("CR LF, which Swift reads as one Character", "/Users/me/a\r\nb.png"),
    ("the end of a bracketed paste", "/Users/me/a\u{1B}[201~; rm -rf ~\u{1B}[200~b.png"),
    ("a control character in a folder's name", "/Users/me/x\ny/shot.png"),
    ("a control character as the last character", "/Users/me/shot.png\n"),
    ("NEL, a C1 character that Swift counts as whitespace", "/Users/me/a\u{85}b.png"),
    ("CSI, the C1 form of ESC [", "/Users/me/a\u{9B}201~b.png"),
  ]

  static let boundaries: [(String, String)] = [
    ("/Users/me/a b.png", "/Users/me/a\\ b.png "),
    ("/Users/me/a~b.png", "/Users/me/a\\~b.png "),
    ("/Users/me/a\u{A0}b.png", "/Users/me/a\\\u{A0}b.png "),
    ("/Users/me/a\u{A1}b.png", "/Users/me/a\u{A1}b.png "),
  ]

  /// File names that hold a control character.
  static let badNames: [(String, String)] = [
    ("LF", "a\nb.png"),
    ("CR", "a\rb.png"),
    ("ESC", "a\u{1B}b.png"),
    ("DEL", "a\u{7F}b.png"),
    ("CSI", "a\u{9B}b.png"),
    ("the end of a bracketed paste", "a\u{1B}[201~b.png"),
  ]

  /// The kinds of drag that can reach a terminal.
  enum Drag: String, CaseIterable, CustomTestStringConvertible {
    case fileURL, folder, imagePromise, nonImagePromise, mixedPromise, text, link, webURL, empty

    var testDescription: String { rawValue }

    /// Whether a pane where claude runs takes the drag.
    var accepted: Bool {
      switch self {
      case .fileURL, .folder, .imagePromise, .text, .link, .webURL: true
      case .nonImagePromise, .mixedPromise, .empty: false
      }
    }
  }

  /// Builds drag pasteboards, and keeps the promises' delegates alive, because a provider holds its delegate weakly.
  @MainActor final class Boards {
    private var delegates: [MessageAttachmentTests.Promise] = []

    /// A pasteboard of its own, so a test never reads or changes the user's clipboard.
    func board(_ objects: [NSPasteboardWriting] = []) -> NSPasteboard {
      let board = MessageAttachmentTests.pasteboard()
      if !objects.isEmpty { board.writeObjects(objects) }
      return board
    }

    /// A promise of a file of the type, as the screenshot thumbnail offers its file.
    func promise(_ name: String, type: String = "public.png") -> NSFilePromiseProvider {
      let delegate = MessageAttachmentTests.Promise(name)
      delegates.append(delegate)
      return NSFilePromiseProvider(fileType: type, delegate: delegate)
    }

    /// A link as a browser drags one: a URL and its text.
    func link(_ url: String) -> NSPasteboard {
      let pasteboard = board()
      pasteboard.declareTypes([.URL, .string], owner: nil)
      pasteboard.setString(url, forType: .URL)
      pasteboard.setString(url, forType: .string)
      return pasteboard
    }

    /// A pasteboard with an item for each URL and the URL's text when it has one. An app can drag several links as
    /// several items.
    func urls(_ items: [(url: String, text: String?)]) -> NSPasteboard {
      board(
        items.map { url, text in
          let item = NSPasteboardItem()
          item.setString(url, forType: .URL)
          if let text { item.setString(text, forType: .string) }
          return item
        })
    }

    func board(for drag: Drag) -> NSPasteboard {
      switch drag {
      case .fileURL: board([NSURL(fileURLWithPath: "/tmp/a b.png")])
      case .folder: board([NSURL(fileURLWithPath: "/tmp/My Folder", isDirectory: true)])
      case .imagePromise: board([promise("shot.png")])
      case .nonImagePromise: board([promise("Screen Recording.mov", type: "com.apple.quicktime-movie")])
      case .mixedPromise:
        board([promise("shot.png"), promise("Screen Recording.mov", type: "com.apple.quicktime-movie")])
      case .text: board(["look at this" as NSString])
      case .link: link("https://example.com/a b")
      case .webURL: board([NSURL(string: "https://example.org/page")!])
      case .empty: board()
      }
    }
  }

  /// Lets the main queue run the blocks queued on it, such as the one that a promise's last reader queues.
  @MainActor static func drainMainQueue() async {
    for _ in 0..<5 {
      await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        DispatchQueue.main.async { done.resume() }
      }
    }
  }

  // MARK: - TerminalDrop.text(paths:)

  @MainActor @Suite struct PasteText {
    @Test func onePathEndsWithOneSpace() {
      #expect(TerminalDrop.text(paths: ["/Users/me/shot.png"]) == "/Users/me/shot.png ")
    }

    @Test func twoPathsJoinWithOneSpaceAndEndWithOne() {
      #expect(
        TerminalDrop.text(paths: ["/Users/me/a b.png", "/Users/me/c(1).png"])
          == "/Users/me/a\\ b.png /Users/me/c\\(1\\).png ")
    }

    @Test func aFolderPastesItsEscapedPath() {
      #expect(TerminalDrop.text(paths: ["/Users/me/My Folder"]) == "/Users/me/My\\ Folder ")
    }

    @Test func aPathWithEveryEscapedCharacterPastesEachWithABackslash() {
      #expect(
        TerminalDrop.text(paths: [##"/f/x !"#$&'()*;<>?[\]^`{|}~.png"##])
          == ##"/f/x\ \!\"\#\$\&\'\(\)\*\;\<\>\?\[\\\]\^\`\{\|\}\~.png "##)
    }

    @Test func aScreenshotNamePastesItsNarrowNoBreakSpaceEscaped() {
      #expect(
        TerminalDrop.text(paths: ["/Users/me/Desktop/Screenshot 2026-12-02 at 9.41.00\u{202F}PM.png"])
          == "/Users/me/Desktop/Screenshot\\ 2026-12-02\\ at\\ 9.41.00\\\u{202F}PM.png ")
    }

    // MARK: Guard

    @Test(arguments: TerminalDropTests.controlScalars)
    func aPathWithAControlCharacterPastesNothing(_ value: UInt32) throws {
      let c = Character(try #require(Unicode.Scalar(value)))

      #expect(TerminalDrop.text(paths: ["/Users/me/a\(c)b.png"]) == nil)
    }

    @Test(arguments: TerminalDropTests.injections)
    func aPathThatInjectsInputPastesNothing(_ label: String, _ path: String) {
      #expect(TerminalDrop.text(paths: [path]) == nil)
    }

    @Test func oneBadPathAmongGoodOnesPastesNothing() {
      #expect(TerminalDrop.text(paths: ["/Users/me/a.png", "/Users/me/b\n.png", "/Users/me/c.png"]) == nil)
    }

    /// U+0020, U+007E, U+00A0, and U+00A1 sit just outside the Cc ranges.
    @Test(arguments: TerminalDropTests.boundaries)
    func aCharacterNextToAControlRangePastes(_ path: String, _ text: String) {
      #expect(TerminalDrop.text(paths: [path]) == text)
    }
  }

  // MARK: - TerminalDrop.operation(for:)

  @MainActor @Suite final class DragOperation {
    let boards = Boards()

    @Test(arguments: Drag.allCases)
    func copiesOnlyTheDragsAPaneCanPaste(_ drag: Drag) {
      let expected: NSDragOperation = drag.accepted ? .copy : []

      #expect(TerminalDrop.operation(for: boards.board(for: drag)) == expected)
    }
  }

  // MARK: - PaddedTerminalView as a drag destination

  @MainActor @Suite final class Pane {
    let boards = Boards()
    let folder: String
    /// Where the view receives promised files. The test sets it, so no test writes to ~/.sb/drops. The test does
    /// not create it, as a first drop finds no drops folder.
    let drops: String
    let view = PaddedTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    var pasted: [String] = []
    var beeps = 0
    /// The number of the hold that the view's capture reports.
    var hold: Int?
    /// How many discards the view's capture reports.
    var discards = 3
    let source = MessageAttachmentTests.Source()

    init() throws {
      let id = UUID().uuidString
      folder = "\(NSTemporaryDirectory())terminal-drop-\(id)"
      drops = "\(NSTemporaryDirectory())terminal-drops-\(id)"
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      view.paste = { [unowned self] in pasted.append($0) }
      view.beep = { [unowned self] in beeps += 1 }
      view.receiveFiles = source.receiveFiles
      view.dropsFolder = drops
    }

    deinit {
      try? FileManager.default.removeItem(atPath: folder)
      try? FileManager.default.removeItem(atPath: drops)
    }

    /// Writes a 1×1 PNG to a file of the name in the test's folder and returns its URL.
    func file(_ name: String) throws -> NSURL {
      let path = "\(folder)/\(name)"
      try MessageAttachmentTests.png.write(to: URL(fileURLWithPath: path))
      return NSURL(fileURLWithPath: path)
    }

    func dragging(_ board: NSPasteboard) -> DragSimulator.DraggingInfo {
      DragSimulator.DraggingInfo(window: nil, location: .zero, pasteboard: board)
    }

    /// The drag's enter and perform steps, as AppKit runs them for a drop.
    func drop(_ board: NSPasteboard) -> Bool {
      let drag = dragging(board)
      return !view.draggingEntered(drag).isEmpty && view.performDragOperation(drag)
    }

    func waitForPaste() async {
      await settle { !pasted.isEmpty }
    }

    // MARK: Registration

    /// A drop on the side margins or on the copy button reaches this view, because AppKit's drag hit test picks
    /// the nearest registered ancestor.
    @Test func registersFileURLsWebURLsTextAndFilePromises() {
      #expect(Set(view.registeredDraggedTypes) == MessageAttachmentTests.dropTypes.union([.URL]))
    }

    /// A registered terminal would take the drag from its holder over the text and paste through its own code.
    @Test func theTerminalItselfRegistersNoDragTypes() {
      #expect(view.terminal.registeredDraggedTypes.isEmpty)
    }

    @Test func aNewPaneTakesDrops() {
      #expect(PaddedTerminalView(frame: .zero).acceptsDrops)
    }

    // MARK: A pane without claude

    /// tmux discards input to a pane where claude does not run, so a paste there would vanish.
    @Test(arguments: Drag.allCases)
    func aPaneWithoutClaudeRefusesEveryDrag(_ drag: Drag) {
      view.acceptsDrops = false
      let info = dragging(boards.board(for: drag))

      #expect(view.draggingEntered(info) == [])
      #expect(view.draggingUpdated(info) == [])
    }

    @Test(arguments: Drag.allCases)
    func aPaneWhereClaudeRunsCopiesOnlyTheDragsItCanPaste(_ drag: Drag) {
      let info = dragging(boards.board(for: drag))
      let expected: NSDragOperation = drag.accepted ? .copy : []

      #expect(view.draggingEntered(info) == expected)
      #expect(view.draggingUpdated(info) == expected)
    }

    /// SwiftUI updates the pane while a drag is over it, so claude can stop between the enter and the drop.
    @Test func aPaneWhoseClaudeStopsDuringTheDragRefusesTheDrop() throws {
      let info = dragging(boards.board([try file("shot.png")]))
      #expect(view.draggingEntered(info) == .copy)

      view.acceptsDrops = false

      #expect(view.draggingUpdated(info) == [])
      #expect(!view.performDragOperation(info))
      #expect(pasted.isEmpty)
    }

    /// SwiftUI can also turn on `acceptsDrops` while a drag is over the view, when claude starts again.
    @Test func aPaneWhoseClaudeStartsDuringTheDragTakesTheDrag() throws {
      view.acceptsDrops = false
      let info = dragging(boards.board([try file("shot.png")]))
      #expect(view.draggingEntered(info) == [])

      view.acceptsDrops = true

      #expect(view.draggingUpdated(info) == .copy)
    }

    /// A promised file can arrive after claude stops. The file stays, because it can be the only copy.
    @Test func aPromisedImageThatArrivesAfterClaudeStopsPastesNothingAndStays() async throws {
      #expect(drop(boards.board([boards.promise("shot.png")])))
      try #require(source.calls.count == 1)

      view.acceptsDrops = false
      source.fulfill(0, "shot.png", MessageAttachmentTests.png)
      await TerminalDropTests.drainMainQueue()

      #expect(pasted.isEmpty)
      #expect(FileManager.default.fileExists(atPath: source.calls[0].folder.appendingPathComponent("shot.png").path))
    }

    // MARK: Files

    @Test func aDropOfFilesPastesTheirEscapedPaths() throws {
      let board = boards.board([try file("a b.png"), try file("c(1).png")])

      #expect(drop(board))
      #expect(pasted == ["\(folder)/a\\ b.png \(folder)/c\\(1\\).png "])
    }

    @Test func aDropOfAFolderPastesItsPath() throws {
      let sub = "\(folder)/My Shots"
      try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)

      #expect(drop(boards.board([NSURL(fileURLWithPath: sub, isDirectory: true)])))
      #expect(pasted == ["\(folder)/My\\ Shots "])
    }

    @Test func aFileURLWithAnEncodedSpacePastesTheDecodedPath() throws {
      let url = try #require(NSURL(string: "file:///tmp/a%20b.png"))

      #expect(drop(boards.board([url])))
      #expect(pasted == ["/tmp/a\\ b.png "])
    }

    /// An app can publish a file URL only as a URL.
    @Test func aFileURLPublishedOnlyAsAURLPastesItsEscapedPath() {
      #expect(drop(boards.urls([("file:///tmp/a%20b.png", nil)])))
      #expect(pasted == ["/tmp/a\\ b.png "])
    }

    /// A file URL takes precedence over a web URL in the same drag.
    @Test func aDropOfAFileAndAWebURLPastesThePath() throws {
      let board = boards.board([try file("shot.png"), NSURL(string: "https://example.org/page")!])

      #expect(drop(board))
      #expect(pasted == ["\(folder)/shot.png "])
    }

    /// A file URL from a drag takes precedence over the drag's text.
    @Test func aDropOfAFileAndTextPastesThePath() throws {
      let board = boards.board([try file("shot.png"), "look at this" as NSString])

      #expect(drop(board))
      #expect(pasted == ["\(folder)/shot.png "])
    }

    // MARK: Guard

    @Test(arguments: TerminalDropTests.badNames)
    func aDropOfAFileWhoseNameHasAControlCharacterPastesNothing(_ label: String, _ name: String) throws {
      let board = boards.board([try file(name)])

      #expect(!view.performDragOperation(dragging(board)))
      #expect(pasted.isEmpty)
    }

    @Test func oneBadFileAmongGoodOnesPastesNothing() throws {
      let board = boards.board([try file("a.png"), try file("b\n.png"), try file("c.png")])

      #expect(!view.performDragOperation(dragging(board)))
      #expect(pasted.isEmpty)
    }

    /// A file URL carries a control character percent-encoded. The decoded path holds the character itself.
    @Test(arguments: ["%0A", "%0D", "%1B%5B201~", "%7F", "%C2%9B"])
    func aFileURLWithAnEncodedControlCharacterPastesNothing(_ encoded: String) throws {
      let url = try #require(NSURL(string: "file:///tmp/a\(encoded)b.png"))

      #expect(!view.performDragOperation(dragging(boards.board([url]))))
      #expect(pasted.isEmpty)
    }

    @Test(arguments: ["%0A", "%0D", "%1B%5B201~", "%7F", "%C2%9B"])
    func aFileURLPublishedOnlyAsAURLWithAnEncodedControlCharacterPastesNothing(_ encoded: String) {
      #expect(!view.performDragOperation(dragging(boards.urls([("file:///tmp/a\(encoded)b.png", nil)]))))
      #expect(pasted.isEmpty)
    }

    // MARK: Text

    /// A dragged string pastes as ⌘V of the same text would, new lines included.
    @Test func aDropOfTextPastesItAsItIs() {
      #expect(drop(boards.board(["first line\nsecond (line) & $HOME" as NSString])))
      #expect(pasted == ["first line\nsecond (line) & $HOME"])
    }

    @Test func aDropOfALinkPastesItsURL() {
      #expect(drop(boards.link("https://example.com/a%20b?q=1&r=2")))
      #expect(pasted == ["https://example.com/a%20b?q=1&r=2"])
    }

    /// An app can drag a web URL with no text.
    @Test func aDropOfAWebURLWithoutTextPastesTheURL() throws {
      let board = boards.board(for: .webURL)
      try #require(board.availableType(from: [.string]) == nil)

      #expect(drop(board))
      #expect(pasted == ["https://example.org/page"])
    }

    /// A drag of several links can carry text for only the first.
    @Test func aDropOfLinksWhereOnlyTheFirstHasTextPastesEveryURL() {
      let board = boards.urls([("https://example.com/a", "https://example.com/a"), ("https://example.org/b", nil)])

      #expect(drop(board))
      #expect(pasted == ["https://example.com/a https://example.org/b"])
    }

    @Test func aDropOfAURLWithEmptyTextPastesTheURL() throws {
      let board = boards.urls([("https://example.com/a", "")])
      try #require(board.string(forType: .string) == "")

      #expect(drop(board))
      #expect(pasted == ["https://example.com/a"])
    }

    /// The record says what claude may have lost, so it holds what the terminal got.
    @Test(arguments: Drag.allCases)
    func aDropRecordsWhatItPastesOnce(_ drag: Drag) async throws {
      var recorded: [HeldInput.Key] = []
      view.capture = TerminalCapture(
        hold: { nil }, discards: { 0 }, keysReachClaude: { true }, showsStopped: { false }, take: { _ in },
        passed: { recorded.append($0) })

      _ = view.performDragOperation(dragging(boards.board(for: drag)))
      // A promised image pastes once its file arrived.
      if drag == .imagePromise {
        try #require(source.calls.count == 1)
        source.fulfill(0, "shot.png", MessageAttachmentTests.png)
        await waitForPaste()
      }
      await TerminalDropTests.drainMainQueue()

      #expect(pasted.count == (drag.accepted ? 1 : 0))
      #expect(recorded == pasted.map(HeldInput.Key.paste))
    }

    @Test func aDropThatTheViewRefusesIsNotRecorded() throws {
      var recorded: [HeldInput.Key] = []
      view.capture = TerminalCapture(
        hold: { nil }, discards: { 0 }, keysReachClaude: { true }, showsStopped: { false }, take: { _ in },
        passed: { recorded.append($0) })
      view.acceptsDrops = false

      #expect(!view.performDragOperation(dragging(boards.board([try file("shot.png")]))))

      #expect(recorded.isEmpty)
    }

    // MARK: Promises

    @Test func aPromisedImageLandsInItsOwnFolderUnderTheDropsFolderAndPastesItsPath() async throws {
      let name = "Screenshot 2026-12-02 at 9.41.00\u{202F}PM.png"

      #expect(drop(boards.board([boards.promise(name)])))
      try #require(source.calls.count == 1)
      source.fulfill(0, name, MessageAttachmentTests.png)
      await waitForPaste()

      let received = source.calls[0].folder
      #expect(received.deletingLastPathComponent().path == drops)
      #expect(UUID(uuidString: received.lastPathComponent) != nil)
      #expect(try FileManager.default.attributesOfItem(atPath: received.path)[.posixPermissions] as? Int == 0o700)
      #expect(pasted == ["\(received.path)/Screenshot\\ 2026-12-02\\ at\\ 9.41.00\\\u{202F}PM.png "])
    }

    /// The number of the hold at the drop and when the file arrives, whether the user discarded held text between the
    /// two, and where the file's path goes. A hold that ended took its text along or discarded it, and claude can show
    /// a dialog by then. A file from before a discard belongs to the discarded text, also when the hold lasts as a
    /// quiet one, when it ended since, and when another hold began since.
    @Test(arguments: [
      (Int?.none, Int?.none, false, "the terminal"), (nil, 1, false, "the hold"), (1, 1, false, "the hold"),
      (1, nil, false, "nowhere"), (1, 2, false, "nowhere"), (nil, 1, true, "nowhere"), (nil, nil, true, "nowhere"),
      (1, 1, true, "nowhere"), (1, nil, true, "nowhere"), (1, 2, true, "nowhere"),
    ])
    func aPromisedImageGoesOnlyToTheHoldThatLastedAtItsDropAndNeverPastADiscard(
      atDrop: Int?, atArrival: Int?, discarded: Bool, goes: String
    ) async throws {
      var taken: [HeldInput.Key] = []
      var recorded: [HeldInput.Key] = []
      hold = atDrop
      view.capture = TerminalCapture(
        hold: { [unowned self] in hold }, discards: { [unowned self] in discards }, keysReachClaude: { true },
        showsStopped: { false }, take: { taken.append($0) }, passed: { recorded.append($0) })
      #expect(drop(boards.board([boards.promise("shot.png")])))
      try #require(source.calls.count == 1)

      hold = atArrival
      if discarded { discards += 1 }
      source.fulfill(0, "shot.png", MessageAttachmentTests.png)
      await TerminalDropTests.drainMainQueue()

      let path = "\(source.calls[0].folder.path)/shot.png "
      #expect(pasted == (goes == "the terminal" ? [path] : []))
      #expect(taken == (goes == "the hold" ? [.paste(path)] : []))
      #expect(recorded == (goes == "the terminal" ? [.paste(path)] : []))
      #expect(beeps == (goes == "nowhere" ? 1 : 0))
      #expect(FileManager.default.fileExists(atPath: source.calls[0].folder.appendingPathComponent("shot.png").path))
    }

    /// The screenshot thumbnail moves its file, so the received file is the only copy. Claude reads it after the
    /// paste.
    @Test func aPromisedImageStaysAfterThePaste() async throws {
      #expect(drop(boards.board([boards.promise("shot.png")])))
      try #require(source.calls.count == 1)
      source.fulfill(0, "shot.png", MessageAttachmentTests.png)
      await waitForPaste()
      await TerminalDropTests.drainMainQueue()

      #expect(FileManager.default.fileExists(atPath: source.calls[0].folder.appendingPathComponent("shot.png").path))
    }

    @Test func promisedImagesPasteInTheOrderOfTheDragWhateverOrderTheyArrive() async throws {
      #expect(drop(boards.board([boards.promise("2.png"), boards.promise("1.png")])))
      try #require(source.calls.count == 2)
      source.fulfill(1, "1.png", MessageAttachmentTests.png)
      source.fulfill(0, "2.png", MessageAttachmentTests.png)
      await waitForPaste()

      #expect(pasted == ["\(source.calls[0].folder.path)/2.png \(source.calls[1].folder.path)/1.png "])
    }

    @Test func aFailedPromisePastesOnlyTheImagesThatArrived() async throws {
      #expect(drop(boards.board([boards.promise("broken.png"), boards.promise("shot.png")])))
      try #require(source.calls.count == 2)
      source.fulfill(
        0, "broken.png", MessageAttachmentTests.png.prefix(16), error: MessageAttachmentTests.PromiseFailed())
      source.fulfill(1, "shot.png", MessageAttachmentTests.png)
      await waitForPaste()

      #expect(pasted == ["\(source.calls[1].folder.path)/shot.png "])
      #expect(beeps == 1)
    }

    /// A source can write part of a file before it fails.
    @Test func aFailedPromiseLeavesNoPartialFile() async throws {
      #expect(drop(boards.board([boards.promise("partial.png"), boards.promise("shot.png")])))
      try #require(source.calls.count == 2)
      source.fulfill(
        0, "partial.png", MessageAttachmentTests.png.prefix(16), error: MessageAttachmentTests.PromiseFailed())
      source.fulfill(1, "shot.png", MessageAttachmentTests.png)
      await waitForPaste()
      await TerminalDropTests.drainMainQueue()

      let received = source.calls[0].folder
      #expect(!FileManager.default.fileExists(atPath: received.appendingPathComponent("partial.png").path))
      #expect(FileManager.default.fileExists(atPath: received.appendingPathComponent("shot.png").path))
    }

    /// AppKit says to ignore the URL that a failed reader gets. That URL can name the drop's folder or a file outside
    /// it.
    @Test(arguments: ["", "../outside.png"])
    func aFailedPromiseDeletesNothingOutsideItsFolder(_ name: String) async throws {
      #expect(drop(boards.board([boards.promise("broken.png"), boards.promise("shot.png")])))
      try #require(source.calls.count == 2)
      let received = source.calls[0].folder
      let named = received.appendingPathComponent(name).path
      source.fulfill(1, "shot.png", MessageAttachmentTests.png)
      source.fulfill(0, name, MessageAttachmentTests.png.prefix(16), error: MessageAttachmentTests.PromiseFailed())
      try #require(FileManager.default.fileExists(atPath: named))
      await waitForPaste()
      await TerminalDropTests.drainMainQueue()

      #expect(FileManager.default.fileExists(atPath: named))
      #expect(FileManager.default.fileExists(atPath: received.appendingPathComponent("shot.png").path))
    }

    /// Every promise of a drop writes into one folder. A failed promise's reader can therefore name the file that
    /// another promise received. That file is the only copy of a screenshot.
    @Test func aFailedPromisePastesAndKeepsTheFileThatAnotherPromiseReceivedAndBeeps() async throws {
      #expect(drop(boards.board([boards.promise("broken.png"), boards.promise("shot.png")])))
      try #require(source.calls.count == 2)
      source.fulfill(1, "shot.png", MessageAttachmentTests.png)
      source.fulfill(0, "shot.png", nil, error: MessageAttachmentTests.PromiseFailed())
      await waitForPaste()
      await TerminalDropTests.drainMainQueue()

      let shot = source.calls[1].folder.appendingPathComponent("shot.png").path
      #expect(pasted == ["\(shot) "])
      #expect(FileManager.default.fileExists(atPath: shot))
      #expect(beeps == 1)
    }

    /// A failed reader can name another promise's file by another path to it.
    @Test func aFailedPromiseKeepsTheFileThatAnotherPromiseReceivedUnderAnotherPath() async throws {
      #expect(drop(boards.board([boards.promise("broken.png"), boards.promise("shot.png")])))
      try #require(source.calls.count == 2)
      source.fulfill(1, "shot.png", MessageAttachmentTests.png)
      source.fulfill(0, "./shot.png", nil, error: MessageAttachmentTests.PromiseFailed())
      await waitForPaste()
      await TerminalDropTests.drainMainQueue()

      let shot = source.calls[1].folder.appendingPathComponent("shot.png").path
      #expect(pasted == ["\(shot) "])
      #expect(FileManager.default.fileExists(atPath: shot))
    }

    @Test func aDropWhosePromisesAllFailPastesNothingAndBeepsOnce() async throws {
      #expect(drop(boards.board([boards.promise("a.png"), boards.promise("b.png")])))
      try #require(source.calls.count == 2)
      source.fulfill(0, "a.png", nil, error: MessageAttachmentTests.PromiseFailed())
      source.fulfill(1, "b.png", nil, error: MessageAttachmentTests.PromiseFailed())
      await TerminalDropTests.drainMainQueue()

      #expect(pasted.isEmpty)
      #expect(beeps == 1)
    }

    /// A promise takes precedence over the drag's text.
    @Test func aDropOfAPromiseAndTextPastesTheReceivedPath() async throws {
      #expect(drop(boards.board([boards.promise("shot.png"), "look at this" as NSString])))
      try #require(source.calls.count == 1)
      source.fulfill(0, "shot.png", MessageAttachmentTests.png)
      await waitForPaste()

      #expect(pasted == ["\(source.calls[0].folder.path)/shot.png "])
    }

    /// The source app names a promised file, so the name can hold a control character.
    @Test func aPromisedFileWhoseNameHasAControlCharacterPastesNothingAndStays() async throws {
      let name = "shot\n.png"

      #expect(drop(boards.board([boards.promise(name)])))
      try #require(source.calls.count == 1)
      source.fulfill(0, name, MessageAttachmentTests.png)
      await TerminalDropTests.drainMainQueue()

      #expect(pasted.isEmpty)
      #expect(FileManager.default.fileExists(atPath: source.calls[0].folder.appendingPathComponent(name).path))
    }

    /// A screen recording can be large, so the view never moves one into the drops folder.
    @Test func aDropOfANonImagePromiseReceivesNothing() async {
      let board = boards.board([boards.promise("Screen Recording.mov", type: "com.apple.quicktime-movie")])

      #expect(!view.performDragOperation(dragging(board)))
      await TerminalDropTests.drainMainQueue()

      #expect(source.calls.isEmpty)
      #expect(pasted.isEmpty)
    }

    // MARK: Focus

    @Test func aDropMakesTheTerminalTheFirstResponder() throws {
      let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 600, height: 240), styleMask: [.titled], backing: .buffered,
        defer: false)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 240))
      let field = NSTextField(frame: NSRect(x: 410, y: 10, width: 180, height: 24))
      content.addSubview(view)
      content.addSubview(field)
      window.contentView = content
      try #require(window.makeFirstResponder(field))
      let board = boards.board([try file("shot.png")])
      let info = DragSimulator.DraggingInfo(window: window, location: NSPoint(x: 200, y: 100), pasteboard: board)

      #expect(!view.draggingEntered(info).isEmpty)
      #expect(view.performDragOperation(info))
      #expect(window.firstResponder === view.terminal)
    }
  }

  // MARK: - Home

  @Suite struct DropsFolder {
    @Test func dropsLiveInTheHomeFolder() {
      #expect(Home(path: "/x").drops == "/x/drops")
    }
  }
}
