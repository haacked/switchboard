import Foundation
import Testing

@testable import SwitchboardCore

/// A shape of what a session holds when its turn ends or stops, and whether
/// a work session and a conversation (the Manager, a group chat, or the Operator chat) with it reach the Inbox.
struct InboxShape: CustomTestStringConvertible, Sendable {
  var name: String
  var events: @Sendable () throws -> [Event]
  var done = false
  var work: Bool
  var conversation: Bool
  var testDescription: String { name }
}

private let reply = [event("UserPromptSubmit", 0, ["prompt": "go"]), stop(5, 1, proseQuestion)]

private let permissionDialog = [
  event("UserPromptSubmit", 0, ["prompt": "go"]),
  event("Notification", 1, ["notification_type": "permission_prompt", "message": "Allow Bash?"]),
]

/// A resume that claude refused for Code Mode, as sbd records it after it reads the dead pane. sbd retries a refusal
/// with `retry` at once, so only a refusal without it leaves the session Needs you.
func codeModeRefusedResume(retry: Bool = false, prompt: String? = nil) -> [Event] {
  let prompt = prompt.map(JSON.string) ?? .null
  return [
    event("resumed", 1, ["trigger": "send", "prompt": prompt]),
    event(
      "code_mode_refused", 2,
      [
        "cause": .string(CodeModeRefusal.settings.rawValue), "retry": .bool(retry), "launch": 1, "prompt": prompt,
      ]),
  ]
}

/// A turn that claude stopped with a StopFailure of `error`. sbd stamps the session's account folder on the event.
func stoppedTurn(error: String = "authentication_failed") -> [Event] {
  let message = error == "authentication_failed" ? "Login reached its time limit · Please run /login" : "API Error: 429"
  return [
    event("UserPromptSubmit", 0, ["prompt": "go"]),
    event(
      "StopFailure", 1,
      ["error": .string(error), "last_assistant_message": .string(message), "account": "/accounts/.claude-orchid"]),
  ]
}

/// What a work session's last turn left before its claude was blocked, and the item that the session then shows.
struct BlockedWorkShape: CustomTestStringConvertible, Sendable {
  enum Left: String, CaseIterable, Sendable { case nothing, summaryCard, replyThatAsks, plainReply }

  var blocked: BlockedClaude
  var left: Left
  /// The source of the session's item.
  var source: TriageSource
  var testDescription: String { "\(left.rawValue), then \(blocked)" }

  /// `sessionCard` with a reply that the session drafted to a review comment.
  static let draftedCard: TriageSummary = {
    var card = sessionCard
    card.drafts = [
      TriageDraft(
        label: "Reply to ann", text: "Good catch, fixed.",
        replyTo: "https://github.com/a/b/pull/42#discussion_r1")
    ]
    return card
  }()

  func facts(sendCard: Bool) throws -> SessionFacts {
    let prompt = event("UserPromptSubmit", 0, ["prompt": "go"])
    let turn: [Event] =
      switch left {
      case .nothing: []
      case .summaryCard: [prompt, try summaryEvent(22, 1, Self.draftedCard), stop(23, 2, "Opened #42.")]
      case .replyThatAsks: [prompt, stop(23, 2, proseQuestion)]
      case .plainReply: [prompt, stop(23, 2, "Pushed.")]
      }
    // A failed login's own prompt would drop what the turn before it left.
    let block = blocked == .loginFailure && left != .nothing ? Array(blocked.events.dropFirst()) : blocked.events
    return SwitchboardTestSupport.facts((sendCard ? [TriageConversations.earlySend] : []) + turn + block)
  }
}

let blockedWorkShapes: [BlockedWorkShape] = BlockedClaude.allCases.flatMap { blocked in
  [
    BlockedWorkShape(blocked: blocked, left: .nothing, source: .rule),
    BlockedWorkShape(blocked: blocked, left: .summaryCard, source: .session),
    // Claude never got the held message or the launch's prompt, so the block leads the question that came before it.
    BlockedWorkShape(
      blocked: blocked, left: .replyThatAsks,
      source: [.promptBoxMissing, .startupScreen, .startupExit].contains(blocked) ? .rule : .fallback),
    BlockedWorkShape(blocked: blocked, left: .plainReply, source: .rule),
  ]
}

