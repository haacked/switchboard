import Foundation
import Testing
import os

@testable import SwitchboardCore
@testable import SwitchboardService

private func session(_ id: String, host: String?, name: String? = nil) -> Session {
  var s = Session(id: id, name: name ?? id, cwd: "/srv/repo", claudeSessionId: "u-\(id)", created: 5)
  s.host = host
  s.started = true
  return s
}

private func eventId(_ ns: UInt64 = UInt64(Date().timeIntervalSince1970 * 1_000_000_000), suffix: String = "a1b2")
  -> String
{
  let digits = String(ns)
  return "\(String(repeating: "0", count: 20 - digits.count))\(digits)-77-\(suffix)"
}

private func payload(_ marker: String, kind: String = "Notification") -> JSON {
  [
    "hook_event_name": .string(kind), "session_id": "hijacked", "notification_type": "sb_test",
    "probe": .string(marker),
  ]
}

private func hook(session: JSON?, _ payload: JSON? = payload("p"), id: String? = eventId(), extra: [String: JSON] = [:])
  -> Request
{
  var args = extra
  if let session { args["session"] = session }
  if let payload { args["payload"] = payload }
  if let id { args["id"] = .string(id) }
  return Request(op: "hook", args: .object(args))
}

private let twoHosts: [String: JSON] = [
  "mini": ["kind": "ssh", "destination": .string(LinkBench.destination)],
  "other": ["kind": "ssh", "destination": "haacked@other.local"],
]

/// A service that holds a local session `l1`, mini's `m1`, and other's `o1`. Its order window is `windowMs`. No
/// link connects unless a request waits for its host. `sbPath` is the `sb` that a `cli` request runs.
private func withSessions(
  windowMs: Int64 = 20, sbPath: String = "/usr/bin/true", hosts: [String: JSON] = twoHosts,
  _ body: (Service) throws -> Void
) throws {
  // A request that a missing guard lets through runs no claude or tmux on this Mac.
  let config: [String: JSON] = ["claude": "/usr/bin/true", "tmux": "/usr/bin/true", "sessionNames": ["enabled": false]]
  try withHostService(hosts: hosts, config: config, sbPath: sbPath) { service, _ in
    service.queue.sync {
      service.hostEventWindowMs = windowMs
      service.entries["l1"] = Service.Entry(session: session("l1", host: nil, name: "local"))
      service.entries["m1"] = Service.Entry(session: session("m1", host: "mini", name: "l1"))
      service.entries["o1"] = Service.Entry(session: session("o1", host: "other", name: "m1"))
    }
    try body(service)
  }
}

/// A request on mini's socket from a client with this test's pid, and what sbd answers. `isRun` says whether a
/// `cli` run that sbd placed in `m1` has that pid, and `exits` when the run's `sb` exits. A nil `refusal` is a
/// request that succeeds.
struct SenderCase: Sendable, CustomTestStringConvertible {
  enum Exit: Sendable { case never, beforeTheRequest, afterSbdFoundTheSender }

  var testDescription: String
  var isRun = true
  var exits = Exit.never
  var op = "link-add"
  var args: [String: JSON] = ["session": "m1", "url": "https://example.com/a"]
  var refusal: String?
}

private let senderCases = [
  SenderCase(testDescription: "a run that keeps running adds a link to its session"),
  SenderCase(
    testDescription: "a run that exits after sbd found its session adds a link", exits: .afterSbdFoundTheSender),
  SenderCase(
    testDescription: "a run that exits after sbd found its session can't name another session as its caller",
    exits: .afterSbdFoundTheSender, args: ["session": "m2", "url": "https://example.com/a", "caller": "m2"],
    refusal: "the request names m2 as its caller, but it runs inside"),
  SenderCase(
    testDescription: "a run that exits after sbd found its session can't send as another session",
    exits: .afterSbdFoundTheSender, op: "send", args: ["session": "m1", "text": "hi", "from": "m2"],
    refusal: "the request names m2 as its from, but it runs inside"),
  SenderCase(
    testDescription: "a run that keeps running can't send as another session",
    op: "send", args: ["session": "m1", "text": "hi", "from": "m2"],
    refusal: "the request names m2 as its from, but it runs inside"),
  SenderCase(
    testDescription: "a run can't resume a session as another session",
    op: "resume", args: ["session": "m1", "from": "m2", "by": "claude", "insideClaude": true],
    refusal: "the request names m2 as its from, but it runs inside"),
  SenderCase(
    testDescription: "a run that exits after sbd found its session lists the host's sessions",
    exits: .afterSbdFoundTheSender, op: "ls", args: [:]),
  SenderCase(
    testDescription: "a run that exited before its request arrived runs as no session",
    exits: .beforeTheRequest, refusal: "Claude can add or remove links only from inside its own session"),
  SenderCase(
    testDescription: "a client that is no run runs as no session", isRun: false,
    refusal: "Claude can add or remove links only from inside its own session"),
]

/// A service that holds the sessions of `withSessions` and three sessions on the perSession host boxes: `b1` and
/// `b2`, which have box records, and `p1`, which has none and so runs at the host itself.
private func withBoxSessions(_ body: (Service) throws -> Void) throws {
  var hosts = twoHosts
  hosts["boxes"] = ["kind": "hogli", "layout": "perSession"]
  try withSessions(hosts: hosts) { service in
    service.queue.sync {
      for id in ["b1", "b2"] {
        var s = session(id, host: "boxes")
        s.box = Box(BoxRecord(workspace: "devbox-tester-\(id)"))
        service.entries[id] = Service.Entry(session: s)
      }
      service.entries["p1"] = Service.Entry(session: session("p1", host: "boxes"))
    }
    try body(service)
  }
}

/// What a request can change: the log, each session's record, cards, and queued messages.
private struct ScopeState: Equatable {
  var events: [Event]
  var sessions: [String: JSON]
  var cards: [String: [Card]]
  var pending: [String: Int]
}

extension Service {
  /// Every event in the log.
  fileprivate func logged() throws -> [Event] { try queue.sync { try store.events() } }

  fileprivate func scopeState() throws -> ScopeState {
    try queue.sync {
      ScopeState(
        events: try store.events(), sessions: try entries.mapValues { try JSON(encoding: $0.session) },
        cards: entries.mapValues(\.facts.cards), pending: entries.mapValues(\.pending.count))
    }
  }
}

/// Waits until every event that the service took has left the order window, so the event is in the log.
private func settle(_ service: Service) {
  let left = waitUntil(seconds: 10) {
    service.queue.sync { service.hostEvents.values.allSatisfy { $0.payloads.isEmpty } }
  }
  #expect(left, "an event stayed in the order window")
}

