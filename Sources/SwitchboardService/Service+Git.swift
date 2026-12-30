import Foundation
import SwitchboardCore
import os

/// A git command that ran past its timeout, or that sbd did not start because an earlier one in the same repo did.
struct GitUnanswered: Error, CustomStringConvertible {
  var description: String
}

/// The repos where a git read ran past its timeout. For `retryMs`, sbd starts no git read in such a repo that has no
/// more time than the read that ran past it. A git process that waits on a slow disk can outlive SIGKILL. A new read
/// there would add another stuck process, and each poll would wait out one more timeout. A read with more time, such
/// as a removal's check after the poll's 30 s ran out, still runs.
final class GitStalls: Sendable {
  static let retryMs: Int64 = 600_000

  private struct State {
    var stalls: [SitePath: GitStall] = [:]

    /// The repo's stall if it still lasts at `now`. It drops a stall that ended.
    mutating func live(_ repo: SitePath, now: Int64) -> GitStall? {
      guard let stall = stalls[repo], now < stall.retryAt else {
        stalls[repo] = nil
        return nil
      }
      return stall
    }
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  /// The stall that keeps a read with `seconds` from running in `repo` at `now`, if any.
  func stall(_ repo: SitePath, seconds: Double, now: Int64) -> GitStall? {
    state.withLock { s in s.live(repo, now: now).flatMap { seconds <= $0.seconds ? $0 : nil } }
  }

  /// `stall(_:seconds:now:)` for the repo that holds `folder`, or for the folder itself when a timeout there left
  /// its repo unknown. It reads no file while no repo has a stall.
  func stall(of folder: String, at site: any SessionSite, seconds: Double, now: Int64) -> GitStall? {
    guard state.withLock({ !$0.stalls.isEmpty }) else { return nil }
    return stall(SitePath(folder, at: site), seconds: seconds, now: now)
      ?? stall(repo(of: folder, at: site), seconds: seconds, now: now)
  }

  /// Records that a read with `seconds` ran past them. A stall that still lasts with at least as long a limit stays
  /// as it is.
  func record(_ repo: SitePath, command: String, seconds: Double, now: Int64) {
    state.withLock { s in
      if let live = s.live(repo, now: now), live.seconds >= seconds { return }
      s.stalls[repo] = GitStall(
        repo: repo.path, host: repo.host, command: command, seconds: seconds, at: now, retryAt: now + Self.retryMs)
    }
  }

  /// The stalls that still keep git from running at `now`.
  func list(now: Int64) -> [GitStall] {
    state.withLock { s in
      s.stalls = s.stalls.filter { now < $0.value.retryAt }
      return s.stalls.values.sorted { $0.at < $1.at }
    }
  }

  /// The common git folder of the repo that holds `folder`, read from the `.git` file or folder of `folder` or of
  /// the nearest folder above it, or the nearest bare repo, without running git, because every worktree of a slow repo
  /// is slow. A folder outside a repo, or one that the site can't read, is its own key. It reads the files on each
  /// call, because a folder can hold another clone after its worktree goes.
  func repo(of folder: String, at site: any SessionSite) -> SitePath {
    let machine = site.machine
    var top = folder
    let common: String
    while true {
      if let git = Self.gitFile(in: top, on: machine) {
        common = git.common
        break
      }
      let dotGit = (top as NSString).appendingPathComponent(".git")
      if machine.isFolder(dotGit) {
        common = dotGit
        break
      }
      if machine.isFolder("\(top)/objects"), machine.isFolder("\(top)/refs"), machine.text("\(top)/HEAD") != nil {
        common = top
        break
      }
      let parent = (top as NSString).deletingLastPathComponent
      guard !parent.isEmpty, parent != top else { return SitePath(folder, at: site) }
      top = parent
    }
    return SitePath(common, at: site)
  }

  /// The git folder that the folder's `.git` file names, and the common git folder. They differ in a linked worktree
  /// and are the same in a submodule. It is nil when `.git` is not such a file.
  static func gitFile(in folder: String, on machine: any Machine) -> (folder: String, common: String)? {
    guard let text = machine.text((folder as NSString).appendingPathComponent(".git")), text.hasPrefix("gitdir: ")
    else { return nil }
    let gitDir = resolve(String(text.dropFirst("gitdir: ".count)), from: folder)
    return (gitDir, machine.text("\(gitDir)/commondir").map { resolve($0, from: gitDir) } ?? gitDir)
  }

