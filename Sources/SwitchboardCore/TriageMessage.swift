import Foundation

/// What an Inbox item holds beyond its Summary and its Action: the facts
/// that the user opens only when the Summary leaves a question. Each part is
/// left out of the JSON when the item has none.
public struct TriageDetails: Codable, Equatable, Sendable {
  /// The call that a held prompt or a group message asks about, in full.
  public struct ToolInput: Codable, Equatable, Sendable {
    public var tool: String
    public var text: String
    /// True when the session was in plan mode when it asked, and nil otherwise, so the JSON has the key only then.
    public var planMode: Bool?

    public init(tool: String, text: String, planMode: Bool = false) {
      self.tool = tool
      self.text = text
      self.planMode = planMode ? true : nil
    }

    /// The plan that the app draws as Markdown, from `text`. It is computed, so the JSON that `sb` and the
    /// Manager read doesn't repeat the plan. Only a call that can hold a plan parses `text`, which can be a large
    /// file's contents.
    public var markdown: String? {
      let planMode = planMode == true
      guard Card.markdownField(tool, planMode: planMode) != nil else { return nil }
      return JSON.parse(text).flatMap { Card.markdown(tool: tool, input: $0, planMode: planMode) }
    }
  }

  public struct PR: Codable, Equatable, Sendable {
    public var line: String
    public var title: String
    public var url: String
  }

  /// Whether the app opens Details at first. It is true for a group message
  /// and for a permission prompt whose Summary does not show the whole call,
  /// so the user never sends or allows text that the Inbox shows in part.
  public var openByDefault: Bool
  public var lastReply: String?
  public var toolInput: ToolInput?
  public var pullRequest: PR?
  public var waits: [String]
  /// The ids of the overdue waits that raised the item, from `Verdict.overdueWaits`.
  public var overdueWaits: [String]
  public var notes: [String]
  /// The sessions that a group message goes to, as `name (id)`.
  public var targets: [String]

  /// The names of the parts that this item has, in the order the app lists them.
  public var parts: [String] {
    var parts: [String] = []
    if !overdueWaits.isEmpty { parts.append("overdue waits") }
    if toolInput != nil { parts.append("tool input") }
    if !targets.isEmpty { parts.append("targets") }
    if pullRequest != nil { parts.append("pull request") }
    if !waits.isEmpty { parts.append("waits") }
    if !notes.isEmpty { parts.append("notes") }
    if lastReply != nil { parts.append("last reply") }
    return parts
  }

  public init(
    openByDefault: Bool = false, lastReply: String? = nil, toolInput: ToolInput? = nil, pullRequest: PR? = nil,
    waits: [String] = [], overdueWaits: [String] = [], notes: [String] = [], targets: [String] = []
  ) {
    self.openByDefault = openByDefault
    self.lastReply = lastReply
    self.toolInput = toolInput
    self.pullRequest = pullRequest
    self.waits = waits
    self.overdueWaits = overdueWaits
    self.notes = notes
    self.targets = targets
  }

  private enum CodingKeys: String, CodingKey {
    case openByDefault, lastReply, toolInput, pullRequest, waits, overdueWaits, notes, targets
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    openByDefault = try c.decodeIfPresent(Bool.self, forKey: .openByDefault) ?? false
    lastReply = try c.decodeIfPresent(String.self, forKey: .lastReply)
    toolInput = try c.decodeIfPresent(ToolInput.self, forKey: .toolInput)
    pullRequest = try c.decodeIfPresent(PR.self, forKey: .pullRequest)
    waits = try c.decodeIfPresent([String].self, forKey: .waits) ?? []
    overdueWaits = try c.decodeIfPresent([String].self, forKey: .overdueWaits) ?? []
    notes = try c.decodeIfPresent([String].self, forKey: .notes) ?? []
    targets = try c.decodeIfPresent([String].self, forKey: .targets) ?? []
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(openByDefault, forKey: .openByDefault)
    try c.encodeIfPresent(lastReply, forKey: .lastReply)
    try c.encodeIfPresent(toolInput, forKey: .toolInput)
    try c.encodeIfPresent(pullRequest, forKey: .pullRequest)
    if !waits.isEmpty { try c.encode(waits, forKey: .waits) }
    if !overdueWaits.isEmpty { try c.encode(overdueWaits, forKey: .overdueWaits) }
    if !notes.isEmpty { try c.encode(notes, forKey: .notes) }
    if !targets.isEmpty { try c.encode(targets, forKey: .targets) }
  }
}

/// An Inbox item as three sections, always in this order: the Summary, the
/// Action, and the Details. `sb ls --json`, `sb get --json`, `sb triage
/// --json`, and the MCP `triage` tool carry it as `triage.message`. It
/// repeats the item's own fields, which stay for the scripts that read them.
public struct TriageMessage: Codable, Equatable, Sendable {
  /// The context that the user needs to understand the options.
  public struct Summary: Codable, Equatable, Sendable {
    public var text: String
    public var callouts: [Callout]
    public var drafts: [InboxDraft]
  }

