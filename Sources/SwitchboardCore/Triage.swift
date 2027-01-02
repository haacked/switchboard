import Foundation

public enum TriageKind: String, Codable, Sendable {
  case decision
  case question
  case approval
  case review
  case action
  case info
}

/// Where an item's text came from.
public enum TriageSource: String, Codable, Sendable {
  /// A held permission prompt or `AskUserQuestion` call.
  case card
  /// The card that the session wrote with `sb summary set` during its turn.
  case session
  /// An attention reason that a PR rule, a wait, or a follow-up gave.
  case rule
  /// A Haiku summary of the turn's last reply.
  case summary
  /// The last paragraph of the reply, because no summary exists.
  case fallback
  /// The operator's open reports that need the user.
  case report

  /// Whether a message to the session answers the item: the session's own card, or an item that sbd wrote from the last
  /// reply.
  var takesAnswer: Bool {
    switch self {
    case .session, .summary, .fallback: true
    case .card, .rule, .report: false
    }
  }
}

/// What a click on an option does. Each one runs a request that sbd already
/// has, so a card adds no power that sb lacks.
public enum TriageAction: String, Codable, Sendable, CaseIterable {
  /// Sends the option's message to the session.
  case send
  /// Sends the text that the user types to the session.
  case reply
  /// Merges the session's PR, as `sb merge` does.
  case merge
  /// Acknowledges the Ready to merge item, as `sb merge --dismiss` does.
  case dismiss
  /// Requests a review of the session's PR from the reviewers that the user picks.
  case requestReview
  /// Sets the option's wait on the session.
  case wait
  /// Pauses the session until someone answers in a Slack thread, as `sb pause --until` with the thread's link does.
  case pause
  /// Marks the session done.
  case done
  /// Allows the session's held permission prompt.
  case allow
  /// Denies the session's held permission prompt.
  case deny
  /// Allows the session's held permission prompt and switches the session to auto mode.
  case allowAutoMode
  /// Answers the session's held question with the option's message.
  case answer
  /// Sends the session sbd's message that asks it to judge each review thread that the merge panel covers.
  case evaluateThreads
  /// Sends the session sbd's message that asks it to fix the picked review threads and draft a reply to each covered
  /// thread.
  case addressThreads

  /// Whether the action runs `sb merge`, which also acknowledges.
  public var isMerge: Bool { self == .merge || self == .dismiss }

  /// Whether the action is one of the two review thread options that `Triage.item` offers.
  public var isReviewThreads: Bool { self == .evaluateThreads || self == .addressThreads }

  /// Whether a click can wait minutes on another service, so the app runs it
  /// apart from its other actions. The switch has no default, so a new
  /// action must state whether it is slow.
  public var isSlow: Bool {
    switch self {
    case .merge, .requestReview, .wait, .pause: true
    case .send, .reply, .dismiss, .done, .allow, .deny, .allowAutoMode, .answer, .evaluateThreads,
      .addressThreads:
      false
    }
  }

  /// Whether the action acts on the PR for the user, as `sb merge` and
  /// `sb review` do, so a session may not run it. The switch has no
  /// default, so a new action must state whether it needs a click.
  public var needsClick: Bool {
    switch self {
    case .merge, .dismiss, .requestReview: true
    case .send, .reply, .wait, .pause, .done, .allow, .deny, .allowAutoMode, .answer, .evaluateThreads,
      .addressThreads:
      false
    }
  }

  /// Whether sbd refuses the action while the session is paused. The switch has no default, so a new action must state
  /// whether it waits for the resume.
  public var waitsForResume: Bool {
    switch self {
    case .merge, .requestReview: true
    case .send, .reply, .dismiss, .wait, .pause, .done, .allow, .deny, .allowAutoMode, .answer, .evaluateThreads,
      .addressThreads:
      false
    }
  }

  /// The actions that a card from a session or the model may name. sbd adds
  /// the others to the cards that it builds from a held prompt or a PR.
  public static let writable: [TriageAction] = [.send, .reply, .merge, .wait, .pause, .done]
}

/// A choice that the user clicks.
public struct TriageOption: Codable, Equatable, Sendable {
  public var label: String
  public var detail: String?
  public var action: TriageAction
  /// The text that a `send` option sends, or the label that an `answer`
  /// option gives the card.
  public var message: String?
  public var recommended: Bool
  /// The wait that a `wait` option sets.
  public var wait: WaitRequest?
  /// The link of the Slack thread that a `pause` option waits on. Without one, the user gives the link.
  public var until: String?
  /// What a `pause` option waits to hear. It becomes the pause's reason, which the judge of the replies reads.
  public var reason: String?
  /// The hint in a `reply` option's empty text field.
  public var placeholder: String?
  /// What sbd's facts say against the option, such as "#12: review required" for an option that merges #12.
  /// An option with a caution is never the item's main option.
  public var caution: String?
  /// True when one of sbd's rules added the option to an item whose other options a session or the model wrote.
  /// sbd wrote its text, so `PRCrossCheck` does not read that text. Nil for every other option.
  public var byRule: Bool?

  /// The text that a click on a `send` or `answer` option sends. Nil for every other action.
  public var sentText: String? { isCheckable ? messageOrLabel : nil }

  public var messageOrLabel: String { message ?? label }

  /// Whether the user gives the link of the Slack thread, because a `pause` option has none.
  public var needsThreadLink: Bool { action == .pause && until == nil }

  public init(
    label: String, detail: String? = nil, action: TriageAction = .send, message: String? = nil,
    recommended: Bool = false, wait: WaitRequest? = nil, until: String? = nil, reason: String? = nil,
    placeholder: String? = nil, caution: String? = nil
  ) {
    self.label = label
    self.detail = detail
    self.action = action
    self.message = message
    self.recommended = recommended
    self.wait = wait
    self.until = until
    self.reason = reason
    self.placeholder = placeholder
    self.caution = caution
  }

  /// What a click on the option does, in one line, which a button shows
  /// because a click sends text as the user. A merge in a repository with a
  /// queue adds the PR to that queue.
  public func effect(mergeMethod: MergeMethod?) -> String {
    switch action {
    case .send: return "Sends: \(oneLine(messageOrLabel, max: 200))"
    case .reply: return "Sends the text you type"
    case .merge: return mergeMethod?.enqueues == true ? "Adds the PR to its merge queue" : "Merges the PR"
    case .dismiss: return "Hides the merge card until the PR gets a new commit or a new turn starts"
    case .requestReview: return "Requests a review from the reviewers you pick"
    case .wait: return "Waits on \(wait?.kind ?? "manual")\(wait?.target.map { " \($0)" } ?? "")"
    case .pause:
      let thread = until.flatMap { SlackThreadRef.link($0)?.target.title } ?? "the Slack thread that you link"
      return "Pauses the session until someone answers in \(thread). Only later replies count"
    case .done: return "Marks the session done"
    case .allow: return "Allows the prompt"
    case .allowAutoMode: return "Allows the prompt and switches the session to auto mode"
    case .deny: return "Denies the prompt"
    case .answer: return "Answers: \(oneLine(messageOrLabel, max: 200))"
    case .evaluateThreads: return "Asks the session to judge each review thread and change nothing"
    case .addressThreads: return "Asks the session to fix the checked threads and draft a reply to each thread"
    }
  }

  /// Whether a multi-select card shows the option with a checkbox. Only
  /// messages and answers combine into one reply.
  public var isCheckable: Bool { action == .send || action == .answer }

  /// A `triage` event recorded before options had actions holds `send`
  /// options.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    label = try c.decode(String.self, forKey: .label)
    detail = try c.decodeIfPresent(String.self, forKey: .detail)
    action = try c.decodeIfPresent(TriageAction.self, forKey: .action) ?? .send
    message = try c.decodeIfPresent(String.self, forKey: .message)
    recommended = try c.decodeIfPresent(Bool.self, forKey: .recommended) ?? false
    wait = try c.decodeIfPresent(WaitRequest.self, forKey: .wait)
    // A blank link is no link, as `TriageCard.clean` reads it.
    until = try c.decodeIfPresent(String.self, forKey: .until).flatMap { $0.isBlank ? nil : $0 }
    reason = try c.decodeIfPresent(String.self, forKey: .reason)
    placeholder = try c.decodeIfPresent(String.self, forKey: .placeholder)
    caution = try c.decodeIfPresent(String.self, forKey: .caution)
    byRule = try c.decodeIfPresent(Bool.self, forKey: .byRule)
  }
}

/// Something the user should read before deciding, such as a conflict, a
/// failed check, or a call that the session made without asking.
public struct Callout: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, Sendable, CaseIterable {
    case warning
    case decision
    case info
  }

  public var kind: Kind
  public var title: String
  public var body: String

  public init(kind: Kind, title: String, body: String = "") {
    self.kind = kind
    self.title = title
    self.body = body
  }
}

/// The PR line and the state that the writer of a summary or a card saw when it wrote it.
public struct TriageSeen: Codable, Equatable, Sendable {
  /// The PR's `PRSummary.line`, or nil when the session had no PR.
  public var pr: String?
  /// nil in an event that sbd recorded before it saved the state.
  public var state: AttentionState?

  public init(pr: String?, state: AttentionState? = nil) {
    self.pr = pr
    self.state = state
  }
}

/// What a session's card or Haiku's summary says about a turn.
public struct TriageSummary: Codable, Equatable, Sendable {
  public var title: String
  public var kind: TriageKind
  public var summary: String
  public var options: [TriageOption]
  public var callouts: [Callout]
  /// The user ticks any of the options and submits them as one reply.
  public var multiSelect: Bool
  /// The separate decisions that the reply asks for, each with its own options.
  public var decisions: [PendingDecision]
  public var drafts: [TriageDraft]
  /// The session's call on each open review thread of its PR.
  public var reviewCalls: [ReviewCall]
  /// What sbd recorded beside the card or the summary. The session and the model never set it.
  public var seen: TriageSeen?

  public init(
    title: String, kind: TriageKind, summary: String, options: [TriageOption] = [], callouts: [Callout] = [],
    multiSelect: Bool = false, decisions: [PendingDecision] = [], drafts: [TriageDraft] = [],
    reviewCalls: [ReviewCall] = []
  ) {
    self.title = title
    self.kind = kind
    self.summary = summary
    self.options = options
    self.callouts = callouts
    self.multiSelect = multiSelect
    self.decisions = decisions
    self.drafts = drafts
    self.reviewCalls = reviewCalls
  }

