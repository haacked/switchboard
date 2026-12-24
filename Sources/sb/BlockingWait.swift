import Foundation
import SwitchboardCore

/// `sb wait --block`: sets a wait whose `then` is `caller`, follows sbd's
/// events until the wait resolves, and prints the `wait-resolved` event. The
/// exit codes match `gh-events wait`: 0 when the wait resolved, 2 when the
/// timeout passed, and 3 when sbd can't be reached. sb reads only sbd's
/// socket. sbd's poller reads GitHub as it does for any open wait.
///
/// The timeout and SIGINT, SIGTERM, and SIGHUP clear the wait, so it doesn't
/// hold the session in Waiting after sb exits. A wait that resolves before
/// the clear still exits 0.
final class BlockingWait {
  static let timedOut: Int32 = 2
  static let unreachable: Int32 = 3
  /// How long sb keeps trying to reach sbd after its last answer. launchd
  /// restarts sbd, and the wait and the events persist across the restart.
  /// SB_UNREACHABLE_SECONDS lets a test shorten it.
  static let unreachableSeconds =
    ProcessInfo.processInfo.environment["SB_UNREACHABLE_SECONDS"].flatMap(TimeInterval.init) ?? 30

  enum Outcome {
    case resolved(Event)
    case cleared
  }

  /// The id of the wait, or empty until sbd sets it.
  private var waitId = ""
  /// Its session is the one the user named until sbd's answer gives its id.
  private var cursor: EventCursor
  private let signals = SignalQueue([SIGINT, SIGTERM, SIGHUP])

  init(session: String) {
    // The wait prints the event that ends it, so it reads whole events.
    cursor = EventCursor(since: nil, session: session, full: true)
  }

  private var session: String { cursor.session ?? "" }

  func run(_ args: [String: JSON], timeout: TimeInterval?) -> Never {
    let deadline = timeout.map { Date().addingTimeInterval($0) }
    do {
      // The cursor starts at the session's newest event from before the wait.
      _ = try cursor.next(limit: 1)
      var request = args
      request["then"] = .string(Wait.Then.caller.rawValue)
      let summary = try client.call(
        "wait", request, as: SessionSummary.self, timeout: SlackPoll.setTimeout(op: "wait", args: request))
      // sbd's `wait` request appends the new wait to the session's waits.
      guard let wait = summary.waits.last else { fail(APIError("sbd set no wait")) }
      waitId = wait.id
      // The id names the session after a rename. A typed name or prefix may not.
      cursor.session = summary.id
    } catch {
      fail(error)
    }
    var retry = UnreachableRetry()
    while true {
      var behind = false
      do {
        // sbd may be restarting, so a pass that can't reach it leaves the next pass to try again.
        if let page = try retry.attempt(readPage) {
          if let outcome = page.outcome { report(outcome) }
          behind = page.full
        }
      } catch {
        fail(error)
      }
      // A pass that is behind reads the next page without a pause. A pending signal wins over a passed deadline.
      let left = deadline?.timeIntervalSinceNow ?? 1
      if let code = signals.exitCode(within: behind ? 0 : max(0, min(1, left))) { cancel(exitCode: code) }
      if let deadline, Date() >= deadline { cancel(exitCode: BlockingWait.timedOut) }
    }
  }

  /// Reads one answer of the session's events after the cursor. `outcome` is how the wait ended, when the answer
  /// holds an event that ends it. `full` says that sbd may hold more events.
  private func readPage() throws -> (outcome: Outcome?, full: Bool) {
    let events = try cursor.next()
    let full = events.count >= Event.defaultLimit
    for event in events {
      if event.kind == "wait-resolved", event.data["wait"]?["id"]?.string == waitId { return (.resolved(event), full) }
      if event.kind == "wait-cleared", event.data["waits"]?.array?.contains(.string(waitId)) == true {
        return (.cleared, full)
      }
    }
    return (nil, full)
  }

  /// Reads the session's events after the cursor until it reaches the newest
  /// one or an event that ends the wait.
  private func read() throws -> Outcome? {
    while true {
      let page = try readPage()
      if page.outcome != nil || !page.full { return page.outcome }
    }
  }

