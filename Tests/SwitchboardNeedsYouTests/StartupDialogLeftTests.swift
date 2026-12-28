import SwitchboardTestSupport
import Testing

@testable import SwitchboardCore

/// A trust or new MCP servers dialog that left the screen after an answer in the terminal (#1192).
@Suite struct StartupDialogLeftTests {
  static let trust = [
    "trust-351-home-compact", "trust-351-plain", "trust-351-settings", "trust-351-worktree", "trust-351-worktree-50",
    "trust-351-worktree-narrow", "trust-355-cut-folder", "trust-355-plain", "trust-355-subfolder",
    "trust-355-worktree", "trust-355-worktree-narrow", "trust-open",
  ]
  static let servers = [
    "servers-358-cut-name", "servers-358-narrow", "servers-358-odd-names", "servers-358-one",
    "servers-358-one-narrow", "servers-358-seven", "servers-358-short", "servers-358-three",
  ]

  /// Claude Code's dialog about bypass permissions mode shares rows with the trust dialog.
  static let bypass = """
    ────────────────────────────────────────
     WARNING: Claude Code running in Bypass Permissions mode

     ❯ No, exit
       Yes, I accept

     Enter to confirm · Esc to cancel
    """

  static let promptBox = "────────────\n❯\u{A0}\n────────────"

  func past(_ kind: Card.Kind, _ screen: String) -> Bool {
    ClaudeScreen.isPastStartupDialog(kind, screen, rows: screen)
  }

  /// A pane of any height that shows a menu row and the footer still shows a part of the dialog.
  func expectShown(_ kind: Card.Kind, _ fixture: String) throws {
    var lines = try screenFixture(fixture).split(separator: "\n", omittingEmptySubsequences: false)
    while lines.last?.allSatisfy(\.isWhitespace) == true { lines.removeLast() }
    // A narrow pane wraps the last menu row or the footer.
    let least = fixture == "servers-358-narrow" ? 4 : 3
    for height in least...lines.count {
      #expect(!past(kind, lines.suffix(height).joined(separator: "\n")), "\(fixture) in \(height) rows")
    }
  }

  @Test(arguments: trust) func aCutTrustDialogStillShows(_ fixture: String) throws {
    try expectShown(.trust, fixture)
  }

  @Test(arguments: servers) func aCutServersDialogStillShows(_ fixture: String) throws {
    try expectShown(.projectServers, fixture)
  }

  /// The pane keeps the dialog's last frame after claude exits.
  @Test func theScreenOfAnExitIsNotPastTheDialog() throws {
    #expect(!past(.trust, try screenFixture("trust-dead")))
  }

  @Test(arguments: [Card.Kind.trust, .projectServers])
  func anotherScreenIsPastTheDialog(_ kind: Card.Kind) {
    #expect(past(kind, Self.bypass))
    #expect(past(kind, Self.promptBox))
    #expect(past(kind, "Loading…"))
  }

  @Test func theOtherDialogIsPastTheDialog() throws {
    #expect(past(.trust, try screenFixture("servers-358-three")))
    #expect(past(.projectServers, try screenFixture("trust-355-plain")))
  }

  /// A conversation can quote the dialog.
  @Test func aPromptBoxBelowTheDialogsTextIsPastIt() throws {
    #expect(past(.trust, try screenFixture("trust-355-plain") + "\n" + Self.promptBox))
  }

  static func log(_ kind: Card.Kind, card: Int64 = 5) -> [Event] {
    kind == .trust
      ? trustLaunch() + [trustClosed(card, prompt: nil, left: true)]
      : serversLaunch() + [serversClosed(card, prompt: nil, left: true)]
  }

  @Test(arguments: [Card.Kind.trust, .projectServers]) func theCardLeavesWithoutAnExit(_ kind: Card.Kind) {
    let replay = SessionReplay.replaying(Self.log(kind), session: session())
    let f = replay.facts

    #expect(f.cards.isEmpty)
    #expect(!f.exitedAtTrust && !f.exitedAtServers)
    #expect(f.launchEnd == nil)
    #expect(f.promptOnItsWaySince == 1)
    #expect(f.trustLaunch == nil && f.serversLaunch == nil)
    #expect(replay.pending.isEmpty)
  }

  @Test(arguments: [Card.Kind.trust, .projectServers]) func anotherCardStays(_ kind: Card.Kind) {
    #expect(facts(Self.log(kind, card: 99)).cards.map(\.id) == [5])
  }
}
