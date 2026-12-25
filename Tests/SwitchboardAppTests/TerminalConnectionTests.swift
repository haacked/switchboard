import Foundation
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

private let sample = Terminals(
  tmux: "/usr/bin/tmux", socket: "/tmp/sb.sock", claude: "sb-a-claude", shell: "sb-a-shell")

/// What `Client` throws while sbd restarts.
private let restarting = SbdUnreachable(description: "can't reach sbd")

/// The sleeps and requests of one connection, in the order they happened.
final class ConnectionLog: @unchecked Sendable {
  enum Entry: Equatable, Sendable {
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
        if n == 1 { throw restarting }
        return sample
      })
    var heard: [String] = []
    let observer = TerminalConnection.Observer(
      opening: { heard.append("opening \(log.requests.count)") }, opened: { heard.append("opened") },
      failed: { heard.append("failed \(type(of: $0))") })

    await connection.connect("a", live: true, observer: observer)

    #expect(heard == ["opening 0", "failed SbdUnreachable", "opened"])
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

  /// The panes end with the worktree, and a resume starts claude itself.
  @Test func terminalsThatWentWithTheWorktreeAreReadAgainWithoutAnOpen() async {
    let log = ConnectionLog()
    let connection = makeConnection(log)
    await connection.connect("a", live: true)

    connection.dropTerminals()
    #expect(connection.terminals == nil)
    await connection.connect("a", live: true)

    #expect(connection.terminals == sample)
    #expect(log.entries.suffix(1) == [.refresh("a")])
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
    let connection = makeConnection(log, block: { !log.requests.isEmpty }, answer: { _ in throw restarting })
    let task = Task { await connection.connect("a", live: true) }
    await settle { log.entries.count == 3 }

    task.cancel()
    await task.value

    #expect(log.requests.count == 1)
  }

  /// A retry waits a second and does not rest again.
  @Test(arguments: [true, false]) func asksAgainAfterASecondWhenSbdDidNotAnswer(live: Bool) async {
    let log = ConnectionLog()
    let connection = makeConnection(
      log,
      answer: { n in
        if n == 1 { throw restarting }
        return sample
      })

    await connection.connect("a", live: live)

    let rest: Duration = live ? .milliseconds(150) : .milliseconds(800)
    #expect(log.entries == [.sleep(rest), .request("a"), .sleep(.seconds(1)), .request("a")])
    #expect(connection.terminals == sample)
    #expect(connection.error == nil)
  }

  @Test func givesUpAfterTenRequestsThatSbdDidNotAnswerAndShowsTheError() async {
    let log = ConnectionLog()
    let connection = makeConnection(log, answer: { _ in throw restarting })

    await connection.connect("a", live: true)

    #expect(log.requests.count == 10)
    #expect(log.entries.count == 20)
    #expect(connection.terminals == nil)
    #expect(connection.error != nil)
  }

  /// One request to sbd of the connection's second `connect`, after a first one that got `first`.
  struct Again: CustomTestStringConvertible, Sendable {
    enum Answer: Sendable { case terminals, refusal, unreachable }
    var first: Answer
    /// Whether the second connect names the session of the first.
    var sameSession = true
    var linkUp: Bool
    /// What the second connect sends: an open, a read of the terminals, or nothing.
    var sends: ConnectionLog.Entry?

    var testDescription: String {
      "after \(first), \(sameSession ? "the same" : "another") session, link \(linkUp ? "up" : "down")"
    }
  }

  /// An open of a session whose link is down resets the schedule of its box's start, so only an open that sbd
  /// did not answer goes out again there. An open of a session whose terminals arrived would resume a claude that
  /// the user stopped.
  @Test(arguments: [
    Again(first: .terminals, linkUp: true, sends: .refresh("a")),
    Again(first: .terminals, linkUp: false, sends: nil),
    Again(first: .refusal, linkUp: true, sends: .request("a")),
    Again(first: .refusal, linkUp: false, sends: nil),
    Again(first: .unreachable, linkUp: true, sends: .request("a")),
    Again(first: .unreachable, linkUp: false, sends: .request("a")),
    Again(first: .terminals, sameSession: false, linkUp: false, sends: .request("b")),
    Again(first: .refusal, sameSession: false, linkUp: false, sends: .request("b")),
  ])
  func aLaterConnectOpensReadsOrAsksNothing(_ row: Again) async {
    let log = ConnectionLog()
    let first = row.first
    let tries = TerminalConnection.quickTries
    let connection = makeConnection(
      log,
      answer: { n in
        guard n <= tries else { return sample }
        switch first {
        case .terminals: return sample
        case .refusal: throw Boom()
        case .unreachable: throw restarting
        }
      })
    await connection.connect("a", live: true, linkUp: false)
    let before = log.entries.count

    await connection.connect(row.sameSession ? "a" : "b", live: true, linkUp: row.linkUp)

    let sent = log.entries.dropFirst(before).filter {
      if case .sleep = $0 { false } else { true }
    }
    #expect(sent == (row.sends.map { [$0] } ?? []))
  }

  @Test func pressingTryAgainRunsTheTerminalTaskAgain() throws {
    let ui = SessionViewState()
    let session = needsItem("a")
    let before = TerminalOpen(session, retry: ui.terminalRetry)
    let view = HostedView(TerminalErrorView(error: "the pane read failed", ui: ui))

    let button = try #require(view.elements.first { $0.label == "Try Again" })
    button.press()

    #expect(TerminalOpen(session, retry: ui.terminalRetry) != before)
  }

  /// Try Again runs `connect` again with the same arguments. A session whose terminals arrived earlier gets a read,
  /// because an open would resume a claude that the user stopped.
  @Test(arguments: [true, false]) func tryingAgainAfterAnErrorBringsTheTerminals(arrivedBefore: Bool) async {
    let log = ConnectionLog()
    let failing = arrivedBefore ? 2 : 1
    let connection = makeConnection(log, answer: { n in if n == failing { throw Boom() } else { return sample } })
    for _ in 1...failing { await connection.connect("a", live: true) }
    #expect(connection.terminals == nil)
    #expect(connection.error != nil)
    let before = log.entries.count

    await connection.connect("a", live: true)

    #expect(log.entries.dropFirst(before).last == (arrivedBefore ? .refresh("a") : .request("a")))
    #expect(connection.terminals == sample)
    #expect(connection.error == nil)
  }

  /// The first open of a session that sbd refused goes out again when the user shows the session again after
  /// another one.
  @Test func showingARefusedSessionAgainAfterAnotherOpensIt() async {
    let log = ConnectionLog()
    let connection = makeConnection(log, answer: { _ in throw Boom() })
    await connection.connect("a", live: true, linkUp: false)
    await connection.connect("b", live: true, linkUp: false)

    await connection.connect("a", live: true, linkUp: false)

    #expect(log.requests == ["a", "b", "a"])
  }

  /// sbd's answer to one request of a connection that holds terminals or none.
  struct Answered: CustomTestStringConvertible, Sendable {
    enum Answer: Sendable { case terminals, noRoute, refusal, unreachable, timeout }
    var answer: Answer
    /// Whether an earlier answer gave terminals, which makes this request a read.
    var shown: Bool
    var keepsTerminals: Bool
    var showsError: Bool
    var requests = 1

    var testDescription: String { "\(answer) \(shown ? "after terminals" : "first")" }
  }

  /// The view shows the terminals that the connection holds before it shows the connection's error, so an error
  /// from sbd removes them. sbd answers a request once, so the connection asks once.
  @Test(arguments: [
    Answered(answer: .terminals, shown: false, keepsTerminals: true, showsError: false),
    Answered(answer: .terminals, shown: true, keepsTerminals: true, showsError: false),
    Answered(answer: .refusal, shown: false, keepsTerminals: false, showsError: true),
    Answered(answer: .refusal, shown: true, keepsTerminals: false, showsError: true),
    Answered(answer: .noRoute, shown: false, keepsTerminals: false, showsError: true),
    Answered(answer: .noRoute, shown: true, keepsTerminals: false, showsError: true),
    Answered(answer: .unreachable, shown: false, keepsTerminals: false, showsError: true, requests: 10),
    Answered(answer: .unreachable, shown: true, keepsTerminals: true, showsError: true, requests: 10),
    Answered(answer: .timeout, shown: false, keepsTerminals: false, showsError: true, requests: 10),
    Answered(answer: .timeout, shown: true, keepsTerminals: true, showsError: true, requests: 10),
  ])
  func sbdsAnswerEndsTheTriesAndItsErrorRemovesThePanes(_ row: Answered) async {
    let route = SSHRoute(ssh: "/usr/bin/ssh", destination: "box", controlPath: "/p", connection: "c1")
    let routed = Terminals(
      tmux: "/usr/bin/tmux", socket: "/home/a/.sb/tmux.sock", claude: "c", shell: "s", host: "box", route: route)
    let unrouted = Terminals(
      tmux: routed.tmux, socket: routed.socket, claude: routed.claude, shell: routed.shell, host: routed.host)
    let log = ConnectionLog()
    let shown = row.shown
    let answer = row.answer
    let connection = makeConnection(
      log,
      answer: { n in
        if shown && n == 1 { return routed }
        switch answer {
        case .terminals: return routed
        case .noRoute: return unrouted
        case .refusal: throw Refusal(description: "the folder is gone")
        case .unreachable: throw restarting
        case .timeout: throw SbdUnanswered(description: "sbd did not answer in time")
        }
      })
    if shown { await connection.connect("a", live: true) }
    let before = log.requests.count + log.refreshes.count
    var failures = 0

    await connection.connect("a", live: true, observer: .init(failed: { _ in failures += 1 }))

    #expect(log.requests.count + log.refreshes.count - before == row.requests)
    #expect((connection.terminals != nil) == row.keepsTerminals)
    #expect((connection.error != nil) == row.showsError)
    #expect(failures == (row.showsError ? row.requests : 0))
    if row.answer == .noRoute { #expect(connection.error?.contains("no ssh route to box") == true) }
  }

  /// A later connect of a session that sbd answered with an error.
  struct Outdated: CustomTestStringConvertible, Sendable {
    /// Whether terminals arrived before the error, which makes the failed request a read.
    var shown: Bool
    var linkUp: Bool
    var keepsError: Bool

    var testDescription: String { "\(shown ? "a failed read" : "a refused open"), then link \(linkUp ? "up" : "down")" }
  }

  /// The task runs again when the session's summary changed. With the link down, the connection can't ask sbd what
  /// the change did to its error, as after a box creation stopped, so the error goes.
  @Test(arguments: [
    Outdated(shown: false, linkUp: false, keepsError: false),
    Outdated(shown: true, linkUp: false, keepsError: false),
    Outdated(shown: false, linkUp: true, keepsError: true),
    Outdated(shown: true, linkUp: true, keepsError: true),
  ])
  func aDownLinkDropsTheErrorThatSbdAnsweredBefore(_ row: Outdated) async {
    let log = ConnectionLog()
    let shown = row.shown
    let connection = makeConnection(
      log,
      answer: { n in
        if shown && n == 1 { return sample }
        throw Refusal(description: "sbd is creating devbox-x")
      })
    if shown { await connection.connect("a", live: true) }
    await connection.connect("a", live: true)
    let before = connection.error
    let sent = log.requests.count + log.refreshes.count

    await connection.connect("a", live: true, linkUp: row.linkUp)

    #expect(before == "sbd is creating devbox-x")
    #expect((connection.error != nil) == row.keepsError)
    #expect(log.requests.count + log.refreshes.count - sent == (row.linkUp ? 1 : 0))
    #expect(!connection.asking)
  }

  /// The connect that follows one whose terminals arrived, by the summary's `preparing` at each.
  struct AfterPreparing: CustomTestStringConvertible, Sendable {
    var first: Bool
    var second: Bool
    var sameSession = true
    var sends: ConnectionLog.Entry?

    var testDescription: String {
      "preparing \(first), then \(second) for \(sameSession ? "the same" : "another") session"
    }
  }

  /// The task runs again when `preparing` ends. sbd answered the terminals after it prepared the host, so another
  /// read could only fail and take them away.
  @Test(arguments: [
    AfterPreparing(first: true, second: false, sends: nil),
    AfterPreparing(first: true, second: true, sends: .refresh("a")),
    AfterPreparing(first: false, second: false, sends: .refresh("a")),
    AfterPreparing(first: false, second: true, sends: .refresh("a")),
    AfterPreparing(first: true, second: false, sameSession: false, sends: .request("b")),
  ])
  func theEndOfPreparingAsksNothingOnceTheTerminalsArrived(_ row: AfterPreparing) async {
    let log = ConnectionLog()
    let connection = makeConnection(log)
    await connection.connect("a", live: true, preparing: row.first)
    let before = log.entries.count

    await connection.connect(row.sameSession ? "a" : "b", live: true, preparing: row.second)

    let sent = log.entries.dropFirst(before).filter {
      if case .sleep = $0 { false } else { true }
    }
    #expect(sent == (row.sends.map { [$0] } ?? []))
    #expect(connection.terminals == sample)
  }

  /// Only the run that follows the end of `preparing` asks nothing. A lost ssh connection later reads again.
  @Test func aRunAfterTheSkippedOneReadsTheTerminals() async {
    let log = ConnectionLog()
    let connection = makeConnection(log)
    await connection.connect("a", live: true, preparing: true)
    await connection.connect("a", live: true)

    await connection.connect("a", live: true)

    #expect(log.requests == ["a"])
    #expect(log.refreshes == ["a"])
  }

  /// A cancelled run got no terminals, so the run after the end of `preparing` asks.
  @Test func theEndOfPreparingAsksWhenTheRunBeforeItWasCancelled() async {
    let log = ConnectionLog()
    let connection = makeConnection(log, block: { log.requests.isEmpty })
    let task = Task { await connection.connect("a", live: true, preparing: true) }
    await settle { !log.entries.isEmpty }
    task.cancel()
    await task.value
    log.append(.request("cancelled"))

    await connection.connect("a", live: true)

    #expect(log.requests == ["cancelled", "a"])
    #expect(connection.terminals == sample)
  }

  /// sbd answered the error for a state that the summary has left, so the next run shows none until its answer.
  @Test func aRunDropsTheErrorOfTheRunBeforeIt() async {
    let log = ConnectionLog()
    let connection = makeConnection(
      log, block: { log.requests.count == 1 }, answer: { _ in throw Refusal(description: "the reconcile failed") })
    await connection.connect("a", live: true, preparing: true)
    let before = connection.error
    let task = Task { await connection.connect("a", live: true) }
    await settle { connection.asking }
    let during = connection.error

    task.cancel()
    await task.value

    #expect(before == "the reconcile failed")
    #expect(during == nil)
  }

  /// The view shows a spinner for a down link only while a request is under way.
  @Test func askingLastsFromTheRestToTheAnswer() async {
    let log = ConnectionLog()
    let connection = makeConnection(log, block: { true })
    let before = connection.asking
    let task = Task { await connection.connect("a", live: true, linkUp: false) }
    await settle { !log.entries.isEmpty }
    let during = connection.asking

    task.cancel()
    await task.value

    #expect(!before)
    #expect(during)
    #expect(!connection.asking)
  }

  /// A cancelled run ends when its request answers. The run that replaced it is still under way then.
  @Test func askingOutlastsACancelledRunWhileTheNextOneRuns() async {
    let log = ConnectionLog()
    let answer = DispatchSemaphore(value: 0)
    let sleeps = Counter()
    let connection = TerminalConnection(
      request: { id in
        log.append(.request(id))
        answer.wait()
        return sample
      },
      refresh: { _ in sample },
      sleep: { _ in if sleeps.increment() > 1 { try await Task.sleep(for: .seconds(60)) } })
    let first = Task { await connection.connect("a", live: true) }
    await settle { log.requests == ["a"] }
    first.cancel()
    let second = Task { await connection.connect("b", live: true) }
    await settle { sleeps.value == 2 }

    answer.signal()
    await first.value
    let afterFirst = connection.asking
    second.cancel()
    await second.value

    #expect(afterFirst)
    #expect(log.requests == ["a"])
    #expect(!connection.asking)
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
}
