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

private func hostEventId(_ n: Int) -> HostEventID { HostEventID(eventId(n))! }

private func line(_ n: Int, session: String = "s1", _ payload: JSON? = nil) -> Data {
  let fields: JSON = [
    "v": 1, "id": .string(eventId(n)), "session": .string(session),
    "payload": payload ?? SwitchboardServiceTests.payload(n),
  ]
  return Data((fields.text + "\n").utf8)
}

/// Runs `body` on the state queue again and again until it returns true or `stop` is called. The queue runs its blocks in
/// order, and the next run joins the queue before the current one ends. So `body` runs between every two blocks of any
/// other work that takes the queue one block after another.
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

/// Numbers that several threads add.
private final class Numbers: @unchecked Sendable {
  private let lock = NSLock()
  private var added: Set<Int> = []

  func add(_ n: Int) { lock.withLock { _ = added.insert(n) } }
  var all: Set<Int> { lock.withLock { added } }
}

/// Hooks of `s1` that the host forwarded before its link dropped, in the middle of a recording.
struct LiveHooks: CustomTestStringConvertible, Sendable {
  var testDescription: String
  /// The number and the kind of each hook.
  var hooks: [(n: Int, kind: String)]
  /// The order window of the session's buffer.
  var windowMs: Int64 = 1
  /// Whether sbd removes `s1` once the hooks wait in its buffer.
  var removesSession = false
  /// The hooks that still wait in the buffer after the recording.
  var stillWaiting: [Int] = []
}

/// A reconcile that records the spool of the host mini, whose sessions are `s1` and `s2`.
@Suite struct SpoolRecordingTests {
  private static let count = 600
  /// Every tenth number, so a test can put an event between two lines.
  private static let numbers = (1...count).map { $0 * 10 }

  /// The number of an event between the last two lines of the spool.
  private static let betweenLines = numbers[count - 2] + 5

  /// How long the state queue sleeps in each block from `middle` until the hooks arrive. More than 500 lines are left then, so the
  /// hooks have more than 25 s.
  private static let arrivalPause = 0.05

