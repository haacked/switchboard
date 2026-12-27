import Foundation
import Testing

@testable import SwitchboardCore

/// A launch whose claude shows something that sbd can't read before its first hook (#954).
@Suite struct StartupScreenAttentionTests {
  static let exited = unreadLaunch() + [event("exited", 6)]
  static let asked = [event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, proseQuestion), event("exited", 1)]

  // MARK: Facts

  @Test(arguments: ["started", "resumed"])
  func anUnknownScreenIsUnread(_ launch: String) {
    #expect(facts(unreadLaunch(launch)).startupScreen == .unread)
  }

  @Test(arguments: [
    startupScreenEvent(200, known: true),
    event("started", 200, ["prompt": "go"]),
    event("resumed", 200, ["trigger": "send"]),
    event("SessionStart", 200, ["source": "startup"]),
    event("UserPromptSubmit", 200, ["prompt": "go"]),
    event("PreToolUse", 200, tool("Bash", ["command": "ls"])),
    event("SessionEnd", 200),
  ])
  func aKnownScreenALaunchAndAHookClearTheFact(_ clearing: Event) {
    #expect(facts(unreadLaunch() + [clearing]).startupScreen == nil, "\(clearing.kind)")
  }

  @Test(arguments: [
    event("sent", 200, ["text": "a message"]),
    event("running", 200),
    event("PreToolUse", 200, tool("Bash", ["command": "ls"], id: "t1", agent: "a1")),
  ])
  func otherEventsKeepTheFact(_ other: Event) {
    #expect(facts(unreadLaunch() + [other]).startupScreen == .unread, "\(other.kind)")
  }

  @Test(arguments: ["exited", "stopped"])
  func anEndAtTheScreenIsAnExitThere(_ ending: String) {
    #expect(facts(unreadLaunch() + [event(ending, 6)]).startupScreen == .exited)
  }

  @Test(arguments: ["exited", "stopped"])
  func anEndAnywhereElseIsNoExitAtTheScreen(_ ending: String) {
    let launch = event("started", 1, ["prompt": "hello"])

    #expect(facts([launch, event(ending, 6)]).startupScreen == nil)
    #expect(facts(unreadLaunch() + [startupScreenEvent(6, known: true), event(ending, 7)]).startupScreen == nil)
  }

  @Test(arguments: ["started", "resumed"])
  func aLaunchClearsAnExitAtTheScreen(_ launch: String) {
    #expect(facts(Self.exited + [event(launch, 10)]).startupScreen == nil)
  }

  @Test(arguments: [true, false])
  func theEventIsNoActivity(_ known: Bool) {
    let before = facts(unreadLaunch())

    let after = facts(unreadLaunch() + [startupScreenEvent(500, known: known)])

    #expect(after.lastActivity == before.lastActivity)
  }

  // MARK: Verdict

  /// The launch's prompt still counts as on its way at 40 s, and would give Working.
  @Test(arguments: everyKind, [Int64(40_000), 1_000_000])
  func anUnreadScreenNeedsYou(_ kind: SessionKind, _ now: Int64) {
    let v = Attention.evaluate(kindSession(kind), facts(unreadLaunch()), now: now)

    #expect(v == Attention.startupScreenVerdict)
    #expect(v.state == .needsYou)
    #expect(v.claudeBlocked)
  }

  @Test(arguments: everyKind)
  func anExitAtTheScreenNeedsYou(_ kind: SessionKind) {
    let v = Attention.evaluate(kindSession(kind), facts(Self.exited), now: 1000)

    #expect(v == Attention.startupExitVerdict)
    #expect(v.state == .needsYou)
    #expect(v.claudeBlocked)
  }

  @Test(arguments: everyKind)
  func anExitAtTheTrustDialogLeads(_ kind: SessionKind) {
    let f = facts(trustLaunch() + [startupScreenEvent(4, known: false), trustClosed(5), event("exited", 7)])

    #expect(f.startupScreen == .exited)
    #expect(Attention.evaluate(kindSession(kind), f, now: 1000) == Attention.trustExitVerdict)
  }

  @Test(arguments: everyKind)
  func anExitAtTheServersDialogLeads(_ kind: SessionKind) {
    let f = facts(serversLaunch() + [startupScreenEvent(4, known: false), serversClosed(5), event("exited", 7)])

    #expect(f.startupScreen == .exited)
    #expect(Attention.evaluate(kindSession(kind), f, now: 1000) == Attention.serversExitVerdict)
  }

  @Test(arguments: everyKind)
  func aCodeModeRefusalLeads(_ kind: SessionKind) throws {
    let f = facts(codeModeRefusedResume() + [startupScreenEvent(2, known: false), event("exited", 3)])
    let s = kindSession(kind)

    #expect(f.startupScreen == .exited)
    #expect(Attention.evaluate(s, f, now: 1000) == Attention.codeModeRefusalVerdict(s, f))
  }

  // MARK: Inbox item

  /// Claude never got the user's answer to the reply's question, which the launch carried.
  @Test(arguments: everyKind, [StartupScreen.unread, .exited])
  func theItemIsTheRulesOwnAfterAReplyThatAsks(_ kind: SessionKind, _ screen: StartupScreen) throws {
    let ending = screen == .exited ? [event("exited", 6)] : []
    let f = facts(Self.asked + unreadLaunch("resumed") + ending)
    let verdict = Attention.evaluate(kindSession(kind), f, now: 1000)
    let expected = screen == .exited ? Attention.startupExitVerdict : Attention.startupScreenVerdict

    let item = try #require(Triage.inboxItem(f, verdict, kind: kind))

    #expect(item.source == .rule)
    #expect(item.title == Triage.ruleTitle(expected.reason))
    #expect(item.options.isEmpty)
    #expect(Triage.rulesBesideAsk(f, verdict).isEmpty)
  }

  @Test(arguments: [nil, ""] as [String?])
  func theReplysQuestionLeadsALaunchThatCarriedNoPrompt(_ prompt: String?) throws {
    let f = facts(Self.asked + unreadLaunch("resumed", prompt: prompt))
    let verdict = Attention.evaluate(session(), f, now: 1000)
    try #require(verdict.claudeBlocked)

    #expect(try #require(Triage.item(f, verdict, kind: .work)).source == .fallback)
  }
}

