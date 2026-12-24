import CryptoKit
import Foundation

/// A PR that sbd can write a brief of.
public protocol Briefable {
  var state: PRState { get }
  var gitlabHost: String? { get }
}

extension Briefable {
  /// Whether sbd may write a new brief: the PR is open, and it is on GitHub, because gh reads the brief's input.
  public var takesBrief: Bool { state == .open && gitlabHost == nil }
}

extension PullRequest: Briefable {}
extension PRSummary: Briefable {}

/// The PR and the head commit that a brief or an attempt is about. Stored events and snapshots use these field names.
public struct PRBriefKey: Codable, Equatable, Sendable {
  /// nil in events that an older sbd recorded, and then `pr` alone names the PR.
  public var repo: String?
  public var pr: Int
  public var head: String

  init(repo: String?, pr: Int, head: String) {
    self.repo = repo
    self.pr = pr
    self.head = head
  }

  public init(_ pull: PullRequest) { self.init(repo: pull.repo, pr: pull.number, head: pull.headSha) }

  /// Whether it names `pull`, at any head.
  func isAbout(_ pull: PullRequest) -> Bool { pull.same(repo: repo ?? pull.repo, number: pr) }

  public func isAtHead(of pull: PullRequest) -> Bool { isAbout(pull) && head == pull.headSha }

  /// The fields that name the PR in an event.
  public var eventFields: [String: JSON] {
    var fields: [String: JSON] = ["pr": .number(Double(pr)), "head": .string(head)]
    fields["repo"] = repo.map(JSON.string)
    return fields
  }
}

/// The model's reminder of what a PR is for and what could go wrong when it merges. sbd asks for one once per head
/// commit of a PR, and again when the user opens a session whose brief is out of date.
public struct PRBrief: Codable, Equatable, Sendable, HeadlessPrompt {
  /// nil in events that an older sbd recorded.
  public var repo: String?
  public var pr: Int
  public var head: String
  /// `PullRequest.hash(body:)` of the description that the model read. nil in events that an older sbd recorded.
  public var bodyHash: String?
  /// Whether the model read the diff. nil in events that an older sbd recorded.
  public var diffRead: Bool?
  /// The whole brief in events that an older sbd recorded.
  public var text: String?
  /// nil when the model's goal only repeated the PR's title.
  public var goal: String?
  public var touches: String?
  public var breaks: [Risk]?
  public var undo: String?
  public var unchecked: [String]?

  /// One way that merging could hurt someone.
  public struct Risk: Codable, Equatable, Sendable {
    public var what: String
    /// `descriptionSource`, or the path of a file that the PR changes.
    public var source: String
  }

  public init(pr: Int, head: String, text: String? = nil) {
    self.pr = pr
    self.head = head
    self.text = text
  }

  /// What the PR is for, or nil when the model gave no goal.
  public var shownGoal: String? { goal ?? text }

  var key: PRBriefKey { PRBriefKey(repo: repo, pr: pr, head: head) }

  /// The kind of the event that records a brief, a failure, or a skip.
  /// Stored events use this name, so it can't change.
  public static let event = "mergeBrief"
  /// The key of an event whose job could not read the open PR, so it made no model call. It holds the reason.
  public static let unreadKey = "unread"
  /// The source of a risk that the PR's description states.
  public static let descriptionSource = "description"
  static let maxText = 600
  static let maxItems = 3
}

// MARK: - The call

extension PRBrief {
  public static var system: String { Prompts.text(.mergeBrief) }

  private static let text: JSON = ["type": "string"]

  public static let schema: JSON = [
    "type": "object",
    "properties": [
      "goal": text,
      "touches": text,
      "breaks": [
        "type": "array",
        "items": [
          "type": "object", "properties": ["what": text, "source": text], "required": ["what", "source"],
        ],
      ],
      "undo": text,
      "unchecked": ["type": "array", "items": text],
    ],
    "required": ["goal", "touches", "breaks", "undo", "unchecked"],
  ]

  /// The prompt's data. `description` and `testGaps` come from `MergeDetails.read`. A nil `diff` means that sbd could
  /// not read the PR's files.
  ///
  /// Haiku costs more for a prompt of 100,000 tokens or longer. A token holds at least one byte, so the limits of the
  /// sections are in bytes, and together with the system prompt they stay below 100,000.
  public static func input(_ pr: PullRequest, description: String, testGaps: [String], diff: PRDiff?) -> String {
    var parts = [
      "Pull request: \(pr.repo)#\(pr.number)",
      section("pr-title", oneLine(pr.title, max: TriageCard.lineLength), maxBytes: 1_000),
      section("pr-body", description, maxBytes: 16_000),
    ]
    if !testGaps.isEmpty {
      parts.append("What the description's test section says was not tested:")
      parts.append(section("pr-test-gaps", testGaps.joined(separator: "\n"), maxBytes: 3_000))
    }
    if let diff {
      parts.append(
        section("pr-files", diff.paths.map { oneLine($0, max: 400) }.joined(separator: "\n"), maxBytes: 10_000))
      parts.append(section("pr-diff", diff.text, maxBytes: PRDiff.maxBytes + 1_000))
      if diff.leftOut > 0 {
        parts.append("The diff has \(diff.leftOut) \(diff.leftOut == 1 ? "file" : "files") left out.")
      }
    } else {
      parts.append("The diff could not be read. Use the description alone.")
    }
    return parts.joined(separator: "\n")
  }

  /// `text` between `<tag>` lines, without any tag that could end the data early, cut to `maxBytes`. It removes the
  /// tags from the joined text, because two items can form a tag together.
  private static func section(_ tag: String, _ text: String, maxBytes: Int) -> String {
    "<\(tag)>\n\(PRDiff.cut(UntrustedText.untagged(text, tags: "pr-"), toBytes: maxBytes))\n</\(tag)>"
  }