  /// A `triage` event recorded before cards had callouts, multiSelect,
  /// decisions, drafts, or review calls holds none and a single-choice card.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    title = try c.decode(String.self, forKey: .title)
    kind = try c.decode(TriageKind.self, forKey: .kind)
    summary = try c.decode(String.self, forKey: .summary)
    options = try c.decodeIfPresent([TriageOption].self, forKey: .options) ?? []
    callouts = try c.decodeIfPresent([Callout].self, forKey: .callouts) ?? []
    multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
    decisions = try c.decodeIfPresent([PendingDecision].self, forKey: .decisions) ?? []
    drafts = try c.decodeIfPresent([TriageDraft].self, forKey: .drafts) ?? []
    reviewCalls = try c.decodeIfPresent([ReviewCall].self, forKey: .reviewCalls) ?? []
    seen = try c.decodeIfPresent(TriageSeen.self, forKey: .seen)
  }
}

/// One entry of the triage list: what the session needs from the user.
public struct TriageItem: Codable, Equatable, Sendable {
  /// What the user does, in under 60 characters.
  public var title: String
  public var kind: TriageKind
  public var summary: String
  public var options: [TriageOption]
  /// What the user should read before deciding.
  public var callouts: [Callout]
  /// The user ticks any of the checkable options and submits them as one reply.
  public var multiSelect: Bool
  /// The separate decisions that the item asks for. While a decision list is
  /// open, they are the list's copy.
  public var decisions: [PendingDecision]
  /// Messages that the session wrote for the user to send to someone else.
  /// The JSON carries them only in `message.summary`.
  public var drafts: [InboxDraft]
  /// The "Before you merge" panel of a Ready to merge item. The JSON carries
  /// it only as `message.review`.
  public var review: MergeReview?
  public var source: TriageSource
  /// What the user can open after the Summary and the Action. The builder
  /// fills in the card's parts. The service adds the session's fields,
  /// because the builder sees only the session's facts.
  public var details: TriageDetails
  /// Names what the item is about: its card, or the turn that its reply
  /// ended. `choose` refuses a ref that is no longer the session's, so a
  /// click never lands on an item the user did not see.
  public var ref: String
  /// The ref of the session's own answered card, on the item that says what blocks Claude in place of that card. The
  /// item then shows the card's drafts. Nil on any other item.
  public var hiddenCardRef: String?
  /// The ref that names the item's drafts. A draft keeps one name on its card and on the item that hides the card, so a
  /// post from one is known on the other.
  public var draftRef: String { hiddenCardRef ?? ref }
  /// Whether the drafts are from the session's own card. Only such a draft can name a target. A summarizer's draft
  /// could carry a target copied from quoted text.
  public var showsCardDrafts: Bool { source == .session || hiddenCardRef != nil }
  /// What the writer of a `session` or `summary` item saw, or of the turn's summary under a rule item's
  /// `lastReplyLabel`. Other items have none.
  public var seen: TriageSeen?
  /// Whether the item shows rules beside the reply's ask. Acknowledging the item hides them with the ask.
  public var besideAsk = false
  /// Whether a rule leads the item while the turn's summary asks something. Acknowledging the item puts the ask in
  /// its place.
  public var askBehind = false
  /// Whether sbd holds an answer to the item that Claude hasn't taken. Only an item whose source `takesAnswer` has one.
  public var answerHeld = false
  /// What Acknowledge does on an item with `askBehind`.
  public static let askBehindDetail = "The session's question takes the item's place in the Inbox."

  public init(
    title: String, kind: TriageKind, summary: String, options: [TriageOption] = [], callouts: [Callout] = [],
    multiSelect: Bool = false, decisions: [PendingDecision] = [], drafts: [InboxDraft] = [],
    review: MergeReview? = nil, source: TriageSource, ref: String = "", details: TriageDetails = TriageDetails()
  ) {
    self.review = review
    self.ref = ref
    self.details = details
    self.title = title
    self.kind = kind
    self.summary = summary
    self.options = options
    self.callouts = callouts
    self.multiSelect = multiSelect
    self.decisions = decisions
    self.drafts = drafts
    self.source = source
  }

  init(_ summary: TriageSummary, source: TriageSource, ref: String = "") {
    self.init(
      title: summary.title, kind: summary.kind, summary: summary.summary, options: summary.options,
      callouts: summary.callouts, multiSelect: summary.multiSelect, decisions: summary.decisions,
      drafts: summary.drafts.enumerated().map { InboxDraft($1, number: $0 + 1) }, source: source, ref: ref)
    seen = summary.seen
  }

  private enum CodingKeys: String, CodingKey {
    case title, kind, summary, options, callouts, multiSelect, decisions, source, ref, hiddenCardRef, seen, besideAsk,
      askBehind, answerHeld, message
  }

  private struct Sections: Decodable {
    struct Summary: Decodable { var drafts: [InboxDraft]? }
    var summary: Summary?
    var review: MergeReview?
    var details: TriageDetails?
  }

  /// An item that an older sbd wrote has no multiSelect, decisions, drafts, review, or message.
  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let sections = try c.decodeIfPresent(Sections.self, forKey: .message)
    details = sections?.details ?? TriageDetails()
    review = sections?.review
    drafts = (sections?.summary?.drafts ?? []).enumerated().map { i, draft in
      var draft = draft
      draft.number = i + 1
      return draft
    }
    title = try c.decode(String.self, forKey: .title)
    kind = try c.decode(TriageKind.self, forKey: .kind)
    summary = try c.decode(String.self, forKey: .summary)
    options = try c.decode([TriageOption].self, forKey: .options)
    callouts = try c.decode([Callout].self, forKey: .callouts)
    multiSelect = try c.decodeIfPresent(Bool.self, forKey: .multiSelect) ?? false
    decisions = try c.decodeIfPresent([PendingDecision].self, forKey: .decisions) ?? []
    source = try c.decode(TriageSource.self, forKey: .source)
    ref = try c.decode(String.self, forKey: .ref)
    hiddenCardRef = try c.decodeIfPresent(String.self, forKey: .hiddenCardRef)
    seen = try c.decodeIfPresent(TriageSeen.self, forKey: .seen)
    besideAsk = try c.decodeIfPresent(Bool.self, forKey: .besideAsk) ?? false
    askBehind = try c.decodeIfPresent(Bool.self, forKey: .askBehind) ?? false
    answerHeld = try c.decodeIfPresent(Bool.self, forKey: .answerHeld) ?? false
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(title, forKey: .title)
    try c.encode(kind, forKey: .kind)
    try c.encode(summary, forKey: .summary)
    try c.encode(options, forKey: .options)
    try c.encode(callouts, forKey: .callouts)
    try c.encode(multiSelect, forKey: .multiSelect)
    try c.encode(decisions, forKey: .decisions)
    try c.encode(source, forKey: .source)
    try c.encode(ref, forKey: .ref)
    try c.encodeIfPresent(hiddenCardRef, forKey: .hiddenCardRef)
    try c.encodeIfPresent(seen, forKey: .seen)
    if besideAsk { try c.encode(besideAsk, forKey: .besideAsk) }
    if askBehind { try c.encode(askBehind, forKey: .askBehind) }
    if answerHeld { try c.encode(answerHeld, forKey: .answerHeld) }
    try c.encode(message, forKey: .message)
  }

  /// Whether a choice of the option answers the session's own card or its last reply. An option of a PR rule and a
  /// review thread option don't.
  public func answersCard(_ option: TriageOption) -> Bool {
    source.takesAnswer && option.byRule != true && !option.action.isReviewThreads
  }

  /// Whether the option is off because sbd holds an answer to the item, and the option would send another one.
  public func holdsAnswer(for option: TriageOption) -> Bool {
    answerHeld && answersCard(option) && (option.action == .send || option.action == .reply)
  }

  /// Whether the user ticks the option rather than clicks it.
  public func isTickable(_ option: TriageOption) -> Bool { multiSelect && option.isCheckable }

  /// Whether the option's tick box works now. It doesn't while sbd holds an answer that the option would repeat.
  public func canTick(_ option: TriageOption) -> Bool { isTickable(option) && !holdsAnswer(for: option) }

  /// The options that the keys name, in the options' order and each once.
  /// Every one must be tickable on a multi-select item.
  public func picks(_ keys: [String]) throws -> [TriageOption] {
    guard multiSelect else { throw APIError("the card takes one option. Name one") }
    let keys = keys.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    guard !keys.isEmpty else { throw APIError("name at least one option, by number or label") }
    var numbers = Set<Int>()
    for key in keys {
      let chosen = try option(key)
      guard isTickable(chosen) else {
        throw APIError("\"\(chosen.label)\" runs on its own and can't be picked with other options")
      }
      // A label written twice names its first option.
      numbers.insert(options.firstIndex(of: chosen)!)
    }
    return numbers.sorted().map { options[$0] }
  }

  /// The option that the card's main button runs: the recommended one, or
  /// the only one. An option with a caution is never the main one. The
  /// review thread options don't count, so a Ready to merge card that offers
  /// only Acknowledge keeps it as the main option.
  public var primary: TriageOption? {
    // A lone option of a rule beside the reply's ask is not the main option, because the ask leads.
    let own = options.filter { !$0.action.isReviewThreads }
    let main = options.first(where: \.recommended) ?? (own.count == 1 && !besideAsk ? own.first : nil)
    return main?.caution == nil ? main : nil
  }

  /// The index of the main option. An option written twice is one main option.
  public var primaryIndex: Int? { primary.flatMap { options.firstIndex(of: $0) } }

  /// Whether the item already offers the option's action. Two send options differ by their message.
  func offers(_ option: TriageOption) -> Bool {
    options.contains { $0.action == option.action && ($0.action != .send || $0.message == option.message) }
  }

  /// Whether the user ticks some of the options and submits them together.
  public var hasTickable: Bool { options.contains(where: isTickable) }

  /// The option that `sb choose` and a click name: a 1-based number, or a
  /// label without regard to case.
  public func option(_ key: String) throws -> TriageOption {
    options[try optionIndex(key, labels: options.map(\.label))]
  }
}

/// A message to the session that answered its own summary card or its last reply, that sbd still has to deliver, or
/// that sbd last launched claude with.
struct TrackedMessage: Codable, Equatable, Sendable, LoggedMessage {
  /// The ref of the item that the message answered, or nil for a message that answered none. A `delivered` event of an
  /// older sbd names only a text, so a message that answers no item is tracked too, in case an answer has the same text.
  var ref: String?
  var text: String
  /// Whether sbd still has the message to deliver. It is false for a prompt that sbd launched claude with.
  var held: Bool
  /// The id of the message's `sent` event, or nil for a launch's prompt that has none.
  var sent: Int64?
  /// Whether a paste of the held message started and has not ended.
  var pasting = false
  /// Whether the `started` or `resumed` event of the last launch names the message as its prompt.
  var launched = false
  /// Whether the message is the last accepted submit of a decision list, or its resend.
  var submit = false
}

