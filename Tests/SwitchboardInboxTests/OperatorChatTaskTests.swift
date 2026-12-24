import Foundation
import Testing

@testable import SwitchboardCore

/// The Operator chat's tasks: the `task-done` fold, when sbd clears the chat's context, what blocks a clear, the offer
/// of a new task, the summaries, the start digest, and the config.json settings that set the limits.
@Suite struct OperatorChatTaskTests {
  static let t0: Int64 = 1_700_000_000_000
  static let minute: Int64 = 60_000

  static func event(_ kind: String, t: Int64 = t0, _ data: JSON = [:]) -> Event {
    Event(id: 0, session: "oc1", t: t, kind: kind, data: data)
  }

  static func taskDone(_ summary: String = "Started kid", t: Int64 = t0, sessions: [TaskSession] = []) -> Event {
    event(TaskDone.event, t: t, TaskDone.data(summary: summary, sessions: sessions))
  }

  static func folded(_ events: [Event]) -> SessionFacts {
    var f = SessionFacts()
    for e in events { f.apply(e) }
    return f
  }

  // MARK: The fold

  @Test func taskDoneSetsTheFinishedTaskWithItsSummaryAndSessions() {
    let kid = TaskSession(id: "k1", name: "kid")

    let f = Self.folded([Self.taskDone("Started kid", t: Self.t0 + 5, sessions: [kid])])

    #expect(f.taskDone?.value == TaskDone(t: Self.t0 + 5, summary: "Started kid", sessions: [kid]))
  }

  @Test func theUsersMessageReopensTheTask() {
    let f = Self.folded([Self.taskDone(), Self.event("sent", t: Self.t0 + 1, ["text": "more", "by": "you"])])

    #expect(f.taskDone == nil)
  }

  @Test(arguments: ["sbd", "claude"])
  func aMessageThatTheUserDidNotWriteKeepsTheTaskDone(_ by: String) {
    let f = Self.folded([Self.taskDone(), Self.event("sent", t: Self.t0 + 1, ["text": "x", "by": .string(by)])])

    #expect(f.taskDone != nil)
  }

  /// A prompt that the user types in the chat's terminal records no `sent`.
  @Test func thePromptThatTheUserTypesReopensTheTask() {
    let f = Self.folded([Self.taskDone(), Self.event("UserPromptSubmit", t: Self.t0 + 1, ["prompt": "more"])])

    #expect(f.taskDone == nil)
  }

  /// A message that the user sends during the turn records `sent` before that turn's `task-done`.
  @Test func theUsersQueuedMessageReopensTheTaskWhenItArrives() {
    let f = Self.folded([
      Self.event("sent", ["text": "more", "by": "you"]), Self.taskDone(t: Self.t0 + 1),
      Self.event("UserPromptSubmit", t: Self.t0 + 2, ["prompt": "more"]),
    ])

    #expect(f.taskDone == nil)
  }

  @Test func sbdsOwnPromptKeepsTheTaskDone() {
    let f = Self.folded([
      Self.taskDone(), Self.event("sent", t: Self.t0 + 1, ["text": "status", "by": "sbd"]),
      Self.event("UserPromptSubmit", t: Self.t0 + 2, ["prompt": "status"]),
    ])

    #expect(f.taskDone != nil)
  }

  @Test func aConversationResetClearsTheTaskAndTheContextSize() {
    let f = Self.folded([
      Self.event("context", ["tokens": 70_000]), Self.taskDone(),
      Self.event(ConversationReset.event, t: Self.t0 + 1, ["from": "a", "to": "b", "turns": 3, "reason": "user"]),
    ])

    #expect(f.taskDone == nil)
    #expect(f.contextTokens == nil)
  }