/// What sbd records when the screen of a session with a held message shows no prompt box, and when the box is back.
func promptBoxEvent(_ t: Int64, shown: Bool) -> Event { event("prompt_box", t, ["shown": .bool(shown)]) }

/// What sbd records when a launch's screen shows something that it can't read, and when it can read the screen again.
func startupScreenEvent(_ t: Int64, known: Bool) -> Event { event("startup_screen", t, ["known": .bool(known)]) }

/// A launch whose claude shows a screen that sbd can't read.
func unreadLaunch(_ kind: String = "started", prompt: String? = "hello") -> [Event] {
  [
    event(kind, 1, ["prompt": prompt.map(JSON.string) ?? .null]), event("running", 2),
    startupScreenEvent(5, known: false),
  ]
}

/// A claude that can't go on until the user fixes something (#647), and the event after which it runs again.
enum BlockedClaude: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case trustExit, codeModeRefusal, loginFailure, promptBoxMissing, startupScreen, startupExit

  var events: [Event] {
    switch self {
    case .trustExit: trustLaunch() + [trustClosed(5)]
    case .codeModeRefusal: codeModeRefusedResume()
    case .loginFailure: stoppedTurn()
    case .promptBoxMissing: [promptBoxEvent(5, shown: false)]
    case .startupScreen: unreadLaunch()
    case .startupExit: unreadLaunch() + [event("exited", 6)]
    }
  }

  /// A launch, a resume, the user's next prompt, a prompt box that is back, or a startup screen that sbd can read.
  /// `SessionFacts.apply` clears the trust exit and the refusal on `started` and `resumed`, and the failed login on a
  /// prompt.
  var clearing: Event {
    switch self {
    case .trustExit: event("started", 10, ["prompt": "hello"])
    case .codeModeRefusal: event("resumed", 10, ["trigger": "send"])
    case .loginFailure: event("UserPromptSubmit", 10, ["prompt": "try again"])
    case .promptBoxMissing: promptBoxEvent(10, shown: true)
    case .startupScreen: startupScreenEvent(10, known: true)
    case .startupExit: event("started", 10, ["prompt": "hello"])
    }
  }

  var testDescription: String { rawValue }
}