  /// The buttons, and the decisions that `sb decide` answers one at a time.
  public struct Action: Codable, Equatable, Sendable {
    public var options: [TriageOption]
    public var multiSelect: Bool
    /// The index of the main option, or nil when no option is the main one.
    public var primary: Int?
    public var decisions: [PendingDecision]

    private enum CodingKeys: String, CodingKey { case options, multiSelect, primary, decisions }

    public func encode(to encoder: Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(options, forKey: .options)
      try c.encode(multiSelect, forKey: .multiSelect)
      try c.encode(primary, forKey: .primary)
      try c.encode(decisions, forKey: .decisions)
    }
  }

  public var summary: Summary
  /// The "Before you merge" panel, which only a Ready to merge item has.
  public var review: MergeReview?
  public var action: Action
  public var details: TriageDetails
}

extension TriageItem {
  public var message: TriageMessage {
    TriageMessage(
      summary: .init(text: summary, callouts: callouts, drafts: drafts), review: review,
      action: .init(options: options, multiSelect: multiSelect, primary: primaryIndex, decisions: decisions),
      details: details)
  }
}

extension Triage {
  /// The Summary of a permission prompt. A Bash command shows whole when it
  /// fits on one line, and cut at one line otherwise.
  static func permissionSummary(_ card: Card) -> String {
    guard card.tool == "Bash", let command = card.input["command"]?.string else {
      return "Claude asks to run \(card.summary)."
    }
    return "Claude asks to run \(codeSpan(fits(command) ? command : oneLine(command, max: TriageCard.lineLength)))."
  }

  /// Whether the Summary of a permission prompt shows its whole call. The
  /// app draws the Summary as Markdown, so this parses the Summary and
  /// looks for the command as its one code span.
  static func summaryShowsCall(_ card: Card) -> Bool {
    guard card.tool == "Bash", let command = card.input["command"]?.string, fits(command) else { return false }
    let blocks = MarkdownBlock.parse(permissionSummary(card))
    guard blocks.count == 1, case .paragraph(let text) = blocks[0] else { return false }
    return text.runs.filter { $0.style.contains(.code) }.map(\.text) == [command]
  }

  private static func fits(_ command: String) -> Bool {
    command.count <= TriageCard.lineLength && !command.contains(where: \.isNewline)
  }

  /// A Markdown code span that holds the text as it is. Its fence is longer
  /// than any run of backticks in the text. CommonMark strips one space from
  /// each end when both ends have one, so the text is padded with spaces
  /// when an end is a backtick or both ends are spaces.
  static func codeSpan(_ text: String) -> String {
    let fence = String(repeating: "`", count: Triage.longestBacktickRun(text) + 1)
    let pad = text.first == "`" || text.last == "`" || (text.first == " " && text.last == " ")
    return pad ? "\(fence) \(text) \(fence)" : "\(fence)\(text)\(fence)"
  }

  /// The item's Details: the parts that its card gave, and the session's
  /// own fields. The item builder has only the session's facts, which hold
  /// neither its waits nor its notes.
  public static func details(for s: SessionSummary) -> TriageDetails {
    var details = s.triage?.details ?? TriageDetails()
    details.lastReply = (s.lastReply ?? "").isEmpty ? nil : s.lastReply
    details.pullRequest = s.pr.map { TriageDetails.PR(line: $0.line, title: $0.title, url: $0.url) }
    details.waits = s.waits.map(\.line)
    details.notes = s.notes.map(\.text)
    return details
  }

  /// A callout that says which branch the PR uses, when the folder is on
  /// another branch and the item names either one. A decision about one of
  /// the two branches needs to know which one the PR uses.
  public static func branchCallout(for s: SessionSummary) -> Callout? {
    guard let pr = s.pr, let branch = s.branch, let head = pr.otherBranch(than: branch), let item = s.triage else {
      return nil
    }
    let text = item.title + "\n" + item.summary
    guard names(text, branch) || names(text, head) else { return nil }
    return Callout(kind: .info, title: "#\(pr.number) uses \(head)", body: "This folder is on \(branch).")
  }

  /// Whether the text holds the name as a whole token: no letter, digit,
  /// "/", "-", or "_" on either side, and no "." with a letter or digit after
  /// it, which would make the name part of a longer one.
  static func names(_ text: String, _ name: String) -> Bool {
    let chars = Array(text)
    let target = Array(name)
    guard !target.isEmpty, chars.count >= target.count else { return false }
    let joins: (Character) -> Bool = { $0.isLetter || $0.isNumber || "/-_".contains($0) }
    for start in 0...(chars.count - target.count) where chars[start..<start + target.count].elementsEqual(target) {
      let end = start + target.count
      if start > 0, joins(chars[start - 1]) { continue }
      if end < chars.count, joins(chars[end]) { continue }
      if end + 1 < chars.count, chars[end] == ".", chars[end + 1].isLetter || chars[end + 1].isNumber { continue }
      return true
    }
    return false
  }
}
