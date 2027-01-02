import Foundation

/// The text of a host session's request to start a session on the user's Mac. The host is not trusted, so this admits
/// only text that the user's card shows exactly as it is. It reads no file and runs no command.
public struct LocalStartRequest: Codable, Equatable, Sendable {
  /// `owner/name`, never a path.
  public var repository: String
  public var branch: String
  public var base: String?
  public var prompt: String
  public var name: String
  public var model: String?
  /// Nil leaves the choice to the Mac's `autoMode` setting.
  public var mode: LocalStartMode?

  /// Every key that a host may send for it. The card shows each one.
  public static let keys: Set<String> = [
    "repository", "branch", "base", "prompt", "name", "model", "autoMode", "planMode",
  ]
  /// The keys that sbd's `attributed` adds to a request. They say who asks, which the card reads from sbd.
  private static let senderKeys: Set<String> = ["by", "insideClaude", "caller"]

  static let maxPrompt = 16_000
  public static let maxName = 100
  static let maxRef = 200
  static let maxModel = 100

  /// Reads the request. It throws for a key that it doesn't know, for a value of another type, `null` included, and
  /// for a value that is blank, too long, or not shown exactly by the card.
  public init(_ args: JSON) throws {
    guard let fields = args.object else { throw APIError("a request for a session on the Mac takes an object") }
    let unread = Set(fields.keys).subtracting(Self.keys).subtracting(Self.senderKeys)
    guard unread.isEmpty else {
      throw APIError("a request for a session on the Mac doesn't take \(unread.sorted().joined(separator: ", "))")
    }
    func text(_ key: String, max: Int, multiline: Bool = false) throws -> String? {
      guard let value = fields[key] else { return nil }
      guard let text = value.string else { throw APIError("\(key) must be text") }
      try Self.requireShown(text, as: "the \(key)", max: max, multiline: multiline)
      return text
    }
    func flag(_ key: String) throws -> Bool? {
      guard let value = fields[key] else { return nil }
      guard let flag = value.bool else { throw APIError("\(key) must be true or false") }
      return flag
    }
    func required(_ key: String, _ value: String?) throws -> String {
      guard let value else { throw APIError("a request for a session on the Mac needs a \(key)") }
      return value
    }

    repository = try required("repository", text("repository", max: Self.maxRef))
    guard Self.isRepository(repository) else {
      throw APIError("the repository must be owner/name. A folder on this host names nothing on the Mac")
    }
    branch = try required("branch", text("branch", max: Self.maxRef))
    guard Self.isRefName(branch), !Self.looksLikeCommit(branch) else {
      throw APIError("the branch isn't a plain branch name of letters, digits, and . _ / -")
    }
    base = try text("base", max: Self.maxRef)
    if let base, base != "HEAD", !Self.isRefName(base) {
      throw APIError("the base isn't a plain branch, tag, or commit of letters, digits, and . _ / -")
    }
    prompt = try required("prompt", text("prompt", max: Self.maxPrompt, multiline: true))
    guard Self.startsAsMessage(prompt) else {
      throw APIError(
        "the prompt must start with a letter, a digit, or one of \(Self.promptOpeners), with no blank or new line before it, because Claude Code can read another first character as a command of its own"
      )
    }
    guard !Self.hasShellLine(prompt) else {
      throw APIError("no line of the prompt may start with !, because Claude Code runs such a line as a shell command")
    }
    guard prompt.unicodeScalars.last != "\\", !Self.looksLikeImagePath(prompt) else {
      throw APIError(
        "the prompt may not end with a backslash or be the path of an image, because Claude Code reads a paste of it as something else. End it with a sentence"
      )
    }
    name = try text("name", max: Self.maxName) ?? branch
    guard name.unicodeScalars.count <= Self.maxName else {
      throw APIError(
        "the branch names the session when the request has no name, and a name has at most \(Self.maxName) characters. Pass a --name"
      )
    }
    model = try text("model", max: Self.maxModel)
    if let model, model.hasPrefix("-") || !Self.isASCII(model, with: "._:/[]-") {
      throw APIError("the model isn't a model name of letters, digits, and . _ : / [ ] -")
    }
    let (auto, plan) = (try flag("autoMode"), try flag("planMode"))
    mode = plan == true ? .plan : auto.map { $0 ? .auto : .manual }
  }

