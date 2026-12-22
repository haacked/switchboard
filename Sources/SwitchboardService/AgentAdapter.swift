import Foundation
import SwitchboardCore

/// What sbd does in each agent's own way for a session: the command that it starts, the account and the hooks that a
/// launch passes, the words of a launch, the conversation file that sbd reads, and a held permission request's
/// answer. `features` lists what else sbd does for the agent. sbd does none of the other features for it.
protocol AgentAdapter {
  var conversation: any Conversation.Type { get }
  var features: Set<AgentFeature> { get }

  /// The command that starts the agent at the session's site.
  func command(for session: Session, in service: Service) -> String
  /// Sets the variables of a local pane's `env` that pick the account in `folder`. Without a folder, the account is
  /// the one that `env` or sbd's own environment picks.
  func env(_ env: inout [String: String], account folder: String?)
  /// Gets sbd's hooks ready for a launch of the session, and returns the words after the command and the pane's
  /// environment of the launch.
  func launch(_ id: String, _ session: Session, _ launch: AgentLaunch, in service: Service) throws -> LaunchSpec
  /// What a held PermissionRequest hook prints for the decision.
  func hookOutput(_ decision: Decision) -> JSON
  /// Rewrites the payload of the session's hook event of `kind` before sbd records it.
  func prepareHook(_ kind: String, _ payload: inout JSON, of id: String, in service: Service)
}

extension AgentAdapter {
  /// The last word of the command, which names the agent's process.
  func program(for session: Session, in service: Service) -> String {
    (command(for: session, in: service) as NSString).lastPathComponent
  }
}

/// What sbd does only for an agent that has it.
enum AgentFeature: CaseIterable {
  /// sbd holds a paste until the prompt box on the screen shows empty.
  case promptBox
  /// sbd types a card's answer into the agent's own dialog once the card's hook closed, and watches the screen for
  /// the dialog to close.
  case dialogTyping
  /// sbd trusts the folders that it made in the account, and raises a card for the trust dialog on the screen.
  case trustDialog
  /// sbd asks the agent which turns sit idle.
  case idleProbe
  /// sbd pins the agent's auto-memory folder while the agent names a conversation's folder as `ClaudeFolder.name`
  /// does.
  case memoryFolder
  /// An allow can switch the session to auto mode.
  case autoModeExtra
  /// An allow can apply the request's always-allow rule.
  case alwaysAllowExtra
  /// A message can carry images.
  case images
  /// A deny without a message interrupts the turn. Codex takes the deny as the tool's result and goes on until Stop.
  case denyInterrupts
  /// The user can type the agent's slash commands, which its transcript and command folders list.
  case slashCommands
}

extension AllowExtra {
  /// The feature that an agent needs for an allow to apply the extra.
  var feature: AgentFeature {
    switch self {
    case .autoMode: .autoModeExtra
    case .always: .alwaysAllowExtra
    }
  }
}

/// What sbd decided for one launch of a session's agent, whatever the agent.
struct AgentLaunch {
  var resume: Bool
  var permissionMode: String?
  var model: String?
  /// As `launchClaudeArgs` checked them, and empty on a host. Codex doesn't read them.
  var claudeArgs: [String]
  var appendedPrompt: String?
  var prompt: String?
  /// The pane's environment before the agent adds its own variables.
  var env: [String: String]
  /// The `codexProject` of a Codex session, which the start's checks read.
  var codexProject: String?
}

/// Claude Code.
struct ClaudeAdapter: AgentAdapter {
  var conversation: any Conversation.Type { ClaudeTranscript.self }
  private static let all = Set(AgentFeature.allCases)
  var features: Set<AgentFeature> { Self.all }

  func command(for session: Session, in service: Service) -> String { service.claudeCommand(for: session) }

  func env(_ env: inout [String: String], account folder: String?) {
    if env["CLAUDE_CONFIG_DIR"] == nil, let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] {
      env["CLAUDE_CONFIG_DIR"] = dir
    }
    if let folder { ClaudeAccount(folder: folder).apply(to: &env) }
  }

  /// The settings file that the launch passes. A local session's file runs this build's `sb hook`. A host's file
  /// runs the host's shim, and sbd writes it when it connects to the host.
  private func installHooks(_ id: String, _ session: Session, in service: Service) throws -> String {
    guard session.host == nil else { return "\(try service.site(for: session).sbFolder())/claude-settings.json" }
    try service.writeClaudeSettings(id, session)
    return service.home.claudeSettings(id)
  }

  func launch(_ id: String, _ session: Session, _ launch: AgentLaunch, in service: Service) throws -> LaunchSpec {
    let settings = try installHooks(id, session, in: service)
    let local = session.host == nil
    let window =
      switch session.kind {
      case .manager: service.config.manager.autoCompactWindow
      case .operator: service.operatorSettings.autoCompactWindow
      case .operatorChat: service.operatorChatSettings.autoCompactWindow
      case .work, .chat: 0
      }
    return LaunchSpec(
      resume: launch.resume, conversation: session.claudeSessionId, settings: settings,
      mcpArgs: local ? service.launchMCPArgs(id, session) : [], noChrome: local && session.kind == .operator,
      model: launch.model, claudeArgs: launch.claudeArgs,
      permissionMode: launch.permissionMode, appendedPrompt: launch.appendedPrompt, prompt: launch.prompt,
      baseEnv: launch.env, autoCompactWindow: window)
  }

  func hookOutput(_ decision: Decision) -> JSON { decision.hookOutput }

  /// The facts replay from the log, so a StopFailure names the account whose login may have failed.
  func prepareHook(_ kind: String, _ payload: inout JSON, of id: String, in service: Service) {
    guard kind == "StopFailure", case .object(var fields) = payload else { return }
    fields["account"] = .string(service.claudeAccount(of: id).key)
    payload = .object(fields)
  }
}

