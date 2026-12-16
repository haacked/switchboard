import Foundation

/// An Inbox verdict that the user acted on, as the state, the reason, and the
/// PR's head commit that the user saw.
public protocol SeenVerdict {
  var state: AttentionState { get }
  var reason: String { get }
  /// The PR's head commit when the user acted, or nil without a PR.
  var head: String? { get }
  func covers(_ verdict: Verdict, _ facts: SessionFacts) -> Bool
}

extension SeenVerdict {
  /// Whether the user saw this verdict for a session with these facts: the
  /// state, the reason, and the PR's head commit are the ones that the user saw.
  public func coversReason(_ verdict: Verdict, _ facts: SessionFacts) -> Bool {
    state == verdict.state && reason == verdict.reason && head == facts.pr?.headSha
  }

  public func covers(_ verdict: Verdict, _ facts: SessionFacts) -> Bool { coversReason(verdict, facts) }
}

/// The Inbox item that the user marked as seen, as an `ack` event recorded it.
public struct Acknowledgment: Codable, Equatable, Sendable, SeenVerdict {
  public var state: AttentionState
  public var reason: String
  public var head: String?
  /// The verdict's `holdKinds`. An `ack` that an older sbd recorded has none.
  public var kinds: [Hold.Kind]?
  /// When the `ack` event was recorded. The event's time sets it, so the
  /// event's data leaves it out.
  public var at: Int64?

  public init(state: AttentionState, reason: String, head: String?, kinds: [Hold.Kind]? = nil, at: Int64? = nil) {
    self.state = state
    self.reason = reason
    self.head = head
    self.kinds = kinds
    self.at = at
  }

  /// The acknowledgment of the verdict for a session with these facts.
  public init(_ verdict: Verdict, _ facts: SessionFacts) {
    self.init(
      state: verdict.state, reason: verdict.reason, head: facts.pr?.headSha, kinds: Self.shownKinds(verdict, facts))
  }

  /// The kinds of the holds that the verdict's item shows. A rule that leads the verdict can show beside the reply's
  /// ask, and the item then shows the ask too.
  static func shownKinds(_ verdict: Verdict, _ facts: SessionFacts) -> [Hold.Kind]? {
    guard let kinds = verdict.holdKinds, verdict.source != .reply, Triage.replyAsks(facts, verdict) else {
      return verdict.holdKinds
    }
    return kinds + [Attention.classify(facts.lastReply ?? "").holdKind]
  }

  /// Whether the user saw this verdict. When both sides have hold kinds, the state and the head must match, and the
  /// user must have seen every kind that the verdict shows. A changed count or name in a reason then keeps the
  /// acknowledgment. A hold of a new kind ends it. Without kinds, the reason must match too.
  public func covers(_ verdict: Verdict, _ facts: SessionFacts) -> Bool {
    guard let kinds, let now = Self.shownKinds(verdict, facts) else { return coversReason(verdict, facts) }
    return state == verdict.state && head == facts.pr?.headSha && now.allSatisfy(kinds.contains)
  }
}

/// The cards, the permission prompt, and the question that wait on the user.
struct OpenPrompts {
  var cards: Set<Int64>
  var permission: ToolCall?
  var question: ToolCall?

  /// Whether a card, a prompt, or a question is open here that was not open in `before`.
  func opened(since before: OpenPrompts) -> Bool {
    !cards.isSubset(of: before.cards) || (permission != nil && permission != before.permission)
      || (question != nil && question != before.question)
  }
}

extension SessionFacts {
  /// Whether a card, a permission prompt, or a question waits on the user.
  public var promptOpen: Bool { !cards.isEmpty || openPermission != nil || openQuestion != nil }

  var openPrompts: OpenPrompts {
    OpenPrompts(cards: Set(cards.map(\.id)), permission: openPermission, question: openQuestion)
  }

  /// `startTurn` clears the acknowledgment, so it covers one turn. A prompt
  /// that opens after `before` clears it too, because a new prompt is a new
  /// item even when its reason repeats the acknowledged one. sbd records
  /// `ack` after the prompt that it covers, so this never clears the
  /// acknowledgment of the prompt that the user saw.
  /// `before` is nil when no acknowledgment was set before the event.
  mutating func applyAcknowledgment(_ event: Event, promptsBefore before: OpenPrompts?) {
    switch event.kind {
    case "ack":
      acknowledgment = try? JSONCoding.convert(event.data, to: Acknowledgment.self)
      acknowledgment?.at = event.t
      ackBeforeLast = lastAcknowledged
      lastAcknowledged = event.t
    case "unack":
      // sbd also records `unack` to undo a request hold. That `unack` undoes no ack, so it keeps the time.
      // `applyReports` runs after this, so `acknowledgedReports` still holds what the last ack closed.
      if acknowledgment != nil || !acknowledgedReports.isEmpty {
        lastAcknowledged = ackBeforeLast
        ackBeforeLast = nil
      }
      acknowledgment = nil
    // A new pause or reminder raises a new reminder, whose reason can repeat the acknowledged one.
    case "paused", "pause-reminder": acknowledgment = nil
    default: if let before, openPrompts.opened(since: before) { acknowledgment = nil }
    }
  }
}

extension Attention {
  /// The Acknowledge layer of `shown`. An Inbox verdict that the user
  /// acknowledged moves to Waiting while its state, its reason, and the PR's
  /// head commit are the ones that the user saw, for `acknowledgedMs` after
  /// the acknowledgment. After that the verdict stays in the Inbox, and its
  /// reason says when the user acknowledged it. A failed login's verdict
  /// never moves, because the turn can't go on until the login works.
  static func acknowledged(_ verdict: Verdict, _ facts: SessionFacts, now: Int64, acknowledgedMs: Int64) -> Verdict {
    guard AttentionState.inbox.contains(verdict.state), !verdict.loginFailed, let ack = facts.acknowledgment,
      ack.covers(verdict, facts)
    else { return verdict }
    var out = verdict
    let at = ack.at ?? now
    if now >= at + acknowledgedMs {
      out.reason = "\(verdict.reason) (acknowledged \(Wait.formatTime(at)), time to recheck)"
      return out
    }
    out.state = .waiting
    out.acknowledged = true
    return out
  }
}
