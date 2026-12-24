import Foundation
import Testing

@testable import SwitchboardCore

private let claude = "/opt/homebrew/bin/claude"
private let conversation = "0b9f3c1e-5d2a-4f8e-9c7b-1a2b3c4d5e6f"
private let localSettings = "/Users/u/.sb/sessions/s1/claude-settings.json"
private let hostSettings = "/home/u/.sb/claude-settings.json"
private let windowKey = "CLAUDE_CODE_AUTO_COMPACT_WINDOW"

/// The values that config.json, the session, and sbd's own state give one launch. `Service.startClaude` picks from
/// them by the session's kind and site.
struct LaunchProfile: Sendable {
  var name: String
  var prompt: String? = nil
  var model: String? = nil
  var permissionMode: String? = nil
  var claudeArgs: [String] = []
  var mcpArgs: [String] = []
  var appendedPrompt: String? = nil
  var managerWindow = 0
  var operatorWindow = 0
  /// `newPaneEnv`'s result: sbd's own variables, config.json's `env`, and the account folder.
  var baseEnv: [String: String] = ["SB_SESSION_ID": "s1", "SB_HOME": "/Users/u/.sb"]
}

private let base = LaunchProfile(name: "bare").baseEnv

/// Values where two assemblies could differ: an empty prompt passes no `--`, a prompt that starts with a dash must
/// follow `--`, an empty appended prompt passes none, `claudeArgs` that name `--model` and `--permission-mode` must
/// come before the session's own, a window of 0 or less leaves config.json's window alone, and env values that a
/// decoder or a shell could change.
private let profiles: [LaunchProfile] = [
  LaunchProfile(name: "bare"),
  LaunchProfile(name: "a prompt", prompt: "summarize the open PRs"),
  LaunchProfile(name: "an empty prompt", prompt: ""),
  LaunchProfile(name: "a prompt that starts with a dash", prompt: "--help me read this"),
  LaunchProfile(name: "a prompt with quotes and lines", prompt: "line one\n\"two\" 'three' $HOME `x` ✓\n"),
  LaunchProfile(name: "the prompt null", prompt: "null"),
  LaunchProfile(name: "a model", model: "claude-opus-5-5"),
  LaunchProfile(name: "a permission mode", permissionMode: "plan"),
  LaunchProfile(name: "claudeArgs", claudeArgs: ["--verbose", "--add-dir", "/tmp/a b"]),
  LaunchProfile(
    name: "claudeArgs that set the model and mode", model: "opus", permissionMode: "auto",
    claudeArgs: ["--model", "sonnet", "--permission-mode", "default"]),
  LaunchProfile(name: "MCP args", mcpArgs: ["--mcp-config", "/Users/u/.sb/mcp/s1.json", "--strict-mcp-config"]),
  LaunchProfile(name: "an empty appended prompt", appendedPrompt: ""),
  LaunchProfile(name: "an appended prompt", appendedPrompt: "Use sb.\n\n## Group\nShip the flag."),
  LaunchProfile(name: "auto-compact windows", managerWindow: 183_000, operatorWindow: 150_000),
  LaunchProfile(name: "negative windows", managerWindow: -1, operatorWindow: -1),
  LaunchProfile(
    name: "config.env sets the window", managerWindow: 183_000, operatorWindow: 0,
    baseEnv: base.merging([windowKey: "50000"]) { $1 }),
  LaunchProfile(
    name: "config.env edge values",
    baseEnv: base.merging([
      "EMPTY": "", "NULLISH": "null", "PADDED": "007", "SPACED": "  42  ", "JSONISH": #"{"a":"b\"c"}"#,
    ]) { $1 }),
  LaunchProfile(
    name: "an account folder", baseEnv: base.merging(["CLAUDE_CONFIG_DIR": "/Users/u/.claude-work"]) { $1 }),
  LaunchProfile(
    name: "everything", prompt: "-x go", model: "sonnet", permissionMode: "acceptEdits",
    claudeArgs: ["--verbose"], mcpArgs: ["--mcp-config", "/m.json"], appendedPrompt: "Be brief.",
    managerWindow: 183_000, operatorWindow: 183_000,
    baseEnv: base.merging([windowKey: "1", "CLAUDE_CONFIG_DIR": "/Users/u/.claude-work", "FOO": "bar"]) { $1 }),
]

struct LaunchShape: Sendable, CustomTestStringConvertible {
  var kind: SessionKind
  var local: Bool
  var resume: Bool
  var profile: LaunchProfile

  var testDescription: String {
    "\(kind.rawValue) \(local ? "local" : "host") \(resume ? "resume" : "start") with \(profile.name)"
  }
}

private let shapes: [LaunchShape] = [SessionKind.work, .chat, .manager, .operator].flatMap { kind in
  [true, false].flatMap { local in
    [true, false].flatMap { resume in
      profiles.map { LaunchShape(kind: kind, local: local, resume: resume, profile: $0) }
    }
  }
}