  /// What a prompt may start with besides a letter or a digit.
  private static let promptOpeners = "/ # * - ( [ < \" ' ` \u{201C} \u{2018}"

  /// Whether Claude Code takes the prompt as the same message after `--` and as a paste. sbd pastes the prompt of a
  /// start that waited under the live cap, and Claude Code runs a pasted `!command` in a shell without asking. Only the
  /// first character of a bracketed paste has such a meaning. Unicode calls some hieroglyphs that draw nothing letters.
  private static func startsAsMessage(_ prompt: String) -> Bool {
    guard let first = prompt.unicodeScalars.first, !HiddenText.isBlank(String(first)) else { return false }
    switch first.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber,
      .letterNumber, .otherNumber:
      return true
    default: return promptOpeners.unicodeScalars.contains(first)
    }
  }

  /// Whether a line starts with `!` after any blanks. Without bracketed paste, each line of a paste is a message of its
  /// own, and sbd doesn't check that Claude Code has it on.
  private static func hasShellLine(_ prompt: String) -> Bool {
    prompt.unicodeScalars.split(separator: "\n").contains { line in
      line.first { !HiddenText.isBlank(String($0)) }.map { $0 == "!" || $0 == "\u{FF01}" } == true
    }
  }

  private static let imageEndings = [".png", ".jpg", ".jpeg", ".gif", ".webp"].map { Array($0.unicodeScalars) }

  /// Whether Claude Code could attach the image that the prompt names, in place of the text. It does so for a paste that
  /// is only a path, which can hold blanks, quotes, and backslashes. So this parses no quoting. A prompt that ends as
  /// an image counts unless it starts as a sentence: with no quote, with no `/`, and with a blank that no backslash
  /// precedes. It compares scalars, because Swift joins a mark and the scalar beside it into one Character that equals
  /// neither. It folds only ASCII letters, because a case mapping of another letter can add a scalar.
  private static func looksLikeImagePath(_ prompt: String) -> Bool {
    let quotes = CharacterSet(charactersIn: "\"'`\u{201C}\u{201D}\u{2018}\u{2019}")
    let blanks = CharacterSet.whitespacesAndNewlines
    let whole = prompt.trimmingCharacters(in: blanks).unicodeScalars
    let text = Array(prompt.trimmingCharacters(in: quotes.union(blanks)).unicodeScalars)
    let isImage = imageEndings.contains { ending in
      text.suffix(ending.count).elementsEqual(ending) {
        ("A"..."Z").contains($0) ? $0.value + 32 == $1.value : $0 == $1
      }
    }
    guard isImage else { return false }
    return text.first == "/" || whole.first.map(quotes.contains) == true || !hasUnescapedBlank(text)
  }

  /// Whether the text holds a blank that no backslash precedes. A terminal writes a path with a backslash before each.
  private static func hasUnescapedBlank(_ text: [Unicode.Scalar]) -> Bool {
    var escaped = false
    for scalar in text {
      if escaped {
        escaped = false
      } else if scalar == "\\" {
        escaped = true
      } else if scalar.properties.isWhitespace {
        return true
      }
    }
    return false
  }

  /// Throws unless a card shows the text exactly as it is. `what` names the text in the error.
  public static func requireShown(_ text: String, as what: String, max: Int, multiline: Bool = false) throws {
    let count = text.unicodeScalars.count
    guard count <= max else {
      throw APIError("\(what) has \(count) Unicode scalars. The user's card shows all of it, so it has at most \(max)")
    }
    guard !HiddenText.isBlank(text) else { throw APIError("\(what) is blank") }
    if let problem = HiddenText.problem(in: text, multiline: multiline) { throw APIError("\(what) \(problem)") }
  }

  /// Whether the two requests hold the same scalars. `==` also takes two spellings of one character as equal.
  public func isSame(as other: LocalStartRequest) -> Bool {
    self == other && prompt.unicodeScalars.elementsEqual(other.prompt.unicodeScalars)
      && name.unicodeScalars.elementsEqual(other.name.unicodeScalars)
  }

  /// The request on one line, which a host may read.
  public var summary: String { "\(repository) on \(branch)" }

  private static func isASCII(_ text: String, with symbols: String) -> Bool {
    text.unicodeScalars.allSatisfy {
      ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
        || symbols.unicodeScalars.contains($0)
    }
  }

  private static func isRepository(_ text: String) -> Bool {
    let parts = text.split(separator: "/", omittingEmptySubsequences: false)
    return parts.count == 2
      && parts.allSatisfy {
        !$0.isEmpty && $0 != "." && $0 != ".." && !$0.hasPrefix("-") && isASCII(String($0), with: "._-")
      }
  }

  /// Whether git takes the text as the name of a branch or a tag, and as nothing else. It ignores case, because the
  /// Mac's file system does, so `head` could name the file of `HEAD`.
  public static func isRefName(_ text: String) -> Bool {
    guard isASCII(text, with: "._/-"), text.unicodeScalars.count <= maxRef else { return false }
    let name = text.lowercased()
    return !name.hasPrefix("-") && !name.contains("..") && !name.hasSuffix(".") && name != "head"
      && !name.hasPrefix("refs/")
      && name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
        !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock")
      }
  }

  /// Whether git reads the text as a full commit id before it looks for a branch of that name.
  private static func looksLikeCommit(_ text: String) -> Bool {
    [40, 64].contains(text.count) && text.allSatisfy(\.isHexDigit)
  }
}

