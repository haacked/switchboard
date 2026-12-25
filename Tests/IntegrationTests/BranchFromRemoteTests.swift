import Foundation
import SwitchboardCore
import Testing

/// The branch that a test's remote has. The slug of "Pushed" with `branchPrefix` makes the same name.
private let branch = "haacked/pushed"

/// A sbd and a checkout on this Mac or on the host `mini`. The checkout's HEAD is one commit ahead of
/// the first commit, which is the only one that a remote's main has.
private struct Bench {
  typealias Place = BranchFromRemoteTests.Place
  typealias Checkout = BranchFromRemoteTests.Checkout

  let sbd: Instance
  let place: Place
  let repo: String
  let first: String
  let head: String

  init(_ place: Place = .mac) throws {
    let config: [String: JSON] = ["branchPrefix": "haacked/"]
    self.place = place
    sbd = try place == .mac ? Instance(config: config) : Instance.remote(config: config)
    repo = try Repos.create("\(place == .mac ? sbd.home.path : sbd.boxHome)/ledger")
    first = try sbd.git(repo, "rev-parse", "HEAD")
    head = try Repos.commit(repo, "not pushed")
  }

  /// The checkout, and the remote origin whose `branch` is at `tip`.
  static func withPushedBranch(_ place: Place = .mac, _ checkout: Checkout = .full) throws -> (Bench, tip: String) {
    let b = try Bench(place)
    let tip = try pushBranch(to: try b.addRemote("origin"))
    if checkout == .singleBranch {
      try b.sbd.git(b.repo, "config", "remote.origin.fetch", "+refs/heads/main:refs/remotes/origin/main")
    }
    return (b, tip)
  }

  /// Adds a remote that has main at the first commit, and returns the path of its bare repo.
  func addRemote(_ name: String) throws -> String {
    let path = try makeBareRemote("\(sbd.home.path)/\(name).git", of: repo, at: first)
    try sbd.git(repo, "remote", "add", name, path)
    return path
  }

  /// Adds the remote origin that git can't read, and returns a text that its URL holds. Nothing listens on port 1.
  func addUnreadableOrigin() throws -> String {
    let secret = "s3cret-token"
    try sbd.git(repo, "remote", "add", "origin", "http://\(secret)@127.0.0.1:1/acme/ledger.git")
    return secret
  }

  /// Runs `sb new` on the checkout, whatever its exit status.
  func new(_ args: [String]) throws -> CommandResult {
    let folder = place == .mac ? [repo] : ["~/ledger", "--host", "mini"]
    return try sbd.run(["new"] + folder + args + ["--json"])
  }

  func start(_ args: [String] = ["--branch", branch]) throws -> SessionSummary {
    let r = try new(args)
    try #require(r.status == 0, "\(text(r))")
    return try decode(SessionSummary.self, r.stdout)
  }

  /// The folders that sbd made for worktrees on the host. `expectNoTrace` reads only this Mac's.
  func hostFolders() -> [String] { FileManager.default.subpaths(atPath: "\(sbd.boxHome)/worktrees") ?? [] }

  /// Checks that the session runs in a worktree on `branch`, or on the passed one, whose HEAD is `commit`.
  func expectWorktree(
    _ s: SessionSummary, on name: String = branch, at commit: String, sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    #expect(s.branch == name, sourceLocation: sourceLocation)
    #expect(try sbd.git(s.cwd, "branch", "--show-current") == name, sourceLocation: sourceLocation)
    #expect(try sbd.git(s.cwd, "rev-parse", "HEAD") == commit, sourceLocation: sourceLocation)
  }

  func expectUpstream(
    _ s: SessionSummary, on remote: String = "origin", sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let upstream = try sbd.git(s.cwd, "rev-parse", "--abbrev-ref", "\(branch)@{upstream}")
    #expect(upstream == "\(remote)/\(branch)", sourceLocation: sourceLocation)
  }
}

/// Makes a bare repo at `path` whose main is `commit` of `repo`.
private func makeBareRemote(_ path: String, of repo: String, at commit: String = "main") throws -> String {
  try Repos.git(repo, "init", "-q", "--bare", "-b", "main", path)
  try Repos.git(repo, "push", "-q", path, "\(commit):refs/heads/main")
  return path
}

/// Puts a commit that no checkout has on `name` in the bare repo, and returns its sha.
private func pushBranch(_ name: String = branch, to remote: String) throws -> String {
  let tip = try Repos.git(remote, Repos.identity + ["commit-tree", "main^{tree}", "-p", "main", "-m", "pushed"])
  try Repos.git(remote, "update-ref", "refs/heads/\(name)", tip)
  return tip
}