/// `Service.startClaude`'s argv and env assembly at ee3a19dd (Service.swift:1641-1668), the oracle that `LaunchSpec`
/// must match. `ClaudeLaunch.options` and `AutoCompact.apply` are inlined as they were then, so a change to either
/// one can't move the oracle along with the code under test.
private func before(_ s: LaunchShape) -> (args: [String], env: [String: String]) {
  let p = s.profile
  let local = s.local
  var args = [claude]
  args += s.resume ? ["--resume", conversation] : ["--session-id", conversation]
  if local {
    args += ["--settings", localSettings]
  } else {
    args += ["--settings", hostSettings]
  }
  // ClaudeLaunch.options at ee3a19dd.
  var options = local ? p.mcpArgs : []
  if local && s.kind == .operator { options.append("--no-chrome") }
  if let model = p.model { options += ["--model", model] }
  options += local ? p.claudeArgs : []
  if let mode = p.permissionMode { options += ["--permission-mode", mode] }
  if let appended = p.appendedPrompt, !appended.isEmpty { options += ["--append-system-prompt", appended] }
  args += options
  if let prompt = p.prompt, !prompt.isEmpty { args += ["--", prompt] }
  var env = p.baseEnv
  let window =
    switch s.kind {
    case .manager: p.managerWindow
    case .operator: p.operatorWindow
    case .work, .chat, .operatorChat: 0
    }
  // AutoCompact.apply at ee3a19dd.
  if window > 0 { env[windowKey] = String(window) }
  return (args, env)
}

/// What `startClaude` passes `LaunchSpec` after the refactor. The choices by kind and site stay in `startClaude`.
private func spec(_ s: LaunchShape) -> LaunchSpec {
  let p = s.profile
  let window =
    switch s.kind {
    case .manager: p.managerWindow
    case .operator: p.operatorWindow
    case .work, .chat, .operatorChat: 0
    }
  return launchSpec(
    resume: s.resume, settings: s.local ? localSettings : hostSettings, mcpArgs: s.local ? p.mcpArgs : [],
    noChrome: s.local && s.kind == .operator, model: p.model, claudeArgs: s.local ? p.claudeArgs : [],
    permissionMode: p.permissionMode, appendedPrompt: p.appendedPrompt, prompt: p.prompt, baseEnv: p.baseEnv,
    window: window)
}

/// The one call of `LaunchSpec`'s initializer in this file.
private func launchSpec(
  resume: Bool = true, settings: String = localSettings, mcpArgs: [String] = [], noChrome: Bool = false,
  model: String? = nil, claudeArgs: [String] = [], permissionMode: String? = nil, appendedPrompt: String? = nil,
  prompt: String? = nil, baseEnv: [String: String] = base, window: Int = 0
) -> LaunchSpec {
  LaunchSpec(
    resume: resume, conversation: conversation, settings: settings, mcpArgs: mcpArgs, noChrome: noChrome,
    model: model, claudeArgs: claudeArgs, permissionMode: permissionMode, appendedPrompt: appendedPrompt,
    prompt: prompt, baseEnv: baseEnv, autoCompactWindow: window)
}

/// Risk 4 of the plan: `LaunchSpec` gives the same argv and env as `startClaude`'s own assembly did, for every kind,
/// site, resume or start, and launch option.
@Suite struct LaunchSpecTests {
  // MARK: Parity with startClaude at ee3a19dd

  @Test(arguments: shapes)
  func theArgvMatchesStartClaudesAssembly(_ shape: LaunchShape) {
    #expect([claude] + spec(shape).args == before(shape).args)
  }

  @Test(arguments: shapes)
  func theEnvMatchesStartClaudesAssembly(_ shape: LaunchShape) {
    #expect(spec(shape).env == before(shape).env)
  }

  // MARK: The shape of the result

  /// The caller puts the claude command first, so `args` starts with the conversation's flag.
  @Test(arguments: [true, false])
  func theArgsStartAfterTheClaudeCommand(resume: Bool) {
    let args = launchSpec(resume: resume).args

    #expect(args.first == (resume ? "--resume" : "--session-id"))
  }

  @Test func aResumePassesNoSessionId() {
    #expect(!launchSpec(resume: true).args.contains("--session-id"))
  }

  @Test func aStartPassesNoResume() {
    #expect(!launchSpec(resume: false).args.contains("--resume"))
  }

  @Test(arguments: ["hello", "-starts-with-a-dash", "--", "null"])
  func thePromptIsLastAfterTheEndOfOptions(prompt: String) {
    let args = launchSpec(claudeArgs: ["--verbose"], prompt: prompt).args

    #expect(Array(args.suffix(2)) == ["--", prompt])
  }

  @Test(arguments: [nil, ""] as [String?])
  func noPromptPassesNoEndOfOptions(prompt: String?) {
    #expect(!launchSpec(prompt: prompt).args.contains("--"))
  }

  @Test(arguments: [nil, ""] as [String?])
  func noAppendedPromptPassesNoAppendFlag(appended: String?) {
    #expect(!launchSpec(appendedPrompt: appended).args.contains("--append-system-prompt"))
  }

  // MARK: The env

  @Test func aPositiveWindowReplacesConfigEnvsWindow() {
    let env = launchSpec(baseEnv: base.merging([windowKey: "50000"]) { $1 }, window: 183_000).env

    #expect(env[windowKey] == "183000")
  }

  @Test(arguments: [0, -1])
  func aWindowOfZeroOrLessKeepsConfigEnvsWindow(window: Int) {
    let env = launchSpec(baseEnv: base.merging([windowKey: "50000"]) { $1 }, window: window).env

    #expect(env[windowKey] == "50000")
  }

  @Test(arguments: [0, -1])
  func aWindowOfZeroOrLessReturnsTheBaseEnvUnchanged(window: Int) {
    let edgy = base.merging(["EMPTY": "", "NULLISH": "null", "PADDED": "007"]) { $1 }

    #expect(launchSpec(baseEnv: edgy, window: window).env == edgy)
  }

  /// The env names every variable that the pane gets.
  @Test func theEnvHoldsEveryBaseVariableAndTheWindow() {
    let account = base.merging(["CLAUDE_CONFIG_DIR": "/Users/u/.claude-work"]) { $1 }

    let keys = Set(launchSpec(baseEnv: account, window: 183_000).env.keys)

    #expect(keys == Set(account.keys).union([windowKey]))
  }
}
