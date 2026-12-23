import Foundation

/// The `explain` settings in config.json.
public struct ExplainSettings: Codable, Equatable, Sendable {
  /// The model that explains a reply.
  public var model = "sonnet"
  /// How long an explanation may run before sbd ends it. sbd caps it at `Explain.maxTimeout`.
  public var timeoutSeconds = 120.0

  public init() {}

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = ExplainSettings()
    model = try c.decodeIfPresent(String.self, forKey: .model) ?? d.model
    timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds) ?? d.timeoutSeconds
  }
}

/// What sbd answers an `explain` request with.
public struct ExplainAnswer: Codable, Equatable, Sendable {
  /// False when the sources don't answer the question. `answer` then says what is missing.
  public var answered: Bool
  public var answer: String
  /// The sources that the model says it used.
  public var basis: [String]
  public var model: String

  public init(answered: Bool, answer: String, basis: [String], model: String) {
    self.answered = answered
    self.answer = answer
    self.basis = basis
    self.model = model
  }
}

/// A question about a session's last reply that a `claude -p` turn answers outside the session. The turn can only
/// read, and only in a text copy of the transcript and in the session's worktree.
public enum Explain {
  /// The longest question that sbd takes.
  public static let maxQuestion = 2_000
  /// The longest passage that sbd takes.
  public static let maxPassage = 20_000
  /// The most of the reply that the input holds. The transcript holds all of it.
  public static let maxReply = 60_000
  public static let maxDescription = 20_000
  /// The longest run that config.json can ask for.
  public static let maxTimeout = 300.0
  /// How long a client waits for sbd's answer. It outlasts the longest run.
  public static let clientTimeout = maxTimeout * 2
  static let minPassage = 3

  public struct PR: Equatable, Sendable {
    public var repo: String
    public var number: Int
    public var title: String
    /// nil when sbd could not read it.
    public var description: String?

    public init(repo: String, number: Int, title: String, description: String?) {
      self.repo = repo
      self.number = number
      self.title = title
      self.description = description
    }
  }

  public static var system: String { Prompts.text(.explain) }

  public static let schema: JSON = [
    "type": "object",
    "properties": [
      "answered": ["type": "boolean"],
      "answer": ["type": "string"],
      "basis": [
        "type": "array",
        "items": ["type": "string", "enum": ["reply", "transcript", "pull request", "code", "general knowledge"]],
      ],
    ],
    "required": ["answered", "answer", "basis"],
  ]

  /// The arguments of the `claude` command, after the program.
  public static func arguments(model: String, worktree: String?) -> [String] {
    Headless.arguments(model: model, schema: schema, system: system, reading: worktree.map { [$0] } ?? [])
  }

  /// The turn's input: where the sources are, then the question, the passage, the reply, and the PR, each between
  /// tags that its text can't open or close.
  public static func input(
    question: String, passage: String?, reply: String, pr: PR?, transcript: String, worktree: String?
  ) -> String {
    func block(_ tag: String, _ text: String) -> String { "<explain-\(tag)>\n\(untagged(text))\n</explain-\(tag)>" }
    var parts = [
      "Transcript: \(untagged(transcript))\n"
        + (worktree.map { "Repository: \(untagged($0))" } ?? "Repository: none. Search only the transcript."),
      block("question", question.isBlank ? "Explain this in plain words." : question),
    ]
    if let passage { parts.append(block("passage", passage)) }
    parts.append(block("reply", truncated(reply, max: maxReply)))
    if let pr {
      let description =
        pr.description.map { $0.isBlank ? "(The description is empty.)" : truncated($0, max: maxDescription) }
        ?? "(Switchboard couldn't read the description.)"
      parts.append(block("pr", "\(pr.repo)#\(pr.number) \(pr.title)\n\(description)"))
    }
    return parts.joined(separator: "\n\n")
  }

  private static func untagged(_ text: String) -> String { UntrustedText.untagged(text, tags: "explain-") }

  /// Reads the output of the turn. It throws when the answer is empty or doesn't say whether it answers.
  public static func parse(_ output: String, model: String) throws -> ExplainAnswer {
    let fields = try Headless.answer(output)
    let answer = fields["answer"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !answer.isEmpty else { throw APIError("claude's answer is empty") }
    guard let answered = fields["answered"]?.bool else {
      throw APIError("claude's answer doesn't say whether the sources settle the question")
    }
    return ExplainAnswer(
      answered: answered, answer: answer, basis: fields["basis"]?.array?.compactMap(\.string) ?? [], model: model)
  }

  /// The clipboard's text when it appears in the reply, or nil. A terminal draws the reply's Markdown without its
  /// marks and wraps and indents its lines, so the match reads only letters and digits. The match drops each Markdown
  /// link's URL, so the reply must hold every URL of the clipboard's links too.
  public static func passage(in clipboard: String, of reply: String) -> String? {
    let text = clipboard.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.count <= maxPassage else { return nil }
    let wanted = TerminalBlocks.quoteKey(text)
    guard wanted.count >= minPassage else { return nil }
    let urls = text.matches(of: #/\[[^\]]*\]\(([^)]*)\)/#).map(\.output.1)
    guard urls.allSatisfy({ $0.isEmpty || reply.contains($0) }) else { return nil }
    return TerminalBlocks.quoteKey(reply).contains(wanted) ? text : nil
  }

  /// The folder that the turn's tools may read besides the transcript copy: the git worktree at `toplevel`. It is nil
  /// without one, for a folder that doesn't hold `cwd`, the session's folder, and for a folder that holds the user's
  /// home or `state`, which is sbd's own folder. The limit would otherwise let the turn read other projects or other
  /// sessions. Each path is resolved, without symlinks.
  public static func worktree(toplevel: String?, cwd: String, home: String, state: String) -> String? {
    func parts(_ path: String) -> [String] { (path.lowercased() as NSString).pathComponents.filter { $0 != "/" } }
    guard let toplevel, toplevel.hasPrefix("/") else { return nil }
    let folder = parts(toplevel)
    guard parts(cwd).starts(with: folder) else { return nil }
    return [home, state].contains { parts($0).starts(with: folder) } ? nil : toplevel
  }
}