extension Attention {
  /// The verdict for a turn that ended with no card, rule, or wait to decide
  /// the session's state.
  public static func replyVerdict(_ reply: String) -> Verdict { replyVerdict(classify(reply)) }

  static func replyVerdict(_ kind: ReplyKind) -> Verdict {
    switch kind {
    case .question(let q): return Verdict(state: .needsYou, reason: oneLine("answer: \(q)"), source: .reply)
    case .offer(let o): return Verdict(state: .canContinue, reason: oneLine("offered: \(o)"), source: .reply)
    case .other: return Verdict(state: .needsYou, reason: "read its last reply and decide what's next", source: .reply)
    }
  }
}

extension SessionFacts {
  /// Whether `event` ends the session's card because the transcript holds a later prompt, whose hook sbd missed.
  func showsMissedPrompt(_ event: Event) -> Bool {
    guard event.kind == "reconciled", sessionSummary != nil else { return false }
    return event.data[Triage.endedCardKey]?.int.map(Int64.init) == sessionSummaryId
  }

  /// Keeps the summary that `lastStop` keys, and the card
  /// that the session wrote during its current turn. A failed or skipped
  /// summary, and a summary for any other turn, leave none. A new prompt
  /// starts a newer turn, which drops both. A turn can also start without a
  /// prompt, so the second main Stop after the card's turn drops the card.
  /// A reply read from the transcript drops the card that its event names.
  mutating func applyTriage(_ event: Event) {
    switch event.kind {
    case "Stop" where !event.fromSubagent:
      lastStop = event.id
      triage = nil
      // A Stop with `stop_hook_active` continues the turn that a Stop hook blocked.
      guard sessionSummary != nil, event.data["stop_hook_active"]?.bool != true else { return }
      if sessionSummaryStopped {
        dropSessionSummary()
      } else {
        sessionSummaryStopped = true
      }
    case "UserPromptSubmit" where !event.fromSubagent:
      // A summary of the earlier turn that arrives later keys to no turn.
      lastStop = 0
      triage = nil
      dropSessionSummary()
    case Triage.sessionEvent:
      guard let card = try? JSONCoding.convert(event.data, to: TriageSummary.self) else { return }
      sessionSummary = Box(card)
      sessionSummaryId = event.id
      // A card recorded after its turn's Stop belongs to that ended turn.
      sessionSummaryStopped = !turnRunning
      dropDeliveredMessages()
    case "reconciled":
      if showsMissedPrompt(event) {
        dropSessionSummary()
        acknowledgment = nil
      }
    case "sent":
      let message = TrackedMessage(
        ref: event.data[Triage.answersKey]?.string ?? resentRef(event), text: event.data["text"]?.string ?? "",
        held: Delivery.awaitsDelivered(event), sent: event.id > 0 ? event.id : nil)
      let launched = Delivery(of: event) == .resumed
      guard message.held || message.ref != nil || launched else { return }
      if launched {
        trackLaunch(message)
      } else {
        tracked.insert(message, at: event.data["first"]?.bool == true ? 0 : tracked.endIndex)
      }
    case "started", "resumed":
      markLaunched(event)
    case "pasting":
      startPaste(of: event)
    case "requeued":
      // `Service.requeue` puts the message at the front of the queue.
      guard let i = event.messageIndex(in: tracked, where: \.pasting) else { return }
      var message = tracked.remove(at: i)
      message.pasting = false
      tracked.insert(message, at: 0)
    case "delivered", "delivery_unknown":
      endHold(of: event)
    case "triage":
      countSummaryCall(event)
      guard let summary = Triage.summary(event, forStop: lastStop) else { return }
      triage = Box(summary)
    default:
      if let prompt = event.unreadPrompt { holdAgain(prompt, sent: event.namedSent) }
    }
  }

  private mutating func dropSessionSummary() {
    sessionSummary = nil
    sessionSummaryId = 0
    sessionSummaryStopped = false
    dropDeliveredMessages()
  }

  /// Keeps the messages that sbd still has to deliver. One can answer the item that `heldAsk` keeps on screen after the
  /// question's prompt dropped `sessionSummary`. It also keeps the last launch's prompt, which a failed launch can
  /// still put back.
  private mutating func dropDeliveredMessages() {
    tracked.removeAll { !$0.held && !$0.launched }
  }

  /// Keeps the prompt that sbd launches claude with, and drops the last launch's. A failed launch puts its prompt back
  /// in the queue. So the prompt is kept even when it answers no item, and `holdAgain` finds it ahead of an earlier
  /// equal answer.
  private mutating func trackLaunch(_ message: TrackedMessage) {
    tracked.removeAll { !$0.held && $0.ref == nil && !$0.launched }
    tracked.append(message)
  }

  /// Marks the message that the launch event names as the launch's prompt. `deliver` records a message's `sent` event
  /// before the start, which can fail, so a later message with delivery `resumed` is not always a launch's prompt.
  /// A prompt without a `sent` event is tracked as its own message that answers no item. A log from before the
  /// event's `sent` field marks no message.
  private mutating func markLaunched(_ event: Event) {
    var messages = tracked
    defer { tracked = messages }
    for i in messages.indices { messages[i].launched = false }
    guard let named = event.data["sent"], let prompt = event.data["prompt"]?.string, !prompt.isEmpty else { return }
    if let i = named.int.flatMap({ id in messages.firstIndex { $0.sent == Int64(id) } }) {
      messages[i].launched = true
    } else {
      messages.append(TrackedMessage(ref: nil, text: prompt, held: false, launched: true))
    }
    messages.removeAll { !$0.held && $0.ref == nil && !$0.launched }
  }

  /// The ref of the item that the message of the event's `resends` answered. sbd recorded a launch's prompt that a
  /// pause queued again without its ref before #1134.
  private func resentRef(_ event: Event) -> String? {
    guard let resends = event.data["resends"]?.int else { return nil }
    return tracked.first { $0.sent == Int64(resends) }?.ref
  }

  /// Marks the held message that a paste started for.
  private mutating func startPaste(of event: Event) {
    guard let i = event.messageIndex(in: tracked, where: { $0.held && !$0.pasting }) else { return }
    tracked[i].pasting = true
  }

  /// Ends the hold of the event's message, whose paste runs, or of a held one when the log has no `pasting` for it.
  private mutating func endHold(of event: Event) {
    guard
      let i = event.messageIndex(in: tracked, where: \.pasting) ?? event.messageIndex(in: tracked, where: \.held)
    else { return }
    tracked[i].held = false
    tracked[i].pasting = false
    if tracked[i].ref == nil { tracked.remove(at: i) }
  }

  /// Holds a launch's prompt that claude never read, at the front, where `SessionReplay` puts it. It answers the item
  /// that the launch's own message answered, which `launchedIndex` finds. `sent` is the id of the prompt's `sent` event.
  private mutating func holdAgain(_ prompt: String, sent: Int64?) {
    var message = TrackedMessage(ref: nil, text: prompt, held: true, sent: sent)
    if let i = launchedIndex(prompt) {
      message = tracked.remove(at: i)
      message.held = true
    }
    tracked.insert(message, at: 0)
  }

  /// The index of the message that the last launch had as its prompt. Without a message that the launch's event
  /// named, it is the last message with the prompt's text that sbd no longer holds.
  private func launchedIndex(_ prompt: String) -> Int? {
    tracked.firstIndex(where: \.launched) ?? tracked.lastIndex { !$0.held && $0.text == prompt }
  }

  /// Whether the last launch's prompt answered the item that `ref` names.
  public func launchAnswered(_ ref: String) -> Bool {
    guard let i = lastLaunchPrompt.flatMap(launchedIndex) else { return false }
    return tracked[i].ref == ref
  }

  /// Marks the message of the last accepted submit of a decision list: the one whose `sent` event has the id `sent`,
  /// or the last held one with `text` when the caller has no id.
  mutating func markSubmit(_ text: String, sent: Int64?) {
    let named = sent.flatMap { id in tracked.firstIndex { $0.sent == id } }
    setSubmit(at: named ?? tracked.lastIndex { $0.held && $0.text == text })
  }

  /// Marks the submit's message that `holdAgain` just put at the front.
  mutating func markFirstAsSubmit() { setSubmit(at: 0) }

  mutating func unmarkSubmit() { setSubmit(at: nil) }

  /// Marks the message at the index as the submit's, and no other.
  private mutating func setSubmit(at index: Int?) {
    var messages = tracked
    for i in messages.indices { messages[i].submit = i == index }
    tracked = messages
  }

  /// Whether the running paste of `text` is of a message that has a `sent` event.
  func pastesMessageWithSentEvent(_ text: String) -> Bool {
    tracked.contains { $0.pasting && $0.text == text && $0.sent != nil }
  }

  /// Whether sbd still has the submit's message to deliver. It is false in a log that tracks no message for the
  /// submit.
  var holdsSubmit: Bool { tracked.contains { $0.submit && $0.held } }

  /// `trackedMessages` without its box.
  private var tracked: [TrackedMessage] {
    get { trackedMessages?.value ?? [] }
    set { trackedMessages = newValue.isEmpty ? nil : Box(newValue) }
  }

  /// The ref of the session's own summary card, whether or not it gives the item, or nil without a card.
  public var ownSummaryRef: String? { sessionSummary.map { _ in Triage.summaryRef(sessionSummaryId) } }

  /// The ref of the item that the last reply gives, whether or not it shows. A kept ask keeps its own ref.
  var replyItemRef: String { Triage.stopRef(openAsk?.stop ?? lastReplyEvent) }

  /// Whether `ref` names an item that a message can answer: the session's own summary card, the item of its last reply,
  /// or either one that a question about one of its decisions keeps on screen after that question's prompt. It also
  /// accepts the ref of the last ask while a later prompt hides the ask's item. The end of a job report's turn
  /// shows that item again under the same ref.
  public func namesAnswerableItem(_ ref: String) -> Bool {
    // The kept item can be a PR rule's, which no message answers.
    if let ask = heldAsk?.value, ask.item.ref == ref { return ask.item.source.takesAnswer }
    if ref == ownSummaryRef || ref == replyItemRef { return true }
    return lastAsk.map { ref == Triage.stopRef($0.stop) } ?? false
  }

