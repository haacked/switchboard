import Foundation
import SwitchboardCore

/// The Operator chat: the one conversation that the user always has, for asking Switchboard to start and manage
/// sessions. `plans/operator-chat.md` in the notes repo describes it.
extension Service {
  /// config.json's `operatorChat`, as `currentConfig` reads it, so that a change reaches the chat's next start.
  var operatorChatSettings: OperatorChatSettings { currentConfig?.operatorChat ?? config.operatorChat }

  /// Gives the operator its new name once. An operator that an older sbd named Operator becomes Follow-through, so
  /// that the Operator chat can take the name. Its id addresses its waits, schedules, reports, and events, so they
  /// stay. It runs at start, before any request can create the chat.
  func migrateOperatorName() {
    for e in entries.values where e.session.kind == .operator && e.session.name == Manager.operatorChatName {
      let id = e.session.id
      if let other = entries.values.first(where: { $0.session.id != id && $0.session.name == Manager.operatorName }) {
        logLine(
          "renaming the operator \(id) to \(Manager.operatorName), which \(other.session.id) also has. "
            + "Rename \(other.session.id) so that `sb get \(Manager.operatorName)` finds the operator")
      }
      do {
        try update(id) { $0.name = Manager.operatorName }
        record(id, "renamed", ["name": .string(Manager.operatorName), "from": .string(Manager.operatorChatName)])
      } catch {
        logLine("can't rename the operator \(id) to \(Manager.operatorName): \(error)")
      }
    }
  }

  /// The session that a message in `args` goes to. A reserved name always means its kind's session, which the send
  /// creates when none exists, as `sb schedule` does. The Manager guide and the Operator chat hand standing work to
  /// the operator by name. A host's request names an id by now, so it never creates a session here. Only the user
  /// writes to the Operator chat, so a Claude's message to it is refused before sbd creates or wakes the chat. It runs
  /// on the state queue.
  func messageTarget(_ args: JSON, by author: MessageAuthor) throws -> String {
    if let ref = args["session"]?.string, let kind = Manager.reservedKind(named: ref) {
      if kind == .operatorChat, author == .claude { throw APIError(Self.operatorChatSendRefusal) }
      return try ensureKept(kind)
    }
    let id = try lookup(args)
    if author == .claude { try refuseOnOperatorChat(id, Self.operatorChatSendRefusal) }
    return id
  }

  /// Refuses a request on the Operator chat with `refusal`, which names what to do instead. It runs on the state
  /// queue.
  func refuseOnOperatorChat(_ id: String, _ refusal: @autoclosure () -> String) throws {
    guard entries[id]?.session.kind == .operatorChat else { return }
    throw APIError(refusal())
  }

  static let operatorChatStays = "because it stays for your next request"

  static var operatorChatPauseRefusal: String {
    "the Operator chat can't be paused, because it holds no standing work. To hold the follow-through, pause "
      + "\(Manager.operatorName) with: sb pause \(Manager.operatorName)"
  }

  static var operatorChatDoneRefusal: String {
    "the Operator chat can't be marked done, \(operatorChatStays). Mark the sessions that it started done instead"
  }

  static var operatorChatRemovalRefusal: String {
    "the Operator chat can't be removed or ended, \(operatorChatStays). To stop its claude, run: "
      + "sb stop \(Manager.operatorChatName)"
  }

  static var operatorChatScheduleRefusal: String {
    "the Operator chat holds no schedules, because it holds no standing work. Add the schedule on "
      + "\(Manager.operatorName) instead, such as: sb schedule \(Manager.operatorName) --every 30m \"<prompt>\""
  }

  static var operatorChatWaitRefusal: String {
    "this wait would stay on the Operator chat, which holds no standing work. sbd hands a wait to "
      + "\(Manager.operatorName) when it resumes without --here or runs a --then action, such as --then report "
      + "--needs-you, and when it reads nothing of the chat. Name a PR with its repository, such as owner/repo#42, "
      + "not #42. Or set the wait on \(Manager.operatorName) itself: sb wait \(Manager.operatorName) <options>"
  }

  static var operatorChatSendRefusal: String {
    "only the user writes to the Operator chat, from the Switchboard app. To hand standing work to the background "
      + "session, send it to \(Manager.operatorName): sb send \(Manager.operatorName) \"<text>\""
  }
}
