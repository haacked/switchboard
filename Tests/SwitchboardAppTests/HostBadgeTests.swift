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
    #expect(local.linkUp)
  }

  @Test func aConnectedHostNamesTheHost() {
    let s = Self.onHost(.connected)

    #expect(HostBadge.help(s) == "Runs in the cloud on devbox")
    #expect(s.linkUp)
  }

  /// Every session of a perSession host has the same host. Only its box's workspace tells two sessions apart.
  @Test func aSessionWithItsOwnBoxNamesTheBox() {
    let s = Self.onHost(.connected, box: "devbox-phil-fix-cache")

    #expect(HostBadge.help(s) == "Runs in the cloud on devbox-phil-fix-cache, a box of the host devbox")
  }

  /// A perSession session has no link before its box runs.
  @Test func aBoxThatHasNoLinkYetNamesTheBoxAndTheLink() {
    let s = Self.onHost(nil, box: "devbox-phil-fix-cache")

    #expect(
      HostBadge.help(s)
        == "Runs in the cloud on devbox-phil-fix-cache, a box of the host devbox. Its link is disconnected.")
    #expect(!s.linkUp)
  }

  /// A missing link counts as down.
  @Test(
    arguments: [(LinkState?, String)]([
      (.connecting, "connecting"), (.unreachable, "unreachable"), (.disconnected, "disconnected"),
      (nil, "disconnected"),
    ]))
  func aHostWhoseLinkIsDownCrossesTheCloudOut(_ link: LinkState?, _ shown: String) {
    let s = Self.onHost(link)

    #expect(HostBadge.help(s) == "Runs in the cloud on devbox. Its link is \(shown).")
    #expect(!s.linkUp)
  }
}