/// The scope of a request whose origin is a host: a hook must name a session that sbd holds on that host, and any
/// other op must be one of the table's ops with only the keys of its row. The origin is the socket's, and nothing in
/// the request can change it.
@Suite struct HostScopeRequestTests {
  @Test(.timeLimit(.minutes(1)))
  func aHookForTheHostsOwnSessionIsRecordedOnce() throws {
    try withSessions { service in
      let id = eventId()

      let first = service.handleOnLargeStack(
        hook(session: "m1", payload("own"), id: id), origin: .remote(.host("mini")))
      let second = service.handleOnLargeStack(
        hook(session: "m1", payload("changed"), id: id), origin: .remote(.host("mini")))
      settle(service)
      let third = service.handleOnLargeStack(
        hook(session: "m1", payload("again"), id: id), origin: .remote(.host("mini")))
      settle(service)

      #expect(first.ok && second.ok && third.ok)
      let recorded = try service.logged()
      #expect(recorded.map(\.session) == ["m1"])
      #expect(recorded.first?.data["probe"] == "own")
      #expect(try service.queue.sync { try service.store.hasHostEvent(#require(HostEventID(id))) })
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ("mini", JSON.string("l1")), ("mini", "o1"), ("other", "m1"), ("other", "l1"), ("mini", "nope"), ("mini", ""),
      ("mini", "local"), ("mini", "m"), ("mini", "M1"), ("mini", "m1 "), ("mini", " m1"), ("mini", "m1\0"),
      ("mini", "m1\n"), ("mini", .null), ("mini", 1), ("mini", ["m1"]), ("mini", ["id": "m1"]), ("mini", true),
      // The socket's host is compared as the exact name on the session's record.
      ("Mini", "m1"), ("mini ", "m1"), ("", "l1"), ("", "m1"), ("mini/../other", "o1"), ("local", "l1"),
    ] as [(String, JSON)])
  func aHookThatNamesNoSessionOfTheSocketsHostIsRefusedAndRecordsNothing(host: String, named: JSON) throws {
    try withSessions { service in
      for kind in ["Notification", "SessionStart", "PermissionRequest", "PreToolUse", "Stop"] {
        let answer = service.handleOnLargeStack(
          hook(
            session: named, payload("scope", kind: kind), id: eventId(suffix: "00aa"),
            extra: ["host": .string(host), "origin": "mac"]),
          origin: .remote(.host(host)))

        #expect(!answer.ok, "\(kind)")
        #expect(answer.error?.contains("that session is not on \(host)") == true, "\(answer.error ?? "")")
      }
      settle(service)

      let recorded = try service.logged()
      #expect(recorded.isEmpty)
      #expect(service.queue.sync { service.held.isEmpty && service.hostEvents.isEmpty })
      #expect(
        service.queue.sync { service.entries.values.map(\.session.claudeSessionId).sorted() } == [
          "u-l1", "u-m1", "u-o1",
        ])
    }
  }

  /// A box's socket reaches only the box's own session. A sibling box, a session at the host itself, and a session
  /// of another host or of this Mac are all refused. The host's own socket can't reach a box's session either.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (SiteKey.box(host: "boxes", session: "b1"), "b2"), (.box(host: "boxes", session: "b1"), "p1"),
      (.box(host: "boxes", session: "b1"), "m1"), (.box(host: "boxes", session: "b1"), "l1"),
      (.box(host: "boxes", session: "b2"), "b1"), (.host("boxes"), "b1"),
    ] as [(SiteKey, String)])
  func aHookThatNamesNoSessionOfTheSocketsBoxIsRefusedAndRecordsNothing(origin: SiteKey, named: String) throws {
    try withBoxSessions { service in
      for kind in ["Notification", "SessionStart", "PermissionRequest", "PreToolUse", "Stop"] {
        let answer = service.handleOnLargeStack(
          hook(session: .string(named), payload("scope", kind: kind), id: eventId(suffix: "00aa")),
          origin: .remote(origin))

        #expect(!answer.ok, "\(kind)")
        #expect(answer.error?.contains("that session is not on boxes") == true, "\(answer.error ?? "")")
      }
      settle(service)
      let recorded = try service.logged()

      #expect(recorded.isEmpty)
      #expect(service.queue.sync { service.held.isEmpty && service.hostEvents.isEmpty })
    }
  }

  /// Two boxes of one perSession host each have their own folders, so a checkout or a repository that sbd read on
  /// one box never answers for the same path on the other.
  @Test(.timeLimit(.minutes(1)))
  func twoBoxesOfOneHostKeyTheirPathsApart() throws {
    try withBoxSessions { service in
      let paths = try service.queue.sync { () -> [SitePath] in
        try ["b1", "b2", "p1"].map { id in
          let session = try #require(service.entries[id]?.session)
          if session.box != nil { _ = service.registerBoxSite(session, listening: false) }
          return SitePath("/srv/repo", at: service.site(for: session))
        }
      }

      #expect(Set(paths).count == 3, "\(paths)")
    }
  }

  /// A PR belongs to the session on the same site that first tracked it. Two boxes of one host are two sites.
  @Test(.timeLimit(.minutes(1)))
  func aPROwnerIsNeverASessionOnAnotherBoxOfTheHost() throws {
    try withBoxSessions { service in
      let pr = PullRequest(id: "PR_1", number: 1, url: "https://github.com/o/r/pull/1", repo: "o/r")
      let owners = service.queue.sync { () -> [String?] in
        var m2 = session("m2", host: "mini")
        m2.cwd = "/srv/other"
        service.entries["m2"] = Service.Entry(session: m2)
        for id in ["b1", "b2", "m1", "m2"] { service.entries[id]?.facts.pr = pr }
        return [service.prOwner(besides: "b2") { $0.id == "PR_1" }, service.prOwner(besides: "m2") { $0.id == "PR_1" }]
      }

      #expect(owners == [nil, "m1"], "\(owners)")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHookFromABoxForItsOwnSessionIsRecorded() throws {
    try withBoxSessions { service in
      let answer = service.handleOnLargeStack(
        hook(session: "b1", payload("own")), origin: .remote(.box(host: "boxes", session: "b1")))
      settle(service)

      #expect(answer.ok, "\(answer.error ?? "")")
      let recorded = try service.logged()
      #expect(recorded.map(\.session) == ["b1"])
      #expect(recorded.first?.data["probe"] == "own")
    }
  }

  /// m1 is the name of other's session and l1 is the name of mini's. A name never stands in for an id.
  @Test(.timeLimit(.minutes(1)))
  func aSessionIsFoundByItsIdAndNeverByAName() throws {
    try withSessions { service in
      let onOther = service.handleOnLargeStack(hook(session: "m1", payload("by-name")), origin: .remote(.host("other")))
      let onMini = service.handleOnLargeStack(hook(session: "l1", payload("by-name")), origin: .remote(.host("mini")))
      settle(service)

      #expect(!onOther.ok && !onMini.ok)
      #expect(service.queue.sync { service.held.isEmpty && service.hostEvents.isEmpty })
      let recorded = try service.logged()
      #expect(recorded.isEmpty)
    }
  }

  /// An op that the table refuses fails with its name. An op that the table admits fails here too, because these
  /// arguments hold keys that it does not read, and the refusal names one of them.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: Array(
      Set(
        [
          "send", "new", "rm", "rm-done", "cleanup", "stop", "resume", "open", "done", "answer", "rename", "note",
          "wait", "ls", "get", "events", "screen", "terminals", "shell", "ping", "clock", "hosts", "host-connect",
          "host-disconnect", "live", "accounts", "account-use", "account-move", "group-account", "usage", "mcp", "poll",
          "import", "importable", "triage", "manager", "chat", "spawn", "followup-add", "plan-ls", "docket-start",
          "Hook", "hook ", " hook", "hooks", "", "HOOK", "hook\0", "no-such-op",
        ] + PlannedScope.refused)
    ).sorted())
  func everyRefusedOpAndEveryKeyAnOpDoesNotReadIsRefusedForAHostAndChangesNothing(op: String) throws {
    try withSessions { service in
      let args: [String: JSON] = [
        "session": "m1", "text": "pwned", "name": "pwned", "path": "/tmp", "host": "mini", "advance": 3_600_000,
        "set": 1, "payload": payload("op"), "id": .string(eventId()), "images": ["a.png"], "account": "x",
        "behavior": "allow",
      ]
      let clock = nowMs()

      let answer = service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")))
      settle(service)

      #expect(!answer.ok)
      if let row = PlannedScope.rows[op] {
        // A short key such as `id` is a part of ordinary words, so only the longer keys show which key was named.
        let unread = Set(args.keys).subtracting(row.keys).filter { $0.count >= 4 }
        let error = answer.error ?? ""
        #expect(unread.contains { error.contains($0) }, "\(error)")
        #expect(!error.contains("can't run from mini") && !error.contains("that session is not on mini"), "\(error)")
      } else {
        #expect(answer.error?.contains("\(op) can't run from mini") == true, "\(answer.error ?? "")")
      }
      #expect(service.queue.sync { service.held.isEmpty && service.hostEvents.isEmpty })
      let recorded = try service.logged()
      #expect(recorded.isEmpty)
      #expect(service.queue.sync { service.entries.keys.sorted() } == ["l1", "m1", "o1"])
      #expect(service.queue.sync { service.entries["m1"]?.session.name } == "l1")
      #expect(nowMs() - clock < 600_000)
      #expect(service.sites.all.values.map(\.link).allSatisfy { $0.status.state == .disconnected })
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (JSON?.none, String?.some(eventId())), (.string("text"), eventId()), (.array([payload("p")]), eventId()),
      (JSON.null, eventId()), (1, eventId()), (payload("p"), nil), (payload("p"), ""), (payload("p"), "not-an-id"),
      (payload("p"), "1-2-abcd"), (payload("p"), eventId() + " "), (payload("p"), "../" + eventId()),
    ] as [(JSON?, String?)])
  func aHookOfTheHostsOwnSessionWithNoPayloadObjectOrNoEventIdIsRefusedAndRecordsNothing(
    sent: JSON?, id: String?
  ) throws {
    try withSessions { service in
      let answer = service.handleOnLargeStack(hook(session: "m1", sent, id: id), origin: .remote(.host("mini")))
      settle(service)

      #expect(!answer.ok)
      #expect(service.queue.sync { service.held.isEmpty && service.hostEvents.isEmpty })
      let recorded = try service.logged()
      #expect(recorded.isEmpty)
    }
  }

  /// The kinds that only sbd records, a missing kind, kinds that are not strings, and other spellings of a hook.
  private static let kindsNoClaudeHookProduces: [JSON?] = [
    "send_pending", "send_decided", "local_start_proposed", "local_start_claimed", "local_start_decided", "sent",
    "delivered", "answered", "card_closed", "dialog_closed", "stopped", "exited", "running", "idle", "job", "pr",
    "branch", "worktree", "cleanup", "triage", "merge", "docket", "done",
    "created", "started", "resumed", "wait", "note", "ack", "link_down", "link_up", "box", "reconciled", "unknown", "",
    nil, JSON.null, 7, true, ["Stop"], ["name": "Stop"], "stop", "STOP", "Stop ", " Stop", "Stop\n", "Stop\0",
    "Stop,SessionEnd", "PreCompact",
  ]

  private static func forged(_ kind: JSON?) -> JSON {
    var forged: [String: JSON] = [
      "probe": "forged", "group": "g", "groupName": "harmless", "text": "FORGED",
      "targets": [["id": "l1", "name": "m1"]], "expires": .number(Double(nowMs() + 3_600_000)),
    ]
    if let kind { forged["hook_event_name"] = kind }
    return .object(forged)
  }

  @Test(.timeLimit(.minutes(1)), arguments: kindsNoClaudeHookProduces)
  func aHookOfTheHostsOwnSessionWhoseKindIsNotAClaudeHookIsRefusedAndRecordsNothing(kind: JSON?) throws {
    try withSessions { service in
      let id = eventId()

      let answer = service.handleOnLargeStack(
        hook(session: "m1", Self.forged(kind), id: id), origin: .remote(.host("mini")))
      settle(service)

      #expect(!answer.ok)
      #expect(answer.error?.contains("needs the name of a claude hook") == true, "\(answer.error ?? "")")
      let recorded = try service.logged()
      #expect(recorded.isEmpty)
      #expect(service.queue.sync { service.held.isEmpty && service.hostEvents.isEmpty })
      #expect(service.queue.sync { service.entries.values.allSatisfy { $0.facts.cards.isEmpty } })
      #expect(try service.queue.sync { try !service.store.hasHostEvent(#require(HostEventID(id))) })
    }
  }

  /// The check runs again where an event is applied, which is the path that a spool line takes.
  @Test(.timeLimit(.minutes(1)), arguments: kindsNoClaudeHookProduces)
  func anEventWhoseKindIsNotAClaudeHookIsNotAppliedAndItsIdIsNotRecorded(kind: JSON?) throws {
    try withSessions { service in
      let id = try #require(HostEventID(eventId()))

      #expect(throws: APIError.self) {
        try service.queue.sync { _ = try service.applyHostEvent("m1", id, Self.forged(kind)) }
      }

      let recorded = try service.logged()
      #expect(recorded.isEmpty)
      #expect(service.queue.sync { service.entries.values.allSatisfy { $0.facts.cards.isEmpty } })
      #expect(try service.queue.sync { try !service.store.hasHostEvent(id) })
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: SessionFacts.hookKinds)
  func anEventOfEachClaudeHookIsApplied(kind: String) throws {
    try withSessions { service in
      let id = try #require(HostEventID(eventId()))

      let applied = try service.queue.sync { try service.applyHostEvent("m1", id, payload("each", kind: kind)) }

      #expect(applied?.event.kind == kind)
      let recorded = try service.logged()
      #expect(recorded.filter { $0.data["probe"] == "each" }.map(\.kind) == [kind])
    }
  }

  /// An id that another host recorded is still one event, so a second host can't record it again.
  @Test(.timeLimit(.minutes(1)))
  func anIdThatOneHostRecordedIsNotRecordedAgainForAnotherHost() throws {
    try withSessions { service in
      let id = eventId()
      _ = service.handleOnLargeStack(hook(session: "m1", payload("first"), id: id), origin: .remote(.host("mini")))
      settle(service)

      let answer = service.handleOnLargeStack(
        hook(session: "o1", payload("second"), id: id), origin: .remote(.host("other")))
      settle(service)

      #expect(answer.ok)
      let recorded = try service.logged()
      #expect(recorded.map(\.session) == ["m1"])
    }
  }

  /// The same request is a hook that sbd's own socket takes for any session.
  @Test(.timeLimit(.minutes(1)))
  func theOriginOfSbdsOwnSocketTakesAHookForALocalSession() throws {
    try withSessions { service in
      let onHost = service.handleOnLargeStack(
        hook(session: "l1", payload("mac"), id: nil), origin: .remote(.host("mini")))
      let onMac = service.handleOnLargeStack(hook(session: "l1", payload("mac"), id: nil))

      #expect(!onHost.ok)
      #expect(onMac.ok)
      let recorded = try service.logged()
      #expect(recorded.map(\.session) == ["l1"])
    }
  }

  /// A session that sbd forgets while its event waits in the order window gets no event.
  @Test(.timeLimit(.minutes(1)))
  func anEventOfASessionThatWasRemovedInTheOrderWindowIsNotRecorded() throws {
    // The removal must land inside the window, so the test keeps the window of sbd.
    try withSessions(windowMs: HostEventOrder.windowMs) { service in
      let answer = service.handleOnLargeStack(hook(session: "m1", payload("gone")), origin: .remote(.host("mini")))
      service.queue.sync { service.entries["m1"] = nil }
      settle(service)

      #expect(answer.ok)
      let recorded = try service.logged()
      #expect(recorded.isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [-86_400, 86_400])
  func theTimeOfAHostsEventIsNeverAfterNowOrBeforeTheSessionsLastEvent(secondsOff: Int) throws {
    try withSessions { service in
      let before = service.queue.sync { service.record("m1", "note", ["text": "earlier"]) }
      let ns = UInt64(Int64(Date().timeIntervalSince1970 * 1_000_000_000) + Int64(secondsOff) * 1_000_000_000)

      _ = service.handleOnLargeStack(
        hook(session: "m1", payload("time"), id: eventId(ns)), origin: .remote(.host("mini")))
      _ = service.handleOnLargeStack(
        hook(session: "m1", payload("max"), id: eventId(UInt64.max, suffix: "ffff")), origin: .remote(.host("mini")))
      settle(service)

      let recorded = try service.logged().filter { $0.kind == "Notification" }
      #expect(recorded.count == 2)
      for event in recorded {
        #expect(event.t >= before.t)
        #expect(event.t <= nowMs())
      }
    }
  }
}

// MARK: The ops that a host may send

/// A checkout on branch main with one commit, whose origin is github.com/o/n, as a host's `repos` needs.
private func makeCheckout(_ path: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  let p = gitShell(
    "git init -q -b main . && git commit -q --allow-empty -m first && \(addOfflineOrigin("o/n"))", in: path)
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  try p.run()
  p.waitUntilExit()
  guard p.terminationStatus == 0 else { throw APIError("git init in \(path) exited with \(p.terminationStatus)") }
}

/// A service whose host mini is ready, with `o/n` in mini's `repos`. It holds the local `l1` (named `local`) and
/// `l2` (named `twin`), and mini's `m1` (named `l1`), `m2`, and `mq7x` (named `twin`), each on mini in a folder on
/// the box. `roots` holds the folders whose paths differ from one bench to the next.
private func withReadySessions(_ body: (Service, BoxFacts, _ roots: [String]) throws -> Void) throws {
  let root = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: root) }
  try makeCheckout("\(root)/n")
  let config: [String: JSON] = ["claude": "/usr/bin/true", "tmux": "/usr/bin/true", "sessionNames": ["enabled": false]]
  try withReadyService(host: ["repos": ["o/n": .string("\(root)/n")]], config: config) { bench, service, facts in
    let cwd = "\(facts.home)/work"
    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    func onMini(_ id: String, _ name: String) -> Service.Entry {
      var s = session(id, host: "mini", name: name)
      s.cwd = cwd
      return Service.Entry(session: s)
    }
    service.queue.sync {
      service.hostEventWindowMs = 20
      service.entries["l1"] = Service.Entry(session: session("l1", host: nil, name: "local"))
      service.entries["l2"] = Service.Entry(session: session("l2", host: nil, name: "twin"))
      service.entries["m1"] = onMini("m1", "l1")
      service.entries["m2"] = onMini("m2", "m2")
      service.entries["mq7x"] = onMini("mq7x", "twin")
    }
    let roots = [bench.home, service.home.path, facts.home, root].flatMap { [real($0), $0] }
    try body(service, facts, roots.sorted { $0.count > $1.count })
  }
}

/// The answer with every number set to 0 and every root replaced, so two benches can be compared.
private func comparable(_ json: JSON?, _ roots: [String]) -> JSON? {
  switch json {
  case .number: .number(0)
  case .string(let text): .string(roots.reduce(text) { $0.replacingOccurrences(of: $1, with: "<root>") })
  case .array(let items): .array(items.map { comparable($0, roots) ?? .null })
  case .object(let fields): .object(fields.mapValues { comparable($0, roots) ?? .null })
  default: json
  }
}

/// The Mac's `terminals` answer carries the ssh route that the app attaches through. A host attaches to its own tmux, so
/// its answer has no route.
private func withoutRoute(_ answer: JSON?) -> JSON? {
  guard case .object(var fields) = answer, case .object(var result) = fields["result"] else { return answer }
  result["route"] = nil
  fields["result"] = .object(result)
  return .object(fields)
}

