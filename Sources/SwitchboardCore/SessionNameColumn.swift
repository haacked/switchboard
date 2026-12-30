/// The name column of the `sb ls` table: one cell per session, in order, padded to one width. A session on a remote
/// host has `@<host>` after its name. A long name is cut, and the host never is.
public func sessionNameColumn(_ sessions: [SessionSummary]) -> [String] {
  let labels = sessions.map { s in
    let marker = s.host.map { " @\($0)" } ?? ""
    return oneLine(s.name, max: max(12, 28 - marker.count)) + marker
  }
  let width = max(4, labels.map(\.count).max() ?? 0)
  // `padding(toLength:)` counts UTF-16 units and also cuts, so an emoji in a name would cut the host.
  return labels.map { $0 + String(repeating: " ", count: width - $0.count) }
}