  /// Whether the user or a Claude Code answered the session's own summary card. A submit whose delivery is unknown
  /// doesn't count, because only its card offers Resend.
  var ownSummaryAnswered: Bool {
    guard let ref = ownSummaryRef else { return false }
    // The app deletes unsent text on a decision once no item shows the list, so only a submit answers a list.
    let messaged = tracked.contains { $0.ref == ref } && sessionSummary?.value.decisions.formList == false
    return messaged || (submittedDecisionsRef == ref && decisionsDelivery != .unknown)
  }

  /// Whether sbd holds an answer to the item that `ref` names, in its queue or in a paste that hasn't ended.
  func answerHeld(to ref: String) -> Bool {
    tracked.contains { $0.held && $0.ref == ref }
      || (submittedDecisionsRef == ref && decisionsDelivery == .sending)
  }

  /// Counts a model call that the event records toward `triage.perHour`. A
  /// skipped call does not count.
  mutating func countSummaryCall(_ event: Event) {
    guard event.data["skipped"] == nil else { return }
    summaryCalls = summaryCalls.filter { event.t - $0 < AutoContinue.hourMs } + [event.t]
  }
}

/// How an item's Summary shows the session's last reply.
public enum ReplyPresentation: Equatable, Sendable {
  /// The short reply shows as the Summary's text, in place of the model's or the fallback's summary.
  case replacesSummary
  /// A "Read the full reply" link opens the reply in the side panel.
  case collapsed
  /// The Summary shows no reply. The side panel can still show it.
  case none
}

/// The triage list: one item for each session that needs the user or that
/// Claude can continue, and the order the list shows them in.
public enum Triage {
  /// The longest title of an item that a model, a session's card, a prompt card, or an offer gives.
  public static let titleLength = 60
  /// The longest title of a rule item. A rule's reason can name a team, a PR, and a duration.
  public static let ruleTitleLength = 100
  /// The kind of the event that `sb summary set` records.
  public static let sessionEvent = "summary"

  /// The field of a `sent` event that holds the ref of the item that the message answers: the session's own summary card
  /// or the item of its last reply.
  public static let answersKey = "answers"

  /// The field of a `reconciled` event that holds the id of the session's card, when the event carries a new reply and the
  /// transcript holds a prompt from after the card.
  public static let endedCardKey = "endedCard"

  /// The session's item, or nil when it needs nothing from the user.
  /// `verdict` is the session's attention verdict. An open decision list
  /// puts its stored decisions on the item, so a later card or rule doesn't
  /// replace the answers. A held prompt's item keeps none, because the
  /// prompt needs its own answer first. Each draft's `post` comes from the
  /// session's PR and the draft reply facts.
  public static func item(_ facts: SessionFacts, _ verdict: Verdict, kind: SessionKind) -> TriageItem? {
    itemAndDecisions(facts, verdict, kind: kind).item
  }

  /// The session's item, its open decision list, and whether a submit sent
  /// the item's decisions, all from one live item. `claudeBlocked` says
  /// whether `blockedItem` gives the verdict an item.
  public static func itemAndDecisions(_ facts: SessionFacts, _ verdict: Verdict, kind: SessionKind) -> (
    item: TriageItem?, decisions: DecisionList?, decisionsSent: Bool, claudeBlocked: Bool
  ) {
    let blocked = blockedItem(verdict)
    // A verdict from the operator's items comes only while no prompt blocks, so its item comes first. The owner's
    // decision list stays in its facts while an ask shows, and comes back once the ask closes.
    if let routed = operatorSourcedItem(facts, verdict) { return (routed, nil, false, blocked != nil) }
    // A card or a summary from before the pause can stay in the facts, so it must not give a due pause's item.
    if let paused = pauseItem(verdict) { return (paused, nil, false, blocked != nil) }
    switch kind.inboxItems {
    case .all:
      let live = liveItem(facts, verdict)
      // The item of a held ask holds the decisions of the list that the user asked about, and its own ref can name a
      // later reply.
      let listRef = verdict.savedAtAsk ? facts.heldAsk?.ref : live?.ref
      return (
        item(facts, verdict, live: live), decisionList(facts, live: live, listRef: listRef),
        decisionsSent(facts, live: live, listRef: listRef), blocked != nil
      )
    case .blockingPrompts:
      return (promptItem(facts, verdict) ?? blocked, nil, false, blocked != nil)
    case .operatorItems:
      return (operatorItem(facts, verdict), nil, false, blocked != nil)
    }
  }

  /// The item of a claude that can't go on until the user fixes something, as `Verdict.claudeBlocked` lists, or nil
  /// for another verdict and for one that the user set aside. It carries no last reply, because a conversation's
  /// replies stay in its own view.
  static func blockedItem(_ verdict: Verdict) -> TriageItem? {
    guard verdict.claudeBlocked, AttentionState.inbox.contains(verdict.state) else { return nil }
    return ruleItem(verdict)
  }

  /// The item of a due pause on a session of any kind, or nil for another verdict and for a due pause that the user
  /// set aside. It offers no options, so it takes no reply question. The app shows the pause's buttons in their place.
  static func pauseItem(_ verdict: Verdict) -> TriageItem? {
    guard verdict.pauseDue != nil, AttentionState.inbox.contains(verdict.state) else { return nil }
    var item = ruleItem(verdict)
    item.ref = ruleRef(item.title)
    return item
  }

  /// The item of the first prompt that blocks the session, or nil when none
  /// does. A send card that came first does not hide a later permission card.
  static func promptItem(_ facts: SessionFacts, _ verdict: Verdict) -> TriageItem? {
    guard AttentionState.inbox.contains(verdict.state) else { return nil }
    if let card = facts.cards.first(where: { blocks($0.kind) }) {
      return cardItem(card, brief: facts.planBrief(for: card))
    }
    guard let open = Attention.openPromptVerdict(facts) else { return nil }
    return ruleItem(open)
  }

  /// Whether a card of this kind stops the session's turn until the user
  /// answers it. A send card does not: the turn goes on, and the card expires.
  /// An MCP server request, a script proposal, and a start on this Mac do, because the session ends its turn to
  /// wait for the user's decision.
  static func blocks(_ kind: Card.Kind) -> Bool {
    switch kind {
    case .permission, .question, .trust, .mcp, .script, .localStart, .account, .projectServers: true
    case .send: false
    }
  }

  /// Whether the session waits on a prompt that only the user can answer:
  /// a card that blocks it, or a Claude Code dialog that is open without a card.
  public static func hasBlockingPrompt(cards: [Card], openPrompt: Bool) -> Bool {
    openPrompt || cards.contains { blocks($0.kind) }
  }

  private static func item(_ facts: SessionFacts, _ verdict: Verdict, live: TriageItem?) -> TriageItem? {
    guard var item = live else { return nil }
    if let list = facts.decisionList, item.source != .card { item.decisions = list.decisions }
    for i in item.drafts.indices {
      if item.showsCardDrafts {
        item.drafts[i].post = sessionDraftPost(item.drafts[i], ref: item.draftRef, facts: facts)
      } else {
        item.drafts[i].replyTo = nil
        item.drafts[i].post = .copyOnly(reason: nil)
      }
    }
    if let pr = facts.pr {
      item.review?.attach(drafts: item.drafts, repo: pr.repo, number: pr.number)
      if item.source == .session, item.ref == sessionSummaryRef(facts, verdict),
        let calls = facts.sessionSummary?.value.reviewCalls
      {
        item.review?.attach(calls: calls, repo: pr.repo, number: pr.number)
      }
    }
    offerReviewThreadOptions(&item, held: verdict.savedAtAsk)
    return item
  }

  /// The two review thread options, in the order that an item offers them.
  public static let reviewThreadOptions = [
    TriageOption(label: "Evaluate review comments", action: .evaluateThreads),
    TriageOption(label: "Address review comments", action: .addressThreads),
  ]

  /// Whether `sb choose` reads `label` as the label of a review thread option.
  public static func namesReviewThreadOption(_ label: String) -> Bool {
    reviewThreadOptions.contains { optionKey(label, names: $0.label) }
  }

  /// Offers the two review thread options after the item's other options while its review covers a thread, so every
  /// other option keeps its number. Neither is the main option. Either option sends a prompt. A prompt drops the item
  /// with its drafts, and the user can then only copy an edited reply, not post it. So an item with a draft that can
  /// post and is not posted yet offers neither. A copy-only draft has no Post button, so it does not count.
  /// `held` is true while a decision's clarification holds the item that the user asked from. That item's review
  /// is a saved copy whose threads can be stale, so it offers neither. The saved copy can carry both options. The
  /// function removes them.
  static func offerReviewThreadOptions(_ item: inout TriageItem, held: Bool = false) {
    // `TriageCard.clean` refuses such a label. A card that an older sbd stored can still hold one.
    // `sb choose` by that label would run the card's own action.
    if item.source == .session || item.source == .summary {
      item.options.removeAll { !$0.action.isReviewThreads && namesReviewThreadOption($0.label) }
    }
    let unposted = item.drafts.contains { blocksReviewThreadOptions($0.post) }
    guard !held, !unposted, item.review?.covered.isEmpty == false else {
      item.options.removeAll { $0.action.isReviewThreads }
      return
    }
    item.options += reviewThreadOptions.filter { !item.offers($0) }
  }

  /// The `post` of a draft of the session's own summary, whose ref is `ref`.
  static func sessionDraftPost(_ draft: InboxDraft, ref: String, facts: SessionFacts) -> DraftPost {
    DraftReplies.state(draft, ref: ref, pr: facts.pr, facts: facts.draftReplies)
  }

  /// The number of drafts in the session's own summary that can post, or may post after a check, and that GitHub
  /// doesn't have yet.
  static func unpostedDrafts(_ facts: SessionFacts, _ verdict: Verdict) -> Int {
    sessionDrafts(facts, verdict).filter { blocksReviewThreadOptions($0.post) }.count
  }

  /// The drafts of the session's own summary that the item shows, each with its `post`.
  public static func sessionDrafts(_ facts: SessionFacts, _ verdict: Verdict) -> [InboxDraft] {
    guard let own = facts.sessionSummary?.value, !own.drafts.isEmpty, let ref = shownDraftsRef(facts, verdict)
    else {
      return []
    }
    return TriageItem(own, source: .session, ref: ref).drafts.map { draft in
      var draft = draft
      draft.post = sessionDraftPost(draft, ref: ref, facts: facts)
      return draft
    }
  }

  /// Whether a draft in this state would lose its Post button to the prompt that a review thread option sends: the
  /// draft can post, or may post after a check, and GitHub doesn't have it yet.
  static func blocksReviewThreadOptions(_ post: DraftPost) -> Bool {
    switch post {
    case .copyOnly, .posted: false
    case .checking, .unresolved, .ready, .posting, .unknown, .failed: true
    }
  }

