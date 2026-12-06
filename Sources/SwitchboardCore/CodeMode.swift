import Foundation

/// Claude Code's Code Mode (experimental), which `CLAUDE_CODE_EXPERIMENTAL_CODE_MODE` turns on. claude refuses to
/// resume a conversation that started in Code Mode while Code Mode is off.
public enum CodeMode {
  public static let variable = "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE"

  /// The line of claude.sh that turns Code Mode on. The Claude pane sources claude.sh in a login shell, whose rc
  /// files run after tmux sets the pane's environment and can set the variable again.
  public static let launcherLine = "export \(variable)=1\n"

  /// The `env` of sbd's `--settings` file. claude resumes a Code Mode conversation when that file sets the variable to
  /// 1, even when claude's environment lacks it.
  public static let settingsEnv: JSON = .object([variable: "1"])
}

/// Where claude found Code Mode off when it refused to resume a conversation that started in Code Mode, as the text
/// that claude 2.1.335 prints before it exits says.
public enum CodeModeRefusal: String, Codable, Sendable {
  /// The account's settings.json, its .claude.json, or the `--settings` file sets the variable to 0.
  case settings
  /// claude's environment sets the variable to 0.
  case shell
  /// The organization's managed settings don't allow Code Mode.
  case managed
  /// Any other wording, such as for an unset variable.
  case off

  /// sbd reads the dead pane of a launch this recent only, so an upgrade doesn't resume sessions whose claude exited
  /// long ago.
  public static let windowMs: Int64 = 5 * 60_000

  /// Whether sbd reads the dead Claude pane of the session's last launch for a refusal: a resume whose claude exited
  /// before SessionStart, within `windowMs`, in a session that no pause holds. `checked` is the last launch whose pane
  /// sbd read. The caller checks that claude is stopped. A launch that is about to replace the pane passes
  /// `window: false`, because it resumes the session anyway.
  public static func shouldRead(
    _ facts: SessionFacts, session: Session, checked: Int64?, now: Int64, window: Bool = true
  ) -> Bool {
    guard let launch = facts.lastLaunch, facts.lastResumeTrigger != nil, !facts.startedSinceLaunch else { return false }
    return (!window || now - launch < windowMs) && checked != launch && facts.codeModeRefusedLaunch != launch
      && Pause.blocker(session) == nil
  }

  /// Whether a resume with Code Mode on can get past this refusal. Nothing that sbd sets wins over the organization's
  /// managed settings.
  public var retryCanHelp: Bool { self != .managed }

  /// claude prints the refusal last, so only the pane's last lines count. Scrollback above them can hold an earlier
  /// launch's refusal or a conversation that quotes one.
  static let tailLines = 6

  /// The refusal in the dead Claude pane's text, or nil when the pane's last launch printed none. `deadMessage` is the
  /// line that tmux writes into the pane each time claude exits. That line between a refusal and the pane's last line
  /// means that the refusal belongs to an earlier launch.
  public init?(screen: String, deadMessage: String) {
    let lines = screen.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    let tail = lines.suffix(Self.tailLines)
    guard let start = tail.lastIndex(where: { $0.hasPrefix("This session was started in Code Mode") }),
      !tail[(start + 1)...].dropLast().contains(deadMessage)
    else { return nil }
    let text = tail[start...].joined(separator: " ")
    if text.contains("in your settings turns off") {
      self = .settings
    } else if text.contains("in your shell turns") {
      self = .shell
    } else if text.contains("organization's settings don't allow") {
      self = .managed
    } else {
      self = .off
    }
  }

  /// The Inbox reason when claude refused a resume that already had Code Mode on. `account` is the session's Claude
  /// account, whose settings.json and .claude.json the reason names.
  public func reason(account: ClaudeAccount) -> String {
    let lead = "claude won't resume this conversation, which started in Code Mode"
    func tilde(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }
    return switch self {
    case .settings:
      "\(lead): \(CodeMode.variable) is 0 in \(tilde(account.settingsFile)), "
        + "\(tilde(account.configFile)), or a --settings file "
        + "in config.json's claudeArgs. Remove that value, then open the session"
    case .shell:
      "\(lead): claude's environment sets \(CodeMode.variable) to 0 after Switchboard sets it to 1. Check config.json's "
        + "claude command, then open the session"
    case .managed: "\(lead): your organization's settings don't allow Code Mode"
    case .off: "\(lead), even with \(CodeMode.variable)=1. Open the session to read claude's message"
    }
  }
}