let inboxShapes: [InboxShape] = [
  InboxShape(name: "a reply", events: { reply }, work: true, conversation: false),
  InboxShape(name: "a summary of the reply", events: { reply + [triageEvent(5)] }, work: true, conversation: false),
  InboxShape(
    name: "an sb summary set card", events: { [try summaryEvent(9, 2, sessionCard)] }, work: true,
    conversation: false),
  InboxShape(name: "a send card", events: { [sendPending()] }, work: true, conversation: false),
  InboxShape(name: "a permission card", events: { permissionTurn() }, work: true, conversation: true),
  InboxShape(name: "a question card", events: { questionTurn() }, work: true, conversation: true),
  InboxShape(name: "a trust card", events: { trustLaunch() }, work: true, conversation: true),
  // A group chat proposes a script for a member, and only the Inbox shows the chat's card.
  InboxShape(name: "a script card", events: { [scriptProposed()] }, work: true, conversation: true),
  InboxShape(
    name: "a send card, then a permission card", events: { [sendPending()] + permissionTurn() }, work: true,
    conversation: true),
  InboxShape(
    name: "a permission card, then a send card", events: { permissionTurn() + [sendPending()] }, work: true,
    conversation: true),
  InboxShape(
    name: "a send card and a permission dialog without a card",
    events: {
      [
        sendPending(), event("UserPromptSubmit", 11, ["prompt": "go"]),
        event("Notification", 12, ["notification_type": "permission_prompt", "message": "Allow Bash?"]),
      ]
    }, work: true, conversation: true),
  InboxShape(
    name: "a send card and a dialog whose card's hook closed",
    events: { [sendPending()] + fetchTurn() + [event("card_closed", 11, ["card": 3])] }, work: true,
    conversation: true),
  InboxShape(name: "a permission dialog without a card", events: { permissionDialog }, work: true, conversation: true),
  InboxShape(
    name: "a question dialog without a card",
    events: { [event("UserPromptSubmit", 0, ["prompt": "go"]), event("PreToolUse", 1, ask())] }, work: true,
    conversation: true),
  InboxShape(
    name: "an exit at the trust dialog", events: { BlockedClaude.trustExit.events }, work: true, conversation: true),
  // A card that doesn't block never outranks a blocked claude (#647).
  InboxShape(
    name: "a send card and an exit at the trust dialog",
    events: { [TriageConversations.earlySend] + BlockedClaude.trustExit.events }, work: true, conversation: true),
  InboxShape(
    name: "an exit at the trust dialog, then a launch",
    events: { BlockedClaude.trustExit.events + [BlockedClaude.trustExit.clearing] }, work: false,
    conversation: false),
  InboxShape(
    name: "an exit at the trust dialog on a done session", events: { BlockedClaude.trustExit.events }, done: true,
    work: false, conversation: false),
  InboxShape(
    name: "a resume that claude refused for Code Mode", events: { BlockedClaude.codeModeRefusal.events },
    work: true, conversation: true),
  InboxShape(
    name: "a send card and a resume that claude refused for Code Mode",
    events: { [TriageConversations.earlySend] + BlockedClaude.codeModeRefusal.events }, work: true,
    conversation: true),
  InboxShape(
    name: "a Code Mode refusal that sbd retries", events: { codeModeRefusedResume(retry: true) }, work: true,
    conversation: false),
  InboxShape(
    name: "a resume that claude refused for Code Mode, then a resume",
    events: { BlockedClaude.codeModeRefusal.events + [BlockedClaude.codeModeRefusal.clearing] }, work: true,
    conversation: false),
  InboxShape(
    name: "a resume that claude refused for Code Mode on a done session",
    events: { BlockedClaude.codeModeRefusal.events }, done: true, work: false, conversation: false),
  InboxShape(
    name: "a turn that a failed login stopped", events: { BlockedClaude.loginFailure.events }, work: true,
    conversation: true),
  InboxShape(
    name: "a send card and a turn that a failed login stopped",
    events: { [TriageConversations.earlySend] + BlockedClaude.loginFailure.events }, work: true,
    conversation: true),
  InboxShape(
    name: "a turn that a failed login stopped, then a prompt",
    events: { BlockedClaude.loginFailure.events + [BlockedClaude.loginFailure.clearing] }, work: false,
    conversation: false),
  InboxShape(
    name: "a turn that a failed login stopped on a done session", events: { BlockedClaude.loginFailure.events },
    done: true, work: false, conversation: false),
  InboxShape(
    name: "a held message with no prompt box", events: { BlockedClaude.promptBoxMissing.events }, work: true,
    conversation: true),
  InboxShape(
    name: "a held message with no prompt box on a done session",
    events: { BlockedClaude.promptBoxMissing.events }, done: true, work: false, conversation: false),
  InboxShape(
    name: "a startup screen that sbd can't read", events: { BlockedClaude.startupScreen.events }, work: true,
    conversation: true),
  InboxShape(
    name: "a send card and a startup screen that sbd can't read",
    events: { [TriageConversations.earlySend] + BlockedClaude.startupScreen.events }, work: true, conversation: true),
  InboxShape(
    name: "a startup screen that sbd can read again",
    events: { BlockedClaude.startupScreen.events + [BlockedClaude.startupScreen.clearing] }, work: false,
    conversation: false),
  InboxShape(
    name: "a startup screen that sbd can't read on a done session", events: { BlockedClaude.startupScreen.events },
    done: true, work: false, conversation: false),
  InboxShape(
    name: "an exit at a startup screen that sbd can't read", events: { BlockedClaude.startupExit.events }, work: true,
    conversation: true),
  InboxShape(
    name: "an exit at a startup screen that sbd can't read, then a launch",
    events: { BlockedClaude.startupExit.events + [BlockedClaude.startupExit.clearing] }, work: false,
    conversation: false),
  InboxShape(
    name: "a rate-limit StopFailure", events: { stoppedTurn(error: "rate_limit") }, work: true, conversation: false),
  InboxShape(
    name: "a permission card on a done session", events: { permissionTurn() }, done: true, work: false,
    conversation: false),
]

/// The shapes without a card and without an open prompt, where nothing but a blocked claude can give a conversation
/// an item.
let promptFreeShapes = inboxShapes.filter { shape in
  guard let f = try? facts(shape.events()) else { return false }
  return f.cards.isEmpty && f.openPermission == nil && f.openQuestion == nil
}

/// The shapes with a card.
let cardShapes = inboxShapes.filter { shape in (try? facts(shape.events()))?.cards.isEmpty == false }

@Suite struct TriageInboxReach {
  func session(_ kind: SessionKind, done: Bool) -> Session { kindSession(kind, done: done) }

