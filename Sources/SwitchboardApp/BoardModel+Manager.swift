import Foundation
import SwitchboardCore

extension BoardModel {
  /// What a Manager conversation's status strip shows. The counts read the org-filtered lists that the Dock
  /// badge and the Board read.
  struct ManagerStatus: Equatable {
    var needsYou: Int
    var readyToMerge: Int
    var working: Int
    /// The sessions that the conversation started and that entered their state after the user's last message
    /// to it, newest first. It is nil while the log has not loaded. It is also nil when the log holds no user
    /// message that has a time and is not a notice or a built-in command's output.
    var changed: [SessionSummary]?
  }

  func managerStatus(for conversation: SessionSummary) -> ManagerStatus {
    let work = workBoard
    let cutoff = chatLogs[conversation.id]?.last { $0.isUserWritten && $0.t != nil }?.t
    return ManagerStatus(
      needsYou: needsUser.count,
      readyToMerge: work.count(where: { $0.state == .readyToMerge }),
      working: work.count(where: { $0.state == .working }),
      // A child that the org filter hides still counts, because choosing it widens the filter.
      changed: cutoff.map { cutoff in
        listedBoard.filter { $0.parent == conversation.id && $0.since > cutoff }
          .sorted { ($0.since, $0.id) > ($1.since, $1.id) }
      })
  }

  /// The texts whose Mermaid diagrams the session's Diagram button lists, newest first: the last reply, then each of
  /// Claude's messages in the chat log of a Manager conversation or a project chat once it has loaded. A diagram stays
  /// in the list after a later reply that has none. Every other kind of session lists only its last reply.
  ///
  /// The app reads the reply and the log at different times, so the log can hold a message that is newer than the
  /// reply. A reply that the log holds therefore keeps its place in the log. The Stop hook's reply keeps the
  /// whitespace around it and the log's text has none, so the comparison trims both. Leading whitespace can change
  /// how Markdown reads a fence, so the reply's own text stands in the log's place.
  func diagramTexts(for session: SessionSummary) -> [String] {
    let reply = reply(for: session) ?? ""
    guard session.kind.isUserConversation, let log = chatLogs[session.id] else { return [reply] }
    func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    let key = trimmed(reply)
    let logged = log.reversed().filter { $0.role == .assistant }.map { trimmed($0.text) == key ? reply : $0.text }
    return logged.contains(reply) ? logged : [reply] + logged
  }

  /// Reads the log of a Manager conversation or a project chat, which `managerStatus(for:)` and `diagramTexts(for:)`
  /// use.
  func loadConversationLog(_ session: SessionSummary) {
    if session.kind.isUserConversation { loadChatLog(session.id) }
  }

  /// When the session view reads the conversation's log again. The key leaves out lastActivity, which every tool call
  /// changes. The log reloads only when the reply or the state changes, and when a `/clear` or a `/resume` gives the
  /// session another conversation, whose transcript is another file.
  static func conversationLogKey(_ session: SessionSummary) -> String {
    "\(session.claudeSessionId)/\(session.lastReply?.count ?? 0)/\(session.state)/\(session.since)"
  }

  /// Ends the conversation. With `new`, it opens a new one in its place and selects it. Without it, the
  /// conversation leaves the selection. `drop` names the conversation's own waits, pause condition, and schedules.
  /// `resolve` names its open to-dos. The user saw both lists in the confirmation. sbd refuses the end when the
  /// conversation holds an id that they do not name. The refusal shows in the error banner.
  func endConversation(_ s: SessionSummary, new: Bool, drop: [String], resolve: [String] = []) {
    var args: [String: JSON] = ["session": .string(s.id), "drop": .array(drop.map(JSON.string))]
    if new { args["new"] = true }
    performOnce(
      s.id, in: \.deleting, "manager-end", Self.resolving(args, resolve),
      then: { value in
        if let id = value["started"]?["id"]?.string {
          self.selectUnlisted(id)
        } else {
          self.deselect([s.id])
        }
      })
  }

  /// Hides the conversation's end hint until the hint's key changes, as when another spawned session reaches Done.
  func dismissEndHint(_ id: String) {
    perform("manager-hint", ["session": .string(id), "dismiss": true])
  }
}
