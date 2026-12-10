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

  /// A perSession session has no link before its box runs, which counts as down.
  @Test(arguments: [LinkState.connecting, .unreachable, .disconnected, nil])
  func aHostWhoseLinkIsDownCrossesTheCloudOutAndWaitsToReattach(_ link: LinkState?) throws {
    let s = Self.onHost(link)

    #expect(try #require(HostBadge.help(s)).contains("not connected"))
    #expect(!s.linkUp)
    #expect(try #require(SessionView.reconnectNote(s)).hasPrefix("Reconnecting to devbox"))
  }
}
