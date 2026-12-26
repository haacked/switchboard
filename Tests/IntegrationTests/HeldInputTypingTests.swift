import Foundation
import SwitchboardCore
import Testing

/// Every line of a test's held text holds this word, so a search for it finds any line that arrived.
private let token = "zqheld"

/// Held text with a new line. In a dialog of the stub, that new line would press Enter and answer the dialog, so a
/// leaked text can't go unseen.
private let heldText = "\(token) one\n\(token) two"

extension Instance {
  fileprivate func typeHeldArgs(
    _ id: String, _ text: String, launch: Int64? = nil, expires: Int64 = nowMs() + 10 * 60_000
  ) -> [String: JSON] {
    var args: [String: JSON] = ["session": .string(id), "text": .string(text), "expires": .number(Double(expires))]
    if let launch { args["launch"] = .number(Double(launch)) }
    return args
  }

  /// Sends `type-held` as the app does. The text expires in 10 minutes, so that an expiry never hides another reason.
  fileprivate func typeHeld(
    _ id: String, _ text: String = heldText, launch: Int64? = nil, expires: Int64 = nowMs() + 10 * 60_000
  ) throws -> HeldText.Reply {
    try client.call("type-held", typeHeldArgs(id, text, launch: launch, expires: expires), as: HeldText.Reply.self)
  }

  /// Sends `type-held` until it answers anything but `wait`, with the launch of the first `wait`, as the app does.
  fileprivate func typeHeldWhenReady(_ id: String, _ text: String) throws -> HeldText.Reply {
    var launch: Int64?
    var last: HeldText.Reply?
    try waitFor("type-held to stop waiting", timeout: 30) {
      let reply = try typeHeld(id, text, launch: launch)
      last = reply
      launch = launch ?? reply.launch
      return reply.outcome != .wait
    }
    return try #require(last)
  }

  /// Waits until sbd would type into the session's prompt box. An empty text is proven like any other and types
  /// nothing, so what a test changes next is the only reason for a refusal or a wait.
  fileprivate func waitUntilReady(_ id: String) throws {
    let reply = try typeHeldWhenReady(id, "")
    try #require(reply.outcome == .typed, "\(reply)")
  }

  /// A session whose first turn ended and whose empty prompt box takes held text.
  fileprivate func readySession() throws -> SessionSummary {
    let s = try liveIdle()
    try waitUntilReady(s.id)
    return s
  }

  fileprivate func expectNoToken(_ text: String, _ place: String) {
    #expect(!text.contains(token), "\(place) holds the text: \(text)")
  }

  /// Checks that no event and no line of sbd's log holds the text.
  fileprivate func expectUnlogged() throws {
    expectNoToken(try allEvents().map(\.data.text).joined(separator: "\n"), "an event")
    expectNoToken(try String(contentsOfFile: home.log, encoding: .utf8), "sbd's log")
  }

  fileprivate func expectRefused(_ reply: HeldText.Reply) throws {
    #expect(reply.outcome == .refused, "\(reply)")
    #expect(reply.reason?.isEmpty == false)
    expectNoToken(reply.reason ?? "", "the reason")
    try expectUnlogged()
  }

  /// The reply names a time between the request and the answer, so the app can tell which list of sessions is newer.
  /// It also names the session's launch and claude, which the app's next request and its replay of keys depend on.
  fileprivate func expectTyped(_ reply: HeldText.Reply, _ id: String, askedAt: Int64) throws {
    let at = try #require(reply.at, "\(reply)")
    let launch = try #require(try launchEvents(id, after: 0).last).t
    let pid = try #require(try get(id).claudePid)
    #expect(reply == HeldText.Reply(outcome: .typed, launch: launch, reason: nil, at: at, pid: pid))
    #expect((askedAt...nowMs()).contains(at), "\(reply) asked at \(askedAt)")
  }

  fileprivate func expectWait(_ reply: HeldText.Reply) throws {
    #expect(reply.outcome == .wait, "\(reply)")
    #expect(reply.launch != nil)
    try expectUnlogged()
  }

  /// Checks that no byte of the held text reached the pane. The stub logs only whole lines, so an empty log proves
  /// nothing. Text that arrived earlier would come before the line that this types, in one prompt or as prompts of
  /// its own. The stub's prompt box must show or be about to show.
  fileprivate func expectNoHeldByte(_ id: String) throws {
    try waitFor("the empty prompt box") { try promptIsEmpty(id) }
    let mark = try lastEventId(id)
    let typed = "typed after the held text"

    try type(id, typed)

    try waitFor(id, "the reply to the typed line") { $0.lastReply == "Done: \(typed)" }
    #expect(try promptsSince(id, after: mark) == [typed])
    #expect(stubInputCount(token) == 0, "\(stubInput())")
    expectNoToken(try screen(id), "the screen")
    try expectUnlogged()
  }

