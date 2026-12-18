import Foundation
import SwitchboardCore
import Testing

private let workspace = Instance.boxWorkspace
private let deleteCommand = "`coder delete \(workspace) --yes`"
private let removedLine = "Kept \(workspace). Delete it with \(deleteCommand) once you no longer need it."
private let notShownCreated = "sbd can't show that it created \(workspace) for this session."
private let notShownHogli = "sbd can't show that hogli created the \(workspace) that coder list shows."
private let unreachable = "error: query workspaces: dial tcp: lookup coder.example.test: no such host\n"

/// The Needs you line of a session whose box sbd kept.
private func keptLine(_ id: String, _ reason: String) -> String {
  "sbd kept \(workspace). Run `sb rm \(id)` to remove the session, and \(deleteCommand) once the box holds nothing "
    + "you need. \(reason)"
}

/// sbd never deletes a per-session workspace, because `coder delete` takes only a name and can't be bound to the id
/// that sbd checked. A creation that leaves a workspace that never ran keeps it and needs the user, and the line names
/// `sb rm` and `coder delete`. A run that leaves no workspace tries again on the schedule of the plan's D5. Each
/// attempt keeps a workspace that `coder list` already lists, and the record takes a workspace's id only when hogli's
/// output shows that the run created it and the read before the run didn't list that id.
@Suite(.blocking(timeLimit: .seconds(300))) struct FailedBoxCreationTests {
  // MARK: Fixtures

  /// A session whose box failed at its creation, as hogli leaves a workspace when Coder has no capacity. It returns
  /// once the session needs the user.
  private func failedCreation(_ sbd: Instance) throws -> (id: String, reason: String) {
    try sbd.setBoxTool("start.error", Instance.capacityOutput)
    let id = try sbd.newBoxSession()
    let summary = try sbd.waitFor(id, "Needs you for the failed creation", timeout: 30) { $0.state == .needsYou }
    return (id, summary.reason)
  }

  /// Moves sbd's clock past the hour of retries, one step at a time.
  private func passTheHour(_ sbd: Instance) throws {
    for _ in 0..<8 { try sbd.advanceClock(10 * Instance.minute) }
  }

  /// coder-stub never deleted the workspace, and its state still lists it with the id.
  private func expectKept(_ sbd: Instance, id: String?, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(sbd.coderDeletes().isEmpty, "\(sbd.coderLog())", sourceLocation: sourceLocation)
    #expect(sbd.coderId(workspace) != nil, "\(sbd.coderState().text)", sourceLocation: sourceLocation)
    if let id { #expect(sbd.coderId(workspace) == id, "\(sbd.coderState().text)", sourceLocation: sourceLocation) }
  }

  private func recordedId(_ sbd: Instance, _ id: String) throws -> String? {
    try sbd.storedSession(id)["box"]?["id"]?.string
  }

  // MARK: A failed creation keeps the workspace

  @Test func aFailedCreationKeepsTheWorkspaceAndNeedsYouWithTheWayOut() throws {
    let sbd = try Instance.remoteBoxes()

    let s = try failedCreation(sbd)
    try passTheHour(sbd)

    #expect(s.reason.contains(keptLine(s.id, "Its creation failed:")), "\(s.reason)")
    #expect(s.reason.contains(Instance.capacityLine), "\(s.reason)")
    #expect(try sbd.get(s.id).state == .needsYou)
    #expect(sbd.hogliLog() == [Instance.createArgv])
    #expect(try recordedId(sbd, s.id) == sbd.coderId(workspace))
    #expect(try sbd.storedSession(s.id)["box"]?["ran"] == false)
    expectKept(sbd, id: nil)
    #expect(sbd.coderStatus(workspace) == "failed")
  }

  @Test func rmOfAFailedCreationForgetsTheSessionAndKeepsTheWorkspace() throws {
    let sbd = try Instance.remoteBoxes()
    let s = try failedCreation(sbd)
    let created = sbd.coderId(workspace)

    let r = try sbd.run("rm", s.id)

    #expect(r.status == 0, "\(text(r))")
    #expect(r.stdout.contains(removedLine), "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
    expectKept(sbd, id: created)
    #expect(sbd.hogliLog() == [Instance.createArgv])
  }

  /// The removal job of `sb rm --done` keeps the line that `sb rm` prints, so the user learns that the workspace
  /// stayed.
  @Test func rmDoneOfAFailedCreationPrintsTheKeptLine() throws {
    let sbd = try Instance.remoteBoxes()
    let s = try failedCreation(sbd)
    try sbd.sb("done", s.id)

    let r = try sbd.run(["rm", "--done", "--yes"], timeout: 120)

    #expect(r.stdout.contains(removedLine), "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
    expectKept(sbd, id: nil)
  }

  /// `rm --worktree` of a box session would delete the box, which sbd never does, so it refuses and keeps the
  /// session. The bulk removal of `sb rm --done --worktree` keeps the flag for a box session and refuses alike.
  @Test(arguments: [false, true])
  func rmWorktreeOfAFailedCreationRefusesAndKeepsTheSession(done: Bool) throws {
    let sbd = try Instance.remoteBoxes()
    let s = try failedCreation(sbd)
    if done { try sbd.sb("done", s.id) }

    let r = try sbd.run(done ? ["rm", "--done", "--worktree", "--yes"] : ["rm", s.id, "--worktree"])

    #expect((r.stdout + r.stderr).contains("sbd doesn't delete per-session boxes"), "\(text(r))")
    #expect(try sbd.client.sessions().map(\.id) == [s.id])
    expectKept(sbd, id: nil)
  }

  // MARK: A run that leaves no workspace retries

  @Test func aRunThatLeavesNoWorkspaceRetriesOnSchedule() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.setBoxTool("begin.error", "Coder is unreachable\n")
    let id = try sbd.newBoxSession()
    try sbd.waitForBoxEvent(id, "retrying")

    try sbd.clearBoxTool("begin.error")
    try sbd.advanceClock(Instance.retryMinutes[0] * Instance.minute + 30_000)
    try sbd.waitFor(id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: hello" }

    #expect(sbd.hogliLog() == [Instance.createArgv, Instance.createArgv])
    #expect(sbd.coderDeletes().isEmpty)
    #expect(try recordedId(sbd, id) == sbd.coderId(workspace))
  }

  @Test func creationGivesUpAfterAnHourOfRunsThatLeaveNoWorkspace() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.setBoxTool("begin.error", "Coder is unreachable\n")
    let id = try sbd.newBoxSession()
    try sbd.waitForBoxEvent(id, "retrying")

    for (index, delay) in Instance.retryMinutes.enumerated() {
      try sbd.advanceClock(delay * Instance.minute + 30_000)
      try sbd.waitForHogliRuns(index + 2)
      if index < Instance.retryMinutes.count - 1 { try sbd.waitForBoxEvent(id, "retrying", index + 2) }
    }
    try sbd.waitForBoxEvent(id, "failed")
    let summary = try sbd.waitFor(id, "Needs you") { $0.state == .needsYou }
    sbd.stopSbd()
    try sbd.startSbd()
    let afterTheRestart = try sbd.get(id)

    #expect(sbd.hogliLog().count == Instance.retryMinutes.count + 1)
    #expect(sbd.coderDeletes().isEmpty)
    #expect(sbd.coderStatus(workspace) == nil)
    #expect(summary.reason.contains("Coder is unreachable"), "\(summary.reason)")
    #expect(!summary.reason.contains("sbd kept"), "\(summary.reason)")
    #expect(afterTheRestart.state == .needsYou)
  }

  // MARK: A workspace that sbd can't show it created

  /// sbd stops while hogli waits to finish the box that it created. The restarted sbd can't show that the workspace
  /// that `coder list` lists is the one that its run created, so it keeps the workspace, and the line names the way out.
  @Test func aCreationThatARestartInterruptedKeepsTheWorkspaceWithTheWayOut() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("start")
    let id = try sbd.newBoxSession()
    try sbd.waitFor("hogli's workspace", timeout: 30) { sbd.coderId(workspace) != nil }
    let created = sbd.coderId(workspace)

    sbd.killSbd()
    try sbd.releaseBoxGateIfHeld("start")
    try sbd.clearBoxTool("start.gate")
    try sbd.startSbd()
    let summary = try sbd.waitFor(id, "Needs you for the interrupted creation", timeout: 30) { $0.state == .needsYou }
    try passTheHour(sbd)

    #expect(summary.reason.contains(keptLine(id, notShownCreated)), "\(summary.reason)")
    #expect(try recordedId(sbd, id) == nil)
    #expect(sbd.hogliLog() == [Instance.createArgv])
    expectKept(sbd, id: created)
  }

  /// Someone else creates the workspace while sbd's hogli waits to read Coder, so hogli starts nothing and exits 1.
  @Test func aWorkspaceThatAppearedBeforeHogliReadCoderIsKept() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("begin")
    let id = try sbd.newBoxSession()
    try sbd.waitForHogliRuns(1)
    let theirs = "theirs-\(UUID().uuidString.lowercased())"

    try sbd.setCoderWorkspace(workspace, Instance.coderWorkspace("failed", build: 1, id: theirs))
    try sbd.openBoxGate("begin")
    let summary = try sbd.waitFor(id, "Needs you", timeout: 30) { $0.state == .needsYou }
    try passTheHour(sbd)
    let r = try sbd.run("rm", id)

    #expect(summary.reason.contains(keptLine(id, notShownHogli)), "\(summary.reason)")
    #expect(r.status == 0, "\(text(r))")
    #expect(r.stdout.contains(removedLine), "\(text(r))")
    #expect(sbd.hogliLog() == [Instance.createArgv])
    expectKept(sbd, id: theirs)
  }

  /// Someone else creates the workspace after hogli read Coder, so coderd refuses hogli's create.
  @Test func aWorkspaceThatWonTheRaceForTheCreateIsKept() throws {
    let sbd = try Instance.remoteBoxes()
    let theirs = "theirs-\(UUID().uuidString.lowercased())"
    try sbd.setBoxTool("create.conflict", Instance.coderWorkspace("failed", build: 1, id: theirs).text)
    let id = try sbd.newBoxSession()

    let summary = try sbd.waitFor(id, "Needs you", timeout: 30) { $0.state == .needsYou }

    #expect(summary.reason.contains(keptLine(id, notShownHogli)), "\(summary.reason)")
    #expect(try recordedId(sbd, id) == nil)
    expectKept(sbd, id: theirs)
  }

  /// A workspace that existed before the run under another name and took the box's name during it shows hogli's
  /// "Created." line, but its id was in the read before the run, so the record never takes it.
  @Test func aWorkspaceWhoseIdTheReadBeforeTheRunListedIsKept() throws {
    let sbd = try Instance.remoteBoxes()
    let older = "older-\(UUID().uuidString.lowercased())"
    try sbd.setCoderWorkspace("devbox-tester-old", Instance.coderWorkspace("running", build: 4, agents: 1, id: older))
    try sbd.holdBoxTool("start")
    let id = try sbd.newBoxSession()
    try sbd.waitFor("hogli's workspace", timeout: 30) { sbd.coderId(workspace) != nil }

    try sbd.setCoderWorkspace("devbox-tester-old", nil)
    try sbd.setCoderWorkspace(workspace, Instance.coderWorkspace("starting", build: 4, id: older))
    try sbd.openBoxGate("start")
    let summary = try sbd.waitFor(id, "Needs you", timeout: 30) { $0.state == .needsYou }

    #expect(summary.reason.contains(keptLine(id, notShownHogli)), "\(summary.reason)")
    #expect(try recordedId(sbd, id) == nil)
    #expect(sbd.stubCalls(in: sbd.perSessionSB(workspace)).isEmpty)
    expectKept(sbd, id: older)
  }

  /// A read of `coder list` that fails after hogli ran can't show what the run left, so the attempt retries. The
  /// next attempt reads the workspace first and keeps it.
  @Test func aWorkspaceThatAFailedReadHidIsKeptAtTheNextAttempt() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("begin")
    let id = try sbd.newBoxSession()
    try sbd.waitForHogliRuns(1)

    try sbd.setBoxTool("list.error", unreachable)
    try sbd.openBoxGate("begin")
    try sbd.waitForBoxEvent(id, "retrying")
    try sbd.clearBoxTool("list.error")
    try sbd.advanceClock(Instance.retryMinutes[0] * Instance.minute + 30_000)
    let summary = try sbd.waitFor(id, "Needs you", timeout: 30) { $0.state == .needsYou }

    #expect(summary.reason.contains(keptLine(id, notShownCreated)), "\(summary.reason)")
    #expect(sbd.hogliLog() == [Instance.createArgv])
    expectKept(sbd, id: nil)
  }

  /// A give-up whose read of `coder list` fails can't tell whether the last run left a workspace, so its line says so
  /// and names the way out.
  @Test func aGiveUpWhoseReadFailsSaysItCantTell() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("begin")
    let id = try sbd.newBoxSession()
    try sbd.waitForHogliRuns(1)

    try sbd.setBoxTool("list.error", unreachable)
    try sbd.openBoxGate("begin")
    try sbd.clearBoxTool("begin.gate")
    try sbd.waitForBoxEvent(id, "retrying")
    try passTheHour(sbd)
    let summary = try sbd.waitFor(id, "Needs you", timeout: 30) { $0.state == .needsYou }

    #expect(summary.reason.contains(keptLine(id, "sbd can't tell whether \(workspace) exists:")), "\(summary.reason)")
    #expect(sbd.hogliLog() == [Instance.createArgv])
    #expect(sbd.coderDeletes().isEmpty)
  }

  /// sbd read the box running with an agent, so the box may hold work even though it reads failed at build 1 now.
  @Test func rmAfterSbdSawTheBoxRunKeepsIt() throws {
    let sbd = try Instance.remoteBoxes(config: Instance.shortHostWait)
    try sbd.setSSHStub("refuse", "ssh: connect to host coder.\(workspace) port 22: Connection refused\n")
    let id = try sbd.newBoxSession()
    _ = try sbd.waitFor("the record's ran", fetch: { try sbd.storedSession(id)["box"] }, until: { $0["ran"] == true })
    let created = try #require(sbd.coderId(workspace))

    try sbd.setCoderWorkspace(workspace, Instance.coderWorkspace("failed", build: 1, id: created))
    try passTheHour(sbd)
    // rm refuses while an attempt of the creation runs. The last step of the clock can begin an attempt.
    _ = try sbd.waitFor(
      "the attempt to end", fetch: { try sbd.events(id, kind: "box").last?.data["state"]?.string },
      until: { $0 != "starting" })
    let r = try sbd.run("rm", id)

    #expect(r.status == 0, "\(text(r))")
    #expect(r.stdout.contains(removedLine), "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog() == [Instance.createArgv])
    expectKept(sbd, id: created)
  }

  /// An open asks for the box again, so a creation that gave up starts a new schedule.
  @Test func openAfterGivingUpStartsTheCreationAgain() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.setBoxTool("begin.error", "Coder is unreachable\n")
    let id = try sbd.newBoxSession()
    try sbd.waitForBoxEvent(id, "retrying")
    let retrying = try sbd.get(id)
    for (index, delay) in Instance.retryMinutes.enumerated() {
      try sbd.advanceClock(delay * Instance.minute + 30_000)
      try sbd.waitForHogliRuns(index + 2)
      if index < Instance.retryMinutes.count - 1 { try sbd.waitForBoxEvent(id, "retrying", index + 2) }
    }
    try sbd.waitForBoxEvent(id, "failed")
    let gaveUp = try sbd.get(id)

    try sbd.clearBoxTool("begin.error")
    let opened = try sbd.run("open", id)
    let replied = try sbd.waitFor(id, "the reply once the box runs", timeout: 60) { $0.lastReply == "Done: hello" }

    // The app reads the session's terminals again when `preparing` ends.
    #expect(retrying.preparing == true)
    #expect(gaveUp.preparing == nil)
    #expect(replied.preparing == nil)
    #expect(opened.status == 0, "\(text(opened))")
    #expect(sbd.hogliLog().count == Instance.retryMinutes.count + 2)
    #expect(try recordedId(sbd, id) == sbd.coderId(workspace))
  }
}