  /// The session as sbd lists it, with the item and the flag that sbd builds.
  func summary(_ kind: SessionKind, _ f: SessionFacts, done: Bool) -> SessionSummary {
    summary(kind, f, Attention.evaluate(session(kind, done: done), f, now: 1000))
  }

  /// The session as sbd lists it with `verdict` as its shown verdict, with the item and the flag that sbd builds.
  func summary(_ kind: SessionKind, _ f: SessionFacts, _ verdict: Verdict) -> SessionSummary {
    var s = SessionSummary(
      id: "s1", name: "s1", cwd: "/", repo: nil, branch: nil, claudeSessionId: "s1", state: verdict.state,
      reason: verdict.reason, since: 0, lastActivity: 0, live: true, claudePid: nil, attached: false,
      lastReply: f.lastReply, waits: [], notes: [], cards: f.cards,
      openPrompt: f.openPermission != nil || f.openQuestion != nil)
    s.kind = kind
    let built = Triage.itemAndDecisions(f, verdict, kind: kind)
    s.triage = built.item
    s.claudeBlocked = built.claudeBlocked ? true : nil
    return s
  }

  @Test(arguments: inboxShapes, [SessionKind.work, .manager, .chat, .operatorChat])
  func eachKindsItemsReachTheInboxAsExpected(_ shape: InboxShape, _ kind: SessionKind) throws {
    let s = summary(kind, facts(try shape.events()), done: shape.done)
    let expected = kind == .work ? shape.work : shape.conversation

    #expect((s.triage != nil) == expected)
    #expect(Triage.inInbox(s) == (kind == .work || expected))
    #expect(Triage.order([s]).map(\.id) == (expected ? ["s1"] : []))
  }

  @Test func summarizesOnlyWorkSessions() {
    #expect(Triage.summarizes(.work))
    #expect(!Triage.summarizes(.manager))
    #expect(!Triage.summarizes(.chat))
  }

  @Test func theOpenPromptVerdictIsTheVerdictOfASessionWithoutACard() {
    for events in [permissionDialog, [event("UserPromptSubmit", 0, ["prompt": "go"]), event("PreToolUse", 1, ask())]] {
      let f = facts(events)
      #expect(Attention.openPromptVerdict(f) == Attention.evaluate(session(.work, done: false), f, now: 1000))
    }
    #expect(Attention.openPromptVerdict(facts(reply)) == nil)
    #expect(Attention.openPromptVerdict(facts(trustLaunch() + [trustClosed(5)])) == nil)
  }
}

// MARK: A blocked claude in a conversation (#647)

extension TriageInboxReach {
  /// With no card and no open prompt, the item that sbd builds, the summary's flag, the Inbox, and the row's mark
  /// give one answer (Risk 2 in the notes repo's `plans/647-manager-refusal-needs-you.md`).
  @Test(arguments: promptFreeShapes, conversationKinds)
  func withoutAPromptTheItemTheFlagTheInboxAndTheMarkAgree(_ shape: InboxShape, _ kind: SessionKind) throws {
    let s = summary(kind, facts(try shape.events()), done: shape.done)

    #expect((s.triage != nil) == shape.conversation)
    #expect((s.claudeBlocked == true) == shape.conversation)
    #expect(Triage.inInbox(s) == shape.conversation)
    #expect(ChatMark.needsMe(s) == shape.conversation)
  }

  /// A card keeps the mark that the cards give, also on a done session.
  @Test(arguments: cardShapes, conversationKinds)
  func aCardKeepsTheMarkThatItsCardsGive(_ shape: InboxShape, _ kind: SessionKind) throws {
    let s = summary(kind, facts(try shape.events()), done: shape.done)

    #expect(ChatMark.needsMe(s) == ChatMark.needsMe(cards: s.cards, openPrompt: s.openPrompt))
  }

  @Test(arguments: BlockedClaude.allCases, conversationKinds)
  func aBlockedClaudeGivesARuleItemTitledByTheReason(_ blocked: BlockedClaude, _ kind: SessionKind) throws {
    let s = summary(kind, facts(blocked.events), done: false)
    let item = try #require(s.triage)

    #expect(item.source == .rule)
    #expect(item.title == Triage.ruleTitle(s.reason))
  }

