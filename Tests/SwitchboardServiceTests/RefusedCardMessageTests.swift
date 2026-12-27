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

  enum Escape: Sendable {
    case closesTheDialog, leavesTheDialog, fails
    /// The card's dialog closes, and another card's dialog shows.
    case showsAnotherDialog
    /// The key arrives, and tmux then fails each capture of the screen.
    case losesTheScreen
  }

  /// A session whose claude runs and shows a card, and the log of the script that stands in for tmux.
  private struct Bench {
    let service: Service
    let home: Home
    let card: Int64
    let tmuxLog: String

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
    _ answer: Answer, escape: Escape = .closesTheDialog, showing screen: String? = nil,
    _ body: (Bench) throws -> Void
  ) throws {
    let folder = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let tmuxLog = "\(folder)/log"
    try "".write(toFile: tmuxLog, atomically: true, encoding: .utf8)
    try screenFixture(screen ?? answer.dialog).write(toFile: "\(folder)/before", atomically: true, encoding: .utf8)
    let after = escape == .showsAnotherDialog ? answer.other.dialog : "prompt-empty"
    try screenFixture(after).write(toFile: "\(folder)/after", atomically: true, encoding: .utf8)
    let onEscape =
      switch escape {
      case .closesTheDialog, .showsAnotherDialog: "touch '\(folder)/escaped'"
      case .losesTheScreen: "touch '\(folder)/escaped'; rm '\(folder)/after'"
      case .leavesTheDialog: ":"
      case .fails: "echo 'the test refuses the key' >&2; exit 1"
      }
    try writeStub(
      "\(folder)/tmux",
      """
      printf '%s\\n' "$*" >> '\(tmuxLog)'
      case "$*" in
        *capture-pane*) if [ -e '\(folder)/escaped' ]; then cat '\(folder)/after'; else cat '\(folder)/before'; fi ;;
        *load-buffer*) cat > /dev/null ;;
        *send-keys*Escape) \(onEscape) ;;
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
        try body(Bench(service: service, home: home, card: open.id, tmuxLog: tmuxLog))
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
      try refuseEvents("sent", b.home)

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
      try refuseEvents("sent", b.home)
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
  func anAnswerWhoseDialogDoesNotShowStoresNothing(_ answer: Answer, showsAnotherDialog: Bool) throws {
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

  @Test(arguments: Answer.allCases)
  func anEscapeThatTmuxRefusesLeavesTheCardAndNoMessage(_ answer: Answer) throws {
    try withCard(answer, escape: .fails) { b in
      let error = b.answer(answer)

      #expect(error?.contains("the test refuses the key") == true, "\(String(describing: error))")
      try expectNothingChanged(b)
    }
  }

  @Test(arguments: Answer.allCases, [true, false])
  func aRefusedEscapeLeavesAnOlderMessageQueued(_ answer: Answer, withTheSameText: Bool) throws {
    try withCard(answer, escape: .fails) { b in
      let older = withTheSameText ? answer.message : "an older message"
      _ = try b.service.queue.sync { try b.service.queueMessage("s1", older, by: .you) }

      let error = b.answer(answer)

      #expect(error?.contains("the test refuses the key") == true, "\(String(describing: error))")
      try expectNothingChanged(b, queued: [older])
    }
  }

  /// Only the log still holds the message, so a restart sends it.
  @Test func aRefusedEscapeEmptiesTheQueueWhenTheStoreRefusesTheWithdrawal() throws {
    try withCard(.denyWithAMessage, escape: .fails) { b in
      try refuseEvents("withdrawn", b.home)

      let error = b.answer(.denyWithAMessage)

      #expect(error?.contains("the test refuses the key") == true, "\(String(describing: error))")
      #expect(b.openCards() == [b.card])
      #expect(b.pending() == [])
      let afterARestart = try b.pendingAfterARestart()
      #expect(afterARestart == ["use rg"])
    }
  }

  @Test(arguments: Answer.allCases, [Escape.showsAnotherDialog, .losesTheScreen])
  func anEscapeThatClosesTheDialogKeepsTheMessageWhenNoPromptShows(_ answer: Answer, escape: Escape) throws {
    try withCard(answer, escape: escape) { b in
      let error = b.answer(answer)

      #expect(error == nil)
      #expect(b.openCards() == [])
      let stored = try b.events(["sent", "withdrawn", "answered"]).map(\.kind)
      #expect(stored == ["sent", "answered"])
      // A queued message tries its paste 0.2 s later.
      usleep(500_000)
      let typed = try b.tmuxCommands().filter { $0.contains("paste-buffer") || $0.hasSuffix(" Enter") }
      #expect(typed.isEmpty, "\(typed)")
      let afterARestart = try b.pendingAfterARestart()
      #expect(afterARestart == [answer.message])
    }
  }

  @Test(arguments: Answer.allCases)
  func aDialogThatStaysAfterTheEscapeKeepsTheCardAndGetsNoPaste(_ answer: Answer) throws {
    try withCard(answer, escape: .leavesTheDialog) { b in
      let error = b.answer(answer)

      #expect(error?.contains("still shows") == true, "\(String(describing: error))")
      // A queued message pastes 0.2 s later.
      usleep(500_000)
      #expect(b.waitForPastes())
      let commands = try b.tmuxCommands()
      #expect(commands.contains { $0.hasSuffix(" Escape") })
      let typed = commands.filter {
        $0.contains("paste-buffer") || $0.contains("load-buffer") || $0.hasSuffix(" Enter")
      }
      #expect(typed.isEmpty, "\(typed)")
      try expectNothingChanged(b)
    }
  }

  // MARK: Success

  @Test(arguments: Answer.allCases)
  func anAnswerClosesTheCardAndReachesTheTerminalOnce(_ answer: Answer) throws {
    try withCard(answer) { b in
      let error = b.answer(answer)

      try #require(error == nil)
      #expect(b.openCards() == [])
      let interrupted = try b.events(["answered"]).map { $0.data["interrupted"]?.bool }
      #expect(interrupted == [true])
      let stored = try b.events(["sent", "answered"]).map(\.kind)
      #expect(stored == ["sent", "answered"])
      let sent = try b.sentTexts()
      #expect(sent == [answer.message])
      #expect(b.waitForPastes())
      let delivered = try b.events(["delivered"]).map { $0.data["text"]?.string }
      #expect(delivered == [answer.message])
      let typed = try b.tmuxCommands().compactMap { command in
        ["Escape", "paste-buffer", "Enter"].first { command.contains($0) }
      }
      #expect(typed == ["Escape", "paste-buffer", "Enter"])
    }
  }
}
