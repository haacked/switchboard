import Foundation

/// A session that a task of the Operator chat started.
public struct TaskSession: Codable, Equatable, Sendable {
  public var id: String
  public var name: String

  public init(id: String, name: String) {
    self.id = id
    self.name = name
  }
}

/// The end of a task of the Operator chat, from its `task-done` event: the summary, and the sessions that the chat
/// started since its last clear.
public struct TaskDone: Codable, Equatable, Sendable {
  /// The kind of the event, with `summary` and `sessions`.
  public static let event = "task-done"

  public var t: Int64
  public var summary: String
  public var sessions: [TaskSession]

  public init(t: Int64, summary: String, sessions: [TaskSession]) {
    self.t = t
    self.summary = summary
    self.sessions = sessions
  }

  /// The task that a `task-done` event records, or nil for another kind of event.
  public init?(_ event: Event) {
    guard event.kind == Self.event else { return nil }
    let sessions = event.data["sessions"].flatMap { try? JSONCoding.convert($0, to: [TaskSession].self) }
    self.init(t: event.t, summary: event.data["summary"]?.string ?? "", sessions: sessions ?? [])
  }

  /// The data of the `task-done` event.
  public static func data(summary: String, sessions: [TaskSession]) -> JSON {
    ["summary": .string(summary), "sessions": (try? JSON(encoding: sessions)) ?? .array([])]
  }
}

/// A task as `sb operator tasks` lists it, with each session's state now.
public struct OperatorTask: Codable, Equatable, Sendable {
  public struct Started: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    /// The session's state now, or nil once sbd no longer holds it.
    public var state: AttentionState?

    public init(id: String, name: String, state: AttentionState?) {
      self.id = id
      self.name = name
      self.state = state
    }
  }

  public var t: Int64
  public var summary: String
  public var sessions: [Started]

  public init(t: Int64, summary: String, sessions: [Started]) {
    self.t = t
    self.summary = summary
    self.sessions = sessions
  }
}

/// The rules of the Operator chat's tasks: when one ends, when sbd clears the chat's context, what the offer says, and
/// what a new conversation hears first. `plans/operator-chat.md` in the notes repo describes them.
public enum OperatorChat {
  /// The longest summary of a task, in characters.
  public static let maxSummary = 200

  /// Why sbd cleared the chat's context, as the `reason` of its `conversation-reset` event.
  public enum ClearReason: String, Codable, Sendable {
    /// The user started a new task.
    case user
    /// A finished task sat without a message for `clearAfterIdleSeconds`.
    case idle
    /// An unfinished task sat without a message for `staleTaskSeconds`.
    case stale
  }

  /// The summary on one line, cut to `maxSummary` characters, or nil when it holds no text.
  public static func summary(_ text: String) -> String? {
    let line = oneLine(text, max: maxSummary)
    return line.isEmpty ? nil : line
  }

  /// The summary that sbd writes for a task whose turn started sessions and whose model did not end it.
  public static func startedSummary(_ names: [String]) -> String {
    summary("Started \(names.isEmpty ? "nothing" : englishList(names))") ?? "Started sessions"
  }

  /// Why the chat's context can't clear now, or nil when nothing needs it. A clear would drop a running turn, a
  /// background job's report, a message on its way, or the question of an open card.
  public static func clearBlocker(_ facts: SessionFacts, messageOnItsWay: Bool) -> String? {
    if facts.turnRunning || !facts.subagents.isEmpty { return "a turn is running" }
    if facts.jobs > 0 { return "a background job is running" }
    if messageOnItsWay { return "a message is on its way to the Operator" }
    return facts.promptOpen ? "a card waits for your answer" : nil
  }

  /// Why sbd clears the chat's context on its own now, or nil when it keeps it. A finished task clears after
  /// `clearAfterIdleSeconds` without a message, and an unfinished one after `staleTaskSeconds`. A limit of 0 or less
  /// turns it off. A conversation without a turn has nothing to clear. The caller checks `clearBlocker`.
  public static func clearDue(_ facts: SessionFacts, now: Int64, settings: OperatorChatSettings) -> ClearReason? {
    guard facts.turnsSinceReset > 0 else { return nil }
    let lastMessage = max(facts.lastTouched, facts.conversationStarted ?? 0)
    // A limit too large for milliseconds in an Int64 never passes.
    func passed(_ seconds: Int, since: Int64) -> Bool {
      guard seconds > 0 else { return false }
      let limit = Int64(seconds).multipliedReportingOverflow(by: 1000)
      return !limit.overflow && now - since >= limit.partialValue
    }
    if let done = facts.taskDone {
      return passed(settings.clearAfterIdleSeconds, since: max(done.t, lastMessage)) ? .idle : nil
    }
    return passed(settings.staleTaskSeconds, since: lastMessage) ? .stale : nil
  }