  @Test(arguments: BlockedClaude.allCases, conversationKinds)
  func aBlockedClaudeNeedsYouInTheInbox(_ blocked: BlockedClaude, _ kind: SessionKind) {
    let s = summary(kind, facts(blocked.events), done: false)

    #expect(s.claudeBlocked == true)
    #expect(Triage.inInbox(s))
    #expect(Triage.needsYou(s))
  }

  @Test(arguments: BlockedClaude.allCases, conversationKinds)
  func aBlockedClaudesMarkIsTheReason(_ blocked: BlockedClaude, _ kind: SessionKind) {
    let s = summary(kind, facts(blocked.events), done: false)

    #expect(ChatMark(s).needsMeReason == s.reason)
  }

  @Test(arguments: BlockedClaude.allCases, conversationKinds)
  func theEventThatRunsClaudeAgainClearsTheItemTheFlagAndTheMark(_ blocked: BlockedClaude, _ kind: SessionKind) {
    let s = summary(kind, facts(blocked.events + [blocked.clearing]), done: false)

    #expect(s.triage == nil)
    #expect(s.claudeBlocked == nil)
    #expect(ChatMark(s).needsMeReason == nil)
  }

  /// A send card that doesn't block leaves the blocked claude's item and flag.
  @Test(arguments: BlockedClaude.allCases, conversationKinds)
  func aSendCardDoesNotHideABlockedClaude(_ blocked: BlockedClaude, _ kind: SessionKind) throws {
    let alone = summary(kind, facts(blocked.events), done: false)
    let s = summary(kind, facts([TriageConversations.earlySend] + blocked.events), done: false)

    #expect(s.reason == alone.reason)
    #expect(s.triage == alone.triage)
    #expect(s.claudeBlocked == true)
  }

  /// A work session with a send card and a blocked claude shows the item that it would show without the send card.
  @Test(arguments: blockedWorkShapes)
  func aWorkSessionsSendCardDoesNotChangeItsBlockedItem(_ shape: BlockedWorkShape) throws {
    let alone = try shape.facts(sendCard: false)
    let carded = try shape.facts(sendCard: true)
    let aloneVerdict = Attention.evaluate(session(.work, done: false), alone, now: 1000)
    let verdict = Attention.evaluate(session(.work, done: false), carded, now: 1000)
    let expected = Triage.itemAndDecisions(alone, aloneVerdict, kind: .work)

    let built = Triage.itemAndDecisions(carded, verdict, kind: .work)

    #expect(expected.item?.source == shape.source)
    #expect(built.item == expected.item)
    #expect(built.decisions == expected.decisions)
    #expect(Triage.needsSummary(carded, verdict) == Triage.needsSummary(alone, aloneVerdict))
    #expect(Triage.needsSummary(carded, verdict) == (shape.left != .nothing))
    #expect(Triage.rulesBesideAsk(carded, verdict) == Triage.rulesBesideAsk(alone, aloneVerdict))
    #expect(Triage.sessionDrafts(carded, verdict).map(\.number) == (shape.left == .summaryCard ? [1] : []))
    #expect(DraftReplies.mayBeChecking(carded, verdict) == (shape.left == .summaryCard))
  }

  /// A card that blocks keeps its item, whatever the verdict says.
  @Test(arguments: BlockedClaude.allCases)
  func aBlockingCardStillGivesNoSessionSummaryRef(_ blocked: BlockedClaude) throws {
    let shape = BlockedWorkShape(blocked: blocked, left: .summaryCard, source: .session)
    let alone = try shape.facts(sendCard: false)
    let verdict = Attention.evaluate(session(.work, done: false), alone, now: 1000)
    var f = alone
    f.cards = [TriageConversations.card(.permission)]

    #expect(Triage.sessionSummaryRef(alone, verdict) != nil)
    #expect(Triage.sessionSummaryRef(f, verdict) == nil)
  }

  /// A verdict that is not a blocked claude's leaves a send card its item and its hold on the session's summary.
  @Test func aSendCardStillLeadsAVerdictThatIsNotABlockedClaudes() throws {
    let f = facts([
      TriageConversations.earlySend, event("UserPromptSubmit", 0, ["prompt": "go"]),
      try summaryEvent(22, 1, sessionCard), stop(23, 2, "Opened #42."),
    ])
    let verdict = Attention.evaluate(session(.work, done: false), f, now: 1000)

    #expect(!verdict.claudeBlocked)
    #expect(Triage.sessionSummaryRef(f, verdict) == nil)
    #expect(Triage.item(f, verdict, kind: .work)?.source == .card)
  }

