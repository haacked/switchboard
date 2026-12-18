/// config.json's `manager` section, for sessions of kind `manager`.
public struct ManagerSettings: Codable, Equatable, Sendable {
  /// The model that a Manager conversation and a group chat run, unless the session has its own.
  public var model = "sonnet"
  /// The auto-compact window, in tokens, that sbd sets as `CLAUDE_CODE_AUTO_COMPACT_WINDOW` when it starts or
  /// resumes a Manager conversation. Claude Code compacts about 33k tokens below the window, so 183000 compacts
  /// near 150k. Claude Code reads a value under 100000 as 100000. With 0, sbd sets nothing and claude uses its own window.
  public var autoCompactWindow = AutoCompact.defaultWindow
  /// The MCP servers that a new Manager conversation loads beside the switchboard server, by name. nil is the full
  /// setup, which config.json writes as `"all"`. The operator always starts with the switchboard server alone.
  public var mcp: [String]? = []

  enum CodingKeys: String, CodingKey { case model, autoCompactWindow, mcp }

  public init() {}

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = ManagerSettings()
    model = SessionModel.configModel(try c.decodeIfPresent(JSON.self, forKey: .model), key: "manager.model") ?? d.model
    autoCompactWindow = try c.decodeIfPresent(Int.self, forKey: .autoCompactWindow) ?? d.autoCompactWindow
    if let value = try c.decodeIfPresent(JSON.self, forKey: .mcp), value != .null {
      do { mcp = try Manager.servers(from: value) } catch { logLine("skipping manager.mcp: \(error)") }
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(model, forKey: .model)
    try c.encode(autoCompactWindow, forKey: .autoCompactWindow)
    try c.encode(mcp.map { JSON.array($0.map(JSON.string)) } ?? .string(Self.allServers), forKey: .mcp)
  }

  /// The word that stands for the full setup in config.json's `manager.mcp` and in `sb manager new --mcp`.
  public static let allServers = "all"
}

/// config.json's `operatorChat` section, for the Operator chat. A field with a bad value keeps its default, so a typo
/// never makes sbd ignore all of config.json.
public struct OperatorChatSettings: Codable, Equatable, Sendable {
  /// The model of the Operator chat's claude.
  public var model = "sonnet"
  /// The chat's auto-compact window, as `ManagerSettings.autoCompactWindow` describes it. A fresh task's first turn
  /// already reads 60k to 70k tokens of system prompt, tools, and skill and agent listings. Claude Code compacts
  /// about 33k below the window, so a 100k window compacts every turn and Claude Code stops it as thrashing.
  public var autoCompactWindow = AutoCompact.defaultWindow
  /// The context size, in tokens, at which the chat offers a new task. 0 turns the offer off. It sits above the
  /// tokens that a fresh task's first turn reads, so the offer marks a task that grew.
  public var hintTokens = 100_000
  /// How long a finished task stays without a message before sbd clears the chat's context. The prompt cache has
  /// expired by then. A clear then costs nothing that a resume would not. 0 turns it off.
  public var clearAfterIdleSeconds = 900
  /// How long an unfinished task stays without a message before sbd clears the chat's context. 0 turns it off.
  public var staleTaskSeconds = 86_400
  /// How many of the last tasks the start digest of a new conversation lists.
  public var recentTasks = 5

  enum CodingKeys: String, CodingKey {
    case model, autoCompactWindow, hintTokens, clearAfterIdleSeconds, staleTaskSeconds, recentTasks
  }

  public init() {}

  /// Reads the section and never fails, as `SettingsSection` describes.
  public init(from decoder: Decoder) throws {
    guard let section = SettingsSection(try JSON(from: decoder), name: "operatorChat") else { return }
    model = SessionModel.configModel(section.fields["model"], key: "operatorChat.model") ?? model
    func whole(_ key: CodingKeys) -> Int? { section.field(key.rawValue, must: "a whole number", \.int) }
    autoCompactWindow = whole(.autoCompactWindow) ?? autoCompactWindow
    hintTokens = whole(.hintTokens) ?? hintTokens
    clearAfterIdleSeconds = whole(.clearAfterIdleSeconds) ?? clearAfterIdleSeconds
    staleTaskSeconds = whole(.staleTaskSeconds) ?? staleTaskSeconds
    recentTasks = whole(.recentTasks) ?? recentTasks
  }
}

/// Claude Code's auto-compact window, which sbd sets for the kinds of session that config.json gives a window.
public enum AutoCompact {
  /// The window that Manager conversations and the operator get unless config.json sets one.
  public static let defaultWindow = 183_000

  /// Sets `CLAUDE_CODE_AUTO_COMPACT_WINDOW` to `window`, in place of a value that config.json's `env` set. A
  /// window of 0 or less leaves the environment as it is.
  public static func apply(window: Int, to env: inout [String: String]) {
    guard window > 0 else { return }
    env["CLAUDE_CODE_AUTO_COMPACT_WINDOW"] = String(window)
  }
}

extension Manager {
  /// Why `model` can't be a session's model, or nil when it can. claude reads a value that starts with a dash
  /// as an option.
  public static func modelProblem(_ model: String) -> String? {
    if model.isEmpty { return "the model needs a name, such as sonnet" }
    if model.contains(where: \.isWhitespace) { return "the model name can't contain spaces" }
    if model.hasPrefix("-") { return "the model name can't start with a dash" }
    return nil
  }
}
