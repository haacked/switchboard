import Foundation
import SwitchboardCore
import Testing

/// Issues 661, 662, 663, and 691: sbd decides who sent a request from the process that connected, not from the
/// request's `by`, `insideClaude`, `caller`, or `from`. Only the app beside sbd, or sbd itself, acts for the user.
/// Each instance runs the sbd that trusts the C `Switchboard` beside it, so the test's `sb` and `client` are a
/// terminal's, and `appCall` is the app's.
@Suite(.blocking(timeLimit: .seconds(300))) struct CallerCheckTests {
  /// A request that only the user may send, and the words of sbd's refusal of it.
  struct UserOnly: Sendable, CustomTestStringConvertible {
    let op: String
    let args: @Sendable (_ session: String) -> [String: JSON]
    let refusal: String
    var testDescription: String { op }
  }

  static let userOnly: [UserOnly] = [
    UserOnly(
      op: "answer", args: { ["session": .string($0), "behavior": "allow"] }, refusal: "only you can answer a card"),
    UserOnly(op: "merge", args: { ["session": .string($0)] }, refusal: "only you can merge"),
    UserOnly(
      op: "review", args: { ["session": .string($0), "reviewers": ["octocat"]] },
      refusal: "only you can request a review"),
    UserOnly(
      op: "decision-answer", args: { ["session": .string($0), "decision": "d1", "answer": "yes"] },
      refusal: "only you can answer a session's decisions"),
    UserOnly(
      op: "draft-post", args: { ["session": .string($0), "ref": "summary:1", "draft": 1] },
      refusal: "only you can post a reply"),
    UserOnly(op: "ack", args: { ["session": .string($0)] }, refusal: "sbd can't tell which session sent the request"),
    UserOnly(
      op: "resolve-note", args: { ["session": .string($0), "note": "n1", "by": "you"] },
      refusal: "Only you can resolve a to-do."),
    UserOnly(
      op: "manager", args: { _ in ["new": true, "text": "hello"] },
      refusal: "only you can start a conversation with a first message"),
    UserOnly(
      op: "manager", args: { _ in ["new": true, "mcp": ["github"]] },
      refusal: "only you can pick a new conversation's MCP servers"),
    UserOnly(
      op: "manager-mcp", args: { ["session": .string($0), "add": ["github"]] },
      refusal: "only you can add MCP servers"),
    UserOnly(
      op: "manager-mcp", args: { ["session": .string($0), "all": true] }, refusal: "only you can add MCP servers"),
    UserOnly(op: "auto-mode", args: { _ in ["autoMode": true] }, refusal: "only you can turn auto mode on or off"),
    UserOnly(
      op: "auto-remove", args: { _ in ["days": 5] }, refusal: "only you can change when Done sessions are removed"),
    UserOnly(op: "done-worktree", args: { _ in ["remove": false] }, refusal: "only you can change"),
    UserOnly(
      op: "manager-model", args: { _ in ["model": "sonnet"] }, refusal: "only you can change the Manager's model"),
    UserOnly(
      op: "operator-model", args: { _ in ["model": "haiku"] }, refusal: "only you can change the operator's model"),
    UserOnly(
      op: "profile", args: { _ in ["profile": ["name": "Mallory"]] }, refusal: "only you can change your profile"),
  ]

  private func work(_ sbd: Instance) throws -> SessionSummary {
    try decode(SessionSummary.self, sbd.sb("new", sbd.work, "--name", "work", "--json"))
  }

  /// A terminal's request that says it is the user's is still refused, and the app's request gets past the check.
  @Test(arguments: userOnly)
  func aTerminalIsNotTheUser(_ request: UserOnly) throws {
    let sbd = try Instance(besideApp: true)
    let s = try work(sbd)
    let args = request.args(s.id).merging(["by": "you", "insideClaude": false]) { $1 }

    let terminal = failure(sbd, request.op, args)
    let app = try sbd.appFailure(request.op, args)

    #expect(terminal.contains(request.refusal), "\(terminal)")
    #expect(!Self.callerRefusals.contains { app.contains($0) }, "\(app)")
  }

  /// Words that each of sbd's refusals of a sender use. The app's request of a `userOnly` op may fail on its
  /// arguments, but never with these.
  static let callerRefusals = [
    "only you can", "Only you can", "only the user can", "can't tell which session", "from the Switchboard app",
    "can't confirm that the app sent this",
  ]

  /// `rm` deletes a Manager conversation as `manager-end` does, so a terminal's `rm` of one is refused too.
  @Test func aTerminalCanNotRemoveAConversation() throws {
    let sbd = try Instance(besideApp: true)
    let manager = try sbd.appCall("manager", ["new": true])
    let id = try #require(manager["id"]?.string, "\(manager.text)")
    let args: [String: JSON] = ["session": .string(id), "by": "you", "insideClaude": false]

    let terminal = failure(sbd, "rm", args)

    #expect(terminal.contains("only you can end a conversation"), "\(terminal)")
    #expect(try sbd.get(id).id == id)
    let app = try sbd.appFailure("rm", args)
    #expect(!Self.callerRefusals.contains { app.contains($0) }, "\(app)")
  }

  /// A hook records only the events that an agent's hook sends. Every other kind is one that sbd records itself,
  /// such as an ack, so a hook of that kind is refused and records nothing.
  @Test(arguments: ["ack", "sent", "answered"])
  func aHookCanNotRecordAnEventThatSbdRecords(_ kind: String) throws {
    let sbd = try Instance(besideApp: true)
    let s = try work(sbd)
    let payload: JSON = ["hook_event_name": .string(kind), "session_id": .string(s.claudeSessionId)]

    let terminal = failure(sbd, "hook", ["session": .string(s.id), "payload": payload])

    #expect(terminal.contains("is not one"), "\(terminal)")
    #expect(try sbd.events(s.id, kind: kind).isEmpty)
  }

  /// A terminal's `choose` of Allow on a permission card is refused, and the app's answers the card.
  @Test func aTerminalCanNotChooseAllowOnACard() throws {
    let sbd = try Instance(besideApp: true)
    let s = try sbd.new(prompt: "perm touch x")
    _ = try sbd.waitFor(s.id, "the card") { !$0.cards.isEmpty }
    let args: [String: JSON] = ["session": .string(s.id), "option": "allow", "by": "you", "insideClaude": false]

    let terminal = failure(sbd, "choose", args)

    #expect(terminal.contains(InsideAgentAuthorTests.chooseRefusal), "\(terminal)")
    #expect(try sbd.cards().count == 1)
    _ = try sbd.appCall("choose", args)
    try sbd.waitFor("the card to close") { try sbd.cards().isEmpty }
  }

  /// Issue 663: a terminal's pause of the Manager is Claude's, so sbd refuses it, and the app's pause goes through.
  @Test func aTerminalCanNotPauseTheManager() throws {
    let sbd = try Instance(besideApp: true)
    let manager = try sbd.appCall("manager", [:])
    let id = try #require(manager["id"]?.string, "\(manager.text)")
    try sbd.waitFor(id, "claude's pid") { $0.claudePid != nil }
    let args: [String: JSON] = ["session": .string(id), "by": "you", "insideClaude": false]

    let terminal = failure(sbd, "pause", args)

    #expect(terminal.contains("only the user can pause the Manager"), "\(terminal)")
    #expect(try sbd.get(id).pause == nil)
    let app = try sbd.appFailure("pause", args)
    #expect(app == "no error", "\(app)")
    #expect(try sbd.get(id).pause != nil)
  }

  /// Issue 663: a pane's `sb ack` of its own session is refused with CLAUDECODE and SB_SESSION_ID unset, both in
  /// the pane and from a process that leaves the pane's process tree for launchd.
  @Test(arguments: [false, true])
  func aSessionCanNotAcknowledgeItselfWithItsVariablesUnset(_ escapes: Bool) throws {
    let sbd = try Instance(besideApp: true)
    let s = try work(sbd)
    try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
    let ack = "env -u CLAUDECODE -u SB_SESSION_ID '\(Instance.bin)/sb' ack \(s.id)"
    // The subshell exits at once, so launchd adopts the backgrounded sb before it connects.
    // The script waits for the backgrounded sb to finish, because a loaded Mac can take seconds to answer it.
    let command =
      escapes
      ? "( sleep 1; { \(ack) >\"$SB_HOME/escaped.out\" 2>&1; touch \"$SB_HOME/escaped.done\"; } & ); "
        + "for i in $(seq 300); do [ -e \"$SB_HOME/escaped.done\" ] && break; sleep 0.1; done; "
        + "cat \"$SB_HOME/escaped.out\""
      : ack
    try sbd.writeScript("ack", command)

    try sbd.appCall("send", ["session": .string(s.id), "text": "run ack"])
    let r = try sbd.scriptResult("ack")

    #expect(r.stdout.contains("acknowledge itself") || r.stderr.contains("acknowledge itself"), "\(r)")
    // In the pane, sbd places the client as the session, so the refusal names the session and not an unplaced
    // sender.
    if !escapes { #expect(!r.stderr.contains("can't tell which session"), "\(r)") }
    #expect(try sbd.events(s.id, kind: "ack").isEmpty)
  }

  /// The user decided that a placed session may acknowledge another session's item: a Manager conversation's pane,
  /// with CLAUDECODE and SB_SESSION_ID unset, still acks a work session, because sbd places the pane's client.
  @Test func aManagerConversationsPaneCanAcknowledgeAnotherSession() throws {
    let sbd = try Instance(besideApp: true)
    let kid = try needsYouSession(sbd, name: "kid")
    let manager = try sbd.appCall("manager", [:])
    let id = try #require(manager["id"]?.string, "\(manager.text)")
    try sbd.waitFor(id, "claude's pid") { $0.claudePid != nil }
    try sbd.writeScript("ack", "env -u CLAUDECODE -u SB_SESSION_ID '\(Instance.bin)/sb' ack \(kid.id)")

    try sbd.appCall("send", ["session": .string(id), "text": "run ack"])
    let r = try sbd.scriptResult("ack")

    #expect(r.status == 0, "\(r)")
    #expect(try sbd.get(kid.id).acknowledged == true)
  }

  /// A terminal's confirmed project send names no `from`, so sbd can't open a card for a session and refuses it.
  @Test func aTerminalsConfirmedProjectSendIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let a = try sbd.new(name: "alpha")
    let g = try sbd.appAddGroup("Flags", sessions: [a.id])
    let args: [String: JSON] = [
      "group": .string(g.id), "text": "Rebase on main.", "confirmed": true, "targets": [.string(a.id)],
      "by": "you", "insideClaude": false,
    ]

    let terminal = failure(sbd, "send-group", args)

    #expect(terminal.contains("sbd can't tell which session sent the project message"), "\(terminal)")
    #expect(try sent(sbd, a.id).isEmpty)
  }

  /// Issue 662: a script card's Allow from a terminal is refused, and the app's Allow stores the script.
  @Test func onlyTheAppAllowsAScript() throws {
    let sbd = try Instance(besideApp: true)
    let s = try work(sbd)
    try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
    try sbd.writeScript(
      "propose", "'\(Instance.bin)/sb' schedule \(s.id) --every 1h --script 'echo from-the-card'")
    try sbd.appCall("send", ["session": .string(s.id), "text": "run propose"])
    _ = try sbd.scriptResult("propose")
    let card = try sbd.waitFor(
      "the script card", fetch: { try sbd.client.session(s.id).cards.first { $0.kind == .script } },
      until: { _ in true })
    let allow: [String: JSON] = ["session": .string(s.id), "card": .number(Double(card.id)), "behavior": "allow"]

    let terminal = try sbd.run("allow", s.id, "--card", String(card.id))
    let scripts = { (try sbd.client.session(s.id).schedules ?? []).filter { $0.runner == .script } }

    #expect(terminal.status != 0, "\(terminal.stdout)")
    #expect(terminal.stderr.contains("only you can answer a card"), "\(terminal.stderr)")
    #expect(try scripts().isEmpty)
    try sbd.appCall("answer", allow)
    #expect(try scripts().map(\.prompt) == ["echo from-the-card"])
  }

  /// Issue 691: a script run's `sb send` comes from the run's session, and a send from a process that leaves the
  /// run names no session and is Claude's.
  @Test func aScriptRunsSendIsTheSessions() throws {
    let sbd = try Instance(besideApp: true)
    let s = try work(sbd)
    let target = try decode(SessionSummary.self, sbd.sb("new", sbd.work, "--name", "target", "--json"))
    let sb = "'\(Instance.bin)/sb'"
    let command =
      "\(sb) send \(target.id) from-the-run; ( sleep 1; \(sb) send \(target.id) from-the-escape & ); sleep 3"
    let made = try sbd.appCall(
      "schedule",
      ["session": .string(s.id), "every": "1h", "prompt": .string(command), "runner": "script", "by": "you"])
    let id = try #require(made["schedule"]?["id"]?.string)

    try sbd.sb("schedule", "run", id)
    let sent = try sbd.waitFor(
      "both sends", fetch: { try sbd.events(target.id, kind: "sent") }, until: { $0.count >= 2 })

    let run = try #require(sent.first { $0.data["text"]?.string == "from-the-run" })
    let escape = try #require(sent.first { $0.data["text"]?.string == "from-the-escape" })
    #expect(run.data["from"]?.string == s.id, "\(run.data.text)")
    #expect(run.data["by"]?.string == "claude", "\(run.data.text)")
    #expect(escape.data["from"] == nil, "\(escape.data.text)")
    #expect(escape.data["by"]?.string == "claude", "\(escape.data.text)")
  }
}
