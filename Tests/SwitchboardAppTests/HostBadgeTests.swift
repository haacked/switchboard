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

  /// A claude that starts or stops on a host changes what sbd answers for the terminals.
  @Test func theTerminalTaskRunsAgainWhenClaudeStartsOnAHost() {
    var waiting = Self.onHost(.connected)
    waiting.live = false
    var started = waiting
    started.live = true

    #expect(TerminalOpen(waiting, retry: 0) != TerminalOpen(started, retry: 0))
  }

  /// The exit of a pane's ssh attaches the pane again 1.5 s later. The link can connect again before that, and the
  /// new terminals then made new panes.
  @Test func anExitedPaneAttachesAgainOnlyToTheTerminalsThatItHeld() {
    let route = SSHRoute(ssh: "/usr/bin/ssh", destination: "h", controlPath: "/p", connection: "c1")
    let exited = Terminals(tmux: "t", socket: "/s", claude: "c", shell: "s", host: "devbox", route: route)
    var reconnected = exited
    reconnected.route?.connection = "c2"
    let up = Self.onHost(.connected)

    #expect(SessionView.reattaches(exited, current: exited, session: up))
    #expect(!SessionView.reattaches(exited, current: reconnected, session: up))
    #expect(!SessionView.reattaches(exited, current: exited, session: Self.onHost(.connecting)))
    #expect(!SessionView.reattaches(exited, current: exited, session: nil))
    #expect(!SessionView.reattaches(exited, current: nil, session: up))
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