  /// `Triage.blockedItem` reads the shown state, so a verdict that a layer moved to Waiting gives no item.
  @Test(arguments: BlockedClaude.allCases, conversationKinds)
  func aBlockedClaudeSetAsideHasNoItemAndNoFlag(_ blocked: BlockedClaude, _ kind: SessionKind) throws {
    let f = facts(blocked.events)
    var verdict = Attention.evaluate(session(kind, done: false), f, now: 1000)
    try #require(verdict.claudeBlocked)
    verdict.state = .waiting
    verdict.acknowledged = true

    let s = summary(kind, f, verdict)

    #expect(s.triage == nil)
    #expect(s.claudeBlocked == nil)
    #expect(!ChatMark.needsMe(s))
  }

  /// An acknowledgment moves every blocked claude but a failed login to Waiting. A failed login stays Needs you
  /// (`Verdict.loginFailed`), so it keeps its item and its mark.
  @Test(arguments: BlockedClaude.allCases, conversationKinds)
  func anAcknowledgmentKeepsOnlyAFailedLoginsItemAndMark(_ blocked: BlockedClaude, _ kind: SessionKind) throws {
    let session = self.session(kind, done: false)
    var f = facts(blocked.events)
    let before = Attention.evaluate(session, f, now: 1000)
    try #require(before.claudeBlocked)
    f.apply(event("ack", 11, try JSON(encoding: Acknowledgment(before, f)).object ?? [:]))
    let shown = Attention.shown(
      Attention.evaluate(session, f, now: 1000), f, now: 1000, acknowledgedMs: RecheckSettings().acknowledgedMs,
      kind: kind)

    let s = summary(kind, f, shown)

    let kept = blocked == .loginFailure
    #expect((s.triage != nil) == kept, "\(s.state) \(s.reason)")
    #expect((s.claudeBlocked == true) == kept)
    #expect(ChatMark.needsMe(s) == kept)
  }
}

/// What a session held before its pause, which must not give the due pause's item.
enum HeldBeforePause: CaseIterable, Sendable {
  case nothing, summaryCard, sendCard, trustExit, codeModeRefusal, loginFailure, promptBoxMissing, startupScreen
  case startupExit

  func events() throws -> [Event] {
    switch self {
    case .nothing: []
    case .summaryCard: [try summaryEvent(9, 2, sessionCard)]
    case .sendCard: [sendPending()]
    case .trustExit: BlockedClaude.trustExit.events
    case .codeModeRefusal: BlockedClaude.codeModeRefusal.events
    case .loginFailure: BlockedClaude.loginFailure.events
    case .promptBoxMissing: BlockedClaude.promptBoxMissing.events
    case .startupScreen: BlockedClaude.startupScreen.events
    case .startupExit: BlockedClaude.startupExit.events
    }
  }
}

/// A due pause reaches the Inbox on every kind that the user can pause, with an item about the pause.
@Suite struct TriageDuePause {
  static let now: Int64 = 10

  func pause(_ due: PauseDue) -> Pause {
    let reminds = due == .reminder
    var pause = pauseOf(
      reason: "waiting on Slack", remindAt: reminds ? 5 : nil, remindAfter: reminds ? 5 * Attention.dayMs : nil)
    if due == .answer {
      pause.answer = Pause.Answer(
        ts: "1700000001.000200", user: "U2", name: "Ana", link: "https://acme.slack.com/archives/C1/p1700000001000200",
        judged: true)
    }
    return pause
  }

  /// The session as sbd lists it, with its verdict's `pauseDue` and the item that sbd builds.
  func summary(_ kind: SessionKind, _ due: PauseDue, _ held: HeldBeforePause) throws -> SessionSummary {
    var session = TriageInboxReach().session(kind, done: false)
    session.pause = pause(due)
    let f = facts(try held.events())
    let verdict = Attention.evaluate(session, f, now: Self.now)
    try #require(verdict.pauseDue == due, "\(verdict.state) \(verdict.reason)")
    var s = SessionSummary(
      id: "s1", name: "s1", cwd: "/", repo: nil, branch: nil, claudeSessionId: "s1", state: verdict.state,
      reason: verdict.reason, since: 0, lastActivity: 0, live: true, claudePid: nil, attached: false,
      lastReply: f.lastReply, waits: [], notes: [], cards: f.cards,
      openPrompt: f.openPermission != nil || f.openQuestion != nil)
    s.kind = kind
    s.pause = session.pause
    s.pauseDue = verdict.pauseDue
    s.triage = Triage.item(f, verdict, kind: kind)
    return s
  }

