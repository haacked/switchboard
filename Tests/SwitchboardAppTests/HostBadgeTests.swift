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

    #expect(TerminalOpen(waiting, retry: 0, arrived: false) != TerminalOpen(started, retry: 0, arrived: false))
  }

  /// The live cap can keep claude from starting when the checkout ends, so `live` stays false.
  @Test func theTerminalTaskRunsAgainWhenTheReasonOfAWaitingBoxSessionChanges() {
    var creating = Self.onHost(.connected)
    creating.box = "devbox-a"
    creating.live = false
    creating.reason = "Starting devbox-a"
    var queued = creating
    queued.reason = "waits for a slot"

    #expect(TerminalOpen(creating, retry: 0, arrived: false) != TerminalOpen(queued, retry: 0, arrived: false))
  }

  /// A reason line changes often, and each run of the task asks sbd for the terminals.
  @Test func theTerminalTaskIgnoresTheReasonOfEveryOtherSession() {
    func open(_ change: (inout SessionSummary) -> Void, arrived: Bool = false) -> [TerminalOpen] {
      var s = Self.onHost(.connected)
      s.box = "devbox-a"
      s.live = false
      change(&s)
      var later = s
      later.reason = "another reason"
      return [TerminalOpen(s, retry: 0, arrived: arrived), TerminalOpen(later, retry: 0, arrived: arrived)]
    }

    let attached = open({ _ in }, arrived: true)
    let live = open { $0.live = true }
    let shared = open { $0.box = nil }
    let down = open { $0.link = .connecting }

    #expect(attached[0] == attached[1])
    #expect(live[0] == live[1])
    #expect(shared[0] == shared[1])
    #expect(down[0] == down[1])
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

    #expect(TerminalOpen(stopped, retry: 0, arrived: false) == TerminalOpen(needsItem("a"), retry: 0, arrived: false))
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
