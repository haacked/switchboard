import Foundation
import SwitchboardCore
import Testing

private let branch = "tester/feat-x"
private let workspace = "devbox-tester-feat-x"
private let minute: Int64 = 60_000
private let createArgv = ["devbox:start", "feat-x", "--no-start-app", "--region", "us-east-1"]

/// What hogli prints when Coder has no capacity. hogli prints its error last, in red, and leaves the new workspace
/// failed with no agent.
private let capacityOutput =
  "Waiting for the build...\n\u{1B}[31mVcpuLimitExceeded: no c7i.4xlarge capacity in us-east-1\u{1B}[0m\n"
private let capacityLine = "VcpuLimitExceeded: no c7i.4xlarge capacity in us-east-1"

/// The minutes from each failed creation to the next one, per the plan's D5, before the creation gives up.
private let retryMinutes: [Int64] = [5, 10, 20, 20, 20]

/// The Needs you line of a failed creation whose delete the rule refused.
private let keptLine =
  "sbd can't show that \(workspace) never ran, so it kept it. Check it and delete it with "
  + "`coder delete \(workspace) --yes`"

/// sbd deletes a per-session workspace without the lossless checks only when it can show that sbd created it for the
/// session and that no build of it succeeded: the record has an id and `ran` is false, no hogli runs for it, and a
/// fresh `coder list` lists the record's name with the record's id at build 1, failed on a start, with no agent. A
/// retry deletes the failed workspace first and creates it again from build 1. Each refusal keeps the workspace,
/// so coder-stub's log has no `delete` and its state still lists the workspace.
@Suite(.blocking(timeLimit: .seconds(300))) struct FailedBoxDeleteTests {
  // MARK: Fixtures

  private func waitForHogliRuns(_ sbd: Instance, _ count: Int) throws {
    try sbd.waitFor("hogli's run \(count)", timeout: 30) { sbd.hogliLog().count >= count }
  }

  /// Waits for the session's `box` event with the state, the `count`th of that state, and returns it.
  @discardableResult
  private func waitForBoxEvent(_ sbd: Instance, _ id: String, _ state: String, _ count: Int = 1) throws -> Event {
    try sbd.waitFor(
      "box event \(count) with state \(state) for \(id)", timeout: 30,
      fetch: { () -> Event? in
        let events = try sbd.events(id, kind: "box").filter { $0.data["state"]?.string == state }
        return events.count >= count ? events[count - 1] : nil
      }, until: { _ in true })
  }

  private func newSession(_ sbd: Instance) throws -> String {
    let r = try sbd.newOnBoxes(branch, ["--prompt", "hello"])
    try #require(r.status == 0, "\(text(r))")
    return try sbd.id(of: try #require(JSON.parse(r.stdout), "\(r.stdout)"))
  }

  /// A session whose box failed at its creation, as hogli leaves a workspace when Coder has no capacity, and the
  /// id that sbd recorded for it. It returns once sbd scheduled the retry.
  private func failedCreation(_ sbd: Instance) throws -> (id: String, workspaceId: String) {
    try sbd.setBoxTool("start.error", capacityOutput)
    let id = try newSession(sbd)
    try waitForBoxEvent(sbd, id, "retrying")
    let recorded = try sbd.waitFor(
      "the record's id", fetch: { try sbd.storedSession(id)["box"]?["id"]?.string }, until: { !$0.isEmpty })
    return (id, recorded)
  }

  /// Sets the failed workspace's build number, as a failed start on top of an earlier build leaves it.
  private func setBuild(_ sbd: Instance, _ build: Int, id: String) throws {
    try sbd.setCoderWorkspace(workspace, Instance.coderWorkspace("failed", build: build, id: id))
  }

  private func passTheRetry(_ sbd: Instance, _ index: Int = 0) throws {
    try sbd.advanceClock(retryMinutes[index] * minute + 30_000)
  }

  /// Moves sbd's clock past the hour of retries, one step at a time.
  private func passTheHour(_ sbd: Instance) throws {
    for _ in 0..<8 { try sbd.advanceClock(10 * minute) }
  }

  /// coder-stub never deleted the workspace, and its state still lists it with the id.
  private func expectKept(_ sbd: Instance, id: String, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(sbd.coderDeletes().isEmpty, "\(sbd.coderLog())", sourceLocation: sourceLocation)
    #expect(sbd.coderId(workspace) == id, "\(sbd.coderState().text)", sourceLocation: sourceLocation)
  }

  // MARK: Deletes

  @Test func aFailedCreationDeletesTheWorkspaceAndRecreatesItOnSchedule() throws {
    let sbd = try Instance.remoteBoxes()
    let s = try failedCreation(sbd)

    try sbd.clearBoxTool("start.error")
    try passTheRetry(sbd)
    try sbd.waitFor(s.id, "the reply once the second box runs", timeout: 60) { $0.lastReply == "Done: hello" }

    #expect(sbd.coderDeletes() == [workspace])
    #expect(sbd.hogliLog() == [createArgv, createArgv])
    #expect(sbd.coderState()["workspaces"]?[workspace]?["build_number"] == 1)
    #expect(sbd.coderId(workspace) != s.workspaceId)
    #expect(try sbd.storedSession(s.id)["box"]?["id"]?.string == sbd.coderId(workspace))
  }

  @Test func creationGivesUpAfterAnHourDeletesTheWorkspaceAndMovesToNeedsYou() throws {
    let sbd = try Instance.remoteBoxes()
    let s = try failedCreation(sbd)

    for (index, _) in retryMinutes.enumerated() {
      try passTheRetry(sbd, index)
      try waitForHogliRuns(sbd, index + 2)
      // The next retry's time counts from this failure, so the clock moves on only once sbd scheduled it.
      if index < retryMinutes.count - 1 { try waitForBoxEvent(sbd, s.id, "retrying", index + 2) }
    }
    try waitForBoxEvent(sbd, s.id, "failed")
    try sbd.waitFor("the last delete") { sbd.coderStatus(workspace) == nil }
    let summary = try sbd.waitFor(s.id, "Needs you") { $0.state == .needsYou }

    let socketAfterTheDelete = FileManager.default.fileExists(atPath: sbd.boxSocket(session: s.id))
    sbd.stopSbd()
    try sbd.startSbd()
    let afterTheRestart = try sbd.get(s.id)

    #expect(sbd.hogliLog().count == retryMinutes.count + 1)
    #expect(sbd.coderDeletes() == Array(repeating: workspace, count: retryMinutes.count + 1))
    #expect(summary.reason.contains(capacityLine), "\(summary.reason)")
    #expect(try sbd.storedSession(s.id)["box"]?["deletedAt"]?.int != nil)
    // A deleted box keeps no site, so neither sbd nor its restart listens on the box's socket.
    #expect(!socketAfterTheDelete)
    #expect(!FileManager.default.fileExists(atPath: sbd.boxSocket(session: s.id)))
    #expect(afterTheRestart.state == .needsYou)
    #expect(afterTheRestart.reason.contains(capacityLine), "\(afterTheRestart.reason)")
  }

  /// Plain `rm` and `rm --worktree` both delete a workspace that failed at its creation.
  @Test(arguments: [[], ["--worktree"]])
  func removingASessionWhoseCreationFailedDeletesTheWorkspace(flags: [String]) throws {
    let sbd = try Instance.remoteBoxes()
    let s = try failedCreation(sbd)

    let r = try sbd.run(["rm", s.id] + flags)
    try passTheHour(sbd)

    #expect(r.status == 0, "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.coderDeletes() == [workspace])
    #expect(sbd.coderStatus(workspace) == nil)
    #expect(sbd.hogliLog() == [createArgv])
  }

  // MARK: Refusals

  /// sbd stops while hogli runs, and someone else creates the workspace before hogli reads Coder, so hogli creates
  /// nothing. The restarted sbd never saw the workspace absent and then created, so the record has no id and sbd
  /// never deletes the workspace.
  @Test func refusesAWorkspaceSbdDidNotCreate() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("begin")
    let id = try newSession(sbd)
    try waitForHogliRuns(sbd, 1)
    let theirs = "theirs-\(UUID().uuidString.lowercased())"

    sbd.killSbd()
    try setBuild(sbd, 1, id: theirs)
    try sbd.releaseBoxGateIfHeld("begin")
    try sbd.clearBoxTool("begin.gate")
    try sbd.startSbd()
    let summary = try sbd.waitFor(id, "Needs you for a workspace sbd didn't create", timeout: 30) {
      $0.state == .needsYou
    }
    try passTheHour(sbd)
    let record = try sbd.storedSession(id)["box"]
    _ = try sbd.run("rm", id)

    expectKept(sbd, id: theirs)
    #expect(record?["id"] == nil || record?["id"] == .null, "\(record?.text ?? "no box")")
    #expect(summary.reason.contains(keptLine), "\(summary.reason)")
    #expect(sbd.coderStatus(workspace) == "failed")
  }

  /// Someone else creates the workspace while sbd's hogli waits to read Coder, so hogli starts nothing and exits 1.
  /// hogli printed no creation line, so the record gets no id, and neither a retry nor `rm` deletes the workspace.
  @Test func refusesAWorkspaceSbdDidNotCreateWithoutARestart() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.holdBoxTool("begin")
    let id = try newSession(sbd)
    try waitForHogliRuns(sbd, 1)
    let theirs = "theirs-\(UUID().uuidString.lowercased())"

    try setBuild(sbd, 1, id: theirs)
    try sbd.openBoxGate("begin")
    try sbd.clearBoxTool("begin.gate")
    let summary = try sbd.waitFor(id, "Needs you for a workspace sbd didn't create", timeout: 30) {
      $0.state == .needsYou
    }
    try passTheHour(sbd)
    let record = try sbd.storedSession(id)["box"]
    let r = try sbd.run("rm", id)

    expectKept(sbd, id: theirs)
    #expect(record?["id"] == nil || record?["id"] == .null, "\(record?.text ?? "no box")")
    #expect(summary.reason.contains(keptLine), "\(summary.reason)")
    #expect(r.stdout.contains(keptLine), "\(text(r))")
    #expect(sbd.hogliLog() == [createArgv])
    #expect(sbd.coderStatus(workspace) == "failed")
  }

  /// Someone else creates the workspace after hogli read Coder and before its `coder create`, so coderd refuses the
  /// create. hogli printed its "Creating devbox" line, but nothing shows that its create made the workspace, so the
  /// record gets no id, and neither the hour of retries nor `rm` deletes the workspace.
  @Test func refusesAWorkspaceThatWonTheRaceForTheCreate() throws {
    let sbd = try Instance.remoteBoxes()
    let theirs = "theirs-\(UUID().uuidString.lowercased())"
    try sbd.setBoxTool("create.conflict", Instance.coderWorkspace("failed", build: 1, id: theirs).text)
    let id = try newSession(sbd)

    let summary = try sbd.waitFor(id, "Needs you for a workspace sbd didn't create", timeout: 30) {
      $0.state == .needsYou
    }
    try passTheHour(sbd)
    let record = try sbd.storedSession(id)["box"]
    let r = try sbd.run("rm", id)

    expectKept(sbd, id: theirs)
    #expect(record?["id"] == nil || record?["id"] == .null, "\(record?.text ?? "no box")")
    #expect(summary.reason.contains(keptLine), "\(summary.reason)")
    #expect(r.status == 0, "\(text(r))")
    #expect(r.stdout.contains(keptLine), "\(text(r))")
    #expect(try sbd.client.sessions().isEmpty)
    #expect(sbd.hogliLog() == [createArgv])
    #expect(sbd.coderStatus(workspace) == "failed")
  }

  /// The plan's D12 runs the delete at the retry, so the id can change between the failure and the delete.
  @Test func refusesAWorkspaceWhoseIdChanged() throws {
    let sbd = try Instance.remoteBoxes()
    let s = try failedCreation(sbd)
    let other = "other-\(UUID().uuidString.lowercased())"

    try setBuild(sbd, 1, id: other)
    try passTheRetry(sbd)
    let summary = try sbd.waitFor(s.id, "Needs you", timeout: 30) { $0.state == .needsYou }
    try passTheHour(sbd)

    expectKept(sbd, id: other)
    #expect(sbd.hogliLog() == [createArgv])
    #expect(summary.reason.contains(keptLine), "\(summary.reason)")
  }

  /// A workspace whose build 3 failed may hold the work of builds 1 and 2, which succeeded.
  @Test func refusesAWorkspaceWithABuildThatSucceeded() throws {
    let sbd = try Instance.remoteBoxes()
    try sbd.setBoxTool("start.error", capacityOutput)
    try sbd.holdBoxTool("start")
    let id = try newSession(sbd)
    try waitForHogliRuns(sbd, 1)
    // hogli logs its run before it creates the workspace.
    let created = try sbd.waitFor("the new workspace", fetch: { sbd.coderId(workspace) }, until: { _ in true })

    try setBuild(sbd, 3, id: created)
    try sbd.openBoxGate("start")
    _ = try sbd.waitFor(
      "the record's id", fetch: { try sbd.storedSession(id)["box"]?["id"]?.string }, until: { $0 == created })
    try passTheRetry(sbd)
    let summary = try sbd.waitFor(id, "Needs you", timeout: 30) { $0.state == .needsYou }
    try passTheHour(sbd)

    expectKept(sbd, id: created)
    #expect(sbd.coderState()["workspaces"]?[workspace]?["build_number"] == 3)
    #expect(sbd.hogliLog() == [createArgv])
    #expect(summary.reason.contains(keptLine), "\(summary.reason)")
  }

  /// sbd read the box running with an agent, so the box may hold work even though it reads failed at build 1 now.
  @Test func refusesAfterSbdSawItRun() throws {
    let sbd = try Instance.remoteBoxes(config: Instance.shortHostWait)
    try sbd.setSSHStub("refuse", "ssh: connect to host coder.\(workspace) port 22: Connection refused\n")
    let id = try newSession(sbd)
    _ = try sbd.waitFor("the record's ran", fetch: { try sbd.storedSession(id)["box"] }, until: { $0["ran"] == true })
    let created = try #require(sbd.coderId(workspace))

    try setBuild(sbd, 1, id: created)
    try passTheHour(sbd)
    _ = try sbd.run("rm", id)

    expectKept(sbd, id: created)
    #expect(sbd.hogliLog() == [createArgv])
  }

  @Test func refusesWhenCoderListFails() throws {
    let sbd = try Instance.remoteBoxes()
    let s = try failedCreation(sbd)

    try sbd.setBoxTool("list.error", "error: query workspaces: dial tcp: lookup coder.example.test: no such host\n")
    try passTheRetry(sbd)
    try passTheHour(sbd)

    expectKept(sbd, id: s.workspaceId)
    #expect(sbd.hogliLog() == [createArgv])
  }

  /// Output that is not JSON, and JSON that lists the workspace without the build that the rule reads.
  @Test(arguments: ["<html><body>502 Bad Gateway</body></html>\n", "[{\"name\": \"\(workspace)\"}]\n"])
  func refusesWhenCoderListIsUnreadable(output: String) throws {
    let sbd = try Instance.remoteBoxes()
    let s = try failedCreation(sbd)

    try sbd.setBoxTool("list.garbage", output)
    try passTheRetry(sbd)
    try passTheHour(sbd)

    expectKept(sbd, id: s.workspaceId)
    #expect(sbd.hogliLog() == [createArgv])
  }

  @Test func aRefusalStopsRetriesAndMovesToNeedsYou() throws {
    let sbd = try Instance.remoteBoxes()
    let s = try failedCreation(sbd)

    try setBuild(sbd, 2, id: s.workspaceId)
    try passTheRetry(sbd)
    let summary = try sbd.waitFor(s.id, "Needs you", timeout: 30) { $0.state == .needsYou }
    try passTheHour(sbd)

    expectKept(sbd, id: s.workspaceId)
    #expect(sbd.hogliLog() == [createArgv])
    #expect(summary.reason.contains(keptLine), "\(summary.reason)")
    #expect(try sbd.get(s.id).state == .needsYou)
  }

  // MARK: Parity

  /// The delete before a retry, the delete when the creation gives up, and the delete of `rm` run one rule, so a
  /// workspace at build 2 gets the same refusal on each path.
  @Test func theRetryTheGiveUpAndRmRefuseABuild2WorkspaceAlike() throws {
    let retry = try Instance.remoteBoxes()
    let r = try failedCreation(retry)
    try setBuild(retry, 2, id: r.workspaceId)
    try passTheRetry(retry)
    let retryReason = try retry.waitFor(r.id, "Needs you on the retry", timeout: 30) { $0.state == .needsYou }.reason

    let giveUp = try Instance.remoteBoxes()
    let g = try failedCreation(giveUp)
    for index in retryMinutes.indices.dropLast() {
      try passTheRetry(giveUp, index)
      try waitForHogliRuns(giveUp, index + 2)
      try waitForBoxEvent(giveUp, g.id, "retrying", index + 2)
    }
    try giveUp.holdBoxTool("start")
    try passTheRetry(giveUp, retryMinutes.count - 1)
    try waitForHogliRuns(giveUp, retryMinutes.count + 1)
    let last = try giveUp.waitFor("the last workspace", fetch: { giveUp.coderId(workspace) }, until: { _ in true })
    try setBuild(giveUp, 2, id: last)
    try giveUp.openBoxGate("start")
    let giveUpReason = try giveUp.waitFor(g.id, "Needs you on giving up", timeout: 30) { $0.state == .needsYou }
      .reason

    let rm = try Instance.remoteBoxes()
    let m = try failedCreation(rm)
    try setBuild(rm, 2, id: m.workspaceId)
    let removed = try rm.run("rm", m.id)

    #expect(retryReason.contains(keptLine), "\(retryReason)")
    #expect(giveUpReason == retryReason)
    #expect((removed.stdout + removed.stderr).contains(keptLine), "\(text(removed))")
    #expect(try rm.client.sessions().isEmpty)
    expectKept(retry, id: r.workspaceId)
    // Each retry deleted the workspace that the failure before it left, and the give-up deleted nothing.
    #expect(giveUp.coderDeletes().count == retryMinutes.count, "\(giveUp.coderLog())")
    #expect(giveUp.coderId(workspace) == last, "\(giveUp.coderState().text)")
    expectKept(rm, id: m.workspaceId)
  }
}
