import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private typealias Step = (argument: String, run: () throws -> Void)

/// This Mac with another git that holds a repo's config lock. The lock goes away after `releaseAfter` git commands
/// met it, or stays when that is nil. Each step of `before` runs once, before the first command that has its argument
/// and follows the step before it. `after` runs once, after the first command that has its argument. `ran` gets the arguments of each command that ran, and whether it met the lock. A command
/// that has the argument `failing` does not run, and fails as git does on a full disk.
private final class LockedConfigMachine: WrappingMachine, @unchecked Sendable {
  let base: any Machine
  private let lockFile: String
  private let releaseAfter: Int?
  private let lock = NSLock()
  private var met = 0
  private var before: [Step]
  private var after: Step?
  private let ran: (_ args: [String], _ metLock: Bool) -> Void
  private let failing: String?

  init(
    base: any Machine, lockFile: String, releaseAfter: Int?, before: [Step], after: Step?, failing: String?,
    ran: @escaping (_ args: [String], _ metLock: Bool) -> Void
  ) {
    self.failing = failing
    self.base = base
    self.lockFile = lockFile
    self.releaseAfter = releaseAfter
    self.before = before
    self.after = after
    self.ran = ran
  }

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    try lock.withLock {
      guard let step = before.first, args.contains(step.argument) else { return }
      before.removeFirst()
      try step.run()
    }
    if let failing, args.contains(failing) {
      return CommandResult(status: 255, stdout: "", stderr: "error: could not write config file: No space left\n")
    }
    let result = try base.run(executable, args, env: env, input: input, timeout: timeout)
    // `git branch -D` meets the lock and still exits 0.
    let metLock = result.stderr.split(separator: "\n").contains { $0.hasPrefix("error: could not lock config file") }
    ran(args, metLock)
    if metLock {
      try lock.withLock {
        met += 1
        if met == releaseAfter { try FileManager.default.removeItem(atPath: lockFile) }
      }
    }
    try lock.withLock {
      guard let step = after, args.contains(step.argument) else { return }
      after = nil
      try step.run()
    }
    return result
  }
}

/// The scheduler that sbd uses, which adds up its sleeps instead of sleeping. Its uptime clock moves only by those
/// sleeps and by `pass`.
private final class SleeplessScheduler: WorkScheduler, @unchecked Sendable {
  private let base = DispatchScheduler()
  private let lock = NSLock()
  private var slept: UInt64 = 0
  private var passedMs: Int64 = 0

  var sleptMicroseconds: UInt64 { lock.withLock { slept } }

  func pass(ms: Int64) { lock.withLock { passedMs += ms } }

  func sleep(microseconds: UInt32) { lock.withLock { slept += UInt64(microseconds) } }

  func async(on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) { base.async(on: queue, work) }
  func async(on queue: DispatchQueue, after seconds: Double, _ work: @escaping @Sendable () -> Void) {
    base.async(on: queue, after: seconds, work)
  }
  func now() -> Date { base.now() }
  func uptimeMs() -> Int64 { lock.withLock { passedMs + Int64(slept / 1000) } }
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

  /// When the other git takes the lock, in a removal that Supacode does. In the last case, it also gives the branch a
  /// new upstream after the first setting that sbd restores met the lock.
  enum LockMoment: CaseIterable {
    case beforeDelete, afterDelete, beforeRestoredSetting, beforeDeleteAndBeforeRestoredSetting
    case beforeRestoredSettingWithNewUpstream
  }

  /// What another process does while sbd writes a new branch's upstream again.
  enum Meanwhile: CaseIterable {
    case nothing, movesTheBranch, switchesHead
  }

  /// Why a branch stays that sbd was to delete.
  enum Kept: CaseIterable {
    case branchRefAtAnotherCommit, newBranchAtAnotherCommit, newBranchCheckedOut, newBranchInARebase
    case newBranchCheckedOutRightBeforeTheDeletion
  }