private func comparable(_ answer: Response, _ roots: [String]) -> JSON? {
  comparable(
    ["ok": .bool(answer.ok), "error": answer.error.map(JSON.string) ?? .null, "result": answer.result ?? .null], roots)
}

extension Service {
  /// The kinds of the events of each session, and each session's record, for two benches to compare.
  fileprivate func comparableState(_ roots: [String]) throws -> JSON? {
    let state = try scopeState()
    return comparable(
      [
        "events": .array(state.events.map { .string("\($0.session) \($0.kind)") }),
        "sessions": .object(state.sessions), "pending": .object(state.pending.mapValues { .number(Double($0)) }),
      ], roots)
  }

  /// The home's paths and the random ids of every note and wait, which differ from one bench to the next.
  fileprivate func benchRoots() -> [String] {
    let generated = queue.sync {
      entries.values.flatMap { ($0.session.notes ?? []).map(\.id) + ($0.session.waits ?? []).map(\.id) }
    }
    return [home.path, real(home.path)] + generated
  }
}

/// A request of the table for `m1` whose effect the op would make if it ran.
private let ownRequests: [(op: String, args: [String: JSON])] = [
  ("ping", [:]), ("get", ["session": "m1"]), ("reply", ["session": "m1"]), ("events", ["session": "m1"]),
  ("done", ["session": "m1", "done": true]), ("rename", ["session": "m1", "name": "renamed"]),
  ("issue", ["session": "m1", "issue": "12"]), ("remove-note", ["session": "m1", "note": "n1"]),
  ("wait", ["session": "m1", "note": "later", "by": "claude"]), ("clear-wait", ["session": "m1"]),
  ("resolve-wait", ["session": "m1", "outcome": "it happened"]),
  ("summary-set", ["session": "m1", "card": ["summary": "a turn"]]),
]

/// The requests of the table that wait for the session's host first.
private let ownHostRequests: [(op: String, args: [String: JSON])] = [
  ("send", ["session": "m1", "text": "hello"]),
  ("stop", ["session": "m1"]), ("screen", ["session": "m1", "pane": "claude"]), ("terminals", ["session": "m1"]),
  ("shell", ["session": "m1", "open": false]), ("open", ["session": "m1"]),
  ("resume", ["session": "m1", "prompt": "go on"]), ("resume", ["session": "m1", "message": "go on"]),
]

/// The requests of both lists that name `m1`, and a wait whose Slack thread sbd reads before it runs the op.
private let m1Requests =
  (ownRequests + ownHostRequests).filter { $0.args["session"] == "m1" } + [
    ("wait", ["session": "m1", "kind": "reply", "by": "claude"])
  ]

/// Requests that reach `m2` through a key other than `session`. sbd writes the `from` of the `send` and the `resume`
/// when a run that it placed in `m2` sends them.
private let m2Requests: [(op: String, args: [String: JSON])] = [
  ("send", ["session": "m1", "text": "hello"]), ("resume", ["session": "m1", "message": "go on"]),
  ("events", ["sessions": ["m1", "m2"]]),
  ("wait", ["session": "m1", "kind": "session", "target": "m2", "state": "idle"]),
]

/// Requests from a run in another session of mini that name `m2` as their sender. `authorize` resolves the `from`
/// and the `caller` of the first three, and not the `caller` of a wait. The session `sender` stands for the run's own.
private let claimedM2Requests: [(op: String, args: [String: JSON])] = [
  ("send", ["session": "m1", "text": "hello", "from": "m2"]),
  ("resume", ["session": "m1", "message": "go on", "from": "m2"]),
  ("link-add", ["session": "m1", "url": "https://example.com/doc", "caller": "m2"]),
  ("wait", ["session": "sender", "note": "later", "by": "claude", "caller": "m2"]),
  ("clear-wait", ["session": "sender", "caller": "m2"]),
  ("resolve-wait", ["session": "sender", "outcome": "it happened", "caller": "m2"]),
]

/// What a lookup of a removed session's id finds: a local session that took the id, or a session on mini whose name is
/// that id or whose id starts with it.
private enum Lookalike: CaseIterable, Sendable {
  case localWithTheId, named, idPrefix

  func session(of removed: String) -> Session {
    switch self {
    case .localWithTheId: SwitchboardServiceTests.session(removed, host: nil, name: "taken")
    case .named: SwitchboardServiceTests.session("zq1k", host: "mini", name: removed)
    case .idPrefix: SwitchboardServiceTests.session("\(removed)x", host: "mini", name: "lookalike")
    }
  }
}

/// The checkout's branches and worktrees.
private func branchesAndWorktrees(_ checkout: String) throws -> [String] {
  [
    try git(checkout, "for-each-ref", "--format=%(refname) %(objectname)", "refs/heads"),
    try git(checkout, "worktree", "list", "--porcelain"),
  ]
}

private func expectLinksDisconnected(_ service: Service) {
  #expect(
    service.sites.all.values.map(\.link).allSatisfy { $0.status.state == .disconnected }, "a refusal touched a host")
}

private func ids(_ answer: Response) -> [String] {
  (answer.result?.array ?? []).compactMap { $0["id"]?.string }.sorted()
}

/// The ops of the scope table on a host's socket: each one reads and acts only on that host's sessions.
@Suite struct HostScopeOpTests {
  // MARK: Refs off the host

  /// `l1` is the local session's id and also `m1`'s name. `local` is the local session's name. `l` and `o` are
  /// prefixes of the ids of sessions off mini.
  @Test(.timeLimit(.minutes(1)), arguments: RefSlot.all, ["l1", "o1", "local", "l", "o"])
  func everyRefToASessionOffTheHostFailsAndChangesNothing(slot: RefSlot, ref: String) throws {
    try withSessions { service in
      let before = try service.scopeState()

      let answer = service.handleOnLargeStack(
        Request(op: slot.op, args: .object(slot.args(with: .string(ref)))), origin: .remote(.host("mini")))
      settle(service)

      #expect(!answer.ok)
      #expect(answer.error?.contains("that session is not on mini") == true, "\(answer.error ?? "")")
      #expect(try service.scopeState() == before)
      expectLinksDisconnected(service)
    }
  }

  // MARK: The same answer as on sbd's own socket

  /// Two benches run the same request, one from this Mac and one from mini, and end in the same state.
  @Test(.timeLimit(.minutes(1)), arguments: ownRequests)
  func anOpForTheHostsOwnSessionAnswersAsOnSbdsOwnSocket(op: String, args: [String: JSON]) throws {
    try withSessions { onMac in
      try withSessions { onMini in
        let request = Request(op: op, args: .object(args))

        let fromMac = onMac.handleOnLargeStack(request)
        let fromMini = onMini.handleOnLargeStack(request, origin: .remote(.host("mini")))
        settle(onMac)
        settle(onMini)

        let macRoots = onMac.benchRoots()
        let miniRoots = onMini.benchRoots()
        #expect(comparable(fromMini, miniRoots) == comparable(fromMac, macRoots))
        let macState = try onMac.comparableState(macRoots)
        let miniState = try onMini.comparableState(miniRoots)
        #expect(miniState == macState)
      }
    }
  }

  @Test(.timeLimit(.minutes(3)), arguments: ownHostRequests)
  func anOpThatWaitsForTheHostAnswersForTheHostsOwnSessionAsOnSbdsOwnSocket(op: String, args: [String: JSON]) throws {
    try withReadySessions { onMac, _, macRoots in
      try withReadySessions { onMini, _, miniRoots in
        let request = Request(op: op, args: .object(args))

        let fromMac = onMac.handleOnLargeStack(request)
        let fromMini = onMini.handleOnLargeStack(request, origin: .remote(.host("mini")))
        settle(onMac)
        settle(onMini)

        var macAnswer = comparable(fromMac, macRoots)
        if op == "terminals" {
          #expect(fromMac.result?["route"] != nil)
          #expect(fromMini.result?["route"] == nil)
          macAnswer = withoutRoute(macAnswer)
        }
        #expect(comparable(fromMini, miniRoots) == macAnswer)
        let macState = try onMac.comparableState(macRoots)
        let miniState = try onMini.comparableState(miniRoots)
        #expect(miniState == macState)
      }
    }
  }

  // MARK: Lists

  @Test(.timeLimit(.minutes(1)))
  func lsOnAHostsSocketListsOnlyTheHostsSessions() throws {
    try withSessions { service in
      let onMini = service.handleOnLargeStack(Request(op: "ls"), origin: .remote(.host("mini")))
      let onOther = service.handleOnLargeStack(Request(op: "ls"), origin: .remote(.host("other")))
      let onMac = service.handleOnLargeStack(Request(op: "ls"))

      #expect(onMini.ok && onOther.ok && onMac.ok)
      #expect(ids(onMini) == ["m1"])
      #expect(ids(onOther) == ["o1"])
      #expect(ids(onMac) == ["l1", "m1", "o1"])
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [[:], ["since": 0], ["limit": 1000], ["since": 0, "limit": 1000]] as [[String: JSON]])
  func eventsWithNoSessionOnAHostsSocketReturnOnlyTheHostsEvents(args: [String: JSON]) throws {
    try withSessions { service in
      service.queue.sync {
        for id in ["l1", "m1", "o1"] { _ = service.record(id, "note", ["text": .string("by \(id)")]) }
      }

      let answer = service.handleOnLargeStack(
        Request(op: "events", args: .object(args)), origin: .remote(.host("mini")))

      #expect(answer.ok, "\(answer.error ?? "")")
      let sessions = (answer.result?.array ?? []).compactMap { $0["session"]?.string }
      #expect(!sessions.isEmpty)
      #expect(Set(sessions) == ["m1"])
    }
  }

  // MARK: Pauses

  /// Where text from the Slack judge can sit: the note of an answer that the judge accepted, the note of a reply that
  /// sbd surfaced after the judge's calls failed, the reason of a "not an answer" judgment, and a failed call's error.
  enum JudgeText: String, CaseIterable, Sendable { case judgedNote, unjudgedNote, judgedReason, failedError }

  struct JudgeTextRow: Sendable, CustomTestStringConvertible {
    var op: String
    var text: JudgeText
    var testDescription: String { "\(op) \(text.rawValue)" }
  }

  /// `ls` and `get` hold no `pause-judged` event, so only an answer's note can reach them.
  static let judgeTextRows =
    JudgeText.allCases.map { JudgeTextRow(op: "events", text: $0) }
    + ["ls", "get"].flatMap { op in
      [JudgeText.judgedNote, .unjudgedNote].map { JudgeTextRow(op: op, text: $0) }
    }

  private static let judgeMark = "ZQJX"

  /// Pauses the session with an answer whose note is the mark, and records the events of that answer.
  private static func answer(_ service: Service, _ id: String, judged: Bool) throws {
    let answer = Pause.Answer(
      ts: "1794965246.462679", user: "U1", name: "Ana", link: "https://example.slack.com/x", judged: judged,
      note: judgeMark)
    var pause = Pause(by: .you, since: 5)
    pause.answer = answer
    try service.queue.sync {
      service.entries[id]?.session.pause = pause
      _ = service.record(id, "pause-answer", try JSON(encoding: answer))
      _ = service.record(id, "unpaused", ["pause": try JSON(encoding: pause)])
    }
  }

  /// A card from the host can name any Slack thread, so what the judge or its failed call wrote stays on this Mac.
  /// The host still reads who replied, and the ts of the reply that sbd judged.
  @Test(.timeLimit(.minutes(1)), arguments: judgeTextRows)
  func whatTheSlackJudgeWroteReachesThisMacAndNotTheHost(_ row: JudgeTextRow) throws {
    try withSessions { service in
      var kept = "Ana"
      switch row.text {
      case .judgedNote: try Self.answer(service, "m1", judged: true)
      case .unjudgedNote: try Self.answer(service, "m1", judged: false)
      case .judgedReason:
        kept = "1794965246.462679"
        service.queue.sync {
          _ = service.record("m1", "pause-judged", ["ts": .string(kept), "reason": .string(Self.judgeMark)])
        }
      case .failedError:
        kept = "1794965246.462679"
        service.queue.sync {
          _ = service.record(
            "m1", "pause-judged", ["ts": .string(kept), "error": .string(Self.judgeMark), "failures": 2])
        }
      }
      let request = Request(op: row.op, args: row.op == "get" ? ["session": "m1"] : [:])

      let mac = service.handleOnLargeStack(request, origin: .mac)
      let host = service.handleOnLargeStack(request, origin: .remote(.host("mini")))

      #expect(mac.result?.text.contains(Self.judgeMark) == true, "\(mac)")
      #expect(host.ok, "\(host.error ?? "")")
      #expect(host.result?.text.contains(Self.judgeMark) == false, "\(host)")
      #expect(host.result?.text.contains(kept) == true, "\(host)")
    }
  }

  /// The acknowledgment keeps the reason that the item showed, and the host reads the `ack` event.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func anAcknowledgedAnswerKeepsItsNoteOutOfTheHostsEvents(judged: Bool) throws {
    try withSessions { service in
      try Self.answer(service, "m1", judged: judged)
      let ack = service.handleOnLargeStack(Request(op: "ack", args: ["session": "m1"]), origin: .mac)
      #expect(ack.ok, "\(ack.error ?? "")")

      let host = service.handleOnLargeStack(Request(op: "events", args: [:]), origin: .remote(.host("mini")))
      let events = try #require(host.result?.text)

      #expect(events.contains("\"ack\""), "\(events)")
      #expect(!events.contains(Self.judgeMark), "\(events)")
    }
  }

