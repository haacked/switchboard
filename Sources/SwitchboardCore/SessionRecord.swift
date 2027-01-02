import Foundation

/// What sbd keeps of a work session after it removes the session. A field added later needs an optional type,
/// because sbd decodes the records that an older sbd stored.
public struct SessionRecord: Codable, Equatable, Sendable {
  /// The removed session's id.
  public var id: String
  public var name: String
  /// The id and the name of the session's project, or nil for a session in no project. The project may be gone.
  public var project: String?
  public var projectName: String?
  /// When sbd removed the session, in milliseconds since the epoch.
  public var removed: Int64
  /// The session's first prompt. For a follow-up that never started, it is the prompt that the follow-up waited with.
  public var prompt: String?
  /// The last replies, oldest first, at most `replyLimit` of them.
  public var replies: [Reply] = []
  /// The newest card or summary of a turn.
  public var card: Card?
  public var notes: [Note] = []
  public var links: [ExternalLink] = []
  /// The folder that sbd made the worktree from, as `Session.repo` holds it. `pr` carries its own owner and name.
  public var repo: String?
  public var branch: String?
  public var pr: PR?
  /// The issue that `sb issue` set.
  public var issue: IssueRef?
  public var parent: String?
  /// When the session was created, in milliseconds since the epoch.
  public var created: Int64?
  /// The session's `claudeConfigDir`.
  public var account: String?
  public var claudeSessionId: String?
  public var transcriptPath: String?
  /// The remote host that the session ran on, or nil for this Mac.
  public var host: String?
  /// True for a follow-up that was removed before it started.
  public var neverStarted = false
  /// True for a record that sbd rebuilt after the removal, not in it.
  public var backfilled = false

  public static let replyLimit = 3

  public struct Reply: Codable, Equatable, Sendable {
    public var t: Int64
    public var text: String

    public init(t: Int64, text: String) {
      self.t = t
      self.text = text
    }
  }

  public struct Card: Codable, Equatable, Sendable {
    public var title: String
    public var summary: String

    public init(title: String, summary: String) {
      self.title = title
      self.summary = summary
    }
  }

  /// The session's PR as sbd last read it before the removal.
  public struct PR: Codable, Equatable, Sendable {
    /// owner/name.
    public var repo: String
    public var number: Int
    public var title: String
    public var url: String
    public var state: PRState

    public init(repo: String, number: Int, title: String, url: String, state: PRState) {
      self.repo = repo
      self.number = number
      self.title = title
      self.url = url
      self.state = state
    }

    public init(_ pr: PRSummary) {
      self.init(repo: pr.repo, number: pr.number, title: pr.title, url: pr.url, state: pr.state)
    }
  }

  public init(id: String, name: String, project: String? = nil, projectName: String? = nil, removed: Int64) {
    self.id = id
    self.name = name
    self.project = project
    self.projectName = projectName
    self.removed = removed
  }
}

extension SessionRecord {
  /// The kinds of the events that `init(_:facts:branch:group:events:removed:)` reads.
  public static let eventKinds = [
    "started", "Stop", "reconciled", "imported", "UserPromptSubmit", "link_down", "triage", Triage.sessionEvent,
  ]

  /// The record of a session that is about to go. `events` holds the session's events of `eventKinds`, oldest first.
  /// An event without the text that the record needs is skipped, so no stored event stops a removal.
  public init(
    _ session: Session, facts: SessionFacts, branch: String?, group: SessionGroup?, events: [Event], removed: Int64
  ) {
    self.init(id: session.id, name: session.name, project: group?.id, projectName: group?.name, removed: removed)
    let prompts = events.lazy.filter { $0.kind == "started" }.compactMap { Self.text("prompt", of: $0) }
    prompt = prompts.first ?? session.followup?.prompt.nonBlank
    replies = Self.replies(events).suffix(Self.replyLimit)
    card =
      events.reversed().lazy.filter { $0.kind == "triage" || $0.kind == Triage.sessionEvent }
      .compactMap { event in
        Self.text("title", of: event).map { Card(title: $0, summary: event.data["summary"]?.string ?? "") }
      }
      .first
    notes = session.notes ?? []
    links = session.links(found: facts.links)
    repo = session.repo
    self.branch = branch
    pr = facts.pr.map { PR(PRSummary($0)) }
    issue = session.issue
    parent = session.parent
    created = session.created
    account = session.claudeConfigDir
    claudeSessionId = session.claudeSessionId
    transcriptPath = facts.transcriptPath
    host = session.host
    neverStarted = session.waitsToStart
  }

  /// The main session's replies in `events`, oldest first. The text of a `reconciled` event can come from the middle of
  /// a turn, so the turn's Stop replaces it. The text stays when it can be the last reply of an earlier turn.
  private static func replies(_ events: [Event]) -> [Reply] {
    var found: [Reply] = []
    var lastIsStop = false
    var lastIsMidTurn = false
    // The turns since the last reply of a Stop. Text that sbd reads after two of them can come from either one.
    var turns = 0
    // Whether the last reply is one that `repeatedReplyKey` marks. sbd had its prompt already, so a later prompt starts
    // another turn. The prompt of other text from the transcript can arrive after the text.
    var lastIsMarked = false
    var promptSinceMarked = false
    for event in events where !event.fromSubagent {
      let isStop = event.kind == "Stop"
      guard let reply = reply(in: event) else {
        switch event.kind {
        case "UserPromptSubmit":
          turns += 1
          promptSinceMarked = lastIsMarked
        // The turn that this Stop ended can have written text before it.
        case "Stop": turns = 2
        case "link_down": break
        default: continue
        }
        lastIsMidTurn = false
        continue
      }
      // The transcript can repeat the reply of the Stop beside it, without the whitespace around it. Two Stops with
      // the same text are two replies. So is text that sbd found to be a new reply.
      let repeats = !(isStop && lastIsStop) && found.last.map { trimmed($0.text) == trimmed(reply.text) } ?? false
      let isMarked = !isStop && event.data[SessionFacts.repeatedReplyKey]?.bool == true
      if repeats && !isStop && !isMarked { continue }
      if isStop && ((repeats && !promptSinceMarked) || lastIsMidTurn) { found.removeLast() }
      found.append(reply)
      lastIsMarked = isMarked
      promptSinceMarked = false
      lastIsStop = isStop
      lastIsMidTurn = event.kind == "reconciled" && turns < 2
      if isStop { turns = 0 }
    }
    return found
  }

  /// The reply that `event` carries, or nil. A Stop carries a reply. So does a `reconciled` or
  /// `imported` event, for a reply that sbd read from the transcript.
  private static func reply(in event: Event) -> Reply? {
    switch event.kind {
    case "Stop":
      return text("last_assistant_message", of: event).map { Reply(t: event.t, text: $0) }
    case "reconciled", "imported":
      // An `ack` can move `lastActivity` past the reply. `transcriptActivity` is the transcript's own time, or 0
      // without one, and only `reconciled` carries it.
      let times = ["transcriptActivity", "lastActivity"].compactMap { event.data[$0]?.int }
      let t = times.first { $0 > 0 }.map(Int64.init) ?? event.t
      return text("lastReply", of: event).map { Reply(t: t, text: $0) }
    default:
      return nil
    }
  }

  private static func trimmed(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func text(_ key: String, of event: Event) -> String? {
    event.data[key]?.string?.nonBlank
  }
}
