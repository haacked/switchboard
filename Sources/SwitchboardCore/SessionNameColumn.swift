import Foundation

/// The name column of the `sb ls` table: one cell per session, in order, padded to one width. A session on a remote
/// host has `@<host>` after its name. A long name is cut, and the host never is.
public func sessionNameColumn(_ sessions: [SessionSummary]) -> [String] {
  let labels = sessions.map { s in
    let marker = s.host.map { " @\($0)" } ?? ""
    return oneLine(s.name, max: max(12, 28 - marker.count)) + marker
  }
  // `padding(toLength:)` counts UTF-16 units and cuts a longer label. A width in characters would let it cut the host.
  let width = max(4, labels.map(\.utf16.count).max() ?? 0)
  return labels.map { $0.padding(toLength: width, withPad: " ", startingAt: 0) }
}
