import SwiftUI
import SwitchboardCore

/// The cloud that marks a session on a remote host. It is crossed out while sbd's link to the host is not connected.
/// Its help names where the session runs and, while the link is down, the link's state.
struct HostBadge: View {
  let session: SessionSummary
  /// Shows where the session runs beside the cloud, as the session header does: the workspace of the session's own
  /// devbox, or else its host.
  var showsName = false

  var body: some View {
    if let host = session.host {
      let help = Self.help(session, host: host)
      HStack(spacing: 3) {
        Image(systemName: session.linkUp ? "icloud" : "icloud.slash").accessibilityHidden(true)
        if showsName { Text(session.box ?? host).lineLimit(1).truncationMode(.tail) }
      }
      .secondaryCaption()
      .help(help)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(help)
    }
  }

  /// The badge's help, or nil for a session on this Mac.
  static func help(_ session: SessionSummary) -> String? { session.host.map { help(session, host: $0) } }

  private static func help(_ session: SessionSummary, host: String) -> String {
    let place = session.box.map { "\($0), a box of the host \(host)" } ?? host
    if session.linkUp { return "Runs in the cloud on \(place)" }
    return "Runs in the cloud on \(place). Its link is \((session.link ?? .disconnected).rawValue)."
  }
}
