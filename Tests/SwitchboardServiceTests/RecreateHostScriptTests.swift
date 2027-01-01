import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// The two scripts that a resume runs on a host for a session whose worktree folder is gone, and the names of the
// staged folders that they work on. `Service.publishScript` moves the staged worktree `$1` to the session's path `$2`
// in the repository whose common folder is `$3`. `Service.removeStagedScript` deletes the staged folder `$1`, which
// it first renames to `$1` + `$2`.
//
// These tests assume that each script runs as `python3 -I -S -c <script> <arguments>`, and that `publishScript` exits
// 4 when it refuses.

private let python = findExecutable("python3") ?? "/usr/bin/python3"

private func gitIn(_ dir: String, _ args: String...) throws -> String {
  let env = [
    "PATH": "/usr/bin:/bin", "HOME": dir, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null",
    "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t",
  ]
  let r = try runCommand("/usr/bin/git", ["-C", dir] + args, env: env, timeout: 30)
  guard r.status == 0 else { throw APIError("git \(args.joined(separator: " ")): \(r.stderr)") }
  return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// A repository with the branch `topic`, git's record of a worktree at `cwd` whose folder is deleted, and a staged
/// worktree on `topic` beside `cwd`, as a resume leaves it before the publish. Every path is resolved.
private struct Bench {
  let base: String
  let repo: String
  let cwd: String
  let staged: String

  var common: String { "\(repo)/.git" }
  var oldRecord: String { "\(common)/worktrees/feat" }
  var stagedRecord: String { "\(common)/worktrees/\((staged as NSString).lastPathComponent)" }

  init(oldRecord: Bool = true) throws {
    base = try #require(SwitchboardCore.realPath(try makeShortTempFolder()))
    repo = "\(base)/repo"
    cwd = "\(base)/w/feat"
    staged = "\(cwd).sb-s1-1700000000000"
    let fm = FileManager.default
    try fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
    _ = try gitIn(repo, "init", "-q", "-b", "main")
    try Data("a".utf8).write(to: URL(fileURLWithPath: "\(repo)/a.txt"))
    _ = try gitIn(repo, "add", "a.txt")
    _ = try gitIn(repo, "commit", "-q", "-m", "a")
    _ = try gitIn(repo, "branch", "topic")
    if oldRecord {
      _ = try gitIn(repo, "worktree", "add", "-q", cwd, "topic")
      try fm.removeItem(atPath: cwd)
    }
    _ = try gitIn(repo, "worktree", "add", "-q", "--detach", staged, "topic")
    _ = try gitIn(staged, "symbolic-ref", "HEAD", "refs/heads/topic")
  }

  func remove() { try? FileManager.default.removeItem(atPath: base) }

  func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

  /// The folders that git lists as worktrees of the repository.
  func listed() throws -> [String] {
    try gitIn(repo, "worktree", "list", "--porcelain").split(separator: "\n").filter { $0.hasPrefix("worktree ") }
      .map { String($0.dropFirst("worktree ".count)) }
  }

  /// What git keeps about every worktree: the text of each record's `gitdir` and whether it is locked.
  func records() throws -> [String] {
    let folder = "\(common)/worktrees"
    return try FileManager.default.contentsOfDirectory(atPath: folder).sorted().map { name in
      let gitdir = (try? String(contentsOfFile: "\(folder)/\(name)/gitdir", encoding: .utf8)) ?? "none"
      return "\(name) \(gitdir.trimmingCharacters(in: .newlines)) \(exists("\(folder)/\(name)/locked"))"
    }
  }
}

/// What happens on the host while the publish script runs. Each is tied to what the script has done, not to a line
/// of it, so the same rows run against any script that keeps the arguments.
enum PublishEvent: String, CaseIterable, Sendable {
  case nothing
  /// Something else makes an empty folder at the session's path after the script's last look at that path.
  case folderAppears
  /// A removal takes the staged folder away just before the script would rename it.
  case stagedTaken
  /// The script's process ends as soon as a folder is at the session's path.
  case endsOncePublished
  /// The script's process ends as soon as git's record names the session's path.
  case endsOnceRecorded
  /// The script's process ends as soon as the first file of the old record of the session's path is gone.
  case endsWhileOldRecordGoes

  /// Python that runs before the script and acts on each line of it. `$SB_GITDIR` is the `gitdir` file of the staged
  /// worktree's record. The script has had its last look at the session's path once it writes beside that file.
  var prelude: String {
    let act: String
    switch self {
    case .nothing: return ""
    case .folderAppears: act = "if about and not fired: fired.append(1); os.mkdir(sys.argv[2])"
    case .stagedTaken: act = "if about and not fired: fired.append(1); os.rename(sys.argv[1], sys.argv[1] + '.rm')"
    case .endsOncePublished: act = "if os.path.lexists(sys.argv[2]): os._exit(9)"
    case .endsOnceRecorded: act = "if changed and not os.path.lexists(sys.argv[2]): os._exit(9)"
    case .endsWhileOldRecordGoes: act = "if not os.path.lexists(os.environ['SB_OLD'] + '/HEAD'): os._exit(9)"
    }
    return """
      import os, sys
      fired = []
      first = open(os.environ["SB_GITDIR"], "rb").read()
      def sb_trace(frame, event, arg):
          try:
              changed = open(os.environ["SB_GITDIR"], "rb").read() != first
          except OSError:
              changed = False
          about = changed or os.path.lexists(os.environ["SB_GITDIR"] + ".sb")
          \(act)
          return sb_trace
      sys.settrace(sb_trace)
      sys._getframe().f_trace = sb_trace

      """
  }
}

private func publish(_ b: Bench, during event: PublishEvent = .nothing) throws -> CommandResult {
  let script = event.prelude + Service.publishScript
  return try runCommand(
    python, ["-I", "-S", "-c", script, b.staged, b.cwd, b.common],
    env: ["PATH": "/usr/bin:/bin", "SB_GITDIR": "\(b.stagedRecord)/gitdir", "SB_OLD": b.oldRecord], timeout: 60)
}

private func withBench(oldRecord: Bool = true, _ body: (Bench) throws -> Void) throws {
  let b = try Bench(oldRecord: oldRecord)
  defer { b.remove() }
  try body(b)
}

@Suite struct RecreateHostPublishScriptTests {
  /// Checks that the worktree is at the session's path, that git lists that path once and the staged folder not at
  /// all, and that git still reads the worktree after a prune.
  private func expectPublished(_ b: Bench, sourceLocation: SourceLocation = #_sourceLocation) throws {
    #expect(b.exists("\(b.cwd)/a.txt"), sourceLocation: sourceLocation)
    #expect(!b.exists(b.staged), sourceLocation: sourceLocation)
    #expect(try b.listed() == [b.repo, b.cwd], sourceLocation: sourceLocation)
    _ = try gitIn(b.repo, "worktree", "prune")
    #expect(try gitIn(b.cwd, "symbolic-ref", "--short", "HEAD") == "topic", sourceLocation: sourceLocation)
    #expect(try gitIn(b.cwd, "status", "--porcelain") == "", sourceLocation: sourceLocation)
  }

  /// Checks that git has one record of the session's path, with the branch, and none of the staged folder.
  private func expectOneRecordOfThePath(_ b: Bench, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let list = try gitIn(b.repo, "worktree", "list", "--porcelain")
    #expect(try b.listed() == [b.repo, b.cwd], sourceLocation: sourceLocation)
    #expect(list.contains("worktree \(b.cwd)\nHEAD ") && list.contains("branch refs/heads/topic"), "\(list)")
  }

  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func theStagedWorktreeMovesToTheSessionsPathAndTheOldRecordGoes(oldRecord: Bool) throws {
    try withBench(oldRecord: oldRecord) { b in
      let r = try publish(b)

      #expect(r.status == 0, "\(r.stderr)")
      try expectPublished(b)
    }
  }

  /// What the repository or the host holds that the script must refuse.
  enum Refused: String, CaseIterable, Sendable {
    case oldRecordLocked, oldRecordHoldsSubmodules, stagedRecordHoldsSubmodules, emptyFolderAtPath, fileAtPath,
      folderWithFilesAtPath, linkAtPath

    var text: String {
      switch self {
      case .oldRecordLocked: "locked"
      case .oldRecordHoldsSubmodules, .stagedRecordHoldsSubmodules: "submodules"
      case .emptyFolderAtPath, .fileAtPath, .folderWithFilesAtPath, .linkAtPath: "exists now"
      }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Refused.allCases)
  func aRefusalChangesNothing(_ what: Refused) throws {
    try withBench { b in
      let fm = FileManager.default
      switch what {
      case .oldRecordLocked: fm.createFile(atPath: "\(b.oldRecord)/locked", contents: nil)
      case .oldRecordHoldsSubmodules:
        try fm.createDirectory(atPath: "\(b.oldRecord)/modules/sub", withIntermediateDirectories: true)
      case .stagedRecordHoldsSubmodules:
        try fm.createDirectory(atPath: "\(b.stagedRecord)/modules/sub", withIntermediateDirectories: true)
      case .emptyFolderAtPath: try fm.createDirectory(atPath: b.cwd, withIntermediateDirectories: false)
      case .fileAtPath: fm.createFile(atPath: b.cwd, contents: nil)
      case .folderWithFilesAtPath:
        try fm.createDirectory(atPath: b.cwd, withIntermediateDirectories: false)
        fm.createFile(atPath: "\(b.cwd)/mine.txt", contents: nil)
      case .linkAtPath: try fm.createSymbolicLink(atPath: b.cwd, withDestinationPath: "\(b.base)/nowhere")
      }
      let before = try b.records()
      let atPath = try? fm.attributesOfItem(atPath: b.cwd)[.type] as? FileAttributeType

      let r = try publish(b)

      #expect(r.status == 4 && r.stderr.contains(what.text), "\(r.status): \(r.stderr)")
      #expect(try b.records() == before)
      #expect(b.exists("\(b.staged)/a.txt"))
      #expect((try? fm.attributesOfItem(atPath: b.cwd)[.type] as? FileAttributeType) == atPath)
      #expect(!b.exists("\(b.cwd)/a.txt"))
      #expect(b.exists("\(b.oldRecord)/modules") == (what == .oldRecordHoldsSubmodules))
    }
  }

  /// `rename` replaces an empty folder, so a look at the path before the rename does not keep that folder.
  @Test(.timeLimit(.minutes(1)))
  func aFolderThatAppearsAfterTheLastLookAtThePathStays() throws {
    try withBench { b in
      let r = try publish(b, during: .folderAppears)

      #expect(r.status == 4 && r.stderr.contains("exists now"), "\(r.status): \(r.stderr)")
      #expect(try FileManager.default.contentsOfDirectory(atPath: b.cwd) == [])
      #expect(b.exists("\(b.staged)/a.txt"))
      try expectOneRecordOfThePath(b)
    }
  }

  /// A removal that took the staged folder wins, and git still has one record of the session's path with the branch.
  @Test(.timeLimit(.minutes(1)))
  func aStagedFolderThatARemovalTookIsNotPublished() throws {
    try withBench { b in
      let r = try publish(b, during: .stagedTaken)

      #expect(r.status == 4, "\(r.status): \(r.stderr)")
      #expect(!b.exists(b.cwd))
      try expectOneRecordOfThePath(b)
    }
  }

  /// git's prune deletes a record whose `gitdir` names a folder that is gone.
  @Test(.timeLimit(.minutes(1)), arguments: [PublishEvent.endsOncePublished, .endsOnceRecorded])
  func aScriptThatEndsEarlyLeavesNothingOrAWorktreeThatPruneKeeps(_ event: PublishEvent) throws {
    try withBench { b in
      let r = try publish(b, during: event)

      #expect(r.status == 9, "\(r.status): \(r.stderr)")
      _ = try gitIn(b.repo, "worktree", "prune")
      if b.exists(b.cwd) {
        #expect(try gitIn(b.cwd, "symbolic-ref", "--short", "HEAD") == "topic")
        #expect(try gitIn(b.cwd, "status", "--porcelain") == "")
      } else {
        #expect(event == .endsOnceRecorded)
        #expect(b.exists("\(b.staged)/a.txt"))
      }
    }
  }

  /// A record without its `HEAD` file is one that git lists with no branch, and sbd reads the branch from the record.
  @Test(.timeLimit(.minutes(1)))
  func aScriptThatEndsWhileTheOldRecordGoesLeavesOneWholeRecordOfThePath() throws {
    try withBench { b in
      let r = try publish(b, during: .endsWhileOldRecordGoes)

      #expect(r.status == 9, "\(r.status): \(r.stderr)")
      #expect(!b.exists(b.cwd))
      try expectOneRecordOfThePath(b)
    }
  }

  /// Root deletes a folder that it can't write to.
  @Test(.timeLimit(.minutes(1)), .enabled(if: getuid() != 0))
  func anOldRecordThatStaysIsARefusalWithNothingAtThePath() throws {
    try withBench { b in
      chmod(b.oldRecord, 0o555)
      defer { chmod(b.oldRecord, 0o755) }

      let r = try publish(b)

      #expect(r.status == 4 && r.stderr.contains(b.oldRecord), "\(r.status): \(r.stderr)")
      #expect(!b.exists(b.cwd))
      #expect(b.exists("\(b.staged)/a.txt"))
    }
  }
}

@Suite struct RecreateHostRemoveScriptTests {
  private let suffix = Service.StagedWorktree.removedSuffix

  private func remove(_ b: Bench, prelude: String = "") throws -> CommandResult {
    try runCommand(
      python, ["-I", "-S", "-c", prelude + Service.removeStagedScript, b.staged, suffix, b.cwd],
      env: ["PATH": "/usr/bin:/bin"], timeout: 60)
  }

  /// What is on the host when the removal starts.
  enum Left: String, CaseIterable, Sendable {
    case stagedFolder, nothing, folderOfARemovalThatBrokeOff, both
  }

  @Test(.timeLimit(.minutes(1)), arguments: Left.allCases)
  func theStagedFolderAndWhatAnEarlierRemovalLeftAreDeleted(_ left: Left) throws {
    try withBench { b in
      let fm = FileManager.default
      if left == .folderOfARemovalThatBrokeOff || left == .both {
        try fm.createDirectory(atPath: "\(b.staged)\(suffix)/sub", withIntermediateDirectories: true)
      }
      if left == .nothing || left == .folderOfARemovalThatBrokeOff { try fm.removeItem(atPath: b.staged) }

      let r = try remove(b)

      #expect(r.status == 0, "\(r.stderr)")
      #expect(!b.exists(b.staged) && !b.exists(b.staged + suffix))
      #expect(!b.exists(b.cwd))
    }
  }

  /// A publish renames the staged folder to the session's path as soon as the removal deleted its first file. The
  /// removal has taken the folder away by then, so the rename finds nothing.
  @Test(.timeLimit(.minutes(1)))
  func aPublishDuringTheRemovalMovesNoPartOfTheFolderToTheSessionsPath() throws {
    try withBench { b in
      let prelude = """
        import os, sys
        def sb_trace(frame, event, arg):
            if not os.path.lexists(sys.argv[1] + "/a.txt") and os.path.lexists(sys.argv[1]):
                os.rename(sys.argv[1], sys.argv[3])
            return sb_trace
        sys.settrace(sb_trace)
        sys._getframe().f_trace = sb_trace

        """

      _ = try remove(b, prelude: prelude)

      #expect(!b.exists(b.cwd))
    }
  }
}

@Suite struct RecreateHostStagedNameTests {
  private typealias Staged = Service.StagedWorktree

  private func session(_ cwd: String, id: String = "s1") -> Session {
    Session(id: id, name: id, cwd: cwd, claudeSessionId: "c-\(id)", created: 5)
  }

  @Test func aShortFolderNameKeepsItsWholeNameInTheStagedName() {
    let staged = Staged(of: session("/w/app/feat"), madeAt: 1_700_000_000_000)

    #expect(staged.path == "/w/app/feat.sb-s1-1700000000000")
    #expect(Staged.madeAt(inName: staged.name, cwd: "/w/app/feat", ids: ["s1"]) == 1_700_000_000_000)
  }

  /// A folder's name can have 255 bytes on the file systems that hosts use.
  @Test(arguments: [String(repeating: "a", count: 240), String(repeating: "é", count: 127), "a"])
  func theStagedNameFitsAFolderNameOfAnyLength(_ folder: String) {
    let cwd = "/w/app/\(folder)"
    let staged = Staged(of: session(cwd), madeAt: Int64.max)

    #expect(staged.name.utf8.count + Staged.removedSuffix.utf8.count <= 255, "\(staged.name.utf8.count)")
    #expect(Staged.madeAt(inName: staged.name, cwd: cwd, ids: ["s1"]) == Int64.max)
    #expect((staged.path as NSString).deletingLastPathComponent == "/w/app")
  }

  struct Name: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var name: String
    var ids = ["s1"]
    var cwd = "/w/app/feat"
    var madeAt: Int64?
  }

  static let names = [
    Name(testDescription: "the session's own", name: "feat.sb-s1-1700000000000", madeAt: 1_700_000_000_000),
    Name(testDescription: "one that a removal renamed", name: "feat.sb-s1-1700000000000.rm", madeAt: 1_700_000_000_000),
    Name(testDescription: "another session's", name: "feat.sb-s2-1700000000000"),
    Name(
      testDescription: "a session's with the same folder", name: "feat.sb-s2-1700000000000", ids: ["s1", "s2"],
      madeAt: 1_700_000_000_000),
    Name(testDescription: "another folder's", name: "feature.sb-s1-1700000000000"),
    Name(testDescription: "the lowest Int64", name: "feat.sb-s1--9223372036854775808"),
    Name(testDescription: "a negative time", name: "feat.sb-s1--5"),
    Name(testDescription: "a time with a plus", name: "feat.sb-s1-+5"),
    Name(testDescription: "no time", name: "feat.sb-s1-"),
    Name(testDescription: "a time with a letter", name: "feat.sb-s1-12x"),
    Name(testDescription: "a time past Int64", name: "feat.sb-s1-99999999999999999999"),
    Name(testDescription: "the session's folder itself", name: "feat"),
    Name(
      testDescription: "the other spelling of the folder's name", name: "cafe\u{301}.sb-s1-5", cwd: "/w/app/caf\u{E9}"),
    Name(
      testDescription: "the same spelling of the folder's name", name: "caf\u{E9}.sb-s1-5", cwd: "/w/app/caf\u{E9}",
      madeAt: 5),
  ]

  @Test(arguments: names)
  func onlyANameThatSbdGivesAStagedFolderOfTheSessionsFolderHasATime(_ row: Name) {
    #expect(Staged.madeAt(inName: row.name, cwd: row.cwd, ids: row.ids) == row.madeAt)
  }

  static let now: Int64 = 1_700_000_000_000

  @Test(arguments: [
    (now - 1_000, true), (now - Service.StagedWorktree.busyMs + 1, true), (now - Service.StagedWorktree.busyMs, false),
    (0, false), (now, true),
    (now + 60_000, true), (Int64.max, true), (-5, true), (Int64.min, true),
  ])
  func aLockedFolderIsBusyUnlessItsTimeIsKnownToBeOldEnough(madeAt: Int64, busy: Bool) {
    #expect(Staged.isBusy(madeAt: madeAt, now: Self.now) == busy)
  }
}

/// A host keeps two spellings of one text apart, as Linux does, and `==` on two strings does not.
@Suite struct RecreateHostPathSpellingTests {
  /// A host on which two paths are the same only when their bytes are.
  private final class SpellingSite: SessionSite {
    struct Unused: Error {}
    private struct NoMachine: Machine {
      func run(
        _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
      ) throws -> CommandResult { throw Unused() }
      func read(_ path: String, from offset: UInt64, count: Int?) -> Data? { nil }
      func size(_ path: String) -> UInt64? { nil }
      func exists(_ path: String) -> Bool { false }
      func isFolder(_ path: String) -> Bool { false }
      func modified(_ path: String) -> Date? { nil }
      func list(_ folder: String) -> [String] { [] }
      func createFolder(_ path: String) throws { throw Unused() }
      func signal(_ pid: Int, _ signal: Int32) {}
    }

    let hostName: String? = "mini"
    let machine: any Machine = NoMachine()
    func terminals() throws -> TerminalHost { throw Unused() }
    func sbFolder() throws -> String { throw Unused() }
    func userHome() throws -> String { throw Unused() }
    func git() throws -> String { throw Unused() }
    func python() throws -> String { throw Unused() }
    func worktreeRoot() throws -> String { throw Unused() }
    func confirmed<T>(_ what: String, _ body: (any Machine) throws -> T) throws -> T { throw Unused() }
    func readSnapshot(programs: Set<String>) throws -> Service.Snapshot { throw Unused() }
    func processes() throws -> ProcessTable { throw Unused() }
    func alive(_ pids: Set<Int>) throws -> Set<Int> { throw Unused() }
    func folderUsers(_ folder: String) throws -> [FolderUser] { throw Unused() }
    func samePath(_ a: String, _ b: String) throws -> Bool { a.utf8.elementsEqual(b.utf8) }
    func realPath(_ path: String) throws -> String? { throw Unused() }
    func folderGone(_ path: String) throws -> Bool { throw Unused() }
    func stopClaude(_ pid: Int, below pane: Int, program: String) throws { throw Unused() }
  }

  private let composed = "/w/app/caf\u{E9}"
  private let decomposed = "/w/app/cafe\u{301}"

  private func entry(_ path: String) -> Service.WorktreeEntry {
    Service.WorktreeEntry(path: path, head: nil, branch: "release", locked: false)
  }

  @Test(.timeLimit(.minutes(1)))
  func theRecordOfTheOtherSpellingIsNotTheRecordOfThePath() throws {
    try withService(config: ["claude": "/usr/bin/false"]) { service, _ in
      let site = SpellingSite()

      #expect(try service.entry(at: composed, in: [entry(decomposed)], site) == nil)
      let found = try service.entry(at: composed, in: [entry(decomposed), entry(composed)], site)
      #expect(found.map { $0.path.utf8.elementsEqual(composed.utf8) } == true)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aWorktreeAtTheOtherSpellingIsAnotherUserOfTheBranch() throws {
    try withService(config: ["claude": "/usr/bin/false"]) { service, _ in
      let other = try service.otherUser(
        of: "release", in: "/w/repo", "/w/repo/.git", [entry(decomposed)], besides: [composed], at: SpellingSite())

      #expect(other.map { $0.utf8.elementsEqual(decomposed.utf8) } == true)
    }
  }
}

/// `SSHMachine.createFolder` for a host whose mkdir its timeout ended.
@Suite struct RecreateHostCreateFolderAnswerTests {
  /// A shell that answers every command with one status.
  private final class FixedShell: HostShell, @unchecked Sendable {
    let status: Int32

    init(status: Int32) { self.status = status }

    let pid: Int32 = 0
    let isRunning = true
    let isOpen = true
    let ready: RemoteShellProtocol.Ready? = nil

    func run(
      _ argv: [String], env: [String: String]?, input: Data?, timeout: Double?, deadline: Double?, sendBy: Date?
    ) throws -> RemoteResult {
      RemoteResult(status: status, stdout: Data(), stderr: Data("no".utf8))
    }

    func close() {}
  }

  /// 143 and 137 are the statuses of a program that the host's timeout ended. 1 is mkdir's own answer.
  @Test(.timeLimit(.minutes(1)), arguments: [(Int32(0), false), (1, false), (143, true), (137, true)])
  func onlyAMkdirThatASignalEndedCountsAsUnanswered(status: Int32, unanswered: Bool) {
    let check = AnswerCheck()
    let shell = FixedShell(status: status)
    let machine = SSHMachine(shell: { shell }, check: check)

    let threw = (try? machine.createFolder("/w/app")) == nil

    #expect(threw == (status != 0))
    #expect((check.failure != nil) == unanswered)
  }
}