/// What the screen of a claude that has sent no hook shows.
@Suite struct StartupReadingTests {
  static let unknownDialog = """
    ────────────────────────────────────────
     Try the new renderer?

     ❯ Try it
       Not now
     ? for details
    """

  static func isKnown(_ fixture: String) -> Bool {
    if let reading = PromptReadingTests.otherThanDialogs[fixture] { return reading != .unknown }
    return fixture.hasPrefix("trust-") || fixture.hasPrefix("servers-")
  }

  /// Only a prompt box, the trust dialog, and the servers dialog are known. The other captured dialogs show after
  /// claude's first hook.
  @Test func everyCapturedScreenHasItsReading() throws {
    for fixture in try PromptReadingTests.fixtures() {
      let reading = ClaudeScreen.startupReading(try screenFixture(fixture))

      #expect(reading == (Self.isKnown(fixture) ? .known : .unknown), "\(fixture) reads \(reading)")
    }
  }

  @Test(arguments: ["", " ", "\n\n\n", "   \n\u{A0}\n\t\n", "\u{1B}[0m\n\u{1B}[39m   \u{1B}[K\n"])
  func aScreenWithoutTextIsBlank(_ screen: String) {
    #expect(ClaudeScreen.startupReading(screen) == .blank)
  }

  @Test(arguments: [unknownDialog, "\u{1B}[2m\(unknownDialog)\u{1B}[0m", "Loading…", "\n\n.\n"])
  func otherTextIsUnknown(_ screen: String) {
    #expect(ClaudeScreen.startupReading(screen) == .unknown)
  }

  /// A Claude Code update that rewords a dialog leaves sbd without a card for it.
  @Test(arguments: [
    ("trust-355-plain", " Trust this folder?", " Trust this workspace?"),
    ("servers-358-three", "esc to reject all", "esc to skip"),
  ])
  func aRewordedDialogIsUnknown(_ fixture: String, _ text: String, _ reworded: String) throws {
    let screen = try screenFixture(fixture)
    try #require(screen.contains(text))

    #expect(ClaudeScreen.startupReading(screen.replacingOccurrences(of: text, with: reworded)) == .unknown)
  }
}
