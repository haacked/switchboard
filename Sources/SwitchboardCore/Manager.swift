import Foundation

/// A Manager conversation is an interactive session that manages the others
/// through `sb`. Every conversation shares one folder and its CLAUDE.md.
public enum Manager {
  public static let name = "Manager"
  /// The name of a conversation that started without a name or a prompt,
  /// until its first prompt names it.
  public static let untitled = "New conversation"
  static let maxNameLength = 40

  /// Orders conversations newest activity first, as `sb manager ls` and the Chats list show them.
  public static func newestFirst(_ a: SessionSummary, _ b: SessionSummary) -> Bool {
    (a.lastActivity, a.created ?? 0) > (b.lastActivity, b.created ?? 0)
  }

  /// The first non-empty line of the prompt, cut to 40 characters. A line that is one of `reservedNames` gives
  /// `untitled`, because each of those names belongs to one session alone.
  public static func name(fromPrompt prompt: String) -> String {
    guard let line = firstLine(prompt).map({ String($0.prefix(maxNameLength)) }), !reservedNames.contains(line) else {
      return untitled
    }
    return line
  }

  /// Names a conversation's MCP servers for the user. `nil` is the full setup.
  public static func serversText(_ servers: [String]?) -> String {
    guard let servers else { return "every MCP server (the full setup)" }
    return servers.isEmpty ? "switchboard only" : "switchboard, " + servers.joined(separator: ", ")
  }

  /// The servers of a list that a conversation can load, in order, without duplicates, empty names, or
  /// `switchboard`, which every conversation loads already.
  public static func serverList(_ names: [String]) -> [String] {
    var seen = Set<String>()
    return names.filter { !$0.isEmpty && $0 != "switchboard" && seen.insert($0).inserted }
  }

  /// The servers that a value of config.json's `manager.mcp` or of the `manager` request's `mcp` names, as
  /// `serverList` cleans them. It returns nil for `ManagerSettings.allServers`, which means the full setup. It
  /// throws when the value is neither a list of names nor that word.
  public static func servers(from value: JSON) throws -> [String]? {
    if value.string == ManagerSettings.allServers { return nil }
    guard let names = value.strings else {
      throw APIError("mcp is a list of MCP server names, or \(ManagerSettings.allServers)")
    }
    return serverList(names)
  }

  /// The fixed name of the operator, the background session that follows through on waits, which no prompt renames.
  public static let operatorName = "Follow-through"

  /// The fixed name of the Operator chat. The operator had this name before the chat existed.
  public static let operatorChatName = "Operator"

  /// The names that only the operator and the Operator chat may have. Their prompts and the user's commands find them
  /// by name, so a second session with one breaks `sb get`.
  public static let reservedNames = Set(SessionKind.allCases.compactMap(reservedName(of:)))

  /// The sessions that may arm a wait's action, as the refusals name them.
  public static var actionArmers: String { "a Manager conversation, \(operatorName), the Operator chat, or you" }

  /// The kind whose sessions keep `name`, or nil when `name` is not reserved.
  public static func reservedKind(named name: String) -> SessionKind? {
    SessionKind.allCases.first { reservedName(of: $0) == name }
  }

  /// The reserved name that a session of `kind` keeps, or nil for a kind that has none.
  public static func reservedName(of kind: SessionKind) -> String? {
    switch kind {
    case .operator: operatorName
    case .operatorChat: operatorChatName
    case .work, .manager, .chat: nil
    }
  }

  /// The text that sbd appends to the system prompt of a session of `kind`, or nil for a kind whose prompt comes from
  /// elsewhere.
  public static func systemPrompt(for kind: SessionKind) -> String? {
    switch kind {
    case .manager: conversationPrompt
    case .operator: operatorPrompt
    case .operatorChat: operatorChatPrompt
    case .work, .chat: nil
    }
  }

  /// The operator's role. sbd appends it to the system prompt at every launch, so it survives a resume and a
  /// compaction. The operator also reads the conversations' CLAUDE.md, because it shares their folder.
  public static var operatorPrompt: String { Prompts.text(.operatorRole) }

  /// The Operator chat's role, followed by the conversation prompt that a Manager conversation gets. sbd appends it
  /// to the system prompt at every launch. The chat also reads the conversations' CLAUDE.md, because it shares their
  /// folder.
  public static var operatorChatPrompt: String { Prompts.text(.operatorChat) + "\n\n" + conversationPrompt }

  /// What sbd appends to a Manager conversation's system prompt in place of `triage.systemPrompt`. The session view
  /// shows an AskUserQuestion call as a card. The rest of the triage prompt is about Inbox cards, which a
  /// conversation's turns never get.
  public static let conversationPrompt = TriageSettings.choiceGuidance

  /// What `sb manager mcp` and the server menu say while a change waits for claude to relaunch.
  public static let relaunchPendingText = "Claude restarts with them when its turn ends."

  /// The CLAUDE.md that sbd keeps in the Manager's folder. It is a prompt for
  /// a model, so it stays short, and every `sb` command in it exists.
  public static var guide: String { Prompts.text(.managerGuide) }
}

/// sbd's answer to `manager-mcp`.
public struct ManagerMCPAnswer: Codable, Equatable, Sendable {
  public var session: String
  public var name: String
  /// The servers besides switchboard, or nil for the full setup. It encodes nil as null.
  public var servers: [String]?
  /// The servers that a list can name.
  public var available: [String]
  /// True until claude relaunches with the stored servers.
  public var pending: Bool

  public init(session: String, name: String, servers: [String]?, available: [String], pending: Bool) {
    self.session = session
    self.name = name
    self.servers = servers
    self.available = available
    self.pending = pending
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(session, forKey: .session)
    try container.encode(name, forKey: .name)
    try container.encode(servers, forKey: .servers)
    try container.encode(available, forKey: .available)
    try container.encode(pending, forKey: .pending)
  }
}
