import Foundation
import SwitchboardCore
import Testing

private let host = Instance.hogliHostName
private let workspace = "devbox-\(Instance.coderUser)"
private let idleSeconds: Int64 = 60
private let idleMs = idleSeconds * 1000
/// Well under `idleStopSeconds`, so the idle stop of a claude never lands inside a test's idle time.
private let idleHost: [String: JSON] = ["linkIdleSeconds": .number(Double(idleSeconds))]
private let closedLine = "host \(host): closed the idle link"

/// A hogli host's link closes once nothing has used it for `linkIdleSeconds`, so Coder can stop the box. A live or
/// starting claude, a pending message, a queued start, an attached tmux client, and a request or a job that uses the
/// site count as use. sbd's own reads don't. sbd's clock is the real time plus the moves that a test makes, so a test
/// leaves seconds of margin on each side of an idle time. Each test that expects the link to stay open also removes
/// the one use that kept it open and expects the close, so the test fails when the link never closes at all.
@Suite(.blocking(timeLimit: .seconds(300))) struct HostIdleTests {
  // MARK: Fixtures

  /// Whether the link stays connected for a second. The close runs after the tick that decides it, so one read
  /// right after the tick could miss it.
  private func staysConnected(_ sbd: Instance, _ name: String = host) throws -> Bool {
    let deadline = Date().addingTimeInterval(Instance.timeoutScale)
    while Date() < deadline {
      if try sbd.hostLink(name) != .connected { return false }
      usleep(50_000)
    }
    return true
  }

  /// Moves sbd's clock a second past the idle time.
  private func passIdleTime(_ sbd: Instance) throws { try sbd.advanceClock(idleMs + 1_000) }

  /// Passes the idle time and waits for the link to close.
  private func passIdleTimeToTheClose(_ sbd: Instance) throws {
    try passIdleTime(sbd)
    try sbd.waitForLink(host, .disconnected)
  }

  private func sbdLog(_ sbd: Instance) -> String {
    (try? String(contentsOfFile: sbd.home.log, encoding: .utf8)) ?? ""
  }

  /// The runs of `coder list`, which sbd makes on this Mac.
  private func coderLists(_ sbd: Instance) -> Int { sbd.coderLog().filter { $0.first == "list" }.count }

  /// The tmux clients of the box's tmux server.
  private func boxClients(_ sbd: Instance) throws -> Int {
    let r = try sbd.boxTmux("list-clients", "-F", "#{client_tty}")
    return r.status == 0 ? r.stdout.split(separator: "\n").count : 0
  }

  /// Attaches a tmux client in a terminal of its own to a session of the box's tmux server, as a person's terminal
  /// does. The pipe stays open while the client runs, so script never reads the end of its input.
  private func attachToTheBox(_ sbd: Instance, _ id: String) throws -> (client: Process, input: Pipe) {
    let tmux = try #require(findExecutable("tmux"))
    let sessions = try sbd.boxTmuxSessions()
    let target = try #require(
      sessions.first(where: { $0 == "\(id)-shell" }) ?? sessions.first, "no tmux session on the box: \(sessions)")
    let client = Process()
    client.executableURL = URL(fileURLWithPath: "/usr/bin/script")
    client.arguments = scriptArguments([
      tmux, "-S", "\(sbd.boxSB)/tmux.sock", "attach-session", "-t", "=\(target)",
    ])
    var env = ProcessInfo.processInfo.environment
    env["TERM"] = "xterm-256color"
    env["TMUX"] = nil
    client.environment = env
    let input = Pipe()
    client.standardInput = input
    client.standardOutput = FileHandle.nullDevice
    client.standardError = FileHandle.nullDevice
    try client.run()
    return (client, input)
  }

  /// Puts a `ps` on the box that counts each `ps -A`, which only the read of the panes and processes runs.
  private func installPsCounter(_ sbd: Instance) throws {
    try sbd.writeBoxProgram(
      "ps",
      """
      #!/bin/sh
      case " $* " in *" -A "*) echo read >>'\(psReadsFile(sbd))' ;; esac
      exec /bin/ps "$@"

      """)
  }

  private func psReadsFile(_ sbd: Instance) -> String { "\(sbd.home.path)/box-ps-reads" }

  private func psReads(_ sbd: Instance) -> Int {
    ((try? String(contentsOfFile: psReadsFile(sbd), encoding: .utf8)) ?? "").split(separator: "\n").count
  }

  // MARK: The close

  @Test func aHogliLinkClosesAfterLinkIdleSeconds() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    let id = try sbd.stoppedSession().id
    let before = try sbd.get(id)
    let mark = try sbd.lastEventId(id)

    try sbd.advanceClock(idleMs - 10_000)
    let openBeforeTheIdleTime = try staysConnected(sbd)
    try sbd.advanceClock(11_000)
    try sbd.waitForLink(host, .disconnected)
    try sbd.waitFor("the close's log line") { sbdLog(sbd).contains(closedLine) }
    let after = try sbd.get(id)

    #expect(openBeforeTheIdleTime)
    let later = try kinds(sbd, id, after: mark)
    #expect(!later.contains("link_down"), "\(later)")
    #expect(!later.contains("box"), "\(later)")
    #expect(after.state == before.state)
    #expect(!after.reason.contains("not connected"), "\(after.reason)")
    #expect(!after.reason.contains(workspace), "\(after.reason)")
    #expect(sbd.hogliLog().isEmpty)
  }

  @Test func itStaysClosedOverLaterTicks() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    _ = try sbd.stoppedSession()
    try passIdleTimeToTheClose(sbd)
    let masters = sbd.sshStubMasters().count

    for _ in 0..<10 { try sbd.advanceClock(61_000) }

    #expect(sbd.sshStubMasters().count == masters, "\(sbd.sshStubMasters().dropFirst(masters))")
    #expect(try sbd.hostLink() == .disconnected)
    #expect(sbd.autostarts().isEmpty, "\(sbd.autostarts())")
    #expect(sbd.hogliLog().isEmpty)
  }

  /// sbd reads `coder list` every 30 s only while a hogli site wants its box, so a closed idle link ends the reads.
  @Test func coderListStopsOnceTheIdleLinkCloses() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    _ = try sbd.stoppedSession()
    try passIdleTimeToTheClose(sbd)
    // A read that began before the close ends first.
    usleep(500_000)
    let before = coderLists(sbd)

    for _ in 0..<6 { try sbd.advanceClock(31_000) }
    usleep(500_000)

    #expect(coderLists(sbd) == before, "\(sbd.coderLog().suffix(5))")
  }

  @Test func itClosesAfterHostConnectToo() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    try sbd.connectHost(host)

    try passIdleTimeToTheClose(sbd)

    #expect(sbd.sshStubMasters().count == 1, "\(sbd.sshStubMasters())")
    #expect(sbdLog(sbd).contains(closedLine))
  }

  @Test func anSshHostNeverClosesForIdle() throws {
    let sbd = try Instance.remote(host: idleHost)
    let s = try sbd.startOnHost(prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    try sbd.stop(s.id)
    let masters = sbd.sshStubMasters().count

    for _ in 0..<3 { try passIdleTime(sbd) }
    let open = try staysConnected(sbd, "mini")

    #expect(open)
    #expect(sbd.sshStubMasters().count == masters, "\(sbd.sshStubMasters().dropFirst(masters))")
    #expect(!sbdLog(sbd).contains("closed the idle link"))
    #expect(sbd.coderLog().isEmpty, "\(sbd.coderLog())")
  }

  @Test func aSendReopensAnIdleClosedLink() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    let id = try sbd.stoppedSession().id
    try passIdleTimeToTheClose(sbd)
    let masters = sbd.sshStubMasters().count

    try sbd.sb("send", id, "again")
    try sbd.waitFor(id, "the reply after the link reopens", timeout: 60) { $0.lastReply == "Done: again" }

    #expect(try sbd.hostLink() == .connected)
    #expect(sbd.sshStubMasters().count == masters + 1, "\(sbd.sshStubMasters().dropFirst(masters))")
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.autostarts().isEmpty, "\(sbd.autostarts())")
  }

  // MARK: What keeps the link open

  @Test func itStaysOpenWhileClaudeRuns() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    let s = try sbd.startOnHost(host: host, prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }

    try passIdleTime(sbd)
    let openWhileClaudeRuns = try staysConnected(sbd)
    try sbd.stop(s.id)
    try passIdleTimeToTheClose(sbd)

    #expect(openWhileClaudeRuns)
  }

  @Test func itStaysOpenWhileATmuxClientIsAttached() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    let id = try sbd.stoppedSession().id
    let attached = try attachToTheBox(sbd, id)
    defer {
      if attached.client.isRunning {
        attached.client.terminate()
        attached.client.waitUntilExit()
      }
    }
    try sbd.waitFor("the client in tmux list-clients") { try boxClients(sbd) == 1 }

    try passIdleTime(sbd)
    let openWhileAttached = try staysConnected(sbd)
    attached.client.terminate()
    attached.client.waitUntilExit()
    try sbd.waitFor("the client to leave tmux list-clients") { try boxClients(sbd) == 0 }
    try passIdleTimeToTheClose(sbd)

    #expect(openWhileAttached)
  }

  /// A paused session holds a message in its queue and starts no claude, so the message is the only use.
  @Test func itStaysOpenWhileAMessageIsPending() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    let s = try sbd.startOnHost(host: host, prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    try sbd.sb("pause", s.id)
    try sbd.waitFor(s.id, "claude to stop on the box") { $0.claudePid == nil && !$0.live }
    try sbd.sb("send", s.id, "held")
    let held = try sbd.get(s.id)
    try #require(held.heldMessages == 1)
    try #require(held.claudePid == nil)

    try passIdleTime(sbd)
    let openWhilePending = try staysConnected(sbd)
    try sbd.sb("resume", s.id)
    try sbd.waitFor(s.id, "the reply to the held message", timeout: 30) { $0.lastReply == "Done: held" }
    try sbd.stop(s.id)
    try passIdleTimeToTheClose(sbd)

    #expect(openWhilePending)
  }

  /// An open of a session on a stopped box queues its start until the box runs and the reconcile reads the site. The
  /// reconcile waits at its read of the spool, so the start stays queued on a connected link with no claude. The read
  /// runs a gated program only when the spool file exists.
  @Test func itStaysOpenWhileAQueuedStartWaits() throws {
    let sbd = try Instance.remoteHogli(host: idleHost, boxBin: true, startingSbd: false)
    try sbd.installBoxGates()
    try sbd.startSbd()
    let id = try sbd.stoppedSession().id
    try sbd.stopTheBox()
    if !FileManager.default.fileExists(atPath: sbd.boxSpool) {
      FileManager.default.createFile(atPath: sbd.boxSpool, contents: nil)
    }
    try sbd.holdBoxGate(.spoolRead)
    let launches = sbd.boxStubArgs().count
    let opened = try sbd.run("open", id)
    try #require(opened.status == 0, "\(opened.stderr)")
    try sbd.waitForLink(host, .connected)
    try sbd.waitFor("the reconcile to wait at the spool read") { sbd.boxGateReached(.spoolRead) }
    try #require(try sbd.get(id).claudePid == nil)
    try #require(sbd.boxStubArgs().count == launches)

    try passIdleTime(sbd)
    let openWhileQueued = try staysConnected(sbd)
    let launchesWhileQueued = sbd.boxStubArgs().count
    try sbd.releaseBoxGate(.spoolRead)
    try sbd.waitFor(id, "the queued start to run", timeout: 60) { $0.claudePid != nil }
    try sbd.stop(id)
    try passIdleTimeToTheClose(sbd)

    #expect(launchesWhileQueued == launches)
    #expect(openWhileQueued)
  }

  /// A request that uses the site restarts the idle time. `screen` waits for the site before it reads the pane.
  @Test func aRequestThatUsesTheSiteRestartsTheIdleTime() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    let id = try sbd.stoppedSession().id
    try sbd.advanceClock(idleMs - 10_000)
    _ = try sbd.run("screen", id)

    try sbd.advanceClock(15_000)
    let openAfterTheRequest = try staysConnected(sbd)
    try sbd.advanceClock(idleMs - 15_000 + 1_000)
    try sbd.waitForLink(host, .disconnected)

    #expect(openAfterTheRequest)
  }

  /// The tick's pane and process reads run all through the idle time and don't move it.
  @Test func sbdsOwnReadsDontCountAsActivity() throws {
    let sbd = try Instance.remoteHogli(host: idleHost, boxBin: true, startingSbd: false)
    try installPsCounter(sbd)
    try sbd.startSbd()
    _ = try sbd.stoppedSession()
    let readsBefore = psReads(sbd)

    for _ in 0..<5 {
      try sbd.advanceClock(10_000)
      usleep(300_000)
    }
    try #require(psReads(sbd) > readsBefore, "no pane and process read ran in the idle time")
    let openBeforeTheIdleTime = try sbd.hostLink() == .connected
    try sbd.advanceClock(11_000)
    try sbd.waitForLink(host, .disconnected)

    #expect(openBeforeTheIdleTime)
  }

  // MARK: The gaps of the plan's Risk 7

  /// A removal holds the site from its wait for the host to its end. While it waits at `hold-removal-forget`, after
  /// it closed the session's panes, the link stays open past the idle time.
  @Test func itStaysOpenWhileARequestUsesTheSite() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    let id = try sbd.stoppedSession().id
    try #require(try sbd.boxTmuxSessions().contains { $0.hasPrefix("\(id)-") })
    sbd.hold("hold-removal-forget")
    let removal = try BackgroundSb(sbd, ["rm", id])
    try sbd.waitFor("the removal to close the session's panes") {
      try !sbd.boxTmuxSessions().contains { $0.hasPrefix("\(id)-") }
    }
    try #require(removal.isRunning, "the removal did not wait at hold-removal-forget")

    try passIdleTime(sbd)
    let openWhileTheRemovalRuns = try staysConnected(sbd)
    try sbd.release("hold-removal-forget")
    let removed = try removal.finish(within: 30)
    try passIdleTimeToTheClose(sbd)

    #expect(openWhileTheRemovalRuns)
    #expect(removed.status == 0, "\(removed.stderr)")
  }

  /// A claude that sbd launched and that sent no SessionStart yet may still run, so the link stays open.
  @Test func itStaysOpenWhileALaunchedClaudeHasNoSessionStart() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    let id = try sbd.stoppedSession().id
    let holdStart = "\(sbd.boxSB)/hold-start"
    FileManager.default.createFile(atPath: holdStart, contents: nil)
    let mark = try sbd.lastEventId(id)
    try sbd.sb("send", id, "again")
    try sbd.waitFor(id, "claude to run") { $0.claudePid != nil }
    try #require(try !kinds(sbd, id, after: mark).contains("SessionStart"))

    try passIdleTime(sbd)
    let openBeforeSessionStart = try staysConnected(sbd)
    try FileManager.default.removeItem(atPath: holdStart)
    try sbd.waitFor(id, "the reply", timeout: 60) { $0.lastReply == "Done: again" }
    try sbd.stop(id)
    try passIdleTimeToTheClose(sbd)

    #expect(openBeforeSessionStart)
  }

  /// A reconcile of the spool during the idle time is one of sbd's own reads, so the idle time still ends
  /// `linkIdleSeconds` after the session stopped. The reconcile reads the spool every 600 s, so the idle time here
  /// is longer than that.
  @Test func aReconcileDuringTheIdleTimeDoesntCount() throws {
    let longIdleSeconds: Int64 = 700
    let sbd = try Instance.remoteHogli(
      host: ["linkIdleSeconds": .number(Double(longIdleSeconds))], boxBin: true, startingSbd: false)
    try sbd.installBoxGates()
    try sbd.startSbd()
    _ = try sbd.stoppedSession()
    if !FileManager.default.fileExists(atPath: sbd.boxSpool) {
      FileManager.default.createFile(atPath: sbd.boxSpool, contents: nil)
    }
    try sbd.holdBoxGate(.spoolRead)

    try sbd.advanceClock(601_000)
    try sbd.waitFor("the reconcile to read the spool") { sbd.boxGateReached(.spoolRead) }
    try sbd.releaseBoxGate(.spoolRead)
    let openBeforeTheIdleTime = try staysConnected(sbd)
    try sbd.advanceClock((longIdleSeconds - 601) * 1000 + 1_000)
    try sbd.waitForLink(host, .disconnected)

    #expect(openBeforeTheIdleTime)
  }

  /// A read of the box that fails after setup ran can't show that no client is attached, so the link stays open until
  /// a read answers.
  @Test func itStaysOpenWhileTheReadOfTheBoxFails() throws {
    let sbd = try Instance.remoteHogli(host: idleHost, boxBin: true, startingSbd: false)
    let fails = "\(sbd.home.path)/box-ps-fails"
    try sbd.writeBoxProgram(
      "ps",
      """
      #!/bin/sh
      case " $* " in *" -A "*) if [ -e '\(fails)' ]; then exit 1; fi ;; esac
      exec /bin/ps "$@"

      """)
    try sbd.startSbd()
    _ = try sbd.stoppedSession()
    FileManager.default.createFile(atPath: fails, contents: nil)

    try passIdleTime(sbd)
    let openWhileTheReadFails = try staysConnected(sbd)
    try FileManager.default.removeItem(atPath: fails)
    try passIdleTimeToTheClose(sbd)

    #expect(openWhileTheReadFails)
  }

  /// A linkIdleSeconds too large for milliseconds never passes, and sbd keeps running.
  @Test func aLinkIdleSecondsTooLargeForMillisecondsNeverCloses() throws {
    let sbd = try Instance.remoteHogli(host: ["linkIdleSeconds": .number(1e17)])
    _ = try sbd.stoppedSession()

    for _ in 0..<3 { try sbd.advanceClock(61_000) }

    #expect(try staysConnected(sbd))
    #expect(try sbd.run("ls").status == 0)
  }

  /// Setup that fails on a new connection leaves the site without facts, but sbd's tmux server and its client can
  /// run from the earlier connection. Only the host's answer that the server has no client lets the link close.
  @Test func itStaysOpenWhileATmuxClientIsAttachedAndSetupFailed() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    let id = try sbd.stoppedSession().id
    let attached = try attachToTheBox(sbd, id)
    let sessions = "\(sbd.boxSB)/sessions"
    defer {
      if attached.client.isRunning {
        attached.client.terminate()
        attached.client.waitUntilExit()
      }
    }
    try sbd.waitFor("the client in tmux list-clients") { try boxClients(sbd) == 1 }

    // Setup refuses to run when .sb/sessions is a link.
    try FileManager.default.moveItem(atPath: sessions, toPath: "\(sessions)-real")
    try FileManager.default.createSymbolicLink(atPath: sessions, withDestinationPath: "\(sessions)-real")
    try sbd.dropLink(host)
    try sbd.waitForHost(host, "the link to drop") { $0.link != .connected }
    _ = try sbd.run(["host", "connect", host], timeout: 60)
    try sbd.waitForLink(host, .connected)
    try sbd.waitFor("setup to fail on the new connection", timeout: 30) {
      try sbd.run(["host", "doctor", host, "--json"], timeout: 60).stdout.contains(
        "setup has not run on this connection")
    }
    try passIdleTime(sbd)
    let openWhileAttached = try staysConnected(sbd)
    attached.client.terminate()
    attached.client.waitUntilExit()
    try sbd.waitFor("the client to leave tmux list-clients") { try boxClients(sbd) == 0 }
    try passIdleTimeToTheClose(sbd)

    #expect(openWhileAttached)
  }

  /// A host whose configured tmux is missing can still run sbd's tmux server and its client, so the missing program
  /// shows no lack of clients. A tmux socket that no server listens on does.
  @Test func itStaysOpenWhileATmuxClientIsAttachedAndTheConfiguredTmuxIsMissing() throws {
    let sbd = try Instance.remoteHogli(host: idleHost)
    let id = try sbd.stoppedSession().id
    let attached = try attachToTheBox(sbd, id)
    defer {
      if attached.client.isRunning {
        attached.client.terminate()
        attached.client.waitUntilExit()
      }
    }
    try sbd.waitFor("the client in tmux list-clients") { try boxClients(sbd) == 1 }

    sbd.stopSbd()
    var hosts = try #require(sbd.config()["hosts"]?.object)
    var devbox = try #require(hosts[host]?.object)
    devbox["tmux"] = .string("\(sbd.home.path)/no-such-tmux")
    hosts[host] = .object(devbox)
    try sbd.set("hosts", to: .object(hosts))
    try sbd.startSbd()
    _ = try sbd.run(["host", "connect", host], timeout: 60)
    try sbd.waitForLink(host, .connected)
    try passIdleTime(sbd)
    let openWhileAttached = try staysConnected(sbd)
    attached.client.terminate()
    attached.client.waitUntilExit()
    _ = try sbd.boxTmux("kill-server")
    try sbd.waitFor("the box's tmux server to end") { try boxClients(sbd) == 0 }
    try passIdleTimeToTheClose(sbd)

    #expect(openWhileAttached)
  }
}
