import SwiftUI
import SwitchboardCore

/// The cloud that marks a session on a remote host. It is crossed out while sbd's link to the host is not connected,
/// and the session's reason says why. Its help names where the session runs.
struct HostBadge: View {
  let session: SessionSummary
  /// Shows where the session runs beside the cloud, as the session header does.
  var showsName = false

  var body: some View {
    if let help = Self.help(session), let place = Self.place(session) {
      HStack(spacing: 3) {
        Image(systemName: session.linkUp ? "icloud" : "icloud.slash").accessibilityHidden(true)
        if showsName { Text(place).lineLimit(1).truncationMode(.tail) }
      }
      .foregroundStyle(.secondary)
      .help(help)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(help)
    }
  }

  /// The workspace of the session's own devbox, or else its host. Nil for a session on this Mac.
  static func place(_ session: SessionSummary) -> String? { session.box ?? session.host }

  /// The badge's help, or nil for a session on this Mac.
  static func help(_ session: SessionSummary) -> String? {
    guard let host = session.host else { return nil }
    let place = session.box.map { "\($0), a box of the host \(host)" } ?? host
    if session.linkUp { return "Runs in the cloud on \(place)" }
    return "Runs in the cloud on \(place). Its link is \((session.link ?? .disconnected).rawValue)."
  }
}
