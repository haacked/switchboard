import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let mini = SiteKey.host("mini")

/// The clock of the first event of each spool, an hour ago.
private let startNs = UInt64(Date().timeIntervalSince1970 - 3_600) * 1_000_000_000

/// Event `n` of a spool. The numbers leave room for an event between two lines.
private func eventId(_ n: Int) -> String { String(format: "%020llu-4242-abcd", startNs + UInt64(n) * 1_000_000) }

private func payload(_ n: Int, kind: String = "Notification", _ extra: [String: JSON] = [:]) -> JSON {
  .object(["hook_event_name": .string(kind), "n": .number(Double(n))].merging(extra) { $1 })
}

private func line(_ n: Int, session: String = "s1", _ payload: JSON? = nil) -> Data {
  let fields: JSON = [
    "v": 1, "id": .string(eventId(n)), "session": .string(session),
    "payload": payload ?? SwitchboardServiceTests.payload(n),
  ]
  return Data((fields.text + "\n").utf8)
}

/// Runs `body` on the state queue again and again until it returns true or `stop` is called. The queue runs its blocks in
/// order, so `body` runs between two blocks of any other work that takes the queue several times.
private final class Probe: @unchecked Sendable {
  private let service: Service
  private let body: () -> Bool
  /// Used only on the state queue.
  private var stopped = false

  init(_ service: Service, _ body: @escaping () -> Bool) {
    self.service = service
    self.body = body
    next()
  }

  private func next() {
    service.queue.async { [self] in
      guard !stopped, !body() else { return }
      next()
    }
  }

  func stop() { service.queue.sync { stopped = true } }
}

/// A reconcile that records the spool of the host mini, whose sessions are `s1` and `s2`.
@Suite struct SpoolRecordingTests {
  private static let count = 600
  /// Every tenth number, so a test can put an event between two lines.
  private static let numbers = (1...count).map { $0 * 10 }

  /// Reconciles `spool` and calls `middle` once on the state queue, when sbd recorded some of the events of `s1` and not
  /// all of `count`. It returns whether it called `middle`.
  private func record(
    _ spool: Data, config: [String: JSON] = [:], middle: @escaping (Service) -> Void = { _ in },
    after: (Service) throws -> Void
  ) throws -> Bool {
    var reached = false
    let config = config.merging(["sessionNames": ["enabled": false]]) { $1 }
    try withReadyService(config: config) { _, service, facts in
      let folder = URL(fileURLWithPath: facts.folder)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try spool.write(to: folder.appendingPathComponent("spool.jsonl"))
      service.queue.sync {
        service.hostEventWindowMs = 1
        for id in ["s1", "s2"] { service.entries[id] = Service.Entry(session: remoteSession(id)) }
      }
      let site = try #require(service.sites.site(mini))
      let probe = Probe(service) {
        guard let recorded = service.entries["s1"]?.events, recorded >= 50, recorded < Self.count else { return false }
        reached = true
        middle(service)
        return true
      }
      // The cut fails when `middle` drops the link. The lines are recorded by then.
      try #require(service.sites.queue(mini)).sync { try? service.reconcileSpool(mini, site, facts) }
      probe.stop()
      try after(service)
    }
    return reached
  }

  /// The numbers of the events that sbd recorded, in the order of the log.
  private func recorded(_ service: Service, _ session: String = "s1") throws -> [Int] {
    try service.queue.sync { try service.store.events(session: session) }.compactMap { $0.data["n"]?.int }
  }

  private func spool(_ numbers: [Int] = numbers, session: String = "s1") -> Data {
    numbers.reduce(into: Data()) { $0 += line($1, session: session) }
  }

  @Test(.timeLimit(.minutes(1)))
  func otherWorkRunsWhileSbdRecordsALargeSpool() throws {
    // Two shims can append their lines in another order than their ids.
    let ranBetweenLines = try record(
      spool(Self.numbers.reversed()),
      after: { service in
        let events = try recorded(service)
        #expect(events == Self.numbers)
      })

    #expect(ranBetweenLines, "the state queue ran nothing else until the whole spool was recorded")
  }

  /// The link drops after sbd read the spool, so the hooks that arrived on it don't wait for a reconcile.
  @Test(.timeLimit(.minutes(1)), arguments: ["Notification", "PermissionRequest"])
  func aHookThatArrivesInTheMiddleIsRecordedInTheOrderOfItsId(kind: String) throws {
    let hooks = DispatchGroup()
    // One goes between two lines that are still to come, and one goes behind the spool. sbd applies a hook that waits
    // for an answer at once, so nothing can put it between two lines.
    let numbers = kind == "Notification" ? [Self.numbers[Self.count - 2] + 5, 100_000] : [100_000]
    let ran = try record(
      spool(),
      middle: { service in
        DispatchQueue.global().async(group: hooks) {
          service.sites.link(mini)?.disconnect()
          let recording = service.queue.sync { service.siteStates[mini]?.recordsSpool == true }
          #expect(recording, "the recording ended before the hooks arrived")
          for n in numbers {
            let args: JSON = [
              "session": "s1", "id": .string(eventId(n)),
              "payload": payload(n, kind: kind, ["tool_name": "Bash", "tool_input": ["command": "ls"]]),
            ]
            do {
              _ = try onLargeStack { try service.handleHostHook(args, from: mini, hookGone: { true }) }
            } catch { Issue.record("\(n): \(error)") }
          }
        }
      },
      after: { service in
        #expect(hooks.wait(timeout: .now() + 20) == .success)
        let all = (Self.numbers + numbers).sorted()
        let arrived = waitUntil(seconds: 10) { (try? recorded(service))?.count == all.count }
        #expect(arrived)
        let events = try recorded(service)
        #expect(events == all)
      })

    #expect(ran)
  }

