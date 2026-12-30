import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// This Mac with another git that holds a repo's config lock. The lock goes away after `releaseAfter` git commands
/// met it, or stays when that is nil. `before` runs once, before the first command that has its argument.
private final class LockedConfigMachine: WrappingMachine, @unchecked Sendable {
  let base: any Machine
  private let lockFile: String
  private let releaseAfter: Int?
  private let lock = NSLock()
  private var met = 0
  private var before: (argument: String, run: () throws -> Void)?

  init(
    base: any Machine, lockFile: String, releaseAfter: Int?, before: (argument: String, run: () throws -> Void)?
  ) {
    self.base = base
    self.lockFile = lockFile
    self.releaseAfter = releaseAfter
    self.before = before
  }

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    try lock.withLock {
      guard let step = before, args.contains(step.argument) else { return }
      before = nil
      try step.run()
    }
    let result = try base.run(executable, args, env: env, input: input, timeout: timeout)
    // `git branch -D` meets the lock and still exits 0.
    guard result.stderr.contains("could not lock config file") else { return result }
    try lock.withLock {
      met += 1
      if met == releaseAfter { try FileManager.default.removeItem(atPath: lockFile) }
    }
    return result
  }
}

/// The scheduler that sbd uses, which adds up its sleeps instead of sleeping.
private final class SleeplessScheduler: WorkScheduler, @unchecked Sendable {
  private let base = DispatchScheduler()
  private let lock = NSLock()
  private var slept: UInt64 = 0

  var sleptMicroseconds: UInt64 { lock.withLock { slept } }

  func sleep(microseconds: UInt32) { lock.withLock { slept += UInt64(microseconds) } }

  func async(on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) { base.async(on: queue, work) }
  func async(on queue: DispatchQueue, after seconds: Double, _ work: @escaping @Sendable () -> Void) {
    base.async(on: queue, after: seconds, work)
  }
  func now() -> Date { base.now() }
  func uptimeMs() -> Int64 { base.uptimeMs() }
  func uptime() -> DispatchTime { base.uptime() }
  func run<T: Sendable>(until deadline: DispatchTime, _ body: @escaping @Sendable () -> T) -> T? {
    base.run(until: deadline, body)
  }
  func mapAtOnce<T, U>(_ items: [T], _ transform: (T) -> U) -> [U] { base.mapAtOnce(items, transform) }
}

