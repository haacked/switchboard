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
  /// as its upstream, or at HEAD when `remoteHolding` finds none. A failure leaves no local branch. It runs off the
  /// state queue. The `--` before the names keeps git from reading a branch such as `-D` as an option, which would
  /// delete the base.
  func makeBranch(_ branch: String, base: String?, in repo: String, at site: any SessionSite) throws {
    guard base == nil, let remote = try remoteHolding(branch, of: repo, at: site) else {
      _ = try gitOutput(repo, ["branch", "--", branch, base ?? "HEAD"], at: site, limit: .unlimited)
      return
    }
    let tracking = "refs/remotes/\(remote)/\(branch)"
    let fetch = ["fetch", "--no-tags", "--no-recurse-submodules", remote, "+refs/heads/\(branch):\(tracking)"]
    _ = try answer(
      of: try runGit(repo, fetch, at: site, limit: .network(seconds: Self.fetchBranchSeconds)),
      within: Self.fetchBranchSeconds
    ) { APIError("\(remote) has \(branch), but git can't fetch it into \(repo): \($0)") }
    _ = try gitOutput(repo, ["branch", "--no-track", "--", branch, tracking], at: site, limit: .unlimited)
    do {
      let track = ["branch", "--set-upstream-to=\(tracking)", "--", branch]
      guard try runGit(repo, track, at: site, limit: .unlimited).status != 0 else { return }
      // git tracks only a branch that the remote's fetch refspec maps, and a single-branch clone maps only one.
      _ = try gitOutput(repo, ["remote", "set-branches", "--add", remote, branch], at: site, limit: .unlimited)
      _ = try gitOutput(repo, track, at: site, limit: .unlimited)
    } catch {
      deleteNewBranch(branch, in: repo, at: site)
      throw error
    }
  }

  /// Deletes a branch that this start made. git refuses when a worktree has it checked out.
  func deleteNewBranch(_ branch: String, in repo: String, at site: any SessionSite) {
    _ = try? gitOutput(repo, ["branch", "-D", "--", branch], at: site, limit: .unlimited)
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
