import Foundation
import SwitchboardCore
import Testing

/// Every line of a test's held text holds this word, so a search for it finds any line that arrived.
private let token = "zqheld"

/// Held text with a new line. In a dialog of the stub, that new line would press Enter and answer the dialog, so a
/// leaked text can't go unseen.
private let heldText = "\(token) one\n\(token) two"

extension Instance {
  /// The arguments of a `type-held` that types `text`, or that presses Delete `deletes` times when `text` is nil.
  /// `after` is the `typed` reply of an earlier request for the same prompt.
  fileprivate func typeHeldArgs(
    _ id: String, _ text: String?, deletes: Int? = nil, launch: Int64? = nil, after earlier: HeldText.Reply? = nil,
    fromQueue: Int64? = nil, expires: Int64 = nowMs() + 10 * 60_000
  ) -> [String: JSON] {
    var args: [String: JSON] = ["session": .string(id), "expires": .number(Double(expires))]
    if let text { args["text"] = .string(text) }
    if let deletes { args["deletes"] = .number(Double(deletes)) }
    if let launch = launch ?? earlier?.launch { args["launch"] = .number(Double(launch)) }
    if let pane = earlier?.pane { args["pane"] = .string(pane) }
    if let fromQueue { args["fromQueue"] = .number(Double(fromQueue)) }
    return args
  }

  /// Sends `type-held` as the app does. The text expires in 10 minutes, so that an expiry never hides another reason.
  fileprivate func typeHeld(
    _ id: String, _ text: String = heldText, launch: Int64? = nil, after earlier: HeldText.Reply? = nil,
    fromQueue: Int64? = nil, expires: Int64 = nowMs() + 10 * 60_000
  ) throws -> HeldText.Reply {
    try client.call(
      "type-held",
      typeHeldArgs(id, text, launch: launch, after: earlier, fromQueue: fromQueue, expires: expires),
      as: HeldText.Reply.self)
  }

  /// Sends `type-held` until it answers anything but `wait`, with the launch of the first `wait`, as the app does.
  /// `fromQueue` goes on each request that names no launch.
  fileprivate func typeHeldWhenReady(
    _ id: String, _ text: String, after earlier: HeldText.Reply? = nil, fromQueue: Int64? = nil
  ) throws -> HeldText.Reply {
    var launch: Int64?
    var last: HeldText.Reply?
    try waitFor("type-held to stop waiting", timeout: 30) {
      let reply = try typeHeld(
        id, text, launch: launch, after: earlier, fromQueue: launch == nil ? fromQueue : nil)
      last = reply
      #expect(reply.queued == nil, "only a start that still waits may set it: \(reply)")
      launch = launch ?? reply.launch
      return reply.outcome != .wait
    }
    return try #require(last)
  }

  /// Waits until sbd types into the session's prompt box, and sends what it typed as a prompt, so that the box is
  /// empty again. sbd then types into the box until a test changes something, so that change is the only reason for
  /// a refusal or a wait. `ask` sends one `type-held` for the text.
  fileprivate func waitUntilReady(_ id: String, ask: ((String) throws -> HeldText.Reply)? = nil) throws {
    let mark = try lastEventId(id)
    let probe = "ready"
    var reply: HeldText.Reply?
    try waitFor("type-held to stop waiting", timeout: 30) {
      reply = try ask?(probe) ?? typeHeld(id, probe)
      return reply?.outcome != .wait
    }
    try #require(reply?.outcome == .typed, "\(String(describing: reply))")
    try press(id, "Enter")
    try waitFor("the end of the turn that the typed text started") {
      try events(id, after: mark).contains { $0.kind == "Stop" }
    }
    try waitFor("the empty prompt box") { try promptIsEmpty(id) }
  }

  /// A session whose first turn ended and whose empty prompt box takes held text.
  fileprivate func readySession() throws -> SessionSummary {
    let s = try liveIdle()
    try waitUntilReady(s.id)
    return s
  }

  /// A ready session whose prompt box shows nothing of what it gets, as a claude that has not drawn the text yet.
  /// The stub reads the flag when it draws a box, so a turn follows it.
  fileprivate func readySessionWithoutEcho() throws -> SessionSummary {
    let s = try readySession()
    stubFlag("no-echo")
    let mark = try lastEventId(s.id)
    try type(s.id, "draw the box again")
    try waitFor("the end of the turn") { try events(s.id, after: mark).contains { $0.kind == "Stop" } }
    try waitFor("the empty prompt box") { try promptIsEmpty(s.id) }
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
    #expect(reply.queued == nil, "\(reply)")
    expectNoToken(reply.reason ?? "", "the reason")
    try expectUnlogged()
  }

