import SwitchboardCore
import Testing

@testable import SwitchboardApp

@Suite struct HostBadgeTests {
  static func onHost(_ link: LinkState?) -> SessionSummary {
    var s = needsItem("a")
    s.host = "devbox"
    s.link = link
    return s
  }

  @Test func aSessionOnThisMacHasNoBadgeAndAlwaysAttaches() {
    let local = needsItem("a")

    #expect(HostBadge.help(local) == nil)
    #expect(local.linkUp)
    #expect(SessionView.reconnectNote(local) == nil)
  }

  @Test func aConnectedHostNamesTheHostAndAttaches() {
    let s = Self.onHost(.connected)

    #expect(HostBadge.help(s) == "Runs on devbox")
    #expect(s.linkUp)
    #expect(SessionView.reconnectNote(s) == nil)
  }

  /// sbd refuses the terminals of a session on a perSession host while it checks out the branch, with the link
  /// already connected. The connection gives up after 10 tries, and claude starts later.
  @Test func theTerminalTaskRunsAgainWhenClaudeStartsOnAHost() {
    var waiting = Self.onHost(.connected)
    waiting.live = false
    var started = waiting
    started.live = true

    #expect(TerminalOpen(waiting, retry: 0) != TerminalOpen(started, retry: 0))
  }

  @Test func theTerminalTaskOfASessionOnThisMacIgnoresClaudeStarting() {
    var stopped = needsItem("a")
    stopped.live = false

    #expect(TerminalOpen(stopped, retry: 0) == TerminalOpen(needsItem("a"), retry: 0))
  }

  /// A perSession session has no link before its box runs, which counts as down.
  @Test(arguments: [LinkState.connecting, .unreachable, .disconnected, nil])
  func aHostWhoseLinkIsDownCrossesTheCloudOutAndWaitsToReattach(_ link: LinkState?) throws {
    let s = Self.onHost(link)

    #expect(try #require(HostBadge.help(s)).contains("not connected"))
    #expect(!s.linkUp)
    #expect(try #require(SessionView.reconnectNote(s)).hasPrefix("Reconnecting to devbox"))
  }
}