  /// Reconciles `spool` and calls `middle` once on the state queue, when sbd recorded some of the events of `s1` and not
  /// all of `count`. It returns whether it called `middle`. It calls `each` on the state queue between every two blocks
  /// that the recording takes.
  private func record(
    _ spool: Data, config: [String: JSON] = [:], windowMs: Int64 = 1,
    middle: @escaping (Service) -> Void = { _ in }, each: @escaping (Service) -> Void = { _ in },
    after: (Service) throws -> Void
  ) throws -> Bool {
    var reached = false
    let config = config.merging(["sessionNames": ["enabled": false]]) { $1 }
    try withReadyService(config: config) { _, service, facts in
      let folder = URL(fileURLWithPath: facts.folder)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try spool.write(to: folder.appendingPathComponent("spool.jsonl"))
      service.queue.sync {
        service.hostEventWindowMs = windowMs
        for id in ["s1", "s2"] { service.entries[id] = Service.Entry(session: remoteSession(id)) }
      }
      let site = try #require(service.sites.site(mini))
      let probe = Probe(service) {
        each(service)
        guard !reached, let recorded = service.entries["s1"]?.events, recorded >= 50, recorded < Self.count else {
          return false
        }
        reached = true
        middle(service)
        return false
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

  /// The link drops after sbd read the spool, so the hooks that arrived on it don't wait for a reconcile. Each hook has
  /// its own request, as on the host's socket.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      LiveHooks(
        testDescription: "hooks between two lines and behind the spool",
        hooks: [(betweenLines, "Notification"), (100_000, "Notification")]),
      LiveHooks(
        testDescription: "hooks that wait for an answer, between two lines and behind the spool",
        hooks: [(betweenLines, "PermissionRequest"), (100_000, "PermissionRequest")]),
      LiveHooks(
        testDescription: "a hook that waits for an answer, and a later hook",
        hooks: [(100_000, "PermissionRequest"), (100_001, "Notification")]),
      LiveHooks(
        testDescription: "a hook that waits for an answer behind a hook that is not due",
        hooks: [(100_000, "Notification"), (100_001, "PermissionRequest")], windowMs: 60_000),
      LiveHooks(
        testDescription: "a hook that is not due when the recording ends",
        hooks: [(100_000, "Notification")], windowMs: 60_000, stillWaiting: [100_000]),
      LiveHooks(
        testDescription: "a hook that waits for an answer with the id of a later line",
        hooks: [(numbers[count - 1], "PermissionRequest")]),
      LiveHooks(
        testDescription: "a hook that waits for an answer, whose session sbd removes",
        hooks: [(100_000, "PermissionRequest")], removesSession: true),
    ])
  func aHookThatArrivesInTheMiddleIsRecordedInTheOrderOfItsId(_ live: LiveHooks) throws {
    let requests = DispatchGroup()
    // sbd asks whether a hook is gone only while it holds the hook's request for a card.
    let held = Numbers()
    let refused = Numbers()
    var sent = false
    var arrivals: Set<Int> = []
    var recordingOnArrival = false
    let ran = try record(
      spool(), windowMs: live.windowMs,
      middle: { service in
        sent = true
        DispatchQueue.global().async(group: requests) {
          service.sites.link(mini)?.disconnect()
          for (n, kind) in live.hooks {
            let args: JSON = [
              "session": "s1", "id": .string(eventId(n)),
              "payload": payload(n, kind: kind, ["tool_name": "Bash", "tool_input": ["command": "ls"]]),
            ]
            DispatchQueue.global().async(group: requests) {
              do {
                _ = try onLargeStack {
                  try service.handleHostHook(args, from: mini) {
                    held.add(n)
                    return true
                  }
                }
              } catch {
                refused.add(n)
                if !live.removesSession { Issue.record("\(n): \(error)") }
              }
            }
          }
        }
      },
      each: { service in
        guard sent, arrivals.count < live.hooks.count else { return }
        for (n, _) in live.hooks where service.hostEvents["s1"]?.order.holds(hostEventId(n)) == true {
          arrivals.insert(n)
        }
        guard arrivals.count == live.hooks.count else {
          Thread.sleep(forTimeInterval: Self.arrivalPause)
          return
        }
        recordingOnArrival = service.siteStates[mini]?.recordsSpool == true
        if live.removesSession {
          service.entries["s1"] = nil
          service.hostEvents["s1"] = nil
        }
      },
      after: { service in
        #expect(requests.wait(timeout: .now() + 20) == .success, "a hook's request got no answer")
        guard !live.removesSession else {
          // sbd refuses a hook of a session that the host no longer has.
          #expect(refused.all == Set(live.hooks.map(\.n)))
          let kept = try recorded(service)
          #expect(kept == Array(Self.numbers.prefix(kept.count)))
          return
        }
        let all = Set(Self.numbers + live.hooks.map(\.n)).subtracting(live.stillWaiting).sorted()
        let complete = waitUntil(seconds: 10) { (try? recorded(service))?.count == all.count }
        #expect(complete)
        let events = try recorded(service)
        #expect(events == all)
        let asked = live.hooks.filter { $0.kind == "PermissionRequest" }.map(\.n)
        #expect(held.all == Set(asked))
        let waiting = live.stillWaiting.filter { n in
          service.queue.sync { service.hostEvents["s1"]?.order.holds(hostEventId(n)) == true }
        }
        #expect(waiting == live.stillWaiting)
      })

    #expect(ran)
    #expect(recordingOnArrival, "the hooks did not all wait in the buffer during the recording")
  }

