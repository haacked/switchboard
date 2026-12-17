import Foundation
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

  /// sbd refuses the terminals of a session while it prepares the session's host, and answers them once it is done.
  @Test(arguments: [
    (true as Bool?, false as Bool?, true), (true, nil, true), (nil, false, false), (true, true, false),
  ])
  func theTerminalTaskRunsAgainWhenSbdFinishesTheSessionsHost(before: Bool?, after: Bool?, runsAgain: Bool) {
    var preparing = Self.onHost(.connected)
    preparing.preparing = before
    var ready = preparing
    ready.preparing = after

    #expect((TerminalOpen(preparing, retry: 0) != TerminalOpen(ready, retry: 0)) == runsAgain)
  }

  /// A session on a host without terminals: its link, sbd's `preparing`, its own box, and whether the connection's
  /// request is under way.
  struct Waiting: CustomTestStringConvertible, Sendable {
    var link: LinkState?
    var preparing = false
    var box: String?
    var asking = false
    var shows: SessionView.HostWait?

    var testDescription: String {
      "link \(link?.rawValue ?? "none")\(preparing ? ", preparing" : "")\(box.map { ", box \($0)" } ?? "")"
        + (asking ? ", asking" : "")
    }
  }

  /// A spinner says that sbd or the app works toward the terminals. Once sbd answered and the summary shows no work,
  /// as after a box creation stopped, nothing does until the link connects.
  @Test(arguments: [
    Waiting(link: .connected, shows: nil),
    Waiting(link: .connected, asking: true, shows: nil),
    Waiting(link: .connected, preparing: true, shows: .working("Preparing devbox…")),
    Waiting(link: .connected, preparing: true, asking: true, shows: .working("Preparing devbox…")),
    Waiting(link: .connected, preparing: true, box: "devbox-x", shows: .working("Preparing devbox-x…")),
    Waiting(link: .connecting, shows: .working("Connecting to devbox…")),
    Waiting(link: .connecting, preparing: true, shows: .working("Connecting to devbox…")),
    Waiting(link: .disconnected, asking: true, shows: .working("Connecting to devbox…")),
    Waiting(link: .unreachable, asking: true, shows: .working("Connecting to devbox…")),
    Waiting(link: nil, asking: true, shows: .working("Connecting to devbox…")),
    Waiting(link: .disconnected, preparing: true, shows: .working("Connecting to devbox…")),
    Waiting(link: nil, preparing: true, box: "devbox-x", shows: .working("Connecting to devbox…")),
    Waiting(link: .disconnected, shows: .idle("Not connected to devbox.")),
    Waiting(link: .disconnected, box: "devbox-x", shows: .idle("Not connected to devbox.")),
    Waiting(link: .unreachable, shows: .idle("Not connected to devbox.")),
    Waiting(link: nil, shows: .idle("Not connected to devbox.")),
  ])
  func aHostWithoutTerminalsShowsASpinnerOnlyWhileSomethingWorksTowardThem(_ row: Waiting) {
    var s = Self.onHost(row.link)
    s.preparing = row.preparing ? true : nil
    s.box = row.box

    #expect(SessionView.hostWait(s, asking: row.asking) == row.shows)
  }

  @Test(arguments: [true, false]) func aSessionOnThisMacNeverWaitsForAHost(asking: Bool) {
    #expect(SessionView.hostWait(needsItem("a"), asking: asking) == nil)
  }

  /// A read of the terminals on each start and stop of claude would take the panes away whenever one read failed.
  @Test(arguments: [LinkState.connected, nil]) func theTerminalTaskIgnoresClaudeStartingAndStopping(_ link: LinkState?)
  {
    var stopped = link == nil ? needsItem("a") : Self.onHost(link)
    stopped.live = false
    var started = stopped
    started.live = true

    #expect(TerminalOpen(stopped, retry: 0) == TerminalOpen(started, retry: 0))
  }

  @Test(arguments: [LinkState.connecting, .unreachable, .disconnected, nil])
  func theTerminalTaskRunsAgainWhenTheLinkConnects(_ down: LinkState?) {
    #expect(TerminalOpen(Self.onHost(down), retry: 0) != TerminalOpen(Self.onHost(.connected), retry: 0))
  }

  /// The lifetimes of a pane's ssh processes in order, and whether the pane attaches again after each exit.
  struct Exits: CustomTestStringConvertible, Sendable {
    var lifetimes: [TimeInterval]
    var attachesAgain: [Bool]

    var testDescription: String { "\(lifetimes)" }
  }

  /// A host whose sshd refuses each session channel ends every ssh at once while the link stays connected.
  @Test(arguments: [
    Exits(lifetimes: [0.2, 0.2, 0.2, 0.2], attachesAgain: [true, true, false, false]),
    Exits(lifetimes: [3600, 0.2, 0.2, 0.2], attachesAgain: [true, true, true, false]),
    Exits(lifetimes: [0.2, 0.2, 3600, 0.2, 0.2, 0.2], attachesAgain: [true, true, true, true, true, false]),
    Exits(lifetimes: [9.9, 10, 9.9], attachesAgain: [true, true, true]),
    Exits(lifetimes: [3600, 3600, 3600, 3600], attachesAgain: [true, true, true, true]),
  ])
  func aPaneWhoseSshKeepsExitingAtOnceStopsAttaching(_ row: Exits) {
    var tries = AttachTries()

    let attaches = row.lifetimes.map { tries.attachesAgain(after: $0) }

    #expect(attaches == row.attachesAgain)
    #expect(tries.gaveUp == (row.attachesAgain.last == false))
  }

  /// New terminals, or claude starting, let a pane that gave up attach again.
  @Test func aResetLetsAPaneThatGaveUpAttachAgain() {
    var tries = AttachTries()
    for _ in 0..<AttachTries.limit { _ = tries.attachesAgain(after: 0) }
    #expect(tries.gaveUp)

    tries.reset()
    let gaveUp = tries.gaveUp
    let attaches = tries.attachesAgain(after: 0)

    #expect(!gaveUp)
    #expect(attaches)
  }

  /// A drop pastes a path on this Mac. tmux discards input to a Claude pane whose claude does not run.
  @Test(arguments: [
    (false, Pane.claude, true, true), (false, .claude, false, false), (false, .shell, true, true),
    (false, .shell, false, true), (true, .claude, true, false), (true, .claude, false, false),
    (true, .shell, true, false), (true, .shell, false, false),
  ])
  func onlyAPaneOnThisMacTakesADrop(onHost: Bool, pane: Pane, live: Bool, accepts: Bool) {
    var s = onHost ? Self.onHost(.connected) : needsItem("a")
    s.live = live

    #expect(SessionView.acceptsDrops(s, pane) == accepts)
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

  /// A perSession session has no link before its box runs, which counts as down.
  @Test(arguments: [LinkState.connecting, .unreachable, .disconnected, nil])
  func aHostWhoseLinkIsDownCrossesTheCloudOutAndWaitsToReattach(_ link: LinkState?) throws {
    let s = Self.onHost(link)

    #expect(try #require(HostBadge.help(s)).contains("not connected"))
    #expect(!s.linkUp)
    #expect(try #require(SessionView.reconnectNote(s)).hasPrefix("Reconnecting to devbox"))
  }
}
