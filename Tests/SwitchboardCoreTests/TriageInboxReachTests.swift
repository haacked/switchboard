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
func codeModeRefusedResume(retry: Bool = false) -> [Event] {
  [
    event("resumed", 1, ["trigger": "send"]),
    event(
      "code_mode_refused", 2,
      [
        "cause": .string(CodeModeRefusal.settings.rawValue), "retry": .bool(retry), "launch": 1, "prompt": .null,
      ]),
  ]
}

/// A turn that claude stopped with a StopFailure of `error`. sbd stamps the session's account folder on the event.
func stoppedTurn(error: String = "authentication_failed", account: String = "/accounts/.claude-orchid") -> [Event] {
  let message = error == "authentication_failed" ? "Login reached its time limit · Please run /login" : "API Error: 429"
  return [
    event("UserPromptSubmit", 0, ["prompt": "go"]),
    event(
      "StopFailure", 1,
      ["error": .string(error), "last_assistant_message": .string(message), "account": .string(account)]),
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

  /// `account` is the account of a failed login.
  func facts(sendCard: Bool, account: String = "/accounts/.claude-orchid") throws -> SessionFacts {
    let prompt = event("UserPromptSubmit", 0, ["prompt": "go"])
    let turn: [Event] =
      switch left {
      case .nothing: []
      case .summaryCard: [prompt, try summaryEvent(22, 1, Self.draftedCard), stop(23, 2, "Opened #42.")]
      case .replyThatAsks: [prompt, stop(23, 2, proseQuestion)]
      case .plainReply: [prompt, stop(23, 2, "Pushed.")]
      }
    // A failed login's own prompt would drop what the turn before it left.
    let events = blocked == .loginFailure ? stoppedTurn(account: account) : blocked.events
    let block = blocked == .loginFailure && left != .nothing ? Array(events.dropFirst()) : events
    return SwitchboardCoreTests.facts((sendCard ? [TriageConversations.earlySend] : []) + turn + block)
  }
}

/// The item with the next step that a failed login gives without an open card. Only that sentence of a blocked
/// claude's item names the card. The rule item gives it in its summary, and the login's callout beside a session's
/// summary or a reply's ask gives it in its body.
func withoutTheCardsStep(_ item: TriageItem?) -> TriageItem? {
  guard var item else { return nil }
  let alone = { (text: String) in
    text.replacingOccurrences(of: LoginFailureTests.continuesAfterCard, with: LoginFailureTests.continuesAlone)
  }
  item.summary = alone(item.summary)
  for i in item.callouts.indices { item.callouts[i].body = alone(item.callouts[i].body) }
  return item
}

/// The item's own text and its callouts' bodies that end with `step`.
func texts(of item: TriageItem?, endingWith step: String) -> [String] {
  guard let item else { return [] }
  return ([item.summary.components(separatedBy: "\n")[0]] + item.callouts.map(\.body)).filter { $0.hasSuffix(step) }
}

/// A failed login on a work session, and the next step that its item gives.
struct LoginStepShape: CustomTestStringConvertible, Sendable {
  var left: BlockedWorkShape.Left
  var sendCard: Bool
  var host: Bool
  var testDescription: String {
    "\(left.rawValue), \(host ? "a host's account" : "a local account"), \(sendCard ? "a send card" : "no card")"
  }

  var next: String {
    if host { return LoginFailureTests.sendAMessage }
    return sendCard ? LoginFailureTests.continuesAfterCard : LoginFailureTests.continuesAlone
  }
}

let loginStepShapes: [LoginStepShape] = BlockedWorkShape.Left.allCases.flatMap { left in
  [false, true].flatMap { host in
    [false, true].map { LoginStepShape(left: left, sendCard: $0, host: host) }
  }
}

let blockedWorkShapes: [BlockedWorkShape] = BlockedClaude.allCases.flatMap { blocked in
  [
    BlockedWorkShape(blocked: blocked, left: .nothing, source: .rule),
    BlockedWorkShape(blocked: blocked, left: .summaryCard, source: .session),
    BlockedWorkShape(blocked: blocked, left: .replyThatAsks, source: .fallback),
    BlockedWorkShape(blocked: blocked, left: .plainReply, source: .rule),
  ]
}

/// A claude that can't go on until the user fixes something (#647), and the event after which it runs again.
enum BlockedClaude: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case trustExit, codeModeRefusal, loginFailure

  var events: [Event] {
    switch self {
    case .trustExit: trustLaunch() + [trustClosed(5)]
    case .codeModeRefusal: codeModeRefusedResume()
    case .loginFailure: stoppedTurn()
    }
  }

  /// A launch, a resume, or the user's next prompt. `SessionFacts.apply` clears the trust exit and the refusal on
  /// `started` and `resumed`, and the failed login on a prompt.
  var clearing: Event {
    switch self {
    case .trustExit: event("started", 10, ["prompt": "hello"])
    case .codeModeRefusal: event("resumed", 10, ["trigger": "send"])
    case .loginFailure: event("UserPromptSubmit", 10, ["prompt": "try again"])
    }
  }

  var testDescription: String { rawValue }
}