  // MARK: The start digest

  /// What a new conversation of the chat hears first.
  public struct StartDigest: Sendable {
    public struct Project: Sendable {
      public var name: String
      public var account: String?

      public init(name: String, account: String?) {
        self.name = name
        self.account = account
      }
    }

    /// The number of sessions in each state.
    public var counts: [AttentionState: Int] = [:]
    public var inbox = 0
    /// The last tasks, newest first.
    public var tasks: [OperatorTask] = []
    /// The repositories as `owner/name`, most recently used first.
    public var repositories: [String] = []
    public var projects: [Project] = []
    public var accounts: [AccountInfo] = []
    public var model = ""
    public var branchPrefix = ""
    public var autoMode = false

    public init() {}
  }

  /// The most repositories in the digest.
  static let digestRepositories = 15
  /// The most sessions that one task's line names.
  static let digestSessionsPerTask = 3
  /// The most projects and the most accounts in the digest.
  static let digestProjects = 20
  static let digestAccounts = 10
  /// The longest name in the digest, in characters.
  static let digestName = 40

  /// The start digest's text. It names a bounded number of sessions per task, repositories, projects, and accounts,
  /// each cut to a bounded length. Its size grows only with the number of tasks, which `recentTasks` sets. At the
  /// default of 5 tasks, it stays under 6,000 characters whatever the store holds.
  public static func startText(_ d: StartDigest) -> String {
    var out = ["Switchboard: the state as this task starts."]
    let counts = AttentionState.allCases.compactMap { state in
      d.counts[state].flatMap { $0 > 0 ? "\($0) \(state.title)" : nil }
    }
    out.append(counts.isEmpty ? "Sessions: none." : "Sessions: \(counts.joined(separator: ", ")).")
    out.append("Inbox: \(d.inbox) \(d.inbox == 1 ? "item" : "items").")
    if !d.tasks.isEmpty {
      out.append("Recent tasks, newest first:")
      out += d.tasks.map { "- \(taskLine($0))" }
    }
    if !d.repositories.isEmpty {
      let names = d.repositories.prefix(digestRepositories).map { oneLine($0, max: 60) }
      out.append("Repositories, most recently used first: \(names.joined(separator: ", ")).")
    }
    if !d.projects.isEmpty {
      let names = d.projects.prefix(digestProjects).map { project in
        oneLine(project.name, max: digestName) + (project.account.map { " (account \(oneLine($0, max: 30)))" } ?? "")
      }
      out.append("Projects: \(names.joined(separator: ", "))\(more(d.projects.count, digestProjects)).")
    }
    if !d.accounts.isEmpty {
      let names = d.accounts.prefix(digestAccounts).map {
        oneLine($0.name, max: 30) + ($0.active ? " (active)" : "")
      }
      out.append("Accounts: \(names.joined(separator: ", "))\(more(d.accounts.count, digestAccounts)).")
    }
    let prefix = d.branchPrefix.isEmpty ? "none" : oneLine(d.branchPrefix, max: 30)
    out.append(
      "Defaults: model \(oneLine(d.model, max: 30)), branchPrefix \(prefix), autoMode \(d.autoMode ? "on" : "off").")
    return out.joined(separator: "\n")
  }

  private static func taskLine(_ task: OperatorTask) -> String {
    let sessions = task.sessions.prefix(digestSessionsPerTask).map { s in
      "\(sessionMention(name: oneLine(s.name, max: digestName), id: s.id)) \(s.state?.title ?? "removed")"
    }
    let started = sessions.isEmpty ? "" : ": " + sessions.joined(separator: "; ")
    return oneLine(task.summary, max: maxSummary) + started + more(task.sessions.count, digestSessionsPerTask)
  }

  private static func more(_ count: Int, _ shown: Int) -> String { count > shown ? ", and \(count - shown) more" : "" }
}