  @Test(arguments: [SessionKind.work, .manager, .chat], [PauseDue.reminder, .answer])
  func aDuePauseReachesTheInbox(_ kind: SessionKind, _ due: PauseDue) throws {
    for held in HeldBeforePause.allCases {
      let s = try summary(kind, due, held)

      #expect(s.triage != nil, "\(held)")
      #expect(Triage.inInbox(s), "\(held)")
      #expect(Triage.needsYou(s), "\(held)")
      #expect(Triage.order([s]).map(\.id) == ["s1"], "\(held)")
    }
  }

  /// A card or a send that the session held before the pause stays in its facts and would otherwise give the item.
  @Test(arguments: [SessionKind.work, .manager, .chat], [PauseDue.reminder, .answer])
  func theItemIsAboutThePause(_ kind: SessionKind, _ due: PauseDue) throws {
    for held in HeldBeforePause.allCases {
      let s = try summary(kind, due, held)
      let item = try #require(s.triage, "\(held)")
      let line = pause(due).line(due: due)

      #expect(item.title == Triage.ruleTitle(line), "\(held)")
      #expect(item.ref == Triage.ruleRef(item.title), "\(held)")
      #expect(item.source == .rule, "\(held)")
      #expect(item.options.isEmpty, "\(held)")
      #expect(item.callouts.isEmpty, "\(held)")
      #expect(s.inboxTitle == item.title, "\(held)")
    }
  }

  /// An acknowledgment moves the due pause to Waiting and keeps `pauseDue`, so it gives no item.
  @Test(arguments: [SessionKind.work, .manager, .chat])
  func aDuePauseSetAsideHasNoItem(_ kind: SessionKind) throws {
    var session = TriageInboxReach().session(kind, done: false)
    session.pause = pause(.reminder)
    let f = facts(try HeldBeforePause.summaryCard.events())
    var verdict = Attention.evaluate(session, f, now: Self.now)
    try #require(verdict.pauseDue == .reminder)
    verdict.state = .waiting

    #expect(Triage.item(f, verdict, kind: kind) == nil)
  }

  /// The pause's verdict leads, so a claude that was blocked before the pause gives the pause's item and no flag.
  @Test(
    arguments: conversationKinds,
    [
      HeldBeforePause.trustExit, .codeModeRefusal, .loginFailure, .promptBoxMissing, .startupScreen, .startupExit,
    ])
  func aDuePauseOverABlockedClaudeIsNotClaudeBlocked(_ kind: SessionKind, _ held: HeldBeforePause) throws {
    var session = TriageInboxReach().session(kind, done: false)
    session.pause = pause(.reminder)
    let f = facts(try held.events())
    let verdict = Attention.evaluate(session, f, now: Self.now)
    try #require(verdict.pauseDue == .reminder)

    let built = Triage.itemAndDecisions(f, verdict, kind: kind)

    #expect(built.item?.title == Triage.ruleTitle(pause(.reminder).line(due: .reminder)))
    #expect(!built.claudeBlocked)
  }
}

/// sbd's `inboxItem` reads the facts, and the app's `inInbox` reads the summary that sbd makes from them.
@Suite struct InboxItemMatchesTheInbox {
  @Test(arguments: everyKind, inboxShapes)
  func inboxItemIsThereWhenTheInboxListsTheSession(_ kind: SessionKind, _ shape: InboxShape) throws {
    let reach = TriageInboxReach()
    let f = facts(try shape.events())
    for due in [nil, .reminder, .answer] as [PauseDue?] {
      var session = reach.session(kind, done: shape.done)
      session.pause = due.map { TriageDuePause().pause($0) }
      let verdict = Attention.evaluate(session, f, now: 1000)
      var s = reach.summary(kind, f, verdict)
      s.pauseDue = verdict.pauseDue
      let listed = AttentionState.inbox.contains(s.state) && s.triage != nil && Triage.inInbox(s)

      #expect((Triage.inboxItem(f, verdict, kind: kind) != nil) == listed, "\(String(describing: due))")
    }
  }
}