  static func resolve(_ path: String, from folder: String) -> String {
    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
    let full = trimmed.hasPrefix("/") ? trimmed : (folder as NSString).appendingPathComponent(trimmed)
    return (full as NSString).standardizingPath
  }
}

/// How long sbd waits for a git command.
enum GitLimit {
  /// `Config.gitTimeoutSeconds`, or the site's `gitSeconds` when that is shorter, for a command that only reads.
  case read
  /// No limit and no stall, for a command that writes, because stopping it midway can leave a half-done change, and
  /// for one that waits on the network, whose wait says nothing about the local repo.
  case unlimited
  /// A limit and no stall, for a command that waits on the network and that a request waits for. A timeout returns a
  /// result with `timedOut`.
  case network(seconds: Double)
}

extension Service {
  /// Runs git in `cwd` at the site. With the `read` limit, it throws `GitUnanswered` when git runs past it, whatever
  /// git's status, because the output may be cut off. It then records a stall for the repo, and throws `GitUnanswered`
  /// without running git while that stall lasts. A command with another limit runs whatever the stalls are.
  func runGit(
    _ cwd: String, _ args: [String], at site: any SessionSite, limit: GitLimit = .read, input: Data? = nil
  ) throws -> CommandResult {
    func run(timeout: Double?) throws -> CommandResult {
      try site.machine.run(site.git(), ["-C", cwd] + args, env: nil, input: input, timeout: timeout)
    }
    switch limit {
    case .read: break
    case .unlimited: return try run(timeout: nil)
    case .network(let seconds): return try run(timeout: seconds)
    }
    let timeout = min(config.gitTimeoutSeconds, site.gitSeconds ?? .infinity)
    if let stall = gitStalls.stall(of: cwd, at: site, seconds: timeout, now: nowMs()) {
      throw GitUnanswered(description: stall.line(now: nowMs()))
    }
    let r = try run(timeout: timeout)
    guard r.timedOut else { return r }
    let command = args.joined(separator: " ")
    let repo = gitStalls.repo(of: cwd, at: site)
    gitStalls.record(repo, command: command, seconds: timeout, now: nowMs())
    let message = "git \(command) in \(cwd) didn't answer within \(Int(timeout)) s"
    logLine("\(message), so sbd runs no git in \(repo.path) for a while")
    throw GitUnanswered(description: message)
  }

  /// The full path of the git folder that every worktree of the folder's repository shares.
  func commonGitFolder(_ folder: String, at site: any SessionSite) throws -> String {
    try gitOutput(folder, ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: site)
  }

  /// The full name of the branch that the folder on this Mac has checked out. It is empty when HEAD is detached.
  func headRef(_ folder: String) throws -> String {
    let r = try runGit(folder, ["symbolic-ref", "-q", "HEAD"], at: mac)
    // git exits with status 1 and prints nothing when HEAD is detached.
    guard r.status <= 1 else { throw APIError("git can't read what \(folder) has checked out: \(r.problem)") }
    return Self.branchName(r)
  }

  /// The branch name that git printed. It can end in whitespace that is not ASCII, which `gitOutput` would trim into
  /// another branch's name.
  static func branchName(_ printed: CommandResult) -> String {
    printed.stdout.hasSuffix("\n") ? String(printed.stdout.dropLast()) : printed.stdout
  }

  /// The trimmed output of git in `cwd` at the site, or throws what git printed when it fails. `limit` is as
  /// `runGit` takes it.
  func gitOutput(
    _ cwd: String, _ args: [String], at site: any SessionSite, limit: GitLimit = .read, input: Data? = nil
  ) throws -> String {
    let r = try runGit(cwd, args, at: site, limit: limit, input: input)
    guard r.status == 0 else { throw Self.gitFailure(args, r) }
    return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func gitFailure(_ args: [String], _ r: CommandResult) -> APIError {
    APIError("git \(args.joined(separator: " ")): \(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
  }

  private static let configLockTries = 20
  private static let configLockWaitMicroseconds: UInt32 = 250_000

  /// Runs a git command that writes the repo's config, and runs `retry`, or `args` again, while another git process
  /// holds the config's lock. git itself doesn't wait for that lock. After about 5 s it returns the last result, for
  /// which `configLocked` is true. It sleeps, so it runs off the state queue.
  func writeGitConfig(
    _ repo: String, _ args: [String], retry: [String]? = nil, at site: any SessionSite
  ) throws -> CommandResult {
    var r = try runGit(repo, args, at: site, limit: .unlimited)
    for _ in 1..<Self.configLockTries where Self.configLocked(r) {
      work.sleep(microseconds: Self.configLockWaitMicroseconds)
      r = try runGit(repo, retry ?? args, at: site, limit: .unlimited)
    }
    return r
  }

  /// Whether git could not write the repo's config because of its lock. `git branch -D` then still exits 0.
  static func configLocked(_ r: CommandResult) -> Bool { r.stderr.contains("could not lock config file") }

  /// Removes the settings that a deleted branch left in the repo's config. A later branch of the same name would track
  /// the old upstream. It returns false, and logs, when some may stay.
  @discardableResult
  func removeBranchConfig(_ repo: String, _ branch: String, at site: any SessionSite) -> Bool {
    let problem: String
    do {
      let r = try writeGitConfig(repo, ["config", "--remove-section", "branch.\(branch)"], at: site)
      // git also fails when the branch has no settings.
      guard Self.configLocked(r) else { return true }
      problem = r.problem
    } catch {
      problem = "\(error)"
    }
    logLine("old settings of the branch \(branch) may stay in the git config of \(repo): \(problem)")
    return false
  }
}