  private func report(_ outcome: Outcome) -> Never {
    switch outcome {
    case .resolved(let event):
      printJSON((try? JSON(encoding: event)) ?? .null)
      exit(0)
    case .cleared:
      die("\(session)'s wait \(waitId) was cleared")
    }
  }

  /// Clears the wait and exits with `exitCode`. When the wait is already
  /// gone, it reports how it ended instead.
  private func cancel(exitCode: Int32) -> Never {
    do {
      _ = try client.call("clear-wait", ["session": .string(session), "wait": .string(waitId)])
    } catch is SbdUnreachable {
      warn("can't reach sbd to clear \(session)'s wait \(waitId)")
      exit(BlockingWait.unreachable)
    } catch {
      do {
        if let outcome = try read() { report(outcome) }
      } catch {
        warn("can't read how \(session)'s wait \(waitId) ended: \(error)")
        if error is SbdUnreachable { exit(BlockingWait.unreachable) }
      }
    }
    exit(exitCode)
  }

  /// Exits 3 when sbd can't be reached, and 1 for any other error. Once
  /// the wait is set, any error but `SbdUnreachable` clears it first, and a
  /// signal that came during the failed request sets the exit code.
  private func fail(_ error: Error) -> Never {
    let unreachable = error is SbdUnreachable
    warn("\(error)")
    if !unreachable && !waitId.isEmpty { cancel(exitCode: signals.exitCode(within: 0) ?? 1) }
    exit(unreachable ? BlockingWait.unreachable : 1)
  }
}

/// Queues signals until the caller asks for the next one. A signal then can't end sb after it reads the event that
/// ends the wait and before it prints that event.
private struct SignalQueue {
  #if os(Linux)
    private var signals = sigset_t()

    init(_ signals: [Int32]) {
      sigemptyset(&self.signals)
      for sig in signals { sigaddset(&self.signals, sig) }
      // The kernel queues a blocked signal even when the process ignores it.
      let status = pthread_sigmask(SIG_BLOCK, &self.signals, nil)
      guard status == 0 else { die("can't watch signals: \(UnixSocket.errnoText(status))") }
    }

    /// The exit code for the next signal, or nil when none arrives within the seconds.
    func exitCode(within seconds: TimeInterval) -> Int32? {
      var signals = signals
      var timeout = timespec(tv_sec: Int(seconds), tv_nsec: Int(seconds.truncatingRemainder(dividingBy: 1) * 1e9))
      let sig = sigtimedwait(&signals, nil, &timeout)
      return sig > 0 ? 128 + sig : nil
    }
  #else
    private let queue = kqueue()

    init(_ signals: [Int32]) {
      for sig in signals {
        var change = kevent(
          ident: UInt(sig), filter: Int16(EVFILT_SIGNAL), flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: nil)
        guard kevent(queue, &change, 1, nil, 0, nil) == 0 else { die("can't watch signals: \(UnixSocket.errnoText())") }
        // kqueue also reports a signal that the process ignores.
        signal(sig, SIG_IGN)
      }
    }

    /// The exit code for the next signal, or nil when none arrives within the seconds.
    func exitCode(within seconds: TimeInterval) -> Int32? {
      var timeout = timespec(tv_sec: Int(seconds), tv_nsec: Int(seconds.truncatingRemainder(dividingBy: 1) * 1e9))
      var event = kevent()
      return kevent(queue, nil, 0, &event, 1, &timeout) == 1 ? 128 + Int32(event.ident) : nil
    }
  #endif
}

/// Keeps sb trying while sbd can't be reached, for up to `BlockingWait.unreachableSeconds` after sbd's last
/// answer. launchd restarts sbd, and what sb waits for persists across the restart.
struct UnreachableRetry {
  private var lastAnswer = Date()

  /// Runs `body` and returns its result. It returns nil when sbd can't be reached and its last answer came less
  /// than `BlockingWait.unreachableSeconds` ago. It throws any other error.
  mutating func attempt<T>(_ body: () throws -> T) throws -> T? {
    do {
      let result = try body()
      lastAnswer = Date()
      return result
    } catch is SbdUnreachable where Date().timeIntervalSince(lastAnswer) < BlockingWait.unreachableSeconds {
      return nil
    }
  }
}