  /// Hooks that arrived during the recording and wait in the buffer of `s1`, between two lines or behind the spool.
  @Test(.timeLimit(.minutes(1)), arguments: [Array(1...5).map { betweenLines - 5 + $0 }, Array(100_001...100_040)])
  func eachWaitingHookTakesItsOwnBlockOfTheQueue(waiting: [Int]) throws {
    var last = 0
    var largestStep = 0
    var waitingAtTheEnd: Int?
    var aLineWaited = false
    let ran = try record(
      spool(),
      middle: { service in
        for n in waiting {
          service.hostEvents["s1", default: HostEventBuffer(windowMs: 1)].add(hostEventId(n), payload(n), at: 0)
        }
      },
      each: { service in
        let events = service.entries["s1"]?.events ?? 0
        largestStep = max(largestStep, events - last)
        last = events
        if service.hostEvents["s1"]?.order.holds(hostEventId(Self.numbers[Self.count - 1])) == true {
          aLineWaited = true
        }
        if waitingAtTheEnd == nil, events > 0, service.siteStates[mini]?.recordsSpool != true {
          waitingAtTheEnd = service.hostEvents["s1"]?.payloads.count
        }
      },
      after: { service in
        let events = try recorded(service)
        #expect(events == (Self.numbers + waiting).sorted())
      })

    #expect(ran)
    #expect(largestStep == 1, "one block of the state queue recorded \(largestStep) events")
    // A tick in a block between the end of the recording and a due hook would record `link_down` ahead of the hook.
    #expect(waitingAtTheEnd == 0)
    #expect(!aLineWaited, "a line of the spool waited in the buffer between two blocks")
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

  /// The session's later lines would otherwise be recorded ahead of the refused one. They stay in the spool, without
  /// the recorded lines of `s2` behind them, and the next reconcile records them.
  /// No state shows that sbd refused a line, so the test holds the queue for a while and tries again with a longer
  /// hold when the recorder was too slow to refuse one. A recorder that is slow each time does not fail the test.
  @Test(.timeLimit(.minutes(2)))
  func aRefusedLineKeepsTheSessionsLaterLinesOut() throws {
    var refused = false
    for seconds in [0.2, 1, 5] where !refused {
      let ran = try record(
        spool() + spool([7, 8], session: "s2"),
        middle: { service in
          let entry = service.entries["s1"]
          service.entries["s1"] = nil
          // The next line's block joins the queue during the sleep, so it runs before the session comes back.
          Thread.sleep(forTimeInterval: seconds)
          service.queue.async { service.entries["s1"] = entry }
        },
        after: { service in
          let kept = try recorded(service)
          #expect(kept == Array(Self.numbers.prefix(kept.count)))
          refused = kept.count < Self.count

          let site = try #require(service.sites.site(mini))
          let facts = try site.prepare()
          let left = FileManager.default.contents(atPath: "\(facts.folder)/spool.jsonl")
          #expect(left == spool(Array(Self.numbers.dropFirst(kept.count))))
          try #require(service.sites.queue(mini)).sync { try service.reconcileSpool(mini, site, facts) }
          let events = try recorded(service)
          #expect(events == Self.numbers)
        })

      #expect(ran)
    }
  }

  /// The newer prompt came on the socket, and the older turn's hooks missed it.
  @Test(.timeLimit(.minutes(1)))
  func anOlderTurnInTheSpoolLeavesTheTurnOfThePromptFromTheSocket() throws {
    try withReadyService { _, service, facts in
      let older = { (n: Int, kind: String, fields: [String: JSON]) in
        line(n, payload(n, kind: kind, ["prompt_id": "older"].merging(fields) { $1 }))
      }
      let spool =
        older(10, "UserPromptSubmit", ["prompt": "Fix it."])
        + older(20, "Stop", ["last_assistant_message": "Fixed."])
      let folder = URL(fileURLWithPath: facts.folder)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try spool.write(to: folder.appendingPathComponent("spool.jsonl"))
      try service.queue.sync {
        service.entries["s1"] = Service.Entry(session: remoteSession("s1"))
        let prompt = payload(5_000, kind: "UserPromptSubmit", ["prompt": "Is it ready?", "prompt_id": "newer"])
        _ = try service.applyHostEvent("s1", hostEventId(5_000), prompt)
      }
      let site = try #require(service.sites.site(mini))

      try #require(service.sites.queue(mini)).sync { try service.reconcileSpool(mini, site, facts) }

      let found = try #require(service.queue.sync { service.entries["s1"]?.facts })
      #expect(found.turnRunning)
      #expect(found.promptSinceReply)
      #expect(found.lastReply == nil)
      let kinds = try service.queue.sync { try service.store.events(session: "s1") }.map(\.kind)
      #expect(kinds == ["UserPromptSubmit", Event.lateHook, Event.lateHook])
      #expect(FileManager.default.contents(atPath: "\(facts.folder)/spool.jsonl")?.isEmpty == true)
    }
  }

  /// A host writes its own spool, so a line there can name a kind that only sbd records. The line carries what a real
  /// proposal holds, so sbd would open its card.
  @Test(.timeLimit(.minutes(1)), arguments: localStartKinds)
  func aSpoolLineOfALocalStartKindIsNotRecordedAndOpensNoCard(_ kind: String) throws {
    let forged = localStartData(expires: nowMs() + 86_400_000).merging(["card": 1, "decision": "approved"]) { $1 }
    _ = try record(
      spool([10, 20]) + line(25, payload(25, kind: kind, forged)) + spool([7, 8], session: "s2"),
      after: { service in
        #expect(try recorded(service) == [10, 20])
        #expect(try recorded(service, "s2") == [7, 8], "the forged line kept the next session's lines out")
        let kinds = try service.queue.sync { try service.store.events() }.map(\.kind)
        #expect(!kinds.contains(kind))
        #expect(service.queue.sync { service.entries.values.allSatisfy { $0.facts.cards.isEmpty } })
      })
  }

  @Test(.timeLimit(.minutes(1)))
  func anEventThatSbdCannotRecordFailsForItsHookAndForTheRecorder() throws {
    try withReadyService { _, service, _ in
      let id = hostEventId(1)
      let ask = HostAsk(session: "s1", site: mini, hookGone: { true })
      service.queue.sync {
        service.entries["s1"] = Service.Entry(session: remoteSession("s1"))
        service.hostAsks[HostAsk.Key(session: "s1", event: id)] = ask
        #expect(throws: APIError.self) { try service.applyReleasedHostEvent("s1", id, ["n": 1]) }
        #expect(service.hostAsks.isEmpty)
      }
      #expect(throws: APIError.self) { _ = try ask.wait() }
    }
  }

  /// The user's mark is not a state of the spool, so it does not wait for the end of the recording.
  @Test(.timeLimit(.minutes(1)))
  func aSessionMarkedDoneInTheMiddleLosesItsHighlight() throws {
    let ran = try record(
      spool(),
      middle: { service in
        service.entries["s1"]?.session.highlighted = true
        service.entries["s1"]?.session.done = true
        _ = service.record("s1", "done", [:])
        service.entries["s1"]?.session.done = false
      },
      after: { service in
        let kinds = try service.queue.sync { try service.store.events(session: "s1") }.map(\.kind)
        #expect(kinds.filter { $0 == "unhighlighted" }.count == 1)
        #expect(service.queue.sync { service.entries["s1"]?.session.highlighted } == nil)
      })

    #expect(ran)
  }

  /// A later line can open a card, which ends the Done of a merged PR.
  @Test(.timeLimit(.minutes(1)))
  func aDoneFromTheMiddleOfTheSpoolKeepsTheHighlight() throws {
    var state: AttentionState?
    let ran = try record(
      spool(),
      middle: { service in
        service.entries["s1"]?.session.highlighted = true
        service.entries["s1"]?.facts.pr = PullRequest(
          id: "pr4", number: 4, url: "https://github.com/o/r/pull/4", repo: "o/r", state: .merged)
        service.entries["s1"]?.facts.folderGone = true
      },
      after: { service in
        state = service.queue.sync { service.entries["s1"]?.facts.lastState }
        #expect(service.queue.sync { service.entries["s1"]?.session.highlighted } == true)
      })

    #expect(ran)
    #expect(state == .done)
  }

  /// The host makes the ids, so sbd can't rely on them to differ between sessions.
  @Test(.timeLimit(.minutes(1)))
  func twoSessionsHooksWithOneIdBothGetAnAnswer() throws {
    let requests = DispatchGroup()
    let held = Numbers()
    var sent = false
    var arrived = false
    let id = hostEventId(100_000)
    let ran = try record(
      spool(),
      middle: { service in
        sent = true
        DispatchQueue.global().async(group: requests) {
          service.sites.link(mini)?.disconnect()
          for (number, session) in ["s1", "s2"].enumerated() {
            let args: JSON = [
              "session": .string(session), "id": .string(eventId(100_000)),
              "payload": payload(
                100_000, kind: "PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "ls"]]),
            ]
            DispatchQueue.global().async(group: requests) {
              do {
                _ = try onLargeStack {
                  try service.handleHostHook(args, from: mini) {
                    held.add(number + 1)
                    return true
                  }
                }
              } catch { Issue.record("\(session): \(error)") }
            }
          }
        }
      },
      each: { service in
        guard sent, !arrived else { return }
        arrived = ["s1", "s2"].allSatisfy { service.hostEvents[$0]?.order.holds(id) == true }
        if !arrived { Thread.sleep(forTimeInterval: Self.arrivalPause) }
      },
      after: { service in
        #expect(requests.wait(timeout: .now() + 20) == .success, "a hook's request got no answer")
        #expect(held.all == [1])
        #expect(service.queue.sync { service.hostAsks.isEmpty })
      })

    #expect(ran)
    #expect(arrived, "the hooks did not both wait in the buffers during the recording")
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
    #expect(attempted == 0)
    #expect(stopped != attempted)
    #expect(before == attempted)
  }
}
