import Foundation
import Testing

@testable import SwitchboardCore

/// What claude 2.1.335 prints when it refuses to resume a conversation that started in Code Mode, one wording for each
/// place that turns Code Mode off. sbd reads it off the dead Claude pane, whose last line is sbd's stopped message.
private let id = "11111111-2222-4333-8444-555555555555"
private let stopped = "Claude stopped. Switchboard resumes it when you open the session or send it a message."
private let settingsText = """
  This session was started in Code Mode (experimental), which CLAUDE_CODE_EXPERIMENTAL_CODE_MODE in your settings \
  turns off, so it can't be resumed. To resume it, remove that value (from
  ~/.claude/settings.json, ~/.claude.json or the file given to --settings) and set the variable to 1 in your shell or \
  in ~/.claude/settings.json.
  """
private let shellText = """
  This session was started in Code Mode (experimental), but CLAUDE_CODE_EXPERIMENTAL_CODE_MODE in your shell turns \
  Code Mode off, so it can't be resumed.
  To resume it, run:
    CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 claude --resume \(id)
  """
private let offText = """
  This session was started in Code Mode (experimental), which is off, so it can't be resumed.
  To resume it, run:
    CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1 claude --resume \(id)
  """
private let managedText =
  "This session was started in Code Mode (experimental), which your organization's settings don't allow, so it can't be resumed."

private let defaultAccount = ClaudeAccount(folder: ClaudeAccount.defaultFolder)

private func pane(_ text: String) -> String { "\(text)\n\n\(stopped)\n\n" }

private func refused(_ t: Int64, _ cause: CodeModeRefusal, retry: Bool, launch: Int64, prompt: String? = nil) -> Event {
  event(
    "code_mode_refused", t,
    [
      "cause": .string(cause.rawValue), "retry": .bool(retry), "launch": .number(Double(launch)),
      "prompt": prompt.map(JSON.string) ?? .null,
    ])
}

@Suite struct CodeModeRefusalTests {
  // MARK: Reading the pane

  @Test func aSettingsFileThatTurnsCodeModeOffReadsAsSettings() {
    #expect(CodeModeRefusal(screen: pane(settingsText), deadMessage: stopped) == .settings)
  }

  @Test func theShellReadsAsShell() {
    #expect(CodeModeRefusal(screen: pane(shellText), deadMessage: stopped) == .shell)
  }

  @Test func anUnsetVariableReadsAsOff() {
    #expect(CodeModeRefusal(screen: pane(offText), deadMessage: stopped) == .off)
  }

  @Test func theOrganizationsSettingsReadAsManaged() {
    #expect(CodeModeRefusal(screen: pane(managedText), deadMessage: stopped) == .managed)
  }

  @Test func anotherErrorIsNoRefusal() {
    #expect(CodeModeRefusal(screen: pane("No conversation found with session ID: \(id)"), deadMessage: stopped) == nil)
  }

