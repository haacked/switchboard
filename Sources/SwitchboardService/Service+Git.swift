import Foundation
import SwitchboardCore
import os

/// A git read that ran past its timeout or got no answer from its host, or that sbd did not start because of an earlier
/// such read in the same repo.
struct GitUnanswered: Error, CustomStringConvertible {
  var description: String
}

/// The repos where a git read ran past its timeout, or got no answer from its host. For `retryMs`, sbd starts no git read
/// in such a repo that asks for no more time than that read and would get no more. A git process that waits on a slow
/// disk can outlive SIGKILL. A new read there would add another stuck process, and on a host the ssh session that the
/// process can keep. Each poll would also wait out one more timeout. A read with more time, such as a removal's check
/// after the poll's 30 s ran out, still runs.
final class GitStalls: Sendable {
  static let retryMs: Int64 = 600_000

  private struct Entry {
    /// Its `seconds` are the time that the read got. A request's limit can make that less than `asked`.
    var stall: GitStall
    var asked: Double
  }

  private struct State {
    var stalls: [SitePath: Entry] = [:]

    /// The repo's stall if it still lasts at `now`. It drops a stall that ended.
    mutating func live(_ repo: SitePath, now: Int64) -> Entry? {
      guard let entry = stalls[repo], now < entry.stall.retryAt else {
        stalls[repo] = nil
        return nil
      }
      return entry
    }
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  /// The stall that keeps a read that would get `seconds` from running in `repo` at `now`, if any. `asked` is the
  /// read's own timeout when that is more than `seconds`.
  func stall(_ repo: SitePath, asked: Double? = nil, seconds: Double, now: Int64) -> GitStall? {
    state.withLock { s in
      guard let live = s.live(repo, now: now), (asked ?? seconds) <= live.asked, seconds <= live.stall.seconds else {
        return nil
      }
      return live.stall
    }
  }

  /// `stall(_:asked:seconds:now:)` for the repo that holds `folder`, or for the folder itself when a timeout there left
  /// its repo unknown. It reads no file while no repo has a stall.
  func stall(
    of folder: String, at site: any SessionSite, asked: Double? = nil, seconds: Double, now: Int64
  ) -> GitStall? {
    guard state.withLock({ !$0.stalls.isEmpty }) else { return nil }
    return stall(SitePath(folder, at: site), asked: asked, seconds: seconds, now: now)
      ?? stall(repo(of: folder, at: site), asked: asked, seconds: seconds, now: now)
  }

  /// Records that a read that got `seconds` ran past them. `asked` is as `stall` takes it. A stall that still lasts
  /// with at least as many seconds keeps its command and its end, and takes the larger `asked`.
  func record(_ repo: SitePath, command: String, asked: Double? = nil, seconds: Double, now: Int64) {
    state.withLock { s in
      let live = s.live(repo, now: now)
      let asked = max(asked ?? seconds, live?.asked ?? 0)
      if let live, live.stall.seconds >= seconds {
        s.stalls[repo] = Entry(stall: live.stall, asked: asked)
        return
      }
      let stall = GitStall(
        repo: repo.path, host: repo.host, command: command, seconds: seconds, at: now, retryAt: now + Self.retryMs)
      s.stalls[repo] = Entry(stall: stall, asked: asked)
    }
  }