  /// The open decision list, with the decisions of a later item in `newer`. `listRef` is the ref of the list whose
  /// decisions `live` holds.
  private static func decisionList(_ facts: SessionFacts, live: TriageItem?, listRef: String?) -> DecisionList? {
    guard var list = facts.decisionList else { return nil }
    if let live, listRef != list.ref { list.newer = live.decisions }
    return list
  }

  /// Whether the last accepted submit sent the decisions of the session's
  /// item. The item keeps them until the session's next prompt lands, and
  /// they don't open again.
  private static func decisionsSent(_ facts: SessionFacts, live: TriageItem?, listRef: String?) -> Bool {
    guard facts.decisionList == nil, let sent = facts.submittedDecisionsRef, let live else { return false }
    return listRef == sent && live.hasDecisionList
  }

  /// The ref of the item that the session's own summary gives, or nil when a
  /// card, an open permission, or an open question gives the item instead. It is nil too for an answered summary
  /// of a blocked claude, which hasn't taken the answer. A second click on an option would queue a second answer.
  static func sessionSummaryRef(_ facts: SessionFacts, _ verdict: Verdict) -> String? {
    hidesAnsweredSummary(facts, verdict) ? nil : shownDraftsRef(facts, verdict)
  }

  /// The ref of the session's own summary when the item shows its drafts: the summary's own item, or the item that says
  /// what blocks Claude in place of the answered summary.
  static func shownDraftsRef(_ facts: SessionFacts, _ verdict: Verdict) -> String? {
    promptLeads(facts, verdict) ? nil : facts.ownSummaryRef
  }

  private static func hidesAnsweredSummary(_ facts: SessionFacts, _ verdict: Verdict) -> Bool {
    verdict.claudeBlocked && facts.ownSummaryAnswered
  }

  /// Whether a card, an open permission, or an open question decides the session's item under `verdict`, in place of
  /// the session's own summary or its reply. A blocked claude's verdict leads a card that doesn't block, so that card
  /// decides nothing.
  static func promptLeads(_ facts: SessionFacts, _ verdict: Verdict) -> Bool {
    verdict.claudeBlocked ? facts.hasBlockingPrompt : facts.promptOpen
  }

  /// The item that the session's card, summary, rule, or reply gives.
  static func liveItem(_ facts: SessionFacts, _ verdict: Verdict) -> TriageItem? {
    guard AttentionState.inbox.contains(verdict.state) else { return nil }
    var item: TriageItem
    if verdict.savedAtAsk, let ask = facts.heldAsk {
      // The user can ask about a list from an earlier reply while a later reply gives the item, so the item keeps the
      // ref that it had then, not the list's.
      item = ask.item
      let at = item.callouts.firstIndex { $0.title.hasPrefix(prChangedPrefix) }
      if let at { item.callouts.remove(at: at) }
      if let pr = facts.pr, let callout = prChangedCallout(item, pr: PRSummary(pr)) {
        item.callouts.insert(callout, at: at ?? 0)
      }
    } else if !verdict.claudeBlocked, let card = facts.cards.first {
      // A blocked claude's verdict leads only a card that doesn't block, which the item leaves to the session's view.
      item = cardItem(card, brief: facts.planBrief(for: card))
    } else if let own = facts.sessionSummary?.value, let ref = sessionSummaryRef(facts, verdict) {
      item = TriageItem(own, source: .session, ref: ref)
      addPRChange(to: &item, pr: facts.pr)
      if verdict.source != .reply { addRule(verdict, to: &item) }
      for rule in verdict.also { addRule(rule, to: &item) }
    } else if fromReply(facts, verdict) || replyAsks(facts, verdict) {
      item = turnItem(facts, verdict.source == .reply ? verdict : Attention.replyVerdict(facts.askReply ?? ""))
      addHolds(rulesBesideAsk(facts, verdict), to: &item)
    } else {
      item = ruleItem(verdict)
      item.askBehind = Attention.askBehind(verdict, facts)
      // A Ready to merge item offers Acknowledge as an option, so it has no Acknowledge box to say this.
      if item.askBehind {
        for i in item.options.indices where item.options[i].action == .dismiss {
          item.options[i].detail = TriageItem.askBehindDetail
        }
      }
      addLastReply(facts, verdict, to: &item)
      let drafts = hidesAnsweredSummary(facts, verdict) ? sessionDrafts(facts, verdict) : []
      if !drafts.isEmpty {
        item.hiddenCardRef = facts.ownSummaryRef
        // The item keeps a posted draft too, because a draft's number is its place in the list.
        item.drafts = drafts
      }
    }
    item.answerHeld = item.source.takesAnswer && facts.answerHeld(to: item.ref)
    return item
  }

  /// The item of the last reply: the model's summary, or the fallback from the reply. A kept
  /// ask's item leads instead, with the last turn's summary as its summary. It keeps the ask's ref, so an
  /// answer, a draft, or an open decision list that the user started on the ask still matches the item.
  private static func turnItem(_ facts: SessionFacts, _ verdict: @autoclosure () -> Verdict) -> TriageItem {
    var item: TriageItem
    if let kept = facts.openAsk {
      item = kept.triage.map { TriageItem($0, source: .summary) } ?? fallbackItem(kept.reply, verdict())
      if let newer = lastTurnSummary(facts) { item.summary = newer }
    } else {
      item =
        facts.triage.map { TriageItem($0.value, source: .summary) } ?? fallbackItem(facts.lastReply ?? "", verdict())
    }
    item.ref = facts.replyItemRef
    addPRChange(to: &item, pr: facts.pr)
    return item
  }

  /// Whether the last reply asks something and no turn runs, while a rule decides the verdict. The reply's item then
  /// leads, and the rule adds a callout. A prompt whose turn ended without a Stop, as after Escape, leaves the ask
  /// open. A failed removal's item offers Retry and Keep, so it leads. So does the item that says why claude can't go
  /// on with that prompt, as `stoppedPrompt` finds.
  static func replyAsks(_ facts: SessionFacts, _ verdict: Verdict) -> Bool {
    !verdict.removalFailed && !verdict.savedAtAsk && !facts.turnRunning && !stoppedPrompt(facts, verdict)
      && !promptLeads(facts, verdict) && facts.sessionSummary == nil && replyAsk(facts.askReply ?? "") != nil
  }

  /// Whether the verdict says why claude can't go on with a prompt that came after the last reply. A message that
  /// waits for the prompt box is such a prompt, though claude has not taken it. So is the prompt of a launch that
  /// stopped at a startup screen that sbd can't read.
  private static func stoppedPrompt(_ facts: SessionFacts, _ verdict: Verdict) -> Bool {
    let unreadLaunch = facts.startupScreen != nil && facts.lastLaunchPrompt?.isEmpty == false
    return (facts.promptSinceReply || facts.promptBoxMissing || unreadLaunch)
      && (verdict.claudeBlocked || verdict.usageLimited)
  }

  /// The rules that the turn's item shows beside the reply's ask, or none when a rule's own item leads.
  public static func rulesBesideAsk(_ facts: SessionFacts, _ verdict: Verdict) -> [Verdict] {
    if fromReply(facts, verdict) { return verdict.also }
    return replyAsks(facts, verdict) ? [verdict] + verdict.also : []
  }

  /// Adds each rule that holds the session beside the reply's ask. Each rule gives one callout, ahead of the item's
  /// own, and its options after the item's. None of the rule's options is the main option, because the ask leads.
  /// A rule's review panel and overdue waits become the item's.
  static func addHolds(_ rules: [Verdict], to item: inout TriageItem) {
    guard !rules.isEmpty else { return }
    item.callouts.insert(contentsOf: rules.map(holdCallout), at: 0)
    // A Waiting rule without options, such as an open wait, leaves the ask's lone option as the main one.
    if rules.contains(where: { $0.state != .waiting }) { item.besideAsk = true }
    for rule in rules {
      if let review = rule.review { item.review = review }
      if !rule.overdueWaits.isEmpty { item.details.overdueWaits = rule.overdueWaits }
      // A multi-select item ticks every send option, so a rule's message would join the answers to the ask.
      for var option in rule.options where !item.offers(option) && !item.isTickable(option) {
        option.recommended = false
        option.byRule = true
        item.options.append(option)
        item.besideAsk = true
      }
    }
  }

  /// The one callout of a rule beside the reply's ask. The rule's own callouts become its body.
  static func holdCallout(_ rule: Verdict) -> Callout {
    let lines = rule.callouts.map { $0.body.isEmpty ? $0.title : "\($0.title): \($0.body)" }
    // The title cuts a long reason short, and the reason can end with why a request's hold ended.
    let reason = rule.reason.count > ruleTitleLength ? [reasonMarkdown(rule.reason)] : []
    return ruleCallout(rule, body: (reason + lines).joined(separator: "\n"))
  }

  /// The callout that gives a rule's reason. It is a warning when the rule needs the user.
  private static func ruleCallout(_ rule: Verdict, body: String = "") -> Callout {
    Callout(kind: rule.state == .needsYou ? .warning : .info, title: ruleTitle(rule.reason), body: body)
  }

  /// The line that comes before the turn's summary on a rule item.
  public static let lastReplyLabel = "Last reply:"

  /// Puts the turn's summary under `lastReplyLabel`, after the rule's own summary when it has one, so the item says
  /// what the turn found and doesn't repeat its title. A running turn's reply belongs to an earlier turn.
  private static func addLastReply(_ facts: SessionFacts, _ verdict: Verdict, to item: inout TriageItem) {
    guard !facts.turnRunning, !facts.promptSinceReply, let turn = lastTurnSummary(facts) else { return }
    item.summary = (verdict.summary.map { $0 + "\n" } ?? "") + lastReplyLabel + "\n" + turn
    guard let summary = facts.triage?.value else { return }
    // A held ask recomputes the callout from `seen`.
    item.seen = summary.seen
    if let pr = facts.pr, let callout = prChangedCallout(item, pr: PRSummary(pr)) { item.callouts.append(callout) }
  }

  /// The model's summary of the last reply, else the reply's closing section, or nil when it is
  /// blank.
  private static func lastTurnSummary(_ facts: SessionFacts) -> String? {
    let turn = facts.triage?.value.summary ?? closingSection(facts.lastReply ?? "")
    return turn.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : turn
  }

