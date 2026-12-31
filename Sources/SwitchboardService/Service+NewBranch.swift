import Foundation
import SwitchboardCore

/// The branch of a new session's worktree when the repo has no local branch of that name.
extension Service {
  /// The time limits together stay under the 300 s that `sb` and the app wait for a new session.
  private static let askRemoteSeconds = 60.0
  private static let fetchBranchSeconds = 180.0

  /// The remote of `repo` that has `branch`, or nil when the repo has no remote or its remote answers that it has no
  /// such branch. It asks `origin`, else the repo's only remote, and no other. It asks the remote itself, because a
  /// remote-tracking branch can be missing or out of date. It throws when it can't tell. It runs off the state queue.
  func remoteHolding(_ branch: String, of repo: String, at site: any SessionSite) throws -> String? {
    let remotes = try gitOutput(repo, ["remote"], at: site).split(separator: "\n").map(String.init)
    guard let remote = remotes.contains("origin") ? "origin" : remotes.first else { return nil }
    guard remote == "origin" || remotes.count == 1 else {
      throw unknownStart(
        branch,
        "\(repo) has no remote named origin, and sbd can't tell which of its \(remotes.count) remotes to ask. Name one "
          + "of them origin to have sbd ask it")
    }
    let listed = try answer(
      of: try listRemoteBranch(repo, remote, branch, at: site, limit: .network(seconds: Self.askRemoteSeconds)),
      within: Self.askRemoteSeconds
    ) { unknownStart(branch, "git can't read \(remote) of \(repo): \($0)") }
    // `ls-remote` also lists a branch whose name ends in `/refs/heads/<branch>`.
    let ref = "refs/heads/\(branch)"
    let found = listed.split(separator: "\n").contains {
      $0.split(separator: "\t").last.map { $0.utf8.elementsEqual(ref.utf8) } == true
    }
    return found ? remote : nil
  }

  /// Makes the local branch at `base`. Without a base, it makes it at the remote's branch of that name with that branch
  /// as its upstream, or at HEAD when `remoteHolding` finds none. A failure leaves no local branch, except one that
  /// another process moved meanwhile. It returns the new branch's commit for `deleteNewBranch`, or nil when sbd did not
  /// have to finish the branch after git made it. It runs off the state queue. The `--` before the names keeps git from
  /// reading a branch such as `-D` as an option, which would delete the base.
  @discardableResult
  func makeBranch(_ branch: String, base: String?, in repo: String, at site: any SessionSite) throws -> String? {
    guard base == nil, let remote = try remoteHolding(branch, of: repo, at: site) else {
      return try createBranch(branch, from: base ?? "HEAD", in: repo, at: site)
    }
    let tracking = "refs/remotes/\(remote)/\(branch)"
    let fetch = ["fetch", "--no-tags", "--no-recurse-submodules", remote, "+refs/heads/\(branch):\(tracking)"]
    _ = try answer(
      of: try runGit(repo, fetch, at: site, limit: .network(seconds: Self.fetchBranchSeconds)),
      within: Self.fetchBranchSeconds
    ) { APIError("\(remote) has \(branch), but git can't fetch it into \(repo): \($0)") }
    _ = try gitOutput(repo, ["branch", "--no-track", "--", branch, tracking], at: site, limit: .unlimited)
    return try finishBranch(branch, in: repo, at: site) {
      let track = ["branch", "--set-upstream-to=\(tracking)", "--", branch]
      let tracked = try writeGitConfig(repo, track, at: site)
      guard tracked.status != 0 else { return }
      guard !Self.configLocked(tracked, repo, track) else { throw Self.gitFailure(track, tracked) }
      // git tracks only a branch that the remote's fetch refspec maps, and a single-branch clone maps only one.
      for args in [["remote", "set-branches", "--add", remote, branch], track] {
        let r = try writeGitConfig(repo, args, at: site)
        guard r.status == 0 else { throw Self.gitFailure(args, r) }
      }
    }
  }

