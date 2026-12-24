import Foundation
import SwitchboardCore
import Testing

/// Which detached process trees refuse the delete of a worktree. OrphanTreeStopTests covers the ones that sbd stops.
@Suite(.blocking(timeLimit: .seconds(120))) struct OrphanTreeRemovalTests: DeletesOrphanTrees {
  /// The first session leaves the worktree behind, and the second one starts in it after the orphan does.
  @Test func refusesAnOrphanThatStartedBeforeTheSession() throws {
    let (sbd, first, strays) = try session()
    defer { strays.killAll() }
    try sbd.sb("rm", first.id)
    let orphan = try startOrphan(first, strays, sessionId: unknownSession)
    let s = try sbd.worktreeSession("\(sbd.home.path)/repo")
    try #require(s.cwd == first.cwd)

    let refusal = try expectRefused(sbd, s, naming: orphan, running: [orphan])

    #expect(refusal.contains("started before the session"), Comment(rawValue: refusal))
  }

  /// a.txt is on main before the session starts, so the worktree has no work that could refuse the delete.
  @Test func refusesAnOrphanThatOnlyHasAFileOpenInTheWorktree() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let repo = try sbd.repoWithOrigin()
    try sbd.commit(repo, "a.txt")
    try sbd.git(repo, "push", "-q", "origin", "main")
    let s = try sbd.worktreeSession(repo)
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let orphan = try startOrphan(s, strays, arguments: ["\(s.cwd)/a.txt"], "cd / && exec 3<\"$3\" && { \(nohupJob); }")

    let refusal = try expectRefused(sbd, s, naming: orphan, running: [orphan])

    #expect(refusal.contains("open file"), Comment(rawValue: refusal))
  }

  /// The refusal names the pane, because the server doesn't use the worktree itself.
  @Test func refusesAPaneInTheWorktreeWhoseTmuxServerWorksElsewhere() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let own = try OwnTmux(s, strays, serverFolder: "/")

    try expectRefused(sbd, s, naming: own.pane, running: [own.server, own.pane])
  }

  /// The orphan may belong to the session in the subfolder, so sbd stops nothing that the first session didn't start.
  @Test func refusesAnOrphanWhileAnotherSessionRunsInASubfolder() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let inside = "\(s.cwd)/inside"
    try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: false)
    let other = try sbd.client.call("new", ["path": .string(inside), "prompt": "hello"], as: SessionSummary.self)
    try sbd.waitFor(other.id, "the first reply") { $0.lastReply == "Done: hello" }
    let job = try startOrphan(s, strays, nohupJob)

    let r = try sbd.deleteSession(s.id)

    try #require(r.status != 0, "sbd deleted the worktree")
    #expect(r.stderr.contains("\(other.id) also runs in"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    try expectNoSignal(sbd, [job])
    #expect(try sbd.client.sessions().map(\.id).contains(other.id))
  }

  @Test func refusesAWorktreeThatAnotherSessionSharesAndSparesItsOrphan() throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let other = try sbd.worktreeSession("\(sbd.home.path)/repo")
    try #require(other.cwd == s.cwd)
    let job = try startOrphan(s, strays, nohupJob)

    let r = try sbd.deleteSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("also runs in"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    try expectNoSignal(sbd, [job])
  }

  @Test func refusesAMainCheckoutAndSparesItsOrphan() throws {
    let sbd = try Instance(config: Instance.shortStopWait)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.client.call("new", ["path": .string(repo), "prompt": "hello"], as: SessionSummary.self)
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    let strays = Strays(sbd)
    defer { strays.killAll() }
    let job = try startOrphan(s, strays, nohupJob)

    let r = try sbd.deleteSession(s.id)

    #expect(r.status != 0)
    #expect(r.stderr.contains("didn't make a worktree"), Comment(rawValue: r.stderr))
    #expect(try sbd.intact(s))
    try expectNoSignal(sbd, [job])
  }

  // MARK: Requests that keep the worktree

  @Test(arguments: KeptFolder.allCases)
  func aRequestThatKeepsTheWorktreeSparesTheTrees(_ how: KeptFolder) throws {
    let (sbd, s, strays) = try session()
    defer { strays.killAll() }
    let own = try OwnTmux(s, strays)
    // This orphan overwrites the pid file of the server, whose pid `strays.others` also holds.
    let job = try startOrphan(s, strays, nohupJob)

    try LeftoverSweepTests().request(how, sbd, s)

    for pid in [own.server, own.pane, job] { #expect(Processes.exists(Int(pid)), "sbd ended \(pid)") }
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/.git"))
  }
}