/// The kinds whose Inbox shows only what stops their turn.
let conversationKinds = everyKind.filter { $0.inboxItems == .blockingPrompts }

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
    #expect(withoutTheCardsStep(s.triage) == alone.triage)
    #expect(s.triage?.summary.contains(LoginFailureTests.continuesAfterCard) == (blocked == .loginFailure))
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
    #expect(withoutTheCardsStep(built.item) == expected.item)
    #expect(
      texts(of: built.item, endingWith: LoginFailureTests.continuesAfterCard).count
        == (shape.blocked == .loginFailure ? 1 : 0))
    #expect(built.decisions == expected.decisions)
    #expect(Triage.needsSummary(carded, verdict) == Triage.needsSummary(alone, aloneVerdict))
    #expect(Triage.needsSummary(carded, verdict) == (shape.left != .nothing))
    #expect(Triage.rulesBesideAsk(carded, verdict) == Triage.rulesBesideAsk(alone, aloneVerdict))
    #expect(Triage.sessionDrafts(carded, verdict).map(\.number) == (shape.left == .summaryCard ? [1] : []))
    #expect(DraftReplies.mayBeChecking(carded, verdict) == (shape.left == .summaryCard))
  }

  /// Every item that shows a failed login gives its next step once, whichever of the session's summary, the reply's
  /// ask, or the rule leads the item.
  @Test(arguments: loginStepShapes)
  func aFailedLoginsItemGivesItsNextStep(_ shape: LoginStepShape) throws {
    let work = BlockedWorkShape(blocked: .loginFailure, left: shape.left, source: .rule)
    let account = shape.host ? Account.key(ofHost: "devbox") : "/accounts/.claude-orchid"
    let f = try work.facts(sendCard: shape.sendCard, account: account)
    let verdict = Attention.evaluate(session(.work, done: false), f, now: 1000)

    let item = Triage.itemAndDecisions(f, verdict, kind: .work).item

    #expect(verdict.loginFailed)
    let steps = [
      LoginFailureTests.continuesAlone, LoginFailureTests.continuesAfterCard, LoginFailureTests.sendAMessage,
    ]
    for step in steps {
      #expect(texts(of: item, endingWith: step).count == (step == shape.next ? 1 : 0), "\(step)")
    }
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

  /// An acknowledgment moves a trust exit and a Code Mode refusal to Waiting. A failed login stays Needs you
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
  case nothing, summaryCard, sendCard, trustExit, codeModeRefusal, loginFailure

  func events() throws -> [Event] {
    switch self {
    case .nothing: []
    case .summaryCard: [try summaryEvent(9, 2, sessionCard)]
    case .sendCard: [sendPending()]
    case .trustExit: BlockedClaude.trustExit.events
    case .codeModeRefusal: BlockedClaude.codeModeRefusal.events
    case .loginFailure: BlockedClaude.loginFailure.events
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

  /// An acknowledgment or a snooze moves the due pause to Waiting and keeps `pauseDue`, so it gives no item.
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
  @Test(arguments: conversationKinds, [HeldBeforePause.trustExit, .codeModeRefusal, .loginFailure])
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