  /// How a start fails after `makeBranch` made the branch.
  enum Failure: CaseIterable {
    case worktree, refusal
  }

  /// The repo's settings that decide a new branch's upstream, and the start of the branch.
  struct Tracking: Sendable, CustomTestStringConvertible {
    var merge: String
    var rebase = "never"
    var start: String

    var testDescription: String { "autoSetupMerge=\(merge) autoSetupRebase=\(rebase) start=\(start)" }
  }

  /// Why sbd can't tell that a branch has only the settings that it restored.
  enum Unsure: CaseIterable {
    case firstReadFails, laterReadFails, remoteChangedItsUnicodeForm
  }

  /// What `removeBranchConfig` meets.
  enum Removal: CaseIterable {
    case noSettings, onlyALongerNameHasSettings, succeeds, fails, branchExists
  }

  /// A config write that the lock stops, and that sbd runs again.
  enum Write: CaseIterable {
    case upstream, upstreamOfATrackedBase, removal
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
        home: home,
        config: offlineConfig.merging(["supacode": .string(supacode), "worktreeRoot": .string("\(home.path)/trees")]) {
          $1
        }, runtime: runtime)
      let origin = "\(home.path)/origin"
      try git(home.path, "init", "-q", "-b", "main", origin)
      try git(origin, "commit", "-q", "--allow-empty", "-m", "first")
      try git(origin, "checkout", "-q", "-b", "f")
      try git(origin, "commit", "-q", "--allow-empty", "-m", "second")
      try git(origin, "checkout", "-q", "main")
      try git(home.path, "clone", "-q", singleBranch ? "--single-branch" : "--no-single-branch", origin, repo)
      // With the value `simple` in the user's config, git gives `topic` no upstream when its base is `origin/f`.
      try git(repo, "config", "branch.autoSetupMerge", "true")
      // With the value `always` in the user's config, git also writes `rebase` for `topic`.
      try git(repo, "config", "branch.autoSetupRebase", "never")
    }

    deinit { try? FileManager.default.removeItem(atPath: home.path) }

    var isLocked: Bool { FileManager.default.fileExists(atPath: lockFile) }

    func lockConfig() throws { try Data().write(to: URL(fileURLWithPath: lockFile)) }

    /// The git commands that met the lock, and the reads of a branch's commit.
    private(set) var lockedCommands = 0
    private(set) var branchReads = 0

    /// Each command that meets the lock takes `lockedCommandMs` on the scheduler's clock, and each read of a branch's
    /// commit takes `branchReadMs`.
    func site(
      releaseAfter: Int?, before: [Step] = [], after: Step? = nil, failing: String? = nil, lockedCommandMs: Int64 = 0,
      branchReadMs: Int64 = 0
    ) -> any SessionSite {
      CheckedSite(
        service.mac,
        machine: LockedConfigMachine(
          base: service.mac.machine, lockFile: lockFile, releaseAfter: releaseAfter, before: before, after: after,
          failing: failing,
          ran: { [unowned self] args, metLock in
            if metLock {
              lockedCommands += 1
              work.pass(ms: lockedCommandMs)
            }
            if args.contains("rev-parse") {
              branchReads += 1
              work.pass(ms: branchReadMs)
            }
          }))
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
      case .newBranch: service.deleteNewBranch("topic", in: repo, at: site, madeAt: tip)
      }
    }

    static func upstream(of branch: String, at remoteBranch: String = "f") -> [String] {
      ["branch.\(branch).remote=origin", "branch.\(branch).merge=refs/heads/\(remoteBranch)"]
    }
  }

  private static let everyBranch = "remote.origin.fetch=+refs/heads/*:refs/remotes/origin/*"
  private static let lockLine = "error: could not lock config file"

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

  /// The branch gets the settings that git writes without a lock. Another process can move the branch after git made
  /// it, and the branch then stays where that process put it. It can switch the checkout to another branch, and the
  /// upstream is then still the branch that `HEAD` named at first.
  @Test(
    arguments: [
      Tracking(merge: "true", start: "origin/f"),
      Tracking(merge: "true", rebase: "always", start: "origin/f"),
      Tracking(merge: "true", start: "refs/remotes/origin/f"),
      Tracking(merge: "true", start: "origin"),
      Tracking(merge: "always", start: "main"),
      Tracking(merge: "always", start: "heads/main"),
      Tracking(merge: "always", start: "HEAD"),
    ], Meanwhile.allCases)
  func aBranchMadeUnderTheLockGetsOnlyItsUpstream(_ tracking: Tracking, _ meanwhile: Meanwhile) throws {
    let b = try Bench()
    try git(b.repo, "config", "branch.autoSetupMerge", tracking.merge)
    try git(b.repo, "config", "branch.autoSetupRebase", tracking.rebase)
    try git(b.repo, "branch", "-q", "--", "unlocked", tracking.start)
    let expected = try b.entries("branch.unlocked.").map {
      $0.replacingOccurrences(of: "branch.unlocked.", with: "branch.topic.")
    }
    try #require(!expected.isEmpty)
    let start = try #require(try b.tip(tracking.start))
    let main = try #require(try b.tip("refs/heads/main"))
    let other = try #require(try start == main ? b.tip("refs/remotes/origin/f") : main)
    try b.lockConfig()
    let step: Step? =
      switch meanwhile {
      case .nothing: nil
      case .movesTheBranch: ("topic", { try git(b.repo, "update-ref", "refs/heads/topic", other) })
      case .switchesHead: ("topic", { try git(b.repo, "checkout", "-q", "--no-track", "-b", "release", "origin/f") })
      }

    try b.service.makeBranch("topic", base: tracking.start, in: b.repo, at: b.site(releaseAfter: 2, after: step))

    #expect(!b.isLocked)
    #expect(try b.tip("refs/heads/topic") == (meanwhile == .movesTheBranch ? other : start))
    #expect(try b.entries("branch.topic.") == expected)
  }

  /// git then copies the settings of the start, which can hold several `merge` entries or name an upstream that is
  /// gone. sbd has no command that repeats the copy without moving the branch.
  @Test(arguments: ["main", "HEAD"])
  func aStartThatGitCopiesSettingsFromFailsWithoutAWait(start: String) throws {
    let b = try Bench()
    try git(b.repo, "config", "branch.autoSetupMerge", "inherit")
    try b.lockConfig()

    let error = #expect(throws: APIError.self) {
      try b.service.makeBranch("topic", base: start, in: b.repo, at: b.site(releaseAfter: 2))
    }

    #expect(error?.description.contains("could not lock config file") == true, "\(String(describing: error))")
    #expect(b.work.sleptMicroseconds == 0)
    #expect(try b.tip("refs/heads/topic") == nil)
    #expect(try b.entries("branch.topic.") == [])
  }

  /// `failing` is an argument of a git command that fails for another reason after git made the branch. A fetch moves
  /// `origin/f` right before git makes the branch.
  @Test(
    arguments: [
      ("f", nil, nil), ("f", nil, "--verify"), ("f", nil, "--set-upstream-to=refs/remotes/origin/f"),
      ("topic", "origin/f", nil), ("topic", "origin/f", "--verify"), ("topic", "origin/f", "branch.autoSetupMerge"),
      ("topic", "origin/f", "--set-upstream-to=refs/remotes/origin/f"),
    ] as [(String, String?, String?)])
  func aLockThatStaysFailsTheStartAndLeavesNoBranch(_ branch: String, _ base: String?, failing: String?) throws {
    let start = (branch: branch, base: base)
    let b = try Bench()
    let main = try #require(try b.tip("refs/heads/main"))
    try b.lockConfig()
    let site = b.site(
      releaseAfter: nil, before: [("branch", { try git(b.repo, "update-ref", "refs/remotes/origin/f", main) })],
      failing: failing)

    let error = #expect(throws: APIError.self) {
      try b.service.makeBranch(start.branch, base: start.base, in: b.repo, at: site)
    }

    if failing == nil {
      #expect(error?.description.contains("could not lock config file") == true, "\(String(describing: error))")
    }
    #expect(try b.tip("refs/heads/\(start.branch)") == nil)
    #expect(try b.entries("remote.origin.fetch") == [Self.everyBranch])
  }

  @Test(arguments: [("f", nil), ("topic", "origin/f")] as [(String, String?)])
  func aBranchThatAnotherProcessMovedDuringTheWaitOutlivesAStartThatFails(_ branch: String, _ base: String?) throws {
    let b = try Bench()
    let other = try #require(try b.tip("refs/heads/main"))
    try b.lockConfig()
    let moved: Step = (
      "--set-upstream-to=refs/remotes/origin/f", { try git(b.repo, "update-ref", "refs/heads/\(branch)", other) }
    )

    let error = #expect(throws: APIError.self) {
      try b.service.makeBranch(branch, base: base, in: b.repo, at: b.site(releaseAfter: nil, after: moved))
    }

    #expect(error?.description.contains("could not lock config file") == true, "\(String(describing: error))")
    #expect(try b.tip("refs/heads/\(branch)") == other)
  }

  /// A start can fail after `makeBranch` returned. git makes a branch at `main...origin/f` and at `:/first|second`,
  /// which name no ref. git on a Mac stores the last row's branch name in composed form. A fetch moves `origin/f` right
  /// before git makes the branch.
  @Test(
    arguments: Failure.allCases,
    [
      ("topic", "origin/f"), ("topic", "HEAD"), ("topic", "main...origin/f"), ("topic", ":/first|second"),
      ("topie\u{301}", "origin/f"),
    ])
  func aStartThatFailsLaterLeavesNoBranch(_ failure: Failure, _ start: (branch: String, base: String)) throws {
    let b = try Bench()
    if failure == .worktree { try Data().write(to: URL(fileURLWithPath: "\(b.home.path)/trees")) }
    let main = try #require(try b.tip("refs/heads/main"))
    var asked = 0
    var made = false
    let site = b.site(
      releaseAfter: nil, before: [("branch", { try git(b.repo, "update-ref", "refs/remotes/origin/f", main) })],
      after: (start.branch, { made = try b.tip("refs/heads/\(start.branch)") != nil }))

    #expect(throws: (any Error).self) {
      try b.service.prepareFolder(
        NewSession(path: b.repo, branch: start.branch, base: start.base), at: site, mustBeNew: false
      ) { _, _ in
        asked += 1
        return failure == .refusal && asked == 2 ? "no session may start here" : nil
      }
    }

    #expect(made)
    #expect(asked == (failure == .refusal ? 2 : 1))
    #expect(try b.tip("refs/heads/\(start.branch)") == nil)
    #expect(try b.entries("branch.top") == [])
    #expect(!FileManager.default.fileExists(atPath: "\(b.home.path)/trees/repo/\(start.branch)"))
  }

  @Test(arguments: Failure.allCases, [("f", nil), ("topic", "origin/f")] as [(String, String?)])
  func aBranchThatAnotherProcessMovedDuringTheWaitOutlivesALaterFailure(
    _ failure: Failure, _ start: (branch: String, base: String?)
  ) throws {
    let b = try Bench()
    if failure == .worktree { try Data().write(to: URL(fileURLWithPath: "\(b.home.path)/trees")) }
    let other = try #require(try b.tip("refs/heads/main"))
    try b.lockConfig()
    let moved: Step = (
      "--set-upstream-to=refs/remotes/origin/f",
      { try git(b.repo, "update-ref", "refs/heads/\(start.branch)", other) }
    )
    var asked = 0

    #expect(throws: (any Error).self) {
      try b.service.prepareFolder(
        NewSession(path: b.repo, branch: start.branch, base: start.base), at: b.site(releaseAfter: 1, after: moved),
        mustBeNew: false
      ) { _, _ in
        asked += 1
        return failure == .refusal && asked == 2 ? "no session may start here" : nil
      }
    }

    #expect(!b.isLocked)
    #expect(asked == (failure == .refusal ? 2 : 1))
    #expect(try b.tip("refs/heads/\(start.branch)") == other)
  }

  @Test func aRetryThatFailsForAnotherReasonLeavesNoBranch() throws {
    let b = try Bench()
    try b.lockConfig()
    let site = b.site(
      releaseAfter: 1, after: ("topic", { try git(b.repo, "update-ref", "-d", "refs/remotes/origin/f") }))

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

  /// git prints a base that it rejects, and the base can hold git's text for a locked config.
  @Test(arguments: ["could not lock config file", "x\n\(lockLine)", "\(lockLine)\nx"])
  func aBaseThatHoldsTheLockTextFailsWithoutAWait(base: String) throws {
    let b = try Bench()

    #expect(throws: APIError.self) {
      try b.service.makeBranch("topic", base: base, in: b.repo, at: b.site(releaseAfter: nil))
    }

    #expect(b.work.sleptMicroseconds == 0)
    #expect(try b.tip("refs/heads/topic") == nil)
  }

  @Test(
    arguments: [
      ("\(lockLine) .git/config: File exists\n", "/repo", ["config", "--add", "k", "v"], true),
      ("\(lockLine) .git/config\nwarning: update of config-file failed\n", "/repo", ["branch", "-D", "x"], true),
      ("warning: slow\n\(lockLine) .git/config: File exists\n", "/repo", ["branch", "--", "x", "y"], true),
      ("fatal: not a valid object name: 'could not lock config file'\n", "/repo", ["branch", "--", "x", "y"], false),
      (
        "fatal: not a valid object name: 'could not lock config file'\n", "/repo",
        ["branch", "--", "x", "could not lock config file"], false
      ),
      ("fatal: not a valid object name: 'x\n\(lockLine)'\n", "/repo", ["branch", "--", "x", "x\n\(lockLine)"], false),
      ("fatal: not a git repository: '/x\n\(lockLine)'\n", "/x\n\(lockLine)", ["branch", "--", "x", "y"], false),
      ("fatal: not a valid object name: '\(lockLine)\nx'\n", "/repo", ["branch", "--", "x", "\(lockLine)\nx"], false),
      // The path or an argument holds the text, but not after a newline, so the line is git's own.
      ("\(lockLine) /\(lockLine)/.git/config: File exists\n", "/\(lockLine)", ["branch", "--", "x", "y"], true),
      ("\(lockLine) .git/config: File exists\n", "/repo", ["config", "--add", "k", "\(lockLine)\nx"], true),
      // sbd can't tell whose line it is.
      ("\(lockLine) .git/config: File exists\n", "/repo", ["config", "--add", "k", "x\n\(lockLine)"], false),
      ("", "/repo", ["branch", "--", "x", "y"], false),
    ] as [(String, String, [String], Bool)])
  func onlyGitsOwnLineCountsAsALock(stderr: String, repo: String, args: [String], locked: Bool) {
    let result = CommandResult(status: 1, stdout: "", stderr: stderr)

    #expect(Service.configLocked(result, repo, args) == locked)
  }

  /// A lock that stays fails no deletion, and the settings then stay.
  @Test(arguments: Deletion.allCases, [1, nil] as [Int?])
  func aDeletedBranchLeavesNoSettingsOnceTheLockGoes(_ how: Deletion, releaseAfter: Int?) throws {
    let b = try Bench()
    let tip = try b.makeTopic()
    try b.lockConfig()

    try b.delete(how, tip: tip, at: b.site(releaseAfter: releaseAfter))

    #expect(b.isLocked == (releaseAfter == nil))
    #expect(try b.tip("refs/heads/topic") == nil)
    #expect(try b.entries("branch.topic.") == (releaseAfter == nil ? Bench.upstream(of: "topic") : []))
  }

  /// The clock counts the time that each git command takes and the sleeps between the commands. The upstream of a
  /// tracked base has its own 5 s, which start after the `git branch` that met the lock.
  @Test(arguments: Write.allCases, [(0, 5_000_000), (1_000, 1_000_000), (6_000, 0)] as [(Int64, UInt64)])
  func aConfigWriteStartsNoCommandFiveSecondsAfterItsFirst(_ write: Write, _ time: (ms: Int64, slept: UInt64)) throws {
    let b = try Bench()
    let tip = try b.makeTopic()
    let site = b.site(
      releaseAfter: nil, before: [("--set-upstream-to=refs/remotes/origin/f", { try b.lockConfig() })],
      lockedCommandMs: time.ms)

    switch write {
    case .upstream: #expect(throws: APIError.self) { try b.service.makeBranch("f", base: nil, in: b.repo, at: site) }
    case .upstreamOfATrackedBase:
      try b.lockConfig()
      #expect(throws: APIError.self) { try b.service.makeBranch("other", base: "origin/f", in: b.repo, at: site) }
    case .removal:
      try b.lockConfig()
      try b.delete(.branchRef, tip: tip, at: site)
    }

    #expect(b.work.sleptMicroseconds == time.slept)
  }

  /// sbd reads whether the branch exists before each removal of its settings, and a host can answer slowly. In the
  /// first row the pause after the removal ends past the 5 s, and in the second the read does.
  @Test(arguments: [(4_900, 0, 1), (0, 6_000, 2)] as [(Int64, Int64, Int)])
  func noCommandStartsAfterTheFiveSeconds(lockedCommandMs: Int64, branchReadMs: Int64, reads: Int) throws {
    let b = try Bench()
    let tip = try b.makeTopic()
    try b.lockConfig()
    let site = b.site(releaseAfter: nil, lockedCommandMs: lockedCommandMs, branchReadMs: branchReadMs)

    try b.delete(.branchRef, tip: tip, at: site)

    #expect(b.lockedCommands == 1)
    #expect(b.branchReads == reads)
  }

  /// The branch is deleted in every row but the last, and its settings are in the config where the row says so.
  @Test(arguments: Removal.allCases)
  func aRemovalTakesOnlyTheSettingsOfADeletedBranch(_ removal: Removal) throws {
    let b = try Bench()
    let name = removal == .onlyALongerNameHasSettings ? "topic.2" : "topic"
    if removal != .noSettings {
      try git(b.repo, "config", "branch.\(name).remote", "origin")
      try git(b.repo, "config", "branch.\(name).merge", "refs/heads/f")
    }
    if removal == .branchExists { try git(b.repo, "branch", "-q", "--no-track", "topic", "origin/f") }
    let before = try b.entries("branch.")
    try b.lockConfig()
    let site = b.site(releaseAfter: 1, failing: removal == .fails ? "--remove-section" : nil)

    let removed = b.service.removeBranchConfig(b.repo, "topic", at: site)

    let stay = removal != .succeeds
    #expect(removed == (removal != .fails && removal != .branchExists))
    #expect(try b.entries("branch.") == before.filter { stay || !$0.hasPrefix("branch.topic.") })
    #expect(b.isLocked == stay)
    #expect(b.work.sleptMicroseconds == (stay ? 0 : 250_000))
  }

  /// The second row of each case holds the lock.
  @Test(arguments: Kept.allCases, [false, true])
  func aBranchThatSbdDoesNotDeleteKeepsItsSettings(_ kept: Kept, locked: Bool) throws {
    let b = try Bench()
    let tip = try b.makeTopic()
    try git(b.repo, "config", "--add", "branch.topic.merge", "refs/heads/main")
    let before = try b.entries("branch.topic.")
    let tree = "\(b.home.path)/tree"
    let addTree = { _ = try git(b.repo, "worktree", "add", "-q", tree, "topic") }
    let late = kept == .newBranchCheckedOutRightBeforeTheDeletion
    let site = b.site(releaseAfter: 1, before: late ? [("-D", addTree)] : [])
    let stale = try #require(try b.tip("refs/heads/main"))
    if kept == .newBranchCheckedOut || kept == .newBranchInARebase { try addTree() }
    if kept == .newBranchInARebase {
      // The failed command pauses the rebase, and git then lists the worktree as detached.
      let rebase = ["-C", tree, "rebase", "-q", "--keep-empty", "--exec", "false", "HEAD~1"]
      try #require(try runCommand("/usr/bin/git", rebase).status != 0)
      try #require(try !git(b.repo, "worktree", "list", "--porcelain").contains("branch refs/heads/topic"))
    }
    if locked { try b.lockConfig() }

    switch kept {
    case .branchRefAtAnotherCommit: #expect(throws: APIError.self) { try b.delete(.branchRef, tip: stale, at: site) }
    case .newBranchAtAnotherCommit: try b.delete(.newBranch, tip: stale, at: site)
    case .newBranchCheckedOut, .newBranchInARebase, .newBranchCheckedOutRightBeforeTheDeletion:
      try b.delete(.newBranch, tip: tip, at: site)
    }

    #expect(try b.tip("refs/heads/topic") == tip)
    #expect(try b.entries("branch.topic.") == before)
  }

  /// Another process can replace the new branch with a symbolic ref.
  @Test func theDeletionOfASymbolicRefLeavesItsTarget() throws {
    let b = try Bench()
    let tip = try b.makeTopic()
    try git(b.repo, "branch", "-q", "--no-track", "other", tip)
    try git(b.repo, "symbolic-ref", "refs/heads/topic", "refs/heads/other")

    try b.delete(.newBranch, tip: tip, at: b.site(releaseAfter: nil))

    #expect(try b.tip("refs/heads/topic") == nil)
    #expect(try b.tip("refs/heads/other") == tip)
  }

  /// Another process makes the branch again after sbd deleted it. `after` is the command of sbd that it follows. The
  /// config is not locked when `releaseAfter` is nil.
  @Test(
    arguments: [
      (.branchRef, "update-ref", nil), (.branchRef, "--remove-section", 1), (.newBranch, "-D", nil),
      (.newBranch, "-D", 1), (.newBranch, "--remove-section", 2),
    ] as [(Deletion, String, Int?)])
  func aBranchMadeAgainAfterTheDeletionKeepsItsSettings(_ how: Deletion, after: String, releaseAfter: Int?) throws {
    let b = try Bench()
    let tip = try b.makeTopic()
    if releaseAfter != nil { try b.lockConfig() }
    let again: Step = (after, { try git(b.repo, "branch", "-q", "topic", "origin/main") })

    try b.delete(how, tip: tip, at: b.site(releaseAfter: releaseAfter, after: again))

    #expect(!b.isLocked)
    #expect(try b.tip("refs/heads/topic") == b.tip("refs/remotes/origin/main"))
    #expect(try b.entries("branch.topic.") == Bench.upstream(of: "topic", at: "main"))
  }

  /// `branch -D` leaves the settings when the lock comes before it, and removes them when the lock comes after it.
  /// sbd writes nothing when the settings stayed, so that lock stays too.
  @Test(arguments: LockMoment.allCases, [1, nil] as [Int?])
  func aBranchThatSupacodeDeletedGetsItsSettingsBackOnce(locked: LockMoment, releaseAfter: Int?) throws {
    let b = try Bench()
    let tree = "\(b.home.path)/tree"
    let tip = try b.makeTopic()
    try git(b.repo, "config", "--add", "branch.topic.merge", "refs/heads/main")
    let before = try b.entries("branch.topic.")
    // The settings of `topic.2` are not settings of `topic`.
    try git(b.repo, "branch", "-q", "topic.2", "origin/f")
    try git(b.repo, "worktree", "add", "-q", tree, "topic")
    try git(b.repo, "worktree", "lock", "--reason", #"{"owner":"supacode"}"#, tree)
    let deletion = "/usr/bin/git branch -q -D topic"
    let locking = ": > '\(b.lockFile)'"
    let settingsStayed = locked == .beforeDelete || locked == .beforeDeleteAndBeforeRestoredSetting
    let newUpstream = locked == .beforeRestoredSettingWithNewUpstream
    let steps =
      switch locked {
      case .beforeDelete, .beforeDeleteAndBeforeRestoredSetting: [locking, deletion]
      case .afterDelete: [deletion, locking]
      case .beforeRestoredSetting, .beforeRestoredSettingWithNewUpstream: [deletion]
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
    let locksAgain = locked != .beforeDelete && locked != .afterDelete
    let configure: Step = (
      "--add",
      {
        try? FileManager.default.removeItem(atPath: b.lockFile)
        try git(b.repo, "branch", "-q", "--set-upstream-to=origin/main", "topic")
        if releaseAfter == nil { try b.lockConfig() }
      }
    )

    let site = b.site(
      releaseAfter: releaseAfter, before: locksAgain ? [("--add", { try b.lockConfig() })] : [],
      after: newUpstream ? configure : nil)
    try b.service.removeWorktree(b.repo, tree, at: site)

    #expect(b.isLocked == (releaseAfter == nil || settingsStayed))
    #expect(try b.tip("refs/heads/topic") == tip)
    let after = try b.entries("branch.topic.")
    let other = Bench.upstream(of: "topic.2")
    let restored = settingsStayed || releaseAfter != nil ? before : []
    #expect(after.filter { !other.contains($0) } == (newUpstream ? Bench.upstream(of: "topic", at: "main") : restored))
    #expect(after.filter(other.contains) == other)
  }

  /// The first setting is restored in the last row, and the second one then meets the lock.
  @Test(arguments: Unsure.allCases)
  func aRestoreStopsWhenTheBranchCanHaveOtherSettings(_ unsure: Unsure) throws {
    let b = try Bench()
    let tree = "\(b.home.path)/tree"
    _ = try b.makeTopic()
    if unsure == .remoteChangedItsUnicodeForm { try git(b.repo, "config", "branch.topic.remote", "caf\u{e9}") }
    try git(b.repo, "worktree", "add", "-q", tree, "topic")
    try git(b.repo, "worktree", "lock", "--reason", #"{"owner":"supacode"}"#, tree)
    try writeStub(
      b.supacode,
      """
      set -e
      cd '\(b.repo)'
      /usr/bin/git worktree unlock '\(tree)'
      /usr/bin/git worktree remove '\(tree)'
      /usr/bin/git branch -q -D topic
      """)
    let lock: Step = ("--add", { try b.lockConfig() })
    let unlock = { try FileManager.default.removeItem(atPath: b.lockFile) }
    let steps: [Step] =
      switch unsure {
      case .firstReadFails: [("update-ref", {}), ("--list", { throw APIError("the host is gone") })]
      case .laterReadFails:
        [
          lock,
          (
            "--list",
            {
              try unlock()
              try git(b.repo, "branch", "-q", "--set-upstream-to=origin/main", "topic")
              throw APIError("the host is gone")
            }
          ),
        ]
      case .remoteChangedItsUnicodeForm:
        [
          ("--add", {}), lock,
          (
            "--list",
            {
              try unlock()
              let file = "\(b.repo)/.git/config"
              let text = try String(contentsOfFile: file, encoding: .utf8)
              try text.replacingOccurrences(of: "\u{e9}", with: "e\u{301}")
                .write(toFile: file, atomically: true, encoding: .utf8)
            }
          ),
        ]
      }

    try b.service.removeWorktree(b.repo, tree, at: b.site(releaseAfter: nil, before: steps))

    let expected =
      switch unsure {
      case .firstReadFails: [String]()
      case .laterReadFails: Bench.upstream(of: "topic", at: "main")
      case .remoteChangedItsUnicodeForm: ["branch.topic.remote=cafe\u{301}"]
      }
    #expect(try b.entries("branch.topic.") == expected)
  }
}
