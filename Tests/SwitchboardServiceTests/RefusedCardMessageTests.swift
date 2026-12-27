import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// A card whose hook closed gets its answer through the terminal: sbd presses Escape in the dialog and sends the user's
/// text as a message. These tests check that a failure on that path leaves the card open, so the user keeps the text
/// (#1172).
@Suite(.timeLimit(.minutes(1))) struct RefusedCardMessageTests {
  enum Answer: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case denyWithAMessage = "a deny with a message"
    case answers = "a question's answers"

    var call: [String: JSON] {
      switch self {
      case .denyWithAMessage: tool("Bash", ["command": "touch SB800284.txt"], id: "b1")
      case .answers: ask()
      }
    }

    var args: [String: JSON] {
      switch self {
      case .denyWithAMessage: ["behavior": "deny", "message": "use rg"]
      case .answers: ["answers": ["Cherry", "Blue"]]
      }
    }

    var message: String {
      switch self {
      case .denyWithAMessage: "use rg"
      case .answers:
        "Answer to your question \"Which fruit?\": Cherry\nAnswer to your question \"Which colors?\": Blue"
      }
    }

    /// The screen that shows the card's dialog.
    var dialog: String {
      switch self {
      case .denyWithAMessage: "perm-open"
      case .answers: "q-open"
      }
    }

    var other: Answer { self == .answers ? .denyWithAMessage : .answers }
  }

  /// What the terminal shows once sbd pressed Escape.
  enum Screen: Sendable {
    case prompt, cardsDialog, wrappedDialog, anotherDialog, unreadable
    /// The card's dialog, except that the first capture is blank, as when a redraw is under way.
    case blankFrameThenCardsDialog
    /// The card's dialog, except that the first and the third capture are blank.
    case blankFramesApartThenCardsDialog

    /// The captures after the Escape that are blank, counted from 1.
    var blankCaptures: String {
      switch self {
      case .blankFrameThenCardsDialog: "1"
      case .blankFramesApartThenCardsDialog: "1 3"
      default: ""
      }
    }
  }

  /// A session whose claude runs and shows a card, and the log of the script that stands in for tmux.
  private struct Bench {
    let service: Service
    let home: Home
    let card: Int64
    let tmuxLog: String
    let folder: String

    /// Answers the card, and returns the error, or nil when the request succeeded.
    func answer(_ answer: Answer) -> String? {
      let args = answer.args.merging(["session": "s1", "card": .number(Double(card))]) { $1 }
      return service.handleOnLargeStack(Request(op: "answer", args: .object(args))).error
    }

    func tmuxCommands() throws -> [String] {
      try String(contentsOfFile: tmuxLog, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func events(_ kinds: [String]? = nil) throws -> [Event] {
      try service.queue.sync { try service.store.events(session: "s1", kinds: kinds) }
    }

    func sentTexts() throws -> [String?] { try events(["sent"]).map { $0.data["text"]?.string } }

    func openCards() -> [Int64]? { service.queue.sync { service.entries["s1"]?.facts.cards.map(\.id) } }

    func pending() -> [String]? { service.queue.sync { service.entries["s1"]?.pending.map(\.text) } }

    /// The messages that sbd would paste after a restart.
    func pendingAfterARestart() throws -> [String] {
      let session = try #require(service.queue.sync { service.entries["s1"]?.session })
      return SessionReplay.replaying(try events(), session: session).pending
    }

    func waitForPastes() -> Bool {
      waitUntil(seconds: 10) {
        service.queue.sync { service.entries["s1"].map { $0.pending.isEmpty && $0.pastesOpen == 0 } == true }
      }
    }
  }

  private func withCard(
    _ answer: Answer, after: Screen = .prompt, pressFails: Bool = false, showing screen: String? = nil,
    _ body: (Bench) throws -> Void
  ) throws {
    let folder = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let tmuxLog = "\(folder)/log"
    try "".write(toFile: tmuxLog, atomically: true, encoding: .utf8)
    try screenFixture(screen ?? answer.dialog).write(toFile: "\(folder)/before", atomically: true, encoding: .utf8)
    let card = try screenFixture(answer.dialog)
    let shown: String? =
      switch after {
      case .prompt: try screenFixture("prompt-empty")
      case .cardsDialog, .blankFrameThenCardsDialog, .blankFramesApartThenCardsDialog: card
      // Claude Code breaks a word that is wider than the pane.
      case .wrappedDialog:
        card.replacingOccurrences(of: "\n touch SB800284.txt", with: "\n touch SB8002\n 84.txt")
      case .anotherDialog: try screenFixture(answer.other.dialog)
      case .unreadable: nil
      }
    try shown?.write(toFile: "\(folder)/after", atomically: true, encoding: .utf8)
    let result = pressFails ? "echo 'the test fails the key' >&2; exit 1" : ":"
    try writeStub(
      "\(folder)/tmux",
      """
      printf '%s\\n' "$*" >> '\(tmuxLog)'
      case "$*" in
        *capture-pane*)
          if [ -e '\(folder)/escaped' ]; then
            n=$(($(cat '\(folder)/captures' 2>/dev/null || echo 0) + 1))
            echo $n > '\(folder)/captures'
            case ' \(after.blankCaptures) ' in *" $n "*) printf '\n\n' ;; *) cat '\(folder)/after' ;; esac
          else
            cat '\(folder)/before'
          fi ;;
        *load-buffer*) cat > /dev/null ;;
        *send-keys*Escape) touch '\(folder)/escaped'; \(result) ;;
      esac
      """)
    try withSleepingChild { child in
      // sbd pastes at once only when this wait since the SessionStart is over.
      let config: [String: JSON] = ["tmux": .string("\(folder)/tmux"), "pasteSettleSeconds": 0]
      try withService(config: config) { service, home in
        try service.addLive("s1", name: "s1")
        let pid = Int(child.processIdentifier)
        let card = service.queue.sync {
          service.mac.snapshot.panes[service.paneName("s1", .claude)] = live(pid)
          service.mac.snapshot.claudePids["s1"] = pid
          service.mac.snapshot.taken = .max
          var request = answer.call
          request["tool_use_id"] = nil
          service.record("s1", "SessionStart", ["session_id": "c1"])
          service.record("s1", "UserPromptSubmit", ["prompt": "go"])
          service.record("s1", "PreToolUse", .object(answer.call))
          let id = service.record("s1", "PermissionRequest", .object(request)).id
          service.record("s1", "card_closed", ["card": .number(Double(id))])
          return service.entries["s1"]?.facts.cards.first
        }
        let open = try #require(card)
        try #require(open.hookClosed && !open.deferred)
        try body(Bench(service: service, home: home, card: open.id, tmuxLog: tmuxLog, folder: folder))
      }
    }
  }

  private func expectNothingChanged(_ b: Bench, queued: [String] = []) throws {
    #expect(b.openCards() == [b.card])
    let answered = try b.events(["answered"]).map(\.data)
    #expect(answered.isEmpty, "\(answered)")
    #expect(b.pending() == queued)
    let afterARestart = try b.pendingAfterARestart()
    #expect(afterARestart == queued)
  }

  // MARK: The store refuses the message

  @Test(arguments: Answer.allCases)
  func aMessageThatTheStoreRefusesLeavesTheDialogAndTheCard(_ answer: Answer) throws {
    try withCard(answer) { b in
      try refuseEvents("card_message", b.home)

      let error = b.answer(answer)

      #expect(error?.contains("refused") == true, "\(String(describing: error))")
      let typed = try b.tmuxCommands().filter { $0.contains("send-keys") }
      #expect(typed.isEmpty, "\(typed)")
      try expectNothingChanged(b)
    }
  }

  @Test(arguments: Answer.allCases)
  func theSameAnswerSucceedsOnceTheStoreTakesTheMessage(_ answer: Answer) throws {
    try withCard(answer) { b in
      try refuseEvents("card_message", b.home)
      let refusal = b.answer(answer)
      try #require(refusal != nil)
      try allowEvents(b.home)

      let error = b.answer(answer)

      #expect(error == nil)
      #expect(b.waitForPastes())
      let sent = try b.sentTexts()
      #expect(sent == [answer.message])
    }
  }

  // MARK: The dialog

  @Test(arguments: Answer.allCases, [true, false])
  func anAnswerWhoseDialogDoesNotShowSendsNothing(_ answer: Answer, showsAnotherDialog: Bool) throws {
    try withCard(answer, showing: showsAnotherDialog ? answer.other.dialog : "prompt-empty") { b in
      let error = b.answer(answer)

      let refusal = showsAnotherDialog ? "a dialog that sbd can't match" : "doesn't show card"
      #expect(error?.contains(refusal) == true, "\(String(describing: error))")
      let typed = try b.tmuxCommands().filter { $0.contains("send-keys") }
      #expect(typed.isEmpty, "\(typed)")
      let sent = try b.sentTexts()
      #expect(sent == [])
      try expectNothingChanged(b)
    }
  }

  /// The screen changes only once the store took the message, because another connection holds the store's lock
  /// until then.
  @Test(arguments: [true, false]) func aDialogThatChangesDuringTheStoreWriteGetsNoKey(toAnother: Bool) throws {
    let answer = Answer.denyWithAMessage
    try withCard(answer) { b in
      let other = try screenFixture(toAnother ? answer.other.dialog : "prompt-empty")
      try other.write(toFile: "\(b.folder)/other", atomically: true, encoding: .utf8)
      let writer = Process()
      writer.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
      writer.arguments = [
        b.home.database, "BEGIN IMMEDIATE;",
        ".shell touch '\(b.folder)/locked'; until [ -e '\(b.folder)/answering' ]; do sleep 0.05; done; sleep 0.5; "
          + "cp '\(b.folder)/other' '\(b.folder)/before'",
        "COMMIT;",
      ]
      try writer.run()
      // The writer holds the lock until this file exists, so the screen changes only once the answer has started.
      // The store waits 2 s for a lock, which is longer than the writer's sleep.
      let answering = "\(b.folder)/answering"
      defer {
        FileManager.default.createFile(atPath: answering, contents: nil)
        writer.waitUntilExit()
      }
      try #require(waitUntil(seconds: 10) { FileManager.default.fileExists(atPath: "\(b.folder)/locked") })
      try #require(FileManager.default.createFile(atPath: answering, contents: nil))

      let error = b.answer(answer)

      let refusal = toAnother ? "a dialog that sbd can't match" : "doesn't show card"
      #expect(error?.contains(refusal) == true, "\(String(describing: error))")
      let typed = try b.tmuxCommands().filter { $0.contains("send-keys") }
      #expect(typed.isEmpty, "\(typed)")
      try expectNothingChanged(b)
    }
  }

  @Test(arguments: [true, false]) func aFailedEscapeLeavesAnOlderMessageQueued(withTheSameText: Bool) throws {
    let answer = Answer.denyWithAMessage
    try withCard(answer, after: .cardsDialog, pressFails: true) { b in
      let older = withTheSameText ? answer.message : "an older message"
      _ = try b.service.queue.sync { try b.service.queueMessage("s1", older, by: .you) }

      #expect(b.answer(answer) != nil)

      try expectNothingChanged(b, queued: [older])
    }
  }

  /// Only the log still holds the message, so a restart sends it.
  @Test func aFailedEscapeEmptiesTheQueueWhenTheStoreRefusesTheWithdrawal() throws {
    try withCard(.denyWithAMessage, after: .cardsDialog) { b in
      try refuseEvents("withdrawn", b.home)

      #expect(b.answer(.denyWithAMessage) != nil)

      #expect(b.openCards() == [b.card])
      #expect(b.pending() == [])
      let afterARestart = try b.pendingAfterARestart()
      #expect(afterARestart == ["use rg"])
    }
  }

  /// The card's dialog still shows, so the Escape did nothing, whether tmux reported an error or not. One capture
  /// without a dialog doesn't show that the dialog closed.
  @Test(
    arguments: [
      (Answer.denyWithAMessage, Screen.cardsDialog), (.answers, .cardsDialog), (.denyWithAMessage, .wrappedDialog),
      (.denyWithAMessage, .blankFrameThenCardsDialog), (.answers, .blankFrameThenCardsDialog),
      (.denyWithAMessage, .blankFramesApartThenCardsDialog), (.answers, .blankFramesApartThenCardsDialog),
    ], [true, false])
  func anEscapeThatLeavesTheCardsDialogKeepsTheCard(_ shown: (Answer, Screen), pressFails: Bool) throws {
    try withCard(shown.0, after: shown.1, pressFails: pressFails) { b in
      let error = b.answer(shown.0)

      let refusal = pressFails ? "the test fails the key" : "still shows"
      #expect(error?.contains(refusal) == true, "\(String(describing: error))")
      // A queued message tries its paste at once.
      usleep(300_000)
      let commands = try b.tmuxCommands()
      #expect(commands.contains { $0.hasSuffix(" Escape") })
      let typed = commands.filter { $0.contains("-buffer") || $0.hasSuffix(" Enter") }
      #expect(typed.isEmpty, "\(typed)")
      let sent = try b.sentTexts()
      #expect(sent == [])
      try expectNothingChanged(b)
    }
  }

  /// The Escape may have closed the dialog, so sbd keeps the message until an empty prompt box shows.
  @Test(
    arguments: Answer.allCases,
    [
      (Screen.anotherDialog, false), (.anotherDialog, true), (.unreadable, false), (.unreadable, true),
    ])
  func anEscapeWithNoCardsDialogAfterItKeepsTheMessage(_ answer: Answer, _ after: (Screen, pressFails: Bool)) throws {
    try withCard(answer, after: after.0, pressFails: after.pressFails) { b in
      let error = b.answer(answer)

      #expect(error == nil)
      #expect(b.openCards() == [])
      let stored = try b.events(["card_message", "withdrawn", "answered", "sent"]).map(\.kind)
      #expect(stored == ["card_message", "answered", "sent"])
      usleep(300_000)
      let typed = try b.tmuxCommands().filter { $0.contains("-buffer") || $0.hasSuffix(" Enter") }
      #expect(typed.isEmpty, "\(typed)")
      let afterARestart = try b.pendingAfterARestart()
      #expect(afterARestart == [answer.message])
    }
  }

  // MARK: Success

  /// A host can type the key and lose its reply. The store can fill up between the two events.
  @Test(arguments: Answer.allCases, [(false, false), (true, false), (false, true)])
  func anAnswerClosesTheCardAndReachesTheTerminalOnce(
    _ answer: Answer, _ failures: (press: Bool, storesNoSent: Bool)
  ) throws {
    try withCard(answer, pressFails: failures.press) { b in
      if failures.storesNoSent { try refuseEvents("sent", b.home) }

      let error = b.answer(answer)

      try #require(error == nil)
      #expect(b.openCards() == [])
      let interrupted = try b.events(["answered"]).map { $0.data["interrupted"]?.bool }
      #expect(interrupted == [true])
      let stored = try b.events(["card_message", "answered", "sent"]).map(\.kind)
      #expect(stored == ["card_message", "answered"] + (failures.storesNoSent ? [] : ["sent"]))
      #expect(b.waitForPastes())
      let delivered = try b.events(["delivered"]).map { $0.data["text"]?.string }
      #expect(delivered == [answer.message])
      let typed = try b.tmuxCommands().compactMap { command in
        ["Escape", "paste-buffer", "Enter"].first { command.contains($0) }
      }
      #expect(typed == ["Escape", "paste-buffer", "Enter"])
      let afterARestart = try b.pendingAfterARestart()
      #expect(afterARestart == [])
    }
  }
}
