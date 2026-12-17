import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let sample = Terminals(
  tmux: "/usr/bin/tmux", socket: "/tmp/sb.sock", claude: "sb-a-claude", shell: "sb-a-shell")

/// The sleeps and requests of one connection, in the order they happened.
private final class ConnectionLog: @unchecked Sendable {
  enum Entry: Equatable {
    case sleep(Duration)
    case request(String)
    case refresh(String)
  }

  private let lock = NSLock()
  private var items: [Entry] = []

  var entries: [Entry] { lock.withLock { items } }
  func append(_ entry: Entry) { lock.withLock { items.append(entry) } }

  var requests: [String] {
    entries.compactMap {
      if case .request(let id) = $0 { id } else { nil }
    }
  }

  var refreshes: [String] {
    entries.compactMap {
      if case .refresh(let id) = $0 { id } else { nil }
    }
  }
}

/// A connection whose requests answer from `answer`. A sleep returns at once unless `block` returns true.
@MainActor
private func makeConnection(
  _ log: ConnectionLog, block: @escaping @Sendable () -> Bool = { false },
  answer: @escaping @Sendable (Int) throws -> Terminals = { _ in sample }
) -> TerminalConnection {
  let count = Counter()
  return TerminalConnection(
    request: { id in
      log.append(.request(id))
      return try answer(count.increment())
    },
    refresh: { id in
      log.append(.refresh(id))
      return try answer(count.increment())
    },
    sleep: { duration in
      log.append(.sleep(duration))
      if block() { try await Task.sleep(for: .seconds(60)) }
    })
}

@MainActor
@Suite struct TerminalConnectionTests {
  @Test(arguments: [true, false]) func restsLessForALiveSessionThanForAStoppedOne(live: Bool) async {
    let log = ConnectionLog()
    let connection = makeConnection(log)

    await connection.connect("a", live: live)

    #expect(log.entries == [.sleep(live ? .milliseconds(150) : .milliseconds(800)), .request("a")])
    #expect(connection.terminals == sample)
  }

  @Test func theObserverHearsTheOpeningEachFailureAndTheArrival() async {
    let log = ConnectionLog()
    let connection = makeConnection(
      log,
      answer: { n in
        if n == 1 { throw Boom() }
        return sample
      })
    var heard: [String] = []
    let observer = TerminalConnection.Observer(
      opening: { heard.append("opening \(log.requests.count)") }, opened: { heard.append("opened") },
      failed: { heard.append("failed \(type(of: $0))") })

    await connection.connect("a", live: true, observer: observer)

    #expect(heard == ["opening 0", "failed Boom", "opened"])
  }

  @Test func cancellingDuringTheRestTellsTheObserverNothing() async {
    let log = ConnectionLog()
    let connection = makeConnection(log, block: { true })
    var heard = false
    let task = Task {
      await connection.connect("a", live: false, observer: .init(opening: { heard = true }, opened: { heard = true }))
    }
    await settle { !log.entries.isEmpty }

    task.cancel()
    await task.value

    #expect(!heard)
  }

  /// Moving through the sidebar cancels the connection of each session it passes.
  @Test(arguments: [true, false]) func cancellingDuringTheRestSendsNoRequest(live: Bool) async {
    let log = ConnectionLog()
    let connection = makeConnection(log, block: { true })
    let task = Task { await connection.connect("a", live: live) }
    await settle { !log.entries.isEmpty }

    task.cancel()
    await task.value

    #expect(log.requests.isEmpty)
    #expect(connection.terminals == nil)
  }

  @Test func cancellingDuringARetryWaitStopsTheRetries() async {
    let log = ConnectionLog()
    let connection = makeConnection(log, block: { !log.requests.isEmpty }, answer: { _ in throw Boom() })
    let task = Task { await connection.connect("a", live: true) }
    await settle { log.entries.count == 3 }

    task.cancel()
    await task.value

    #expect(log.requests.count == 1)
  }

  /// A retry waits a second and does not rest again.
  @Test(arguments: [true, false]) func retriesAFailedRequestAfterASecond(live: Bool) async {
    let log = ConnectionLog()
    let connection = makeConnection(
      log,
      answer: { n in
        if n == 1 { throw Boom() }
        return sample
      })

    await connection.connect("a", live: live)

    let rest: Duration = live ? .milliseconds(150) : .milliseconds(800)
    #expect(log.entries == [.sleep(rest), .request("a"), .sleep(.seconds(1)), .request("a")])
    #expect(connection.terminals == sample)
    #expect(connection.error == nil)
  }

  @Test func givesUpAfterTenFailedRequestsAndShowsTheError() async {
    let log = ConnectionLog()
    let connection = makeConnection(log, answer: { _ in throw Boom() })

    await connection.connect("a", live: true)

    #expect(log.requests.count == 10)
    #expect(connection.terminals == nil)
    #expect(connection.error != nil)
  }