  /// Sends `type-held` on a thread of its own, through the client's socket, so that sbd takes it from the app.
  fileprivate func startTypeHeld(_ id: String, _ text: String = heldText, expires: Int64 = nowMs() + 10 * 60_000)
    throws -> HeldLine
  {
    try HeldLine(Instance.requestLine("type-held", typeHeldArgs(id, text, expires: expires)), to: client.home.socket)
  }

  /// Starts a `type-held` that passes its first check and then waits at `gate`. A request that failed that check
  /// would have answered within the second. At `hold-insert`, it has also read the screen and passed its second check.
  fileprivate func typeHeldAtTheGate(
    _ id: String, _ gate: String = "hold-paste", text: String = heldText, expires: Int64 = nowMs() + 10 * 60_000
  ) throws -> HeldLine {
    hold(gate)
    let request = try startTypeHeld(id, text, expires: expires)
    usleep(1_000_000)
    try #require(!request.answered, "type-held answered before the gate opened")
    return request
  }

  fileprivate func heldReply(_ request: HeldLine) throws -> HeldText.Reply {
    let answer = try #require(request.wait(20), "type-held gave no answer")
    return try JSONCoding.convert(try #require(answer["result"], "\(answer.text)"), to: HeldText.Reply.self)
  }

  fileprivate func tmux(_ id: String, _ args: [String]) throws {
    let t = try client.terminals(id)
    let r = try runCommand(t.tmux, ["-S", t.socket] + args)
    guard r.status == 0 else { throw TestError(description: "tmux \(args.first ?? ""): \(r.stderr)") }
  }

  /// Makes a file in the stub's `SB_HOME` that changes what the stub does.
  fileprivate func stubFlag(_ name: String) {
    FileManager.default.createFile(atPath: "\(home.path)/\(name)", contents: nil)
  }

  /// The item that the cursor of the stub's unknown dialog is on. `highlighted` reads only dialogs that sbd knows.
  fileprivate func unknownDialogItem(_ id: String) throws -> String? {
    ClaudeScreen.highlighted(try screen(id).components(separatedBy: "\n"))
  }
}

/// `type-held`, which types text that the app held for a stopped session once claude's empty prompt box shows. It
/// never presses Enter. In every other case it answers `wait` or `refused` and types nothing.
@Suite(.blocking(timeLimit: .seconds(120))) struct HeldInputTypingTests {
  // MARK: Typed

  /// The text, and the prompt that claude gets for it. Without its ESC, `ESC[201~` no longer ends the paste.
  static let texts: [(String, String)] = [
    ("\(token) one", "\(token) one"),
    ("\(token) one\n\(token) two\n\(token) three", "\(token) one\n\(token) two\n\(token) three"),
    ("\(token) a\u{1B}[201~b", "\(token) a[201~b"),
  ]

  @Test(arguments: texts)
  func anEmptyBoxGetsTheTextWithoutEnter(_ text: String, _ prompt: String) throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)

    let asked = nowMs()
    let reply = try sbd.typeHeld(s.id, text)

    try sbd.expectTyped(reply, s.id, askedAt: asked)
    let screen = try sbd.screen(s.id)
    for line in prompt.components(separatedBy: "\n") { #expect(screen.contains(line), "\(screen)") }
    usleep(1_000_000)
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty, "type-held pressed Enter")
    try sbd.expectUnlogged()