  /// An event log from before the `reason` field replays: the reset still clears the task and starts a conversation.
  @Test func aResetWithoutAReasonReplays() {
    let f = Self.folded([
      Self.event("UserPromptSubmit", ["prompt": "hi"]), Self.taskDone(),
      Self.event(ConversationReset.event, t: Self.t0 + 9, ["from": "a", "to": "b", "turns": 1]),
    ])

    #expect(f.taskDone == nil)
    #expect(f.turnsSinceReset == 0)
    #expect(f.conversationStarted == Self.t0 + 9)
    #expect(f.pastConversations == ["a"])
  }

  /// The user's `/clear` in the pane starts an empty conversation, so it ends the task and starts the
  /// conversation's turn count and age again. Every other start keeps the conversation, and the task with it.
  @Test(arguments: [("clear", false), ("compact", true), ("startup", true), ("resume", true)])
  func onlyAStartFromClearEndsTheTask(_ source: String, _ kept: Bool) {
    let f = Self.folded([
      Self.event("UserPromptSubmit", ["prompt": "hi"]), Self.taskDone(),
      Self.event("SessionStart", t: Self.t0 + 1, ["source": .string(source)]),
    ])

    #expect((f.taskDone != nil) == kept)
    #expect(f.turnsSinceReset == (kept ? 1 : 0))
    #expect(f.conversationStarted == (kept ? nil : Self.t0 + 1))
    #expect((OperatorChat.clearDue(f, now: Self.t0 + 10 * 86_400_000, settings: Self.settings) != nil) == kept)
  }

  // MARK: The summaries

  @Test func aSummaryIsOneLineOfAtMost200Characters() throws {
    let summary = try #require(OperatorChat.summary("Started kid\n\nand " + String(repeating: "x", count: 300)))

    #expect(!summary.contains("\n"))
    #expect(summary.count == OperatorChat.maxSummary)
    #expect(summary.hasPrefix("Started kid and x"))
  }

  @Test(arguments: ["", "  ", "\n\n"])
  func aSummaryWithoutTextIsNone(_ text: String) {
    #expect(OperatorChat.summary(text) == nil)
  }

  @Test(arguments: [
    (["kid"], "Started kid"), (["a", "b"], "Started a and b"), (["a", "b", "c"], "Started a, b, and c"),
  ])
  func sbdsSummaryNamesTheSessionsThatTheTurnStarted(_ c: ([String], String)) {
    #expect(OperatorChat.startedSummary(c.0) == c.1)
  }

  // MARK: What blocks a clear

  static func blocker(_ change: (inout SessionFacts) -> Void, messageOnItsWay: Bool = false) -> String? {
    var f = SessionFacts()
    change(&f)
    return OperatorChat.clearBlocker(f, messageOnItsWay: messageOnItsWay)
  }

  @Test func aQuietChatHasNoBlocker() {
    #expect(Self.blocker { _ in } == nil)
  }

  @Test func aRunningTurnBlocksAClear() {
    #expect(Self.blocker { $0.turnRunning = true } == "a turn is running")
  }

  @Test func aRunningSubagentBlocksAClear() {
    #expect(Self.blocker { $0.subagents = ["a1"] } == "a turn is running")
  }

  @Test func aBackgroundJobBlocksAClear() {
    #expect(Self.blocker { $0.jobs = 1 } == "a background job is running")
  }

  @Test func aMessageOnItsWayBlocksAClear() {
    #expect(Self.blocker({ _ in }, messageOnItsWay: true) == "a message is on its way to the Operator")
  }

