import Foundation

/// One time that the user acted to move a session on after its first prompt.
public struct Intervention: Codable, Equatable, Sendable {
  public enum Kind: String, Codable, CaseIterable, Sendable {
    /// The user wrote a prompt, in the app or in the terminal.
    case prompt
    /// The user answered claude's question.
    case question
    /// The user allowed or denied a permission or another request of the session.
    case permission
  }

  public var t: Int64
  public var kind: Kind

  public init(t: Int64, kind: Kind) {
    self.t = t
    self.kind = kind
  }
}

/// How many interventions of each kind there were.
public struct InterventionCounts: Codable, Equatable, Sendable {
  public var total: Int
  public var prompts: Int
  public var questions: Int
  public var permissions: Int

  public init(_ interventions: [Intervention] = []) {
    func count(_ kind: Intervention.Kind) -> Int { interventions.count { $0.kind == kind } }
    total = interventions.count
    prompts = count(.prompt)
    questions = count(.question)
    permissions = count(.permission)
  }
}

/// Finds a session's interventions in its events. The session's first prompt is its task, so it is not one.
public struct InterventionLog: Codable, Equatable, Sendable {
  /// A request that claude showed the user and that has not run.
  private struct Request: Codable, Equatable, Sendable {
    var tool: String
    /// Nil for a question, because its answers change its input.
    var input: JSON?
    /// The id of the PermissionRequest event, which is also the id of its card.
    var card: Int64
    var t: Int64
  }

  /// How many messages and wakeups it remembers. Some never arrive as a prompt, such as `/compact`.
  private static let remembered = 50

  public private(set) var all: [Intervention] = []
  private var prompted = false
  /// The messages from sbd and from other sessions that claude has not reported as a prompt.
  private var messages: [String] = []
  /// The prompts that claude scheduled for itself. A recurring one arrives many times, so it stays.
  private var wakeups: [String] = []
  private var requests: [Request] = []

  public init() {}

  public mutating func apply(_ event: Event) {
    let d = event.data
    let tool = d["tool_name"]?.string ?? ""
    switch event.kind {
    case "sent" where !Self.userSent(d) && d["resends"] == nil:
      // A pause puts an unread launch prompt back at the front of the queue. The launch event already named it.
      if !event.holdsLaunchPrompt || !isRemembered(d["text"]?.string) {
        Self.remember(d["text"]?.string, in: &messages)
      }
    case "started" where d["promptBy"]?.string == MessageAuthor.claude.rawValue,
      "resumed" where d["promptBy"]?.string == MessageAuthor.claude.rawValue:
      // A launch prompt can have its own `sent` event, which comes first.
      if !isRemembered(d["prompt"]?.string) { Self.remember(d["prompt"]?.string, in: &messages) }
    case "imported" where d["hasReplies"]?.bool == true:
      // The conversation had its first prompt before the import.
      prompted = true
    case "PreToolUse" where tool == "ScheduleWakeup" || tool == "CronCreate":
      Self.remember(d["tool_input"]?["prompt"]?.string, in: &wakeups)
    case "UserPromptSubmit" where !event.fromSubagent:
      applyPrompt(d["prompt"]?.string ?? "", at: event.t)
    case "PermissionRequest" where d[Card.releasedKey] == nil:
      requests.append(Request(tool: tool, input: Self.input(tool, d), card: event.id, t: event.t))
    case "answered":
      requests.removeAll { $0.card == d["card"]?.int.map(Int64.init) }
      // claude asks whether to trust the folder before it reads the first prompt.
      guard prompted else { return }
      all.append(Intervention(t: event.t, kind: d["answers"] == nil ? .permission : .question))
    case "send_decided", "mcp_decided", "script_decided", "local_start_decided":
      // sbd itself closes an expired card, a stale one, and one whose start failed.
      guard prompted, let decision = d["decision"]?.string, Self.userDecisions.contains(decision) else { return }
      all.append(Intervention(t: event.t, kind: .permission))
    case "PostToolUse", "PostToolUseFailure":
      // The request has no `answered`, so the user answered it in the terminal.
      guard !requests.isEmpty,
        let i = requests.firstIndex(where: { $0.tool == tool && $0.input == Self.input(tool, d) })
      else { return }
      let request = requests.remove(at: i)
      if tool == Self.questionTool {
        all.append(Intervention(t: event.t, kind: .question))
      } else {
        // An allowed call can run for a long time, so its end says little about when the user allowed it.
        let allowed = Intervention(t: request.t, kind: .permission)
        all.insert(allowed, at: (all.lastIndex { $0.t <= allowed.t } ?? -1) + 1)
      }
    case "Stop", "StopFailure", "SessionEnd", "Interrupt":
      if !event.fromSubagent { requests = [] }
    default:
      break
    }
  }

  /// Applies a prompt of an older turn than the newest one. The open requests stay, because sbd can't always tell which
  /// of them came after the prompt.
  mutating func applyLatePrompt(_ prompt: String, at t: Int64) {
    let open = requests
    applyPrompt(prompt, at: t)
    requests = open
  }

  private mutating func applyPrompt(_ prompt: String, at t: Int64) {
    guard !Attention.isSubagentResult(prompt), !Attention.isPeerMessage(prompt),
      !Attention.isIdleNotice(prompt)
    else { return }
    requests = []
    // Claude Code changes the whitespace of some prompts.
    let forms = [prompt, PermissionMode.withoutPlanCommand(prompt), Self.unwrapped(prompt)].map(collapsingWhitespace)
    let message = messages.firstIndex(where: forms.contains)
    if let message { messages.remove(at: message) }
    defer { prompted = true }
    guard prompted, message == nil, !wakeups.contains(where: forms.contains) else { return }
    all.append(Intervention(t: t, kind: .prompt))
  }

  private func isRemembered(_ text: String?) -> Bool { text.map(collapsingWhitespace).map(messages.contains) == true }

  private static let questionTool = "AskUserQuestion"

  /// What the user can decide on a project message, an MCP server request, a script proposal, or a start on this Mac.
  private static let userDecisions: Set<String> = [
    SendDecision.sent.rawValue, SendDecision.cancelled.rawValue, MCPRequestDecision.allowed.rawValue,
    MCPRequestDecision.denied.rawValue, ScriptDecision.approved.rawValue, ScriptDecision.denied.rawValue,
    LocalStartDecision.approved.rawValue, LocalStartDecision.denied.rawValue,
  ]

  /// Whether the user wrote the message of a `sent` event. Before 2026-11-15, sbd recorded no `by` on a message from
  /// the user or from another session, and `from` marked the other session's.
  private static func userSent(_ d: JSON) -> Bool {
    if d[MessageAuthor.userWroteKey] != nil { return true }
    guard let by = d["by"]?.string else { return d["from"] == nil }
    return by == MessageAuthor.you.rawValue
  }

  private static func input(_ tool: String, _ d: JSON) -> JSON? {
    tool == questionTool ? nil : d["tool_input"]
  }

  private static func remember(_ text: String?, in list: inout [String]) {
    guard let text = text.map(collapsingWhitespace), !text.isEmpty else { return }
    list.append(text)
    if list.count > remembered { list.removeFirst() }
  }

  /// The text inside the `<pasted_content>` block that Claude Code puts around a long paste, or `prompt` when it is not
  /// one such block.
  private static func unwrapped(_ prompt: String) -> String {
    let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.hasPrefix("<pasted_content"), let open = text.firstIndex(of: ">"),
      let close = text.range(of: "</pasted_content", options: .backwards), open < close.lowerBound
    else { return prompt }
    return String(text[text.index(after: open)..<close.lowerBound])
  }
}