    try sbd.press(s.id, "Enter")

    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == [prompt])
  }

  @Test func anEmptyTextAnswersTypedAndLeavesTheBoxEmpty() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()

    let asked = nowMs()
    let reply = try sbd.typeHeld(s.id, "")

    try sbd.expectTyped(reply, s.id, askedAt: asked)
    #expect(try sbd.promptIsEmpty(s.id))
    try sbd.expectNoHeldByte(s.id)
    #expect(sbd.stubInputCount("[200~") == 0, "sbd pasted an empty text")
  }

  /// The app's own order: the first key opens the session, and the app asks until sbd stops answering `wait`.
  @Test func textHeldWhileClaudeStartsLandsOnceThePromptShows() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    try sbd.stop(s.id)
    let mark = try sbd.lastEventId(s.id)
    try sbd.sb("open", s.id)

    let reply = try sbd.typeHeldWhenReady(s.id, heldText)

    #expect(reply.outcome == .typed, "\(reply)")
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty)
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == [heldText])
  }

  /// New Task returns while the chat's claude still exits. The stub exits 4 s after SIGTERM, which is
  /// within `stopWaitSeconds`.
  @Test func textHeldRightAfterNewTaskLandsInTheFreshConversation() throws {
    let sbd = try Instance()
    let chat = try OperatorChatTests().openChat(sbd)
    try sbd.waitFor(chat.id, "the chat's claude") { $0.live }
    try sbd.sb("operator", "linger 4")
    let before = try sbd.waitFor(chat.id, "the chat's reply", timeout: 30) {
      $0.lastReply == "I'll linger 4 s when I stop."
    }
    let mark = try sbd.lastEventId(chat.id)
    try sbd.sb("operator", "clear")
    try sbd.waitFor("the chat's stop") {
      try sbd.advanceClock(1000)
      return try !sbd.get(chat.id).live
    }
    try #require(try sbd.get(chat.id).claudePid != nil, "claude exited before the open")

    try sbd.sb("open", chat.id)
    let reply = try sbd.typeHeldWhenReady(chat.id, heldText)

    #expect(reply.outcome == .typed, "\(reply)")
    #expect(try sbd.launchEvents(chat.id, after: mark).count == 1)
    #expect(try sbd.get(chat.id).claudeSessionId != before.claudeSessionId)
    try sbd.press(chat.id, "Enter")
    #expect(try sbd.waitForPrompts(chat.id, after: mark, count: 1) == [heldText])
  }

  // MARK: Dialogs that sbd knows

  /// The stub highlights "No, exit" first. A new line would exit claude.
  @Test func theTrustDialogGetsNoText() throws {
    let trust = TrustTests()
    let sbd = try trust.instance()
    let s = try sbd.new()
    let pid = try sbd.waitForClaudePid(s.id)
    try sbd.waitFor("the trust dialog") { try sbd.highlighted(s.id) == "No, exit" }

    let atOnce = try sbd.typeHeld(s.id)
    try trust.waitForTrustCard(sbd, s.id)
    let withTheCard = try sbd.typeHeld(s.id)

    try sbd.expectRefused(atOnce)
    try sbd.expectRefused(withTheCard)
    #expect(try sbd.highlighted(s.id) == "No, exit")
    #expect(try sbd.get(s.id).claudePid == pid)
    _ = try trust.answer(sbd, "allow", s.id)
    try sbd.expectNoHeldByte(s.id)
  }

  /// Enter on the dialog for one server rejects it. The stub logs each key that the dialog reads.
  @Test(arguments: [["solo"], ProjectServersTests.three])
  func theServersDialogGetsNoText(_ servers: [String]) throws {
    let dialogs = ProjectServersTests()
    let sbd = try dialogs.instance(servers)
    let (id, card) = try dialogs.stopped(sbd)

    let reply = try sbd.typeHeld(id)

    try sbd.expectRefused(reply)
    #expect(try sbd.get(id).cards == [card])
    #expect(dialogs.file(sbd, "servers-keys") == nil)
    #expect(dialogs.file(sbd, "servers-answer") == nil)
  }

  /// The prompt that opens the dialog, the item that the stub highlights first, and what the reply to that item holds.
  static let turnDialogs = [("perm echo hi", "1. Yes", "Ran echo hi"), ("pick fruit", "1. apple", "Picked:")]

  @Test(arguments: turnDialogs)
  func aPermissionOrQuestionDialogGetsNoText(_ prompt: String, _ item: String, _ answer: String) throws {
    let sbd = try Instance()
    let s = try sbd.new(prompt: prompt)
    let pid = try sbd.waitForClaudePid(s.id)
    try sbd.waitFor(s.id, "the card") { !$0.cards.isEmpty }
    try sbd.waitFor("the dialog") { try sbd.highlighted(s.id) == item }

    let reply = try sbd.typeHeld(s.id)

    try sbd.expectRefused(reply)
    usleep(500_000)
    #expect(try sbd.highlighted(s.id) == item)
    #expect(try sbd.get(s.id).claudePid == pid)
    // The dialog would add a typed character to the answer, and an ESC would refuse the call.
    try sbd.press(s.id, "Enter")
    try sbd.waitFor(s.id, "the reply to the first item") { $0.lastReply?.hasPrefix(answer) == true }
    try sbd.expectNoHeldByte(s.id)
  }

  /// A session that didn't move gets no account card, so only the screen protects its dialog. `open` resumes the
  /// session, because a message in flight would make sbd wait whatever the screen shows.
  @Test(arguments: [true, false])
  func theAccountDialogGetsNoText(moved: Bool) throws {
    let accounts = AccountDialogTests()
    let sbd = try accounts.instance()
    let s = try sbd.liveIdle(prompt: "first")
    try sbd.stop(s.id)
    if moved { try sbd.sb("account", "move", "--json", "B", "--session", s.id) }
    try sbd.sb("open", s.id)
    let pid = try sbd.waitForClaudePid(s.id)
    try sbd.waitFor("the account dialog") { try accounts.highlightedItem(sbd, s.id) == AccountDialogTests.copyItem }

    let atOnce = try sbd.typeHeld(s.id)
    if moved {
      try accounts.waitForAccountCard(sbd, s.id)
    } else {
      // The settle time after SessionStart must not be what stops the text.
      Thread.sleep(forTimeInterval: Instance.pasteSettleSeconds + 1)
      try #require(try sbd.get(s.id).cards.isEmpty)
    }
    let settled = try sbd.typeHeld(s.id)

    try sbd.expectRefused(atOnce)
    try sbd.expectRefused(settled)
    usleep(500_000)
    #expect(try accounts.highlightedItem(sbd, s.id) == AccountDialogTests.copyItem)
    #expect(try sbd.get(s.id).claudePid == pid)
    #expect(try sbd.get(s.id).claudeSessionId == s.claudeSessionId, "the text picked Copy")
    try sbd.press(s.id, "Enter")
    try sbd.waitFor(s.id, "the forked conversation") { $0.claudeSessionId != s.claudeSessionId }
    try sbd.expectNoHeldByte(s.id)
  }

  // MARK: A dialog that sbd does not know

  /// Both forms pass every check of sbd's state, and `under-box` also shows an empty prompt box.
  @Test(arguments: ["alone", "under-box"])
  func anUnknownDialogGetsNoText(_ form: String) throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    try sbd.stop(s.id)
    try form.write(toFile: "\(sbd.home.path)/ask-unknown", atomically: true, encoding: .utf8)
    try sbd.sb("open", s.id)
    let pid = try sbd.waitForClaudePid(s.id)
    try sbd.waitFor("the unknown dialog") { try sbd.unknownDialogItem(s.id) == "Try it" }
    Thread.sleep(forTimeInterval: Instance.pasteSettleSeconds + 1)
    try #require(try sbd.promptIsEmpty(s.id) == (form == "under-box"))

    for _ in 0..<3 { try sbd.expectWait(try sbd.typeHeld(s.id)) }

    usleep(500_000)
    #expect(try sbd.unknownDialogItem(s.id) == "Try it")
    #expect(try sbd.get(s.id).claudePid == pid)
    try sbd.press(s.id, "Enter")
    try sbd.waitFor("the dialog to close") { try !sbd.screen(s.id).contains("Try the new renderer?") }
    // The dialog alone made sbd wait.
    try sbd.waitUntilReady(s.id)
    try sbd.expectNoHeldByte(s.id)
  }

  // MARK: Before claude's prompt

  @Test func theLoginShellGetsNoText() throws {
    let sbd = try Instance(shell: Instance.slowShell)
    try sbd.startSlowShells()
    let s = try sbd.readySession()
    try sbd.stop(s.id)
    try sbd.holdSlowShells()
    try sbd.sb("open", s.id)

    for _ in 0..<3 { try sbd.expectWait(try sbd.typeHeld(s.id)) }

    try #require(try sbd.get(s.id).claudePid == nil, "the shell started claude too early")
    sbd.expectNoToken(try sbd.screen(s.id), "the shell's screen")
    try sbd.startSlowShells()
    try sbd.waitUntilReady(s.id)
    try sbd.expectNoHeldByte(s.id)
  }

  @Test func aClaudeBeforeItsSessionStartGetsNoText() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    try sbd.stop(s.id)
    sbd.hold("hold-start")
    try sbd.sb("open", s.id)
    _ = try sbd.waitForClaudePid(s.id)

    for _ in 0..<3 { try sbd.expectWait(try sbd.typeHeld(s.id)) }

    sbd.expectNoToken(try sbd.screen(s.id), "the screen before SessionStart")
    try sbd.release("hold-start")
    try sbd.waitUntilReady(s.id)
    try sbd.expectNoHeldByte(s.id)
  }

  // MARK: Refused

  @Test func aDraftInTheBoxStaysAsTheUserTypedIt() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    try sbd.typeDraft(s.id, "half a thought")
    try sbd.waitFor("the draft in the box") { try !sbd.promptIsEmpty(s.id) }
    let mark = try sbd.lastEventId(s.id)

    let reply = try sbd.typeHeld(s.id)

    try sbd.expectRefused(reply)
    sbd.expectNoToken(try sbd.screen(s.id), "the screen")
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == ["half a thought"])
    try sbd.expectNoHeldByte(s.id)
  }

  @Test func aCodexSessionGetsNoText() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.idleCodex(try sbd.makeRepo())

    let reply = try sbd.typeHeld(s.id)

    try sbd.expectRefused(reply)
    let typed = "typed after the held text"
    try sbd.type(s.id, typed)
    try sbd.waitFor(s.id, "the reply to the typed line") { $0.lastReply == "Done: \(typed)" }
    #expect(sbd.codexInputCount(token) == 0)
    sbd.expectNoToken(try sbd.screen(s.id), "the screen")
    try sbd.expectUnlogged()
  }

  @Test func textHeldForAnEarlierLaunchIsRefused() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let first = try #require(try sbd.launchEvents(s.id, after: 0).last).t
    try #require(try sbd.typeHeld(s.id, "", launch: first).outcome == .typed)
    try sbd.stop(s.id)
    try sbd.sb("open", s.id)
    try sbd.waitUntilReady(s.id)
    let second = try #require(try sbd.launchEvents(s.id, after: 0).last).t
    try #require(second != first)

    let reply = try sbd.typeHeld(s.id, launch: first)

    try sbd.expectRefused(reply)
    #expect(try sbd.typeHeld(s.id, "", launch: second).outcome == .typed)
    try sbd.expectNoHeldByte(s.id)
  }

  @Test func aStoppedClaudeIsRefusedAndNotStarted() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    try sbd.stop(s.id)
    let mark = try sbd.lastEventId(s.id)

    let reply = try sbd.typeHeld(s.id)

    try sbd.expectRefused(reply)
    usleep(1_000_000)
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty, "type-held started claude")
    #expect(try sbd.get(s.id).claudePid == nil)
    try sbd.sb("open", s.id)
    try sbd.waitUntilReady(s.id)
    try sbd.expectNoHeldByte(s.id)
  }

  @Test func aPausedSessionIsRefusedAndStaysPaused() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    try sbd.pauseJSON(s.id)
    try sbd.waitForPausedExit(s.id)
    let mark = try sbd.lastEventId(s.id)

    let reply = try sbd.typeHeld(s.id)

    try sbd.expectRefused(reply)
    usleep(1_000_000)
    try sbd.expectStillPaused(s.id, after: mark)
    try sbd.sb("resume", s.id)
    // The resume starts a turn, and a running turn refuses the text.
    try sbd.waitFor("the end of the resume's turn") {
      try sbd.events(s.id, after: mark).contains { $0.kind == "Stop" }
    }
    try sbd.waitUntilReady(s.id)
    try sbd.expectNoHeldByte(s.id)
  }

  @Test func aRunningTurnGetsNoText() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)
    try sbd.sb("send", s.id, "slow held")
    try sbd.waitFor("the turn's tool call") {
      try sbd.events(s.id, after: mark).contains { $0.kind == "PreToolUse" }
    }

    let reply = try sbd.typeHeld(s.id)

    try sbd.expectRefused(reply)
    sbd.expectNoToken(try sbd.screen(s.id), "the screen during the turn")
    sbd.hold("report")
    try sbd.waitFor(s.id, "the turn's reply") { $0.lastReply == "Slept held s." }
    try sbd.expectNoHeldByte(s.id)
  }

  @Test func textThatExpiredIsRefused() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()

    let reply = try sbd.typeHeld(s.id, expires: nowMs() - 1)

    try sbd.expectRefused(reply)
    try sbd.expectNoHeldByte(s.id)
  }

  // MARK: A change between the two checks

  @Test func textThatExpiresAfterTheFirstCheckIsRefused() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let expires = nowMs() + 2_000
    let request = try sbd.typeHeldAtTheGate(s.id, expires: expires)
    while nowMs() <= expires { usleep(100_000) }

    try sbd.release("hold-paste")

    try sbd.expectRefused(try sbd.heldReply(request))
    try sbd.expectNoHeldByte(s.id)
  }

  @Test func aSessionStoppedAfterTheFirstCheckIsRefused() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let request = try sbd.typeHeldAtTheGate(s.id)
    try sbd.stop(s.id)

    try sbd.release("hold-paste")

    try sbd.expectRefused(try sbd.heldReply(request))
    try sbd.sb("open", s.id)
    try sbd.waitUntilReady(s.id)
    try sbd.expectNoHeldByte(s.id)
  }

  /// The request names no launch, so sbd must compare with the launch of its own first check. The new claude's box is
  /// empty and settled, so nothing else can stop the text.
  @Test func aNewLaunchAfterTheFirstCheckIsRefused() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let request = try sbd.typeHeldAtTheGate(s.id)
    try sbd.stop(s.id)
    try sbd.sb("open", s.id)
    try sbd.waitFor(s.id, "the new claude") { $0.live && $0.claudePid != nil }
    try sbd.waitFor("the new claude's empty box") { try sbd.promptIsEmpty(s.id) }
    Thread.sleep(forTimeInterval: Instance.pasteSettleSeconds + 1)

    try sbd.release("hold-paste")

    try sbd.expectRefused(try sbd.heldReply(request))
    try sbd.waitUntilReady(s.id)
    try sbd.expectNoHeldByte(s.id)
  }

  /// tmux loads the text before it pastes it, and claude can stop or start again meanwhile in the same pane. The
  /// request is past both checks and its screen read here.
  @Test(arguments: [true, false])
  func aStopOrANewLaunchWhileTmuxLoadsTheTextIsRefused(startsAgain: Bool) throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let request = try sbd.typeHeldAtTheGate(s.id, "hold-insert")
    try sbd.stop(s.id)
    if startsAgain {
      try sbd.sb("open", s.id)
      try sbd.waitFor(s.id, "the new claude") { $0.live && $0.claudePid != nil }
      try sbd.waitFor("the new claude's empty box") { try sbd.promptIsEmpty(s.id) }
      Thread.sleep(forTimeInterval: Instance.pasteSettleSeconds + 1)
    }

    try sbd.release("hold-insert")

    try sbd.expectRefused(try sbd.heldReply(request))
    if !startsAgain { try sbd.sb("open", s.id) }
    try sbd.waitUntilReady(s.id)
    try sbd.expectNoHeldByte(s.id)
  }

  /// sbd records a stop before claude exits, and tmux has the pane alive meanwhile. A `typed` reply would tell the
  /// app that claude takes keys.
  @Test func aClaudeThatSbdStoppedRightAfterThePasteGivesNoTypedReply() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    try sbd.sb("send", s.id, "linger 6")
    try sbd.waitFor(s.id, "the reply", timeout: 30) { $0.lastReply == "I'll linger 6 s when I stop." }
    try sbd.waitUntilReady(s.id)
    let text = "\(token) one"
    sbd.hold("hold-typed")
    let request = try sbd.startTypeHeld(s.id, text)
    try sbd.waitFor("the text in the box") { try sbd.screen(s.id).contains(text) }

    try sbd.sb("stop", s.id)
    try sbd.waitFor(s.id, "sbd to record the stop") { !$0.live }
    try #require(try sbd.get(s.id).claudePid != nil, "claude exited before the reply")
    try sbd.release("hold-typed")

    let answer = try #require(request.wait(20), "type-held gave no answer")
    #expect(answer["result"] == nil, "\(answer.text)")
    #expect(answer.text.contains("can't tell whether it typed the text"), "\(answer.text)")
    sbd.expectNoToken(answer.text, "the error")
  }

  /// The message is in flight from the moment that sbd accepts it, so the second check waits.
  @Test func aMessageSentAfterTheFirstCheckGoesFirst() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)
    let request = try sbd.typeHeldAtTheGate(s.id)
    try #require(try sbd.sb("send", s.id, "the message") == "pasted\n")

    try sbd.release("hold-paste")

    try sbd.expectWait(try sbd.heldReply(request))
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == ["the message"])
    try sbd.waitFor(s.id, "the message's reply") { $0.lastReply == "Done: the message" }
    try sbd.expectNoHeldByte(s.id)
  }

  /// A message's paste ends with Enter, which would submit the typed text with it.
  @Test func aMessageSentAfterThePasteWaitsBehindTheTypedText() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)
    let text = "\(token) one"
    sbd.hold("hold-typed")
    let request = try sbd.startTypeHeld(s.id, text)
    try sbd.waitFor("the text in the box") { try sbd.screen(s.id).contains(text) }
    try #require(try sbd.sb("send", s.id, "the message") == "pasted\n")
    usleep(500_000)
    try #require(!request.answered, "hold-typed let type-held answer")

    try sbd.release("hold-typed")

    #expect(try sbd.heldReply(request).outcome == .typed)
    try sbd.waitFor("sbd to hold the message") {
      try String(contentsOfFile: sbd.home.log, encoding: .utf8).contains("holds a message for \(s.id)")
    }
    // sbd tries the message again every 2 s.
    usleep(3_000_000)
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty, "the message submitted the typed text")
    #expect(sbd.stubInputCount("the message") == 0)
    try sbd.expectUnlogged()
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 2) == [text, "the message"])
  }

  /// The stub shows no typed text here, as a claude that is slow to draw it. The message's own check of the box then
  /// finds it empty.
  @Test func aMessageWaitsBehindTypedTextThatTheBoxNeverShowed() throws {
    let sbd = try Instance()
    sbd.stubFlag("no-echo")
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)
    let text = "\(token) one"

    #expect(try sbd.typeHeld(s.id, text).outcome == .typed)
    try #require(try sbd.promptIsEmpty(s.id))
    try #require(try sbd.sb("send", s.id, "the message") == "pasted\n")

    try sbd.waitFor("sbd to hold the message") {
      try String(contentsOfFile: sbd.home.log, encoding: .utf8).contains("holds a message for \(s.id)")
    }
    // sbd tries the message again every 2 s.
    usleep(3_000_000)
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty, "the message submitted the typed text")
    #expect(sbd.stubInputCount("the message") == 0)
    try sbd.expectUnlogged()
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 2) == [text, "the message"])
  }

  /// The box reads empty with white space in it, and the app then types the keys that followed without sbd. The
  /// stub's terminal would echo the paste's markers into the box, which would then read as a draft.
  @Test func aMessageWaitsBehindTypedWhiteSpace() throws {
    let sbd = try Instance()
    sbd.stubFlag("no-echo")
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)

    #expect(try sbd.typeHeld(s.id, "  ").outcome == .typed)
    try #require(try sbd.promptIsEmpty(s.id))
    try #require(try sbd.sb("send", s.id, "the message") == "pasted\n")

    try sbd.waitFor("sbd to hold the message") {
      try String(contentsOfFile: sbd.home.log, encoding: .utf8).contains("holds a message for \(s.id)")
    }
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty)
  }

  /// A request that pastes nothing says nothing about the text of the request before it.
  @Test func aRequestThatPastedNothingKeepsTheWaitForEarlierText() throws {
    let sbd = try Instance()
    sbd.stubFlag("no-echo")
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)
    #expect(try sbd.typeHeld(s.id, "  ").outcome == .typed)
    let request = try sbd.typeHeldAtTheGate(s.id, "hold-insert")
    try #require(try sbd.sb("send", s.id, "the message") == "pasted\n")

    try sbd.release("hold-insert")

    try sbd.expectWait(try sbd.heldReply(request))
    try sbd.waitFor("sbd to hold the message") {
      try String(contentsOfFile: sbd.home.log, encoding: .utf8).contains("holds a message for \(s.id)")
    }
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty)
  }

  /// claude can take the typed text as a prompt before sbd looks for it in the box. No hook says that a prompt came
  /// from the box, so the next message still waits, for at most `unseenHeldMs`.
  @Test func aMessageWaitsWhenClaudeTookTheTypedTextUnseen() throws {
    let sbd = try Instance()
    sbd.stubFlag("no-echo")
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)
    let text = "\(token) one"
    sbd.hold("hold-typed")
    let request = try sbd.startTypeHeld(s.id, text)
    try sbd.waitFor("the typed text to become a prompt") {
      try sbd.press(s.id, "Enter")
      return try sbd.promptsSince(s.id, after: mark) == [text]
    }

    try sbd.release("hold-typed")
    #expect(try sbd.heldReply(request).outcome == .typed)
    try sbd.waitFor(s.id, "the reply to the typed text") { $0.lastReply == "Done: \(text)" }
    try sbd.sb("send", s.id, "the message")

    try sbd.waitFor("sbd to hold the message") {
      try String(contentsOfFile: sbd.home.log, encoding: .utf8).contains("holds a message for \(s.id)")
    }
    #expect(try sbd.promptsSince(s.id, after: mark) == [text])
    #expect(sbd.stubInputCount("the message") == 0)
  }

  // MARK: The pane

  /// Without bracketed paste, tmux pastes each new line as a Return, which would send the lines before it.
  @Test(arguments: [(heldText, false), ("\(token) one", true)])
  func aPaneWithoutBracketedPasteGetsOnlyTextOfOneLine(_ text: String, typed: Bool) throws {
    let sbd = try Instance()
    sbd.stubFlag("no-bracketed-paste")
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)

    let reply = try sbd.typeHeld(s.id, text)

    guard typed else {
      try sbd.expectRefused(reply)
      return try sbd.expectNoHeldByte(s.id)
    }
    #expect(reply.outcome == .typed)
    usleep(1_000_000)
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty, "type-held pressed Enter")
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == [text])
  }

  /// sbd checks the process of the session's first pane, and tmux types into its active pane. The second pane here
  /// shows an empty prompt box with the cursor in it and keeps what it reads.
  @Test func aSecondPaneInTheClaudeSessionGetsNoText() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let read = "\(sbd.home.path)/second-pane-input"
    let rule = String(repeating: "─", count: 40)
    let script = "\(sbd.home.path)/second-pane"
    try """
    printf '\\033[?2004h%s\\n❯\\302\\240\\n%s\\033[1A\\033[3G' '\(rule)' '\(rule)'
    exec cat >'\(read)'

    """.write(toFile: script, atomically: true, encoding: .utf8)
    try sbd.tmux(s.id, ["split-window", "-t", "=\(try sbd.client.terminals(s.id).claude):", "sh '\(script)'"])
    try sbd.waitFor("the second pane's prompt box") { FileManager.default.fileExists(atPath: read) }
    try #require(try sbd.promptIsEmpty(s.id))

    for _ in 0..<3 { try sbd.expectWait(try sbd.typeHeld(s.id)) }

    #expect(try String(contentsOfFile: read, encoding: .utf8).isEmpty)
    #expect(sbd.stubInputCount(token) == 0, "\(sbd.stubInput())")
  }

  /// Another client can split the Claude session after sbd read its only pane. The new pane is then the active one,
  /// and it keeps what it reads.
  @Test func aPaneAddedAfterTheScreenReadGetsNoText() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)
    let text = "\(token) one"
    let read = "\(sbd.home.path)/second-pane-input"
    let session = "=\(try sbd.client.terminals(s.id).claude):"
    let asked = nowMs()
    let request = try sbd.typeHeldAtTheGate(s.id, "hold-insert", text: text)
    try sbd.tmux(s.id, ["split-window", "-t", session, "exec cat >'\(read)'"])
    try sbd.waitFor("the second pane") { FileManager.default.fileExists(atPath: read) }

    try sbd.release("hold-insert")

    try sbd.expectTyped(try sbd.heldReply(request), s.id, askedAt: asked)
    // The new pane's terminal would show the text, and its `cat` reads nothing before a new line.
    sbd.expectNoToken(try sbd.screen(s.id), "the new pane")
    try sbd.tmux(s.id, ["kill-pane", "-t", session])
    try sbd.waitFor("the text in claude's box") { try sbd.screen(s.id).contains(text) }
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == [text])
  }

  // MARK: The request

  /// What sbd answers to a request that it must refuse with an error, or "no error".
  private func failure(_ sbd: Instance, _ args: [String: JSON]) -> String {
    do {
      let result = try sbd.client.call("type-held", args)
      return "no error: \(result.text)"
    } catch {
      return "\(error)"
    }
  }

  @Test func aClientThatIsNotTheAppIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let s = try sbd.idleSession()
    // The app can type into this session, so only the sender stops the text.
    try sbd.waitFor("the app's request to be typed") {
      try sbd.appCall("type-held", sbd.typeHeldArgs(s.id, ""), as: HeldText.Reply.self).outcome == .typed
    }

    let message = failure(sbd, sbd.typeHeldArgs(s.id, heldText))

    #expect(message.contains(Instance.appOnlyRefusal), "\(message)")
    sbd.expectNoToken(message, "the error")
    try sbd.expectNoHeldByte(s.id)
  }

  @Test func aMissingOrMalformedArgumentIsAnErrorWithoutTheText() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let changes: [(String, JSON?)] = [
      ("session", nil), ("session", "no-such-session"), ("text", nil), ("text", [.string(heldText)]),
      ("expires", nil), ("expires", "soon"), ("launch", "first"),
    ]

    for (key, value) in changes {
      var args = sbd.typeHeldArgs(s.id, heldText)
      args[key] = value
      let message = failure(sbd, args)

      let label = "\(key) as \(value?.text ?? "nothing")"
      #expect(!message.hasPrefix("no error"), "\(label) gave \(message)")
      // sbd refuses an op that it doesn't know, too.
      #expect(!message.contains("unknown request"), "\(label) gave \(message)")
      sbd.expectNoToken(message, "the error for \(key)")
    }

    try sbd.expectNoHeldByte(s.id)
  }
}
