import Foundation
import SwitchboardCore
import Testing

/// The Operator chat's tasks and clears. A task ends with `finish_task` or with a turn that started a session. The
/// summary then offers a new task. `sb operator clear`, and the tick after a quiet spell, give the chat a fresh
/// conversation whose start digest lists the recent tasks.
@Suite(.blocking(timeLimit: .seconds(180))) struct OperatorChatClearTests {
  let chats = OperatorChatTests()
  let handoff = OperatorHandoffTests()

  func spawnKid(_ sbd: Instance, from chat: SessionSummary, name: String = "kid", wait: String? = nil) throws
    -> SessionSummary
  {
    var args: [String: JSON] = [
      "repository": .string(try sbd.makeRepo(name)), "branch": .string(name), "name": .string(name), "prompt": "hello",
    ]
    if let wait { args["wait"] = .string(wait) }
    return try MCPClient(sbd, env: inside(chat.id)).call("spawn", args).decode(SessionSummary.self)
  }

  @discardableResult
  func finishTask(_ sbd: Instance, in id: String, _ summary: String) throws -> ToolResult {
    try MCPClient(sbd, env: inside(id)).call("finish_task", ["summary": .string(summary)])
  }

  /// Starts the session `name` from the chat, then ends the task with `summary` through `finish_task`. It returns
  /// the session.
  @discardableResult
  func finishedTask(
    _ sbd: Instance, _ chat: SessionSummary, name: String = "kid", summary: String = "Started kid", wait: String? = nil
  ) throws -> SessionSummary {
    let kid = try spawnKid(sbd, from: chat, name: name, wait: wait)
    let result = try finishTask(sbd, in: chat.id, summary)
    try #require(!result.isError, "\(result.text)")
    return kid
  }

  /// A chat that started `kid` and whose model called `finish_task`.
  func finishedChat(_ sbd: Instance, summary: String = "Started kid") throws -> (SessionSummary, SessionSummary) {
    let chat = try chats.idleChat(sbd)
    return (chat, try finishedTask(sbd, chat, summary: summary))
  }

  /// Sends the chat a message, which starts its new conversation, and returns the start digest that the new
  /// conversation's claude got as the answer of its SessionStart hook.
  func nextDigest(_ sbd: Instance, _ id: String) throws -> String {
    try sbd.sb("operator", "next")
    let chat = try sbd.waitFor(id, "the new conversation's reply", timeout: 30) { $0.lastReply == "Done: next" }
    let starts = sbd.hookOutputs(chat.claudeSessionId).compactMap { $0["hookSpecificOutput"] }
      .filter { $0["hookEventName"]?.string == "SessionStart" }
    return try #require(starts.first?["additionalContext"]?.string)
  }

  func resets(_ sbd: Instance, _ id: String) throws -> [Event] { try sbd.events(id, kind: ConversationReset.event) }

  /// Moves sbd's clock `step` ms at a time until the chat has `count` `conversation-reset` events, and returns the
  /// last.
  @discardableResult
  func waitForReset(_ sbd: Instance, _ id: String, count: Int = 1, step: Int64 = 1000) throws -> Event {
    try sbd.waitFor(
      "\(count) conversation-reset of \(id)", timeout: 30,
      fetch: {
        try sbd.advanceClock(step)
        let all = try resets(sbd, id)
        return all.count >= count ? all.last : nil
      }, until: { _ in true })
  }

  func expectNoReset(
    _ sbd: Instance, _ id: String, step: Int64 = 1000, sourceLocation: SourceLocation = #_sourceLocation
  )
    throws
  {
    for _ in 0..<5 { try sbd.advanceClock(step) }
    usleep(300_000)
    #expect(try resets(sbd, id).isEmpty, sourceLocation: sourceLocation)
  }

  func setChat(_ sbd: Instance, _ settings: [String: JSON]) throws {
    try sbd.set("operatorChat", to: .object(settings))
  }

  // MARK: finish_task

  @Test func finishTaskRecordsTheSummaryAndTheSessionsStartedSinceTheClear() throws {
    let sbd = try Instance()

    let (chat, kid) = try finishedChat(sbd)

    let done = try #require(try sbd.events(chat.id, kind: TaskDone.event).last)
    #expect(done.data["summary"]?.string == "Started kid")
    #expect(TaskDone(done)?.sessions == [TaskSession(id: kid.id, name: "kid")])

    try sbd.sb("operator", "clear")
    try waitForReset(sbd, chat.id)
    let second = try finishedTask(sbd, chat, name: "second", summary: "Started second")

    let next = try #require(try sbd.events(chat.id, kind: TaskDone.event).last)
    #expect(TaskDone(next)?.sessions == [TaskSession(id: second.id, name: "second")])
  }

  @Test func aFinishedTaskOffersANewTaskInTheSummary() throws {
    let sbd = try Instance()

    let (chat, _) = try finishedChat(sbd)

    let hint = try #require(try decode(SessionSummary.self, sbd.sb("get", Manager.operatorChatName, "--json")).endHint)
    #expect(hint.reason == .task)
    #expect(hint.text == "Started kid. Type a follow-up, or start a new task.")
    #expect(try sbd.get(chat.id).endHint == hint)
  }

  @Test func aLongSummaryIsCutTo200Characters() throws {
    let sbd = try Instance()

    let (chat, _) = try finishedChat(sbd, summary: String(repeating: "x", count: 300))

    let done = try #require(try sbd.events(chat.id, kind: TaskDone.event).last)
    #expect(done.data["summary"]?.string?.count == OperatorChat.maxSummary)
  }

  @Test func finishTaskFromAWorkSessionIsRefusedAndRecordsNothing() throws {
    let sbd = try Instance()
    let work = try sbd.idleSession(name: "work")

    let result = try finishTask(sbd, in: work.id, "done")

    #expect(result.isError)
    #expect(result.text.contains("only in the Operator chat"), "\(result.text)")
    #expect(try sbd.events(work.id, kind: TaskDone.event).isEmpty)
  }

  @Test func onlyTheChatsToolListHasFinishTask() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)
    let conversation = try idleConversation(sbd)

    let chatTools = try MCPClient(sbd, env: inside(chat.id)).tools().compactMap { $0["name"]?.string }
    let conversationTools = try MCPClient(sbd, env: inside(conversation.id)).tools().compactMap { $0["name"]?.string }

    #expect(chatTools.contains("finish_task"), "\(chatTools)")
    #expect(!conversationTools.contains("finish_task"), "\(conversationTools)")
  }

  @Test func theUsersNextMessageReopensTheTask() throws {
    let sbd = try Instance()
    let (chat, _) = try finishedChat(sbd)

    try sbd.sb("operator", "use sonnet instead")

    let after = try sbd.waitFor(chat.id, "the follow-up's reply", timeout: 30) {
      $0.lastReply == "Done: use sonnet instead"
    }
    #expect(after.endHint == nil, "\(String(describing: after.endHint))")
  }

  // MARK: A turn that started a session

  /// Claude Code sets CLAUDECODE and the pane's SB_SESSION_ID for its Bash tool. The stub's script sets them itself.
  @Test func aTurnThatStartedASessionEndsTheTaskWithSbdsSummary() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)
    let repo = try sbd.makeRepo("kid")
    try #"""
    CLAUDECODE=1 SB_SESSION_ID=\#(chat.id) "\#(Instance.bin)/sb" spawn --json --repo "\#(repo)" --branch kid --name kid --prompt one >"\#(sbd.home.path)/spawnkid.out" 2>&1

    """#.write(toFile: "\(sbd.home.path)/spawnkid.sh", atomically: true, encoding: .utf8)

    try sbd.sb("operator", "run spawnkid")

    try sbd.waitFor(chat.id, "the spawn's turn", timeout: 30) { $0.lastReply == "Ran spawnkid." }
    let spawned = (try? String(contentsOfFile: "\(sbd.home.path)/spawnkid.out", encoding: .utf8)) ?? "nothing"
    try #require(try sbd.events(chat.id, kind: "child").count == 1, "sb spawn printed \(spawned)")
    let done = try sbd.waitFor(
      "the chat's task-done", timeout: 15,
      fetch: { try sbd.events(chat.id, kind: TaskDone.event).last }, until: { _ in true })
    #expect(done.data["summary"]?.string == "Started kid", "\(done.data.text)")
    #expect(TaskDone(done)?.sessions.map(\.name) == ["kid"])
  }

  /// A turn that started a session and called `finish_task` keeps the model's summary, and sbd writes none.
  @Test func aTurnThatEndedItsOwnTaskGetsNoSecondTaskDone() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)
    let repo = try sbd.makeRepo("kid")
    let call =
      #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"finish_task","arguments":{"summary":"Custom summary"}}}"#
    try #"""
    export CLAUDECODE=1 SB_SESSION_ID=\#(chat.id)
    "\#(Instance.bin)/sb" spawn --json --repo "\#(repo)" --branch kid --name kid --prompt one >/dev/null 2>&1
    printf '%s\n' '\#(call)' | "\#(Instance.bin)/sb" mcp-server >"\#(sbd.home.path)/finish.out" 2>&1

    """#.write(toFile: "\(sbd.home.path)/spawnfinish.sh", atomically: true, encoding: .utf8)

    try sbd.sb("operator", "run spawnfinish")

    try sbd.waitFor(chat.id, "the turn", timeout: 30) { $0.lastReply == "Ran spawnfinish." }
    usleep(500_000)
    let printed = (try? String(contentsOfFile: "\(sbd.home.path)/finish.out", encoding: .utf8)) ?? "nothing"
    let done = try sbd.events(chat.id, kind: TaskDone.event)
    #expect(done.map { $0.data["summary"]?.string } == ["Custom summary"], "finish_task printed \(printed)")
  }

  @Test func aTurnThatStartedNoSessionLeavesTheTaskOpen() throws {
    let sbd = try Instance()

    let chat = try chats.idleChat(sbd)

    usleep(300_000)
    #expect(try sbd.events(chat.id, kind: TaskDone.event).isEmpty)
    #expect(try sbd.get(chat.id).endHint == nil)
  }

  // MARK: sb operator clear

  @Test func clearStartsAFreshConversationWhoseDigestListsTheTask() throws {
    let sbd = try Instance()
    let (chat, kid) = try finishedChat(sbd)

    try sbd.sb("operator", "clear")

    let reset = try waitForReset(sbd, chat.id)
    #expect(reset.data["reason"]?.string == "user", "\(reset.data.text)")
    #expect(reset.data["from"]?.string == chat.claudeSessionId)
    let cleared = try sbd.get(chat.id)
    #expect(cleared.claudeSessionId != chat.claudeSessionId)
    #expect(cleared.endHint == nil)
    #expect(cleared.contextTokens == nil)

    let digest = try nextDigest(sbd, chat.id)
    #expect(digest.contains("Recent tasks, newest first:"), "\(digest)")
    #expect(digest.contains("- Started kid: kid (\(kid.id))"), "\(digest)")
  }

  @Test func theDigestListsOnlyTheNewestTasksUpToRecentTasks() throws {
    let sbd = try Instance()
    try setChat(sbd, ["recentTasks": 1])
    let (chat, _) = try finishedChat(sbd)
    try finishedTask(sbd, chat, name: "second", summary: "Started second")

    try sbd.sb("operator", "clear")
    try waitForReset(sbd, chat.id)
    let digest = try nextDigest(sbd, chat.id)
    #expect(digest.contains("- Started second"), "\(digest)")
    #expect(!digest.contains("- Started kid"), "\(digest)")
  }

  /// The digest's Inbox count is the number of items that `sb triage` lists, which includes a Manager
  /// conversation's open question.
  @Test func theDigestCountsAConversationsQuestionInTheInbox() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)
    let conversation = try idleConversation(sbd)
    try sbd.sb("send", conversation.id, "pick fruit")
    try sbd.waitFor(conversation.id, "the question card", timeout: 30) { !$0.cards.isEmpty }
    let inbox = try decode([SessionSummary].self, sbd.sb("triage", "--json"))
    try #require(inbox.map(\.id) == [conversation.id])

    try sbd.sb("operator", "clear")
    try waitForReset(sbd, chat.id)
    let digest = try nextDigest(sbd, chat.id)

    #expect(digest.contains("Inbox: 1 item."), "\(digest)")
  }

  /// `sb` refuses `clear` or `tasks` followed by words before it sends sbd anything, because the user may mean a
  /// message that starts with that word.
  @Test(arguments: ["clear", "tasks"])
  func aReservedWordWithMoreWordsIsRefused(_ word: String) throws {
    let sbd = try Instance()

    let r = try sbd.run(["operator", word, "the", "cache"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("quote it: sb operator '\(word) the cache'"), "\(r.stderr)")
  }

  /// A clear while claude is stopped gives the new id at once, with no tick.
  @Test func clearOfAStoppedChatStartsTheFreshConversationAtOnce() throws {
    let sbd = try Instance()
    let (chat, _) = try finishedChat(sbd)
    try sbd.sb("stop", chat.id)
    try sbd.waitFor(chat.id, "the chat's stop") { !$0.live }

    let out = try sbd.sb("operator", "clear")

    #expect(out.contains("Started a new task"), "\(out)")
    #expect(try sbd.get(chat.id).claudeSessionId != chat.claudeSessionId)
    #expect(try resets(sbd, chat.id).last?.data["reason"]?.string == "user")
  }

  /// The stopped chat's pane keeps the last screen of the conversation that the clear ended, until the next message
  /// starts claude. The clear empties it, so the chat's view shows an empty conversation.
  @Test func clearEmptiesTheStoppedChatsClaudePane() throws {
    let sbd = try Instance()
    let (chat, _) = try finishedChat(sbd)
    try sbd.sb("stop", chat.id)
    try sbd.waitFor(chat.id, "the chat's stop") { !$0.live }
    let screen = { try sbd.sb("screen", chat.id).trimmingCharacters(in: .whitespacesAndNewlines) }
    try #require(try !screen().isEmpty, "the stopped pane shows nothing before the clear")

    try sbd.sb("operator", "clear")

    let after = try screen()
    #expect(after.isEmpty, "\(after)")
  }

  /// The summary names what blocks a clear in the words of the refusal, so the app can disable New Task with it.
  @Test func theSummaryNamesWhatBlocksAClear() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)
    #expect(try sbd.get(chat.id).clearBlocker == nil)
    try sbd.sb("operator", "pick fruit")
    let asking = try sbd.waitFor(chat.id, "the question card", timeout: 30) { !$0.cards.isEmpty }

    let r = try sbd.run(["operator", "clear"])

    let blocker = try #require(asking.clearBlocker)
    #expect(r.stderr.contains("can't start a new task while \(blocker)"), "\(r.stderr)")
  }

  /// The user's explicit clear works on a conversation that has had no turn since its last reset.
  @Test func clearRunsWithoutATurnSinceTheLastReset() throws {
    let sbd = try Instance()
    let (chat, _) = try finishedChat(sbd)
    try sbd.sb("operator", "clear")
    try waitForReset(sbd, chat.id)
    let first = try sbd.get(chat.id).claudeSessionId

    try sbd.sb("operator", "clear")

    try waitForReset(sbd, chat.id, count: 2)
    #expect(try sbd.get(chat.id).claudeSessionId != first)
  }

  /// The stub's question holds its turn open until the user answers, so the running turn refuses the clear.
  @Test func clearDuringARunningTurnIsRefusedAndKeepsTheConversation() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)
    try sbd.sb("operator", "pick fruit")
    try sbd.waitFor(chat.id, "the question card", timeout: 30) { !$0.cards.isEmpty }

    let r = try sbd.run(["operator", "clear"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("can't start a new task while a turn is running"), "\(r.stderr)")
    try expectNoReset(sbd, chat.id)
    #expect(try sbd.get(chat.id).claudeSessionId == chat.claudeSessionId)
  }

  @Test func clearInsideClaudeCodeIsRefused() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)

    let r = try sbd.run(["operator", "clear"], env: ["CLAUDECODE": "1"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("doesn't run inside Claude Code"), "\(r.stderr)")
    try expectNoReset(sbd, chat.id)
  }

  @Test func theClearRequestFromASessionIsRefused() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)
    let work = try sbd.idleSession(name: "work")

    let error = failure(sbd, "operator-clear", ["caller": .string(work.id), "by": "claude"])

    #expect(error.contains("only you can start a new task"), "\(error)")
    try expectNoReset(sbd, chat.id)
  }

  @Test func aHandedWaitStillResolvesAfterTheClear() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)
    let kid = try finishedTask(sbd, chat, wait: "done")

    try sbd.sb("operator", "clear")
    try waitForReset(sbd, chat.id)

    let op = try handoff.theOperator(sbd)
    #expect(op.waits.map(\.session?.id) == [kid.id])
    #expect(op.waits.map(\.handedFrom?.id) == [chat.id])
    try sbd.sb("done", kid.id)
    try sbd.waitFor(op.id, "the handed wait's resolution", timeout: 30) { $0.waits.isEmpty }
  }

  // MARK: The tick

  @Test func theTickClearsAFinishedTaskAfterItsIdleTime() throws {
    let sbd = try Instance()
    try setChat(sbd, ["clearAfterIdleSeconds": 60])
    let (chat, _) = try finishedChat(sbd)

    let reset = try waitForReset(sbd, chat.id, step: 10_000)

    #expect(reset.data["reason"]?.string == "idle", "\(reset.data.text)")
  }

  @Test func zeroIdleSecondsKeepsAFinishedTask() throws {
    let sbd = try Instance()
    try setChat(sbd, ["clearAfterIdleSeconds": 0, "staleTaskSeconds": 0])
    let (chat, _) = try finishedChat(sbd)

    try expectNoReset(sbd, chat.id, step: 3_600_000)
  }

  @Test func theTickKeepsAFinishedTaskByDefault() throws {
    let sbd = try Instance()
    let (chat, _) = try finishedChat(sbd)

    try expectNoReset(sbd, chat.id, step: 86_400_000)
  }

  @Test func theTickKeepsAnOpenTaskByDefault() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)

    try expectNoReset(sbd, chat.id, step: 86_400_000)
  }

  @Test func theTickClearsAnOpenTaskAfterItsStaleTime() throws {
    let sbd = try Instance()
    try setChat(sbd, ["staleTaskSeconds": 60])
    let chat = try chats.idleChat(sbd)

    let reset = try waitForReset(sbd, chat.id, step: 10_000)

    #expect(reset.data["reason"]?.string == "stale", "\(reset.data.text)")
  }

  @Test func anOpenTaskIsNotClearedAtTheIdleTime() throws {
    let sbd = try Instance()
    try setChat(sbd, ["clearAfterIdleSeconds": 60])
    let chat = try chats.idleChat(sbd)

    try expectNoReset(sbd, chat.id, step: 30_000)
  }

  // MARK: The offer at a large context

  @Test func theChatOffersANewTaskAtItsHintTokens() throws {
    let sbd = try Instance()
    let chat = try chats.idleChat(sbd)

    try sbd.sb("operator", "context 101000")

    let after = try sbd.waitFor(chat.id, "the chat's context size", timeout: 30) { $0.contextTokens == 101_000 }
    #expect(after.endHint?.reason == .context, "\(String(describing: after.endHint))")
  }

  @Test func zeroHintTokensTurnsTheContextOfferOff() throws {
    let sbd = try Instance()
    try setChat(sbd, ["hintTokens": 0])
    let chat = try chats.idleChat(sbd)

    try sbd.sb("operator", "context 250000")

    let after = try sbd.waitFor(chat.id, "the chat's context size", timeout: 30) { $0.contextTokens == 250_000 }
    #expect(after.endHint == nil, "\(String(describing: after.endHint))")
  }

  // MARK: sb operator tasks

  @Test func tasksListsNewestFirstWithEachSessionsStateOrRemoved() throws {
    let sbd = try Instance()
    let (chat, kid) = try finishedChat(sbd)
    let second = try finishedTask(sbd, chat, name: "second", summary: "Started second")
    try sbd.sb("rm", kid.id)

    let tasks = try decode([OperatorTask].self, sbd.sb("operator", "tasks", "--json"))

    #expect(tasks.map(\.summary) == ["Started second", "Started kid"])
    #expect(tasks.first?.sessions.map(\.id) == [kid.id, second.id])
    #expect(tasks.first?.sessions.first?.state == nil)
    #expect(tasks.first?.sessions.first?.name == "kid")
    #expect(tasks.first?.sessions.last?.state != nil)
  }

  /// A snooze changes the state that `sb get` shows and not the state that sbd tracks.
  @Test func tasksGiveASnoozedSessionTheStateThatGetShows() throws {
    let sbd = try Instance()
    let (_, kid) = try finishedChat(sbd)
    try sbd.waitForReply(kid)
    try sbd.sb("snooze", kid.id)

    let shown = try sbd.get(kid.id).state
    let tasks = try decode([OperatorTask].self, sbd.sb("operator", "tasks", "--json"))

    #expect(shown == .waiting)
    #expect(tasks.first?.sessions.map(\.state) == [shown])
  }

  @Test func tasksPrintsOneLinePerTaskAndPerSession() throws {
    let sbd = try Instance()
    let (_, kid) = try finishedChat(sbd)

    let out = try sbd.sb("operator", "tasks")

    #expect(out.contains("Started kid"), "\(out)")
    #expect(out.contains("    kid (\(kid.id))"), "\(out)")
  }
}
