import SwitchboardCore
import Testing

@testable import SwitchboardApp

@Suite struct HostBadgeTests {
  static func onHost(_ link: LinkState?, box: String? = nil) -> SessionSummary {
    var s = needsItem("a")
    s.host = "devbox"
    s.link = link
    s.box = box
    return s
  }

  @Test func aSessionOnThisMacHasNoBadge() {
    let local = needsItem("a")

    #expect(HostBadge.help(local) == nil)
    #expect(HostBadge.place(local) == nil)
    #expect(local.linkUp)
  }

  @Test func aConnectedHostNamesTheHost() {
    let s = Self.onHost(.connected)

    #expect(HostBadge.help(s) == "Runs in the cloud on devbox")
    #expect(HostBadge.place(s) == "devbox")
    #expect(s.linkUp)
  }

  /// Every session of a perSession host has the same host, so only its box's workspace tells two sessions apart.
  @Test func aSessionWithItsOwnBoxNamesTheBox() {
    let s = Self.onHost(.connected, box: "devbox-phil-fix-cache")

    #expect(HostBadge.help(s) == "Runs in the cloud on devbox-phil-fix-cache, a box of the host devbox")
    #expect(HostBadge.place(s) == "devbox-phil-fix-cache")
  }

  /// A perSession session has no link before its box runs, which counts as down.
  @Test(arguments: [LinkState.connecting, .unreachable, .disconnected, nil])
  func aHostWhoseLinkIsDownCrossesTheCloudOut(_ link: LinkState?) throws {
    let s = Self.onHost(link)

    let help = try #require(HostBadge.help(s))
    #expect(help == "Runs in the cloud on devbox. Its link is \((link ?? .disconnected).rawValue).")
    #expect(!s.linkUp)
  }
}
