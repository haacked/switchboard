import Foundation
import SwitchboardCore
import Testing

/// Claude Code 2.1.345's account dialog, as the stub draws it while `$SB_HOME/ask-account` exists and claude resumes
/// a conversation. The dialog shows the login in `$SB_HOME/account-email`, by default user@example.com, with the
/// cursor on Copy. Copy forks the conversation: the stub plays `fork.jsonl`, SessionEnd for the old id and
/// SessionStart with source `fork` for a new one, then takes the launch's prompt. Exit and Escape end claude.
///
/// sbd reads the dialog only for a session that it moved to another account since claude last took a prompt, and
/// answers the card by typing. Every test runs its sessions under the named accounts A and B.
@Suite(.blocking(timeLimit: .seconds(120))) struct AccountDialogTests {
  static let login = "user@example.com"
  static let copyItem = "Copy to \(login) and continue"
  static let reason = "choose which account continues the session"

  /// A sbd with accounts A and B, A active, and the stub's account dialog on.
  func instance() throws -> Instance {
    let sbd = try Instance(accounts: ["A", "B"], inheriting: .unset)
    try sbd.sb("account", "use", "A")
    FileManager.default.createFile(atPath: askAccount(sbd), contents: nil)
    return sbd
  }

  func askAccount(_ sbd: Instance) -> String { "\(sbd.home.path)/ask-account" }

  /// A session under A that answered "first" and stopped, which sbd then moved to B unless `move` is false, and
  /// which `sb send` resumed with "hello".
  func resumedSession(_ sbd: Instance, move: Bool = true) throws -> SessionSummary {
    let s = try decode(SessionSummary.self, sbd.sb("new", "--json", "--prompt", "first", sbd.work))
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: first" }
    try sbd.sb("stop", s.id)
    try sbd.waitFor(s.id, "the stop") { $0.claudePid == nil }
    if move { try sbd.sb("account", "move", "--json", "B", "--session", s.id) }
    let sent = try JSON.parse(sbd.sb("send", "--json", s.id, "hello"))
    try #require(sent?["delivery"]?.string == "resumed")
    return try sbd.get(s.id)
  }

  func events(_ sbd: Instance, _ id: String, _ kind: String) throws -> [Event] {
    try sbd.events(id).filter { $0.kind == kind }
  }

  /// The prompts that claude reported, oldest first.
  func prompts(_ sbd: Instance, _ id: String) throws -> [String] {
    try events(sbd, id, "UserPromptSubmit").compactMap { $0.data["prompt"]?.string }
  }

  /// Whether the session's pane shows the stub's account dialog.
  func showsTheDialog(_ sbd: Instance, _ id: String) -> Bool {
    ((try? sbd.screen(id)) ?? "").contains("This session belongs to another account")
  }

  /// The item that the cursor of the stub's account dialog is on, or nil when no account dialog shows.
  /// `Instance.highlighted` reads permission dialogs only.
  func highlightedItem(_ sbd: Instance, _ id: String) throws -> String? {
    ClaudeScreen.accountDialog(try sbd.screen(id)).flatMap(ClaudeScreen.highlighted)
  }

  /// Waits for the session's one account card and returns it.
  @discardableResult
  func waitForAccountCard(_ sbd: Instance, _ id: String) throws -> Card {
    let s = try sbd.waitFor(id, "the account card") { $0.cards.contains { $0.kind == .account } }
    return try #require(s.cards.first { $0.kind == .account })
  }

  func answer(_ sbd: Instance, _ verb: String, _ id: String) throws -> JSON? {
    try JSON.parse(sbd.sb(verb, "--json", id))
  }

  /// The launches that sbd recorded after event `mark`.
  func launches(_ sbd: Instance, _ id: String, after mark: Int64) throws -> [Event] {
    try sbd.events(id, after: mark).filter { ["started", "resumed"].contains($0.kind) }
  }

  // MARK: The card

  @Test func aMovedSessionsResumeOpensAnAccountCard() throws {
    let sbd = try instance()
    let s = try resumedSession(sbd)

    let card = try waitForAccountCard(sbd, s.id)

    let dialog = try #require(card.accountDialog)
    #expect(dialog.loggedInAs == Self.login)
    #expect(dialog.items.contains(Self.copyItem))
    #expect(dialog.copyItem == Self.copyItem)
    #expect(dialog.from.map(ClaudeAccount.normalize) == ClaudeAccount.normalize(sbd.account("A")))
    #expect(dialog.to.map(ClaudeAccount.normalize) == ClaudeAccount.normalize(sbd.account("B")))
    #expect(card.input["prompt"]?.string == "hello")
    #expect(try events(sbd, s.id, "account_dialog").count == 1)
    let got = try sbd.get(s.id)
    #expect(got.state == .needsYou)
    #expect(got.reason == Self.reason)
    let item = try sbd.triage().first { $0.id == s.id }?.triage
    #expect(item?.source == .card)
    #expect(item?.options.map(\.label) == ["Copy and continue", "Exit"])
    #expect(try sbd.sb("cards").contains("allow copies the session to \(Self.login) and continues"))
  }

  /// sbd checks only a session that it moved. The stub's dialog still shows, so the gate, not the reader, kept the
  /// card closed.
  @Test func aSessionThatWasNotMovedGetsNoCard() throws {
    let sbd = try instance()
    let s = try resumedSession(sbd, move: false)

    try sbd.waitFor("the stub's account dialog") { showsTheDialog(sbd, s.id) }
    sleep(4)

    #expect(try sbd.get(s.id).cards.isEmpty)
    #expect(try events(sbd, s.id, "account_dialog").isEmpty)
    #expect(showsTheDialog(sbd, s.id))
  }

  // MARK: Copy

  @Test func allowPicksCopyAndAdoptsTheForkedConversation() throws {
    let sbd = try instance()
    let s = try resumedSession(sbd)
    let card = try waitForAccountCard(sbd, s.id)

    let answer = try answer(sbd, "allow", s.id)

    #expect(answer?["delivery"]?.string == "terminal")
    let forked = try sbd.waitFor(s.id, "the forked conversation") {
      $0.claudeSessionId != s.claudeSessionId && !$0.claudeSessionId.isEmpty
    }
    let fork = try events(sbd, s.id, "SessionStart").last { $0.data["source"]?.string == "fork" }
    #expect(fork?.data["session_id"]?.string == forked.claudeSessionId)
    try sbd.waitFor(s.id, "the reply to hello") { $0.lastReply == "Done: hello" && $0.cards.isEmpty }
    let answered = try events(sbd, s.id, "answered")
    #expect(answered.map { $0.data["behavior"]?.string } == ["allow"])
    #expect(answered.first?.data["card"]?.int == Int(card.id))
    // Two checks that miss the dialog before claude takes the prompt may close the card as `left`, which queues
    // nothing.
    #expect(try events(sbd, s.id, "account_closed").allSatisfy { $0.data["left"]?.bool == true })
    #expect(try sbd.get(s.id).claudePid != nil)
  }

  /// A message after Copy reaches the forked conversation.
  @Test func aMessageAfterCopyReachesTheForkedConversation() throws {
    let sbd = try instance()
    let s = try resumedSession(sbd)
    try waitForAccountCard(sbd, s.id)
    _ = try answer(sbd, "allow", s.id)
    let forked = try sbd.waitFor(s.id, "the reply to hello") {
      $0.lastReply == "Done: hello" && $0.claudeSessionId != s.claudeSessionId
    }

    try sbd.sb("send", s.id, "next")

    try sbd.waitFor(s.id, "the reply to next") { $0.lastReply == "Done: next" }
    let submit = try events(sbd, s.id, "UserPromptSubmit").last
    #expect(submit?.data["prompt"]?.string == "next")
    #expect(submit?.data["session_id"]?.string == forked.claudeSessionId)
    #expect(try prompts(sbd, s.id) == ["first", "hello", "next"])
  }

  /// Enter on the dialog's default item, Copy, in the terminal. Claude takes the launch's prompt, which closes the
  /// card without an answer from sbd, and the prompt is not queued again.
  @Test func copyPickedInTheTerminalClosesTheCard() throws {
    let sbd = try instance()
    let s = try resumedSession(sbd)
    try waitForAccountCard(sbd, s.id)
    try #require(try highlightedItem(sbd, s.id) == Self.copyItem)

    try sbd.press(s.id, "Enter")

    try sbd.waitFor(s.id, "the card to close") { $0.cards.isEmpty }
    try sbd.waitFor(s.id, "the reply to hello") { $0.lastReply == "Done: hello" }
    sleep(2)
    #expect(try events(sbd, s.id, "answered").isEmpty)
    #expect(try events(sbd, s.id, "account_closed").allSatisfy { $0.data["left"]?.bool == true })
    #expect(try prompts(sbd, s.id) == ["first", "hello"])
  }

  /// A resume without a prompt sends no UserPromptSubmit after Copy, so only the screen shows that the dialog left.
  @Test func copyPickedInTheTerminalAfterABareResumeClosesTheCardAsLeft() throws {
    let sbd = try instance()
    let s = try decode(SessionSummary.self, sbd.sb("new", "--json", "--prompt", "first", sbd.work))
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: first" }
    try sbd.sb("stop", s.id)
    try sbd.waitFor(s.id, "the stop") { $0.claudePid == nil }
    try sbd.sb("account", "move", "--json", "B", "--session", s.id)
    try sbd.sb("open", s.id)
    let card = try waitForAccountCard(sbd, s.id)
    try #require(try highlightedItem(sbd, s.id) == Self.copyItem)

    try sbd.press(s.id, "Enter")

    try sbd.waitFor(s.id, "the card to close") { $0.cards.isEmpty }
    let closed = try events(sbd, s.id, "account_closed")
    #expect(closed.map { $0.data["card"]?.int } == [Int(card.id)])
    #expect(closed.first?.data["left"]?.bool == true)
    #expect(closed.first?.data["prompt"] == nil)
    #expect(try events(sbd, s.id, "answered").isEmpty)
    #expect(try prompts(sbd, s.id) == ["first"])
    #expect(try sbd.get(s.id).claudePid != nil)
  }

  /// The move ends once claude takes a prompt, so a later resume that shows the stub's dialog opens no card.
  @Test func aLaunchAfterAPromptGetsNoCard() throws {
    let sbd = try instance()
    let s = try resumedSession(sbd)
    try waitForAccountCard(sbd, s.id)
    _ = try answer(sbd, "allow", s.id)
    try sbd.waitFor(s.id, "the reply to hello") { $0.lastReply == "Done: hello" && $0.cards.isEmpty }
    try sbd.sb("stop", s.id)
    try sbd.waitFor(s.id, "the stop") { $0.claudePid == nil }

    try sbd.sb("send", s.id, "again")

    try sbd.waitFor("the stub's account dialog") { showsTheDialog(sbd, s.id) }
    sleep(4)
    #expect(try sbd.get(s.id).cards.isEmpty)
    #expect(try events(sbd, s.id, "account_dialog").count == 1)
  }

  // MARK: Exit

  /// Exit ends claude and keeps the launch's prompt for the next start, which the user starts.
  @Test func denyPicksExitAndRequeuesTheLaunchPrompt() throws {
    let sbd = try instance()
    let s = try resumedSession(sbd)
    let card = try waitForAccountCard(sbd, s.id)

    let answer = try answer(sbd, "deny", s.id)

    #expect(answer?["delivery"]?.string == "terminal")
    let exited = try sbd.waitFor(s.id, "claude to exit") { $0.claudePid == nil }
    #expect(exited.cards.isEmpty)
    let closed = try events(sbd, s.id, "account_closed")
    #expect(closed.count == 1)
    #expect(closed.first?.data["prompt"]?.string == "hello")
    #expect(closed.first?.data["card"]?.int == Int(card.id))
    #expect(try events(sbd, s.id, "answered").map { $0.data["behavior"]?.string } == ["deny"])
    #expect(!(try sbd.get(s.id).reason.hasPrefix("claude exited at")))
    let mark = try #require(try sbd.events(s.id).last?.id)
    sleep(6)
    #expect(try launches(sbd, s.id, after: mark).isEmpty)

    try FileManager.default.removeItem(atPath: askAccount(sbd))
    try sbd.sb("open", s.id)

    try sbd.waitFor(s.id, "the kept prompt's reply") { $0.lastReply == "Done: hello" }
    sleep(2)
    #expect(try prompts(sbd, s.id) == ["first", "hello"])
  }

  /// `sb stop` at the dialog keeps the launch's prompt once.
  @Test func aStopAtTheDialogRequeuesThePrompt() throws {
    let sbd = try instance()
    let s = try resumedSession(sbd)
    let card = try waitForAccountCard(sbd, s.id)

    try sbd.sb("stop", s.id)

    try sbd.waitFor(s.id, "the stop") { $0.claudePid == nil }
    try sbd.waitFor("the account_closed event") { try !events(sbd, s.id, "account_closed").isEmpty }
    sleep(2)
    let closed = try events(sbd, s.id, "account_closed")
    #expect(closed.count == 1)
    #expect(closed.first?.data["prompt"]?.string == "hello")
    #expect(closed.first?.data["card"]?.int == Int(card.id))
    #expect(try sbd.get(s.id).cards.isEmpty)
    #expect(try events(sbd, s.id, "answered").isEmpty)

    try FileManager.default.removeItem(atPath: askAccount(sbd))
    try sbd.sb("open", s.id)

    try sbd.waitFor(s.id, "the kept prompt's reply") { $0.lastReply == "Done: hello" }
    sleep(2)
    #expect(try prompts(sbd, s.id) == ["first", "hello"])
  }

  /// Escape in the terminal ends claude at the dialog. The tick finds claude gone with the card open and keeps the
  /// launch's prompt, with no answer from sbd.
  @Test func escapeInTheTerminalEndsClaudeAndKeepsThePrompt() throws {
    let sbd = try instance()
    let s = try resumedSession(sbd)
    let card = try waitForAccountCard(sbd, s.id)

    try sbd.press(s.id, "Escape")

    try sbd.waitFor(s.id, "claude to exit") { $0.claudePid == nil }
    let closed = try sbd.waitFor("the account_closed event", fetch: { try events(sbd, s.id, "account_closed") }) {
      !$0.isEmpty
    }
    #expect(closed.count == 1)
    #expect(closed.first?.data["prompt"]?.string == "hello")
    #expect(closed.first?.data["card"]?.int == Int(card.id))
    #expect(try events(sbd, s.id, "answered").isEmpty)
    #expect(try sbd.get(s.id).cards.isEmpty)
  }

  // MARK: Refusals

  /// A message, answers, and auto mode have no place in the account dialog. sbd types nothing, so Copy stays
  /// highlighted and claude stays at the dialog.
  @Test func anAccountCardRefusesOtherAnswers() throws {
    let sbd = try instance()
    let s = try resumedSession(sbd)
    let card = try waitForAccountCard(sbd, s.id)

    let auto = try sbd.run("allow", "--auto", s.id)
    let answers = try sbd.run("answer", s.id, "yes")
    let denied = try sbd.run("deny", s.id, "use the work account")

    #expect(auto.status != 0)
    #expect(answers.status != 0)
    #expect(denied.status != 0)
    sleep(1)
    #expect(try events(sbd, s.id, "answered").isEmpty)
    #expect(try sbd.get(s.id).cards.map(\.id) == [card.id])
    #expect(try highlightedItem(sbd, s.id) == Self.copyItem)
    #expect(try sbd.get(s.id).claudePid != nil)
  }
}
