import Foundation
import SwitchboardCore
import Testing

private let host = Instance.hogliHostName
private let workspace = "devbox-\(Instance.coderUser)"
private let destination = "coder.\(workspace)"

private let defaultStart = ["devbox:start", "@\(Instance.coderUser)", "--region", "us-east-1"]
private let startingReason = "Starting \(workspace)"
private let stoppedReason = "\(workspace) is stopped, and autoStart is off. Run `sb host connect \(host)`"
private let newRefusal =
  "\(workspace) is starting. Run the command again once `sb host ls` shows \(host) connected"
private let unaskedReason =
  "\(workspace) is stopped, and no message or request asked sbd to start it. Send a message, run `sb open`, "
  + "or run `sb host connect \(host)`"
private let stoppedRefusal = "\(workspace) is stopped. Run `sb host connect \(host)` to start it"

private let didNotStart = "\(workspace) didn't start: \(Instance.capacityLine)"
private let gaveUpReason = "\(didNotStart). Run `sb host connect \(host)` to try again."

/// The statuses of a box that sbd must not connect to, and `absent` for a workspace that `coder list` doesn't list.
private let notRunning = [
  "failed", "starting", "stopping", "canceled", "canceling", "pending", "deleting", "deleted", "absent",
]

/// A shared hogli host's box, which sbd reads with the coder stub and starts with the hogli stub. ssh-stub refuses a
/// master to a box that is not running when CODER_SSH_DISABLE_AUTOSTART is set, and without it logs
/// `autostart <workspace>` and starts the box, as coder ssh does.
@Suite(.blocking(timeLimit: .seconds(300))) struct HogliBoxTests {
  // MARK: Fixtures

  /// Each host's row of `sb host ls --json`, by name.
  private func hostRows(_ sbd: Instance) throws -> [String: JSON] {
    let rows = try #require(JSON.parse(try sbd.sb("host", "ls", "--json"))?.array)
    return Dictionary(rows.map { ($0["name"]?.string ?? "", $0) }) { first, _ in first }
  }

  private func hostRow(_ sbd: Instance, _ name: String = host) throws -> JSON {
    try #require(try hostRows(sbd)[name])
  }

  @discardableResult
  private func waitForBox(_ sbd: Instance, _ state: String, host name: String = host) throws -> JSON {
    try sbd.waitFor(
      "\(name)'s box to read \(state)", fetch: { try hostRow(sbd, name) }, until: { $0["box"]?.string == state })
  }

  /// The session's `box` events, oldest first, with the state when one is given.
  private func boxEvents(_ sbd: Instance, _ id: String, state: String? = nil) throws -> [Event] {
    try sbd.events(id, kind: "box").filter { state == nil || $0.data["state"]?.string == state }
  }

  /// Each JSON line of ssh-stub's log whose arguments name the destination. It leaves out the runs that this test
  /// process started itself, such as the `-G` of `sshStubPid`.
  private func sshStubLines(_ sbd: Instance, to destination: String) -> [JSON] {
    sbd.sshStubLog.split(separator: "\n").compactMap { JSON.parse(String($0)) }.filter {
      $0["argv"]?.array?.contains(.string(destination)) == true && $0["ppid"]?.int != Int(getpid())
    }
  }

  /// A stopped session on a box that has stopped since, with the link closed.
  private func parked(_ sbd: Instance) throws -> (id: String, claudeSessionId: String) {
    let s = try sbd.stoppedSession()
    try sbd.stopTheBox()
    return s
  }

  /// A session whose claude ran on the box when the box went to the status and its link dropped. It returns once
  /// sbd's read of `coder list` shows the status.
  private func liveOnABoxThatWent(_ sbd: Instance, _ status: String) throws -> (id: String, claudeSessionId: String) {
    let s = try sbd.startOnHost(host: host, prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    try sbd.setCoderWorkspace(workspace, status == "absent" ? nil : Instance.coderWorkspace(status, build: 2))
    try sbd.advanceClock(31_000)
    try sbd.dropLink(host)
    try sbd.waitForHost(host, "the link to drop") { $0.link != .connected }
    try waitForBox(sbd, status)
    return (s.id, s.claudeSessionId)
  }

  /// Fails every start from the first one until the start gives up. Each retry runs 30 s after its time.
  private func failUntilGivingUp(_ sbd: Instance, _ ids: [String]) throws {
    try sbd.waitForHogliRuns(1)
    for id in ids { try sbd.waitForBoxEvent(id, "retrying", 1) }
    for (index, delay) in Instance.retryMinutes.enumerated() {
      try sbd.advanceClock(delay * Instance.minute + 30_000)
      try sbd.waitForHogliRuns(index + 2)
      if index + 2 <= Instance.retryMinutes.count {
        for id in ids { try sbd.waitForBoxEvent(id, "retrying", index + 2) }
      }
    }
    for id in ids { try sbd.waitForBoxEvent(id, "failed") }
  }

  // MARK: sb host ls

  @Test func hostLsShowsTheBoxStateFromCoderList() throws {
    let sbd = try Instance(
      config: Instance.hostsConfig([
        "running": Instance.hogliHost("devbox-tester"),
        "stopped": Instance.hogliHost("devbox-tester-api"),
        "absent": Instance.hogliHost("devbox-tester-gone"),
        "mini": Instance.sshHost("haacked@mini.local"),
        "boxes": ["kind": "hogli", "layout": "perSession"],
      ]), startingSbd: false)
    try sbd.setCoderState(
      Instance.coderStateListing([
        "devbox-tester": Instance.coderWorkspace("running", build: 14),
        "devbox-tester-api": Instance.coderWorkspace("stopped", build: 3),
      ]))
    try sbd.startSbd()

    let rows = try sbd.waitFor(
      "the box of each hogli host", fetch: { try hostRows(sbd) },
      until: { $0["running"]?["box"] != nil && $0["stopped"]?["box"] != nil && $0["absent"]?["box"] != nil })
    let lines = try sbd.sb("host", "ls").split(separator: "\n")
    let text = Dictionary(lines.map { (fields($0).first ?? "", fields($0)) }) { first, _ in first }

    #expect(rows["running"]?["box"] == "running")
    #expect(rows["stopped"]?["box"] == "stopped")
    #expect(rows["absent"]?["box"] == "absent")
    #expect(rows["mini"]?.object?.keys.contains("box") == false)
    #expect(rows["boxes"]?.object?.keys.contains("box") == false)
    #expect(text["running"] == ["running", "hogli", "disconnected", "running", "coder.devbox-tester"], "\(text)")
    #expect(text["stopped"] == ["stopped", "hogli", "disconnected", "stopped", "coder.devbox-tester-api"], "\(text)")
    #expect(text["absent"] == ["absent", "hogli", "disconnected", "absent", "coder.devbox-tester-gone"], "\(text)")
    #expect(text["mini"] == ["mini", "ssh", "disconnected", "haacked@mini.local"])
    #expect(sbd.sshStubMasters().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
  }

  @Test(arguments: ["list.error", "list.garbage"])
  func hostLsShowsACoderListFailureAsTheHostsError(fault: String) throws {
    let sbd = try Instance.remoteHogli(startingSbd: false)
    let text =
      fault == "list.error"
      ? "error: query workspaces: dial tcp: lookup coder.example.test: no such host\n"
      : "<html><body>502 Bad Gateway</body></html>\n"
    try sbd.setBoxTool(fault, text)
    try sbd.startSbd()

    let row = try waitForBox(sbd, "unread")

    let error = try #require(row["error"]?.string)
    #expect(!error.isEmpty)
    if fault == "list.error" { #expect(error.contains("no such host"), "\(error)") }
    #expect(row["link"] == "disconnected")
  }

  @Test func anSshHostRunsNoCoder() throws {
    let sbd = try Instance.remote()
    let s = try sbd.startOnHost(prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }

    let row = try hostRow(sbd, "mini")
    try sbd.dropLink("mini")
    try sbd.waitForLink("mini", .connected)
    for _ in 0..<3 { try sbd.advanceClock(31_000) }

    #expect(row.object?.keys.contains("box") == false)
    #expect(sbd.coderLog().isEmpty, "\(sbd.coderLog())")
    #expect(sbd.hogliLog().isEmpty)
    #expect(sshStubLines(sbd, to: Instance.boxDestination).allSatisfy { $0["CODER_SSH_DISABLE_AUTOSTART"] == .null })
  }

  /// sbd reads `coder list` at most once per 30 s of its clock while nothing starts the box.
  @Test func coderListRunsAtMostOncePer30SecondsWhileIdle() throws {
    let sbd = try Instance.remoteHogli()
    let s = try sbd.startOnHost(host: host, prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    let lists = { sbd.coderLog().filter { $0.first == "list" }.count }

    let before = lists()
    let start = try sbd.now()
    for round in 1...4 {
      let seen = lists()
      for _ in 0..<6 { try sbd.advanceClock(5_000) }
      // sbd runs coder in the background, so the clock can move on before the stub logs its run.
      try sbd.waitFor("a read of coder list in round \(round)", timeout: 30) { lists() > seen }
    }
    let read = lists() - before
    let end = try sbd.now()

    #expect(read >= 4, "\(read) reads in 4 rounds of 30 s")
    #expect(read <= Int((end - start) / 30_000) + 1, "\(read) reads in \(end - start) ms")
  }

  // MARK: Starting a stopped box

  @Test func aSendToASessionOnAStoppedBoxStartsItWithHogliThenDelivers() throws {
    let sbd = try Instance.remoteHogli(config: Instance.attemptHostWait)
    let s = try parked(sbd)
    let masters = sbd.sshStubMasters().count

    let printed = try sbd.sb("send", s.id, "wake up")
    try sbd.waitFor(s.id, "the reply after the box starts", timeout: 60) { $0.lastReply == "Done: wake up" }

    #expect(printed == "queued\n")
    #expect(sbd.hogliLog() == [defaultStart])
    #expect(sbd.coderStatus(workspace) == "running")
    #expect(sbd.sshStubMasters().count == masters + 1)
    #expect(sbd.autostarts().isEmpty)
    let args = sbd.boxStubArgs()
    #expect(args.count == 2, "\(args)")
    #expect(args.last?.hasPrefix("--resume \(s.claudeSessionId)") == true, "\(args)")
  }

  @Test func theReasonReadsStartingWhileHogliRuns() throws {
    let sbd = try Instance.remoteHogli()
    let s = try parked(sbd)
    let before = try sbd.get(s.id)
    let masters = sbd.sshStubMasters().count
    try sbd.holdBoxTool("start")

    try sbd.sb("send", s.id, "wake up")
    try sbd.waitForHogliRuns(1)
    let held = try sbd.waitFor(s.id, "the starting reason") { $0.reason == startingReason }
    let event = try sbd.waitForBoxEvent(s.id, "starting")
    let mastersWhileHeld = sbd.sshStubMasters().count
    try sbd.openBoxGate("start")
    try sbd.waitFor(s.id, "the reply after the box starts", timeout: 60) { $0.lastReply == "Done: wake up" }

    #expect(held.state == before.state)
    #expect(event.data == ["workspace": .string(workspace), "state": "starting"])
    #expect(mastersWhileHeld == masters)
    #expect(sbd.hogliLog().count == 1)
  }

  @Test func aLabeledEuBoxStartsWithItsLabelAndRegion() throws {
    let sbd = try Instance.remoteHogli(
      workspace: "devbox-tester-api-eu", box: Instance.coderWorkspace("stopped", build: 4))

    try sbd.sb("host", "connect", host)
    try sbd.waitForLink(host, .connected)

    #expect(sbd.hogliLog() == [["devbox:start", "api", "--region", "eu-central-1"]])
    #expect(sbd.coderState()["workspaces"]?.object.map { Array($0.keys) } == ["devbox-tester-api-eu"])
    #expect(sbd.coderStatus("devbox-tester-api-eu") == "running")
    #expect(sbd.autostarts().isEmpty)
  }

  /// hogli-stub resolves its target as hogli does. A wrong argv starts or creates another workspace, which the
  /// stub's state then lists.
  @Test(arguments: [
    ("devbox-tester", ["devbox:start", "@tester", "--region", "us-east-1"]),
    ("devbox-tester-eu", ["devbox:start", "@tester", "--region", "eu-central-1"]),
    ("devbox-tester-api", ["devbox:start", "api", "--region", "us-east-1"]),
  ])
  func hostConnectStartsEachNameShapeWithTheArgvThatNamesIt(name: String, argv: [String]) throws {
    let sbd = try Instance.remoteHogli(workspace: name, box: Instance.coderWorkspace("stopped", build: 2))

    try sbd.sb("host", "connect", host)
    try sbd.waitForLink(host, .connected)

    #expect(sbd.hogliLog() == [argv])
    #expect(sbd.coderState()["workspaces"]?.object.map { Array($0.keys) } == [name])
    #expect(sbd.coderStatus(name) == "running")
  }

  @Test func hostConnectRefusesToStartAWorkspaceThatIsNotTheUsersDevbox() throws {
    let sbd = try Instance.remoteHogli(workspace: "devbox-shared", box: Instance.coderWorkspace("stopped", build: 2))

    let connect = try sbd.run("host", "connect", host)
    try tick(sbd)
    let row = try hostRow(sbd)

    let said = connect.stdout + connect.stderr + (row["error"]?.string ?? "")
    #expect(said.contains("sbd starts only hogli's devboxes"), "\(said)")
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.sshStubMasters().isEmpty)
    #expect(sbd.coderStatus("devbox-shared") == "stopped")
  }

  @Test func hostConnectOpensNoLinkWhileCoderListFails() throws {
    let sbd = try Instance.remoteHogli(startingSbd: false)
    try sbd.setBoxTool("list.error", "error: query workspaces: dial tcp: lookup coder.example.test: no such host\n")
    try sbd.startSbd()

    _ = try sbd.run("host", "connect", host)
    for _ in 0..<3 { try sbd.advanceClock(61_000) }

    #expect(sbd.sshStubMasters().isEmpty)
    #expect(sbd.hogliLog().isEmpty)
    #expect(try hostRow(sbd)["box"] == "unread")
  }

  // MARK: The ssh guard

  @Test func everyHogliMasterSetsDisableAutostart() throws {
    let sbd = try Instance.remoteHogli()
    let s = try sbd.startOnHost(host: host, prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }

    try sbd.dropLink(host)
    try sbd.waitFor("a second master") { sbd.sshStubMasters().count >= 2 }
    try sbd.waitForLink(host, .connected)

    let lines = sshStubLines(sbd, to: destination)
    let masters = lines.filter { $0["argv"]?.array?.contains("-M") == true }
    #expect(masters.count >= 2)
    #expect(lines.contains { $0["argv"]?.array?.contains("-G") == true })
    #expect(lines.contains { $0["argv"]?.array?.contains("check") == true })
    #expect(lines.contains { $0["argv"]?.array?.contains("forward") == true })
    for line in lines { #expect(line["CODER_SSH_DISABLE_AUTOSTART"] == "true", "\(line.text)") }
    #expect(sbd.autostarts().isEmpty)
  }

  /// When ssh to a running box fails, the link retries on its backoff, so a live session on the box does not start an
  /// ssh attempt on each tick. Each tick waits for the attempt that it began to end.
  @Test func anUnreachableLinkToARunningBoxBacksOff() throws {
    let sbd = try Instance.remoteHogli()
    let s = try sbd.startOnHost(host: host, prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    try sbd.dropLinkAndRefuse("ssh: connect to host \(destination) port 22: Connection refused", host: host)
    let masters = sbd.sshStubMasters().count

    let ticks = 60
    for _ in 0..<ticks {
      try sbd.advanceClock(1000)
      try sbd.waitForHost(host, "the attempt to end") { $0.link != .connecting }
    }
    let attempts = sbd.sshStubMasters().count - masters
    // The backoff's attempts in the ticks' time, counted from a failure that retries at once.
    var allowed = 0
    var failures = 1
    var next = retryDelayMs(failuresInARow: failures)
    while next <= Int64(ticks) * 1000 {
      allowed += 1
      failures += 1
      next += retryDelayMs(failuresInARow: failures)
    }

    #expect(attempts >= 1, "the link stopped trying")
    #expect(attempts <= allowed, "\(attempts) ssh attempts in \(ticks) ticks")
    #expect(sbd.coderStatus(workspace) == "running")
  }

  /// A dropped link to a stopped box, a session that may run claude, and a pending message, with autoStart off. Each
  /// step moves sbd's clock past the longest wait between two ssh attempts.
  @Test func sbdNeverWakesAStoppedBoxOverSsh() throws {
    let sbd = try Instance.remoteHogli(host: ["autoStart": false])
    let s = try liveOnABoxThatWent(sbd, "stopped")
    let masters = sbd.sshStubMasters().count

    let printed = try sbd.sb("send", s.id, "while the box is stopped")
    for _ in 0..<10 { try sbd.advanceClock(61_000) }

    #expect(printed == "queued\n")
    #expect(sbd.sshStubMasters().count == masters, "\(sbd.sshStubMasters().dropFirst(masters))")
    #expect(sbd.autostarts().isEmpty, "\(sbd.autostarts())")
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.coderStatus(workspace) == "stopped")
    #expect(try sbd.get(s.id).reason == stoppedReason)
  }

  @Test(arguments: notRunning)
  func noMasterWhileTheBoxIs(_ status: String) throws {
    let sbd = try Instance.remoteHogli(host: ["autoStart": false])
    let s = try liveOnABoxThatWent(sbd, status)
    let masters = sbd.sshStubMasters().count

    try sbd.sb("send", s.id, "while the box is \(status)")
    for _ in 0..<4 { try sbd.advanceClock(61_000) }

    #expect(sbd.sshStubMasters().count == masters, "\(sbd.sshStubMasters().dropFirst(masters))")
    #expect(sbd.autostarts().isEmpty, "\(sbd.autostarts())")
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.coderStatus(workspace) == (status == "absent" ? nil : status))
  }

  // MARK: Retries

  @Test func aFailedStartShowsHogliErrorAndRetriesAfter5Then10Then20Minutes() throws {
    let sbd = try Instance.remoteHogli()
    let s = try parked(sbd)
    let before = try sbd.get(s.id)
    let masters = sbd.sshStubMasters().count
    try sbd.setBoxTool("start.error", Instance.capacityOutput)

    try sbd.sb("send", s.id, "wake up")
    try sbd.waitForHogliRuns(1)
    var failure = try sbd.waitForBoxEvent(s.id, "retrying", 1)
    let firstReason = try sbd.get(s.id)

    #expect(failure.data["workspace"] == .string(workspace))
    #expect(failure.data["error"]?.string?.contains(Instance.capacityLine) == true, "\(failure.data.text)")
    #expect(firstReason.state == before.state)
    #expect(firstReason.reason.hasPrefix("\(didNotStart). Tries again at "), "\(firstReason.reason)")
    #expect(!firstReason.reason.contains("\u{1B}"))
    #expect(!firstReason.reason.contains("\n"))

    for (index, delay) in Instance.retryMinutes.prefix(4).enumerated() {
      let runs = index + 1
      let retryAt = try #require(failure.data["retry_at"]?.int, "\(failure.data.text)")
      #expect(
        abs(Int64(retryAt) - failure.t - delay * Instance.minute) <= 2_000,
        "retry \(runs) at \(retryAt), failed at \(failure.t)"
      )

      try sbd.advanceClock(delay * Instance.minute - 30_000)
      usleep(300_000)
      let early = sbd.hogliLog().count
      try sbd.advanceClock(60_000)
      try sbd.waitForHogliRuns(runs + 1)
      failure = try sbd.waitForBoxEvent(s.id, "retrying", runs + 1)

      #expect(early == runs, "hogli ran before the retry's time")
      #expect(try sbd.get(s.id).state == before.state)
    }
    #expect(sbd.hogliLog().allSatisfy { $0 == defaultStart })
    #expect(sbd.sshStubMasters().count == masters, "sbd connected to a box whose start failed")
    #expect(sbd.autostarts().isEmpty)
  }

  @Test func theStartGivesUpAfterAnHourAndMovesWaitingSessionsToNeedsYou() throws {
    let sbd = try Instance.remoteHogli()
    let a = try sbd.stoppedSession("box-a")
    let b = try sbd.stoppedSession("box-b")
    let bystander = try sbd.stoppedSession("box-c")
    try sbd.stopTheBox()
    let bystanderBefore = try sbd.get(bystander.id)
    try sbd.setBoxTool("start.error", Instance.capacityOutput)

    try sbd.sb("send", a.id, "wake up")
    try sbd.sb("send", b.id, "wake up too")
    try failUntilGivingUp(sbd, [a.id, b.id])
    let runs = sbd.hogliLog().count
    try sbd.advanceClock(21 * Instance.minute)
    usleep(300_000)

    for id in [a.id, b.id] {
      let summary = try sbd.waitFor(id, "Needs you after the start gave up") { $0.state == .needsYou }
      #expect(summary.reason == gaveUpReason)
      #expect(summary.preparing == nil)
      let failed = try #require(try boxEvents(sbd, id, state: "failed").last)
      #expect(failed.data["error"]?.string?.contains(Instance.capacityLine) == true, "\(failed.data.text)")
      #expect(failed.data["retry_at"] == nil)
    }
    #expect(runs == Instance.retryMinutes.count + 1)
    #expect(sbd.hogliLog().count == runs, "hogli ran after the start gave up")
    #expect(try boxEvents(sbd, bystander.id).isEmpty)
    #expect(try sbd.get(bystander.id).state == bystanderBefore.state)
    #expect(sbd.coderStatus(workspace) == "failed")
  }

  /// `sb host connect` starts the box again and resets the schedule, so its failure retries after 5 minutes.
  @Test func hostConnectAfterGivingUpStartsAgain() throws {
    let sbd = try Instance.remoteHogli()
    let s = try parked(sbd)
    try sbd.setBoxTool("start.error", Instance.capacityOutput)
    try sbd.sb("send", s.id, "wake up")
    try failUntilGivingUp(sbd, [s.id])
    let gaveUp = sbd.hogliLog().count

    try sbd.sb("host", "connect", host)
    try sbd.waitForHogliRuns(gaveUp + 1)
    let failure = try sbd.waitForBoxEvent(s.id, "retrying", Instance.retryMinutes.count + 1)
    let retryAt = try #require(failure.data["retry_at"]?.int)
    try sbd.clearBoxTool("start.error")
    try sbd.advanceClock(5 * Instance.minute + 30_000)
    try sbd.waitForLink(host, .connected)
    let delivered = try sbd.waitFor(s.id, "the reply after the box starts", timeout: 60) {
      $0.lastReply == "Done: wake up"
    }

    #expect(abs(Int64(retryAt) - failure.t - 5 * Instance.minute) <= 2_000, "the schedule did not reset")
    #expect(sbd.hogliLog().count == gaveUp + 2)
    #expect(delivered.reason != gaveUpReason)
    #expect(sbd.coderStatus(workspace) == "running")
  }

  // MARK: autoStart

  @Test func autoStartFalseKeepsTheBoxStoppedAndSaysSo() throws {
    let sbd = try Instance.remoteHogli(host: ["autoStart": false])
    let s = try parked(sbd)
    let before = try sbd.get(s.id)

    let printed = try sbd.sb("send", s.id, "wake up")
    let after = try sbd.waitFor(s.id, "the stopped reason") { $0.reason == stoppedReason }
    for _ in 0..<3 { try sbd.advanceClock(31_000) }

    #expect(printed == "queued\n")
    #expect(after.state == before.state)
    #expect(try boxEvents(sbd, s.id).last?.data == ["workspace": .string(workspace), "state": "stopped"])
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.coderStatus(workspace) == "stopped")
    #expect(try sbd.get(s.id).lastReply == "Done: hello")
  }

  @Test func hostConnectStartsAStoppedBoxWithAutoStartFalse() throws {
    let sbd = try Instance.remoteHogli(box: Instance.coderWorkspace("stopped", build: 2), host: ["autoStart": false])

    try sbd.sb("host", "connect", host)
    try sbd.waitForLink(host, .connected)

    #expect(sbd.hogliLog() == [defaultStart])
    #expect(sbd.coderStatus(workspace) == "running")
    #expect(sbd.autostarts().isEmpty)
  }

  // MARK: Open, new, and a start in progress

  @Test func openOnAStoppedBoxQueuesTheStartAndRunsItOnceTheBoxRuns() throws {
    let sbd = try Instance.remoteHogli()
    let s = try parked(sbd)
    try sbd.holdBoxTool("start")

    let opened = try sbd.run("open", s.id)
    try sbd.waitForHogliRuns(1)
    let held = try sbd.waitFor(s.id, "the starting reason") { $0.reason == startingReason }
    let launchedWhileHeld = sbd.boxStubArgs().count
    try sbd.openBoxGate("start")
    try sbd.waitFor(s.id, "claude to run once the box runs", timeout: 60) { $0.claudePid != nil }

    #expect(opened.status == 0, "\(opened.stderr)")
    #expect(held.claudePid == nil)
    // The app shows a spinner while `preparing` is true, and asks for the terminals again when the link connects.
    #expect(held.preparing == true)
    #expect(try sbd.get(s.id).preparing == nil)
    #expect(launchedWhileHeld == 1)
    let args = sbd.boxStubArgs()
    #expect(args.count == 2, "\(args)")
    #expect(args.last?.hasPrefix("--resume \(s.claudeSessionId)") == true, "\(args)")
    #expect(sbd.hogliLog() == [defaultStart])
  }

  @Test func newOnAStoppedBoxStartsItAndRefusesWithTheReason() throws {
    let sbd = try Instance.remoteHogli(box: Instance.coderWorkspace("stopped", build: 2))
    try sbd.makeBoxFolder()

    let refused = try sbd.run("new", "~/sb-box-repo", "--host", host)
    let sessionsAfterTheRefusal = try sbd.client.sessions()
    try sbd.waitForLink(host, .connected)
    let again = try sbd.newOnHost("~/sb-box-repo", host: host)

    #expect(refused.status == 1)
    #expect(refused.stderr.contains(newRefusal), "\(refused.stderr)")
    #expect(refused.stdout.isEmpty)
    #expect(sessionsAfterTheRefusal.isEmpty)
    #expect(sbd.hogliLog() == [defaultStart])
    #expect(again["host"] == .string(host))
    #expect(sbd.coderStatus(workspace) == "running")
  }

  @Test func spawnOnAStoppedBoxStartsItAndRefusesWithTheReason() throws {
    let sbd = try Instance.remoteHogli(box: Instance.coderWorkspace("stopped", build: 2))
    try sbd.makeBoxFolder()

    let refused = try sbd.run(
      "spawn", "--host", host, "--repo", "~/sb-box-repo", "--branch", "kid", "--prompt", "p")
    let sessionsAfterTheRefusal = try sbd.client.sessions()
    try sbd.waitForLink(host, .connected)

    #expect(refused.status == 1)
    #expect(refused.stderr.contains(newRefusal), "\(refused.stderr)")
    #expect(refused.stdout.isEmpty)
    #expect(sessionsAfterTheRefusal.isEmpty)
    #expect(sbd.hogliLog() == [defaultStart])
    #expect(sbd.coderStatus(workspace) == "running")
  }

  @Test func aStartingBoxIsNotStartedTwice() throws {
    let sbd = try Instance.remoteHogli()
    let s = try parked(sbd)
    try sbd.holdBoxTool("start")

    try sbd.sb("send", s.id, "wake up")
    try sbd.waitForHogliRuns(1)
    let connect = try BackgroundSb(sbd, ["host", "connect", host])
    let new = try BackgroundSb(sbd, ["new", "~/sb-box-repo", "--host", host])
    try sbd.sb("send", s.id, "and again")
    for _ in 0..<3 { try sbd.advanceClock(31_000) }
    let runsWhileHeld = sbd.hogliLog().count
    try sbd.openBoxGate("start")
    try sbd.waitForLink(host, .connected)
    _ = try connect.finish(within: 30)
    _ = try new.finish(within: 30)
    try sbd.waitFor(s.id, "the replies after the box starts", timeout: 60) { $0.lastReply == "Done: and again" }

    #expect(runsWhileHeld == 1)
    #expect(sbd.hogliLog() == [defaultStart])
  }

  /// A box that someone else starts reads `starting` in `coder list`. sbd waits for a later read instead of running
  /// hogli.
  @Test func aBoxThatCoderListsAsStartingIsWaitedForAndNotStarted() throws {
    let sbd = try Instance.remoteHogli()
    let s = try sbd.stoppedSession()
    try sbd.stopTheBox("starting")

    let printed = try sbd.sb("send", s.id, "wake up")
    for _ in 0..<3 { try sbd.advanceClock(31_000) }
    let mastersWhileStarting = sbd.sshStubMasters().count
    let runsWhileStarting = sbd.hogliLog().count
    try sbd.setCoderWorkspace(workspace, Instance.coderWorkspace("running", build: 2))
    try sbd.advanceClock(31_000)
    try sbd.waitFor(s.id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: wake up" }

    #expect(printed == "queued\n")
    #expect(runsWhileStarting == 0)
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.sshStubMasters().count == mastersWhileStarting + 1)
  }

  /// A failed read of `coder list` says nothing about the box, so the ask of `sb new` on a box that Coder lists as
  /// starting lasts over it, and the link opens once a read shows the box running.
  @Test func aFailedReadKeepsTheAskOfNewOnAStartingBox() throws {
    let sbd = try Instance.remoteHogli(box: Instance.coderWorkspace("starting", build: 2))
    try sbd.makeBoxFolder()

    let refused = try sbd.run("new", "~/sb-box-repo", "--host", host)
    let lists = sbd.coderLog().filter { $0.first == "list" }.count
    try sbd.setBoxTool("list.error", "error: query workspaces: dial tcp: i/o timeout\n")
    try sbd.advanceClock(31_000)
    try sbd.waitFor("a failed read of coder list") { sbd.coderLog().filter { $0.first == "list" }.count > lists }
    try waitForBox(sbd, "unread")
    try sbd.clearBoxTool("list.error")
    try sbd.setCoderWorkspace(workspace, Instance.coderWorkspace("running", build: 2))
    try sbd.advanceClock(31_000)
    try sbd.waitForLink(host, .connected)

    #expect(refused.status == 1)
    #expect(refused.stderr.contains(newRefusal), "\(refused.stderr)")
    #expect(sbd.hogliLog().isEmpty)
  }

  // MARK: What starts the box

  /// A claude that ran when the box stopped asks for nothing, so the session says why it can't go on and the box
  /// stays stopped.
  @Test func aLiveSessionOnABoxThatStoppedReadsTheReasonAndStartsNothing() throws {
    let sbd = try Instance.remoteHogli()
    let s = try liveOnABoxThatWent(sbd, "stopped")

    _ = try sbd.waitFor(s.id, "the stopped reason") { $0.reason == unaskedReason }
    for _ in 0..<3 { try sbd.advanceClock(61_000) }

    #expect(try boxEvents(sbd, s.id).last?.data["state"] == "stopped")
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.autostarts().isEmpty, "\(sbd.autostarts())")
    #expect(sbd.coderStatus(workspace) == "stopped")
  }

  @Test func aResolvedWaitOnAStoppedBoxStartsIt() throws {
    let sbd = try Instance.remoteHogli()
    let s = try sbd.stoppedSession()
    try sbd.sb("wait", s.id, "--kind", "manual", "--note", "the deploy", "--until", "2h", "--then", "resume")
    try sbd.stopTheBox()

    try sbd.sb("wait", s.id, "--resolve", "it deployed")
    try sbd.waitForHogliRuns(1)
    try sbd.waitForLink(host, .connected)
    let resumed = try sbd.waitFor(s.id, "the reply to the resolved wait", timeout: 60) { $0.lastReply != "Done: hello" }

    #expect(resumed.lastReply?.contains("it deployed") == true, "\(resumed.lastReply ?? "")")
    #expect(sbd.hogliLog() == [defaultStart])
    #expect(sbd.autostarts().isEmpty)
  }

  /// A box that comes up after the start gave up ends that hour of retries, so its next stop starts a new one.
  @Test func aBoxThatRunsAgainAfterGivingUpStartsANewSchedule() throws {
    let sbd = try Instance.remoteHogli()
    let s = try parked(sbd)
    try sbd.setBoxTool("start.error", Instance.capacityOutput)
    try sbd.sb("send", s.id, "wake up")
    try failUntilGivingUp(sbd, [s.id])
    let gaveUp = sbd.hogliLog().count

    try sbd.setCoderWorkspace(workspace, Instance.coderWorkspace("running", build: 3))
    try sbd.advanceClock(31_000)
    try sbd.waitForLink(host, .connected)
    try sbd.waitFor(s.id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: wake up" }
    let row = try hostRow(sbd)
    try sbd.sb("stop", s.id)
    try sbd.waitFor(s.id, "claude to stop on the box") { $0.claudePid == nil }
    try sbd.stopTheBox()
    try sbd.sb("send", s.id, "and again")
    try sbd.waitForHogliRuns(gaveUp + 1)
    let failure = try sbd.waitForBoxEvent(s.id, "retrying", Instance.retryMinutes.count + 1)

    #expect(row["error"] == nil, "\(row.text)")
    let retryAt = try #require(failure.data["retry_at"]?.int)
    #expect(abs(Int64(retryAt) - failure.t - 5 * Instance.minute) <= 2_000, "the schedule did not reset")
  }

  /// With `autoStart` off, only `sb host connect` starts the box, and its failed start retries on the schedule.
  @Test func aStartThatHostConnectAskedForRetriesWithAutoStartFalse() throws {
    let sbd = try Instance.remoteHogli(box: Instance.coderWorkspace("stopped", build: 2), host: ["autoStart": false])
    try sbd.setBoxTool("start.error", Instance.capacityOutput)

    _ = try sbd.run("host", "connect", host)
    try sbd.waitForHogliRuns(1)
    _ = try sbd.waitFor(
      "the start's error", fetch: { try hostRow(sbd) },
      until: { $0["error"]?.string?.contains(Instance.capacityLine) == true })
    try sbd.clearBoxTool("start.error")
    try sbd.advanceClock(5 * Instance.minute + 30_000)
    try sbd.waitForHogliRuns(2)
    try sbd.waitForLink(host, .connected)

    #expect(sbd.hogliLog() == [defaultStart, defaultStart])
    #expect(sbd.coderStatus(workspace) == "running")
  }

  // MARK: Requests that run no claude

  /// sbd starts the box only for work that runs claude. Each of these requests needs the host, so each refuses at
  /// once with the box's state, and the box stays stopped.
  @Test func aRequestThatRunsNoClaudeRefusesWithoutStartingTheBox() throws {
    let sbd = try Instance.remoteHogli()
    let s = try parked(sbd)
    let masters = sbd.sshStubMasters().count

    let refused = try [["stop", s.id], ["screen", s.id], ["rm", s.id, "--worktree"]].map { try sbd.run($0) }
    for _ in 0..<3 { try sbd.advanceClock(61_000) }

    for r in refused {
      #expect(r.status != 0, "\(r.stdout)")
      #expect(r.stderr.contains(stoppedRefusal), "\(r.stderr)")
    }
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.sshStubMasters().count == masters, "\(sbd.sshStubMasters().dropFirst(masters))")
    #expect(sbd.autostarts().isEmpty, "\(sbd.autostarts())")
    #expect(sbd.coderStatus(workspace) == "stopped")
    #expect(try sbd.get(s.id).id == s.id)
  }

  // MARK: Boxes that sbd never starts

  /// `sb host connect` refuses a box that is gone, so the reason names the command that creates it instead.
  @Test(arguments: [
    ("absent", "\(workspace) doesn't exist. Create it with `hogli devbox:start`, then run `sb host connect \(host)`"),
    (
      "deleted",
      "\(workspace) was deleted. Create it again with `hogli devbox:start`, then run `sb host connect \(host)`"
    ),
    (
      "deleting",
      "\(workspace) is being deleted. Once `coder list` no longer lists it, create it again with "
        + "`hogli devbox:start`, then run `sb host connect \(host)`"
    ),
  ])
  func aSessionOnAGoneBoxNeedsYouWithHowToCreateIt(status: String, reason: String) throws {
    let sbd = try Instance.remoteHogli()
    let s = try liveOnABoxThatWent(sbd, status)

    try sbd.sb("send", s.id, "while the box is \(status)")
    let summary = try sbd.waitFor(s.id, "the reason of a \(status) box") { $0.reason == reason }
    let connect = try sbd.run("host", "connect", host)

    #expect(summary.state == .needsYou)
    let error =
      status == "absent" ? "coder list lists no workspace \(workspace)" : "coder list shows \(workspace) as \(status)"
    #expect(
      try boxEvents(sbd, s.id).last?.data == [
        "workspace": .string(workspace), "state": "failed", "error": .string(error),
      ])
    #expect(connect.status != 0)
    #expect(connect.stderr.contains(reason), "\(connect.stderr)")
    #expect(sbd.hogliLog().isEmpty)
  }

  @Test func aSessionOnAWorkspaceThatIsNotTheUsersDevboxNeedsYouWithTheConfigFix() throws {
    let shared = "devbox-shared"
    let sbd = try Instance.remoteHogli(workspace: shared)
    let s = try sbd.stoppedSession()
    try sbd.sb("host", "disconnect", host)
    try sbd.waitForLink(host, .disconnected)
    try sbd.setCoderWorkspace(shared, Instance.coderWorkspace("stopped", build: 2))
    try sbd.advanceClock(31_000)

    let reason =
      "\(shared) is not one of \(Instance.coderUser)'s hogli devboxes, and sbd starts only hogli's devboxes. "
      + "Set the host's `workspace` in config.json to one of your own hogli devboxes"

    try sbd.sb("send", s.id, "wake up")
    let summary = try sbd.waitFor(s.id, "the reason of another workspace") { $0.reason == reason }

    #expect(summary.state == .needsYou)
    #expect(sbd.hogliLog().isEmpty)
    #expect(sbd.coderStatus(shared) == "stopped")
  }

  @Test func linkUpClearsTheBoxReason() throws {
    let sbd = try Instance.remoteHogli()
    let s = try parked(sbd)
    try sbd.holdBoxTool("start")
    try sbd.sb("send", s.id, "wake up")
    try sbd.waitForHogliRuns(1)
    try sbd.waitFor(s.id, "the starting reason") { $0.reason == startingReason }
    let mark = try sbd.lastEventId(s.id)

    try sbd.openBoxGate("start")
    try sbd.waitFor("the link_up of \(s.id)", timeout: 45) { try kinds(sbd, s.id, after: mark).contains("link_up") }
    let after = try sbd.get(s.id)

    #expect(!after.reason.hasPrefix(startingReason), "\(after.reason)")
    #expect(!after.reason.contains(workspace), "\(after.reason)")
    let later = try kinds(sbd, s.id, after: mark)
    let up = try #require(later.firstIndex(of: "link_up"))
    #expect(!later[up...].contains("box"), "\(later)")
  }

  /// `sb host disconnect` drops the ask of `sb host connect`, so a start that ends after the disconnect leaves the
  /// link closed.
  @Test func aDisconnectDuringAStartKeepsTheLinkClosed() throws {
    let sbd = try Instance.remoteHogli(box: Instance.coderWorkspace("stopped", build: 2))
    try sbd.holdBoxTool("start")
    try sbd.sb("host", "connect", host)
    try sbd.waitForHogliRuns(1)

    try sbd.sb("host", "disconnect", host)
    try sbd.openBoxGate("start")
    try waitForBox(sbd, "running")
    for _ in 0..<3 { try sbd.advanceClock(31_000) }
    let deadline = Date().addingTimeInterval(Instance.timeoutScale)
    var states: Set<String> = []
    while Date() < deadline {
      states.insert(try hostRow(sbd)["link"]?.string ?? "")
      usleep(50_000)
    }

    #expect(states == ["disconnected"])
    #expect(sbd.sshStubMasters().isEmpty, "\(sbd.sshStubMasters())")
    #expect(sbd.hogliLog() == [defaultStart])
  }

  // MARK: Review fixes

  /// A box that Coder is starting runs no hogli, so the ask of `sb new` stays until the box runs and the link opens.
  @Test func newOnABoxThatCoderListsAsStartingConnectsOnceItRuns() throws {
    let sbd = try Instance.remoteHogli(box: Instance.coderWorkspace("starting", build: 2))
    try sbd.makeBoxFolder()

    let refused = try sbd.run("new", "~/sb-box-repo", "--host", host)
    #expect(refused.status == 1, "\(text(refused))")
    #expect(refused.stderr.contains(newRefusal), "\(refused.stderr)")
    for _ in 0..<2 { try sbd.advanceClock(31_000) }
    try sbd.setCoderWorkspace(workspace, Instance.coderWorkspace("running", build: 2))
    // sbd's tick runs only when the test moves the clock, so each check moves it a second to run the next tick.
    try sbd.waitFor("the link to connect once the box runs", timeout: 30) {
      try sbd.advanceClock(1_000)
      return try sbd.hostLink() == .connected
    }

    #expect(sbd.hogliLog().isEmpty)
  }

  /// `sb host ls` starts another read of `coder list` once the last one is 30 s old, though nothing wants the box.
  @Test func hostLsRereadsAStaleCoderList() throws {
    let sbd = try Instance.remoteHogli()
    try waitForBox(sbd, "running")

    try sbd.setCoderWorkspace(workspace, Instance.coderWorkspace("stopped", build: 2))
    try sbd.advanceClock(31_000)

    #expect(try sbd.sb("host", "ls").contains("The box states are "))
    try waitForBox(sbd, "stopped")
    #expect(sbd.sshStubMasters().isEmpty)
  }

  /// An open queues its start while the link is down, because sbd can't read claude's state. A claude that the
  /// reconcile then finds running gives up that place, so it never counts as both live and queued and stops no other
  /// session to make room.
  @Test func aQueuedOpenWhoseClaudeRunsStopsNoOtherSession() throws {
    let sbd = try Instance.remoteHogli(host: ["liveCap": 2])
    let a = try sbd.startOnHost("a", host: host, prompt: "slow 90")
    try sbd.waitFor(a.id, "a's slow tool", timeout: 30) { $0.state == .working }
    let c = try sbd.startOnHost("c", host: host, prompt: "hello")
    try sbd.waitFor(c.id, "c's reply", timeout: 30) { $0.lastReply == "Done: hello" && $0.claudePid != nil }
    let pid = try #require(try sbd.get(c.id).claudePid)

    try sbd.dropLinkAndRefuse("ssh: connect to host \(destination) port 22: Connection refused", host: host)
    try sbd.waitForHost(host, "the link to drop") { $0.link != .connected }
    let opened = try sbd.run("open", a.id)
    let queuedOpen = try sbd.events(a.id, kind: "start-queued")
    try sbd.restoreLink(host)
    try sbd.waitFor(a.id, "a's claude after the reconnect", timeout: 60) { $0.claudePid != nil }
    for _ in 0..<3 { try sbd.advanceClock(11_000) }

    #expect(opened.status == 0, "\(text(opened))")
    #expect(queuedOpen.count == 1, "\(queuedOpen)")
    #expect(try sbd.capStops(c.id).isEmpty)
    #expect(try sbd.get(c.id).claudePid == pid)
    let queued = (try sbd.liveStatus()["hosts"]?.array ?? []).flatMap { $0["queued"]?.array ?? [] }
    #expect(queued.isEmpty, "\(queued)")
  }
}
