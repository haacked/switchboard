import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let box = "devbox-phil-fix-cache"

@Suite struct HostBadgeTests {
  static func session(host: String? = "devbox", _ link: LinkState?, box: String? = nil) -> SessionSummary {
    var s = needsItem("a")
    s.host = host
    s.link = link
    s.box = box
    return s
  }

  /// A session on this Mac carries no link. The link and box values here show that only the host decides.
  @Test(arguments: [LinkState?]([nil, .connected, .unreachable]), [String?]([nil, box]))
  func aSessionOnThisMacHasNoBadge(_ link: LinkState?, _ box: String?) {
    #expect(HostBadge.shown(Self.session(host: nil, link, box: box)) == nil)
  }

  /// Every session of a perSession host has the same host. Only its box's workspace tells two sessions apart.
  @Test(
    arguments: [(String?, HostBadge.Shown)]([
      (nil, HostBadge.Shown(symbol: "icloud", place: "devbox", help: "Runs in the cloud on devbox")),
      (
        box,
        HostBadge.Shown(symbol: "icloud", place: box, help: "Runs in the cloud on \(box), a box of the host devbox")
      ),
    ]))
  func aConnectedHostShowsTheCloudAndWhereTheSessionRuns(_ box: String?, _ expected: HostBadge.Shown) {
    #expect(HostBadge.shown(Self.session(.connected, box: box)) == expected)
  }

  /// A missing link counts as down. A perSession session has no link before its box runs.
  @Test(
    arguments: [(LinkState?, String)]([
      (.connecting, "connecting"), (.unreachable, "unreachable"), (.disconnected, "disconnected"),
      (nil, "disconnected"),
    ]), [String?]([nil, box]))
  func aHostWhoseLinkIsDownCrossesTheCloudOut(_ link: (LinkState?, String), _ box: String?) {
    let shown = HostBadge.shown(Self.session(link.0, box: box))

    let ran = "Runs in the cloud on " + (box.map { "\($0), a box of the host devbox" } ?? "devbox")
    #expect(
      shown
        == HostBadge.Shown(symbol: "icloud.slash", place: box ?? "devbox", help: "\(ran). Its link is \(link.1)."))
  }
}