@Suite(.timeLimit(.minutes(1))) struct ConfigLockTests {
  /// How sbd deletes a branch.
  enum Deletion: CaseIterable {
    case branchRef, newBranch
  }

  /// When the other git takes the lock, in a removal that Supacode does.
  enum LockMoment: CaseIterable {
    case beforeDelete, afterDelete, beforeRestoredSetting
  }

  /// A clone of a repo whose branches `main` and `f` are at different commits.
  private final class Bench {
    let home: Home
    let work = SleeplessScheduler()
    let service: Service
    let repo: String
    let lockFile: String
    let supacode: String

    init(singleBranch: Bool = false) throws {
      home = Home(path: try makeShortTempFolder())
      repo = "\(home.path)/repo"
      lockFile = "\(repo)/.git/config.lock"
      supacode = "\(home.path)/supacode"
      var runtime = ServiceRuntime()
      runtime.work = work
      service = try makeService(
        home: home, config: offlineConfig.merging(["supacode": .string(supacode)]) { $1 }, runtime: runtime)
      let origin = "\(home.path)/origin"
      try git(home.path, "init", "-q", "-b", "main", origin)
      try git(origin, "commit", "-q", "--allow-empty", "-m", "first")
      try git(origin, "checkout", "-q", "-b", "f")
      try git(origin, "commit", "-q", "--allow-empty", "-m", "second")
      try git(origin, "checkout", "-q", "main")
      try git(home.path, "clone", "-q", singleBranch ? "--single-branch" : "--no-single-branch", origin, repo)
      // With the value `simple` in the user's config, git gives `topic` no upstream when its base is `origin/f`.
      try git(repo, "config", "branch.autoSetupMerge", "true")
    }

    deinit { try? FileManager.default.removeItem(atPath: home.path) }

    var isLocked: Bool { FileManager.default.fileExists(atPath: lockFile) }

    func lockConfig() throws { try Data().write(to: URL(fileURLWithPath: lockFile)) }

    func site(
      releaseAfter: Int?, before: (argument: String, run: () throws -> Void)? = nil
    ) -> any SessionSite {
      CheckedSite(
        service.mac,
        machine: LockedConfigMachine(
          base: service.mac.machine, lockFile: lockFile, releaseAfter: releaseAfter, before: before))
    }

    /// The commit of the ref, or nil when the repo has no such ref.
    func tip(_ ref: String) throws -> String? {
      let r = try runCommand("/usr/bin/git", ["-C", repo, "rev-parse", "--verify", "--quiet", ref])
      return r.status == 0 ? r.stdout.trimmingCharacters(in: .newlines) : nil
    }

    /// The `key=value` entries of the repo's own config whose key starts with `prefix`, in git's order.
    func entries(_ prefix: String) throws -> [String] {
      try git(repo, "config", "--local", "--list").split(separator: "\n").map(String.init)
        .filter { $0.hasPrefix(prefix) }
    }

    func makeTopic() throws -> String {
      try git(repo, "branch", "-q", "topic", "origin/f")
      try #require(try entries("branch.topic.") == Self.upstream(of: "topic"))
      return try #require(try tip("refs/heads/topic"))
    }

    func delete(_ how: Deletion, tip: String, at site: any SessionSite) throws {
      switch how {
      case .branchRef: try service.deleteBranchRef(repo, (name: "topic", tip: tip), at: site)
      case .newBranch: service.deleteNewBranch("topic", in: repo, at: site)
      }
    }

    static func upstream(of branch: String) -> [String] {
      ["branch.\(branch).remote=origin", "branch.\(branch).merge=refs/heads/f"]
    }
  }

  private static let everyBranch = "remote.origin.fetch=+refs/heads/*:refs/remotes/origin/*"

  @Test(arguments: [1, 3])
  func aBranchOfTheRemoteGetsItsUpstreamAndNoRefspecOnceTheLockGoes(releaseAfter: Int) throws {
    let b = try Bench()
    try b.lockConfig()

    try b.service.makeBranch("f", base: nil, in: b.repo, at: b.site(releaseAfter: releaseAfter))

    #expect(!b.isLocked)
    #expect(try b.tip("refs/heads/f") == b.tip("refs/remotes/origin/f"))
    #expect(try b.entries("branch.f.") == Bench.upstream(of: "f"))
    #expect(try b.entries("remote.origin.fetch") == [Self.everyBranch])
  }

  @Test func aSingleBranchCloneGetsTheRefspecOnceTheLockGoes() throws {
    let b = try Bench(singleBranch: true)
    try b.lockConfig()

    try b.service.makeBranch("f", base: nil, in: b.repo, at: b.site(releaseAfter: 1))

    #expect(!b.isLocked)
    #expect(try b.entries("branch.f.") == Bench.upstream(of: "f"))
    #expect(
      try b.entries("remote.origin.fetch")
        == ["main", "f"].map { "remote.origin.fetch=+refs/heads/\($0):refs/remotes/origin/\($0)" })
  }

  @Test(arguments: [1, 3])
  func aBranchAtATrackedBaseGetsItsUpstreamOnceTheLockGoes(releaseAfter: Int) throws {
    let b = try Bench()
    try b.lockConfig()

    try b.service.makeBranch("topic", base: "origin/f", in: b.repo, at: b.site(releaseAfter: releaseAfter))

    #expect(!b.isLocked)
    #expect(try b.tip("refs/heads/topic") == b.tip("refs/remotes/origin/f"))
    #expect(try b.entries("branch.topic.") == Bench.upstream(of: "topic"))
  }

  @Test(arguments: [("f", nil), ("topic", "origin/f")] as [(String, String?)])
  func aLockThatStaysFailsTheStartAndLeavesNoBranch(_ branch: String, _ base: String?) throws {
    let b = try Bench()
    try b.lockConfig()

    let error = #expect(throws: APIError.self) {
      try b.service.makeBranch(branch, base: base, in: b.repo, at: b.site(releaseAfter: nil))
    }

    #expect(error?.description.contains("could not lock config file") == true, "\(String(describing: error))")
    #expect(try b.tip("refs/heads/\(branch)") == nil)
    #expect(try b.entries("remote.origin.fetch") == [Self.everyBranch])
  }

  @Test func aRetryThatFailsForAnotherReasonLeavesNoBranch() throws {
    let b = try Bench()
    try b.lockConfig()
    let site = b.site(
      releaseAfter: 1,
      before: ("--force", { try git(b.repo, "update-ref", "-d", "refs/remotes/origin/f") }))

    let error = #expect(throws: APIError.self) {
      try b.service.makeBranch("topic", base: "origin/f", in: b.repo, at: site)
    }

    #expect(error?.description.contains("could not lock config file") == false, "\(String(describing: error))")
    #expect(!b.isLocked)
    #expect(try b.tip("refs/heads/topic") == nil)
  }

  @Test func aBranchThatExistedBeforeTheStartStaysAtItsCommit() throws {
    let b = try Bench()
    try git(b.repo, "branch", "-q", "--no-track", "topic", "main")
    let before = try #require(try b.tip("refs/heads/topic"))
    try b.lockConfig()

    #expect(throws: APIError.self) {
      try b.service.makeBranch("topic", base: "origin/f", in: b.repo, at: b.site(releaseAfter: nil))
    }

    #expect(try b.tip("refs/heads/topic") == before)
  }

  @Test(arguments: Deletion.allCases)
  func aDeletedBranchLeavesNoSettingsOnceTheLockGoes(_ how: Deletion) throws {
    let b = try Bench()
    let tip = try b.makeTopic()
    try b.lockConfig()

    try b.delete(how, tip: tip, at: b.site(releaseAfter: 1))

    #expect(!b.isLocked)
    #expect(try b.tip("refs/heads/topic") == nil)
    #expect(try b.entries("branch.topic.") == [])
  }

  @Test(arguments: Deletion.allCases)
  func aLockThatStaysFailsNoDeletion(_ how: Deletion) throws {
    let b = try Bench()
    let tip = try b.makeTopic()
    try b.lockConfig()

    try b.delete(how, tip: tip, at: b.site(releaseAfter: nil))

    #expect(try b.tip("refs/heads/topic") == nil)
    #expect(b.work.sleptMicroseconds == 4_750_000)
  }

  /// No lock is held here, because a lock would also stop a wrong removal of the settings.
  @Test func aBranchThatGitRefusesToDeleteKeepsItsSettings() throws {
    let b = try Bench()
    let tip = try b.makeTopic()
    try git(b.repo, "worktree", "add", "-q", "\(b.home.path)/tree", "topic")

    try b.delete(.newBranch, tip: tip, at: b.service.mac)

    #expect(try b.tip("refs/heads/topic") == tip)
    #expect(try b.entries("branch.topic.") == Bench.upstream(of: "topic"))
  }

  /// `branch -D` leaves the settings when the lock comes before it, and removes them when the lock comes after it.
  @Test(arguments: LockMoment.allCases, [1, nil] as [Int?])
  func aBranchThatSupacodeDeletedGetsItsSettingsBackOnce(locked: LockMoment, releaseAfter: Int?) throws {
    let b = try Bench()
    let tree = "\(b.home.path)/tree"
    let tip = try b.makeTopic()
    try git(b.repo, "config", "--add", "branch.topic.merge", "refs/heads/main")
    let before = try b.entries("branch.topic.")
    try git(b.repo, "worktree", "add", "-q", tree, "topic")
    try git(b.repo, "worktree", "lock", "--reason", #"{"owner":"supacode"}"#, tree)
    let deletion = "/usr/bin/git branch -q -D topic"
    let locking = ": > '\(b.lockFile)'"
    let steps =
      switch locked {
      case .beforeDelete: [locking, deletion]
      case .afterDelete: [deletion, locking]
      case .beforeRestoredSetting: [deletion]
      }
    try writeStub(
      b.supacode,
      """
      set -e
      cd '\(b.repo)'
      /usr/bin/git worktree unlock '\(tree)'
      /usr/bin/git worktree remove '\(tree)'
      \(steps.joined(separator: "\n"))
      """)

    let site = b.site(
      releaseAfter: releaseAfter, before: locked == .beforeRestoredSetting ? ("--add", { try b.lockConfig() }) : nil)
    try b.service.removeWorktree(b.repo, tree, at: site)

    #expect(b.isLocked == (releaseAfter == nil))
    #expect(try b.tip("refs/heads/topic") == tip)
    #expect(try b.entries("branch.topic.") == (locked == .beforeDelete || releaseAfter != nil ? before : []))
  }
}