/// The commit that a new worktree starts at when its branch has no local copy: the remote's tip when the remote has
/// the branch, and the checkout's HEAD only when the remote is shown not to have it.
@Suite(.blocking(timeLimit: .seconds(180))) struct BranchFromRemoteTests {
  enum Place {
    case mac, host
  }

  enum Checkout {
    case full, singleBranch
  }

  // MARK: The remote has the branch

  @Test(arguments: [(.mac, .full), (.mac, .singleBranch), (.host, .full)] as [(Place, Checkout)])
  func aBranchOnlyOnTheRemoteStartsAtItsTipAndTracksIt(_ place: Place, _ checkout: Checkout) throws {
    let (b, tip) = try Bench.withPushedBranch(place, checkout)

    let s = try b.start()

    try b.expectWorktree(s, at: tip)
    try b.expectUpstream(s)
  }

  @Test func theOnlyRemoteIsAskedWhateverItsName() throws {
    let b = try Bench()
    let tip = try pushBranch(to: try b.addRemote("upstream"))

    let s = try b.start()

    try b.expectWorktree(s, at: tip)
    try b.expectUpstream(s, on: "upstream")
  }

  // MARK: The remote lacks the branch

  enum Missing: CaseIterable {
    case neverPushed
    /// The checkout still has the remote-tracking ref of a branch that the remote deleted.
    case staleTrackingRef
    /// Another remote has the branch, but sbd asks only origin.
    case onAnotherRemote
  }

  @Test(arguments: Missing.allCases)
  func aBranchThatOriginLacksStartsAtHead(_ missing: Missing) throws {
    let b = try Bench()
    _ = try b.addRemote("origin")
    switch missing {
    case .neverPushed: break
    case .staleTrackingRef: try b.sbd.git(b.repo, "update-ref", "refs/remotes/origin/\(branch)", b.first)
    case .onAnotherRemote: _ = try pushBranch(to: try b.addRemote("fork"))
    }

    let s = try b.start()

    try b.expectWorktree(s, at: b.head)
  }

  // MARK: sbd can't tell

  /// "Pushed" makes the name of `branch`, so both starts ask about the same branch.
  @Test(
    arguments: [
      (.mac, ["--branch", branch]), (.mac, ["--worktree", "--name", "Pushed"]), (.host, ["--branch", branch]),
    ] as [(Place, [String])])
  func anUnreadableRemoteFailsTheStartAndLeavesNothing(_ place: Place, _ args: [String]) throws {
    let b = try Bench(place)
    let secret = try b.addUnreadableOrigin()

    let r = try b.sbd.expectNoTrace(in: b.repo) { try b.new(args) }

    #expect(r.status != 0, "\(text(r))")
    #expect(r.stderr.contains("can't"), "\(text(r))")
    #expect(r.stderr.contains(branch), "\(text(r))")
    #expect(r.stderr.contains("--base HEAD"), "\(text(r))")
    #expect(!(r.stdout + r.stderr).contains(secret), "\(text(r))")
    #expect(b.hostFolders() == [])
  }

  @Test func severalRemotesWithoutAnOriginFailTheStart() throws {
    let b = try Bench()
    _ = try pushBranch(to: try b.addRemote("fork"))
    _ = try b.addRemote("upstream")

    let r = try b.sbd.expectNoTrace(in: b.repo) { try b.new(["--branch", branch]) }

    #expect(r.status != 0, "\(text(r))")
    #expect(r.stderr.contains("--base HEAD"), "\(text(r))")
  }

  // MARK: No remote is needed

  enum Unasked: CaseIterable {
    case noRemote, baseHead, localBranch
  }

  @Test(arguments: Unasked.allCases)
  func aStartThatNeedsNoRemoteWorksWithoutAReadableOne(_ unasked: Unasked) throws {
    let b = try Bench()
    if unasked != .noRemote { _ = try b.addUnreadableOrigin() }
    if unasked == .localBranch { try b.sbd.git(b.repo, "branch", branch, b.first) }

    let s = try b.start(["--branch", branch] + (unasked == .baseHead ? ["--base", "HEAD"] : []))

    try b.expectWorktree(s, at: unasked == .localBranch ? b.first : b.head)
  }

  // MARK: Names that sbd makes up

  @Test func aMadeUpNameThatTheRemoteHasGetsASuffix() throws {
    let (b, _) = try Bench.withPushedBranch()

    let s = try b.start(["--worktree", "--name", "Pushed"])

    let made = try #require(s.branch)
    #expect(made.hasPrefix("\(branch)-"), "\(made)")
    try b.expectWorktree(s, on: made, at: b.head)
  }

  @Test func aFollowupContinuesARemoteBranchOnlyWhenTheStartNamesIt() throws {
    let (b, tip) = try Bench.withPushedBranch()
    let f = try add(b.sbd, ["prompt": "Pushed."])
    let start = ["followup", "start", "--json", f.id, "--path", b.repo]

    let refused = try b.sbd.expectNoTrace(in: b.repo) { try b.sbd.run(start) }

    #expect(refused.status != 0, "\(text(refused))")
    #expect(refused.stderr.contains(branch), "\(text(refused))")
    #expect(refused.stderr.contains("--branch"), "\(text(refused))")
    #expect(try b.sbd.get(f.id).state == .notStarted)

    let s = try decode(SessionSummary.self, b.sbd.sb(start + ["--branch", branch]))
    #expect(s.id == f.id)
    try b.expectWorktree(s, at: tip)
    try b.expectUpstream(s)
  }

  // MARK: Other callers

  @Test func spawnContinuesABranchThatOnlyTheRemoteHas() throws {
    let (b, tip) = try Bench.withPushedBranch()

    let s = try decode(
      SessionSummary.self,
      b.sbd.sb("spawn", "--repo", b.repo, "--branch", branch, "--prompt", "Go on.", "--json"))

    try b.expectWorktree(s, at: tip)
    try b.expectUpstream(s)
  }

  /// `git remote -v` must name the item's repo on github.com, or sbd refuses the checkout before it reads a branch.
  /// The push URL names it, and the fetch URL is the local remote.
  @Test func anItemsStartContinuesABranchThatOnlyTheRemoteHas() throws {
    let b = try ItemsBench()
    let origin = try makeBareRemote("\(b.sbd.home.path)/origin.git", of: b.repo)
    let tip = try pushBranch(ItemsBench.branch, to: origin)
    try Repos.git(b.repo, "remote", "set-url", "--push", "origin", "https://github.com/\(ItemsBench.repository).git")
    try Repos.git(b.repo, "remote", "set-url", "origin", origin)

    let s = try b.start()

    #expect(try b.sbd.git(s.cwd, "branch", "--show-current") == ItemsBench.branch)
    #expect(try b.sbd.git(s.cwd, "rev-parse", "HEAD") == tip)
  }
}