/// The permission mode that a session starts in.
public enum LocalStartMode: String, Codable, Sendable {
  case auto, plan, manual

  /// The mode as the card shows it.
  var text: String {
    switch self {
    case .auto: "auto: Claude's classifier decides permissions"
    case .plan: "plan: you pick the next mode when you approve the plan"
    case .manual: "manual: Claude asks you for each permission"
    }
  }
}

/// What sbd resolved on this Mac for a request. A host never reads any of it.
public struct LocalStartPlan: Codable, Equatable, Sendable {
  /// The top folder of the repository's checkout.
  public var checkout: String
  /// The folder that the new worktree gets.
  public var worktree: String
  /// The base as the card shows it, and the commit that it named then. The start uses the commit.
  public var baseRef: String
  public var baseCommit: String
  /// Whether origin's default branch, as last fetched, holds the commit. Any other commit can bring Claude settings
  /// that nobody reviewed, and Claude Code runs their hooks without asking in a repository that the user trusts.
  public var baseIsMerged: Bool
  /// The folder of the Claude account.
  public var account: String
  public var model: String
  public var mode: LocalStartMode
  /// The arguments from the config that the launch adds. Manual mode takes none.
  public var claudeArgs: [String]
  /// A random id, so that two approvals start one session. The host never learns it.
  public var requestId: String

  public init(
    checkout: String, worktree: String, baseRef: String, baseCommit: String, baseIsMerged: Bool, account: String,
    model: String, mode: LocalStartMode, claudeArgs: [String], requestId: String
  ) {
    self.checkout = checkout
    self.worktree = worktree
    self.baseRef = baseRef
    self.baseCommit = baseCommit
    self.baseIsMerged = baseIsMerged
    self.account = account
    self.model = model
    self.mode = mode
    self.claudeArgs = claudeArgs
    self.requestId = requestId
  }
}

/// A host session's request to start a session on this Mac, as the user's card shows it. sbd records it once, in the
/// `local_start_proposed` event that opens the card. The card's rows and the start both come from this value.
public struct LocalStartProposal: Codable, Equatable, Sendable {
  public struct Row: Equatable, Sendable {
    public var label: String
    public var value: String
  }

  /// How long a request waits for the user before it expires.
  public static let expirySeconds: Int64 = 86_400

  public var request: LocalStartRequest
  /// The name of the session that asks, at the time that it asked.
  public var callerName: String
  /// The host that the session runs on.
  public var host: String
  /// Milliseconds since the epoch.
  public var expires: Int64
  /// Nil in the copy that a host reads.
  public var mac: LocalStartPlan?

