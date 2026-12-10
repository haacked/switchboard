import SwiftUI
import SwitchboardCore

/// The cloud that marks a session on a remote host. It is crossed out while sbd's link to the host is not connected,
/// and the session's reason says why.
struct HostBadge: View {
  let session: SessionSummary
  /// Shows the host's name beside the cloud, as the session header does.
  var showsName = false

  var body: some View {
    if let host = session.host, let help = Self.help(session) {
      HStack(spacing: 3) {
        Image(systemName: session.linkUp ? "icloud" : "icloud.slash").accessibilityHidden(true)
        if showsName { Text(host).lineLimit(1).truncationMode(.tail) }
      }
      .foregroundStyle(.secondary)
      .help(help)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(help)
    }
  }

  /// The badge's help, or nil for a session on this Mac.
  static func help(_ session: SessionSummary) -> String? {
    guard let host = session.host else { return nil }
    if session.linkUp { return "Runs on \(host)" }
    return "Runs on \(host), which is not connected: its link is \((session.link ?? .disconnected).rawValue)"
  }
}
