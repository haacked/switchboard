import Foundation
import SwitchboardCore
import Testing

/// The Operator chat: one session of kind `operator-chat` named Operator in the Manager folder, which sbd
/// creates the first time `sb operator` asks for it. Only the user writes to it. sbd refuses every request that
/// would leave standing work on it, and hands a resuming wait that it sets to Follow-through, the background session.
@Suite(.blocking(timeLimit: .seconds(120))) struct OperatorChatTests {
  let conversationHelpers = ManagerConversationsTests()
  let operatorHelpers = OperatorTests()
  let handoff = OperatorHandoffTests()
  let reportHelpers = OperatorReportTests()
  let waits = WaitActionTests()
  let proposals = ScriptProposalTests()
  let liveCap = LiveCapTests()
  let models = ManagerModelTests()
  let lists = ConversationListTests()

  /// Runs `sb operator --json`, which opens the chat and creates it when none exists.
  func openChat(_ sbd: Instance) throws -> SessionSummary {
    try decode(SessionSummary.self, sbd.sb("operator", "--json"))
  }

  /// A chat whose turn for `text` has ended.
  func idleChat(_ sbd: Instance, _ text: String = "hello") throws -> SessionSummary {
    let chat = try openChat(sbd)
    try sbd.waitFor(chat.id, "the chat's claude") { $0.live }
    try sbd.sb("operator", text)
    return try sbd.waitFor(chat.id, "the chat's reply to \(text)", timeout: 30) { $0.lastReply == "Done: \(text)" }
  }

  func chats(_ sbd: Instance) throws -> [SessionSummary] {
    try sbd.client.call("ls", as: [SessionSummary].self).filter { $0.kind == .operatorChat }
  }

  // MARK: Creation and uniqueness

  @Test func operatorCreatesTheChatNamedOperatorInTheManagerFolderWithSwitchboardOnly() throws {
    let sbd = try Instance()

    let chat = try openChat(sbd)

    #expect(chat.kind == .operatorChat)
    #expect(chat.name == Manager.operatorChatName)
    #expect(chat.name == "Operator")
    #expect(chat.cwd == sbd.home.managerFolder)
    #expect(chat.mcp == [])
  }

  @Test func operatorOpensTheSameChatAfterThat() throws {
    let sbd = try Instance()
    let first = try openChat(sbd)
    try sbd.waitFor(first.id, "the chat's claude") { $0.live }

    let second = try openChat(sbd)

    #expect(second.id == first.id)
    #expect(try chats(sbd).map(\.id) == [first.id])
  }

  @Test func theOperatorChatRequestOpensTheSameChatAsSbOperator() throws {
    let sbd = try Instance()
    let chat = try openChat(sbd)
    try sbd.waitFor(chat.id, "the chat's claude") { $0.live }

    let opened = try sbd.client.call("operator-chat", [:], as: SessionSummary.self)

    #expect(opened.id == chat.id)
  }

  @Test func theOperatorChatRequestCreatesTheChat() throws {
    let sbd = try Instance()

    let opened = try sbd.client.call("operator-chat", [:], as: SessionSummary.self)

    #expect(opened.kind == .operatorChat)
    #expect(try chats(sbd).map(\.id) == [opened.id])
  }

  @Test func operatorRunFourTimesAtOnceCreatesOneChat() throws {
    let sbd = try Instance()

    let runs = try (0..<4).map { _ in try BackgroundSb(sbd, ["operator", "--json"]) }
    let results = try runs.map { try $0.finish(within: 60) }

    for r in results { try #require(r.status == 0, "\(r.stderr)") }
    let ids = try Set(results.map { try decode(SessionSummary.self, $0.stdout).id })
    #expect(ids.count == 1, "\(ids)")
    #expect(try chats(sbd).map(\.id) == Array(ids))
  }

  @Test func theOperatorRequestStillOpensFollowThrough() throws {
    let sbd = try Instance()
    _ = try openChat(sbd)

    let opened = try sbd.client.call("operator", [:], as: SessionSummary.self)

    #expect(opened.kind == .operator)
    #expect(opened.name == Manager.operatorName)
  }

  @Test func theChatAndFollowThroughAreTwoSessions() throws {
    let sbd = try Instance()
    let chat = try openChat(sbd)

    let op = try operatorHelpers.openOperator(sbd)

    #expect(op.id != chat.id)
    #expect(try chats(sbd).map(\.id) == [chat.id])
    #expect(try operatorHelpers.operators(sbd).map(\.id) == [op.id])
  }

  @Test func theChatKeepsItsNameAfterItsFirstPrompt() throws {
    let sbd = try Instance()

    let chat = try idleChat(sbd, "Fix the cache")

    #expect(chat.name == Manager.operatorChatName)
    #expect(try !sbd.events(chat.id).contains { $0.kind == "renamed" })
  }

  // MARK: Listing

  @Test func sbLsJsonListsTheChatAndFollowThroughWithTheirKinds() throws {
    let sbd = try Instance()
    let chat = try openChat(sbd)
    let op = try operatorHelpers.openOperator(sbd)

    let listed = try ls(sbd)

    #expect(listed.first { $0.id == chat.id }?.kind == .operatorChat)
    #expect(listed.first { $0.id == op.id }?.kind == .operator)
  }

  /// The work session shows that `sb ls` printed the board.
  @Test(arguments: [[], ["--brief"]] as [[String]])
  func theTextFormsOfSbLsLeaveOutTheChatAndFollowThrough(_ flags: [String]) throws {
    let sbd = try Instance()
    let work = try sbd.idleSession(name: "work")
    let chat = try openChat(sbd)
    let op = try operatorHelpers.openOperator(sbd)

    let text = try sbd.sb(["ls"] + flags)

    #expect(text.contains(work.id), "\(text)")
    #expect(!text.contains(chat.id), "\(text)")
    #expect(!text.contains(op.id), "\(text)")
    #expect(!text.contains(Manager.operatorName), "\(text)")
  }

  @Test func managerLsLeavesOutTheChat() throws {
    let sbd = try Instance()
    let conversation = try idleConversation(sbd, name: "Cache work", "hello")
    _ = try idleChat(sbd, "later")

    let listed = try conversations(sbd)

    #expect(listed.map(\.id) == [conversation.id])
  }

  @Test func bareManagerWithOnlyTheChatStartsAConversation() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let opened = try decode(SessionSummary.self, sbd.sb("manager", "--json"))

    #expect(opened.id != chat.id)
    #expect(opened.kind == .manager)
  }

  @Test func aNewConversationsStartDigestLeavesOutTheChat() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    let work = try sbd.idleSession(name: "work")

    let conversation = try newConversation(sbd)

    let text = try conversationHelpers.startDigest(sbd, conversation)
    #expect(text.contains(work.id), "\(text)")
    #expect(!text.contains(chat.id), "\(text)")
  }

  // MARK: Send and log

  @Test(arguments: OperatorTests.Before.allCases)
  func operatorWithTextDeliversItToTheChat(_ before: OperatorTests.Before) throws {
    let sbd = try Instance()
    if before == .exists {
      let chat = try openChat(sbd)
      try sbd.waitFor(chat.id, "the chat's claude") { $0.live }
    }

    let reply = try decode(JSON.self, sbd.sb("operator", "hello", "--json"))

    let id = try #require(reply["id"]?.string, "\(reply.text)")
    #expect(try chats(sbd).map(\.id) == [id])
    try sbd.waitFor(id, "the chat's reply", timeout: 30) { $0.lastReply == "Done: hello" }
  }

  @Test func operatorLogShowsTheChatsMessagesAndNotFollowThroughs() throws {
    let sbd = try Instance()
    _ = try operatorHelpers.idleOperator(sbd, "follow-through work")
    _ = try idleChat(sbd, "hello")

    let log = try decode([ChatMessage].self, sbd.sb("operator", "--log", "--json"))

    #expect(log.map { "\($0.role): \($0.text)" } == ["user: hello", "assistant: Done: hello"])
  }

  @Test func aTerminalSendToTheChatByNameReachesIt() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    let mark = try sbd.lastEventId(chat.id)

    try sbd.sb("send", Manager.operatorChatName, "hi")

    let sent = try #require(try sbd.events(chat.id, after: mark).last { $0.kind == "sent" })
    #expect(sent.data["by"]?.string == "you")
  }

  // MARK: Launch

  @Test func theChatLaunchesWithSonnetByDefaultWhateverTheOtherModels() throws {
    let sbd = try Instance(config: ["model": "haiku", "manager": ["model": "opus"], "operator": ["model": "haiku"]])

    let chat = try idleChat(sbd)

    #expect(try models.launchModel(sbd, chat.id) == "sonnet")
  }

  @Test func theChatLaunchesWithTheOperatorChatModel() throws {
    let sbd = try Instance(config: ["operatorChat": ["model": "haiku"], "manager": ["model": "opus"]])

    let chat = try idleChat(sbd)

    #expect(try models.launchModel(sbd, chat.id) == "haiku")
  }

  /// sbd reads config.json again at the chat's next start, so an edit while sbd runs reaches it.
  @Test func anEditToTheChatsModelReachesItsNextStart() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    #expect(try models.launchModel(sbd, chat.id) == "sonnet")

    try sbd.set("operatorChat", to: ["model": "haiku"])
    try sbd.sb("stop", chat.id)
    try sbd.waitFor(chat.id, "the stop") { !$0.live }
    _ = try openChat(sbd)
    try sbd.waitFor(chat.id, "the resume") { $0.live }

    #expect(try models.launchModel(sbd, chat.id) == "haiku")
  }

  /// The prompts may arrive as one `--append-system-prompt` or as several, so the test reads them joined.
  @Test(arguments: OperatorTests.Launch.allCases)
  func theChatAppendsItsRolePromptBeforeTheConversationPrompt(_ launch: OperatorTests.Launch) throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    if launch == .resume { try operatorHelpers.resume(sbd, chat) { _ = try openChat(sbd) } }

    let appended = try operatorHelpers.appendedPrompts(sbd, chat.id).joined(separator: "\n\n")

    let role = try #require(appended.range(of: Prompts.text(.operatorChat)), "\(appended)")
    #expect(appended.range(of: Manager.conversationPrompt, range: role.upperBound..<appended.endIndex) != nil)
  }

  @Test func theChatDoesNotAppendTheTriagePromptOrTheOperatorsRole() throws {
    let sbd = try Instance(config: ["triage": ["systemPrompt": .string(OperatorTests.triagePrompt)]])

    let chat = try idleChat(sbd)

    let appended = try operatorHelpers.appendedPrompts(sbd, chat.id).joined(separator: "\n\n")
    #expect(!appended.contains(OperatorTests.triagePrompt), "\(appended)")
    #expect(!appended.contains(Manager.operatorPrompt), "\(appended)")
  }

  /// config.json's `manager.mcp` gives a new conversation grafana. The chat still loads switchboard alone.
  @Test func theChatLaunchesWithStrictMCPConfigAndSwitchboardOnly() throws {
    let config = ManagerConversationsTests.sharedServers.merging(["manager": ["mcp": ["grafana"]]]) { $1 }
    let sbd = try Instance(config: config)

    let chat = try idleChat(sbd)

    let args = try conversationHelpers.scriptArgs(sbd, chat.id)
    #expect(args.contains("--strict-mcp-config"), "\(args)")
    #expect(!args.contains(sbd.home.mcpConfig), "\(args)")
    #expect(conversationHelpers.serverNames(args) == ["switchboard"], "\(args)")
  }

  /// The Manager's and the operator's windows differ from the chat's default, so neither can stand in for it.
  @Test func theChatsWindowIs183kByDefault() throws {
    let sbd = try Instance(config: [
      "manager": ["autoCompactWindow": 250000], "operator": ["autoCompactWindow": 150000],
    ])

    let chat = try idleChat(sbd)

    #expect(try conversationHelpers.compactWindows(sbd, chat, count: 1) == ["183000"])
  }

  @Test func theChatsWindowComesFromOperatorChatAutoCompactWindow() throws {
    let sbd = try Instance(config: ["operatorChat": ["autoCompactWindow": 120000]])

    let chat = try idleChat(sbd)

    #expect(try conversationHelpers.compactWindows(sbd, chat, count: 1) == ["120000"])
  }

  @Test(arguments: ["report", "approve"])
  func theChatsToolListLeavesOutTheOperatorsTools(_ tool: String) throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let names = try MCPClient(sbd, env: inside(chat.id)).tools().compactMap { $0["name"]?.string }

    #expect(names.contains("send"), "\(names)")
    #expect(!names.contains(tool), "\(names)")
  }

  @Test func theChatsToolListOffersRequestMCPServer() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let names = try MCPClient(sbd, env: inside(chat.id)).tools().compactMap { $0["name"]?.string }

    #expect(names.contains("request_mcp_server"), "\(names)")
  }

  @Test func followThroughsToolListStillHasReport() throws {
    let sbd = try Instance()
    _ = try openChat(sbd)
    let op = try operatorHelpers.idleOperator(sbd)

    let names = try MCPClient(sbd, env: inside(op.id)).tools().compactMap { $0["name"]?.string }

    #expect(names.contains("report"), "\(names)")
  }

  // MARK: sb operator background

  @Test func operatorBackgroundOpensFollowThroughAndCreatesNoChat() throws {
    let sbd = try Instance()

    let op = try decode(SessionSummary.self, sbd.sb("operator", "background", "--json"))

    #expect(op.kind == .operator)
    #expect(op.name == Manager.operatorName)
    #expect(try chats(sbd).isEmpty)
  }

  @Test func operatorBackgroundWithTextSendsItToFollowThrough() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let reply = try decode(JSON.self, sbd.sb("operator", "background", "check the loops", "--json"))

    let id = try #require(reply["id"]?.string, "\(reply.text)")
    #expect(try operatorHelpers.operators(sbd).map(\.id) == [id])
    try sbd.waitFor(id, "Follow-through's reply", timeout: 30) { $0.lastReply == "Done: check the loops" }
    #expect(try !sent(sbd, chat.id).contains("check the loops"))
  }

  @Test func operatorBackgroundLogShowsFollowThroughsMessagesAndNotTheChats() throws {
    let sbd = try Instance()
    _ = try idleChat(sbd, "chat text")
    _ = try operatorHelpers.idleOperator(sbd, "hello")

    let log = try decode([ChatMessage].self, sbd.sb("operator", "background", "--log", "--json"))

    #expect(log.map { "\($0.role): \($0.text)" } == ["user: hello", "assistant: Done: hello"])
  }

  @Test func aUsersMessageWithOperatorBackgroundClosesFollowThroughsReport() throws {
    let sbd = try Instance()
    let op = try operatorHelpers.idleOperator(sbd)
    try reportHelpers.reported(sbd, op)
    try #require(try reportHelpers.inboxItem(sbd, op)?.source == .report)

    try sbd.sb("operator", "background", "yes")

    #expect(try reportHelpers.reports(sbd).map { $0["open"]?.bool } == [false])
  }

  /// `sb operator <text>` reaches the chat, so it doesn't answer Follow-through's question.
  @Test func aUsersMessageToTheChatLeavesFollowThroughsReportOpen() throws {
    let sbd = try Instance()
    let op = try operatorHelpers.idleOperator(sbd)
    try reportHelpers.reported(sbd, op)

    try sbd.sb("operator", "yes")

    #expect(try reportHelpers.reports(sbd).map { $0["open"]?.bool } == [true])
  }

  // MARK: Refused: a wait that would stay on the chat

  /// Who sets the wait on the chat.
  enum Setter: Sendable { case claude, terminal, shellPane }

  struct StayShape: Sendable, CustomTestStringConvertible {
    let label: String
    let flags: [String]
    let setter: Setter
    var testDescription: String { label }
  }

  /// Each wait that stays on a Manager conversation, plus `--block` and the waits that the user types.
  static let stayShapes: [StayShape] =
    OperatorHandoffTests.stayShapes.map { StayShape(label: $0.label, flags: $0.flags, setter: .claude) } + [
      StayShape(label: "block", flags: ["--block", "--kind", "date", "--until", "1h"], setter: .claude),
      StayShape(label: "typed in a terminal", flags: ["--kind", "date", "--until", "1h"], setter: .terminal),
      StayShape(label: "typed in the shell pane", flags: ["--kind", "date", "--until", "1h"], setter: .shellPane),
    ]

  func setWait(_ sbd: Instance, on chat: SessionSummary, _ shape: StayShape) throws -> CommandResult {
    switch shape.setter {
    case .claude:
      return try sbd.run(["wait", "--json"] + shape.flags, env: inside(chat.id), timeout: 20)
    case .terminal:
      return try sbd.run(["wait", "--json", chat.id] + shape.flags, timeout: 20)
    case .shellPane:
      return try sbd.run(["wait", "--json", chat.id] + shape.flags, env: ["SB_SESSION_ID": chat.id], timeout: 20)
    }
  }

  @Test(arguments: stayShapes) func aWaitThatWouldStayOnTheChatIsRefusedAndLeavesNoWait(_ shape: StayShape) throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let r = try setWait(sbd, on: chat, shape)

    #expect(try sbd.get(chat.id).waits.isEmpty)
    #expect(try operatorHelpers.operators(sbd).allSatisfy { $0.waits.isEmpty })
    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains(Manager.operatorName), "\(r.stderr)")
  }

  @Test func setWaitWithHereFromTheChatIsRefusedAndLeavesNoWait() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let result = try MCPClient(sbd, env: inside(chat.id)).call(
      "set_wait", ["kind": "date", "until": "1h", "here": true])

    #expect(result.isError, "\(result.text)")
    #expect(result.text.contains(Manager.operatorName), "\(result.text)")
    #expect(try sbd.get(chat.id).waits.isEmpty)
  }

  // MARK: The wait handoff

  @Test(arguments: OperatorHandoffTests.handOffShapes)
  func aResumingWaitThatTheChatSetsGoesToFollowThrough(_ shape: OperatorHandoffTests.HandOffShape) throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let answer = try handoff.waitInside(sbd, chat, shape.flags)

    try handoff.expectHandedOff(sbd, from: chat, answer: answer)
  }

  @Test func setWaitFromTheChatHandsTheWaitToFollowThrough() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let answer = try MCPClient(sbd, env: inside(chat.id)).call(
      "set_wait", ["kind": "date", "until": "1h", "note": "loop tick"]
    ).decode(SessionSummary.self)

    try handoff.expectHandedOff(sbd, from: chat, answer: answer)
  }

  @Test func spawnWithWaitFromTheChatPutsTheWaitOnFollowThrough() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let kid = try MCPClient(sbd, env: inside(chat.id)).call(
      "spawn",
      [
        "repository": .string(try sbd.makeRepo()), "branch": "kid", "name": "kid", "prompt": "hello", "wait": "done",
      ]
    ).decode(SessionSummary.self)

    let op = try handoff.theOperator(sbd)
    #expect(op.waits.map(\.session?.id) == [kid.id])
    #expect(op.waits.map(\.handedFrom?.id) == [chat.id])
    #expect(try sbd.get(chat.id).waits.isEmpty)
  }

  // MARK: Refused: a schedule on the chat

  /// How a schedule on the chat is asked for.
  enum ScheduleRoute: CaseIterable { case terminal, insideTheChat, mcpInsideTheChat, request }

  /// Asks for a schedule on the chat and returns sbd's message, or nil when sbd accepted it.
  func addSchedule(_ sbd: Instance, on chat: SessionSummary, by route: ScheduleRoute) throws -> String? {
    let cli = ["schedule", chat.id, "--every", "30m", "check the queue", "--json"]
    switch route {
    case .terminal, .insideTheChat:
      let r = try sbd.run(cli, env: route == .insideTheChat ? inside(chat.id) : [:])
      return r.status == 0 ? nil : r.stderr
    case .mcpInsideTheChat:
      let result = try MCPClient(sbd, env: inside(chat.id)).call(
        "add_schedule", ["session": .string(chat.id), "every": "30m", "prompt": "check the queue"])
      return result.isError ? result.text : nil
    case .request:
      let error = failure(
        sbd, "schedule", ["session": .string(chat.id), "every": "30m", "prompt": "check the queue"])
      return error == "no error" ? nil : error
    }
  }

  @Test(arguments: ScheduleRoute.allCases)
  func aScheduleOnTheChatIsRefusedAndNamesFollowThrough(_ route: ScheduleRoute) throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let refusal = try addSchedule(sbd, on: chat, by: route)

    #expect(try sbd.get(chat.id).allSchedules.isEmpty)
    #expect(
      refusal?.contains("sb schedule \(Manager.operatorName)") == true, "\(refusal ?? "sbd accepted the schedule")")
  }

  /// A work session's proposal of a script for the chat must not become a schedule on the chat, whether sbd refuses
  /// the proposal or the approval.
  @Test func aScriptProposedForTheChatNeverBecomesAScheduleOnIt() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    let worker = try sbd.idleSession(name: "worker")

    let r = try proposals.proposeInPane(sbd, of: worker, for: chat)

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains("sb schedule \(Manager.operatorName)"), Comment(rawValue: r.stderr))
    #expect(try proposals.scriptCards(sbd, worker.id).isEmpty)
    #expect(try sbd.get(chat.id).allSchedules.isEmpty)
  }

  // MARK: add_schedule with a script from the chat

  @Test func mcpAddScheduleWithAScriptFromTheChatOpensTheApprovalCard() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    let kid = try sbd.idleSession(name: "kid")

    let result = try waits.toolInPane(
      sbd, of: chat, "add_schedule", ["session": .string(kid.id), "every": "1h", "script": "git fetch"],
      name: "chat-mcp-propose")

    #expect(!result.isError, Comment(rawValue: result.text))
    let card = try #require(result.json?["pending"]?.int, Comment(rawValue: result.text))
    #expect(try proposals.scriptCards(sbd, chat.id).map(\.id) == [Int64(card)])
    #expect(try sbd.get(kid.id).schedules == nil)
  }

  @Test func sbScheduleWithAScriptFromTheChatOpensTheApprovalCard() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    let kid = try sbd.idleSession(name: "kid")

    let card = try proposals.propose(sbd, of: chat, for: kid)

    #expect(try proposals.scriptCards(sbd, chat.id).map(\.id) == [card])
    #expect(try sbd.get(kid.id).schedules == nil)
  }

  // MARK: Refused: pause, done, rm, manager end, rename

  @Test(arguments: OperatorTests.Ref.allCases) func pauseOnTheChatIsRefusedAndNamesFollowThrough(
    _ how: OperatorTests.Ref
  )
    throws
  {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let refused = try sbd.run(["pause", operatorHelpers.ref(chat, how)])

    #expect(refused.status != 0)
    #expect(refused.stderr.contains("sb pause \(Manager.operatorName)"), "\(refused.stderr)")
    #expect(try sbd.get(chat.id).pause == nil)
  }

  @Test func thePauseRequestOnTheChatIsRefusedAndLeavesItUnpaused() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let error = failure(sbd, "pause", ["session": .string(chat.id)])

    #expect(error.contains(Manager.operatorName), Comment(rawValue: error))
    #expect(try sbd.get(chat.id).pause == nil)
  }

  @Test(arguments: OperatorTests.Ref.allCases) func doneOnTheChatIsRefused(_ how: OperatorTests.Ref) throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let refused = try sbd.run(["done", operatorHelpers.ref(chat, how)])

    #expect(refused.status != 0)
    #expect(refused.stderr.contains("Operator chat"), "\(refused.stderr)")
    #expect(try sbd.get(chat.id).markedDone == false)
    #expect(try !sbd.events(chat.id).contains { $0.kind == "done" })
  }

  @Test func theDoneRequestOnTheChatIsRefusedAndLeavesItNotDone() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let error = failure(sbd, "done", ["session": .string(chat.id)])

    #expect(error.contains("Operator chat"), Comment(rawValue: error))
    #expect(try sbd.get(chat.id).markedDone == false)
  }

  @Test(arguments: OperatorTests.Ref.allCases) func rmOnTheChatIsRefusedAndNamesSbStop(_ how: OperatorTests.Ref) throws
  {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let refused = try sbd.run(["rm", operatorHelpers.ref(chat, how)])

    #expect(refused.status != 0)
    #expect(refused.stderr.contains("sb stop \(Manager.operatorChatName)"), "\(refused.stderr)")
    #expect(try chats(sbd).map(\.id) == [chat.id])
  }

  @Test func theRmRequestOnTheChatIsRefusedAndKeepsIt() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let error = failure(sbd, "rm", ["session": .string(chat.id)])

    #expect(error.contains("sb stop \(Manager.operatorChatName)"), Comment(rawValue: error))
    #expect(try chats(sbd).map(\.id) == [chat.id])
  }

  @Test(arguments: OperatorTests.Ref.allCases) func managerEndOnTheChatIsRefusedAndNamesSbStop(_ how: OperatorTests.Ref)
    throws
  {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let refused = try sbd.run(["manager", "end", operatorHelpers.ref(chat, how)])

    #expect(refused.status != 0)
    #expect(refused.stderr.contains("sb stop \(Manager.operatorChatName)"), "\(refused.stderr)")
    let after = try sbd.get(chat.id)
    #expect(after.claudeSessionId == chat.claudeSessionId)
    #expect(try chats(sbd).map(\.id) == [chat.id])
  }

  @Test(arguments: OperatorTests.Ref.allCases) func renameOnTheChatIsRefusedAndKeepsItsName(_ how: OperatorTests.Ref)
    throws
  {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let refused = try sbd.run(["rename", operatorHelpers.ref(chat, how), "Ops"])

    #expect(refused.status != 0)
    #expect(refused.stderr.contains("keeps its name"), "\(refused.stderr)")
    #expect(try sbd.get(chat.id).name == Manager.operatorChatName)
  }

  // MARK: Refused: another session with either name

  /// How another session asks for a reserved name.
  enum NameRoute: CaseIterable { case rename, new, managerNew }

  struct NameCase: Sendable, CustomTestStringConvertible {
    let name: String
    let route: NameRoute
    var testDescription: String { "\(route) \(name)" }
  }

  static let nameCases = [Manager.operatorChatName, Manager.operatorName].flatMap { name in
    NameRoute.allCases.map { NameCase(name: name, route: $0) }
  }

  @Test(arguments: nameCases) func anotherSessionCantTakeTheChatsOrFollowThroughsName(_ c: NameCase) throws {
    let sbd = try Instance()
    let chat = try openChat(sbd)
    let op = try operatorHelpers.openOperator(sbd)
    let work = try sbd.new(name: "work")
    let before = try ls(sbd).map(\.id).sorted()

    let refused: CommandResult
    switch c.route {
    case .rename: refused = try sbd.run(["rename", work.id, c.name])
    case .new: refused = try sbd.run(["new", sbd.work, "--name", c.name])
    case .managerNew: refused = try sbd.run(["manager", "new", "--name", c.name])
    }

    #expect(refused.status != 0)
    #expect(refused.stderr.contains("belongs to"), "\(refused.stderr)")
    #expect(try sbd.get(work.id).name == "work")
    #expect(try ls(sbd).map(\.id).sorted() == before)
    let owner = c.name == Manager.operatorChatName ? chat.id : op.id
    #expect(try decode(SessionSummary.self, sbd.sb("get", "--json", c.name)).id == owner)
  }

  // MARK: Refused: a Claude's send to the chat

  /// How a Claude's message reaches the chat. A Claude Code outside every session has CLAUDECODE but no
  /// SB_SESSION_ID. Its message carries `insideClaude` and no `from`. Each other route carries `from`.
  enum SendRoute: CaseIterable {
    case sbSendInsideAWorkSession, requestWithFrom, mcpSendFromAWorkSession, sbOperatorInsideAConversation
    case sbSendInsideFollowThrough, sbOperatorOutsideASession, sbSendOutsideASession
  }

  /// Sends "hi" to the chat by the route, and returns sbd's message, or nil when sbd accepted it.
  func sendFromASession(_ sbd: Instance, to chat: SessionSummary, by route: SendRoute) throws -> String? {
    func cli(_ args: [String], inside id: String) throws -> String? {
      let r = try sbd.run(args, env: inside(id))
      return r.status == 0 ? nil : r.stderr
    }
    switch route {
    case .sbSendInsideAWorkSession:
      return try cli(["send", Manager.operatorChatName, "hi"], inside: try sbd.idleSession(name: "work").id)
    case .requestWithFrom:
      let work = try sbd.idleSession(name: "work")
      let error = failure(
        sbd, "send", ["session": .string(chat.id), "text": "hi", "from": .string(work.id)])
      return error == "no error" ? nil : error
    case .mcpSendFromAWorkSession:
      let work = try sbd.idleSession(name: "work")
      let result = try MCPClient(sbd, env: inside(work.id)).call(
        "send", ["session": .string(chat.id), "text": "hi"])
      return result.isError ? result.text : nil
    case .sbOperatorInsideAConversation:
      return try cli(["operator", "hi"], inside: try idleConversation(sbd).id)
    case .sbSendInsideFollowThrough:
      return try cli(["send", Manager.operatorChatName, "hi"], inside: try operatorHelpers.idleOperator(sbd).id)
    case .sbOperatorOutsideASession, .sbSendOutsideASession:
      let args = route == .sbOperatorOutsideASession ? ["operator", "hi"] : ["send", Manager.operatorChatName, "hi"]
      let r = try sbd.run(args, env: ["CLAUDECODE": "1"])
      return r.status == 0 ? nil : r.stderr
    }
  }

  @Test(arguments: SendRoute.allCases)
  func aSessionsSendToTheChatIsRefusedAndNamesFollowThrough(_ route: SendRoute) throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    let refusal = try sendFromASession(sbd, to: chat, by: route)

    #expect(try !sent(sbd, chat.id).contains("hi"))
    #expect(refusal?.contains("sb send \(Manager.operatorName)") == true, "\(refusal ?? "sbd accepted the message")")
  }

  /// How a Claude's message would create the chat when none exists. A Claude Code outside every session has
  /// CLAUDECODE but no SB_SESSION_ID.
  struct CreateRoute: Sendable, CustomTestStringConvertible {
    let args: [String]
    let insideAConversation: Bool
    var testDescription: String {
      "sb \(args[0]) \(insideAConversation ? "inside a conversation" : "outside a session")"
    }
  }

  static let createRoutes = [["operator", "hi"], ["send", Manager.operatorChatName, "hi"]].flatMap { args in
    [true, false].map { CreateRoute(args: args, insideAConversation: $0) }
  }

  /// The refusal runs before the lookup, so a refused message never creates the chat.
  @Test(arguments: createRoutes) func aClaudesMessageCreatesNoChatWhenNoneExists(_ route: CreateRoute) throws {
    let sbd = try Instance()
    let env = try route.insideAConversation ? inside(idleConversation(sbd).id) : ["CLAUDECODE": "1"]

    let r = try sbd.run(route.args, env: env)

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains("sb send \(Manager.operatorName)"), Comment(rawValue: r.stderr))
    #expect(try chats(sbd).isEmpty)
  }

  /// The chat's refusal and the Manager guide hand standing work to Follow-through by name, so the send creates it.
  @Test func aConversationsSendToFollowThroughCreatesItWhenNoneExists() throws {
    let sbd = try Instance()
    let c = try idleConversation(sbd)

    let r = try sbd.run(["send", Manager.operatorName, "keep the loop"], env: inside(c.id))

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    let operators = try sbd.client.call("ls", as: [SessionSummary].self).filter { $0.kind == .operator }
    #expect(operators.map(\.name) == [Manager.operatorName])
  }

  /// An older sbd let a work session take the name Follow-through. The name still means the background session.
  /// The send creates it and leaves the work session alone.
  @Test func aSendToFollowThroughCreatesItBesideAnOlderWorkSessionWithTheName() throws {
    let sbd = try Instance()
    let work = try sbd.new(name: "work")
    sbd.stopSbd()
    do {
      let store = try Store(path: sbd.home.database)
      var stored = try #require(try store.sessions().first { $0.id == work.id })
      stored.name = Manager.operatorName
      try store.save(stored)
    }
    try sbd.startSbd()
    let c = try idleConversation(sbd)

    try sbd.sb(["send", Manager.operatorName, "keep the loop"], env: inside(c.id))

    #expect(try operatorHelpers.operators(sbd).map(\.name) == [Manager.operatorName])
    #expect(try !sent(sbd, work.id).contains("keep the loop"))
  }

  /// A resume with text starts the chat's claude on that text. That text is a message to the chat.
  @Test(arguments: ["--message", "--prompt"])
  func aConversationsResumeOfTheStoppedChatWithTextIsRefused(_ flag: String) throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    let c = try idleConversation(sbd)
    try sbd.sb("stop", chat.id)
    try sbd.waitFor(chat.id, "the chat's stop") { $0.claudePid == nil && !$0.live }

    let mark = try sbd.lastEventId(chat.id)

    let r = try sbd.run(["resume", Manager.operatorChatName, flag, "hi"], env: inside(c.id))

    #expect(r.status != 0, Comment(rawValue: r.stdout))
    #expect(r.stderr.contains("sb send \(Manager.operatorName)"), Comment(rawValue: r.stderr))
    let after = try sbd.events(chat.id, after: mark).map(\.kind)
    #expect(!after.contains("started") && !after.contains("sent"), "\(after)")
    #expect(try !sbd.get(chat.id).live)
  }

  /// A request that names its sending session in `from` comes from that session's Claude, even without `by`.
  @Test func aResumeWithTextThatNamesItsSenderIsRefused() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    let c = try idleConversation(sbd)
    try sbd.sb("stop", chat.id)
    try sbd.waitFor(chat.id, "the chat's stop") { $0.claudePid == nil && !$0.live }
    let mark = try sbd.lastEventId(chat.id)

    #expect(throws: (any Error).self) {
      _ = try sbd.client.call(
        "resume", ["session": .string(chat.id), "from": .string(c.id), "message": .string("hello")])
    }
    let after = try sbd.events(chat.id, after: mark).map(\.kind)
    #expect(!after.contains("started") && !after.contains("sent"), "\(after)")
  }

  /// sbd checks a send's fields before it creates the chat, so a refused first send leaves no chat.
  @Test func aRefusedFirstSendToTheChatCreatesNoChat() throws {
    let sbd = try Instance()

    #expect(throws: (any Error).self) {
      _ = try sbd.client.call(
        "send", ["session": .string(Manager.operatorChatName), "text": .string("hi"), "reports": .string("x")])
    }
    #expect(try chats(sbd).isEmpty)
  }

  /// A shell pane has SB_SESSION_ID but no CLAUDECODE, so the user typed the message, and sb sends it without `from`.
  @Test(arguments: [["send", Manager.operatorChatName, "hi"], ["operator", "hi"]] as [[String]])
  func aUsersMessageFromAConversationsShellPaneReachesTheChat(_ args: [String]) throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    let c = try idleConversation(sbd)
    let mark = try sbd.lastEventId(chat.id)

    try sbd.sb(args, env: ["SB_SESSION_ID": c.id])

    let sent = try #require(try sbd.events(chat.id, after: mark).last { $0.kind == "sent" })
    #expect(sent.data["by"]?.string == "you")
  }

  // MARK: The queue jump

  /// Ticks run only when the test moves the clock, so the order comes from the request alone.
  @Test(arguments: [["operator", "next"], ["resume", Manager.operatorChatName, "--message", "next"]] as [[String]])
  func aUsersMessageStartsAStoppedChatAheadOfAQueuedStart(_ command: [String]) throws {
    let sbd = try liveCap.jumpInstance(cap: 1)
    let chat = try idleChat(sbd)
    try sbd.sb("stop", chat.id)
    try liveCap.waitFor(sbd, chat.id, "the chat's stop", ticking: true) { $0.claudePid == nil && !$0.live }
    let (a, detach) = try liveCap.onScreenSession(sbd, name: "a", ticking: true)
    defer { detach() }
    let background = try sbd.new(prompt: "hello", name: "background")
    try liveCap.waitForQueued(sbd, background.id, cap: 1)

    try sbd.sb(command)

    _ = try sbd.waitFor("the chat's start ahead of the queued one", fetch: { try sbd.liveIds("queued") }) {
      $0 == [chat.id, background.id]
    }
    try sbd.sb("stop", a.id)
    try liveCap.waitFor(sbd, chat.id, "the chat's start", ticking: true) { $0.live }
    #expect(try sbd.liveIds("queued") == [background.id])
  }

  // MARK: The conversation list

  /// The user never ends the chat. At a context that gives a conversation its end hint, the chat offers a new task
  /// instead.
  @Test func theChatOffersANewTaskWhereAConversationShowsItsEndHint() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    try sbd.sb("operator", "context 250000")

    let after = try sbd.waitFor(chat.id, "the chat's context size", timeout: 30) { $0.contextTokens == 250_000 }
    #expect(after.endHint?.reason == .context, "\(String(describing: after.endHint))")
    #expect(after.endHint?.text.contains("Start a new task") == true, "\(String(describing: after.endHint))")
  }

  /// The archive hides an old conversation in the sidebar. The chat always stays in view. A read conversation
  /// that is just as old shows that the clock passed the archive wait.
  @Test func theChatIsNeverArchived() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    _ = try sbd.client.call(ChatActivity.readEvent, ["session": .string(chat.id)])
    let control = try lists.readConversation(sbd, name: "control")
    for id in [chat.id, control.id] { try lists.stopAndSettle(sbd, id) }
    let latest = try [chat.id, control.id].map { try sbd.get($0).lastActivity }.max() ?? 0
    let step = latest + Conversations.archiveAfterMs + 1 - (try sbd.now())
    try #require(step > 0)

    try sbd.advanceClock(step)

    try #require(try sbd.get(control.id).activity?.archived == true)
    let after = try sbd.get(chat.id)
    #expect(after.activity != nil)
    #expect(after.activity?.archived != true)
  }

  // MARK: Inbox reach

  @Test func theChatsReplyIsNoInboxItem() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    try tick(sbd)

    #expect(try !sbd.triage().contains { $0.id == chat.id })
    #expect(try sbd.get(chat.id).triage == nil)
  }

  @Test func theChatsReplyGetsNoSummary() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)

    try tick(sbd)

    #expect(try !sbd.events(chat.id).contains { $0.kind == "triage" })
  }

  /// Follow-through works on a wait that the chat handed it, so its question without `--session` belongs to the chat.
  @Test func followThroughsQuestionAboutWorkThatTheChatHandedItShowsOnTheChat() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    _ = try handoff.waitInside(sbd, chat, ["--kind", "date", "--until", "1h", "--note", "check the dashboard"])
    let op = try handoff.theOperator(sbd)
    try sbd.advanceClock(2 * WaitTests.hourMs)
    try sbd.waitFor(op.id, "Follow-through's turn for the wait", timeout: 30) {
      $0.lastReply?.hasPrefix("Done: Switchboard: until ") == true
    }

    try reportHelpers.reported(sbd, op)

    let s = try sbd.get(chat.id)
    #expect(s.triage?.source == .report, "\(String(describing: s.triage))")
    #expect(Triage.inInbox(s))
  }

  /// The chat is never the fallback owner of Follow-through's questions, which a Manager conversation can be.
  @Test func followThroughsQuestionAboutNoHandedWorkStaysOffTheChat() throws {
    let sbd = try Instance()
    let chat = try idleChat(sbd)
    let op = try operatorHelpers.idleOperator(sbd)

    try reportHelpers.reported(sbd, op)

    #expect(try sbd.get(chat.id).triage == nil)
    #expect(try sbd.get(op.id).triage?.source == .report)
  }

  @Test func aPermissionPromptInTheChatIsAnInboxItem() throws {
    let sbd = try Instance()
    let chat = try openChat(sbd)
    try sbd.waitFor(chat.id, "the chat's claude") { $0.live }

    try sbd.sb("operator", "perm touch x")

    try sbd.waitFor(chat.id, "the card") { !$0.cards.isEmpty }
    #expect(try sbd.triage().first { $0.id == chat.id }?.triage?.source == .card)
  }
}