  @Test func anOpenQuestionBlocksAClear() {
    #expect(
      Self.blocker { $0.openQuestion = ToolCall(tool: "AskUserQuestion", summary: "Which?", since: Self.t0) }
        == "a card waits for your answer")
  }

  @Test func anOpenPermissionPromptBlocksAClear() {
    #expect(
      Self.blocker { $0.openPermission = ToolCall(tool: "Bash", summary: "ls", since: Self.t0) }
        == "a card waits for your answer")
  }

  @Test func anOpenCardBlocksAClear() throws {
    let card = try suggestionCard(nil)
    #expect(Self.blocker { $0.cards = [card] } == "a card waits for your answer")
  }

  // MARK: When sbd clears on its own

  /// Limits of 15 minutes for a finished task and one day for an unfinished one. Both are off by default.
  static let settings = {
    var s = OperatorChatSettings()
    s.clearAfterIdleSeconds = 900
    s.staleTaskSeconds = 86_400
    return s
  }()

  /// Facts with one turn, the user's last message at `touched`, and a task done at `done` when given.
  static func facts(touched: Int64 = t0, done: Int64? = nil) -> SessionFacts {
    var f = SessionFacts()
    f.turnsSinceReset = 1
    f.lastTouched = touched
    if let done { f.taskDone = Box(TaskDone(t: done, summary: "Started kid", sessions: [])) }
    return f
  }

  static func due(_ f: SessionFacts, after ms: Int64, from: Int64 = t0, settings: OperatorChatSettings = settings)
    -> OperatorChat.ClearReason?
  {
    OperatorChat.clearDue(f, now: from + ms, settings: settings)
  }

  @Test func aFinishedTaskClearsAfter15IdleMinutes() {
    #expect(Self.due(Self.facts(done: Self.t0), after: 15 * Self.minute) == .idle)
  }

  @Test func aFinishedTaskStaysForLessThan15IdleMinutes() {
    #expect(Self.due(Self.facts(done: Self.t0), after: 15 * Self.minute - 1) == nil)
  }

  /// The idle time counts from the task's end, not from the user's last message before it.
  @Test func theIdleTimeCountsFromTheTasksEnd() {
    let f = Self.facts(touched: Self.t0, done: Self.t0 + 10 * Self.minute)

    #expect(Self.due(f, after: 20 * Self.minute) == nil)
    #expect(Self.due(f, after: 25 * Self.minute) == .idle)
  }

  @Test func anOpenTaskClearsAfterADayWithoutAMessage() {
    #expect(Self.due(Self.facts(), after: 86_400_000) == .stale)
  }

  @Test func anOpenTaskStaysForLessThanADay() {
    #expect(Self.due(Self.facts(), after: 86_400_000 - 1) == nil)
  }

  @Test func anOpenTaskIsNotIdleAfter15Minutes() {
    #expect(Self.due(Self.facts(), after: 15 * Self.minute) == nil)
  }

  @Test(arguments: [nil, t0])
  func theDefaultsNeverClear(_ done: Int64?) {
    #expect(Self.due(Self.facts(done: done), after: 365 * 86_400_000, settings: OperatorChatSettings()) == nil)
  }

  @Test func eachLimitWorksWithoutTheOther() {
    var idle = OperatorChatSettings()
    idle.clearAfterIdleSeconds = 60
    var stale = OperatorChatSettings()
    stale.staleTaskSeconds = 60

    #expect(Self.due(Self.facts(done: Self.t0), after: Self.minute, settings: idle) == .idle)
    #expect(Self.due(Self.facts(), after: 10 * 86_400_000, settings: idle) == nil)
    #expect(Self.due(Self.facts(), after: Self.minute, settings: stale) == .stale)
    #expect(Self.due(Self.facts(done: Self.t0), after: 10 * 86_400_000, settings: stale) == nil)
  }

  @Test(arguments: [0, -1])
  func zeroIdleSecondsTurnsTheIdleClearOff(_ seconds: Int) {
    var settings = Self.settings
    settings.clearAfterIdleSeconds = seconds

    #expect(Self.due(Self.facts(done: Self.t0), after: 10 * 86_400_000, settings: settings) == nil)
  }

  @Test(arguments: [0, -1])
  func zeroStaleSecondsTurnsTheStaleClearOff(_ seconds: Int) {
    var settings = Self.settings
    settings.staleTaskSeconds = seconds

    #expect(Self.due(Self.facts(), after: 10 * 86_400_000, settings: settings) == nil)
  }

  /// A limit too large for milliseconds in an Int64 never passes and does not trap.
  @Test func anOversizedLimitNeverClears() {
    var settings = Self.settings
    settings.clearAfterIdleSeconds = Int.max
    settings.staleTaskSeconds = Int.max

    #expect(Self.due(Self.facts(done: Self.t0), after: 10 * 86_400_000, settings: settings) == nil)
    #expect(Self.due(Self.facts(), after: 10 * 86_400_000, settings: settings) == nil)
  }

  @Test func aConversationWithoutATurnHasNothingToClear() {
    var f = Self.facts(done: Self.t0)
    f.turnsSinceReset = 0

    #expect(Self.due(f, after: 10 * 86_400_000) == nil)
  }

  /// A conversation that sbd cleared counts from its start, so an old message never clears the new one at once.
  @Test func theStaleTimeCountsFromTheConversationsStart() {
    var f = Self.facts(touched: Self.t0)
    f.conversationStarted = Self.t0 + 86_400_000

    #expect(Self.due(f, after: 86_400_000 + 1000) == nil)
  }

  /// One case of the time that a limit of 60 seconds counts from. Each time is in seconds after `t0`.
  struct TimerRow: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var touched: Int64 = 0
    var done: Int64? = nil
    var turnEnd: Int64? = nil
    var limit = 60
    let now: Int64
    let expected: OperatorChat.ClearReason?
  }

  static let timerRows: [TimerRow] = [
    TimerRow(testDescription: "an open task, no turn end, at the limit", now: 60, expected: .stale),
    TimerRow(testDescription: "an open task, 1 s after a 70 s turn", turnEnd: 70, now: 71, expected: nil),
    TimerRow(testDescription: "an open task, 59 s after a 70 s turn", turnEnd: 70, now: 129, expected: nil),
    TimerRow(testDescription: "an open task, 60 s after a 70 s turn", turnEnd: 70, now: 130, expected: .stale),
    TimerRow(
      testDescription: "a task done early in a 70 s turn, 30 s after the turn", done: 5, turnEnd: 70, now: 100,
      expected: nil),
    TimerRow(
      testDescription: "a task done early in a 70 s turn, 60 s after the turn", done: 5, turnEnd: 70, now: 130,
      expected: .idle),
    TimerRow(
      testDescription: "a message after the last turn's end, 59 s after the message", touched: 100, turnEnd: 50,
      now: 159, expected: nil),
    TimerRow(
      testDescription: "a message after the last turn's end, 60 s after the message", touched: 100, turnEnd: 50,
      now: 160, expected: .stale),
    TimerRow(testDescription: "a limit of 0 after a 70 s turn", turnEnd: 70, limit: 0, now: 10_000, expected: nil),
  ]

  /// The time that a turn ran is not time without a message, so both limits count from the turn's end at the earliest.
  @Test(arguments: timerRows) func theLimitsCountFromTheLatestOfTheMessageTheTaskAndTheTurnsEnd(_ row: TimerRow) {
    var f = Self.facts(touched: Self.t0 + row.touched * 1000, done: row.done.map { Self.t0 + $0 * 1000 })
    f.lastTurnEnd = row.turnEnd.map { Self.t0 + $0 * 1000 }
    var settings = Self.settings
    settings.clearAfterIdleSeconds = row.limit
    settings.staleTaskSeconds = row.limit

    #expect(Self.due(f, after: row.now * 1000, settings: settings) == row.expected)
  }

  // MARK: The offer

  static func offer(
    task: TaskDone? = nil, inTurnOrJob: Bool = false, messageOnItsWay: Bool = false, needsMe: Bool = false,
    tokens: Int? = nil, threshold: Int = OperatorChatSettings().hintTokens, dismissed: String? = nil
  ) -> EndHint? {
    EndHint.evaluate(
      .task(task), inTurnOrJob: inTurnOrJob, messageOnItsWay: messageOnItsWay, needsMe: needsMe, contextTokens: tokens,
      threshold: threshold, dismissed: dismissed)
  }

  static let done = TaskDone(t: t0, summary: "Started poller-fixed-order", sessions: [])

  @Test func aFinishedTaskOffersANewTaskWithItsSummary() {
    #expect(
      Self.offer(task: Self.done)
        == EndHint(
          reason: .task, key: "task:\(Self.t0)",
          text: "Started poller-fixed-order. Type a follow-up, or start a new task."))
  }

  @Test func aSummaryThatEndsWithAPeriodGetsNoSecondOne() {
    let task = TaskDone(t: Self.t0, summary: "Answered.", sessions: [])

    #expect(Self.offer(task: task)?.text == "Answered. Type a follow-up, or start a new task.")
  }

  @Test(arguments: ["Done?", "Done!"])
  func aSummaryThatEndsAQuestionOrExclamationGetsNoPeriod(_ summary: String) {
    let task = TaskDone(t: Self.t0, summary: summary, sessions: [])

    #expect(Self.offer(task: task)?.text == "\(summary) Type a follow-up, or start a new task.")
  }

  @Test func aDismissedTaskOfferStaysHiddenUntilTheNextTaskEnds() {
    let next = TaskDone(t: Self.t0 + 1, summary: "Next", sessions: [])

    #expect(Self.offer(task: Self.done, dismissed: "task:\(Self.t0)") == nil)
    #expect(Self.offer(task: next, dismissed: "task:\(Self.t0)")?.reason == .task)
  }

  @Test func aLargeContextOffersANewTask() {
    let offer = Self.offer(tokens: 101_000)

    #expect(offer?.reason == .context)
    #expect(offer?.text == "This task's context is 101k tokens, and each turn re-reads it. Start a new task.")
    #expect(offer?.tokens == 101_000)
  }

  @Test func aContextBelowTheThresholdOffersNothing() {
    #expect(Self.offer(tokens: 99_999) == nil)
  }

  @Test func aZeroThresholdTurnsTheContextOfferOff() {
    #expect(Self.offer(tokens: 500_000, threshold: 0) == nil)
  }

  @Test func theTaskOfferWinsOverTheContextOffer() {
    #expect(Self.offer(task: Self.done, tokens: 500_000)?.reason == .task)
  }

  @Test(arguments: [(true, false, false), (false, true, false), (false, false, true)])
  func noOfferShowsUnlessTheChatIsQuiet(_ c: (Bool, Bool, Bool)) {
    #expect(Self.offer(task: Self.done, inTurnOrJob: c.0, messageOnItsWay: c.1, needsMe: c.2, tokens: 500_000) == nil)
  }

  // MARK: config.json

  private static func config(_ text: String) throws -> Config { try JSONCoding.decode(Config.self, from: text) }

  @Test func theDefaultsKeepTheConversation() {
    let s = OperatorChatSettings()

    #expect(s.hintTokens == 100_000)
    #expect(s.clearAfterIdleSeconds == 0)
    #expect(s.staleTaskSeconds == 0)
    #expect(s.recentTasks == 5)
  }

  @Test func configReadsTheTaskSettings() throws {
    let s = try Self.config(
      #"{"operatorChat": {"hintTokens": 1, "clearAfterIdleSeconds": 2, "staleTaskSeconds": 3, "recentTasks": 4}}"#
    ).operatorChat

    let values: [Int] = [s.hintTokens, s.clearAfterIdleSeconds, s.staleTaskSeconds, s.recentTasks]
    #expect(values == [1, 2, 3, 4])
  }

  @Test(arguments: [#""60""#, "1.5", "true", "[]", "{}"])
  func aBadValueKeepsEachDefaultAndTheOtherValues(_ value: String) throws {
    let s = try Self.config(
      #"{"operatorChat": {"model": "haiku", "hintTokens": \#(value), "clearAfterIdleSeconds": \#(value), "staleTaskSeconds": \#(value), "recentTasks": \#(value)}}"#
    ).operatorChat

    #expect(s.model == "haiku")
    #expect(s.hintTokens == 100_000)
    #expect(s.clearAfterIdleSeconds == 0)
    #expect(s.staleTaskSeconds == 0)
    #expect(s.recentTasks == 5)
  }

  @Test func theSettingsEncodeAndDecodeTheSame() throws {
    var s = OperatorChatSettings()
    s.hintTokens = 1
    s.clearAfterIdleSeconds = 2
    s.staleTaskSeconds = 3
    s.recentTasks = 4

    #expect(try JSONCoding.convert(s, to: OperatorChatSettings.self) == s)
  }

  // MARK: The start digest

  static func account(_ name: String, active: Bool) -> AccountInfo {
    AccountInfo(name: name, folder: "/Users/u/.claude-\(name)", active: active, sessions: 0)
  }

  static func digest(sessions: Int, repositories: Int, projects: Int, tasks: Int, long: Bool)
    -> OperatorChat.StartDigest
  {
    let word = long ? String(repeating: "w", count: 120) : "w"
    var d = OperatorChat.StartDigest()
    for i in 0..<sessions { d.counts[AttentionState.allCases[i % AttentionState.allCases.count], default: 0] += 1 }
    d.inbox = sessions
    d.tasks = (0..<tasks).map { i in
      .init(
        t: 0, summary: String(repeating: "s", count: 400),
        sessions: (0..<sessions).map {
          OperatorTask.Started(id: "swb_\($0)", name: "\(word)-\(i)-\($0)", state: $0 % 2 == 0 ? .working : nil)
        })
    }
    d.repositories = (0..<repositories).map { "\(word)-owner/\(word)-repo-\($0)" }
    d.projects = (0..<projects).map { .init(name: "\(word)-project-\($0)", account: "\(word)-account") }
    d.accounts = (0..<projects).map { Self.account("\(word)-account-\($0)", active: $0 == 0) }
    d.model = "opus"
    d.branchPrefix = "haacked/"
    d.autoMode = true
    return d
  }

  @Test(arguments: [false, true])
  func theDigestStaysUnder6000CharactersWithAFullStore(_ long: Bool) {
    let text = OperatorChat.startText(
      Self.digest(sessions: 100, repositories: 30, projects: 20, tasks: 5, long: long))

    #expect(text.count < 6000, "\(text.count) characters")
  }

  /// The digest fits `digestMax` characters for any number of tasks, and keeps the newest tasks that fit.
  @Test(arguments: [0, 5, 30, 100], [false, true])
  func theDigestFitsItsLimitForAnyNumberOfTasks(_ tasks: Int, _ long: Bool) {
    let text = OperatorChat.startText(
      Self.digest(sessions: 100, repositories: 30, projects: 20, tasks: tasks, long: long))

    #expect(text.count <= OperatorChat.digestMax, "\(text.count) characters")
    #expect(text.hasSuffix("Defaults: model opus, branchPrefix haacked/, autoMode on."))
    let listed = text.split(separator: "\n").count { $0.hasPrefix("- ") }
    #expect(tasks > 5 ? (5...tasks).contains(listed) : listed == tasks, "\(listed) of \(tasks) tasks")
  }

  @Test func aDigestWithMoreTasksThanFitDropsTheOldest() {
    var d = OperatorChat.StartDigest()
    d.tasks = (0..<30).map { .init(t: 0, summary: "\($0) " + String(repeating: "s", count: 197), sessions: []) }

    let lines = OperatorChat.startText(d).split(separator: "\n").filter { $0.hasPrefix("- ") }

    #expect(OperatorChat.startText(d).count <= OperatorChat.digestMax)
    #expect(lines.count < 30)
    #expect(lines.map { $0.dropFirst(2).prefix { $0 != " " } } == (0..<lines.count).map { Substring("\($0)") })
  }

  /// One case of the accounts line: how many accounts the store holds and which one is active.
  struct AccountsRow: Sendable, CustomTestStringConvertible {
    let count: Int
    let active: Int?
    let line: String?
    var testDescription: String { "\(count) accounts, active \(active.map(String.init) ?? "none")" }
  }

  static let accountsRows: [AccountsRow] = [
    AccountsRow(count: 0, active: nil, line: nil),
    AccountsRow(count: 1, active: 0, line: "Accounts: a0 (active)."),
    AccountsRow(count: 2, active: nil, line: "Accounts: a0, a1."),
    AccountsRow(count: 10, active: 9, line: "Accounts: a0, a1, a2, a3, a4, a5, a6, a7, a8, a9 (active)."),
    AccountsRow(count: 11, active: 0, line: "Accounts: a0 (active), a1, a2, a3, a4, a5, a6, a7, a8, a9, and 1 more."),
    AccountsRow(count: 11, active: 10, line: "Accounts: a0, a1, a2, a3, a4, a5, a6, a7, a8, a10 (active), and 1 more."),
    AccountsRow(count: 14, active: 12, line: "Accounts: a0, a1, a2, a3, a4, a5, a6, a7, a8, a12 (active), and 4 more."),
    AccountsRow(count: 12, active: nil, line: "Accounts: a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, and 2 more."),
  ]

  /// The digest names the active account even when more accounts exist than it lists.
  @Test(arguments: accountsRows) func theDigestAlwaysNamesTheActiveAccount(_ row: AccountsRow) {
    var d = OperatorChat.StartDigest()
    d.accounts = (0..<row.count).map { Self.account("a\($0)", active: $0 == row.active) }

    let line = OperatorChat.startText(d).split(separator: "\n").first { $0.hasPrefix("Accounts:") }

    #expect(line.map(String.init) == row.line)
  }

  @Test func theDigestListsEveryPart() {
    var d = OperatorChat.StartDigest()
    d.counts = [.needsYou: 2, .working: 3]
    d.inbox = 2
    d.tasks = [
      .init(
        t: 0, summary: "Started kid",
        sessions: [
          .init(id: "swb_1", name: "kid", state: .working), .init(id: "swb_2", name: "gone", state: nil),
        ])
    ]
    d.repositories = ["haacked/switchboard", "PostHog/posthog"]
    d.projects = [.init(name: "Billing", account: "work"), .init(name: "Docs", account: nil)]
    d.accounts = [Self.account("personal", active: true), Self.account("work", active: false)]
    d.model = "opus"
    d.branchPrefix = "haacked/"
    d.autoMode = true

    #expect(
      OperatorChat.startText(d) == """
        Switchboard: the state as this task starts.
        Sessions: 2 Needs you, 3 Working.
        Inbox: 2 items.
        Recent tasks, newest first:
        - Started kid: kid (swb_1) Working; gone (swb_2) removed
        Repositories, most recently used first: haacked/switchboard, PostHog/posthog.
        Projects: Billing (account work), Docs.
        Accounts: personal (active), work.
        Defaults: model opus, branchPrefix haacked/, autoMode on.
        """)
  }

  @Test func anEmptyStoreGetsAShortDigest() {
    var d = OperatorChat.StartDigest()
    d.model = "opus"

    #expect(
      OperatorChat.startText(d) == """
        Switchboard: the state as this task starts.
        Sessions: none.
        Inbox: 0 items.
        Defaults: model opus, branchPrefix none, autoMode off.
        """)
  }

  @Test func aTaskWithManySessionsNamesThreeAndCountsTheRest() {
    var d = OperatorChat.StartDigest()
    d.tasks = [
      .init(
        t: 0, summary: "Started five", sessions: (1...5).map { .init(id: "s\($0)", name: "n\($0)", state: .working) })
    ]

    #expect(
      OperatorChat.startText(d).contains(
        "- Started five: n1 (s1) Working; n2 (s2) Working; n3 (s3) Working, and 2 more"))
  }
}
