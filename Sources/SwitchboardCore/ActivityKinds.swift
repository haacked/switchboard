import Foundation

/// What a field of an app activity event may hold.
public enum ActivityField: Sendable {
  case number
  case bool
  case oneOf(Set<String>)

  func accepts(_ value: JSON) -> Bool {
    switch (self, value) {
    // The report reads each number as a whole number in Int's range.
    case (.number, .number(let n)): return Int(exactly: n) != nil
    case (.bool, .bool): return true
    case (.oneOf(let values), .string(let s)): return values.contains(s)
    default: return false
    }
  }
}

/// The events that the app may add to the activity log. sbd stores an event only when its kind is listed here
/// and every field it has passes that field's rule, so the log can't hold message text, search queries, paths,
/// or error messages.
public enum ActivityKinds {
  /// The places that show one session.
  public static let sessionPlaces: Set<String> = ["session", "manager", "chat", "operator", "operator-chat"]
  public static let places = sessionPlaces.union([
    "inbox", "sessions", "board", "chats", "issues", "loops", "self-driving", "source",
  ])
  /// How the user reached a place. `list` is a selection in Sessions, Chats, the Inbox, or the Board by mouse or
  /// arrow key.
  /// `launch` is a launch hook such as SB_SELECT. `auto` is a place that the app showed on its own, as when the
  /// selected session goes away or the log turns on.
  public static let navVias: Set<String> = [
    "list", "command", "back", "forward", "recent", "search", "notification", "launch", "auto",
  ]
  /// Where the user wrote a message that sbd sent: the app's message field, an Inbox reply, an Inbox option's
  /// canned text, or the phone page. Any other send counts as `cli`.
  public static let sendVias: Set<String> = ["field", "inbox", "option", "web"]
  /// The input event that ran a command.
  public static let inputs: Set<String> = ["key", "click", "mouse-button", "swipe", "launch", "other"]
  public static let commands = Set(ActivityCommand.allCases.map(\.rawValue))
  public static let appEvents: Set<String> = ["launch", "activate", "deactivate", "quit"]
  /// The longest that the app waits for claude to go live before it records a terminal wait as timed out.
  public static let terminalWaitLimitMs: Int64 = 30_000

  public static let fields: [String: [String: ActivityField]] = [
    "app": ["event": .oneOf(appEvents)],
    "nav": [
      "from": .oneOf(places), "to": .oneOf(places), "via": .oneOf(navVias),
      "state": .oneOf(Set(AttentionState.allCases.map(\.rawValue))),
    ],
    "terminal.ready": ["ms": .number, "wasLive": .bool, "left": .bool, "timedOut": .bool],
    "command": ["name": .oneOf(commands), "via": .oneOf(inputs)],
    // The Inbox showed the session's item for a second while the app was in front. `terminal` says whether the
    // Inbox's right pane showed claude's terminal.
    "inbox.shown": ["terminal": .bool],
    "window": ["width": .number, "height": .number, "fullScreen": .bool],
    "error": ["where": .oneOf(requests.union(["other"])), "code": .oneOf(errorCodes)],
  ]

  /// Whether sbd may store the event that the app sent at `now`. The event's time must fall within the log's
  /// retention of `now`, so the report's time arithmetic cannot overflow.
  public static func accepts(_ event: ActivityEvent, now: Int64 = nowMs()) -> Bool {
    guard event.t >= now - ActivityLog.retentionMs, event.t <= now + ActivityLog.retentionMs else { return false }
    guard let rules = fields[event.kind], case .object(let data) = event.data else { return false }
    if let session = event.session, !SessionID.isValid(session) { return false }
    return data.allSatisfy { key, value in rules[key]?.accepts(value) == true }
  }

  /// The requests that the app sends sbd, which an `error` event names.
  public static let requests: Set<String> = [
    "account-move", "account-use", "ack", "answer", "brief", "chat", "choose", "cleanup", "done", "followup-start",
    "group-account", "group-add", "group-describe", "group-describe-approve", "group-link-approve", "group-move",
    "group-rm", "manager", "merge", "new", "note", "open", "plan-followup", "repo-add", "repos", "resolve-note",
    "resume", "rm", "rm-done", "send",
    "shell", "stop", "terminals",
  ]
  public static let errorCodes: Set<String> = ["refused", "connection", "decoding", "other"]

  /// What kind of failure an error is, without its message.
  public static func errorCode(_ error: Error) -> String {
    if error is DecodingError { return "decoding" }
    if error is SbdUnreachable || error is SbdUnanswered { return "connection" }
    if error is APIError { return "refused" }
    return (error as NSError).domain == NSPOSIXErrorDomain ? "connection" : "other"
  }
}

/// The app's commands that the activity log names.
public enum ActivityCommand: String, CaseIterable, Sendable {
  case newSession, newSessionInGroup, newConversation, importSessions, newGroup, newLoop
  case showInbox, showSessions, showBoard, showChats, showIssues, showLoops, showSelfDriving, showSource, filterSessions
  case back, forward, recentPlaces, nextNeedingYou, nextSession, previousSession, nextInboxItem, previousInboxItem,
    openOperator, openManager, searchSessions, askSwitchboard, focusList, focusTerminal
  case stop, resume, toggleShell, toggleDone, acknowledge, explainReply

  /// How a navigation that the command starts is named. A command that doesn't navigate never reads it.
  public var navVia: String {
    switch self {
    case .back, .forward: rawValue
    default: "command"
    }
  }
}