  /// The reply names the session's launch and the pane's process, which the app's next request for the same prompt
  /// depends on.
  fileprivate func expectTyped(_ reply: HeldText.Reply, _ id: String) throws {
    let launch = try #require(try launchEvents(id, after: 0).last).t
    let pane = try tmux(id, ["list-panes", "-s", "-t", try claudeTarget(id), "-F", "#{pane_id} #{pane_pid}"])
    #expect(pane.contains("%"))
    #expect(reply == HeldText.Reply(outcome: .typed, launch: launch, reason: nil, pane: pane))
  }

  /// Checks that the session's message waits and that claude got no prompt since `mark`. sbd tries a message that
  /// waits again every 2 s.
  fileprivate func expectMessageWaits(_ id: String, after mark: Int64, tries seconds: UInt32 = 3) throws {
    try waitFor("sbd to hold the message") {
      try String(contentsOfFile: home.log, encoding: .utf8).contains("holds a message for \(id)")
    }
    sleep(seconds)
    #expect(try promptsSince(id, after: mark).isEmpty, "the message submitted the typed text")
    #expect(stubInputCount("the message") == 0)
    try expectUnlogged()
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
  fileprivate func startTypeHeld(
    _ id: String, _ text: String = heldText, after earlier: HeldText.Reply? = nil,
    expires: Int64 = nowMs() + 10 * 60_000
  ) throws -> HeldLine {
    try HeldLine(
      Instance.requestLine("type-held", typeHeldArgs(id, text, after: earlier, expires: expires)),
      to: client.home.socket)
  }

  /// Starts a `type-held` that passes its first check and then waits at `gate`. A request that failed that check
  /// would have answered within the second. At `hold-insert`, it has also given tmux the text, read the screen, and
  /// passed every check of sbd's own.
  fileprivate func typeHeldAtTheGate(
    _ id: String, _ gate: String = "hold-paste", text: String = heldText, after earlier: HeldText.Reply? = nil,
    expires: Int64 = nowMs() + 10 * 60_000
  ) throws -> HeldLine {
    hold(gate)
    let request = try startTypeHeld(id, text, after: earlier, expires: expires)
    usleep(1_000_000)
    try #require(!request.answered, "type-held answered before the gate opened")
    return request
  }

  fileprivate func heldReply(_ request: HeldLine) throws -> HeldText.Reply {
    let answer = try #require(request.wait(20), "type-held gave no answer")
    return try JSONCoding.convert(try #require(answer["result"], "\(answer.text)"), to: HeldText.Reply.self)
  }

  @discardableResult
  fileprivate func tmux(_ id: String, _ args: [String]) throws -> String {
    let t = try client.terminals(id)
    let r = try runCommand(t.tmux, ["-S", t.socket] + args)
    guard r.status == 0 else { throw TestError(description: "tmux \(args.first ?? ""): \(r.stderr)") }
    return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// The target of the tmux session that holds the session's Claude pane.
  fileprivate func claudeTarget(_ id: String) throws -> String { "=\(try client.terminals(id).claude):" }

  /// Adds a pane to the Claude pane's tmux session, which becomes its active pane. The pane shows a prompt box that
  /// holds `draft`, with the cursor in it and bracketed paste on, and writes what it reads to the returned file.
  fileprivate func splitWithAPromptBox(_ id: String, draft: String = "") throws -> String {
    let read = "\(home.path)/second-pane-input"
    let rule = String(repeating: "─", count: 40)
    let script = "\(home.path)/second-pane"
    try """
    printf '\\033[?2004h%s\\n❯\\302\\240\(draft)\\n%s\\033[1A\\033[\(3 + draft.count)G' '\(rule)' '\(rule)'
    exec cat >'\(read)'

    """.write(toFile: script, atomically: true, encoding: .utf8)
    try tmux(id, ["split-window", "-t", try claudeTarget(id), "sh '\(script)'"])
    try waitFor("the second pane's prompt box") { FileManager.default.fileExists(atPath: read) }
    return read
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

    let reply = try sbd.typeHeld(s.id, text)

    try sbd.expectTyped(reply, s.id)
    let screen = try sbd.screen(s.id)
    for line in prompt.components(separatedBy: "\n") { #expect(screen.contains(line), "\(screen)") }
    usleep(1_000_000)
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty, "type-held pressed Enter")
    try sbd.expectUnlogged()

    try sbd.press(s.id, "Enter")

    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == [prompt])
  }

  // MARK: The rest of the text

  /// The app sends what the user typed during a request in the next one, which names the pane and the launch of the
  /// reply. The prompt holds text then, and sbd adds to it.
  /// A `!` puts claude's box in bash mode, which the fixtures of `promptReading` cover. The stub's box only shows it.
  @Test(arguments: [("\(token) one", " \(token) two\n\(token) three"), ("!", "echo \(token)")])
  func theRestOfTheTextFollowsTheFirstPartInTheSamePrompt(_ start: String, _ rest: String) throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)
    let first = try sbd.typeHeld(s.id, start)
    try sbd.expectTyped(first, s.id)

    let second = try sbd.typeHeldWhenReady(s.id, rest, after: first)

    try sbd.expectTyped(second, s.id)
    usleep(1_000_000)
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty, "type-held pressed Enter")
    try sbd.expectUnlogged()
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == [start + rest])
  }

  /// White space reads as an empty box, and the stub's terminal echoes the paste's markers, so the box reads as a
  /// draft. Either way the rest follows it.
  @Test(arguments: [true, false])
  func textFollowsWhiteSpaceThatTheUserTypedFirst(echo: Bool) throws {
    let sbd = try Instance()
    let s = try echo ? sbd.readySession() : sbd.readySessionWithoutEcho()
    let mark = try sbd.lastEventId(s.id)
    let first = try sbd.typeHeld(s.id, "  ")
    try sbd.expectTyped(first, s.id)
    try #require(try sbd.promptIsEmpty(s.id) == !echo)

    let second = try sbd.typeHeldWhenReady(s.id, "\(token) one", after: first)

    try sbd.expectTyped(second, s.id)
    try sbd.press(s.id, "Enter")
    let prompts = try sbd.waitForPrompts(s.id, after: mark, count: 1)
    #expect(prompts.map { $0.trimmingCharacters(in: .whitespaces) } == ["\(token) one"])
  }

  /// Without bracketed paste, the stub's line holds only the typed characters, as claude's prompt does. So a Delete
  /// removes one of them.
  @Test func deletesRemoveTheEndOfWhatSbdTyped() throws {
    let sbd = try Instance()
    sbd.stubFlag("no-bracketed-paste")
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)
    let first = try sbd.typeHeld(s.id, "\(token) one")
    try sbd.expectTyped(first, s.id)

    let deleted = try sbd.client.call(
      "type-held", sbd.typeHeldArgs(s.id, nil, deletes: 3, after: first), as: HeldText.Reply.self)
    let second = try sbd.typeHeldWhenReady(s.id, "two", after: first)

    try sbd.expectTyped(deleted, s.id)
    try sbd.expectTyped(second, s.id)
    usleep(1_000_000)
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty, "type-held pressed Enter")
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == ["\(token) two"])
  }

  /// A shell that another client splits off becomes the active pane. The rest of the text was
  /// typed for claude's prompt, so neither pane gets it.
  @Test func aShellSplitOffBetweenTwoRequestsGetsNothing() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let first = try sbd.typeHeld(s.id, "first part")
    try sbd.expectTyped(first, s.id)
    let read = try sbd.splitWithAPromptBox(s.id, draft: "first part")

    for _ in 0..<3 {
      let reply = try sbd.typeHeld(s.id, after: first)
      #expect(reply.outcome != .typed, "\(reply)")
      try sbd.expectUnlogged()
    }

    #expect(try String(contentsOfFile: read, encoding: .utf8).isEmpty)
    sbd.expectNoToken(try sbd.screen(s.id), "the shell's pane")
    try sbd.tmux(s.id, ["kill-pane", "-t", try sbd.claudeTarget(s.id)])
    sbd.expectNoToken(try sbd.screen(s.id), "claude's pane")
    #expect(sbd.stubInputCount(token) == 0, "\(sbd.stubInput())")
  }

  /// A new claude in the same pane has another pid. Its empty box and its launch would take the text, so only the
  /// pane's process stops the rest of text that an earlier claude got.
  @Test func theRestOfTheTextIsRefusedForAnotherProcessInThePane() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let first = try sbd.typeHeld(s.id, "first part")
    try sbd.expectTyped(first, s.id)
    try sbd.stop(s.id)
    try sbd.sb("open", s.id)
    try sbd.waitUntilReady(s.id)
    let launch = try #require(try sbd.launchEvents(s.id, after: 0).last).t
    try #require(launch != first.launch)

    let reply = try sbd.typeHeld(s.id, launch: launch, after: first)

    try sbd.expectRefused(reply)
    try sbd.expectNoHeldByte(s.id)
  }

  /// A turn that another client starts can open a permission dialog between two requests.
  @Test func aPermissionDialogBetweenTwoRequestsGetsNothing() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let first = try sbd.typeHeld(s.id, "perm echo hi")
    try sbd.expectTyped(first, s.id)
    try sbd.press(s.id, "Enter")
    try sbd.waitFor(s.id, "the card") { !$0.cards.isEmpty }
    try sbd.waitFor("the dialog") { try sbd.highlighted(s.id) == "1. Yes" }

    let reply = try sbd.typeHeld(s.id, after: first)

    try sbd.expectRefused(reply)
    usleep(500_000)
    #expect(try sbd.highlighted(s.id) == "1. Yes")
    try sbd.press(s.id, "Enter")
    try sbd.waitFor(s.id, "the reply to the first item") { $0.lastReply?.hasPrefix("Ran echo hi") == true }
    try sbd.expectNoHeldByte(s.id)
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
    try sbd.stop(s.id)
    try sbd.sb("open", s.id)
    try sbd.waitUntilReady(s.id)
    let second = try #require(try sbd.launchEvents(s.id, after: 0).last).t
    try #require(second != first)

    let reply = try sbd.typeHeld(s.id, launch: first)

    try sbd.expectRefused(reply)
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

  /// The request is past the load of the text, its screen read,
  /// and every check of sbd's own here. claude can still stop or start again in the same pane before tmux types.
  /// tmux itself then finds another process in the pane, and types nothing.
  @Test(arguments: [true, false])
  func aStopOrANewLaunchRightBeforeTmuxTypesGetsNoText(startsAgain: Bool) throws {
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

    try sbd.expectWait(try sbd.heldReply(request))
    if !startsAgain { try sbd.sb("open", s.id) }
    try sbd.waitUntilReady(s.id)
    try sbd.expectNoHeldByte(s.id)
    #expect(try sbd.tmux(s.id, ["list-buffers"]).isEmpty, "tmux kept the text")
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
    try sbd.expectMessageWaits(s.id, after: mark)
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 2) == [text, "the message"])
  }

  /// The message waits because the box holds the first part, so the rest must not wait for the message. Both would
  /// wait until the text expires.
  @Test func theRestOfTheTextLandsWhileAMessageWaitsBehindTheFirstPart() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let mark = try sbd.lastEventId(s.id)
    let first = try sbd.typeHeld(s.id, "\(token) one")
    try sbd.expectTyped(first, s.id)
    try sbd.sb("send", s.id, "the message")
    try sbd.expectMessageWaits(s.id, after: mark, tries: 0)

    let second = try sbd.typeHeldWhenReady(s.id, " \(token) two", after: first)

    try sbd.expectTyped(second, s.id)
    try sbd.expectMessageWaits(s.id, after: mark)
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 2) == ["\(token) one \(token) two", "the message"])
  }

  /// The stub shows no typed text here, as a claude that is slow to draw it. The message's own check of the box then
  /// finds it empty.
  @Test func aMessageWaitsBehindTypedTextThatTheBoxNeverShowed() throws {
    let sbd = try Instance()
    let s = try sbd.readySessionWithoutEcho()
    let mark = try sbd.lastEventId(s.id)
    let text = "\(token) one"

    #expect(try sbd.typeHeld(s.id, text).outcome == .typed)
    try #require(try sbd.promptIsEmpty(s.id))
    try #require(try sbd.sb("send", s.id, "the message") == "pasted\n")

    try sbd.expectMessageWaits(s.id, after: mark)
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 2) == [text, "the message"])
  }

  /// The message's own read of the screen can show the draft of another pane. Only sbd's read of
  /// the pane that got the held text ends the wait for it.
  @Test func aDraftInAnotherPaneDoesNotEndTheWaitForTypedText() throws {
    let sbd = try Instance()
    let s = try sbd.readySessionWithoutEcho()
    let mark = try sbd.lastEventId(s.id)
    #expect(try sbd.typeHeld(s.id, "\(token) one").outcome == .typed)
    try #require(try sbd.promptIsEmpty(s.id))
    _ = try sbd.splitWithAPromptBox(s.id, draft: "a draft")
    try #require(try !sbd.promptIsEmpty(s.id))

    try sbd.sb("send", s.id, "the message")
    try sbd.expectMessageWaits(s.id, after: mark, tries: 0)
    try sbd.tmux(s.id, ["kill-pane", "-t", try sbd.claudeTarget(s.id)])
    try #require(try sbd.promptIsEmpty(s.id))

    try sbd.expectMessageWaits(s.id, after: mark, tries: 5)
  }

  /// The box reads empty with white space in it. The stub's terminal would echo the paste's markers into the box,
  /// which would then read as a draft.
  @Test func aMessageWaitsBehindTypedWhiteSpace() throws {
    let sbd = try Instance()
    let s = try sbd.readySessionWithoutEcho()
    let mark = try sbd.lastEventId(s.id)

    #expect(try sbd.typeHeld(s.id, "  ").outcome == .typed)
    try #require(try sbd.promptIsEmpty(s.id))
    try #require(try sbd.sb("send", s.id, "the message") == "pasted\n")

    try sbd.waitFor("sbd to hold the message") {
      try String(contentsOfFile: sbd.home.log, encoding: .utf8).contains("holds a message for \(s.id)")
    }
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty)
  }

  /// A request that reads its own text in the box ends the wait only when no earlier text can still be unseen. A
  /// mark of an earlier launch is no such text, so the message goes out once the typed text is sent.
  @Test func aMarkOfAnEarlierLaunchDoesNotKeepTheNextMarkAfterTheBoxShowedItsText() throws {
    let sbd = try Instance()
    let s = try sbd.readySessionWithoutEcho()
    #expect(try sbd.typeHeld(s.id, "\(token) one").outcome == .typed)
    try FileManager.default.removeItem(atPath: "\(sbd.home.path)/no-echo")
    try sbd.stop(s.id)
    try sbd.sb("open", s.id)
    let text = "\(token) two"
    #expect(try sbd.typeHeldWhenReady(s.id, text).outcome == .typed)
    let mark = try sbd.lastEventId(s.id)
    try sbd.press(s.id, "Enter")
    try sbd.waitFor(s.id, "the reply to the typed text") { $0.lastReply == "Done: \(text)" }

    try sbd.sb("send", s.id, "the message")

    // A mark that stayed would hold the message for `unseenHeldMs`, which is 30 s.
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 2, timeout: 8) == [text, "the message"])
  }

  /// White space that an earlier request typed never shows in the box, so its mark stays when a later request reads
  /// its own text there.
  @Test func aCurrentMarkStaysWhenALaterRequestReadsItsTextInTheBox() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let first = try sbd.typeHeld(s.id, "  ")
    #expect(first.outcome == .typed)
    let text = "\(token) one"
    #expect(try sbd.typeHeldWhenReady(s.id, text, after: first).outcome == .typed)
    try sbd.press(s.id, "Enter")
    try sbd.waitFor(s.id, "the reply to the typed text") { $0.lastReply?.contains(text) == true }
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("send", s.id, "the message")

    try sbd.waitFor("sbd to hold the message") {
      try String(contentsOfFile: sbd.home.log, encoding: .utf8).contains("holds a message for \(s.id)")
    }
    sleep(3)
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty)
  }

  /// A request that types nothing says nothing about the text of the request before it. Copy mode changes the pane
  /// after the request's read, so tmux types nothing.
  @Test func aRequestThatTypedNothingKeepsTheWaitForEarlierText() throws {
    let sbd = try Instance()
    let s = try sbd.readySessionWithoutEcho()
    let mark = try sbd.lastEventId(s.id)
    let first = try sbd.typeHeld(s.id, "  ")
    #expect(first.outcome == .typed)
    let request = try sbd.typeHeldAtTheGate(s.id, "hold-insert", after: first)
    try sbd.tmux(s.id, ["copy-mode", "-t", try sbd.claudeTarget(s.id)])

    try sbd.release("hold-insert")

    try sbd.expectWait(try sbd.heldReply(request))
    try sbd.tmux(s.id, ["send-keys", "-t", try sbd.claudeTarget(s.id), "-X", "cancel"])
    try sbd.sb("send", s.id, "the message")
    try sbd.expectMessageWaits(s.id, after: mark)
    #expect(sbd.stubInputCount(token) == 0, "\(sbd.stubInput())")
  }

  /// claude can take the typed text as a prompt before sbd looks for it in the box. No hook says that a prompt came
  /// from the box, so the next message still waits, for at most `unseenHeldMs`.
  @Test func aMessageWaitsWhenClaudeTookTheTypedTextUnseen() throws {
    let sbd = try Instance()
    let s = try sbd.readySessionWithoutEcho()
    let mark = try sbd.lastEventId(s.id)
    let text = "\(token) one"
    sbd.hold("hold-typed")
    var request = try sbd.startTypeHeld(s.id, text)
    try sbd.waitFor("the typed text to become a prompt") {
      // An Enter that lands while sbd checks the pane changes the pane, so sbd types nothing. The app asks again then.
      if request.answered {
        try #require(try sbd.heldReply(request).outcome == .wait)
        request = try sbd.startTypeHeld(s.id, text)
        return false
      }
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
    let read = try sbd.splitWithAPromptBox(s.id)
    try #require(try sbd.promptIsEmpty(s.id))

    for _ in 0..<3 { try sbd.expectWait(try sbd.typeHeld(s.id)) }

    #expect(try String(contentsOfFile: read, encoding: .utf8).isEmpty)
    #expect(sbd.stubInputCount(token) == 0, "\(sbd.stubInput())")
  }

  /// Another client can split the Claude session after sbd read
  /// its only pane. The new pane is then the active one. tmux finds that the session changed and types nothing, into
  /// either pane.
  @Test func aPaneAddedAfterTheScreenReadGetsNoText() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let text = "\(token) one"
    let read = "\(sbd.home.path)/second-pane-input"
    let request = try sbd.typeHeldAtTheGate(s.id, "hold-insert", text: text)
    try sbd.tmux(s.id, ["split-window", "-t", try sbd.claudeTarget(s.id), "exec cat >'\(read)'"])
    try sbd.waitFor("the second pane") { FileManager.default.fileExists(atPath: read) }

    try sbd.release("hold-insert")

    try sbd.expectWait(try sbd.heldReply(request))
    // The new pane's terminal would show the text, and its `cat` reads nothing before a new line.
    sbd.expectNoToken(try sbd.screen(s.id), "the new pane")
    try sbd.tmux(s.id, ["kill-pane", "-t", try sbd.claudeTarget(s.id)])
    try sbd.expectNoHeldByte(s.id)
  }

  /// Another tmux client can swap the panes of two sessions. sbd's list of processes then names each pane's process
  /// for the other session, and both panes show an empty prompt box. Each pane still names the tmux session that
  /// sbd started it in, so neither session's text is typed, during the swap or after a new list of processes.
  @Test(arguments: [true, false])
  func aPaneSwappedInFromAnotherSessionGetsNoText(duringARequest: Bool) throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let other = try sbd.readySession()
    let swap = ["swap-pane", "-d", "-s", try sbd.claudeTarget(s.id), "-t", try sbd.claudeTarget(other.id)]
    let pids = [s.id, other.id].map { id in { try sbd.get(id).claudePid } }
    let before = try pids.map { try $0() }
    if duringARequest {
      let request = try sbd.typeHeldAtTheGate(s.id)
      try sbd.tmux(s.id, swap)
      try sbd.release("hold-paste")
      try sbd.expectWait(try sbd.heldReply(request))
    } else {
      try sbd.tmux(s.id, swap)
    }
    try sbd.waitFor("sbd to list each pane's process for the other session", timeout: 20) {
      try pids.map { try $0() } == before.reversed()
    }

    for _ in 0..<3 {
      for id in [s.id, other.id] { try sbd.expectWait(try sbd.typeHeld(id)) }
    }

    #expect(sbd.stubInputCount(token) == 0, "\(sbd.stubInput())")
    try sbd.tmux(s.id, swap)
    try sbd.waitFor("sbd to list each session's own process", timeout: 20) { try pids.map { try $0() } == before }
    for id in [s.id, other.id] { try sbd.expectNoHeldByte(id) }
    #expect(try sbd.tmux(s.id, ["list-buffers"]).isEmpty, "tmux kept the text")
  }

  /// While another session's pane is swapped in, the screen is not this session's. So neither that pane's dialog
  /// nor its process, which differs from the one that got the first part, refuses the text. The request waits, and
  /// sbd types the text once the session's own pane is back.
  @Test(arguments: [false, true])
  func textWaitsWhateverAPaneSwappedInFromAnotherSessionShows(afterAFirstPart: Bool) throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let other = try sbd.readySession()
    var first: HeldText.Reply?
    if afterAFirstPart {
      first = try sbd.typeHeld(s.id, "first part")
      try sbd.expectTyped(try #require(first), s.id)
    } else {
      try sbd.expectTyped(try sbd.typeHeld(other.id, "perm echo hi"), other.id)
      try sbd.press(other.id, "Enter")
      try sbd.waitFor(other.id, "the card") { !$0.cards.isEmpty }
      try sbd.waitFor("the dialog") { try sbd.highlighted(other.id) == "1. Yes" }
    }
    let swap = ["swap-pane", "-d", "-s", try sbd.claudeTarget(s.id), "-t", try sbd.claudeTarget(other.id)]
    try sbd.tmux(s.id, swap)

    for _ in 0..<2 { try sbd.expectWait(try sbd.typeHeld(s.id, launch: first?.launch, after: first)) }

    #expect(sbd.stubInputCount(token) == 0, "\(sbd.stubInput())")
    try sbd.tmux(s.id, swap)
    try sbd.expectTyped(try sbd.typeHeldWhenReady(s.id, "\(token) rest", after: first), s.id)
    if !afterAFirstPart { #expect(try sbd.highlighted(other.id) == "1. Yes") }
  }

  /// Another tmux client can start claude again in the session's pane. sbd records no launch for that claude, so
  /// the launch of the held text is unchanged and the new claude's empty prompt box shows. The pane still names
  /// the process that sbd started, so the text waits.
  @Test func aClaudeThatAnotherClientStartedInThePaneGetsNoText() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let launch = try #require(try sbd.launchEvents(s.id, after: 0).last).t
    let pid = try sbd.get(s.id).claudePid
    let mark = try sbd.lastEventId(s.id)

    // sbd's launcher starts a conversation, and the stub refuses to start one that exists.
    let folder = "\(sbd.home.path)/sessions/\(s.id)"
    let launcher = try String(contentsOfFile: "\(folder)/claude.sh", encoding: .utf8)
    try #require(launcher.contains("--session-id"))
    try launcher.replacingOccurrences(of: "--session-id", with: "--resume")
      .write(toFile: "\(folder)/other.sh", atomically: true, encoding: .utf8)
    try sbd.tmux(s.id, ["respawn-pane", "-k", "-t", try sbd.claudeTarget(s.id), "sh '\(folder)/other.sh'"])

    try sbd.waitFor("the new claude's SessionStart", timeout: 20) {
      try sbd.events(s.id, after: mark).contains { $0.kind == "SessionStart" }
    }
    try sbd.waitFor("sbd to list the new claude", timeout: 20) {
      let now = try sbd.get(s.id)
      return now.live && now.claudePid != nil && now.claudePid != pid
    }
    try sbd.waitFor("the empty prompt box") { try sbd.promptIsEmpty(s.id) }
    try #require(try sbd.launchEvents(s.id, after: 0).last?.t == launch)
    for _ in 0..<4 {
      try sbd.expectWait(try sbd.typeHeld(s.id, launch: launch))
      sleep(1)
    }

    try sbd.expectNoHeldByte(s.id)
  }

  /// The pane keeps the name of its tmux session while sbd restarts, and a start by the new sbd sets it again.
  @Test(arguments: [true, false])
  func textIsTypedAfterSbdRestarts(claudeKeepsRunning: Bool) throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    if !claudeKeepsRunning { try sbd.stop(s.id) }
    sbd.stopSbd()
    try sbd.startSbd()
    if !claudeKeepsRunning { try sbd.sb("open", s.id) }

    let reply = try sbd.typeHeldWhenReady(s.id, "\(token) one")

    try sbd.expectTyped(reply, s.id)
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
    try sbd.waitUntilReady(s.id) { try sbd.appCall("type-held", sbd.typeHeldArgs(s.id, $0), as: HeldText.Reply.self) }

    let message = failure(sbd, sbd.typeHeldArgs(s.id, heldText))

    #expect(message.contains(Instance.appOnlyRefusal), "\(message)")
    sbd.expectNoToken(message, "the error")
    try sbd.expectNoHeldByte(s.id)
  }

  /// A request types text or presses Deletes, never both and never nothing. Deletes and a pane belong to a prompt
  /// that an earlier request typed into, so they need that request's pane and launch.
  @Test func aMissingOrMalformedArgumentIsAnErrorWithoutTheText() throws {
    let sbd = try Instance()
    let s = try sbd.readySession()
    let changes: [[String: JSON?]] =
      [
        ["session": nil], ["session": "no-such-session"], ["text": nil], ["text": [.string(heldText)]], ["text": ""],
        ["text": "\u{1B}"], ["expires": nil], ["expires": "soon"], ["launch": "first"],
        ["deletes": 2], ["text": nil, "deletes": 2], ["text": nil, "deletes": 2, "launch": 5],
        ["text": nil, "deletes": 2, "pane": "%0 1"], ["pane": "%0 1"], ["pane": 3, "launch": 5],
        ["fromQueue": "first"],
      ] + [0, -1, 201, 1.5, "two"].map { ["text": nil, "deletes": $0, "launch": 5, "pane": "%0 1"] }

    for change in changes {
      var args = sbd.typeHeldArgs(s.id, heldText)
      for (key, value) in change { args[key] = value }
      let message = failure(sbd, args)

      let label = change.map { "\($0) as \($1?.text ?? "nothing")" }.sorted().joined(separator: ", ")
      #expect(!message.hasPrefix("no error"), "\(label) gave \(message)")
      // sbd refuses an op that it doesn't know, too.
      #expect(!message.contains("unknown request"), "\(label) gave \(message)")
      sbd.expectNoToken(message, "the error for \(label)")
    }
    // Without its own check, an empty text fails later with the error that sbd can't tell whether it typed.
    #expect(failure(sbd, sbd.typeHeldArgs(s.id, "")).contains("needs text that is not empty"))

    try sbd.expectNoHeldByte(s.id)
  }

  // MARK: A start that waits behind the live cap

  /// The app opens a session when the user types into its stopped pane, and its list can be older than the queue.
  /// The user's own `sb open` still jumps the queue.
  @Test func aKeyLeavesTheQueueAsItIs() throws {
    let sbd = try Instance(config: ["liveCap": 1])
    let cap = LiveCapTests()
    _ = try cap.busySession(sbd, name: "busy", seconds: 60)
    let b = try sbd.new(prompt: "hello", name: "b")
    let c = try sbd.new(prompt: "hello", name: "c")
    let (first, second) = (cap.queuedReason(cap: 1), cap.queuedReason(cap: 1, place: "2nd"))
    _ = try sbd.waitFor(b.id, "b first in line") { $0.reason == first }
    _ = try sbd.waitFor(c.id, "c second in line") { $0.reason == second }

    _ = try sbd.client.call("open", ["session": .string(c.id), "keepsQueue": true])

    #expect(try sbd.get(b.id).reason == first)
    #expect(try sbd.get(c.id).reason == second)
    #expect(try sbd.liveIds("queued") == [b.id, c.id])
    try sbd.sb("open", c.id)
    _ = try sbd.waitFor(c.id, "c first in line after sb open") { $0.reason == first }
  }

  /// The session has no message, because the turn of a message would make sbd refuse the text.
  @Test func textHeldForAQueuedStartLandsUnsentOnceItRuns() throws {
    let sbd = try Instance(config: ["liveCap": 1])
    let cap = LiveCapTests()
    let s = try cap.stoppedSession(sbd, name: "held")
    let busy = try cap.busySession(sbd, name: "busy")
    try sbd.sb("open", s.id)
    try cap.waitForQueued(sbd, s.id, cap: 1)
    let mark = try sbd.lastEventId(s.id)

    let since = try #require(try sbd.get(s.id).queuedSince)
    #expect(try sbd.typeHeld(s.id) == HeldText.Reply(outcome: .wait, queued: since))
    try sbd.expectRefused(try sbd.typeHeld(s.id, fromQueue: since - 1))
    #expect(try sbd.get(s.id).claudePid == nil)
    try sbd.expectUnlogged()
    try sbd.sb("stop", busy.id)
    _ = try sbd.waitFor(s.id, "the queued start to run", timeout: 45) { $0.queued != true && $0.claudePid != nil }
    try sbd.expectRefused(try sbd.typeHeld(s.id, fromQueue: since - 1))
    let reply = try sbd.typeHeldWhenReady(s.id, heldText, fromQueue: since)

    try sbd.expectTyped(reply, s.id)
    let screen = try sbd.screen(s.id)
    for line in heldText.components(separatedBy: "\n") { #expect(screen.contains(line), "\(screen)") }
    usleep(1_000_000)
    #expect(try sbd.promptsSince(s.id, after: mark).isEmpty, "type-held pressed Enter")
    try sbd.expectUnlogged()
    try sbd.press(s.id, "Enter")
    #expect(try sbd.waitForPrompts(s.id, after: mark, count: 1) == [heldText])
  }
}