  /// Puts the callout that says that the PR changed ahead of the item's own callouts. A rule's callouts go ahead of it.
  private static func addPRChange(to item: inout TriageItem, pr: PullRequest?) {
    // `PRSummary.init` copies the whole PR. `Service.summary` builds every item each second.
    guard item.seen != nil, let pr, let callout = prChangedCallout(item, pr: PRSummary(pr)) else { return }
    item.callouts.insert(callout, at: 0)
  }

  /// The start of the callout that says that the PR changed after the item's writer saw it.
  public static let prChangedPrefix = "PR changed since this summary: "

  /// The callout that gives the PR's line now, when it differs from the line that the item's writer saw.
  public static func prChangedCallout(_ item: TriageItem, pr: PRSummary?) -> Callout? {
    guard let seen = item.seen, let line = pr?.line, seen.pr != line else { return nil }
    return Callout(kind: .info, title: prChangedPrefix + line)
  }

  /// Adds what a rule found after the session wrote its card. The rule's
  /// reason, with its summary as the body, and its callouts come before the card's callouts. The rule's options
  /// come after the card's options, except an action the card already offers.
  /// The card's main option stays the main option, except a merge option of
  /// the card while the rule's review has an amber row. The rule's review
  /// becomes the item's.
  static func addRule(_ verdict: Verdict, to item: inout TriageItem) {
    if let review = verdict.review { item.review = review }
    item.callouts.insert(contentsOf: [ruleCallout(verdict, body: verdict.summary ?? "")] + verdict.callouts, at: 0)
    item.details.overdueWaits = verdict.overdueWaits
    let lead = item.primary
    let added = verdict.options.filter { !item.offers($0) }
    item.options += added.map { option in
      var option = option
      if lead != nil { option.recommended = false }
      option.byRule = true
      return option
    }
    if let lead, let i = item.options.firstIndex(of: lead) { item.options[i].recommended = true }
    // A card can offer its own merge option, which would skip the rule's demoted one.
    if verdict.review?.amber.isEmpty == false {
      for i in item.options.indices where item.options[i].action == .merge { item.options[i].recommended = false }
    }
  }

  /// Whether the verdict is the one that the session's last reply gives, and
  /// no card, prompt, or rule decided it.
  static func fromReply(_ facts: SessionFacts, _ verdict: Verdict) -> Bool {
    !facts.promptOpen && verdict.source == .reply
  }

  /// A reply of at most this many characters, after trimming, shows whole. The Inbox's pane at 1024 pt shows
  /// about that much without scrolling.
  public static let wholeReplyCharacters = 1_200
  /// A reply of at most this many lines, after trimming, shows whole.
  public static let wholeReplyLines = 20

  /// How an item's Summary shows the session's last reply. `reply` is the
  /// hook's `session.lastReply`. A rule item shows no reply, because its
  /// summary already gives the turn's summary. `listOpen` is true while the
  /// item's decision list is open.
  public static func replyPresentation(item: TriageItem, reply: String, listOpen: Bool) -> ReplyPresentation {
    let whole: ReplyPresentation
    switch item.source {
    case .card, .report, .rule: return .none
    case .session: whole = .collapsed
    case .summary, .fallback: whole = .replacesSummary
    }
    guard let first = reply.firstIndex(where: { !$0.isWhitespace }),
      let last = reply.lastIndex(where: { !$0.isWhitespace })
    else { return .none }
    guard whole != .collapsed, !listOpen, item.decisions.isEmpty else { return .collapsed }
    // The selected card calls this on every render, so a long reply is read only one character past the limit.
    let text = reply[first...last].prefix(wholeReplyCharacters + 1)
    let short = text.count <= wholeReplyCharacters && text.lazy.filter(\.isNewline).count < wholeReplyLines
    return short ? whole : .collapsed
  }

  /// The question or the offer that the reply ends with, as `Attention.classify` finds it, or nil.
  public static func replyAsk(_ reply: String) -> String? { Attention.classify(reply).ask }

  /// The summary that a `triage` event gives for the reply that `stop` keys, as `SessionFacts.lastStop` describes, or
  /// nil when the event names another reply, failed, or was skipped.
  static func summary(_ event: Event, forStop stop: Int64) -> TriageSummary? {
    guard stop != 0, event.data["stop"]?.int.map(Int64.init) == stop, event.data["error"] == nil,
      event.data["skipped"] == nil
    else { return nil }
    return try? JSONCoding.convert(event.data, to: TriageSummary.self)
  }

  /// Whether the turn that just ended needs a summary: the session is in the Inbox, no prompt answered the reply,
  /// the reply is not blank, and no summary exists yet. The item of a held ask, an operator's report, a due pause, or
  /// an open card or prompt doesn't show the turn's summary, so it needs none.
  public static func needsSummary(_ facts: SessionFacts, _ verdict: Verdict) -> Bool {
    mayNeedSummary(facts) && AttentionState.inbox.contains(verdict.state) && !promptLeads(facts, verdict)
      && !verdict.savedAtAsk && !verdict.fromOperator && verdict.pauseDue == nil
  }

  /// The part of `needsSummary` that reads no verdict. A caller that must evaluate the session first can check it
  /// before that cost. A summary names the reply's event, so a reply that the store rejected waits for its stored id.
  public static func mayNeedSummary(_ facts: SessionFacts) -> Bool {
    facts.lastStop > 0 && facts.triage == nil && facts.lastReply?.nonBlank != nil && !facts.promptSinceReply
  }

  /// `brief` is the model's TL;DR of the card's plan, from `SessionFacts.planBrief(for:)`.
  static func cardItem(_ card: Card, brief: PlanBrief? = nil) -> TriageItem {
    func approval(
      _ summary: String, title itemTitle: String? = nil, allow: String = "Allow", deny: String = "Deny",
      detail: String? = nil, recommended: Bool, extra: [TriageOption] = [], details: TriageDetails = TriageDetails()
    ) -> TriageItem {
      TriageItem(
        title: itemTitle ?? title(card.reason), kind: .approval, summary: summary,
        options: [
          TriageOption(label: allow, detail: detail, action: .allow, recommended: recommended),
          TriageOption(label: deny, detail: detail, action: .deny),
        ] + extra, source: .card, ref: card.ref, details: details)
    }
    switch card.kind {
    case .send:
      return approval(
        "Claude asks to send \(card.summary). Nothing is sent until you send it.", allow: "Send", deny: "Cancel",
        recommended: false,
        details: TriageDetails(
          openByDefault: true, toolInput: .init(tool: card.tool, text: card.send?.text ?? ""),
          targets: (card.send?.targets ?? []).map { sessionMention(name: $0.name, id: $0.id) }))
    case .trust:
      return approval(
        [
          "Claude Code asks whether you trust \(codeSpan(card.summary)) before it starts. Trust lets it read, edit, and run files there.",
          card.trustNote(path: codeSpan), "Exit stops it and keeps your message for the next start.",
        ].compactMap(\.self).joined(separator: " "),
        allow: "Trust", deny: "Exit", detail: card.trustNeedsTerminal ? "Answer it in the terminal" : nil,
        recommended: !card.trustNeedsTerminal)
    case .account:
      let dialog = card.accountDialog
      // sbd picks nothing in a menu that it can't read, so such a card offers only the terminal.
      let options =
        dialog?.canPick == true
        ? [
          TriageOption(label: "Copy and continue", action: .allow, recommended: true),
          TriageOption(label: "Exit", action: .deny),
        ] : []
      return TriageItem(
        title: title(card.reason), kind: .approval, summary: dialog.map(accountSummary) ?? "", options: options,
        source: .card, ref: card.ref)
    case .projectServers:
      // Enable runs a command that the checkout chose, so neither option is the default.
      let dialog = card.serversDialog ?? ServersDialog(count: nil, servers: [])
      return approval(
        "Claude Code found \(dialog.title(name: codeSpan)) in this project, and asks about "
          + "\(dialog.count == 1 ? "it" : "them") before it starts. " + dialog.note,
        allow: dialog.enableLabel, deny: dialog.rejectLabel,
        detail: dialog.isComplete ? nil : "Answer it in the terminal", recommended: false)
    case .mcp:
      return approval(
        card.mcpRequest?.effect ?? "", recommended: true,
        details: TriageDetails(
          openByDefault: true, toolInput: .init(tool: card.tool, text: card.mcpRequest?.reason ?? "")))
    case .script:
      // Allow stores a command that runs with no permission prompt, so neither option is the default.
      let proposal = card.scriptProposal?.value
      return approval(
        proposal.map(scriptSummary) ?? "", recommended: false,
        details: TriageDetails(
          openByDefault: true, toolInput: .init(tool: card.tool, text: proposal?.command ?? ""),
          notes: proposal.map(scriptNotes) ?? []))
    case .localStart:
      // Allow starts a session on this Mac with a host's prompt, so neither option is the default. The item holds no tool
      // input, because the app then leaves the card's own text to the Details.
      return approval(card.localStart.map { localStartSummary($0.value) } ?? "", recommended: false)
    case .permission:
      let plan = card.markdown
      return approval(
        plan.map { planSummary(card, plan: $0, brief: brief) } ?? permissionSummary(card),
        title: plan.map { _ in planTitle(card) },
        detail: card.needsTerminal ? "Answer it in the terminal" : nil, recommended: !card.needsTerminal,
        extra: card.offeredExtras.compactMap { extra in
          extra.triageAction.map { TriageOption(label: extra.label, action: $0) }
        },
        details: TriageDetails(
          openByDefault: !summaryShowsCall(card),
          toolInput: .init(tool: card.tool, text: card.details, planMode: card.planMode)))
    case .question:
      // Several questions take more than a click or a set of ticks.
      let only = card.questions.count == 1 ? card.questions.first : nil
      let options = (only?.options ?? []).map {
        TriageOption(label: $0.label, detail: $0.description, action: .answer, message: $0.label)
      }
      return TriageItem(
        title: title(card.reason), kind: .question,
        summary: card.questions.map(\.question).joined(separator: " "), options: options,
        multiSelect: only?.multiSelect ?? false, source: .card, ref: card.ref)
    }
  }

