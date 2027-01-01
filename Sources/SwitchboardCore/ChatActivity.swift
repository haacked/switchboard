import Foundation

/// The replies of a group chat or a Manager conversation, and how many of
/// them the user has not read. Only those sessions' summaries carry it.
public struct ChatActivity: Codable, Equatable, Sendable {
  /// The event that marks replies read. Its `replies` is the count read.
  public static let readEvent = "chat-read"

  public var replies: Int
  public var unread: Int
  /// The time of the last reply or of the last prompt that the user sent.
  public var lastMessageAt: Int64?
  /// True for a conversation in its list's archive: the Chats list's for a Manager conversation, the group column's for a
  /// group chat.
  public var archived: Bool?

  public init(replies: Int, unread: Int, lastMessageAt: Int64? = nil, archived: Bool? = nil) {
    self.replies = replies
    self.unread = unread
    self.lastMessageAt = lastMessageAt
    self.archived = archived
  }

  /// "no unread replies", "1 unread reply", or "3 unread replies".
  public static func unreadText(_ n: Int) -> String {
    n == 0 ? "no unread replies" : n == 1 ? "1 unread reply" : "\(n) unread replies"
  }

  public init(_ facts: SessionFacts) {
    self.init(
      replies: facts.replies, unread: max(0, facts.replies - (facts.repliesRead ?? 0)),
      lastMessageAt: facts.lastMessageAt)
  }
}

/// What a button or a row shows for a chat or a Manager conversation. Every
/// surface that shows a chat's state reads it from here, so they agree.
public enum ChatMark: Equatable, Sendable {
  /// The group has no chat yet.
  case none
  /// The chat waits on the user: an open prompt, a permission, question,
  /// trust, or send card, or a claude that can't go on until the user fixes
  /// something. The text is the reason.
  case needsMe(String)
  /// Replies that the user has not read, and whether a turn is running.
  case unread(Int, working: Bool)
  /// The chat's claude is in a turn.
  case working
  /// Nothing to show beyond the time of the last message.
  case idle(lastMessageAt: Int64?)

  public init(_ s: SessionSummary?) {
    self.init(chats: s.map { [$0] } ?? [])
  }

  /// The mark of a group's Chat button, which sums up the group's conversations. The first conversation that waits on
  /// the user wins. Else the unread counts add up, and the mark says working when any conversation is in a turn.
  public init(chats: [SessionSummary]) {
    guard !chats.isEmpty else {
      self = .none
      return
    }
    if let reason = chats.lazy.compactMap(ChatMark.needsMeReason(for:)).first {
      self = .needsMe(reason)
      return
    }
    let unread = chats.reduce(0) { $0 + ($1.activity?.unread ?? 0) }
    let working = chats.contains { $0.state == .working }
    if unread > 0 {
      self = .unread(unread, working: working)
    } else if working {
      self = .working
    } else {
      self = .idle(lastMessageAt: ChatMark.lastMessageAt(chats))
    }
  }

  /// The time of the newest message among the conversations.
  public static func lastMessageAt(_ chats: [SessionSummary]) -> Int64? {
    chats.compactMap { $0.activity?.lastMessageAt }.max()
  }

  /// Whether the conversation waits on the user. Every surface that marks a conversation reads this.
  public static func needsMe(_ s: SessionSummary) -> Bool { needsMeReason(for: s) != nil }

  /// Why the conversation waits on the user, or nil when it doesn't.
  static func needsMeReason(for s: SessionSummary) -> String? {
    // A blocked claude's verdict leads only a card that doesn't block, so its reason names what to fix.
    if Triage.showsBlockedClaude(s) { return s.reason }
    guard needsMe(cards: s.cards, openPrompt: s.openPrompt) else { return nil }
    return s.cards.first { needsMe($0.kind) }?.reason ?? s.reason
  }

  /// Whether the chat waits on a prompt. It counts send cards, which
  /// `Triage.hasBlockingPrompt` leaves out to keep them out of the Inbox.
  public static func needsMe(cards: [Card], openPrompt: Bool) -> Bool {
    openPrompt || cards.contains { needsMe($0.kind) }
  }

  static func needsMe(_ kind: Card.Kind) -> Bool {
    switch kind {
    case .permission, .question, .trust, .send, .mcp, .script, .localStart, .account, .projectServers: true
    }
  }

  /// Why the chat waits on the user, or nil when it doesn't.
  public var needsMeReason: String? {
    if case .needsMe(let reason) = self { reason } else { nil }
  }
}

/// A list of conversations, the Chats list's Manager conversations or a group chat's: pinned first, then the others,
/// then the archive. Each group is newest activity first.
public enum Conversations {
  /// How long a conversation that needs nothing stays out of the archive.
  public static let archiveAfterMs: Int64 = 3 * 24 * 60 * 60 * 1000

  /// Whether the conversation belongs in the archive: it is not pinned, it
  /// needs nothing, it has no unread reply, no turn runs, and it has had no
  /// activity for `archiveAfterMs`. A summary from an sbd without read state is never archived.
  public static func isArchived(_ s: SessionSummary, now: Int64) -> Bool {
    guard s.pinned != true, s.activity != nil, case .idle = ChatMark(s) else { return false }
    let last = s.lastActivity > 0 ? s.lastActivity : s.created ?? now
    return now - last >= archiveAfterMs
  }

  /// The conversations in the Chats list's order. `archived` comes from sbd's summary.
  public static func sidebar(_ conversations: [SessionSummary]) -> (
    pinned: [SessionSummary], active: [SessionSummary], archived: [SessionSummary]
  ) {
    let sorted = conversations.sorted(by: Manager.newestFirst)
    return (
      sorted.filter { $0.pinned == true },
      sorted.filter { $0.pinned != true && $0.activity?.archived != true },
      sorted.filter { $0.pinned != true && $0.activity?.archived == true }
    )
  }
}