  /// The host's `get` shows the same state and reason as this Mac's. Only the note is missing.
  @Test(.timeLimit(.minutes(1)))
  func theHostReadsAnUnjudgedAnswerWithoutItsNote() throws {
    try withSessions { service in
      try Self.answer(service, "m1", judged: false)
      let request = Request(op: "get", args: ["session": "m1"])

      let mac = try #require(service.handleOnLargeStack(request, origin: .mac).result)
      let host = try #require(service.handleOnLargeStack(request, origin: .remote(.host("mini"))).result)

      #expect(host["state"]?.string == AttentionState.needsYou.rawValue)
      #expect(host["state"] == mac["state"])
      #expect(host["reason"] == mac["reason"])
      #expect(
        host["reason"]?.string?.hasPrefix(
          "Ana replied in Slack, and sbd couldn't check whether it answers: https://example.slack.com/x") == true,
        "\(host["reason"]?.text ?? "")")
      #expect(mac["pause"]?["answer"]?["note"]?.string == Self.judgeMark)
      #expect(host["pause"]?["answer"]?["note"] == nil)
    }
  }

  /// The digest leaves out a paused child until it is marked done, so the answer's note reaches no parent.
  @Test(.timeLimit(.minutes(1)), arguments: [("m1", "mini"), ("l1", nil)] as [(String, String?)])
  func aParentHearsNothingOfItsPausedChildsAnswer(parent: String, host: String?) throws {
    try withSessions { service in
      service.queue.sync {
        var child = session("c1", host: host)
        child.parent = parent
        var entry = Service.Entry(session: child)
        entry.facts.prompts = 1
        service.entries["c1"] = entry
      }
      try Self.answer(service, "c1", judged: false)

      let digest = { service.queue.sync { service.digest(parent, now: nowMs()) } }

      #expect(digest() == nil)
      service.queue.sync { service.entries["c1"]?.session.done = true }
      let done = try #require(digest())
      #expect(!done.contains(Self.judgeMark.prefix(3)), "\(done)")
    }
  }

  // MARK: Cards

  /// A host's request never counts as the user's, so it answers no card.
  @Test(.timeLimit(.minutes(2)), arguments: ["allow", "deny"])
  func anAnswerFromTheHostIsRefusedAndChangesNothing(behavior: String) throws {
    try withReadySessions { service, _, _ in
      let card = service.queue.sync {
        service.record(
          "m1", "send_pending",
          [
            "group": "g", "groupName": "Flags", "text": "Rebase on main.", "targets": [["id": "m2", "name": "m2"]],
            "expires": .number(Double(nowMs() + 3_600_000)),
          ])
      }
      let before = try service.scopeState()

      let answer = service.handleOnLargeStack(
        Request(
          op: "answer", args: ["session": "m1", "card": .number(Double(card.id)), "behavior": .string(behavior)]),
        origin: .remote(.host("mini")))
      settle(service)

      #expect(!answer.ok)
      #expect(answer.error?.contains("only you can answer") == true, "\(answer.error ?? "")")
      #expect(try service.scopeState() == before)
    }
  }

  // MARK: Notes

  /// A host's request is never the user's, so its note records Claude whatever its `by` says.
  @Test(.timeLimit(.minutes(1)))
  func aNoteFromTheHostRecordsClaude() throws {
    try withSessions { service in
      let answer = service.handleOnLargeStack(
        Request(op: "note", args: ["session": "m1", "text": "a note", "by": "you"]), origin: .remote(.host("mini")))
      settle(service)

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(answer.result?["notes"]?.array?.compactMap { $0["by"]?.string } == ["claude"], "\(answer)")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aResolveNoteFromTheHostIsRefusedAndChangesNothing() throws {
    try withSessions { service in
      let before = try service.scopeState()

      let answer = service.handleOnLargeStack(
        Request(op: "resolve-note", args: ["session": "m1", "note": "n1", "by": "you"]), origin: .remote(.host("mini")))
      settle(service)

      #expect(!answer.ok)
      #expect(answer.error?.contains("Only you can resolve a to-do") == true, "\(answer.error ?? "")")
      #expect(try service.scopeState() == before)
    }
  }

  // MARK: New sessions

  @Test(.timeLimit(.minutes(2)), arguments: [JSON?.none, .string("mini")])
  func aNewSessionFromTheHostStartsOnTheHost(host: JSON?) throws {
    try withReadySessions { service, facts, _ in
      var args: [String: JSON] = ["path": .string("\(facts.home)/work"), "prompt": "hello"]
      args["host"] = host

      let answer = service.handleOnLargeStack(Request(op: "new", args: .object(args)), origin: .remote(.host("mini")))

      #expect(answer.ok, "\(answer.error ?? "")")
      let id = try #require(answer.result?["id"]?.string)
      #expect(answer.result?["host"] == "mini")
      #expect(service.queue.sync { service.entries[id]?.session.host } == "mini")
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [JSON?.none, .string("mini")])
  func aSpawnFromTheHostStartsOnTheHost(host: JSON?) throws {
    try withReadySessions { service, _, _ in
      var args: [String: JSON] = ["repository": "o/n", "branch": "b1", "prompt": "hello"]
      args["host"] = host

      let answer = service.handleOnLargeStack(Request(op: "spawn", args: .object(args)), origin: .remote(.host("mini")))

      #expect(answer.ok, "\(answer.error ?? "")")
      let id = try #require(answer.result?["id"]?.string)
      #expect(answer.result?["host"] == "mini")
      #expect(service.queue.sync { service.entries[id]?.session.host } == "mini")
    }
  }

  /// `twin` names both the local `l2` and mini's `mq7x`, so only the rewrite to mini's exact id lets the op's own
  /// lookup over every session find the parent.
  @Test(.timeLimit(.minutes(2)), arguments: ["new", "spawn"])
  func aNewSessionFromTheHostTakesItsParentAmongTheHostsSessions(op: String) throws {
    try withReadySessions { service, facts, _ in
      let args: [String: JSON] =
        op == "new"
        ? ["path": .string("\(facts.home)/work"), "prompt": "hello", "parent": "twin"]
        : ["repository": "o/n", "branch": "b2", "prompt": "hello", "parent": "twin"]

      let answer = service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")))

      #expect(answer.ok, "\(answer.error ?? "")")
      let id = try #require(answer.result?["id"]?.string)
      #expect(service.queue.sync { service.entries[id]?.session.parent } == "mq7x")
      #expect(service.queue.sync { service.entries[id]?.session.host } == "mini")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["new", "spawn"], ["local", "other"])
  func aNewSessionFromTheHostOnAnotherMachineFailsAndChangesNothing(op: String, host: String) throws {
    try withSessions { service in
      var args = PlannedScope.baseArgs(op)
      args["host"] = .string(host)
      let before = try service.scopeState()

      let answer = service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")))

      #expect(!answer.ok)
      #expect(answer.error?.contains("can start sessions only on mini") == true, "\(answer.error ?? "")")
      #expect(try service.scopeState() == before)
      expectLinksDisconnected(service)
    }
  }

  /// `startSession` checks the parent's host itself, before it makes the folder, so a caller that skipped the scope
  /// still can't give a session on mini a local parent.
  @Test(.timeLimit(.minutes(2)), arguments: ["new", "spawn"])
  func aSessionFromTheHostWithAParentOffTheHostIsNotCreated(op: String) throws {
    try withReadySessions { service, facts, _ in
      let before = try service.scopeState()

      do {
        if op == "new" {
          _ = try onLargeStack {
            try service.newSession(
              NewSession(path: "\(facts.home)/work", prompt: "hello", parent: "l1"), origin: .remote(.host("mini")))
          }
        } else {
          _ = try onLargeStack {
            try service.spawn(
              ["repository": "o/n", "branch": "b3", "prompt": "hello", "parent": "l1"], origin: .remote(.host("mini")))
          }
        }
        Issue.record("\(op) from mini created a session with the local parent l1")
      } catch {
        #expect("\(error)".contains("not on mini"), "\(error)")
      }

      #expect(try service.scopeState() == before)
    }
  }

  /// sbd handles each host request on a connection thread with `LargeStackThread.stackSize` of stack. The tests send
  /// theirs through `handleOnLargeStack` and `onLargeStack`, because a request that starts a session on mini
  /// overflows the 512 KB of a test's own thread.
  @Test(.timeLimit(.minutes(1)))
  func aTestsRequestFromTheHostRunsOnALargeStack() throws {
    try withSessions { service in
      let stack = OSAllocatedUnfairLock<Int?>(initialState: nil)
      service.afterHostAuthorize = { stack.withLock { $0 = pthread_get_stacksize_np(pthread_self()) } }

      let answer = service.handleOnLargeStack(Request(op: "ls"), origin: .remote(.host("mini")))

      #expect(answer.ok, "\(answer.error ?? "")")
      let size = try #require(stack.withLock { $0 }, "the request never reached the op")
      #expect(size >= LargeStackThread.stackSize, "the request ran on \(size / 1024) KB of stack")
      let called = try onLargeStack { pthread_get_stacksize_np(pthread_self()) }
      #expect(called >= LargeStackThread.stackSize, "onLargeStack ran on \(called / 1024) KB of stack")
    }
  }

  // MARK: The recheck

  /// mini's `m1` is removed after `authorize` checked it, and a lookup of `m1` finds another session. `o1` leaves
  /// too, because its name `m1` would make that lookup ambiguous. `afterHostAuthorize` runs off the state queue,
  /// between `authorize` and the op.
  @Test(.timeLimit(.minutes(1)), arguments: m1Requests, Lookalike.allCases)
  private func anOpWhoseSessionWasRemovedAfterTheCheckNeverActsOnALookalike(
    request: (op: String, args: [String: JSON]), lookalike: Lookalike
  ) throws {
    try withSessions { service in
      let afterRemoval = Self.afterTheCheck(in: service, remove: ["m1", "o1"], add: lookalike.session(of: "m1"))

      let answer = service.handleOnLargeStack(
        Request(op: request.op, args: .object(request.args)), origin: .remote(.host("mini")))
      settle(service)

      #expect(!answer.ok)
      #expect(answer.error?.contains("that session is not on mini") == true, "\(answer.error ?? "")")
      let before = try afterRemoval()
      #expect(try service.scopeState() == before)
      expectLinksDisconnected(service)
    }
  }

  /// A `resolve-wait` checks the pane of the session whose claude it can message before the op runs.
  @Test(.timeLimit(.minutes(1)))
  func aResolvedWaitWhoseSessionWasRemovedAfterTheCheckReadsNoPaneOfALookalike() throws {
    let folder = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let (tmux, log) = ("\(folder)/tmux", "\(folder)/log")
    try Data("#!/bin/sh\necho \"$@\" >> '\(log)'\nexit 1\n".utf8).write(to: URL(fileURLWithPath: tmux))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmux)
    let config: [String: JSON] = [
      "claude": "/usr/bin/true", "tmux": .string(tmux), "sessionNames": ["enabled": false],
    ]
    try withHostService(hosts: twoHosts, config: config, sbPath: "/usr/bin/true") { service, _ in
      service.queue.sync { service.entries["m1"] = Service.Entry(session: session("m1", host: "mini", name: "m")) }
      var lookalike = Lookalike.localWithTheId.session(of: "m1")
      lookalike.waits = [Wait(id: "w1", kind: .manual, by: .you, created: 1, then: .notify)]
      let afterRemoval = Self.afterTheCheck(in: service, remove: ["m1"], add: lookalike)

      let answer = service.handleOnLargeStack(
        Request(op: "resolve-wait", args: ["session": "m1", "outcome": "it happened"]), origin: .remote(.host("mini")))

      #expect(answer.error?.contains("that session is not on mini") == true, "\(answer.error ?? "")")
      let before = try afterRemoval()
      #expect(try service.scopeState() == before)
      let pane = service.paneName("m1", .claude)
      let calls = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
      #expect(!calls.contains(pane), "\(calls)")
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: m2Requests, Lookalike.allCases)
  private func anOpWhoseOtherSessionWasRemovedAfterTheCheckNeverActsOnALookalike(
    request: (op: String, args: [String: JSON]), lookalike: Lookalike
  ) throws {
    try withReadySessions { service, _, _ in
      let afterRemoval = Self.afterTheCheck(in: service, remove: ["m2"], add: lookalike.session(of: "m2"))

      let answer = try Self.answerToM2Request(request.op, request.args, in: service)
      settle(service)

      #expect(!answer.ok)
      #expect(answer.error?.contains("that session is not on mini") == true, "\(answer.error ?? "")")
      let before = try afterRemoval()
      #expect(try service.scopeState() == before)
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: ["new", "spawn"], [nil] + Lookalike.allCases.map(Optional.some))
  private func aNewSessionWhoseParentWasRemovedAfterTheCheckIsNotCreated(op: String, lookalike: Lookalike?) throws {
    try withReadySessions { service, facts, _ in
      let checkout = try #require(service.config.hosts["mini"]?.repos["o/n"])
      let args: [String: JSON] =
        op == "new"
        ? ["path": .string("\(facts.home)/work"), "prompt": "hello", "parent": "m1"]
        : ["repository": "o/n", "branch": "b4", "prompt": "hello", "parent": "m1"]
      let gitBefore = try branchesAndWorktrees(checkout)
      let afterRemoval = Self.afterTheCheck(in: service, remove: ["m1"], add: lookalike?.session(of: "m1"))

      let answer = service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")))

      #expect(!answer.ok)
      #expect(answer.error?.contains("not on mini") == true, "\(answer.error ?? "")")
      let before = try afterRemoval()
      #expect(try service.scopeState() == before)
      #expect(try branchesAndWorktrees(checkout) == gitBefore)
    }
  }

  /// The parent can also be removed while sbd makes the folder on the host, after every check before `create`.
  @Test(.timeLimit(.minutes(2)), arguments: Lookalike.allCases)
  private func createRefusesAHostsParentThatIsGoneWhenALookalikeExists(lookalike: Lookalike) throws {
    try withReadySessions { service, facts, _ in
      let cwd = "\(facts.home)/work"
      let site = try #require(service.sites.site(.host("mini")))
      // `create` starts panes only on a host whose panes sbd has read.
      try onLargeStack { try service.awaitSite(site) }
      Self.replace(["m1"], with: lookalike.session(of: "m1"), in: service)
      let before = try service.scopeState()

      do {
        _ = try onQueue(service) {
          try service.create(
            NewSession(path: cwd, prompt: "hello", parent: "m1", host: "mini"), (cwd: cwd, branch: nil, repo: nil),
            origin: .remote(.host("mini")))
        }
        Issue.record("create took a parent that is gone")
      } catch {
        #expect("\(error)".contains("not on mini"), "\(error)")
      }

      #expect(try service.scopeState() == before)
    }
  }

  /// The parent can also be removed after `create`, before `spawn` arms the parent's wait on the child.
  @Test(.timeLimit(.minutes(2)), arguments: Lookalike.allCases)
  private func aSpawnsWaitIsNotArmedOnALookalikeOfItsParent(lookalike: Lookalike) throws {
    try withReadySessions { service, _, _ in
      Self.replace(["m1"], with: lookalike.session(of: "m1"), in: service)
      let before = try service.scopeState()

      do {
        try onQueue(service) {
          try service.armSessionWait(holder: "m1", target: "m2", state: "idle", origin: .remote(.host("mini")))
        }
        Issue.record("a parent that is gone got a wait")
      } catch {
        #expect("\(error)".contains("not on mini"), "\(error)")
      }

      #expect(try service.scopeState() == before)
    }
  }

  /// The child can be removed after `create` too. `armSessionWait` then refuses a wait on whatever a lookup of the
  /// child's id finds. A local session with that id is the target for this Mac, so only a host's row names it.
  @Test(
    .timeLimit(.minutes(2)),
    arguments: [
      (false, nil), (false, .named), (false, .idPrefix),
      (true, nil), (true, .named), (true, .idPrefix), (true, .localWithTheId),
    ] as [(Bool, Lookalike?)])
  private func aSpawnsWaitIsNotArmedOnALookalikeOfItsChild(fromHost: Bool, lookalike: Lookalike?) throws {
    try withReadySessions { service, _, _ in
      Self.replace(["m2"], with: lookalike?.session(of: "m2"), in: service)
      let before = try service.scopeState()

      do {
        try onQueue(service) {
          try service.armSessionWait(
            holder: "m1", target: "m2", state: "done", origin: fromHost ? .remote(.host("mini")) : .mac)
        }
        Issue.record("a child that is gone got a wait")
      } catch {
        #expect("\(error)".contains("no session m2"), "\(error)")
      }

      #expect(try service.scopeState() == before)
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func aSpawnsWaitIsArmedOnItsChild(fromHost: Bool) throws {
    try withReadySessions { service, _, _ in
      try onQueue(service) {
        try service.armSessionWait(
          holder: "m1", target: "m2", state: "done", origin: fromHost ? .remote(.host("mini")) : .mac)
      }

      let waits = service.queue.sync { service.entries["m1"]?.session.waits ?? [] }
      #expect(waits.map(\.session?.id) == ["m2"])
    }
  }

  /// `spawn` reads the checkout on the host before it starts the session, so it checks the parent before that read.
  @Test(.timeLimit(.minutes(2)), arguments: ["new", "spawn"], [nil] + Lookalike.allCases.map(Optional.some))
  private func aNewSessionWhoseParentWasRemovedAfterTheCheckContactsNoHost(op: String, lookalike: Lookalike?) throws {
    try withSessions { service in
      var args = PlannedScope.baseArgs(op)
      args["parent"] = "m1"
      let afterRemoval = Self.afterTheCheck(in: service, remove: ["m1", "o1"], add: lookalike?.session(of: "m1"))

      let answer = service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")))

      #expect(!answer.ok)
      #expect(answer.error?.contains("the parent m1 is not on mini") == true, "\(answer.error ?? "")")
      let before = try afterRemoval()
      #expect(try service.scopeState() == before)
      expectLinksDisconnected(service)
    }
  }

  /// A run in a session whose name is `m2`, or whose id starts with it, names `m2` as its sender. Once `m2` is
  /// removed, a lookup of `m2` finds the run's own session.
  @Test(.timeLimit(.minutes(2)), arguments: claimedM2Requests, [Lookalike.named, .idPrefix])
  private func aRequestWhoseNamedSenderWasRemovedAfterTheCheckNeverRunsAsALookalike(
    request: (op: String, args: [String: JSON]), lookalike: Lookalike
  ) throws {
    try withReadySessions { service, _, _ in
      let sender = lookalike.session(of: "m2")
      Self.replace([], with: sender, in: service)
      let afterRemoval = Self.afterTheCheck(in: service, remove: ["m2"], add: nil)
      let args = request.args.mapValues { $0 == "sender" ? .string(sender.id) : $0 }

      let answer = try Self.answerToM2Request(request.op, args, in: service, placedIn: sender.id)
      settle(service)

      #expect(!answer.ok)
      #expect(answer.error?.contains("the request names m2 as its") == true, "\(answer.error ?? "")")
      let before = try afterRemoval()
      #expect(try service.scopeState() == before)
    }
  }

  /// A second try of a `new` finds the session that the first try saved, and acts on it by its exact id. It never
  /// reads the parent, so the parent's removal doesn't leave that session without a start.
  @Test(.timeLimit(.minutes(2)), arguments: [nil] + Lookalike.allCases.map(Optional.some))
  private func aRetriedStartWhoseParentWasRemovedAfterTheCheckReturnsItsSession(lookalike: Lookalike?) throws {
    try withReadySessions { service, facts, _ in
      let args: [String: JSON] = [
        "path": .string("\(facts.home)/work"), "prompt": "hello", "parent": "m1", "requestId": "r1",
      ]
      let first = try Self.answerToM2Request("new", args, in: service)
      let made = try #require(first.result?["id"]?.string, "\(first.error ?? "")")
      let afterRemoval = Self.afterTheCheck(in: service, remove: ["m1"], add: lookalike?.session(of: "m1"))

      let answer = try Self.answerToM2Request("new", args, in: service)

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(answer.result?["id"]?.string == made)
      let before = try afterRemoval()
      #expect(try service.scopeState().sessions == before.sessions)
    }
  }

  /// With `wait`, `spawn` looks its parent up. `o1` is named `m1`, so while it stays, that lookup finds it, or finds
  /// two sessions with the lookalike by name.
  @Test(.timeLimit(.minutes(2)), arguments: [nil] + Lookalike.allCases.map(Optional.some), [false, true])
  private func aSpawnWithAWaitWhoseParentWasRemovedAfterTheCheckLooksNothingUp(
    lookalike: Lookalike?, o1Stays: Bool
  ) throws {
    try withSessions { service in
      var args = PlannedScope.baseArgs("spawn")
      args["parent"] = "m1"
      args["wait"] = "done"
      let afterRemoval = Self.afterTheCheck(
        in: service, remove: o1Stays ? ["m1"] : ["m1", "o1"], add: lookalike?.session(of: "m1"))

      let answer = service.handleOnLargeStack(Request(op: "spawn", args: .object(args)), origin: .remote(.host("mini")))

      #expect(!answer.ok)
      #expect(answer.error?.contains("the parent m1 is not on mini") == true, "\(answer.error ?? "")")
      let before = try afterRemoval()
      #expect(try service.scopeState() == before)
      expectLinksDisconnected(service)
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aNewSessionFromThisMacWithAnUnknownParentStartsWithoutAParent() throws {
    try withReadySessions { service, _, _ in
      let folder = try #require(service.config.hosts["mini"]?.repos["o/n"])

      let answer = service.handleOnLargeStack(
        Request(op: "new", args: ["path": .string(folder), "prompt": "hello", "parent": "gone"]))

      #expect(answer.ok, "\(answer.error ?? "")")
      let id = try #require(answer.result?["id"]?.string)
      let created = try #require(service.queue.sync { service.entries[id]?.session })
      #expect(created.parent == nil)
      #expect(created.host == nil)
    }
  }

  private static func replace(_ removed: [String], with other: Session?, in service: Service) {
    service.queue.sync {
      for id in removed { service.entries[id] = nil }
      if let other { service.entries[other.id] = Service.Entry(session: other) }
    }
  }

  /// Removes the sessions `removed` and adds `other` between `authorize` and the op of the next request. The result
  /// returns the state right after that, and throws when no request got past `authorize`.
  private static func afterTheCheck(
    in service: Service, remove removed: [String], add other: Session?
  ) -> () throws -> ScopeState {
    let state = OSAllocatedUnfairLock<Result<ScopeState, any Error>?>(initialState: nil)
    service.afterHostAuthorize = {
      replace(removed, with: other, in: service)
      let changed = Result { try service.scopeState() }
      state.withLock { $0 = changed }
    }
    return { try #require(state.withLock { $0 }, "the request never got past the check").get() }
  }

  /// The answer to a row of `m2Requests` or `claimedM2Requests` from mini. A request whose sender sbd finds comes from
  /// a run that it placed in the session `placedIn`.
  private static func answerToM2Request(
    _ op: String, _ args: [String: JSON], in service: Service, placedIn session: String = "m2"
  ) throws -> Response {
    let pid = Int(getpid())
    let caller: Caller =
      Service.unplacedOps.contains(op) ? .inProcess : .client(pid: pid, auditToken: try ownAuditToken())
    return try whileRunning(placed(on: .host("mini"), in: session), pid: pid, in: service) {
      service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")), caller: caller)
    }
  }

  /// A request on a host's socket names its sender only through a `cli` run that sbd started and placed. Any other
  /// client, such as a process on the host that writes to the forward, runs as no session, so the `caller` and
  /// `from` that it names are dropped.
  @Test(.timeLimit(.minutes(1)))
  func aClientOnAHostsSocketThatIsNoCliRunRunsAsNoSession() throws {
    try withSessions { service in
      let origin = RequestOrigin.remote(.host("mini"))
      let me = Caller.client(pid: Int(getpid()), auditToken: try ownAuditToken())
      let named = Request(op: "send", args: ["session": "m1", "text": "hi", "from": "m1", "caller": "m1"])

      #expect(try service.sender(of: "send", origin: origin, caller: me) == .unverified)
      #expect(try service.sender(of: "send", origin: origin, caller: .inProcess) == .unverified)
      let attributed = try service.attributed(named, by: .unverified)
      #expect(attributed.args["from"] == nil)
      #expect(attributed.args["caller"] == nil)
      #expect(attributed.args["insideClaude"] == true)
    }
  }

  /// A `cli` run counts only on its own site's socket, and only while the token from the connect names a live
  /// process, so a client with the pid of a run elsewhere or a reused pid runs as no session.
  @Test(.timeLimit(.minutes(1)))
  func aCliRunCountsOnlyOnItsSiteAndWithALiveToken() throws {
    try withSessions { service in
      let pid = Int(getpid())
      let live = try ownAuditToken()
      var dead = live
      dead.val.7 &+= 1
      let sender = { (client: HostCLIClient, token: audit_token_t) -> Sender in
        try Self.whileRunning(client, pid: pid, in: service) {
          try service.hostSender(
            .host("mini"), .client(pid: pid, auditToken: token), read: service.readSnapshot(onSite:))
        }
      }

      #expect(try sender(Self.placed(on: .host("mini")), live) == .session("m1"))
      #expect(try sender(Self.placed(on: .host("other")), live) == .unverified)
      #expect(try sender(Self.placed(on: .host("mini")), dead) == .unverified)
      #expect(try sender(HostCLIClient(site: .host("mini"), place: nil), live) == .unverified)
    }
  }

  /// A run whose host sbd can't read fails its request and names the host, so a session's `send` never goes out
  /// with no sender. The failure is not kept, so the run's next request reads the host again.
  @Test(.timeLimit(.minutes(1)))
  func aCliRunWhoseHostSbdCantReadFailsItsRequest() throws {
    try withSessions { service in
      let pid = Int(getpid())
      let me = Caller.client(pid: pid, auditToken: try ownAuditToken())
      let unread = HostCLIClient(site: .host("mini"), place: Self.place)
      try Self.whileRunning(unread, pid: pid, in: service) {
        for _ in 0..<2 {
          #expect {
            try service.sender(of: "send", origin: .remote(.host("mini")), caller: me)
          } throws: { error in
            "\(error)".contains("sbd couldn't read mini's processes")
          }
        }
        #expect(unread.session { _ in "m1" } == "m1")
      }
    }
  }

  /// sbd places a `cli` run among the site's own sessions only, so a pane named after a session on another site
  /// places nothing.
  @Test(.timeLimit(.minutes(1)))
  func aCliRunIsPlacedAmongTheSitesOwnSessions() throws {
    try withSessions { service in
      let place = Self.place
      let readWithPane = { (pane: String) -> Service.Snapshot in
        var read = Service.Snapshot()
        read.processes = ProcessTable.parse(
          [
            "1 0 1 /sbin/init", "50 1 50 tmux -S /home/u/.sb/tmux.sock new-session", "100 50 100 -bash",
            "300 100 300 python3 /home/u/.sb/bin/sb-shim cli send",
            "301 300 300 /bin/sh -c read line \(HostPlacement.mark(of: place))",
          ].joined(separator: "\n"))
        read.panes = [pane: PaneRow(pid: 100, dead: false, clients: 0, server: 50)]
        return read
      }
      #expect(service.installAndPlace(place, in: readWithPane("m1-claude"), on: .host("mini")) == "m1")
      #expect(service.installAndPlace(place, in: readWithPane("o1-claude"), on: .host("mini")) == nil)
      #expect(service.installAndPlace(place, in: readWithPane("l1-claude"), on: .host("mini")) == nil)
    }
  }

  /// A host's request of an op in `unplacedOps` runs as no session, even from a placed run.
  @Test(.timeLimit(.minutes(1)))
  func anUnplacedOpFromAPlacedRunRunsAsNoSession() throws {
    try withSessions { service in
      let pid = Int(getpid())
      let me = Caller.client(pid: pid, auditToken: try ownAuditToken())
      let origin = RequestOrigin.remote(.host("mini"))
      try Self.whileRunning(Self.placed(on: .host("mini")), pid: pid, in: service) { () throws in
        for op in ["ls", "get", "events", "group-show", "item"] {
          #expect(try service.sender(of: op, origin: origin, caller: me) == .unverified, "\(op)")
        }
        #expect(try service.sender(of: "send", origin: origin, caller: me) == .session("m1"))
      }
    }
  }

  /// sbd decides the sender of a host's request once, before `afterHostAuthorize` runs. A run whose `sb` exits
  /// there keeps the session that sbd placed it in, so the op runs as that session's or is refused as that
  /// session's. It never runs as no session's.
  @Test(.timeLimit(.minutes(2)), arguments: senderCases)
  func aHostsRequestRunsWithTheSenderThatSbdFoundFirst(row: SenderCase) throws {
    try withSessions { service in
      service.queue.sync { service.entries["m2"] = Service.Entry(session: session("m2", host: "mini")) }
      let pid = Int(getpid())
      let me = Caller.client(pid: pid, auditToken: try ownAuditToken())
      let running = OSAllocatedUnfairLock(initialState: row.exits != .beforeTheRequest)
      if row.exits == .afterSbdFoundTheSender { service.afterHostAuthorize = { running.withLock { $0 = false } } }
      let client = Self.placed(on: .host("mini"))
      if row.isRun { _ = service.hostCLIRunner.register(client, isRunning: { running.withLock { $0 } }) { pid } }
      defer { service.hostCLIRunner.unregister(client, pid: pid) }

      let answer = service.handleOnLargeStack(
        Request(op: row.op, args: .object(row.args)), origin: .remote(.host("mini")), caller: me)
      settle(service)

      if let refusal = row.refusal {
        #expect(!answer.ok)
        #expect(answer.error?.contains(refusal) == true, "\(answer.error ?? "")")
        #expect(try service.logged().isEmpty)
      } else {
        #expect(answer.ok, "\(answer.error ?? "")")
      }
    }
  }

  /// The placement read is a use of the site from before it starts until it ends, so the idle check of a hogli
  /// site never closes the link under it. A run that sbd placed, and a run with no place, read nothing.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "a run with a place whose read answers", "a run with a place whose read throws", "a run that sbd placed",
      "a run with no place",
    ])
  func thePlacementReadIsAUseOfTheSite(row: String) throws {
    try withSessions { service in
      let key = SiteKey.host("mini")
      let pid = Int(getpid())
      let me = Caller.client(pid: pid, auditToken: try ownAuditToken())
      let client =
        switch row {
        case "a run that sbd placed": Self.placed(on: key)
        case "a run with no place": HostCLIClient(site: key, place: nil)
        default: HostCLIClient(site: key, place: Self.place)
        }
      let uses = { service.queue.sync { service.siteStates[key]?.uses ?? 0 } }
      var duringRead: [Int] = []

      let sender = Result {
        try Self.whileRunning(client, pid: pid, in: service) {
          try service.hostSender(key, me) { _ in
            duringRead.append(uses())
            if row.hasSuffix("throws") { throw APIError("no answer") }
            return Service.Snapshot()
          }
        }
      }

      #expect(duringRead == (row.hasPrefix("a run with a place") ? [1] : []))
      #expect(uses() == 0)
      switch row {
      case "a run with a place whose read throws":
        #expect(throws: (any Error).self) { try sender.get() }
      case "a run that sbd placed": #expect(try sender.get() == .session("m1"))
      default: #expect(try sender.get() == .unverified)
      }
    }
  }

  /// A removal that forgets a box during the placement read waits for the read's use of the site to end, and then
  /// drops all that sbd keeps for the site. sbd installs the read inside that use, so the removed box's panes and
  /// processes don't come back.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "a box that stays, whose read answers", "a box forgotten during a read that answers",
      "a box forgotten during a read that throws",
    ])
  func aBoxForgottenDuringThePlacementReadLeavesNothing(row: String) throws {
    try withBoxSessions { service in
      let box = try #require(service.queue.sync { service.entries["b1"]?.session })
      let key = try #require(box.siteKey)
      service.sites.add(key: key, config: try #require(service.config.hosts["boxes"]), destination: "tester@box")
      let pid = Int(getpid())
      let me = Caller.client(pid: pid, auditToken: try ownAuditToken())

      let sender = Result {
        try Self.whileRunning(HostCLIClient(site: key, place: Self.place), pid: pid, in: service) {
          try service.hostSender(key, me) { _ in
            if row.contains("forgotten") { service.queue.sync { service.forgetBox(box) } }
            if row.hasSuffix("throws") { throw APIError("no answer") }
            var read = Service.Snapshot()
            read.taken = 7
            return read
          }
        }
      }

      let (kept, taken) = service.queue.sync {
        (service.siteStates[key] != nil, service.siteStates[key]?.snapshot?.taken)
      }
      #expect(kept == !row.contains("forgotten"))
      #expect(taken == (row.contains("forgotten") ? nil : 7))
      #expect((service.sites.site(key) != nil) == !row.contains("forgotten"))
      if row.hasSuffix("throws") {
        #expect(throws: (any Error).self) { try sender.get() }
      } else {
        #expect(try sender.get() == .unverified)
      }
    }
  }

  static let place = "0123456789abcdef0123456789abcdef"

  /// A `cli` run's client on `site` that sbd already placed in `session`.
  static func placed(on site: SiteKey, in session: String = "m1") -> HostCLIClient {
    let client = HostCLIClient(site: site, place: place)
    _ = client.session { _ in session }
    return client
  }

  /// `body`'s result while `client` is the client of the run with the pid.
  static func whileRunning<T>(
    _ client: HostCLIClient, pid: Int, in service: Service, _ body: () throws -> T
  ) throws -> T {
    _ = service.hostCLIRunner.register(client, isRunning: { true }) { pid }
    defer { service.hostCLIRunner.unregister(client, pid: pid) }
    return try body()
  }

  // MARK: cli

  /// The request's own fields can't set the subprocess's environment.
  @Test(.timeLimit(.minutes(1)))
  func aCliRequestWithAKeyOutsideItsFieldsFailsAndChangesNothing() throws {
    try withSessions(sbPath: builtSb) { service in
      let before = try service.scopeState()

      let answer = service.handleOnLargeStack(
        Request(op: "cli", args: ["argv": ["ls", "--json"], "cwd": "/srv/repo", "env": ["SB_HOME": "/"]]),
        origin: .remote(.host("mini")))

      #expect(!answer.ok)
      #expect(try service.scopeState() == before)
    }
  }
}

/// mini's `repos` name `Secret/Listed`. A PR in `secret/vault`, which they don't name, was read with this Mac's
/// GitHub login, so no copy of it may reach mini.
private let listedHosts: [String: JSON] = [
  "mini": ["kind": "ssh", "destination": .string(LinkBench.destination), "repos": ["Secret/Listed": "~/listed"]],
  "other": ["kind": "ssh", "destination": "haacked@other.local"],
]

/// The text that only the unlisted PR carries.
private let unlistedMarks = ["secret/vault", "Vault sentinel title", "#4242", "pull/4242"]

private func pullRequest(listed: Bool) throws -> JSON {
  let (repo, number, title) =
    listed ? ("secret/listed", 77, "Listed title") : ("secret/vault", 4242, "Vault sentinel title")
  return try JSON(
    encoding: PullRequest(
      id: "PR_\(number)", number: number, url: "https://github.com/\(repo)/pull/\(number)", repo: repo, title: title,
      reviewDecision: .approved, checks: "pass"))
}

extension Service {
  /// Records a `pr` event for the session, as the poller does. It sets the session's PR and logs the event.
  fileprivate func givePR(_ id: String, listed: Bool) throws {
    let pr = try pullRequest(listed: listed)
    queue.sync {
      entries[id]?.facts.prompts = 1
      _ = record(id, "pr", ["pr": pr, "comments": []])
    }
  }
}

/// The verdict and the item that an ask about a decision saves while the unlisted PR's rule gives the session's item.
private let heldReason = "Vault sentinel title (#4242) needs your decisions"
private let heldSummary = "secret/vault pull/4242 asks two decisions"

extension Service {
  /// Records an ask about decision 2 of an open list, as `decision-ask` does. The list's decisions and the question
  /// carry no PR text. Only the saved verdict and item do.
  fileprivate func giveHeldAsk(_ id: String) throws {
    let decisions = [1, 2].map {
      PendingDecision(
        number: $0, header: "D\($0)", question: "Which?", options: [.init(label: "A"), .init(label: "B")])
    }
    let item = TriageItem(
      title: "Vault sentinel title", kind: .decision, summary: heldSummary, decisions: decisions, source: .rule,
      ref: "rule:held")
    let ask = DecisionAsk(
      ref: "rule:held", number: 2, askId: "q1", text: "Why B?", message: "Question about decision 2",
      verdict: .init(state: .needsYou, reason: heldReason), item: item)
    let opened: JSON = ["decisions": try JSON(encoding: decisions), "ref": "rule:held"]
    let asked = try JSON(encoding: ask)
    queue.sync {
      _ = record(id, "decisions_opened", opened)
      _ = record(id, "decision_asked", asked)
    }
  }
}

private func text(_ answer: Response) -> String {
  (answer.result?.text ?? "") + (answer.error ?? "")
}

/// Every answer that mini gets leaves out what this Mac's GitHub login read for a session whose repo mini's
/// `repos` don't name. sbd still polls that PR and shows it on this Mac.
@Suite struct HostGitHubScopeTests {
  // MARK: Summaries

  @Test(.timeLimit(.minutes(1)), arguments: ownRequests)
  func noAnswerToTheHostCarriesAnUnlistedPR(op: String, args: [String: JSON]) throws {
    try withSessions(hosts: listedHosts) { service in
      try service.givePR("m1", listed: false)

      let answer = service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")))

      for mark in unlistedMarks { #expect(!text(answer).contains(mark), "\(op) answered \(mark)") }
    }
  }

  @Test(.timeLimit(.minutes(3)), arguments: ownHostRequests)
  func noAnswerThatWaitsForTheHostCarriesAnUnlistedPR(op: String, args: [String: JSON]) throws {
    try withReadySessions { service, _, _ in
      try service.givePR("m1", listed: false)

      let answer = service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")))

      for mark in unlistedMarks { #expect(!text(answer).contains(mark), "\(op) answered \(mark)") }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func lsOnTheHostLeavesOutAnUnlistedPRAndKeepsAListedOne() throws {
    try withSessions(hosts: listedHosts) { service in
      service.queue.sync { service.entries["m2"] = Service.Entry(session: session("m2", host: "mini")) }
      try service.givePR("m1", listed: false)
      try service.givePR("m2", listed: true)

      let answer = service.handleOnLargeStack(Request(op: "ls"), origin: .remote(.host("mini")))

      let rows = answer.result?.array ?? []
      #expect(rows.first { $0["id"] == "m1" }?["pr"] == nil)
      #expect(rows.first { $0["id"] == "m2" }?["pr"]?["title"] == "Listed title")
      for mark in unlistedMarks { #expect(!text(answer).contains(mark), "ls answered \(mark)") }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theHostGetsNoEarlierPRFromAnUnlistedRepo() throws {
    try withSessions(hosts: listedHosts) { service in
      try service.givePR("m1", listed: false)
      try service.givePR("m1", listed: true)

      let get = service.handleOnLargeStack(Request(op: "get", args: ["session": "m1"]), origin: .remote(.host("mini")))
      let ls = service.handleOnLargeStack(Request(op: "ls"), origin: .remote(.host("mini")))
      let mac = service.handleOnLargeStack(Request(op: "get", args: ["session": "m1"]))

      #expect(get.result?["pr"]?["title"] == "Listed title")
      #expect(get.result?["earlierPRs"] == nil)
      #expect(ls.result?.array?.first { $0["id"] == "m1" }?["earlierPRs"] == nil)
      #expect(mac.result?["earlierPRs"] == [4242])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func thisMacStillSeesTheUnlistedPR() throws {
    try withSessions(hosts: listedHosts) { service in
      try service.givePR("m1", listed: false)

      let get = service.handleOnLargeStack(Request(op: "get", args: ["session": "m1"]))
      let ls = service.handleOnLargeStack(Request(op: "ls"))

      #expect(get.result?["pr"]?["title"] == "Vault sentinel title")
      #expect(ls.result?.array?.first { $0["id"] == "m1" }?["pr"]?["repo"] == "secret/vault")
    }
  }

  // MARK: Events

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func eventsToTheHostLoseTheDataOfAnUnlistedPRAndKeepAListedOne(full: Bool) throws {
    try withSessions(hosts: listedHosts) { service in
      let args: JSON = ["session": "m1", "full": .bool(full)]
      try service.givePR("m1", listed: false)
      let unlisted = service.handleOnLargeStack(Request(op: "events", args: args), origin: .remote(.host("mini")))
      try service.givePR("m1", listed: true)
      let listed = service.handleOnLargeStack(Request(op: "events", args: args), origin: .remote(.host("mini")))

      let first = unlisted.result?.array?.first { $0["kind"] == "pr" }
      #expect(first?["data"] == .object([:]))
      for mark in unlistedMarks { #expect(!text(unlisted).contains(mark), "events answered \(mark)") }
      let shown = listed.result?.array?.filter { $0["kind"] == "pr" }.map { $0["data"]?["pr"]?["title"] }
      #expect(shown == [nil, "Listed title"])
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aGitHubWaitsOutcomeLeavesTheHostsEventsUnlessTheRepoIsListed(full: Bool) throws {
    try withSessions(hosts: listedHosts) { service in
      try service.givePR("m1", listed: false)
      func resolved(_ kind: Wait.Kind, _ outcome: String) throws {
        let wait = try JSON(encoding: Wait(id: "w-\(kind.rawValue)", kind: kind, by: .you, created: 1, then: .notify))
        service.queue.sync { _ = service.record("m1", "wait-resolved", ["wait": wait, "outcome": .string(outcome)]) }
      }
      // The CI outcome resolves last, so it is the one that the facts keep for `get`.
      try resolved(.date, "the date came")
      try resolved(.ci, "Vault sentinel title checks passed")

      let answer = service.handleOnLargeStack(
        Request(op: "events", args: ["session": "m1", "full": .bool(full)]), origin: .remote(.host("mini")))
      let get = service.handleOnLargeStack(Request(op: "get", args: ["session": "m1"]), origin: .remote(.host("mini")))
      let onMac = service.handleOnLargeStack(Request(op: "get", args: ["session": "m1"]))

      #expect(onMac.result?["reason"]?.string?.contains("checks passed") == true, "\(text(onMac))")
      let resolutions = (answer.result?.array ?? []).filter { $0["kind"] == "wait-resolved" }
      #expect(resolutions.map { $0["data"]?["wait"]?["id"] } == ["w-date", "w-ci"])
      #expect(resolutions.map { $0["data"]?["outcome"] } == ["the date came", nil])
      for mark in unlistedMarks {
        #expect(!text(answer).contains(mark), "events answered \(mark)")
        #expect(!text(get).contains(mark), "get answered \(mark)")
      }
    }
  }

  // MARK: The hold of a question about a decision

  /// The saved verdict and item hold the unlisted PR's text. The host gets the session's verdict and item without
  /// the hold, as it gets them without the PR.
  @Test(.timeLimit(.minutes(1)), arguments: ownRequests)
  func noAnswerToTheHostCarriesTheHeldVerdictOrItemOfAnUnlistedPR(op: String, args: [String: JSON]) throws {
    try withSessions(hosts: listedHosts) { service in
      try service.givePR("m1", listed: false)
      try service.giveHeldAsk("m1")
      let onMac = service.handleOnLargeStack(Request(op: "get", args: ["session": "m1"]))
      try #require(onMac.result?["reason"] == .string(heldReason), "\(text(onMac))")
      try #require(onMac.result?["triage"]?["summary"] == .string(heldSummary), "\(text(onMac))")

      let answer = service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")))

      for mark in unlistedMarks { #expect(!text(answer).contains(mark), "\(op) answered \(mark)") }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func eventsToTheHostLoseTheSnapshotsOfAnAskAboutAnUnlistedPR(full: Bool) throws {
    try withSessions(hosts: listedHosts) { service in
      try service.givePR("m1", listed: false)
      try service.giveHeldAsk("m1")

      let answer = service.handleOnLargeStack(
        Request(op: "events", args: ["session": "m1", "full": .bool(full)]), origin: .remote(.host("mini")))

      let asked = try #require(answer.result?.array?.first { $0["kind"] == "decision_asked" }, "\(text(answer))")
      #expect(asked["data"] == .object([:]))
      for mark in unlistedMarks { #expect(!text(answer).contains(mark), "events answered \(mark)") }
    }
  }

  // MARK: Waits

  @Test(.timeLimit(.minutes(1)), arguments: ["ci", "review", "approval", "merge", "queue"])
  func aGitHubWaitFromTheHostOnAnUnlistedRepoIsRefused(kind: String) throws {
    try withSessions(hosts: listedHosts) { service in
      try service.givePR("m1", listed: false)
      let before = try service.scopeState()
      var args: [String: JSON] = ["session": "m1", "kind": .string(kind), "target": "4242"]
      if ["review", "approval"].contains(kind) { args["who"] = "bob" }

      let answer = service.handleOnLargeStack(Request(op: "wait", args: .object(args)), origin: .remote(.host("mini")))

      #expect(!answer.ok)
      #expect(answer.error?.contains("repos of mini") == true, "\(answer.error ?? "")")
      #expect(try service.scopeState() == before)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aGitHubWaitFromTheHostOnASessionWithNoKnownRepoIsRefused() throws {
    try withSessions(hosts: listedHosts) { service in
      let answer = service.handleOnLargeStack(
        Request(op: "wait", args: ["session": "m1", "kind": "ci", "target": "12"]), origin: .remote(.host("mini")))

      #expect(!answer.ok)
      #expect(answer.error?.contains("repos of mini") == true, "\(answer.error ?? "")")
    }
  }

  /// Before a PR exists, the poller takes the repo from the branch's tracking remote, which the box chooses.
  @Test(.timeLimit(.minutes(1)))
  func aGitHubWaitFromTheHostWhoseOriginIsListedButThatHasNoPRIsRefused() throws {
    try withSessions(hosts: listedHosts) { service in
      let originCounts = service.queue.sync {
        let session = service.entries["m1"]!.session
        let site = service.site(for: session)
        let checkout = service.checkout(session) ?? session.cwd
        if session.repo == nil { service.checkouts[SitePath(session.cwd, at: site)] = (checkout, nowMs(), false) }
        service.repositories[SitePath(checkout, at: site)] = Service.CheckoutOrigin(
          github: "Secret/Listed", gitlab: nil, readMs: nowMs(), failed: false)
        return service.showsGitHub("m1", to: .remote(.host("mini")))
      }
      #expect(originCounts, "the origin remote should name the listed repo")
      let before = try service.scopeState()

      let answer = service.handleOnLargeStack(
        Request(op: "wait", args: ["session": "m1", "kind": "ci", "target": "12"]), origin: .remote(.host("mini")))

      #expect(!answer.ok)
      #expect(answer.error?.contains("PR open") == true, "\(answer.error ?? "")")
      #expect(try service.scopeState() == before)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aGitHubWaitFromTheHostOnAListedRepoIsSet() throws {
    try withSessions(hosts: listedHosts) { service in
      try service.givePR("m1", listed: true)

      let answer = service.handleOnLargeStack(
        Request(op: "wait", args: ["session": "m1", "kind": "ci", "target": "77"]), origin: .remote(.host("mini")))

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(service.queue.sync { service.entries["m1"]?.session.waits?.map(\.kind) } == [.ci])
    }
  }

  /// A deploy wait that names a service reads the charts repo, which mini's `repos` don't list.
  @Test(.timeLimit(.minutes(1)))
  func aDeployWaitWithAServiceFromTheHostIsRefusedWhenTheHostDoesNotListCharts() throws {
    try withSessions(hosts: listedHosts) { service in
      try service.givePR("m1", listed: true)
      let before = try service.scopeState()

      let answer = service.handleOnLargeStack(
        Request(op: "wait", args: ["session": "m1", "kind": "deploy", "target": "77", "service": "vault-api"]),
        origin: .remote(.host("mini")))

      #expect(!answer.ok)
      #expect(answer.error?.contains(Wait.chartsRepository) == true, "\(answer.error ?? "")")
      #expect(try service.scopeState() == before)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aGitHubWaitFromThisMacOnAnUnlistedRepoIsSet() throws {
    try withSessions(hosts: listedHosts) { service in
      try service.givePR("m1", listed: false)

      let answer = service.handleOnLargeStack(
        Request(op: "wait", args: ["session": "m1", "kind": "ci", "target": "4242"]))

      #expect(answer.ok, "\(answer.error ?? "")")
    }
  }

  // MARK: The digest of a parent on the host

  /// mini's `m1` started `m2`, whose PR is in an unlisted repo, and `m3`, whose PR is in a listed one.
  @Test(.timeLimit(.minutes(1)))
  func aParentOnTheHostSeesOnlyItsChildrensListedPRsInItsDigest() throws {
    try withSessions(hosts: listedHosts) { service in
      service.queue.sync {
        for id in ["m2", "m3"] {
          var child = session(id, host: "mini")
          child.parent = "m1"
          service.entries[id] = Service.Entry(session: child)
        }
      }
      try service.givePR("m2", listed: false)
      try service.givePR("m3", listed: true)

      let heard = service.queue.sync { service.digest("m1", now: nowMs()) ?? "" }

      #expect(heard.contains("m3 (m3): opened PR #77"), "\(heard)")
      for mark in unlistedMarks { #expect(!heard.contains(mark), "\(heard)") }
    }
  }

  /// A host's hook answer never reaches claude, so a stamped prompt must leave the child's change unheard for the
  /// next prompt that does reach the parent.
  @Test(.timeLimit(.minutes(1)))
  func aStampedPromptOfAParentOnTheHostLeavesItsChildrensChangesUnheard() throws {
    try withSessions(hosts: listedHosts) { service in
      service.queue.sync {
        var child = session("m3", host: "mini")
        child.parent = "m1"
        service.entries["m3"] = Service.Entry(session: child)
      }
      try service.givePR("m3", listed: true)
      let stamp = HostEventStamp(
        id: try #require(HostEventID("00000001700000000000-4242-0001")), site: .host("mini"), t: 2_000)
      let args: JSON = ["session": "m1", "payload": ["hook_event_name": "UserPromptSubmit", "prompt": "next"]]

      let answered = try service.queue.sync { try service.hook(args, stamp: stamp) }

      #expect(answered?.answer == [:], "\(String(describing: answered?.answer.text))")
      let heard = service.queue.sync { service.digest("m1", now: nowMs()) ?? "" }
      #expect(heard.contains("m3 (m3): opened PR #77"), "\(heard)")
    }
  }

  /// sbd remembers every PR that a child had across a restart, so the child's return to an earlier PR tells its
  /// parent on the host nothing new.
  @Test(.timeLimit(.minutes(1)))
  func aParentOnTheHostHearsNothingWhenItsChildReturnsToAnEarlierPRAfterARestart() throws {
    try withSessions(hosts: listedHosts) { service in
      service.queue.sync {
        var child = session("m3", host: "mini")
        child.parent = "m1"
        service.entries["m3"] = Service.Entry(session: child)
      }
      func give(_ number: Int) throws {
        let pr = try JSON(
          encoding: PullRequest(
            id: "PR_\(number)", number: number, url: "https://github.com/secret/listed/pull/\(number)",
            repo: "secret/listed", title: "Listed \(number)"))
        service.queue.sync {
          service.entries["m3"]?.facts.prompts = 1
          _ = service.record("m3", "pr", ["pr": pr, "comments": []])
        }
      }
      try give(77)
      try give(78)
      service.queue.sync { service.seedParentMarks(now: nowMs()) }
      try give(77)
      let heard = service.queue.sync { service.digest("m1", now: nowMs()) ?? "" }

      #expect(!heard.contains("opened PR #77"), "\(heard)")
    }
  }

  // MARK: Messages to the host's session

  @Test(.timeLimit(.minutes(1)))
  func aDependencyMessageReachesTheHostsSessionOnlyForAListedRepo() throws {
    try withSessions(hosts: listedHosts) { service in
      service.queue.sync { service.entries["m2"] = Service.Entry(session: session("m2", host: "mini")) }
      try service.givePR("m1", listed: false)
      try service.givePR("m2", listed: true)
      let args: (String) -> JSON = {
        ["session": .string($0), "message": "secret/vault#4242 merged", "dependencies": []]
      }

      let unlisted = try service.queue.sync { try service.dependencyResolved(args("m1")) }
      let listed = Result { try service.queue.sync { try service.dependencyResolved(args("m2")) } }

      #expect(unlisted["id"] == "m1")
      let sent = try service.logged().filter { $0.kind == "sent" }.map(\.session)
      #expect(!sent.contains("m1"))
      // A send to mini's session with no link either records the message or fails trying.
      if case .success = listed { #expect(sent.contains("m2")) }
    }
  }
}

/// A `cli` request from mini that runs the built `sb` with the argv.
private func cliRequest(_ argv: [String], session: String? = "m1") -> Request {
  var args: [String: JSON] = ["argv": .array(argv.map(JSON.string)), "cwd": "/srv/repo"]
  if let session { args["session"] = .string(session) }
  return Request(op: "cli", args: .object(args))
}

/// The exit status and the two streams of a `cli` answer.
private func cliOutput(_ answer: Response) throws -> (status: Int?, stdout: Data, stderr: Data) {
  try #require(answer.ok, "the cli request failed: \(answer.error ?? "")")
  let result = try #require(answer.result)
  let stdout = try #require(Data(base64Encoded: result["stdout"]?.string ?? "-"), "stdout is not base64")
  let stderr = try #require(Data(base64Encoded: result["stderr"]?.string ?? "-"), "stderr is not base64")
  return (result["status"]?.int, stdout, stderr)
}

/// The `cli` request through the real `sb` under the real profile. The subprocess's requests come back on mini's
/// socket, which the test's listener serves.
@Suite struct HostScopeCLITests {
  /// `l1` is the local session's id and also `m1`'s name, and `local` is the local session's name.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (["send", "l1", "hi"], "send", ["session": "l1", "text": "hi"]),
      (["send", "local", "hi"], "send", ["session": "local", "text": "hi"]),
      (["get", "l1", "--json"], "get", ["session": "l1"]),
      (["get", "o1", "--json"], "get", ["session": "o1"]),
    ] as [([String], String, [String: JSON])])
  func aCliRequestGetsTheRefusalOfTheSameRawRequestAndChangesNothing(
    argv: [String], op: String, args: [String: JSON]
  ) throws {
    try withSessions(sbPath: builtSb) { service in
      try HostServer.listen(service: service, key: .host("mini")).run()
      let before = try service.scopeState()

      let raw = service.handleOnLargeStack(Request(op: op, args: .object(args)), origin: .remote(.host("mini")))
      let cli = try cliOutput(service.handleOnLargeStack(cliRequest(argv), origin: .remote(.host("mini"))))
      settle(service)

      let refusal = try #require(raw.error, "the raw request was not refused")
      #expect(refusal.contains("that session is not on mini"), "\(refusal)")
      #expect(cli.status == 1)
      #expect(cli.stdout.isEmpty, "\(String(decoding: cli.stdout, as: UTF8.self))")
      #expect(String(decoding: cli.stderr, as: UTF8.self) == "sb: \(refusal)\n")
      #expect(try service.scopeState() == before)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func getForTheHostsOwnSessionThroughCliPrintsTheAnswerOfTheRawRequest() throws {
    try withSessions(sbPath: builtSb) { service in
      try HostServer.listen(service: service, key: .host("mini")).run()
      // A `get` starts a lookup of m1's checkout unless sbd has read it, and the answer changes when the lookup
      // ends. A read far in the future keeps the shared clock, which other tests advance, from starting one.
      service.queue.sync {
        let m1 = service.entries["m1"]!.session
        service.checkouts[SitePath(m1.cwd, at: service.site(for: m1))] = (nil, Int64.max / 2, false)
      }

      let raw = service.handleOnLargeStack(Request(op: "get", args: ["session": "m1"]), origin: .remote(.host("mini")))
      let cli = try cliOutput(
        service.handleOnLargeStack(cliRequest(["get", "m1", "--json"]), origin: .remote(.host("mini"))))

      let roots = service.benchRoots()
      #expect(cli.status == 0, "\(String(decoding: cli.stderr, as: UTF8.self))")
      let printed = JSON.parse(String(decoding: cli.stdout, as: UTF8.self))
      #expect(comparable(printed, roots) == comparable(raw.result, roots))
    }
  }

  /// Claude on a host mostly runs the commands without `--json`, whose text formats dates and names under the
  /// sandbox.
  @Test(.timeLimit(.minutes(1)), arguments: [["get", "m1"], ["ls"]])
  func aCommandWithoutJSONPrintsTheHostsSessionThroughCli(argv: [String]) throws {
    try withSessions(sbPath: builtSb) { service in
      try HostServer.listen(service: service, key: .host("mini")).run()

      let cli = try cliOutput(service.handleOnLargeStack(cliRequest(argv), origin: .remote(.host("mini"))))

      let printed = String(decoding: cli.stdout, as: UTF8.self)
      #expect(cli.status == 0, "\(String(decoding: cli.stderr, as: UTF8.self))")
      #expect(printed.contains("m1"), "\(printed)")
      #expect(!printed.contains("o1"), "\(printed)")
    }
  }

  /// The runner stops a program whose output passes its cap, so the box's shim knows that `sb` did not end on its own.
  @Test(.timeLimit(.minutes(1)), arguments: [(4, false), (HostCLIRunner.streamCap + 1, true)])
  func aCliAnswerSaysWhetherSbdStoppedTheCommand(bytes: Int, stopped: Bool) throws {
    try withSessions(sbPath: builtSb) { service in
      service.hostCLIRunner = HostCLIRunner(program: "/usr/bin/head")
      try HostServer.listen(service: service, key: .host("mini")).run()

      let answer = service.handleOnLargeStack(
        cliRequest(["-c", String(bytes), "/dev/zero"]), origin: .remote(.host("mini")))

      #expect(try cliOutput(answer).status == (stopped ? 1 : 0))
      #expect(answer.result?["interrupted"] == .bool(stopped))
    }
  }

  /// A client on mini sends `cli` requests whose answers are far larger than a socket's buffer and never reads
  /// them. Each unread answer keeps its run's slot until its write ends, so a ninth request is refused instead
  /// of piling up another answer. The write gives up after the send timeout, which closes the connection and
  /// frees the slot.
  @Test(.timeLimit(.minutes(1)))
  func cliAnswersThatAClientNeverReadsHoldTheirSlotsUntilTheWriteTimesOut() throws {
    try withSessions(sbPath: builtSb) { service in
      service.hostCLIRunner = HostCLIRunner(program: "/usr/bin/head")
      service.hostSendTimeoutSeconds = 4
      try HostServer.listen(service: service, key: .host("mini")).run()
      let socket = service.home.hostSocket(.host("mini"))
      let line = Data(
        (#"{"op":"cli","args":{"argv":["-c","4000000","/dev/zero"],"cwd":"/srv/repo"}}"# + "\n").utf8)
      /// Sends one request and reads its whole answer.
      func ask() throws -> Response {
        let fd = try UnixSocket.connect(path: socket, timeout: 30)
        defer { close(fd) }
        try UnixSocket.write(fd, line)
        var reader = UnixSocket.LineReader(fd: fd)
        let answer = try #require(try reader.next(), "sbd closed the connection")
        return try JSONCoding.decoder.decode(Response.self, from: answer)
      }

      let silent = try (0..<8).map { _ in
        let fd = try UnixSocket.connect(path: socket, timeout: 30)
        try UnixSocket.write(fd, line)
        return fd
      }
      defer { silent.forEach { close($0) } }
      // sbd is still writing an answer that has begun to arrive. Its run holds its slot until the write ends.
      let writing = waitUntil(seconds: 6) {
        var ready = silent.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        return poll(&ready, nfds_t(ready.count), 0) == silent.count
      }
      try #require(writing, "the eight answers did not all begin")
      let refused = try ask()

      #expect(refused.error == "too many sb commands from mini are running", "\(refused)")
      // A read would let a write go on, so the test reads nothing until every write has had twice its 4 s.
      // The write that stalls first returns its partial count. The next write times out.
      // The reads below then show whether sbd hung up.
      _ = waitUntil(seconds: 12) {
        var ends = silent.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        _ = poll(&ends, nfds_t(ends.count), 0)
        return ends.allSatisfy { $0.revents & Int16(POLLHUP) != 0 }
      }
      for fd in silent {
        var received = 0
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var n = 0
        repeat {
          n = recv(fd, &buffer, buffer.count, 0)
          received += max(n, 0)
        } while n > 0
        #expect(n == 0, "sbd did not close the connection: \(UnixSocket.errnoText())")
        #expect(received < 4_000_000, "the client got the whole answer of \(received) bytes")
      }
      let freed = try ask()
      #expect(freed.ok, "\(freed.error ?? "")")
    }
  }

  /// The subprocess's own request needs the state queue. A `cli` request that held the queue would keep that
  /// request waiting past the one-second deadline, and the runner would end `sb` with status 1.
  @Test(.timeLimit(.minutes(1)))
  func sbGetThroughCliAnswersWithinAOneSecondDeadlineBecauseCliNeverHoldsTheStateQueue() throws {
    try withSessions(sbPath: builtSb) { service in
      try HostServer.listen(service: service, key: .host("mini")).run()
      service.hostCLIRunner = HostCLIRunner(program: service.sbPath, deadline: 1)

      let cli = try cliOutput(
        service.handleOnLargeStack(cliRequest(["get", "m1", "--json"]), origin: .remote(.host("mini"))))

      #expect(cli.status == 0, "\(String(decoding: cli.stderr, as: UTF8.self))")
      #expect(JSON.parse(String(decoding: cli.stdout, as: UTF8.self))?["id"] == "m1")
    }
  }
}

/// The listener of a host's socket on this Mac.
@Suite struct HostScopeListenerTests {
  @Test func aSocketPathOver103BytesIsRefusedWithItsLengthAndTheLimit() throws {
    let long = Home(path: "/tmp/" + String(repeating: "x", count: 79))
    let path = long.hostSocket(.host("mini"))
    try #require(path.utf8.count == 104)

    #expect {
      try HostServer.socketPath(for: .host("mini"), in: long)
    } throws: { error in
      let text = "\(error)"
      return text.contains(path) && text.contains("104 bytes") && text.contains("at most 103")
    }
  }

  @Test func aSocketPathOf103BytesIsTaken() throws {
    let home = Home(path: "/tmp/" + String(repeating: "x", count: 78))

    let path = try HostServer.socketPath(for: .host("mini"), in: home)

    #expect(path.utf8.count == 103)
    #expect(path == "\(home.path)/hosts/mini/sbd.sock")
  }

  @Test(.timeLimit(.minutes(1)))
  func theListenerMakesTheHostsFolderForThisUserOnly() throws {
    try withHostService { service, home in
      try FileManager.default.createDirectory(
        atPath: "\(home.path)/hosts/mini", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])

      _ = try HostServer.listen(service: service, key: .host("mini"))

      for folder in [home.hostsFolder, "\(home.hostsFolder)/mini"] {
        let mode = try #require(
          try FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue == 0o700, "\(folder)")
      }
      var info = stat()
      #expect(lstat(home.hostSocket(.host("mini")), &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK)
    }
  }

  /// A link in place of the folder would put the socket where another user may reach it.
  @Test(.timeLimit(.minutes(1)), arguments: ["hosts", "hosts/mini"])
  func theListenerRefusesALinkInPlaceOfItsFolder(linked: String) throws {
    try withHostService { service, home in
      let elsewhere = "\(home.path)/elsewhere"
      try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
      if linked == "hosts/mini" {
        try FileManager.default.createDirectory(atPath: home.hostsFolder, withIntermediateDirectories: true)
      }
      try FileManager.default.createSymbolicLink(atPath: "\(home.path)/\(linked)", withDestinationPath: elsewhere)

      #expect(throws: (any Error).self) { try HostServer.listen(service: service, key: .host("mini")) }

      #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere).isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHostWhoseSocketCantListenFailsItsSetupWithTheReason() throws {
    try withHostService { service, home in
      try "not a folder".write(toFile: home.hostsFolder, atomically: true, encoding: .utf8)

      HostServer.start(service: service)

      let problem = try #require(service.sites.site(.host("mini"))?.listenerProblem)
      #expect(problem.contains(home.hostsFolder))
    }
  }
}