  /// The Summary of an account card: why Claude Code asks, what each option does, and the usage limit that led to the
  /// move. It says that Exit keeps a message only when the card holds one. A card whose menu sbd can't read names
  /// no option and sends the user to the terminal. The login and Claude's message are screen
  /// text, so they are escaped.
  static func accountSummary(_ dialog: AccountDialogCard) -> String {
    let login = codeSpan(dialog.loggedInAs)
    let started = dialog.from.map { "the \(TurnFailure.accountName($0)) account" } ?? "another account"
    let moved =
      dialog.to.map {
        " Switchboard moved it to the \(TurnFailure.accountName($0)) account, where claude runs as \(login)."
      }
      ?? " Claude runs as \(login) now."
    var parts = [
      "Claude Code stopped at a prompt that asks which account continues this session. It started under \(started).\(moved)"
    ]
    if let account = dialog.limitAccount {
      let said = dialog.limitMessage.map { " with \u{201C}\(MarkdownText.escaped($0))\u{201D}" } ?? ""
      parts.append("Its last turn stopped on the \(TurnFailure.accountName(account)) account's usage limit\(said).")
    }
    guard dialog.canPick else {
      parts.append(
        "Switchboard can't read the prompt's menu, as when the terminal is too narrow for it. Answer it in the terminal."
      )
      return parts.joined(separator: " ")
    }
    parts.append(
      "Copy and continue copies the session to \(login) and goes on there. The original stays with the account that started it."
    )
    let exit =
      dialog.keepsMessage ? "Exit stops claude and keeps your message for the next start." : "Exit stops claude."
    parts.append("\(exit) To sign in as another account, choose Change login in the terminal.")
    return parts.joined(separator: " ")
  }

  /// The title of a plan's approval, which names the plan's file when the call writes one.
  public static func planTitle(_ card: Card) -> String {
    title(planFile(card).map { "approve the plan in \($0)" } ?? "approve the plan")
  }

  /// The Summary of a plan's approval: the model's TL;DR of the plan, else the plan's first heading or line.
  /// The plan is the session's text and the Summary is drawn as Markdown, so both are escaped.
  static func planSummary(_ card: Card, plan: String, brief: PlanBrief?) -> String {
    if let brief {
      let cut = PlanBrief.isCut(plan) ? " \(PlanBrief.cutSummary)" : ""
      return MarkdownText.escaped(brief.text) + cut
    }
    let file = planFile(card).map { " in \(codeSpan($0))" } ?? ""
    let first = PlanBrief.firstLine(plan).map { ": \(MarkdownText.escaped($0))" } ?? ""
    return "Claude asks you to approve its plan\(file)\(first)"
  }

  /// The name of the file that a plan's call writes, or nil when the call writes none.
  private static func planFile(_ card: Card) -> String? {
    guard card.tool == "Write", let path = card.input["file_path"]?.string else { return nil }
    return (path as NSString).lastPathComponent
  }

  /// What a script proposal's item says it does: where and how often the command runs.
  static func scriptSummary(_ p: ScriptProposal) -> String {
    return
      "Claude asks to \(p.whatText) in \(p.targetName) (\(codeSpan(p.folder))), \(p.timingText). Nothing runs until you allow it."
  }

  /// What the item of a start on this Mac says. A session on the host chose its own name, so the name is escaped. A host
  /// reads the item, so this reads nothing that sbd resolved on this Mac.
  static func localStartSummary(_ p: LocalStartProposal) -> String {
    let caller = MarkdownText.escaped(oneLine(p.callerName, max: LocalStartRequest.maxName))
    return
      "\(caller) on \(MarkdownText.escaped(p.host)) asks to start a session on this Mac: \(codeSpan(p.request.repository)) on the new branch \(codeSpan(p.request.branch)). Nothing starts until you allow it."
  }

  /// The proposal's reason, the command that an edit replaces, and the note about code in the session's folder.
  static func scriptNotes(_ p: ScriptProposal) -> [String] {
    var notes: [String] = []
    if !p.reason.isEmpty { notes.append("Reason: \(p.reason)") }
    if let before = p.before { notes.append("Replaces: \(before.command.printable)") }
    notes.append(ScriptProposal.worktreeNote)
    return notes
  }

  /// A rule's reason for a card, which draws it as Markdown. The reason can hold a check or CI job name that an outsider
  /// wrote.
  private static func reasonMarkdown(_ reason: String) -> String {
    MarkdownText.withoutHiddenLinks(capitalized(reason))
  }

  static func ruleItem(_ verdict: Verdict) -> TriageItem {
    let text = reasonMarkdown(verdict.reason)
    let title = ruleTitle(verdict.reason)
    return TriageItem(
      title: title, kind: verdict.kind,
      summary: verdict.summary ?? (text.hasSuffix(".") ? text : text + "."),
      options: verdict.options, callouts: verdict.callouts, review: verdict.review, source: .rule,
      ref: ruleRef(title), details: TriageDetails(overdueWaits: verdict.overdueWaits))
  }

  /// Yes and No `send` options for an offer that a yes or no answers, or none.
  static func yesNo(_ offer: String) -> [TriageOption] {
    OfferText.isYesNo(offer) ? offerAnswers.map { TriageOption(label: $0, action: .send, message: $0) } : []
  }

  /// The messages of the buttons that answer an offer.
  static let offerAnswers = ["Yes", "No"]

  /// The reply's closing section as the summary. An offer's title starts
  /// with its verb, and an offer that a yes or no answers gets Yes and No.
  /// Neither is the main option, because the offer can be a delete.
  static func fallbackItem(_ reply: String, _ verdict: Verdict) -> TriageItem {
    let summary = closingSection(reply)
    switch Attention.classify(reply) {
    case .question:
      return TriageItem(title: title(verdict.reason), kind: .question, summary: summary, source: .fallback)
    case .offer(let step):
      guard let asked = Attention.lastQuestion(reply), asked.question == step else {
        return TriageItem(title: title(step), kind: .approval, summary: summary, source: .fallback)
      }
      return TriageItem(
        title: OfferText.title(question: step, previous: asked.previous), kind: .approval,
        summary: summary, options: yesNo(step), source: .fallback)
    case .other:
      return TriageItem(title: title(verdict.reason), kind: .info, summary: summary, source: .fallback)
    }
  }

  /// A fallback summary lists at most this many items of a list.
  static let closingItems = TriageSummarizer.maxDecisions

  /// The reply's last list when at most one paragraph follows it: the line
  /// before the list, a line for each item, and that paragraph. Otherwise the
  /// reply's last paragraph. Every word comes from the reply, so a list of
  /// changes reads as the reply wrote it and not as a list of decisions.
  static func closingSection(_ reply: String) -> String {
    let lastParagraph = Attention.lastParagraph(reply) ?? ""
    let blocks = MarkdownBlock.parse(reply)
    guard let at = blocks.lastIndex(where: { if case .list = $0 { true } else { false } }),
      case .list(let number, let items) = blocks[at]
    else { return lastParagraph }
    var closing: String?
    switch blocks[(at + 1)...].first {
    case nil: break
    case .paragraph(let text) where at + 2 == blocks.count: closing = text.plain
    default: return lastParagraph
    }
    let itemLines = items.prefix(closingItems).enumerated().compactMap { i, item -> String? in
      guard case .paragraph(let text) = item.blocks.first else { return nil }
      let box = item.checked.map { $0 ? "[x] " : "[ ] " } ?? ""
      let marker = (number.map { "\($0 + i). " } ?? "- ") + box
      return oneLine(marker + itemLine(text.plain), max: TriageCard.lineLength)
    }
    guard !itemLines.isEmpty else { return lastParagraph }
    let lead: String? =
      switch at > 0 ? blocks[at - 1] : nil {
      case .paragraph(let text): text.plain.components(separatedBy: "\n").last
      case .heading(_, let text): text.plain
      default: nil
      }
    let lines =
      [lead.map { oneLine($0, max: TriageCard.lineLength) }] + itemLines
      + [items.count > closingItems ? "…" : nil, closing]
    return lines.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
  }

  /// A list item on one line. An item that names a recommendation keeps its
  /// first sentence and the first sentence that recommends.
  static func itemLine(_ text: String) -> String {
    let line = oneLine(text, max: .max)
    guard line.localizedCaseInsensitiveContains("recommend") else { return line }
    // A list item can start with a flag such as --squash. The text has no markup left, so the split trims only
    // whitespace.
    let sentences = Attention.sentences(line, trimming: .whitespaces)
    guard let pick = sentences.dropFirst().first(where: { $0.localizedCaseInsensitiveContains("recommend") }) else {
      return line
    }
    return sentences[0] + " " + pick
  }

  /// The ref of a rule item with this title.
  static func ruleRef(_ title: String) -> String { "rule:\(title)" }

  /// The ref of the rule item that `verdict` gives.
  public static func ruleRef(_ verdict: Verdict) -> String { ruleItem(verdict).ref }

  /// `data` with the refs of renamed replies replaced, wherever an event names an item. `renamed` maps the old event ids
  /// to the new ones.
  public static func renamingReplies(_ renamed: [Int64: Int64], in data: JSON) -> JSON {
    guard !renamed.isEmpty else { return data }
    let refs = Dictionary(uniqueKeysWithValues: renamed.map { (stopRef($0), stopRef($1)) })
    func rename(_ value: JSON, key: String?) -> JSON {
      switch value {
      case .string(let ref) where key == "ref" || key == "item" || key == answersKey: .string(refs[ref] ?? ref)
      case .object(let fields):
        .object(Dictionary(uniqueKeysWithValues: fields.map { ($0, rename($1, key: $0)) }))
      case .array(let values): .array(values.map { rename($0, key: nil) })
      default: value
      }
    }
    return rename(data, key: nil)
  }

  /// The ref of the item of the reply that the event with this id carried, as `SessionFacts.lastReplyEvent` describes.
  static func stopRef(_ stop: Int64) -> String { "stop:\(stop)" }

  /// The ref of the item of the session's card that the `summary` event with this id recorded.
  static func summaryRef(_ id: Int64) -> String { "summary:\(id)" }

  private static let reportPrefix = "report:"
  private static let heldPrefix = "held:"

  /// The ref of an ask item whose latest report is `id`.
  static func reportRef(_ id: Int64) -> String { reportPrefix + String(id) }

  public static func isReportRef(_ ref: String) -> Bool { ref.hasPrefix(reportPrefix) }

  /// The id of the latest report that an ask item's ref names, or nil for any other ref.
  public static func reportID(ref: String) -> Int64? {
    isReportRef(ref) ? Int64(ref.dropFirst(reportPrefix.count)) : nil
  }

  /// The ref of the item of the Operator's overdue waits with these ids.
  static func heldRef(_ waitIDs: [String]) -> String { heldPrefix + waitIDs.joined(separator: ",") }

  public static func isHeldRef(_ ref: String) -> Bool { ref.hasPrefix(heldPrefix) }

  /// A reason line as a title: its first letter capitalized, and the first
  /// "; " a colon.
  static func title(_ reason: String, max: Int = titleLength) -> String {
    let text = capitalized(reason).replacingOccurrences(of: "; ", with: ": ")
    return oneLine(text, max: max)
  }

