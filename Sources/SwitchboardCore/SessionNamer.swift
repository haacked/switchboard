import Foundation

/// config.json's `sessionNames` section: whether sbd asks a model for the goal of each session that starts with a
/// prompt, and for a name when the session has none.
public struct SessionNameSettings: Codable, Equatable, Sendable {
  public var enabled = true
  public var model = "claude-haiku-5-5"
  /// How long one naming call may take before sbd ends it. It is at most `maxTimeout`.
  public var timeoutSeconds = 30.0

  static let maxTimeout = 120.0

  public init() {}

  public init(from decoder: Decoder) throws {
    self.init(parsing: try JSON(from: decoder))
  }

  /// Reads the section and never fails, as `SettingsSection` describes.
  public init(parsing json: JSON?) {
    guard let section = SettingsSection(json, name: "sessionNames") else { return }
    enabled = section.field("enabled", must: "true or false", \.bool) ?? enabled
    model = section.model ?? model
    timeoutSeconds = section.timeoutSeconds(max: Self.maxTimeout) ?? timeoutSeconds
  }
}

/// The one-shot call that names a session from its first prompt, and says what the session is for.
public enum SessionNamer: HeadlessPrompt {
  /// The most characters of the prompt that the call reads.
  public static let maxPrompt = 4000
  /// The most characters of a name the model gives. A suffix that makes the name unique may add more.
  public static let maxLength = 40
  /// The most characters of a goal.
  public static let maxGoal = 200
  /// The kind of the event that records the call's answer, a failure, or a skip.
  public static let event = "session-name"
  /// 2 to 5 words of lowercase ASCII letters and digits, joined by single hyphens, that start with a letter.
  public static let pattern = "^[a-z][a-z0-9]*(-[a-z0-9]+){1,4}$"
  /// The first line of every input. The test stub routes the call by it.
  public static let marker = "<session-name-request>"
  static let tagPrefix = "session-name-"

  public static var system: String { Prompts.text(.sessionNamer) }

  public static let schema: JSON = [
    "type": "object",
    "properties": [
      "name": ["type": "string", "pattern": .string(pattern), "maxLength": .number(Double(maxLength))],
      "goal": ["type": "string"],
    ],
    "required": ["name"],
  ]

  /// The call's input. It holds the first `maxPrompt` characters of the
  /// prompt and each other part that is present, each between tags, and
  /// nothing else. A `<session-name-…` tag inside any part is escaped, so
  /// no part can close its tag.
  public static func input(prompt: String, repository: String?, branch: String?, issue: String?) -> String {
    func tagged(_ tag: String, _ text: String) -> String {
      "<\(tagPrefix)\(tag)>\(UntrustedText.untagged(text, tags: tagPrefix))</\(tagPrefix)\(tag)>"
    }
    var lines = [marker]
    if let repository { lines.append(tagged("repository", repository)) }
    if let branch { lines.append(tagged("branch", branch)) }
    if let issue { lines.append(tagged("issue", issue)) }
    lines.append(tagged("prompt", "\n\(prompt.prefix(maxPrompt))\n"))
    return lines.joined(separator: "\n")
  }

  /// The session's issue as the input names it: owner/name#N for a GitHub issue, with `repository` when the ref has
  /// no repo, or the page of a GitLab issue. A GitLab issue without a project is nil, because group/name#N reads as a
  /// GitHub issue.
  public static func issue(_ ref: IssueRef?, repository: String?) -> String? {
    guard let ref else { return nil }
    guard let host = ref.host else { return "\(ref.repo ?? repository ?? "")#\(ref.number)" }
    return ref.repo.flatMap { Issues.url(repo: $0, number: ref.number, host: host) }
  }

  /// The model's answer.
  public struct Answer: Equatable, Sendable {
    public var name: String
    /// What the session is for, in one sentence, or nil when the prompt doesn't say.
    public var goal: String?
  }

  /// The answer in the output of `claude -p --output-format json`. It throws unless `validate` accepts the name. The
  /// goal is plain text on one line of at most `maxGoal` characters, and a missing or unusable goal is nil.
  public static func parse(_ output: String) throws -> Answer {
    let raw = try Headless.answer(output)
    guard let name = raw["name"]?.string else { throw APIError("claude's answer holds no name") }
    return Answer(name: try validate(name), goal: goal(in: raw))
  }

  /// The goal in the output, as `parse` reads it. It ignores the name, so an invalid name doesn't lose the goal of a
  /// session that keeps its own name.
  public static func parseGoal(_ output: String) throws -> String? { goal(in: try Headless.answer(output)) }

  private static func goal(in answer: [String: JSON]) -> String? {
    let goal = Headless.plainLine(answer["goal"]?.string ?? "", max: maxGoal)
    return goal.isEmpty ? nil : goal
  }

  /// The answer, trimmed and lowercased, when it matches `pattern` and has
  /// at most `maxLength` characters. It throws for anything else, and never
  /// repairs an answer.
  public static func validate(_ answer: String) throws -> String {
    let name = answer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard name.count <= maxLength, name.wholeMatch(of: try! Regex(pattern)) != nil else {
      throw APIError("claude's name is not 2 to 5 lowercase words joined by hyphens")
    }
    return name
  }

  /// The first of `name`, `name-2`, … `name-99` that `isFree` accepts, or nil when it accepts none.
  public static func unique(_ name: String, isFree: (String) -> Bool) -> String? {
    isFree(name) ? name : (2...99).lazy.map { "\(name)-\($0)" }.first(where: isFree)
  }
}
