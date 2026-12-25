import Foundation

/// Checks whether the parts of a session's summary agree: its state, its Inbox item, its last reply, and its Board
/// placement. `sb audit` runs it over every session.
public enum InboxAudit {
  public enum Check: String, Codable, CaseIterable, Sendable {
    /// The last reply ends in a question, no turn runs, and the session has no item and the user did not set it aside.
    /// A later prompt whose turn ended without a Stop leaves the question open.
    case unansweredQuestion = "unanswered-question"
    /// A rule item's summary is its title again, while the session has a last reply to summarize.
    case summaryRepeatsTitle = "summary-repeats-title"
    /// A rule item leads while the last reply asks something and the user sent no prompt after it, so the answer to
    /// the ask has no button of its own.
    case mixedButtons = "mixed-buttons"
    /// The Board says that the user holds a Waiting card whose line names a dependency or a background job.
    case boardLine = "board-line"
    /// A rule item offers to send the session a message while its background job or subagent runs.
    case sendWhileBusy = "send-while-busy"
    /// The session has an item outside an Inbox state, or an Inbox state without an item.
    case itemState = "item-state"
    /// A paused session's Board column comes from its PR, and the session hasn't woken.
    case pausedColumn = "paused-column"
    /// The item's writer saw another PR line than the PR's line now, and the item doesn't say that the PR changed.
    case prChanged = "pr-changed"
    /// sbd last read the PR from GitHub more than three poll intervals ago.
    case lateRead = "late-pr-read"
    /// The transcript's last reply differs from the reply that sbd recorded, as when sbd missed a Stop hook.
    /// Only `sb audit --fresh` reads the transcript.
    case transcriptReply = "transcript-reply"
  }

  public struct Finding: Codable, Equatable, Sendable {
    public var check: Check
    public var text: String

    public init(_ check: Check, _ text: String) {
      self.check = check
      self.text = text
    }
  }

  public static func check(_ s: SessionSummary) -> [Finding] {
    let setAside =
      s.acknowledged == true || s.requested == true || s.pause != nil || s.queued == true
    return questionFindings(s, setAside: setAside) + itemFindings(s) + boardFindings(s, setAside: setAside)
      + prFindings(s)
  }

  /// The finding when `transcriptReply`, the last reply in the session's transcript, differs from the reply that
  /// sbd recorded. A running turn writes text that no Stop recorded yet, so a Working session has none.
  public static func transcriptFinding(_ s: SessionSummary, transcriptReply: String) -> Finding? {
    guard comparesTranscript(s), collapsed(transcriptReply) != collapsed(s.lastReply ?? "") else { return nil }
    return Finding(
      .transcriptReply,
      "the transcript's last reply differs from the reply that sbd recorded (\(s.state.title): \(s.reason))")
  }

  /// Whether `transcriptFinding` compares the session's transcript. `sb audit --fresh` reads no other transcript.
  public static func comparesTranscript(_ s: SessionSummary) -> Bool { s.state != .working && s.state != .notStarted }

  private static func prFindings(_ s: SessionSummary) -> [Finding] {
    guard let pr = s.pr else { return [] }
    var out: [Finding] = []
    if let item = s.triage, let changed = Triage.prChangedCallout(item, pr: pr), !item.callouts.contains(changed) {
      out.append(Finding(.prChanged, "\"\(item.title)\" doesn't say \"\(changed.title)\""))
    }
    if pr.lateRead != nil {
      out.append(Finding(.lateRead, "sbd hasn't read #\(pr.number) from GitHub for three poll intervals"))
    }
    return out
  }

  private static func questionFindings(_ s: SessionSummary, setAside: Bool) -> [Finding] {
    guard Triage.summarizes(s.kind), s.triage == nil, !setAside,
      [.waiting, .readyForReview].contains(s.state),
      case .question(let question) = Attention.classify(s.lastReply ?? "")
    else { return [] }
    return [
      Finding(.unansweredQuestion, "asks \"\(question)\" and has no Inbox item (\(s.state.title): \(s.reason))")
    ]
  }

  private static func itemFindings(_ s: SessionSummary) -> [Finding] {
    let inInboxState = AttentionState.inbox.contains(s.state)
    guard let item = s.triage else {
      guard Triage.summarizes(s.kind), inInboxState else { return [] }
      return [Finding(.itemState, "is in \(s.state.title) without an item: \(s.reason)")]
    }
    var out: [Finding] = []
    if !inInboxState {
      out.append(Finding(.itemState, "has the item \"\(item.title)\" while its state is \(s.state.title)"))
    }
    // Only a kind whose Inbox shows every item gets the reply in a rule item or the reply's own item.
    if item.source == .rule, s.kind.inboxItems == .all {
      // A prompt answered the reply, so the rule's item leaves it out.
      if !(s.lastReply ?? "").isEmpty, s.replyAnswered != true,
        normalized(item.summary).hasPrefix(normalized(item.title))
      {
        out.append(Finding(.summaryRepeatsTitle, "the summary of \"\(item.title)\" says nothing about its last reply"))
      }
      if s.replyAnswered != true, s.pause == nil, s.removal?.state != .failed,
        let ask = Triage.replyAsk(s.lastReply ?? "")
      {
        out.append(Finding(.mixedButtons, "\"\(item.title)\" leads while the session asks \"\(ask)\""))
      }
    }
    guard item.source == .rule, item.options.contains(where: { $0.action == .send }) else { return out }
    // The rule leads on purpose while the work runs once its busy hold ended.
    if (s.backgroundJobs ?? 0) > 0 || (s.subagents ?? 0) > 0, s.busyHoldEnded != true {
      out.append(
        Finding(.sendWhileBusy, "\"\(item.title)\" offers to message the session while its background work runs"))
    }
    return out
  }

  private static func boardFindings(_ s: SessionSummary, setAside: Bool) -> [Finding] {
    guard let board = s.board else { return [] }
    var out: [Finding] = []
    // `BoardColumn.waitingOn` gives a card without a wait the line of a dependency that holds its PR, else of a job.
    // A stuck dependency's line is the hold that `blockedPR` puts in the Inbox, so the user does hold it.
    let namesAnotherHold =
      s.dependencies?.first(where: \.holds).map { $0.problem == nil } ?? ((s.backgroundJobs ?? 0) > 0)
    if board.column == .waiting, board.holder == .you, !setAside, s.waits.isEmpty, namesAnotherHold,
      let line = board.line
    {
      out.append(Finding(.boardLine, "the Board says you hold it, and its line is \"\(line)\" (\(s.reason))"))
    }
    if s.pause != nil, s.pauseWake == nil, board.column != .waiting, board.column != .done {
      out.append(Finding(.pausedColumn, "is paused and shows in the \(board.column.title) column"))
    }
    return out
  }

  private static let titleEnd = CharacterSet(charactersIn: ".…").union(.whitespacesAndNewlines)

  /// The text with each run of white space as one space, and none at either end.
  private static func collapsed(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  /// The text in lower case, without the word joiners that `MarkdownText.withoutHiddenLinks` adds and without the mark
  /// that a cut title or a sentence ends with.
  private static func normalized(_ text: String) -> String {
    text.lowercased().replacingOccurrences(of: "\u{2060}", with: "").replacingOccurrences(of: "; ", with: ": ")
      .trimmingCharacters(in: titleEnd)
  }
}