  /// The title of a rule item. `ruleItem`, `addRule`, and `ItemContext` must agree on it, so a `rule:` ref matches.
  static func ruleTitle(_ reason: String) -> String { title(reason, max: ruleTitleLength) }

  /// The picks as one option, whose message is the one reply that they send.
  /// `picks` is not empty.
  public static func combined(_ picks: [TriageOption]) -> TriageOption {
    var option = picks[0]
    option.message = message(for: picks)
    return option
  }

  /// The one reply that a multi-select card's picks send. Answers name
  /// their labels separated by commas, as `Card.match` reads them. Messages
  /// go one per line as a list, or alone for a single pick.
  public static func message(for picks: [TriageOption]) -> String {
    let texts = picks.map(\.messageOrLabel)
    if picks.first?.action == .answer { return texts.joined(separator: ", ") }
    return texts.count == 1 ? texts[0] : texts.map { "- \($0)" }.joined(separator: "\n")
  }

  public static func capitalized(_ text: String) -> String {
    text.prefix(1).uppercased() + text.dropFirst()
  }

  public static func uncapitalized(_ text: String) -> String {
    text.prefix(1).lowercased() + text.dropFirst()
  }

  /// The length of the longest run of backticks in `text`.
  static func longestBacktickRun(_ text: String) -> Int {
    var longest = 0
    var run = 0
    for c in text {
      run = c == "`" ? run + 1 : 0
      longest = max(longest, run)
    }
    return longest
  }

  // MARK: Order

  /// The list's groups, first to last: a held prompt or question; a decision,
  /// question, or approval that a summary found; PR actions; finished work
  /// to review; and what Claude can continue.
  static func rank(_ s: SessionSummary) -> Int? {
    guard let item = s.triage else { return nil }
    if s.state == .canContinue { return 4 }
    if item.source == .card { return 0 }
    switch item.kind {
    case .decision, .question, .approval: return 1
    case .action: return 2
    case .review, .info: return 3
    }
  }

  /// Whether the session's item may reach the Inbox, the badge, the menu bar,
  /// a notification, or Next Needing You. The app checks this itself, so a
  /// summary from an older sbd cannot add an item that this rule leaves out.
  public static func inInbox(_ s: SessionSummary) -> Bool {
    isListed(
      kind: s.kind, source: s.triage?.source, pauseDue: s.pauseDue != nil && s.triage != nil,
      blocking: hasBlockingPrompt(cards: s.cards, openPrompt: s.openPrompt) || showsBlockedClaude(s))
  }

  /// The item that the Inbox lists for the session, or nil for none. It builds no summary, which takes too much stack
  /// for each tick.
  public static func inboxItem(_ facts: SessionFacts, _ verdict: Verdict, kind: SessionKind) -> TriageItem? {
    guard AttentionState.inbox.contains(verdict.state) else { return nil }
    let shown = itemAndDecisions(facts, verdict, kind: kind)
    guard let item = shown.item else { return nil }
    let blocked = shown.claudeBlocked && item.source == .rule
    return isListed(
      kind: kind, source: item.source, pauseDue: verdict.pauseDue != nil,
      blocking: facts.hasBlockingPrompt || blocked) ? item : nil
  }

  /// A due pause's item is the reminder or the answer that the pause asked for, so it reaches the Inbox on every kind.
  private static func isListed(kind: SessionKind, source: TriageSource?, pauseDue: Bool, blocking: Bool) -> Bool {
    pauseDue || itemSourceAllowed(kind: kind, source: source, blocking: blocking)
  }

  /// Whether the session's item is the rule item of a claude that can't go on until the user fixes something, as
  /// `SessionSummary.claudeBlocked` says. The Inbox and `ChatMark` both read it, so they agree on any summary.
  public static func showsBlockedClaude(_ s: SessionSummary) -> Bool {
    s.claudeBlocked == true && s.triage?.source == .rule
  }

  /// Whether an item from `source` (nil for no item) may reach the Inbox on a session of `kind`. `blocking` says
  /// whether a prompt, or a blocked claude's rule item, stops the session's turn.
  public static func itemSourceAllowed(kind: SessionKind, source: TriageSource?, blocking: Bool) -> Bool {
    // Background follow-through routes its asks and overdue waits to a session of any kind (#410).
    if source == .report { return true }
    return switch kind.inboxItems {
    case .all: true
    case .blockingPrompts: source != nil && blocking
    case .operatorItems:
      // The summary doesn't say which rule gave a `.rule` item. sbd gives the operator one only for a dialog
      // without a card, an exit at the trust dialog, a resume that claude refused for Code Mode, a held message that
      // finds no prompt box, or a `notify` outcome, and each reaches the Inbox.
      switch source {
      case .report, .rule: true
      case .card: blocking
      case .session, .summary, .fallback, nil: false
      }
    }
  }

  /// How the Inbox, the menu bar, and a notification name the session. A group chat with the default name of its
  /// group goes by that name. Another chat of the group adds its own name after it. A Manager conversation says that
  /// it is one.
  public static func inboxName(_ s: SessionSummary, groupName: String?) -> String {
    switch s.kind {
    case .work: s.name
    case .chat: groupName.map { Chat.title(group: $0, name: s.name) } ?? s.name
    case .manager: s.name == Manager.name ? s.name : "Manager: \(s.name)"
    case .operator: "Background follow-through"
    case .operatorChat: s.name
    }
  }

  /// Whether sbd asks a model to summarize the session's turns. A summary
  /// feeds only an item that a turn's reply may give.
  public static func summarizes(_ kind: SessionKind) -> Bool { kind.inboxItems == .all }

  /// Whether the session needs the user and counts toward the Inbox and the badge.
  public static func needsYou(_ s: SessionSummary) -> Bool { s.state.needsUser && inInbox(s) }

  /// The sessions that have an item: the highlighted ones first, then by group, then oldest first.
  public static func order(_ sessions: [SessionSummary]) -> [SessionSummary] {
    var ranked: [(session: SessionSummary, rank: Int)] = []
    for s in sessions where inInbox(s) {
      if let r = rank(s) { ranked.append((s, r)) }
    }
    ranked.sort { a, b in
      if a.session.isHighlighted != b.session.isHighlighted { return a.session.isHighlighted }
      if a.rank != b.rank { return a.rank < b.rank }
      if a.session.since != b.session.since { return a.session.since < b.session.since }
      return a.session.id < b.session.id
    }
    return ranked.map(\.session)
  }

  /// A group of Inbox items under one header.
  public struct Section: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var sessions: [SessionSummary]
  }

  /// The Inbox's sections: a Highlighted section when any item is highlighted, then one per state of
  /// `AttentionState.inbox` that has items that aren't highlighted, in that order. Each keeps the order of
  /// `ordered`, which it doesn't sort.
  public static func sections(_ ordered: [SessionSummary]) -> [Section] {
    let highlighted = ordered.filter(\.isHighlighted)
    let rest = ordered.filter { !$0.isHighlighted }
    let first = highlighted.isEmpty ? [] : [Section(id: "highlighted", title: "Highlighted", sessions: highlighted)]
    return first
      + AttentionState.inbox.compactMap { state in
        let group = rest.filter { $0.state == state }
        return group.isEmpty ? nil : Section(id: state.rawValue, title: state.title, sessions: group)
      }
  }
}

/// The `triage` object of config.json.
public struct TriageSettings: Codable, Equatable, Sendable {
  /// Turns the summaries off. The nudge below stays.
  public var enabled = true
  /// The model of the summary call.
  public var model = "haiku"
  /// The Claude config folder that the summary call runs under, or nil for
  /// the session's own account.
  public var account: String?
  /// How long a summary call may run before sbd ends it.
  public var timeoutSeconds = 60.0
  /// The most summary calls for one session in any hour.
  public var perHour = 6
  /// Goes to every work session and group chat as `--append-system-prompt`. A Manager conversation and the
  /// operator get their own prompt instead. Empty turns it off.
  public var systemPrompt =
    "\(TriageSettings.claudeDecisions) Don't write decisions for a list of work you finished. `sb summary help` shows the format. When you write a reply to a comment or review on your GitHub PR for the user to post, put it in `sb summary set` as a draft with `replyTo` set to the comment's `html_url` from `gh api`, copied as is. Leave `replyTo` out if you don't have that URL. Don't post the reply yourself, because the user's Post button in the Inbox is the approval. \(ChildQuestions.guidance) \(ChildChanges.guidance) \(SessionLink.guidance) \(BranchSwitch.guidance) \(EventSubscriptions.guidance)"

  /// The rule that the default `systemPrompt` starts with. A Manager conversation gets it alone.
  public static let choiceGuidance =
    "When you need the user to choose between options, ask with the AskUserQuestion tool instead of asking in prose. Put the option you recommend first."

  /// The start of the default `systemPrompt`: `choiceGuidance` and the decisions rule that makes an exception to it.
  static let claudeDecisions =
    "\(choiceGuidance) The exception is a turn that ends with three or more separate decisions of your own for the user: list them in your reply, then write them with `sb summary set` and its decisions field, and don't call AskUserQuestion."

  /// `choiceGuidance` for an agent without AskUserQuestion.
  static let codexChoice =
    "When you need the user to choose between options, ask in your reply and put the option you recommend first."

  /// `claudeDecisions` for an agent without AskUserQuestion.
  static let codexDecisions =
    "\(codexChoice) When a turn ends with three or more separate decisions of your own for the user, list them in your reply, then write them with `sb summary set` and its decisions field."

  /// The text that a launch of the agent gets. Codex has no AskUserQuestion tool, so its text has `codexDecisions`
  /// in place of `claudeDecisions` and `codexChoice` in place of `choiceGuidance`. A custom `systemPrompt` that
  /// holds neither text goes to Codex unchanged.
  public func systemPrompt(for agent: Agent) -> String {
    guard agent == .codex else { return systemPrompt }
    // `claudeDecisions` starts with `choiceGuidance`, so it is replaced first.
    return systemPrompt.replacingOccurrences(of: Self.claudeDecisions, with: Self.codexDecisions)
      .replacingOccurrences(of: Self.choiceGuidance, with: Self.codexChoice)
  }

  public init() {}

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = TriageSettings()
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
    model = try c.decodeIfPresent(String.self, forKey: .model) ?? d.model
    account = try c.decodeIfPresent(String.self, forKey: .account)
    timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? d.timeoutSeconds
    perHour = try c.decodeIfPresent(Int.self, forKey: .perHour) ?? d.perHour
    systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt) ?? d.systemPrompt
  }
}

extension Card {
  /// The ref of the Inbox item that this card gives.
  public var ref: String { "card:\(id)" }
}