  /// A `link_down` would move the times of the lines behind it to now.
  @Test(.timeLimit(.minutes(1)))
  func aTickInTheMiddleRecordsNoLinkDown() throws {
    let start = line(1, payload(1, kind: "SessionStart", ["source": "startup", "session_id": "u-s1"]))
    let ran = try record(
      start + spool(),
      middle: { service in
        #expect(service.entries["s1"].map(service.mayRunClaude) == true)
        service.superviseSites(now: nowMs())
      },
      after: { service in
        let kinds = try service.queue.sync { try service.store.events(session: "s1") }.map(\.kind)
        #expect(!kinds.contains("link_down"))
        let events = try recorded(service)
        #expect(events == [1] + Self.numbers)
      })

    #expect(ran)
  }

  @Test(.timeLimit(.minutes(1)))
  func aSessionThatGoesInTheMiddleGetsNoFurtherLine() throws {
    let ran = try record(
      spool() + spool([7, 8], session: "s2"),
      middle: { service in
        service.entries["s1"] = nil
        service.hostEvents["s1"] = nil
      },
      after: { service in
        let kept = try recorded(service)
        #expect(kept.count < Self.count)
        #expect(kept == Array(Self.numbers.prefix(kept.count)))
        #expect(service.queue.sync { service.hostEvents["s1"] == nil })
        let others = try recorded(service, "s2")
        #expect(others == [7, 8])
      })

    #expect(ran)
  }

  /// The session's later lines would otherwise be recorded ahead of the refused one, which the next reconcile records.
  @Test(.timeLimit(.minutes(1)))
  func aRefusedLineKeepsTheSessionsLaterLinesOut() throws {
    let ran = try record(
      spool(),
      middle: { service in
        let entry = service.entries["s1"]
        service.entries["s1"] = nil
        // The next line's block joins the queue during the sleep, so it runs before the session comes back.
        Thread.sleep(forTimeInterval: 0.2)
        service.queue.async { service.entries["s1"] = entry }
      },
      after: { service in
        let kept = try recorded(service)
        #expect(kept.count < Self.count)
        #expect(kept == Array(Self.numbers.prefix(kept.count)))
      })

    #expect(ran)
  }

  @Test(.timeLimit(.minutes(1)))
  func aWaitOnASessionStaysOpenUntilTheSpoolIsRecorded() throws {
    func isOpen(_ service: Service) -> Bool { service.entries["s2"]?.session.waits?.isEmpty == false }
    let ran = try record(
      spool(),
      middle: { service in
        let state = service.entries["s1"]?.facts.lastState
        #expect(state != nil)
        service.entries["s2"]?.session.waits = [
          Wait(
            id: "w1", kind: .session, session: Wait.SessionTarget(id: "s1", name: "s1"), state: state, created: 0,
            then: .notify)
        ]
        service.resolveDueWaits(now: nowMs())
        #expect(isOpen(service))
      },
      after: { service in
        service.queue.sync { service.resolveDueWaits(now: nowMs()) }
        #expect(service.queue.sync { !isOpen(service) })
      })

    #expect(ran)
  }

  /// Each summary is a call of a model. The turns before the last one are over.
  @Test(.timeLimit(.minutes(1)))
  func onlyTheLastTurnOfASpoolGetsASummary() throws {
    let turns = Self.numbers.reduce(into: Data()) { spool, n in
      spool += line(n, payload(n, kind: "Stop", ["last_assistant_message": .string("Should I merge change \(n)?")]))
    }
    var attempted: Int64?
    var stopped: Int64?
    var before: Int64?
    let ran = try record(
      turns, config: ["triage": ["enabled": true]],
      middle: { service in
        attempted = service.entries["s1"]?.summaryAttempt
        stopped = service.entries["s1"]?.facts.lastStop
      },
      after: { service in
        before = service.queue.sync { service.entries["s1"]?.summaryAttempt }
        try onLargeStack { service.tick() }
        let (now, last) = service.queue.sync {
          (service.entries["s1"]?.summaryAttempt, service.entries["s1"]?.facts.lastStop)
        }
        #expect(now == last)
      })

    #expect(ran)
    #expect(stopped != attempted)
    #expect(before == attempted)
  }
}