  /// Makes the local branch at `start`. git gives it an upstream when `start` is a remote-tracking branch.
  private func createBranch(
    _ branch: String, from start: String, in repo: String, at site: any SessionSite
  ) throws -> String? {
    // `HEAD` can name another branch once git made this one, and a new branch can make the name `start` ambiguous.
    let startRef = fullRefName(start, in: repo, at: site)
    let args = ["branch", "--", branch, start]
    let made = try runGit(repo, args, at: site, limit: .unlimited)
    guard Self.configLocked(made, repo, args) else {
      guard made.status == 0 else { throw Self.gitFailure(args, made) }
      return nil
    }
    // git made the branch and then failed to write its upstream. Only the upstream is written again, because
    // `git branch --force` would move a branch that another process updated since.
    return try finishBranch(branch, in: repo, at: site) {
      let setting = try runGit(repo, ["config", "--get", "branch.autoSetupMerge"], at: site, limit: .unlimited)
      // git exits with status 1 when the setting is unset. With `inherit`, git copies the settings of `start`, which
      // `--set-upstream-to` can't repeat.
      let copies = setting.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "inherit"
      guard setting.status <= 1, !copies, let startRef else { throw Self.gitFailure(args, made) }
      let track = ["branch", "--set-upstream-to=\(startRef)", "--", branch]
      let tracked = try writeGitConfig(repo, track, at: site)
      guard tracked.status == 0 else { throw Self.gitFailure(track, tracked) }
    }
  }

  /// The full name of the ref that `start` names, or nil when it names none, as a commit id does. It doesn't use
  /// `gitOutput`, which trims a no-break space that ends a ref name.
  private func fullRefName(_ start: String, in repo: String, at site: any SessionSite) -> String? {
    let read = ["rev-parse", "--symbolic-full-name", start]
    guard let r = try? runGit(repo, read, at: site, limit: .unlimited), r.status == 0 else { return nil }
    let lines = r.stdout.split(separator: "\n")
    return lines.count == 1 && lines[0].hasPrefix("refs/") ? String(lines[0]) : nil
  }

  /// Runs `body`, which finishes a branch that git just made, and deletes the branch when that fails. It returns the
  /// commit that the branch had before `body`.
  private func finishBranch(
    _ branch: String, in repo: String, at site: any SessionSite, _ body: () throws -> Void
  ) throws -> String? {
    var tip: String?
    do {
      tip = try branchTip(branch, in: repo, at: site)
      try body()
      return tip
    } catch {
      deleteNewBranch(branch, in: repo, at: site, madeAt: tip)
      throw error
    }
  }

  private func branchTip(_ branch: String, in repo: String, at site: any SessionSite) throws -> String {
    try gitOutput(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], at: site, limit: .unlimited)
  }

  /// Deletes a branch that this start made. git refuses when a worktree has it checked out or rebases it. With `tip`,
  /// the branch also stays when it is no longer at that commit, because another process can move it while sbd waits for
  /// the config's lock.
  func deleteNewBranch(_ branch: String, in repo: String, at site: any SessionSite, madeAt tip: String? = nil) {
    if let tip, (try? branchTip(branch, in: repo, at: site)) != tip {
      logLine("sbd keeps the branch \(branch) in \(repo), because it can't tell that it is still at \(tip)")
      return
    }
    let delete = ["branch", "-D", "--", branch]
    guard let deleted = try? runGit(repo, delete, at: site, limit: .unlimited),
      deleted.status == 0, Self.configLocked(deleted, repo, delete)
    else { return }
    removeBranchConfig(repo, branch, at: site)
  }

  private func unknownStart(_ branch: String, _ reason: String) -> APIError {
    APIError(
      "can't check whether the remote has \(branch), so sbd made no branch: \(reason). To start a new "
        + "branch without asking the remote, pass --base HEAD to sb new, sb spawn, or sb followup start")
  }

  /// The output of a git command that contacted a remote. `failure` makes the error from git's message without URLs,
  /// because a URL can hold a token.
  private func answer(
    of r: CommandResult, within seconds: Double, failure: (String) -> APIError
  ) throws -> String {
    guard !r.timedOut else { throw failure("it didn't answer within \(Int(seconds)) s") }
    guard r.status == 0 else { throw failure(Self.withoutURLs(r.problem)) }
    return r.stdout
  }
}