  public init(
    request: LocalStartRequest, callerName: String, host: String, expires: Int64, mac: LocalStartPlan?
  ) {
    self.request = request
    self.callerName = callerName
    self.host = host
    self.expires = expires
    self.mac = mac
  }

  /// Everything that the card shows above the prompt.
  public var settings: [Row] {
    let base = mac.map { "\($0.baseRef) (\($0.baseCommit))" } ?? request.base
    let account = mac.map { "\(Account.name(ofFolder: $0.account)) (\($0.account))" }
    let arguments = mac.flatMap { $0.claudeArgs.isEmpty ? nil : $0.claudeArgs.map(shellWord).joined(separator: " ") }
    let warning =
      mac?.baseIsMerged == false
      ? "origin's default branch doesn't have this commit. Its Claude settings and hooks can run commands on this Mac without asking"
      : nil
    let values: [(String, String?)] = [
      ("Asked by", callerName), ("Host", host), ("Repository", request.repository), ("Checkout", mac?.checkout),
      ("Branch", request.branch), ("Worktree", mac?.worktree), ("Base", base),
      ("Base warning", warning), ("Name", request.name),
      ("Model", mac?.model ?? request.model), ("Permission mode", (mac?.mode ?? request.mode)?.text),
      ("Account", account), ("Claude arguments", arguments),
    ]
    return values.compactMap { label, value in value.map { Row(label: label, value: $0) } }
  }

  /// The rows as `sb cards` prints them, one line each. Each line of the prompt starts with a bar, so that none of them
  /// reads as another row.
  public var listing: [String] {
    settings.map { "\($0.label): \($0.value)" } + ["Prompt:"]
      + request.prompt.split(separator: "\n", omittingEmptySubsequences: false).map { "| \($0)" }
      + ["nothing starts until the user allows it in the Switchboard app"]
  }

  /// The start that the card shows, or nil for the copy that a host reads. The new session gets no parent and no
  /// project, so the session that asked can't reach it.
  public func newSession() -> NewSession? {
    guard let mac else { return nil }
    return NewSession(
      path: mac.checkout, branch: request.branch, base: mac.baseCommit, name: request.name, prompt: request.prompt,
      model: mac.model, account: mac.account, autoMode: mac.mode == .auto, planMode: mac.mode == .plan,
      manualMode: mac.mode == .manual, requestId: mac.requestId)
  }
}

/// What became of a request to start a session on the Mac.
public enum LocalStartDecision: String, Codable, Sendable {
  case pending, approved, denied, expired
  /// The user allowed it, and the start failed.
  case failed
}

/// sbd's answer to `local-start-ask` and `local-start-pending`. A host reads it, so it holds nothing else.
public struct LocalStartStatus: Codable, Equatable, Sendable {
  /// The card's id.
  public var pending: Int64
  public var decision: LocalStartDecision

  public init(pending: Int64, decision: LocalStartDecision) {
    self.pending = pending
    self.decision = decision
  }
}

extension Client {
  /// Asks sbd about the request every 0.5 s until it is decided or `timeout` seconds pass, and returns the last status.
  public func awaitLocalStart(_ id: Int64, timeout: TimeInterval) throws -> LocalStartStatus {
    try awaitDecision("local-start-pending", card: id, timeout: timeout) { (status: LocalStartStatus) in
      status.decision != .pending
    }
  }
}

extension Card {
  /// The card that a `local_start_proposed` event opens, or nil when its data isn't a proposal. Its texts come from the
  /// request alone, because a host reads them.
  public init?(localStart event: Event) {
    guard let proposal = try? JSONCoding.convert(event.data, to: LocalStartProposal.self) else { return nil }
    self.init(decision: event, kind: .localStart, tool: "local_start", summary: proposal.request.summary)
    localStart = Box(proposal)
  }

  /// The card as a host may read it, without what sbd resolved on this Mac.
  public var withoutMacPlan: Card {
    guard var proposal = localStart?.value, proposal.mac != nil else { return self }
    proposal.mac = nil
    var card = self
    card.localStart = Box(proposal)
    return card
  }
}