  /// The fields of the model's answer, as plain text on one line each.
  public struct Answer: Codable, Equatable, Sendable {
    public var goal: String?
    public var touches: String
    public var breaks: [Risk]
    public var undo: String
    public var unchecked: [String]
  }

  /// Reads the output of `claude -p --output-format json`. Each text is at most `maxText` characters. It drops a goal
  /// that only repeats the title, and a risk whose source is neither `descriptionSource` nor one of `paths`. Throws
  /// when no field says anything. An undo of "not stated", which the prompt asks for, says nothing.
  public static func parse(_ output: String, title: String, paths: [String]) throws -> Answer {
    let raw = try Headless.answer(output)
    func line(_ value: JSON?) -> String { Headless.plainLine(value?.string ?? "", max: maxText) }
    let goal = line(raw["goal"])
    let sources = Set(paths)
    let breaks = (raw["breaks"]?.array ?? []).compactMap { item -> Risk? in
      let source = (item["source"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      let risk = Risk(what: line(item["what"]), source: source)
      return !risk.what.isEmpty && (source == descriptionSource || sources.contains(source)) ? risk : nil
    }
    let answer = Answer(
      goal: goal.isEmpty || MergeDetails.repeats(goal, title) ? nil : goal, touches: line(raw["touches"]),
      breaks: Array(breaks.prefix(maxItems)), undo: line(raw["undo"]),
      unchecked: Array((raw["unchecked"]?.array ?? []).map(line).filter { !$0.isEmpty }.prefix(maxItems)))
    let statesUndo = !answer.undo.isEmpty && !MergeDetails.repeats(answer.undo, "not stated")
    guard
      answer.goal != nil || !answer.touches.isEmpty || !answer.breaks.isEmpty || !answer.unchecked.isEmpty || statesUndo
    else {
      throw APIError("claude's PR brief says nothing")
    }
    return answer
  }
}

extension PullRequest {
  /// A hash of a PR's description that is the same in every process. GitHub's REST API answers null for an empty
  /// description and its GraphQL API answers "", so both hash the same.
  public static func hash(body: String?) -> String {
    SHA256.hash(data: Data((body ?? "").utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
  }
}

// MARK: - The brief that a session shows

/// The PR's last brief as `sb get` and the app show it.
public struct PRBriefSummary: Codable, Equatable, Sendable {
  /// What the PR is for: the model's goal, or else the description's gist.
  public var goal: String?
  public var touches: String?
  public var breaks: [PRBrief.Risk]
  public var undo: String?
  public var unchecked: [String]
  /// False when the model read only the description. nil for a brief that an older sbd wrote.
  public var diffRead: Bool?
  /// Whether the PR's head or description changed since the model read it.
  public var outOfDate: Bool

  /// nil when the session's PR has no brief.
  public init?(_ facts: SessionFacts) {
    guard let pr = facts.pr, let brief = facts.mergeBrief?.value, brief.key.isAbout(pr) else { return nil }
    func filled(_ text: String?) -> String? { text?.isEmpty == false ? text : nil }
    goal = filled(brief.shownGoal) ?? pr.mergeDetails?.gist
    touches = filled(brief.touches)
    breaks = brief.breaks ?? []
    undo = filled(brief.undo)
    unchecked = brief.unchecked ?? []
    diffRead = brief.diffRead
    // A missing hash shows no change.
    let edited = brief.bodyHash.flatMap { read in pr.bodyHash.map { $0 != read } } ?? false
    outOfDate = brief.head != pr.headSha || edited
  }

  /// What the user should know about the brief before they trust it.
  public var notes: [String] {
    (outOfDate ? ["The PR changed since the brief."] : [])
      + (diffRead == false ? ["The brief did not read the diff."] : [])
  }
}

/// The attempts to write a PR brief that were not skipped.
public struct PRBriefAttempts: Codable, Equatable, Sendable {
  /// When each model call within the last hour ended.
  public var calls: [Int64] = []
  /// The PR and head of the last attempt, which can have failed.
  public var last: PRBriefKey
}

extension SessionFacts {
  /// Folds a `mergeBrief` event. A failed or skipped attempt keeps the last brief, which shows as out of date once the
  /// PR's head moves.
  mutating func applyMergeBrief(_ event: Event) {
    guard event.kind == PRBrief.event, event.data["skipped"] == nil,
      let brief = try? JSONCoding.convert(event.data, to: PRBrief.self)
    else { return }
    let unread = event.data[PRBrief.unreadKey] != nil
    let calls = briefCalls.filter { event.t - $0 < AutoContinue.hourMs } + (unread ? [] : [event.t])
    briefAttempts = Box(PRBriefAttempts(calls: calls, last: brief.key))
    if !unread, event.data["error"] == nil { mergeBrief = Box(brief) }
  }

  /// When sbd called the model for a PR brief, within the last hour. Briefs count apart from `summaryCalls`, so they
  /// don't use the turn summaries' share of the hour.
  public var briefCalls: [Int64] { briefAttempts?.calls ?? [] }

  /// Whether sbd already tried to brief the PR at its current head, also when the attempt failed.
  public var triedBriefAtHead: Bool {
    guard let pr, let last = briefAttempts?.last else { return false }
    return last.isAtHead(of: pr)
  }

  /// The brief of the PR's current head commit.
  public var currentMergeBrief: PRBrief? {
    guard let brief = mergeBrief?.value, let pr, brief.key.isAtHead(of: pr) else { return nil }
    return brief
  }
}
