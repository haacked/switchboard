import Foundation
import SwitchboardCore

/// What a session's hover card says. It leaves out each fact the session
/// lacks. A tile's card also leaves out the facts that the tile already shows
/// plainly, such as the state. A session link's card adds the state and the id.
struct HoverCardContent: Equatable {
  var title: String
  /// Muted lines under the title: the repo and branch, the issues, the group, account, and last activity, then the
  /// artifacts that no delete removed, then the number of links.
  var details: [String]
  /// Muted sentences under `details`: the PR's code owners, a blocked cleanup, and a folder off its branch. Each can
  /// take several lines, because the card has no tooltip for a shortened text. A card that is taller than the room
  /// beside its row cuts them to what fits.
  var notes: [String]
  /// The PR's number and status.
  var pr: String?
  var problems: [SessionProblem]
  /// What the session is doing or waits on, in one line of plain text.
  var summary: String?
  /// Set only for a session link's card.
  var state: AttentionState?
  /// Set only for a session link's card.
  var id: String?
  /// The index in `details` of the line that names a Codex session's agent. A Claude session's card names no agent.
  var agentLine: Int?

  /// The account appears only when the session records an account other than
  /// `activeAccount`. A session without a recorded account runs under sbd's
  /// own account, which the app can't name.
  init(
    _ s: SessionSummary, activeAccount: String, names: SessionNames = .empty, holder: SessionSummary? = nil,
    now: Int64 = nowMs()
  ) {
    title = s.name
    let repo = s.pr?.repo ?? s.repoFolder.map { ($0 as NSString).lastPathComponent }
    let branch = s.branch == s.name ? nil : s.branch
    let issues = s.issues ?? []
    let meta = [
      s.groupName,
      s.runningAgent == .claude ? nil : s.runningAgent.displayName,
      s.account.flatMap {
        ClaudeAccount.normalize($0) == ClaudeAccount.normalize(activeAccount)
          ? nil : "\(Account.name(ofFolder: $0)) account"
      },
      s.waitsToStart || s.lastActivity <= 0 ? nil : "active \(ago(s.lastActivity, now: now)) ago",
    ]
    let head = [
      Self.joined([repo, branch]),
      issues.isEmpty
        ? nil
        : (issues.count == 1 ? "Issue " : "Issues ")
          + issues.map(s.issueLabel).joined(separator: ", "),
    ].compactMap { $0 }
    details =
      head + [Self.joined(meta), Self.artifacts(s.artifacts ?? []), Self.links(s.links ?? [])].compactMap { $0 }
    notes = [
      s.pr?.codeOwners?.text(separator: "; "), CleanupOffer.blockedNote(s), s.branchSwitchNote,
    ].compactMap { $0 }.map(names.replacingIDs(in:))
    agentLine = s.runningAgent == .claude ? nil : head.count
    pr = s.pr?.line
    problems = SessionInfo(session: s).problems(now: now, holder: holder)
    summary = Self.summary(s, names: names)
  }

  /// A session link's card, which adds the state and the id.
  static func link(
    _ s: SessionSummary, activeAccount: String, names: SessionNames = .empty, holder: SessionSummary? = nil,
    now: Int64 = nowMs()
  ) -> HoverCardContent {
    var content = HoverCardContent(s, activeAccount: activeAccount, names: names, holder: holder, now: now)
    content.state = s.state
    content.id = s.id
    return content
  }

  var problem: SessionProblem? { SessionInfo.worst(problems) }

  /// Every fact in one string, for VoiceOver, which reads no hover card.
  var accessibilityText: String {
    ([title] + details + notes + ([pr] + problems.map(\.title) + [summary]).compactMap { $0 }).joined(separator: ". ")
  }

  private static func artifacts(_ artifacts: [SessionArtifact]) -> String? {
    let live = artifacts.newestFirst.filter { $0.removed == nil }
    guard let newest = live.first.map({ oneLine($0.title, max: 60) }) else { return nil }
    return live.count == 1 ? "Artifact: \(newest)" : "\(live.count) artifacts, newest \(newest)"
  }

  private static func links(_ links: [ExternalLink]) -> String? {
    links.isEmpty ? nil : links.count == 1 ? "1 link" : "\(links.count) links"
  }

  private static func joined(_ parts: [String?]) -> String? {
    let text = parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    return text.isEmpty ? nil : text
  }

  /// The triage summary, else the reason, else the start of the last reply.
  /// The reply can run to many kilobytes, so only its start goes through `oneLine`.
  /// Names replace ids before `capitalized`, which would stop an id at the start from matching.
  private static func summary(_ s: SessionSummary, names: SessionNames) -> String? {
    let candidates = [
      s.triage?.summary,
      s.plainReason,
      s.lastReply.map { String($0.drop(while: \.isWhitespace).prefix(400)) },
    ]
    guard
      let text = candidates.lazy.compactMap({ $0.map { oneLine(names.replacingIDs(in: $0), max: 160) } }).first(where: {
        !$0.isEmpty
      })
    else { return nil }
    return Triage.capitalized(text)
  }
}