  /// sbd refuses the terminals of a session on its own box while it checks out the branch, which can take longer
  /// than the first 10 tries.
  @Test func aSessionOnAHostWhoseLinkIsUpAsksEveryFiveSecondsAfterTenFailedRequests() async {
    let log = ConnectionLog()
    let connection = makeConnection(
      log,
      answer: { n in
        if n <= 12 { throw Boom() }
        return sample
      })
    var failures = 0

    await connection.connect("a", live: false, onHost: true, observer: .init(failed: { _ in failures += 1 }))

    #expect(log.requests.count == 13)
    #expect(
      log.entries.suffix(6) == [
        .sleep(.seconds(5)), .request("a"), .sleep(.seconds(5)), .request("a"), .sleep(.seconds(5)), .request("a"),
      ])
    #expect(connection.terminals == sample)
    #expect(connection.error == nil)
    #expect(failures == 10)
  }

  /// sbd gives up a host's checkout after 600 s. A later try would only keep the link in use, so an idle box would
  /// never stop.
  @Test func aSessionOnAHostWhoseLinkIsUpStopsAskingAfterSbdsCheckoutLimit() async {
    let log = ConnectionLog()
    let connection = makeConnection(log, answer: { _ in throw Boom() })

    await connection.connect("a", live: false, onHost: true)

    #expect(log.requests.count == 130)
    #expect(connection.error != nil)
  }

  /// An open of a session whose link is down asks sbd to start its box.
  @Test func aSessionOnAHostWhoseLinkIsDownGivesUpAfterTenFailedRequests() async {
    let log = ConnectionLog()
    let connection = makeConnection(log, answer: { _ in throw Boom() })

    await connection.connect("a", live: false, linkUp: false, onHost: true)

    #expect(log.requests.count == 10)
    #expect(connection.error != nil)
  }

  /// An open of a session whose host's link is down would start the host's stopped box.
  @Test func aDownLinkAsksNothingOnceTheTerminalsArrived() async {
    let log = ConnectionLog()
    let connection = makeConnection(log)
    await connection.connect("a", live: true)

    await connection.connect("a", live: true, linkUp: false)

    #expect(log.requests == ["a"])
    #expect(log.refreshes == [])
    #expect(connection.terminals == sample)
  }

  /// Terminals from the link's new connection replace the old ones, so the view attaches again. An open would
  /// resume a claude that the user stopped while the view showed the session.
  @Test func anUpLinkReadsTheTerminalsAgainWithoutOpeningTheSession() async {
    let reconnected = Terminals(
      tmux: "/usr/bin/tmux", socket: "/tmp/sb.sock", claude: "sb-a-claude-2", shell: "sb-a-shell")
    let log = ConnectionLog()
    let connection = makeConnection(log, answer: { n in n == 1 ? sample : reconnected })
    await connection.connect("a", live: true)
    await connection.connect("a", live: true, linkUp: false)

    await connection.connect("a", live: true)

    #expect(log.requests == ["a"])
    #expect(log.refreshes == ["a"])
    #expect(connection.terminals == reconnected)
  }

  /// The first open is what asks sbd to connect the link.
  @Test func aDownLinkStillOpensASessionWhoseTerminalsNeverArrived() async {
    let log = ConnectionLog()
    let connection = makeConnection(log)
    await connection.connect("a", live: true)

    await connection.connect("b", live: true, linkUp: false)

    #expect(log.requests == ["a", "b"])
  }

  /// An sbd from before `route` gives the host's tmux paths alone, which the panes would run on this Mac.
  @Test func terminalsOnAHostWithoutARouteShowAnErrorAndNoPanes() async {
    let old = Terminals(tmux: "/usr/bin/tmux", socket: "/home/a/.sb/tmux.sock", claude: "c", shell: "s", host: "box")
    let log = ConnectionLog()
    let connection = makeConnection(log, answer: { _ in old })
    var heard: [String] = []
    let observer = TerminalConnection.Observer(opened: { heard.append("opened") }, failed: { heard.append("\($0)") })

    await connection.connect("a", live: true, observer: observer)

    #expect(log.requests == ["a"])
    #expect(connection.terminals == nil)
    #expect(connection.error?.contains("no ssh route to box") == true)
    #expect(heard.count == 1 && heard[0].contains("no ssh route to box"))
  }

  /// The view shows the terminals that the connection holds before it shows the connection's error.
  @Test func aRefreshOnAHostWithoutARouteRemovesThePanes() async {
    let route = SSHRoute(ssh: "/usr/bin/ssh", destination: "box", controlPath: "/p", connection: "c1")
    let routed = Terminals(
      tmux: "/usr/bin/tmux", socket: "/home/a/.sb/tmux.sock", claude: "c", shell: "s", host: "box", route: route)
    let old = Terminals(
      tmux: routed.tmux, socket: routed.socket, claude: routed.claude, shell: routed.shell, host: routed.host)
    let log = ConnectionLog()
    let connection = makeConnection(log, answer: { n in n == 1 ? routed : old })
    await connection.connect("a", live: true)
    #expect(connection.terminals == routed)

    await connection.connect("a", live: true)

    #expect(log.refreshes == ["a"])
    #expect(connection.terminals == nil)
    #expect(connection.error?.contains("no ssh route to box") == true)
  }
}