/// OpenAI's Codex CLI, which runs only on this Mac. sbd passes its hooks and their trust with `-c` words, so
/// nothing is written to the account's files. Codex has none of the `AgentFeature`s.
struct CodexAdapter: AgentAdapter {
  var conversation: any Conversation.Type { CodexRollout.self }
  var features: Set<AgentFeature> { [] }

  func command(for session: Session, in service: Service) -> String { Self.command(in: service) }

  /// The codex command, which is the same for every session because codex runs only on this Mac.
  static func command(in service: Service) -> String { service.config.codex }

  /// The pane gets no Claude variable, so a claude that the model runs uses its own default account, and `sb`
  /// doesn't take the model's shell for Claude Code's.
  func env(_ env: inout [String: String], account folder: String?) {
    env["CLAUDE_CONFIG_DIR"] = nil
    env["CLAUDECODE"] = nil
    if let folder { CodexAccount(folder: folder).apply(to: &env) }
  }

  /// A resume opens the thread that SessionStart or the thread scan reported. Auto mode hands each permission
  /// request to Codex's reviewer.
  func launch(_ id: String, _ session: Session, _ launch: AgentLaunch, in service: Service) throws -> LaunchSpec {
    let words = CodexLaunch(
      thread: launch.resume ? session.claudeSessionId : nil, hookCommand: service.hookCommand,
      project: launch.codexProject ?? service.codexProject(session), socket: service.home.socket,
      reviewer: launch.permissionMode == PermissionMode.auto, instructions: launch.appendedPrompt, model: launch.model,
      prompt: launch.prompt
    ).words
    return LaunchSpec(args: words, env: launch.env)
  }

  /// Codex fails a hook whose decision has any key besides `behavior` and `message`.
  func hookOutput(_ decision: Decision) -> JSON {
    var output = decision.hookOutput.object ?? [:]
    var specific = output["hookSpecificOutput"]?.object ?? [:]
    specific["decision"] = specific["decision"]?.object.map {
      .object($0.filter { ["behavior", "message"].contains($0.key) })
    }
    output["hookSpecificOutput"] = .object(specific)
    return .object(output)
  }

  /// Codex reports permission_mode default in every mode, so the mode that the launch recorded stands. In auto mode
  /// Codex's reviewer decides each request, so sbd hands the request back at once and opens no card. An allow from
  /// sbd would skip the reviewer.
  func prepareHook(_ kind: String, _ payload: inout JSON, of id: String, in service: Service) {
    guard case .object(var fields) = payload else { return }
    fields["permission_mode"] = nil
    fields["permission_suggestions"] = nil
    if kind == "PermissionRequest", service.entries[id]?.facts.permissionMode == PermissionMode.auto {
      fields[Card.releasedKey] = true
    }
    payload = .object(fields)
  }
}

extension Service {
  /// The adapter of the agent that runs the session, which the session stored when sbd created it. It reads no
  /// state, so any queue may call it.
  func adapter(for session: Session) -> any AgentAdapter {
    switch session.runningAgent {
    case .claude: ClaudeAdapter()
    case .codex: CodexAdapter()
    }
  }

  /// The adapter of the session `id`, or Claude's when `id` names no session.
  func adapter(of id: String) -> any AgentAdapter { entries[id].map { adapter(for: $0.session) } ?? ClaudeAdapter() }

  /// Whether sbd does `feature` for the session's agent.
  func supports(_ feature: AgentFeature, _ session: Session) -> Bool {
    adapter(for: session).features.contains(feature)
  }

  /// Why sbd refuses a request that the session's agent lacks something for. `lack` ends the sentence.
  func agentRefusal(_ session: Session, _ lack: String) -> String {
    "\(sessionMention(name: session.name, id: session.id)) runs \(session.runningAgent.displayName), \(lack)"
  }

  /// The last word of the command that starts the session's agent, which names the agent's process.
  func program(for session: Session) -> String { adapter(for: session).program(for: session, in: self) }
}