  /// The stalls that still keep git from running at `now`.
  func list(now: Int64) -> [GitStall] {
    state.withLock { s in
      s.stalls = s.stalls.filter { now < $0.value.stall.retryAt }
      return s.stalls.values.map(\.stall).sorted { $0.at < $1.at }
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
  /// git's status, because the output may be cut off. It also throws that when a host gives a sent command no answer in
  /// time. In both cases it records a stall for the repo, and throws `GitUnanswered` without running git while that
  /// stall lasts. A command with another limit runs whatever the stalls are.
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
    /// A host gives the command only the time that the request has left.
    func secondsNow() -> Double {
      guard site.hostName != nil, let limit = HostReadLimit.request else { return timeout }
      return SSHMachine.bounded(timeout, by: limit).timeout
    }
    if let stall = gitStalls.stall(of: cwd, at: site, asked: timeout, seconds: secondsNow(), now: nowMs()) {
      throw GitUnanswered(description: stall.line(now: nowMs()))
    }
    let seconds = secondsNow()
    do {
      let r = try run(timeout: seconds)
      if !r.timedOut { return r }
    } catch let unanswered as HostCommandUnanswered {
      logLine("host \(site.hostName ?? "this Mac"): \(unanswered)")
    }
    let command = args.joined(separator: " ")
    let repo = gitStalls.repo(of: cwd, at: site)
    gitStalls.record(repo, command: command, asked: timeout, seconds: seconds, now: nowMs())
    let message = "git \(command) in \(cwd) didn't answer within \(Int(seconds)) s"
    logLine("\(message), so sbd runs no git in \(repo.path) for a while")
    throw GitUnanswered(description: message)
  }

  /// The full path of the git folder that every worktree of the folder's repository shares.
  func commonGitFolder(_ folder: String, at site: any SessionSite) throws -> String {
    try gitOutput(folder, ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: site)
  }

  /// The top folder of the checkout that holds `path`. Its name can end in whitespace, which `gitOutput` would trim
  /// into the name of a folder next to it.
  func topFolder(of path: String, at site: any SessionSite) throws -> String {
    let args = ["rev-parse", "--show-toplevel"]
    let r = try runGit(path, args, at: site)
    guard r.status == 0 else { throw Self.gitFailure(args, r) }
    return Self.withoutNewline(r)
  }

  /// Refuses a name that git takes for no branch, such as `-x` or one with a space. It asks the git of this Mac.
  func requireBranchName(_ branch: String) throws {
    let format = try mac.machine.run(mac.git(), ["check-ref-format", "--branch", branch])
    guard format.status == 0 else { throw APIError("\(branch) is not a name that git takes for a branch") }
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
  static func branchName(_ printed: CommandResult) -> String { withoutNewline(printed) }

  /// Swift takes a carriage return and a line feed for one character, so this compares and drops a scalar.
  private static func withoutNewline(_ printed: CommandResult) -> String {
    let scalars = printed.stdout.unicodeScalars
    return scalars.last == "\n" ? String(Substring(scalars.dropLast())) : printed.stdout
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

  private static let configLockWaitMs: Int64 = 5_000
  private static let configLockPauseMicroseconds: UInt32 = 250_000
  private static let configLockLine = "error: could not lock config file"

  /// Runs a git command that writes the repo's config, and runs it again while another git process holds the config's
  /// lock and `again` returns true. git itself doesn't wait for that lock. About 5 s after the first write started, it
  /// starts no further write and no further call of `again`, and returns the last result, for which `configLocked` is
  /// true. It sleeps, so it runs off the state queue.
  func writeGitConfig(
    _ repo: String, _ args: [String], at site: any SessionSite, again: () throws -> Bool = { true }
  ) throws -> CommandResult {
    let end = work.uptimeMs() + Self.configLockWaitMs
    var r = try runGit(repo, args, at: site, limit: .unlimited)
    while Self.configLocked(r, repo, args), work.uptimeMs() < end {
      work.sleep(microseconds: Self.configLockPauseMicroseconds)
      guard work.uptimeMs() < end, try again(), work.uptimeMs() < end else { break }
      r = try runGit(repo, args, at: site, limit: .unlimited)
    }
    return r
  }

  /// Whether git could not write the repo's config because of its lock. git also prints a path or a name that it
  /// rejects, which can hold a newline before the same text, so no line counts when the repo's path or an argument
  /// holds that.
  static func configLocked(_ r: CommandResult, _ repo: String, _ args: [String]) -> Bool {
    !([repo] + args).contains { $0.contains("\n" + configLockLine) }
      && r.stderr.split(separator: "\n").contains { $0.hasPrefix(configLockLine) }
  }

  /// The repo's own config entries for the branch, in the order git lists them. `limit` is as `runGit` takes it.
  func branchConfig(
    _ repo: String, _ branch: String, at site: any SessionSite, limit: GitLimit = .read
  ) throws -> [(String, String)] {
    let prefix = "branch.\(branch)."
    return try gitOutput(repo, ["config", "--local", "-z", "--list"], at: site, limit: limit).split(separator: "\0")
      .compactMap { entry in
        let parts = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        // A branch name can hold a dot, and the name of a setting can't. `branch.v1.2.remote` belongs to `v1.2`.
        // git on a Mac stores a name in composed form, so `hasPrefix`, which also matches the decomposed form, is right.
        guard let key = parts.first, key.hasPrefix(prefix), !key.dropFirst(prefix.count).contains(".") else {
          return nil
        }
        return (String(key), parts.count > 1 ? String(parts[1]) : "")
      }
  }

  /// Removes the settings that a deleted branch left in the repo's config. A later branch of the same name would track
  /// the old upstream. It returns false, and logs, when some may stay. It leaves the settings when the branch exists,
  /// because another process then made it again and the settings can be the new branch's.
  @discardableResult
  func removeBranchConfig(_ repo: String, _ branch: String, at site: any SessionSite) -> Bool {
    let problem: String
    do {
      let deleted = { try !self.branchExists(repo, branch, at: site, limit: .unlimited) }
      guard try !branchConfig(repo, branch, at: site, limit: .unlimited).isEmpty else { return true }
      if try deleted() {
        let r = try writeGitConfig(repo, ["config", "--remove-section", "branch.\(branch)"], at: site, again: deleted)
        guard r.status != 0 else { return true }
        problem = r.problem
      } else {
        problem = "a branch of this name exists again"
      }
    } catch {
      problem = "\(error)"
    }
    logLine("old settings of the branch \(branch) may stay in the git config of \(repo): \(problem)")
    return false
  }
}
