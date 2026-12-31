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

  /// A stopped claude can send its SessionEnd after sbd recorded its end.
  @Test(arguments: ScreenExit.allCases, ["exited", "stopped"])
  func aSessionEndAfterTheExitKeepsTheHoldAndTheVerdict(_ at: ScreenExit, _ ending: String) {
    let f = facts(at.launch + [event(ending, 6), at.close, event("SessionEnd", 10)])

    #expect(f.startupExitHoldsLaunch)
    #expect(Attention.evaluate(session(), f, now: 100_000) == at.verdict)
  }

  @Test(arguments: [
    event("SessionStart", 200, ["source": "startup"]),
    event("UserPromptSubmit", 200, ["prompt": "go"]),
    event("PreToolUse", 200, tool("Bash", ["command": "ls"])),
  ])
  func aHookOfARunningClaudeClearsAnExitAtTheScreen(_ hook: Event) {
    #expect(facts(Self.exited + [hook]).startupScreen == nil, "\(hook.kind)")
  }

  /// `settleExitedLaunch` records the event for a claude that stopped before its SessionStart. It ends no turn, card,
  /// or ask.
  @Test func theLaunchEndEventOnlyMarksTheEnd() {
    let before = facts(unreadLaunch())
    var after = before
    after.apply(event(SessionFacts.launchEndedEvent, 6))

    var expected = before
    expected.startupScreen = .exited
    expected.launchEnd = .ended
    #expect(after == expected)
  }

  @Test(arguments: ["started", "resumed"])
  func aLaunchClearsAnExitAtTheScreen(_ launch: String) {
    #expect(facts(Self.exited + [event(launch, 10)]).startupScreen == nil)
  }

  /// Claude's exit at each startup screen that the user has to act on.
  enum ScreenExit: CaseIterable, Sendable {
    case trust, servers, unread

    var launch: [Event] {
      switch self {
      case .trust: trustLaunch()
      case .servers: serversLaunch()
      case .unread: unreadLaunch()
      }
    }

    var exit: [Event] {
      switch self {
      case .trust: [trustClosed(5), event("exited", 7)]
      case .servers: [serversClosed(5), event("exited", 7)]
      case .unread: [event("exited", 7)]
      }
    }

    var verdict: Verdict {
      switch self {
      case .trust: Attention.trustExitVerdict
      case .servers: Attention.serversExitVerdict
      case .unread: Attention.startupExitVerdict
      }
    }

    /// What sbd records when it finds the claude at the screen stopped.
    var close: Event {
      switch self {
      case .trust: trustClosed(t: 9)
      case .servers: serversClosed(t: 9)
      case .unread: event("exited", 9)
      }
    }
  }

  /// The events between a launch that shows a startup screen and the record that claude exited there. `stopped` and
  /// `exited` end claude before that record.
  enum CloseOrder: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case sentBeforeTheClose = "a message, then the close"
    case stoppedThenSent = "stopped, a message, then the close"
    case launchEndedThenSent = "the launch's end, a message, then the close"
    case exitedThenSent = "exited, a message, then the close"
    case exitedThenSentBeforeTheScreen = "exited, a message, then the screen's record and the close"
    case exitedThenResent = "exited, a resend, then the close"
    case exitedThenRunningThenSent = "exited, running, a message, then the close"
    case sentThenExited = "a message, exited, then the close"
    case sentUnread = "a message to an unread host, then the close"
    case sentUnreadThenEnded = "a message to an unread host, the launch's end, then the close"
    case sentUnreadThenSent = "a message to an unread host, another message, then the close"
    case sentUnreadThenRunning = "a message to an unread host, running, then the close"
    case sentUnreadThenSeen = "a message to an unread host, a read that shows claude, then the close"
    case resentUnread = "a resend to an unread host, then the close"

    static let new = event("sent", 7, ["text": "new"])
    static let unread = event("sent", 7, ["text": "new", "hostUnread": true])

    func events(_ at: ScreenExit) -> [Event] {
      let launch = at.launch
      switch self {
      case .sentBeforeTheClose: return launch + [Self.new, at.close]
      case .stoppedThenSent: return launch + [event("stopped", 6), Self.new, at.close]
      case .launchEndedThenSent:
        return launch + [event(SessionFacts.launchEndedEvent, 6), Self.new, at.close]
      case .exitedThenSent: return launch + [event("exited", 6), Self.new, at.close]
      case .exitedThenSentBeforeTheScreen:
        return launch.dropLast() + [event("exited", 3), event("sent", 4, ["text": "new"])] + launch.suffix(1)
          + [at.close]
      case .exitedThenResent:
        return launch + [event("exited", 6), event("sent", 7, ["text": "hello", "resends": 2]), at.close]
      case .exitedThenRunningThenSent:
        return launch + [event("exited", 6), event("running", 6), Self.new, at.close]
      case .sentThenExited: return launch + [Self.new, event("exited", 8), at.close]
      case .sentUnread: return launch + [Self.unread, at.close]
      case .sentUnreadThenEnded:
        return launch + [Self.unread, event(SessionFacts.launchEndedEvent, 8), at.close]
      case .sentUnreadThenSent: return launch + [Self.unread, event("sent", 8, ["text": "newer"]), at.close]
      case .sentUnreadThenRunning: return launch + [Self.unread, event("running", 8), at.close]
      case .sentUnreadThenSeen: return launch + [Self.unread, event(SessionFacts.launchSeenEvent, 8), at.close]
      case .resentUnread:
        return launch + [event("sent", 7, ["text": "hello", "resends": 2, "hostUnread": true]), at.close]
      }
    }

    /// Only a message sent before claude's recorded end waits for the user. A message that sbd stored while it couldn't
    /// read the host counts as sent after the end, unless a later read shows claude.
    var holds: Bool {
      switch self {
      case .stoppedThenSent, .launchEndedThenSent, .exitedThenSent, .exitedThenSentBeforeTheScreen,
        .sentUnread, .sentUnreadThenEnded, .sentUnreadThenSent, .sentUnreadThenRunning:
        false
      case .sentBeforeTheClose, .exitedThenResent, .exitedThenRunningThenSent, .sentThenExited, .sentUnreadThenSeen,
        .resentUnread:
        true
      }
    }
  }

  @Test(arguments: ScreenExit.allCases, CloseOrder.allCases)
  func theHoldCoversOnlyMessagesSentBeforeClaudesEnd(_ at: ScreenExit, _ order: CloseOrder) {
    let f = facts(order.events(at))

    #expect(f.startupExitHoldsLaunch == order.holds)
    #expect(Attention.evaluate(session(), f, now: 100_000) == at.verdict)
  }

  @Test(arguments: ScreenExit.allCases)
  func aLaunchForgetsTheMessageToAnUnreadHost(_ at: ScreenExit) {
    let first = at.launch + [CloseOrder.unread]
    let second = [event("resumed", 10)] + at.launch.dropFirst().filter { $0.kind != "running" } + at.exit

    #expect(facts(first + second).startupExitHoldsLaunch)
  }

  @Test(arguments: ScreenExit.allCases)
  func anExitHoldsTheLaunchOfTheMessagesThatWaited(_ at: ScreenExit) {
    let queued = event("sent", 6, ["text": "queued"])

    #expect(!facts(at.launch + [queued]).startupExitHoldsLaunch)
    #expect(facts(at.launch + [queued] + at.exit).startupExitHoldsLaunch)
  }

  @Test(arguments: ScreenExit.allCases)
  func onlyANewMessageLiftsTheHold(_ at: ScreenExit) {
    let resend = event("sent", 8, ["text": "hello", "resends": 2])
    let new = event("sent", 9, ["text": "new"])

    #expect(facts(at.launch + at.exit + [resend]).startupExitHoldsLaunch)
    let f = facts(at.launch + at.exit + [new, event("exited", 10)])
    #expect(!f.startupExitHoldsLaunch)
    #expect(Attention.evaluate(session(), f, now: 100_000) == at.verdict)
  }

  @Test(arguments: ScreenExit.allCases, ["started", "resumed"])
  func aLaunchLiftsTheHold(_ at: ScreenExit, _ launch: String) {
    #expect(!facts(at.launch + at.exit + [event(launch, 9)]).startupExitHoldsLaunch)
  }

  /// The message went in with the second launch, so only the messages that waited at its screen are left. sbd records
  /// no `running` in the first seconds of a launch.
  @Test(arguments: ScreenExit.allCases, ["started", "resumed"])
  func aMessageSentBeforeALaunchDoesNotLiftTheHoldOfItsExit(_ at: ScreenExit, _ launch: String) {
    let first = at.launch + at.exit + [CloseOrder.new]
    let second = [event(launch, 10)] + at.launch.dropFirst().filter { $0.kind != "running" } + at.exit

    #expect(!facts(first).startupExitHoldsLaunch)
    #expect(facts(first + second).startupExitHoldsLaunch)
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

  @Test(arguments: [
    unknownDialog, "\u{1B}[2m\(unknownDialog)\u{1B}[0m", "Loading…", "\n\n.\n", "Pick a theme\n❯\u{A0}Dark\n  Light",
    // A status line under the dialog holds a marker.
    "\(unknownDialog)\n  ~/dev ─ !\u{A0}2 ─ ❯\u{A0}opus",
    // A box without its bottom rule.
    "\(rule)\n❯\u{A0}",
  ])
  func otherTextIsUnknown(_ screen: String) {
    #expect(ClaudeScreen.startupReading(screen) == .unknown)
  }

  /// A menu's option can hold rule characters, and so can the text above a menu.
  @Test(arguments: [
    ["Pick a theme", "❯\u{A0}Dark ─── preview", "  Light"],
    ["❯\u{A0}Dark ─── preview", "  Light"],
    ["Pick a theme", "❯\u{A0}Dark ─── preview", rule],
    ["Pick a theme", "❯\u{A0}Dark ────────────", "  Light"],
    ["Pick a command", "!\u{A0}echo ─── | wc", "  ls"],
    ["Pick ─── one", "❯\u{A0}Dark", "  Light"],
    ["", "❯\u{A0}Dark ─── preview", "  Light"],
    ["Pick a theme", "  ❯\u{A0}Dark ─── sample !\u{A0}preview", "  Light"],
  ])
  func aMarkerRowWithoutARuleBeforeItOpensNoBox(_ screen: [String]) {
    #expect(ClaudeScreen.startupReading(screen.joined(separator: "\n")) == .unknown)
  }

  // MARK: A prompt box

  static let rule = String(repeating: "─", count: 40)

  /// What shows under the lowest prompt box, and the reading. The first three are the user's own status line.
  static let underABox: [(below: [String], reading: ClaudeScreen.StartupReading)] = [
    ([], .known),
    (["  main !\u{A0}2"], .known),
    (["  ~/dev ─ !\u{A0}2 ─ ❯\u{A0}opus"], .known),
    (["Try the new renderer?", "❯ Try it", "Not now"], .unknown),
    (unknownDialog.components(separatedBy: "\n"), .unknown),
    ([rule, " Pick a theme"], .unknown),
    ([" Pick a theme", " Enter to confirm · Esc to cancel"], .unknown),
    // A status line that starts as a menu's highlighted item does can't be told from one.
    (["  ❯\u{A0}main"], .unknown),
  ]

  /// A redraw can leave a prompt box above the dialog that takes the keys.
  @Test(arguments: underABox.indices)
  func aPromptBoxIsKnownUnlessADialogShowsUnderIt(_ row: Int) throws {
    let (below, reading) = Self.underABox[row]
    for fixture in ["prompt-empty", "bash-typed"] {
      let screen = ([try screenFixture(fixture)] + below).joined(separator: "\n")

      #expect(ClaudeScreen.startupReading(screen) == reading, "\(fixture) above \(below)")
    }
  }

  /// `capture-pane -J` can put a box's top rule on the box's first row. The rows keep the two apart.
  @Test(arguments: ["❯", "!"])
  func aPromptBoxIsReadFromTheRows(_ marker: String) {
    let rows = ["─ fix-cache ─", "\(marker)\u{A0}", String(repeating: "─", count: 13)].joined(separator: "\n")
    let joined = rows.replacingOccurrences(of: "─\n\(marker)", with: "─\(marker)")

    #expect(ClaudeScreen.startupReading(joined, rows: rows) == .known)
    #expect(ClaudeScreen.startupReading(rows, rows: joined) == .unknown)
    #expect(ClaudeScreen.startupReading(joined, rows: "") == .blank)
  }

  @Test(arguments: ["trust-355-plain", "servers-358-three"])
  func aDialogIsReadFromTheJoinedCapture(_ fixture: String) throws {
    let dialog = try screenFixture(fixture)

    #expect(ClaudeScreen.startupReading(dialog, rows: Self.unknownDialog) == .known)
    #expect(ClaudeScreen.startupReading(Self.unknownDialog, rows: dialog) == .unknown)
  }

  /// The prompt box reader takes a top rule that starts or ends with one rule character, so a label can fill most
  /// of a narrow pane.
  @Test(arguments: ["─ fix-cache ─", "─ fix-cache", "fix-cache ─"], ["❯", "!"])
  func aNarrowLabeledPromptBoxIsKnown(_ top: String, _ marker: String) {
    let box = [top, "\(marker)\u{A0}", String(repeating: "─", count: 13)].joined(separator: "\n")

    #expect(ClaudeScreen.startupReading(box) == .known)
    #expect(ClaudeScreen.startupReading(box + "\n" + Self.unknownDialog) == .unknown)
  }

  /// The user can paste a drawing or a divider into the box.
  @Test(arguments: [["❯\u{A0}Use this:", "  ┌─────┐"], ["❯\u{A0}fix ─── here"], ["!\u{A0}echo ─── | wc"]])
  func aDraftWithAShortRuleStaysInTheBox(_ draft: [String]) {
    let box = ([Self.rule] + draft + [Self.rule, "  ? for shortcuts"]).joined(separator: "\n")

    #expect(ClaudeScreen.startupReading(box) == .known)
    #expect(ClaudeScreen.startupReading(box + "\n" + Self.unknownDialog) == .unknown)
  }

  /// The reader of the trust dialog starts at the first rule on the screen, which here is the old box's. It reads no
  /// trust dialog there, so no card opens, and the reading sends the user to the terminal.
  @Test(arguments: [("trust-355-plain", ClaudeScreen.StartupReading.unknown), ("servers-358-three", .known)])
  func aDialogUnderAnOldPromptBoxIsKnownWhenItsReaderReadsIt(
    _ dialog: String, _ reading: ClaudeScreen.StartupReading
  ) throws {
    let screen = try screenFixture("prompt-empty") + "\n" + (try screenFixture(dialog))

    #expect(ClaudeScreen.startupReading(screen) == reading)
  }

  @Test func aPromptBoxUnderAnOldDialogIsKnown() throws {
    #expect(ClaudeScreen.startupReading(Self.unknownDialog + "\n" + (try screenFixture("prompt-empty"))) == .known)
  }

  @Test func aPromptBoxUnderAnOlderBoxIsKnown() throws {
    let screen = try screenFixture("prompt-empty") + "\n" + (try screenFixture("bash-typed"))

    #expect(ClaudeScreen.startupReading(screen) == .known)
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

extension ClaudeScreen {
  /// A screen on which no line wraps is the same in both captures.
  fileprivate static func startupReading(_ screen: String) -> StartupReading { startupReading(screen, rows: screen) }
}
