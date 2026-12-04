import Foundation

/// The argv and the pane env of one launch of a session's claude. The caller picks the values by the session's kind
/// and site.
public struct LaunchSpec: Equatable, Sendable {
  /// The arguments after the claude command: the conversation's flag, `--settings`, `ClaudeLaunch.options`, and the
  /// prompt after `--`.
  public let args: [String]
  /// The pane's whole environment: `baseEnv` with the auto-compact window.
  public let env: [String: String]

  /// A launch whose words the agent's adapter built, with the pane's whole environment.
  public init(args: [String], env: [String: String]) {
    self.args = args
    self.env = env
  }

  /// `resume` passes `--resume`, and otherwise `--session-id`. An empty prompt passes none. A window of 0 or less
  /// leaves `baseEnv`'s window as it is.
  public init(
    resume: Bool, conversation: String, settings: String, mcpArgs: [String], noChrome: Bool, model: String?,
    claudeArgs: [String], permissionMode: String?, appendedPrompt: String?, prompt: String?,
    baseEnv: [String: String], autoCompactWindow: Int
  ) {
    var args = resume ? ["--resume", conversation] : ["--session-id", conversation]
    args += ["--settings", settings]
    args += ClaudeLaunch.options(
      mcpArgs: mcpArgs, noChrome: noChrome, model: model, claudeArgs: claudeArgs, permissionMode: permissionMode,
      appendedPrompt: appendedPrompt)
    // `--` keeps a prompt that starts with a dash from reading as an option.
    if let prompt, !prompt.isEmpty { args += ["--", prompt] }
    self.args = args
    var env = baseEnv
    AutoCompact.apply(window: autoCompactWindow, to: &env)
    self.env = env
  }
}
