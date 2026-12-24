import Foundation
import SwitchboardCore
import Testing

/// `sb wait --block` sets a wait, waits for sbd to resolve it, prints the
/// `wait-resolved` event, and exits 0 resolved, 2 timed out, 3 sbd
/// unreachable, or 1 for anything else.
@Suite(.blocking(timeLimit: .seconds(120))) struct BlockingWaitTests {
  static let charts = "PostHog/charts"
  static let branch = "haacked/cdp-dlq-runbook-lookup-step"

  /// A session on the branch of PostHog/charts#18303, whose PR the poller has read.
  func chartsSession(_ sbd: Instance) throws -> SessionSummary {
    let s = try sbd.session(in: BlockingWaitTests.charts, branch: BlockingWaitTests.branch)
    try sbd.poll()
    return s
  }

  /// Starts `sb wait` with the arguments in the background.
  func block(_ sbd: Instance, _ args: [String], env: [String: String] = [:]) throws -> BackgroundSb {
    try BackgroundSb(sbd, ["wait"] + args, env: env)
  }

  /// Waits until the session shows the blocked wait, checks that sb still
  /// blocks, and returns the wait's id. `others` are the ids of the session's
  /// waits from before.
  func blockedWaitId(_ sbd: Instance, _ s: SessionSummary, _ blocked: BackgroundSb, others: [String] = [])
    throws -> String
  {
    let waiting = try sbd.waitFor(s.id, "the blocked wait") { $0.waits.count == others.count + 1 }
    try #require(blocked.isRunning, "sb wait --block exited before its wait resolved")
    return try #require(waiting.waits.first { !others.contains($0.id) }?.id)
  }

  /// A blocked manual wait on the session, and its id.
  func blockOnManual(_ sbd: Instance, _ s: SessionSummary, env: [String: String] = [:], others: [String] = [])
    throws -> (BackgroundSb, String)
  {
    let blocked = try block(sbd, [s.id, "--block", "--kind", "manual", "--note", "ask Alex"], env: env)
    return (blocked, try blockedWaitId(sbd, s, blocked, others: others))
  }

  /// Checks that sbd sent the session nothing after `mark`, and that its state
  /// and reason are those of `idle`.
  func expectUntouched(_ sbd: Instance, _ s: SessionSummary, like idle: SessionSummary, after mark: Int64) throws {
    let after = try kinds(sbd, s, after: mark)
    #expect(!after.contains("sent"))
    #expect(!after.contains("UserPromptSubmit"))
    let session = try sbd.get(s.id)
    #expect(session.waits.isEmpty)
    #expect(session.state == idle.state)
    #expect(session.reason == idle.reason)
  }

  /// The kinds of the session's events after `mark`.
  func kinds(_ sbd: Instance, _ s: SessionSummary, after mark: Int64) throws -> [String] {
    try sbd.events(s.id, after: mark).map(\.kind)
  }

  func event(_ stdout: String) throws -> Event {
    try JSONCoding.decode(Event.self, from: stdout.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  /// Records `Event.defaultLimit` notes, `note 0` first, in one commit. The next answer that sb gets then holds as many
  /// events as one answer can.
  func appendFullAnswer(_ sbd: Instance, _ s: SessionSummary) throws {
    let store = try Store(path: sbd.home.database)
    try store.transaction {
      for i in 0..<Event.defaultLimit {
        _ = try store.append(Event(session: s.id, t: nowMs(), kind: "note", data: ["text": .string("note \(i)")]))
      }
    }
  }

  // MARK: Resolution

  /// The skills run `sb wait --block` inside the session, with no session argument.
  @Test func aBlockedManualWaitPrintsTheResolvedEventAndSendsNoMessage() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let idle = try sbd.get(s.id)
    let blocked = try block(
      sbd, ["--block", "--kind", "manual", "--note", "ask Alex"], env: ["SB_SESSION_ID": s.id, "CLAUDECODE": "1"])
    let id = try blockedWaitId(sbd, s, blocked)
    let before = try sbd.lastEventId(s.id)
    // The outcome is longer than `Event.slimStringLimit`. A wait that read slimmed events would print it cut.
    let outcome = "Alex answered " + String(repeating: "x", count: Event.slimStringLimit)

    try sbd.sb("wait", s.id, "--id", id, "--resolve", outcome)
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    let e = try event(r.stdout)
    #expect(e.kind == "wait-resolved")
    #expect(e.session == s.id)
    #expect(e.data["wait"]?["id"]?.string == id)
    #expect(e.data["wait"]?["then"]?.string == "caller")
    #expect(e.data["outcome"]?.string == outcome)
    try expectUntouched(sbd, s, like: idle, after: before)
  }

  @Test func aBlockedCIWaitReturnsOnceTwoPollsReadPassingChecks() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let s = try chartsSession(sbd)
    github.checks(18303, "PENDING")
    let idle = try sbd.get(s.id)
    let blocked = try block(sbd, [s.id, "--block", "--kind", "ci"])
    let id = try blockedWaitId(sbd, s, blocked)
    let before = try sbd.lastEventId(s.id)

    github.checks(18303, "SUCCESS")
    #expect(try sbd.poll()["resolved"]?.int == 0)
    #expect(blocked.isRunning)
    #expect(try sbd.poll()["resolved"]?.int == 1)
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    let e = try event(r.stdout)
    #expect(e.kind == "wait-resolved")
    #expect(e.data["wait"]?["id"]?.string == id)
    #expect(e.data["outcome"]?.string == "the checks passed")
    try expectUntouched(sbd, s, like: idle, after: before)
  }

  /// `--since` lets a loop of timed slices count a review that landed between
  /// two slices' waits.
  @Test func aBlockedBotReviewWaitWithSinceResolvesOnAReviewFromBeforeTheWait() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let s = try chartsSession(sbd)
    github.review(18303, by: "greptile-apps", "COMMENTED", at: stamp(-60), bot: true)
    let blocked = try block(
      sbd, ["--block", "--kind", "bot-review", "--who", "greptile-apps", "--since", stamp(-120)],
      env: ["SB_SESSION_ID": s.id, "CLAUDECODE": "1"])
    _ = try blockedWaitId(sbd, s, blocked)

    #expect(try sbd.poll()["resolved"]?.int == 1)
    let r = try blocked.finish(within: 15)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try event(r.stdout).data["outcome"]?.string == "greptile-apps reviewed")
  }

  /// The same review, dated before the wait, counts only with `--since`.
  @Test(arguments: [true, false])
  func aBotReviewWaitCountsAReviewFromBeforeTheWaitOnlyWithSince(_ withSince: Bool) throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let s = try chartsSession(sbd)
    github.review(18303, by: "greptile-apps", "COMMENTED", at: stamp(-60), bot: true)
    var args = ["wait", s.id, "--kind", "bot-review", "--who", "greptile-apps", "--then", "notify"]
    if withSince { args += ["--since", stamp(-120)] }
    try sbd.sb(args)

    #expect(try sbd.poll()["resolved"]?.int == (withSince ? 1 : 0))
    #expect(try sbd.get(s.id).waits.count == (withSince ? 0 : 1))
  }

  // MARK: Ending without a resolution

  @Test func aTimedOutBlockedWaitExits2AndClearsTheWait() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.withGitHub(github)
    let s = try chartsSession(sbd)
    github.checks(18303, "PENDING")
    let before = try sbd.lastEventId(s.id)
    let start = Date()

    let blocked = try block(sbd, [s.id, "--block", "--timeout", "1", "--kind", "ci"])
    let r = try blocked.finish(within: 15)

    #expect(Date().timeIntervalSince(start) >= 0.9)
    #expect(blocked.terminationReason == .exit)
    #expect(r.status == 2, Comment(rawValue: r.stderr))
    #expect(try sbd.get(s.id).waits.isEmpty)
    let set = try #require(try sbd.events(s.id, after: before).first { $0.kind == "wait" })
    let id = try #require(set.data["wait"]?["id"]?.string)
    let cleared = try sbd.events(s.id, after: before).filter { $0.kind == "wait-cleared" }
    #expect(cleared.contains { $0.data["waits"]?.array?.contains(.string(id)) == true })

    github.checks(18303, "SUCCESS")
    #expect(try sbd.poll()["resolved"]?.int == 0)
    #expect(try sbd.poll()["resolved"]?.int == 0)
    let after = try kinds(sbd, s, after: before)
    #expect(!after.contains("wait-resolved"))
    #expect(!after.contains("sent"))
  }

  /// Claude Code's Bash tool timeout sends SIGTERM.
  @Test(arguments: [(SIGINT, 130), (SIGTERM, 143), (SIGHUP, 129)] as [(Int32, Int32)])
  func aSignalClearsTheWaitAndExits128PlusTheSignal(_ signal: Int32, _ status: Int32) throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let (blocked, id) = try blockOnManual(sbd, s)
    let before = try sbd.lastEventId(s.id)

    kill(blocked.pid, signal)
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == status, Comment(rawValue: r.stderr))
    #expect(try sbd.get(s.id).waits.isEmpty)
    let cleared = try sbd.events(s.id, after: before).filter { $0.kind == "wait-cleared" }
    #expect(cleared.contains { $0.data["waits"]?.array?.contains(.string(id)) == true })
  }

  /// SIGSTOP keeps sb from reading events, so the wait resolves before sb
  /// handles SIGTERM and its clear finds the wait gone.
  @Test func aWaitThatResolvedBeforeTheSignalExits0WithTheEvent() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let (blocked, id) = try blockOnManual(sbd, s)

    kill(blocked.pid, SIGSTOP)
    try sbd.sb("wait", s.id, "--id", id, "--resolve", "Alex answered")
    kill(blocked.pid, SIGTERM)
    kill(blocked.pid, SIGCONT)
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try event(r.stdout).data["wait"]?["id"]?.string == id)
  }

  /// The proxy holds the answer that has the event, so the signal arrives while sb reads it.
  @Test func aSignalWhileSbReadsTheResolvedEventExits0WithTheEvent() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let proxy = try HoldingProxy(sbd, holding: "wait-resolved")
    let (blocked, id) = try blockOnManual(sbd, s, env: ["SB_HOME": proxy.home.path])

    try sbd.sb("wait", s.id, "--id", id, "--resolve", "Alex answered")
    try sbd.waitFor("sb's read of the wait-resolved event") { proxy.isHolding }
    kill(blocked.pid, SIGTERM)
    // A signal handler on another thread would start to exit in this time.
    usleep(500_000)
    proxy.release()
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try event(r.stdout).data["wait"]?["id"]?.string == id)
  }

  /// The proxy holds the answer that has the new wait, so the signal arrives before sb knows the wait's id. The
  /// timeout passes before the release, and the signal still sets the exit code.
  @Test func aSignalWhileSbdSetsTheWaitClearsItAndExits143() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let proxy = try HoldingProxy(sbd, holding: #""then":"caller""#)
    let blocked = try block(
      sbd, [s.id, "--block", "--timeout", "1", "--kind", "manual", "--note", "ask Alex"],
      env: ["SB_HOME": proxy.home.path])

    try sbd.waitFor("sbd's answer to the wait request") { proxy.isHolding }
    #expect(try sbd.get(s.id).waits.count == 1)
    kill(blocked.pid, SIGTERM)
    usleep(1_200_000)
    proxy.release()
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == 143, Comment(rawValue: r.stderr))
    #expect(try sbd.get(s.id).waits.isEmpty)
  }

  /// The proxy holds the answer that has the new wait, so both signals arrive before sb takes either.
  @Test(
    .needsMacOS("kqueue, which reports pending signals in the order they came"),
    arguments: [(SIGTERM, SIGHUP, 143), (SIGHUP, SIGTERM, 129)] as [(Int32, Int32, Int32)])
  func theFirstOfTwoSignalsSetsTheExitCode(_ first: Int32, _ second: Int32, _ status: Int32) throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let proxy = try HoldingProxy(sbd, holding: #""then":"caller""#)
    let blocked = try block(
      sbd, [s.id, "--block", "--kind", "manual", "--note", "ask Alex"], env: ["SB_HOME": proxy.home.path])

    try sbd.waitFor("sbd's answer to the wait request") { proxy.isHolding }
    kill(blocked.pid, first)
    kill(blocked.pid, second)
    proxy.release()
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == status, Comment(rawValue: r.stderr))
    #expect(try sbd.get(s.id).waits.isEmpty)
  }

  /// The proxy holds a full answer of other events. sb then clears the wait before it asks for more events, for a
  /// signal and for a timeout that passed during the read.
  @Test(arguments: [(SIGTERM, 143), (nil, 2)] as [(Int32?, Int32)])
  func aSignalOrTimeoutDuringAFullAnswerClearsTheWaitBeforeTheNextRead(_ signal: Int32?, _ status: Int32) throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let proxy = try HoldingProxy(sbd, holding: #"note \#(Event.defaultLimit / 2)""#)
    let timeout: TimeInterval = 10
    let args = signal == nil ? ["--timeout", "\(Int(timeout))"] : []
    let blocked = try block(
      sbd, [s.id, "--block", "--kind", "manual", "--note", "ask Alex"] + args, env: ["SB_HOME": proxy.home.path])
    _ = try blockedWaitId(sbd, s, blocked)
    // sb set its deadline before sbd set the wait.
    let deadline = Date().addingTimeInterval(timeout)

    try appendFullAnswer(sbd, s)
    try sbd.waitFor("sb's read of a full answer") { proxy.isHolding }
    let held = proxy.requests.count
    if let signal {
      kill(blocked.pid, signal)
    } else {
      usleep(useconds_t(max(0, deadline.timeIntervalSinceNow + 0.2) * 1_000_000))
    }
    proxy.release()
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == status, Comment(rawValue: r.stderr))
    #expect(Array(proxy.requests[held...]) == ["clear-wait"])
    #expect(try sbd.get(s.id).waits.isEmpty)
  }

  /// The event that ends the wait is after a full answer, so sb clears the wait before it reads the event. sbd refuses
  /// that clear. With sbd gone, sb can't tell how the wait ended.
  @Test(arguments: [(false, 0), (true, 3)] as [(Bool, Int32)])
  func aRefusedClearExits0WithTheEventOr3WhenSbdIsGone(_ gone: Bool, _ status: Int32) throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let proxy = try HoldingProxy(sbd, holding: #"note \#(Event.defaultLimit / 2)""#)
    let (blocked, id) = try blockOnManual(sbd, s, env: ["SB_HOME": proxy.home.path])

    try appendFullAnswer(sbd, s)
    try sbd.waitFor("sb's read of a full answer") { proxy.isHolding }
    try sbd.sb("wait", s.id, "--id", id, "--resolve", "Alex answered")
    if gone { proxy.hangUp(on: "events") }
    kill(blocked.pid, SIGTERM)
    proxy.release()
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == status, Comment(rawValue: r.stderr))
    if gone {
      #expect(r.stdout.isEmpty)
      #expect(r.stderr.contains("can't read how"), Comment(rawValue: r.stderr))
    } else {
      #expect(try event(r.stdout).data["wait"]?["id"]?.string == id)
    }
  }

  @Test func aReleasedProxyStopsListening() throws {
    let sbd = try Instance()
    var proxy: HoldingProxy? = try HoldingProxy(sbd, holding: "wait-resolved")
    let socket = try #require(proxy?.home.socket)
    close(try UnixSocket.connect(path: socket, timeout: 5))

    proxy = nil

    try sbd.waitFor("the proxy's listener to close") {
      guard let fd = try? UnixSocket.connect(path: socket, timeout: 5) else { return true }
      close(fd)
      return false
    }
  }

  @Test func aWaitSetByNameResolvesAfterTheSessionIsRenamed() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession(name: "alpha")
    let blocked = try block(sbd, ["alpha", "--block", "--kind", "manual", "--note", "ask Alex"])
    let id = try blockedWaitId(sbd, s, blocked)

    try sbd.sb("rename", s.id, "beta")
    try sbd.sb("wait", s.id, "--id", id, "--resolve", "Alex answered")
    let r = try blocked.finish(within: 15)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try event(r.stdout).data["wait"]?["id"]?.string == id)
  }

  @Test func clearingTheWaitElsewhereExits1WithAMessage() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let (blocked, _) = try blockOnManual(sbd, s)

    try sbd.sb("wait", s.id, "--clear")
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == 1)
    #expect(!r.stderr.isEmpty)
    #expect(r.stdout.isEmpty)
  }

  /// The blocked wait ends only on an event that names its own id.
  @Test func anotherWaitsClearOrResolutionLeavesTheBlockedWaitRunning() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    try sbd.sb("wait", s.id, "--kind", "merge", "--target", "1190", "--then", "notify")
    try sbd.sb("wait", s.id, "--kind", "merge", "--target", "1191", "--then", "notify")
    let others = try sbd.get(s.id).waits.map(\.id)
    let (blocked, id) = try blockOnManual(sbd, s, others: others)

    try sbd.sb("wait", s.id, "--id", others[0], "--clear")
    try sbd.sb("wait", s.id, "--id", others[1], "--resolve", "#1191 merged")
    usleep(1_500_000)
    try #require(blocked.isRunning, "sb wait --block ended on another wait's event")

    try sbd.sb("wait", s.id, "--id", id, "--resolve", "Alex answered")
    let r = try blocked.finish(within: 15)
    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try event(r.stdout).data["wait"]?["id"]?.string == id)
  }

  /// `events` lists at most `Event.defaultLimit` events per answer, so the
  /// follow loop has to move past events that don't match.
  @Test func aBlockedWaitResolvesAfterMoreEventsThanOneAnswerHolds() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let (blocked, id) = try blockOnManual(sbd, s)
    let before = try sbd.lastEventId(s.id)

    for i in 0...Event.defaultLimit {
      _ = try sbd.client.call("note", ["session": .string(s.id), "text": .string("note \(i)"), "by": "you"])
    }
    #expect(try sbd.count("note", of: s.id) > Event.defaultLimit)
    try sbd.sb("wait", s.id, "--id", id, "--resolve", "Alex answered")
    let r = try blocked.finish(within: 15)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try event(r.stdout).data["wait"]?["id"]?.string == id)
    #expect(try sbd.events(s.id, after: before).contains { $0.kind == "wait-resolved" })
  }

  // MARK: sbd unreachable

  @Test(arguments: [false, true])
  func sbdThatIsDownExits3(_ crashed: Bool) throws {
    let sbd = try Instance()
    let s = try sbd.new()
    if crashed { sbd.killSbd() } else { sbd.stopSbd() }

    let r = try sbd.run(["wait", s.id, "--block", "--timeout", "1", "--kind", "manual", "--note", "ask Alex"])

    #expect(r.status == 3, Comment(rawValue: r.stderr))
    #expect(!r.stderr.isEmpty)
  }

  /// launchd restarts sbd, and the wait and its events persist in SQLite.
  @Test func aBlockedWaitOutlastsARestartOfSbd() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let (blocked, id) = try blockOnManual(sbd, s)

    sbd.stopSbd()
    sleep(2)
    try #require(blocked.isRunning, "sb wait --block gave up while sbd restarted")
    try sbd.startSbd()
    try sbd.sb("wait", s.id, "--id", id, "--resolve", "Alex answered")
    let r = try blocked.finish(within: 15)

    #expect(r.status == 0, Comment(rawValue: r.stderr))
    #expect(try event(r.stdout).data["wait"]?["id"]?.string == id)
  }

  @Test func aBlockedWaitExits3OnceSbdStaysDownPastTheGrace() throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let (blocked, _) = try blockOnManual(sbd, s, env: ["SB_UNREACHABLE_SECONDS": "1"])

    sbd.stopSbd()
    let r = try blocked.finish(within: 15)

    #expect(r.status == 3, Comment(rawValue: r.stderr))
  }

  // MARK: Refusals

  @Test(arguments: [
    ["--clear"], ["--resolve", "done"], ["--kind", "ci", "--then", "notify"], ["--kind", "ci", "--then", "resume"],
    ["--kind", "manual", "--note", "x", "--then", "caller"],
  ])
  func blockRefusesFlagsThatDoNotGoWithIt(_ extra: [String]) throws {
    let sbd = try Instance()
    let s = try sbd.new()
    try sbd.sb("wait", s.id, "--kind", "merge", "--target", "1190")
    let open = try sbd.get(s.id).waits

    let r = try sbd.run(["wait", s.id, "--block", "--timeout", "1"] + extra)

    #expect(r.status == 1)
    #expect(!r.stderr.isEmpty)
    #expect(try sbd.get(s.id).waits == open)
  }

  @Test(arguments: [
    ["--kind", "ci", "--timeout", "540"], ["--block", "--timeout", "0", "--kind", "ci"],
    ["--block", "--timeout", "-5", "--kind", "ci"], ["--block", "--timeout", "abc", "--kind", "ci"],
  ])
  func timeoutIsRefusedWithoutBlockOrAPositiveNumber(_ extra: [String]) throws {
    let sbd = try Instance()
    let s = try sbd.new()

    let r = try sbd.run(["wait", s.id] + extra)

    #expect(r.status == 1)
    #expect(r.stderr.contains("--timeout"), Comment(rawValue: r.stderr))
    #expect(try sbd.get(s.id).waits.isEmpty)
  }

  @Test func thenCallerIsRefusedWithoutBlock() throws {
    let sbd = try Instance()
    let s = try sbd.new()

    let r = try sbd.run(["wait", s.id, "--kind", "ci", "--then", "caller"])

    #expect(r.status == 1)
    #expect(r.stderr.contains("then is resume or notify"), Comment(rawValue: r.stderr))
    #expect(try sbd.get(s.id).waits.isEmpty)
  }

  @Test(arguments: ["ci", "approval", "merge", "manual"])
  func sinceIsRefusedForAKindThatDoesNotCountTime(_ kind: String) throws {
    let sbd = try Instance()
    let s = try sbd.new()

    let r = try sbd.run(["wait", s.id, "--kind", kind, "--note", "x", "--since", stamp(-60)])

    #expect(r.status == 1)
    #expect(try sbd.get(s.id).waits.isEmpty)
  }

  @Test func sinceInTheFutureIsRefused() throws {
    let sbd = try Instance()
    let s = try sbd.new()

    let r = try sbd.run(["wait", s.id, "--kind", "bot-review", "--since", stamp(3600)])

    #expect(r.status == 1)
    #expect(try sbd.get(s.id).waits.isEmpty)
  }

  @Test func helpNamesBlockSinceAndTheExitCodes() throws {
    let r = try runCommand("\(Instance.bin)/sb", ["help"])
    let lines = r.stdout.split(separator: "\n").map(String.init)
    let start = try #require(lines.firstIndex { $0.hasPrefix("  wait ") })
    let wait = lines[start...].prefix { $0.hasPrefix("  wait ") || $0.hasPrefix("    ") }.joined(separator: "\n")

    #expect(wait.contains("--block [--timeout S]"), Comment(rawValue: wait))
    #expect(wait.contains("--since"), Comment(rawValue: wait))
    #expect(wait.lowercased().contains("exit"), Comment(rawValue: wait))
  }
}
