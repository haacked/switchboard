import CryptoKit
import Foundation
import SwitchboardCore

/// How sbd finds which session on a host runs the box's `sb`. sbd can't read the peer of a connection that
/// arrives through the forward, so the box's shim proves its place. It sends a random `place` with its `cli`
/// request. While the request runs, a child of the shim carries `mark(of: place)` in its argv. sbd reads the
/// host's panes and processes, finds the one process that carries the mark, and walks its parents. Every process
/// on the host can read that argv, but only the shim knows the place. A process in another session can start a
/// child that carries a mark that it read, but that child runs below its own session's pane.
enum HostPlacement {
  static let placeHexDigits = 32

  /// Whether `text` has the form of a place: `placeHexDigits` lowercase hex digits.
  static func isPlace(_ text: String) -> Bool {
    text.utf8.count == placeHexDigits
      && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  /// The argv word that the shim's child carries for `place`.
  static func mark(of place: String) -> String {
    "sb-place-" + SHA256.hash(data: Data(place.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// The live processes of `table` whose command holds `mark(of: place)` as a word.
  static func carriers(of place: String, in table: ProcessTable) -> [ProcessRow] {
    let mark = Substring(mark(of: place))
    return table.all.filter { !$0.isZombie && (table.command(of: $0.pid) ?? "").split(separator: " ").contains(mark) }
  }

  /// The session among `sessions` whose live Claude or shell pane runs above the one process whose command holds
  /// `mark(of: place)` as a word, or nil. It is nil when no process or more than one carries the mark, when the
  /// walk up from that process doesn't reach pid 1 in the read, and when the process runs below the panes of no
  /// session or of more than one.
  static func session(place: String, in read: Service.Snapshot, sessions: [String]) -> String? {
    let table = read.processes
    let carriers = carriers(of: place, in: table)
    guard carriers.count == 1 else { return nil }
    var ancestry: Set<Int> = []
    var pid = carriers[0].pid
    while Processes.isValidPid(pid), ancestry.insert(pid).inserted, let row = table.row(pid) { pid = row.ppid }
    guard ancestry.contains(1) else { return nil }
    let inside = sessions.filter { id in
      [Pane.claude, .shell].contains { pane in
        read.panes[Service.paneName(id, pane)].map { !ancestry.isDisjoint(with: $0.livePids) } == true
      }
    }
    return inside.count == 1 ? inside[0] : nil
  }
}

/// A `cli` run of the Mac's `sb` for a host, which sbd finds by the pid of the client that connects to the host's
/// socket. sbd places the run's shim once, at the first request of the run that reads its sender.
final class HostCLIClient: @unchecked Sendable {
  let site: SiteKey
  let place: String?
  private let lock = NSLock()
  private var placed: String??

  init(site: SiteKey, place: String?) {
    self.site = site
    self.place = place
  }

  /// The session that `find` places the shim in, or nil. It keeps the first answer of `find` for the run, and
  /// another request of the run waits for that call. It keeps nothing when `find` throws, so the next request
  /// calls `find` again.
  func session(_ find: (String) throws -> String?) rethrows -> String? {
    try lock.withLock {
      if let placed { return placed }
      let found = try place.flatMap(find)
      placed = .some(found)
      return found
    }
  }
}