  /// The pane keeps the scrollback of earlier runs. A refusal that a later run's output follows belongs to an earlier
  /// launch, and a conversation that quotes the error is no refusal either.
  @Test func aRefusalAboveLaterOutputIsNoRefusal() {
    let later = (1...12).map { "⏺ line \($0) of the resumed conversation" }.joined(separator: "\n")
    #expect(
      CodeModeRefusal(screen: pane("\(offText)\n\(stopped)\n\(later)\n\nError: something else"), deadMessage: stopped)
        == nil)
  }

  /// A later launch that fails with a one-line error leaves the earlier refusal within the pane's last lines.
  @Test(arguments: [offText, managedText])
  func aRefusalThatALaterLaunchsErrorFollowsIsNoRefusal(_ text: String) {
    #expect(
      CodeModeRefusal(
        screen: pane("\(text)\n\(stopped)\nNo conversation found with session ID: \(id)"), deadMessage: stopped) == nil)
  }

  /// A wrapper around claude can print a line after the refusal, before tmux writes the dead message.
  @Test func aLineAfterTheRefusalKeepsTheRefusal() {
    #expect(CodeModeRefusal(screen: pane("\(offText)\nclaude exited with status 1"), deadMessage: stopped) == .off)
  }

  @Test func aRefusalAboveLaterLinesThatNameSettingsIsNoRefusal() {
    let errors = (1...6).map { "settings.json validation error at line \($0)" }.joined(separator: "\n")
    #expect(CodeModeRefusal(screen: pane("\(offText)\n\(errors)"), deadMessage: stopped) == nil)
  }

  // MARK: Which panes sbd reads

  private func resumed(_ t: Int64 = 1000) -> [Event] { [event("resumed", t, ["trigger": "send"])] }

  @Test func sbdReadsTheDeadPaneOfARecentResume() {
    #expect(CodeModeRefusal.shouldRead(facts(resumed()), session: session(), checked: nil, now: 2000))
  }

  @Test func sbdDoesNotReadTheDeadPaneOfANewConversation() {
    let f = facts([event("started", 1000)])
    #expect(!CodeModeRefusal.shouldRead(f, session: session(), checked: nil, now: 2000))
  }

  @Test func sbdDoesNotReadTheDeadPaneOfAResumeThatStarted() {
    let f = facts(resumed() + [event("SessionStart", 1500), event("SessionEnd", 1600)])
    #expect(!CodeModeRefusal.shouldRead(f, session: session(), checked: nil, now: 2000))
  }

  @Test func sbdDoesNotReadTheDeadPaneOfAnOldResume() {
    let now = 1000 + CodeModeRefusal.windowMs
    #expect(!CodeModeRefusal.shouldRead(facts(resumed()), session: session(), checked: nil, now: now))
  }

  /// A send or a start replaces the dead pane, so it reads a refusal of any age first.
  @Test func aLaunchReadsTheDeadPaneOfAnOldResume() {
    let now = 1000 + CodeModeRefusal.windowMs
    #expect(CodeModeRefusal.shouldRead(facts(resumed()), session: session(), checked: nil, now: now, window: false))
  }

  @Test func sbdReadsEachLaunchsPaneOnce() {
    #expect(!CodeModeRefusal.shouldRead(facts(resumed()), session: session(), checked: 1000, now: 2000))
    let f = facts(resumed() + [refused(1500, .off, retry: true, launch: 1000)])
    #expect(!CodeModeRefusal.shouldRead(f, session: session(), checked: nil, now: 2000))
  }

  @Test func sbdDoesNotReadThePaneOfAPausedSession() throws {
    var s = session()
    s.pause = Pause(by: .you, since: 0)
    try #require(Pause.blocker(s) != nil)
    #expect(!CodeModeRefusal.shouldRead(facts(resumed()), session: s, checked: nil, now: 2000))
  }

  /// No env or settings file of sbd's wins over the organization's managed settings.
  @Test func onlyTheManagedSettingsGetNoRetry() {
    #expect(!CodeModeRefusal.managed.retryCanHelp)
    for cause in [CodeModeRefusal.settings, .shell, .off] { #expect(cause.retryCanHelp, "\(cause)") }
  }

  // MARK: The facts

  /// A refusal that sbd retries leaves no Needs you, because the retry follows at once.
  @Test func aRetriedRefusalLeavesNoReason() {
    let f = facts([event("resumed", 1, ["trigger": "send"]), refused(2, .settings, retry: true, launch: 1)])

    #expect(f.codeModeRefusal == nil)
    #expect(f.codeModeRefusedLaunch == 1)
  }

  @Test func aRefusalAfterTheRetryIsNeedsYouWithTheFilesToEdit() {
    var s = session()
    s.claudeConfigDir = "\(NSHomeDirectory())/.claude-max"
    let f = facts([event("resumed", 1, ["trigger": "send"]), refused(2, .settings, retry: false, launch: 1)])

    let v = Attention.evaluate(s, f, now: 3)

    #expect(v.state == .needsYou)
    #expect(v.reason.contains("CLAUDE_CODE_EXPERIMENTAL_CODE_MODE"), "\(v.reason)")
    #expect(v.reason.contains("~/.claude-max/settings.json"), "\(v.reason)")
    #expect(v.reason.contains("~/.claude-max/.claude.json"), "\(v.reason)")
  }

  /// claude reads ~/.claude.json for the default account, and a host session's claude uses that account.
  @Test func theDefaultAccountNamesTheClaudeJsonInTheHomeFolder() {
    let f = facts([event("resumed", 1, ["trigger": "send"]), refused(2, .settings, retry: false, launch: 1)])
    var local = session()
    local.claudeConfigDir = ClaudeAccount.defaultFolder
    var host = session()
    host.host = "devbox"
    host.claudeConfigDir = "\(NSHomeDirectory())/.claude-max"

    for s in [local, host] {
      let reason = Attention.evaluate(s, f, now: 3).reason
      #expect(reason.contains("~/.claude/settings.json, ~/.claude.json,"), "\(reason)")
      #expect(!reason.contains(".claude/.claude.json"), "\(reason)")
    }
  }

  @Test(arguments: [CodeModeRefusal.shell, .managed, .off])
  func eachOtherCauseHasItsOwnReason(_ cause: CodeModeRefusal) {
    let f = facts([event("resumed", 1, ["trigger": "send"]), refused(2, cause, retry: false, launch: 1)])

    let v = Attention.evaluate(session(), f, now: 3)

    #expect(v.state == .needsYou)
    #expect(v.reason == cause.reason(account: defaultAccount))
    #expect(v.reason != CodeModeRefusal.settings.reason(account: defaultAccount))
  }

  /// A session whose last reply doesn't ask shows the refusal's rule item, with the whole reason above the reply.
  @Test func theInboxItemOfASessionWithAReplyIsTheRefusal() throws {
    let f = facts([
      event("SessionStart", 1), event("UserPromptSubmit", 2, ["prompt": "go"]),
      event("Stop", 3, ["last_assistant_message": "Done: it's pushed."]), event("SessionEnd", 4),
      event("resumed", 5, ["trigger": "send"]), refused(6, .settings, retry: false, launch: 5),
    ])

    let item = try #require(Triage.liveItem(f, Attention.evaluate(session(), f, now: 7)))

    #expect(item.source == .rule)
    #expect(item.summary.contains(CodeModeRefusal.settings.reason(account: defaultAccount)), "\(item.summary)")
  }

  /// A reply that asks leads the Inbox item, and the refusal holds the session beside the ask.
  @Test func aReplyThatAsksShowsTheRefusalBesideTheAsk() throws {
    let f = facts([
      event("SessionStart", 1), event("UserPromptSubmit", 2, ["prompt": "go"]),
      event("Stop", 3, ["last_assistant_message": "Should I push?"]), event("SessionEnd", 4),
      event("resumed", 5, ["trigger": "send"]), refused(6, .settings, retry: false, launch: 5),
    ])

    let item = try #require(Triage.liveItem(f, Attention.evaluate(session(), f, now: 7)))

    #expect(item.callouts.contains { "\($0.title) \($0.body)".contains(CodeMode.variable) }, "\(item.callouts)")
  }

  @Test func theOperatorShowsTheRefusalToo() throws {
    var s = session()
    s.isOperator = true
    try #require(s.kind == .operator)
    let f = facts([event("resumed", 1, ["trigger": "send"]), refused(2, .settings, retry: false, launch: 1)])

    let v = Attention.evaluate(s, f, now: 3)

    #expect(v.state == .needsYou)
    #expect(v.reason == CodeModeRefusal.settings.reason(account: defaultAccount))
    #expect(Triage.operatorItem(f, v) != nil)
  }

  @Test(arguments: ["started", "resumed"])
  func theNextLaunchClearsTheReason(_ kind: String) {
    let f = facts([
      event("resumed", 1, ["trigger": "send"]), refused(2, .settings, retry: false, launch: 1), event(kind, 3),
    ])

    #expect(f.codeModeRefusal == nil)
  }

  // MARK: The queue

  /// claude never read the refused launch's prompt, so a restart of sbd puts it back at the front of the queue.
  @Test func theRefusedLaunchsPromptGoesBackToTheFrontOfTheQueue() {
    let r = SessionReplay.replaying(
      [
        event("sent", 1, ["text": "later", "delivery": .string(Delivery.queued.rawValue)]),
        event("resumed", 2, ["trigger": "send", "prompt": "fix it"]),
        refused(3, .off, retry: true, launch: 2, prompt: "fix it"),
      ], session: session())

    #expect(r.pending.map(\.text) == ["fix it", "later"])
  }
}

/// The facts that keep a refused resume's retry across a restart of sbd (#648).
@Suite struct CodeModeRetryFactsTests {
  @Test func aRetriedRefusalKeepsTheRefusedResumesTrigger() {
    let f = facts([event("resumed", 1, ["trigger": "send"]), refused(2, .off, retry: true, launch: 1)])

    #expect(f.codeModeRetry == .send)
  }

  @Test func aRefusalWithoutARetryKeepsNone() {
    let f = facts([event("resumed", 1, ["trigger": "send"]), refused(2, .managed, retry: false, launch: 1)])

    #expect(f.codeModeRetry == nil)
  }

  @Test(arguments: ["started", "resumed"])
  func theNextLaunchClearsTheRetry(_ kind: String) {
    let f = facts([
      event("resumed", 1, ["trigger": "send"]), refused(2, .off, retry: true, launch: 1),
      event(kind, 3, ["trigger": "pending"]),
    ])

    #expect(f.codeModeRetry == nil)
  }
}
