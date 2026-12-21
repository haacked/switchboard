import SwiftUI
import SwitchboardCore

/// The cloud that marks a session on a remote host. It is crossed out while sbd's link to the host is not connected.
/// Its help names where the session runs and, while the link is down, the link's state.
struct HostBadge: View {
  let session: SessionSummary
  /// Shows where the session runs beside the cloud, as the session header does.
  var showsName = false

  struct Shown: Equatable {
    var symbol: String
    /// The workspace of the session's own devbox, or else its host.
    var place: String
    var help: String
  }

  var body: some View {
    if let shown = Self.shown(session) {
      HStack(spacing: 3) {
        Image(systemName: shown.symbol).accessibilityHidden(true)
        if showsName { Text(shown.place).lineLimit(1).truncationMode(.tail) }
      }
      .secondaryCaption()
      .help(shown.help)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(shown.help)
    }
  }

  /// What the badge shows, or nil for a session on this Mac.
  static func shown(_ session: SessionSummary) -> Shown? {
    guard let host = session.host else { return nil }
    let ran = "Runs in the cloud on " + (session.box.map { "\($0), a box of the host \(host)" } ?? host)
    let up = session.linkUp
    return Shown(
      symbol: up ? "icloud" : "icloud.slash", place: session.box ?? host,
      help: up ? ran : "\(ran). Its link is \((session.link ?? .disconnected).rawValue).")
  }
}
