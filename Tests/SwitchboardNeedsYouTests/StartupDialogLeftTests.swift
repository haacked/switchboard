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

  /// The other dialogs hold words of the trust and the servers dialog.
  static let others = [
    bypass, "Loading…", "Choose plugins\n\n❯ Enable selected plugins\n  Not now\n\nenter to confirm · esc to close",
    "Add a new MCP server?\n\nMCP servers may execute code\n\n❯ Use this MCP server\n  Not now\n\nesc to close",
    "Do you trust this folder?\n\n❯ Yes, I trust this folder\n  Ask later\n\nenter to confirm · esc to cancel",
    "Choose plugins\n\n❯ Edit\n  Not now\n\nPress Ctrl-C again to exit",
    "Choose plugins\n\n❯ Never enable selected\n\nspace to select · esc to reject all",
    "Choose plugins\n\n❯ Never enable selected\n\nPress Ctrl-C again to exit",
    "❯ Exit", "2. Exit", "❯ 2. Exit", "❯ Cancel", "❯ Reject all",
    "Choose a folder\n\n❯ Yes, I trust this folder now\n\nenter to confirm · esc to cancel",
    "Choose a folder\n\n❯ Say Yes, I trust this folder\n\nenter to confirm · esc to cancel",
  ]

  static let dialogs: [(Card.Kind, String)] = [(.trust, "trust-355-plain"), (.projectServers, "servers-358-three")]

  /// A pane of any height still shows an end of the dialog.
  func expectShown(_ kind: Card.Kind, _ fixture: String, footer: [String]? = nil) throws {
    var lines = try screenFixture(fixture).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    while lines.last?.allSatisfy(\.isWhitespace) == true { lines.removeLast() }
    if let footer { lines[(lines.count - 1)...] = footer[...] }
    for height in 1...lines.count {
      #expect(!past(kind, lines.suffix(height).joined(separator: "\n")), "\(fixture) in \(height) rows")
    }
  }

  @Test(arguments: trust) func aCutTrustDialogStillShows(_ fixture: String) throws {
    try expectShown(.trust, fixture)
  }

  @Test(arguments: servers) func aCutServersDialogStillShows(_ fixture: String) throws {
    try expectShown(.projectServers, fixture)
  }

  @Test(arguments: [Card.Kind.trust, .projectServers], others + [promptBox])
  func anotherScreenIsPastTheDialog(_ kind: Card.Kind, _ screen: String) {
    #expect(past(kind, screen))
  }

  /// tmux captures the joined screen before the rows, and claude can redraw between the two.
  @Test(arguments: dialogs, ["", "Loading…", promptBox])
  func aDialogInEitherCaptureStillShows(_ dialog: (Card.Kind, String), _ redraw: String) throws {
    let (kind, fixture) = dialog
    let screen = try screenFixture(fixture)

    #expect(!ClaudeScreen.isPastStartupDialog(kind, redraw, rows: screen))
    #expect(!ClaudeScreen.isPastStartupDialog(kind, screen, rows: redraw))
  }

  /// claude exits at the next Ctrl-C or Ctrl-D, and the launch's prompt must then go back to the queue.
  @Test(
    arguments: dialogs,
    [[" Press Ctrl-C again to exit"], [" Press Ctrl-C again to", " exit"], [" Press Ctrl-D again to exit"]])
  func aDialogWhoseFooterAsksForASecondKeyStillShows(_ dialog: (Card.Kind, String), _ hint: [String]) throws {
    try expectShown(dialog.0, dialog.1, footer: hint)
  }

  /// Such a pane can show the end of the dialog's hint, so it doesn't close the card.
  @Test(arguments: [Card.Kind.trust, .projectServers]) func aPaneThatShowsOnlyExitKeepsTheCard(_ kind: Card.Kind) {
    #expect(!past(kind, "exit"))
  }

  /// sbd's reader would open the card again for these screens, so closing it would only replace it.
  @Test func aScreenThatOpensTheCardKeepsIt() throws {
    let trust = try screenFixture("trust-355-plain") + "\n" + Self.bypass
    let servers = "Choose plugins for MCP servers\n ❯ Install now\n   Not now\n enter to confirm · esc to reject"

    #expect(ClaudeScreen.dialog(trust).flatMap(ClaudeScreen.trustDialog) != nil)
    #expect(!past(.trust, trust))
    #expect(ClaudeScreen.serversDialog(servers) != nil)
    #expect(!past(.projectServers, servers))
  }

  /// The trust dialog has the same footer, so a pane that shows nothing else can't tell the two apart.
  @Test func theFooterAloneOfADialogWithTheSameFooterStillShows() {
    #expect(!past(.trust, " Enter to confirm · Esc to cancel"))
    #expect(past(.projectServers, " Enter to confirm · Esc to cancel"))
  }

  /// The caller leaves out blank rows only.
  @Test func aBlankJoinedCaptureHidesNoDialog() {
    #expect(ClaudeScreen.isPastStartupDialog(.trust, "", rows: "Loading…"))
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
