import Foundation
import Testing

@testable import SwitchboardCore

/// The rules that decide about a Done session's worktree without git or the file system.
@Suite struct DoneWorktreeRulesTests {
  // MARK: The names in the worktree's git folder

  static let knownNames = [
    "HEAD", "index", "gitdir", "commondir", "ORIG_HEAD", "FETCH_HEAD", "COMMIT_EDITMSG", "AUTO_MERGE", "REBASE_HEAD",
  ]

  @Test(arguments: knownNames)
  func aFileThatEveryWorktreeMayHaveIsAllowed(_ name: String) {
    #expect(DoneWorktree.unknownEntry(inGitFolder: [name: .file(size: 41)]) == nil)
  }

  @Test func aFinishedWorktreesGitFolderIsAllowed() {
    var entries = Dictionary(uniqueKeysWithValues: Self.knownNames.map { ($0, GitFolderEntry.file(size: 41)) })
    entries["logs"] = .folder(["HEAD": .file(size: 200)])
    entries["refs"] = .folder([:])
    entries["MERGE_RR"] = .file(size: 0)

    #expect(DoneWorktree.unknownEntry(inGitFolder: entries) == nil)
  }

  /// What git's own file watcher keeps in a git folder. The `cookies` folder outlives it.
  @Test(
    arguments: [
      ["fsmonitor--daemon": .folder([:])],
      ["fsmonitor--daemon": .folder(["cookies": .folder([:])])],
      [
        "fsmonitor--daemon": .folder(["cookies": .folder(["4711-0": .file(size: 0)])]),
        "fsmonitor--daemon.ipc": .socket,
      ],
    ] as [[String: GitFolderEntry]])
  func whatGitsFileWatcherLeavesIsAllowed(_ entries: [String: GitFolderEntry]) {
    #expect(DoneWorktree.unknownEntry(inGitFolder: entries) == nil)
    #expect(DoneWorktree.unknownEntry(inToolsGitFolder: Self.toolsGitFolder.merging(entries) { $1 }) == nil)
  }

  @Test(
    arguments: [
      ("fsmonitor--daemon", .file(size: 0)), ("fsmonitor--daemon", .other), ("fsmonitor--daemon", .socket),
      ("fsmonitor--daemon", .folder(["notes.txt": .file(size: 0)])),
      ("fsmonitor--daemon", .folder(["cookies": .file(size: 0)])),
      ("fsmonitor--daemon", .folder(["cookies": .folder(["4711-0": .file(size: 4)])])),
      ("fsmonitor--daemon", .folder(["cookies": .folder(["4711-0": .other])])),
      ("fsmonitor--daemon", .folder(["cookies": .folder(["mine": .folder([:])])])),
      ("fsmonitor--daemon.ipc", .file(size: 0)), ("fsmonitor--daemon.ipc", .other),
      ("fsmonitor--daemon.ipc", .folder([:])), ("other.ipc", .socket),
    ] as [(String, GitFolderEntry)])
  func anythingElseUnderTheFileWatchersNamesIsNamed(_ name: String, _ entry: GitFolderEntry) {
    #expect(DoneWorktree.unknownEntry(inGitFolder: [name: entry]) == name)
    #expect(DoneWorktree.unknownEntry(inToolsGitFolder: Self.toolsGitFolder.merging([name: entry]) { $1 }) == name)
  }

  /// Each name is the only entry, so the rule must refuse it for itself.
  @Test(arguments: [
    // git leaves these while an operation runs.
    "MERGE_HEAD", "MERGE_MODE", "MERGE_MSG", "CHERRY_PICK_HEAD", "REVERT_HEAD", "SQUASH_MSG", "BISECT_LOG",
    "BISECT_START", "index.lock", "HEAD.lock",
    // git's own settings and state for one worktree. git can't read a split index without its shared file.
    "config.worktree", "locked", "shallow", "sharedindex.4b825dc642cb6eb9a060e54bf8d69288fbee4904",
    // A tool's lock, and names that git may use in a later version.
    "tool.lock", "NEW_HEAD", "INDEX", "HEAD ", "42", "head", "Index",
    // Names in git's source: `add -e`, `add -p`, `commit`, `stash`, `rebase`, `fast-import`, and the shallow list.
    "ADD_EDIT.patch", "addp-hunk-edit.diff", "next-index-4711", "index.stash.4711", "rebased-patches",
    "fast_import_crash_4711", "shallow_a1B2c3", "sharedindex_a1B2c3", "fsmonitor--daemon.ipc", "gc.pid", "gc.log",
    // Names that git's own scripts and gitweb use.
    "svn", "cvs-authors", "cvs-revisions", "archimport", "subtree-cache", "cloneurl", "ctags", "git-daemon-export-ok",
  ])
  func anyOtherFileIsNamed(_ name: String) {
    #expect(DoneWorktree.unknownEntry(inGitFolder: [name: .file(size: 0)]) == name)
  }

  static let toolFiles = [
    "hogli-preflight-fetched", "hogli-verify-stamp.json", "codex-thread.json", "lint-staged_unstaged.patch",
    "index.bak", "Notes.txt",
  ]

  @Test(arguments: toolFiles)
  func aToolsFileIsSavedAndDoesNotKeepTheWorktree(_ name: String) {
    let entries: [String: GitFolderEntry] = [name: .file(size: 5), "HEAD": .file(size: 41)]

    #expect(DoneWorktree.toolFiles(inGitFolder: entries) == [name])
    #expect(DoneWorktree.unknownEntry(inGitFolder: entries) == nil)
  }

  /// sbd moves only files that it can show to be a tool's own.
  @Test(arguments: [GitFolderEntry.folder([:]), .other])
  func anEntryWithAToolsNameThatIsNotAFileIsNamed(_ entry: GitFolderEntry) {
    let entries = ["hogli-preflight-fetched": entry]

    #expect(DoneWorktree.toolFiles(inGitFolder: entries).isEmpty)
    #expect(DoneWorktree.unknownEntry(inGitFolder: entries) == "hogli-preflight-fetched")
  }

  /// A tool's file must not hide the state of git's operation.
  @Test func aToolsFileBesideAnUnknownEntryStillKeepsTheWorktree() {
    let entries: [String: GitFolderEntry] = ["MERGE_HEAD": .file(size: 41), "codex-thread.json": .file(size: 5)]

    #expect(DoneWorktree.unknownEntry(inGitFolder: entries) == "MERGE_HEAD")
  }

  @Test func gitsOwnFilesAreNotSaved() {
    let entries = Dictionary(uniqueKeysWithValues: Self.knownNames.map { ($0, GitFolderEntry.file(size: 41)) })

    #expect(DoneWorktree.toolFiles(inGitFolder: entries).isEmpty)
  }

  @Test(arguments: ["rebase-merge", "rebase-apply", "sequencer", "modules", "info", "tool-state"])
  func anyOtherFolderIsNamed(_ name: String) {
    #expect(DoneWorktree.unknownEntry(inGitFolder: [name: .folder([:])]) == name)
  }

  @Test(
    arguments: [
      ("logs", .folder(["HEAD": .file(size: 1), "refs": .folder([:])])),
      ("logs", .folder(["HEAD": .folder([:])])),
      ("logs", .file(size: 1)),
      ("refs", .folder(["worktree": .folder(["mine": .file(size: 41)])])),
      ("refs", .folder(["bisect": .folder([:])])),
      ("refs", .file(size: 1)),
      ("MERGE_RR", .file(size: 1)),
      ("MERGE_RR", .folder([:])),
      ("HEAD", .folder([:])),
      ("HEAD", .other),
      ("index", .other),
    ] as [(String, GitFolderEntry)])
  func aKnownNameWithOtherContentsIsNamed(_ name: String, _ entry: GitFolderEntry) throws {
    let refused = try #require(DoneWorktree.unknownEntry(inGitFolder: [name: entry]))

    #expect(refused.hasPrefix(name), "\(refused)")
  }

  // MARK: The git folder of a checkout that a tool made

  /// What SwiftPM leaves in the git folder of each checkout, and the other names that git leaves at rest.
  static let toolsGitFolder: [String: GitFolderEntry] = [
    "HEAD": .file(size: 41), "config": .file(size: 300), "description": .file(size: 73), "index": .file(size: 900),
    "packed-refs": .file(size: 900), "ORIG_HEAD": .file(size: 41), "FETCH_HEAD": .file(size: 90),
    "branches": .folder([:]),
    "hooks": .folder(["pre-commit.sample": .file(size: 1600), "update.sample": .file(size: 3600)]),
    "info": .folder(["exclude": .file(size: 240)]),
    "logs": .folder(["HEAD": .file(size: 200), "refs": .folder([:])]),
    "objects": .folder(["info": .folder([:]), "pack": .folder([:]), "4b": .folder([:])]),
    "refs": .folder(["heads": .folder([:]), "tags": .folder([:]), "stash": .file(size: 41)]),
    "modules": .folder(["sub": .folder([:])]),
  ]

  @Test func aToolsCheckoutAtRestIsAllowed() {
    #expect(DoneWorktree.unknownEntry(inToolsGitFolder: Self.toolsGitFolder) == nil)
  }

  @Test(arguments: [
    "MERGE_HEAD", "MERGE_MSG", "MERGE_RR", "AUTO_MERGE", "REBASE_HEAD", "BISECT_LOG", "index.lock", "HEAD.lock",
    "shallow", "gc.pid", "config.worktree", "commondir", "gitdir", "lint-staged_unstaged.patch", "head", "NEW_NAME",
    "COMMIT_EDITMSG",
    "sharedindex.4b825dc642cb6eb9a060e54bf8d69288fbee4904",
  ])
  func anyOtherFileInAToolsCheckoutIsNamed(_ name: String) {
    let entries = Self.toolsGitFolder.merging([name: .file(size: 0)]) { $1 }

    #expect(DoneWorktree.unknownEntry(inToolsGitFolder: entries) == name)
  }

  @Test(arguments: ["rebase-merge", "rebase-apply", "sequencer", "worktrees", "rr-cache", "lfs", "reftable", "HEAD"])
  func anyOtherFolderInAToolsCheckoutIsNamed(_ name: String) {
    let entries = Self.toolsGitFolder.merging([name: .folder([:])]) { $1 }

    #expect(DoneWorktree.unknownEntry(inToolsGitFolder: entries) == name)
  }

  @Test(
    arguments: [
      ("hooks", "pre-commit", .file(size: 9)), ("hooks", "my.sample", .folder([:])),
      ("info", "attributes", .file(size: 9)), ("info", "sparse-checkout", .file(size: 9)),
      ("info", "grafts", .file(size: 9)), ("info", "exclude", .other), ("logs", "notes.txt", .file(size: 9)),
      ("logs", "HEAD", .folder([:])), ("logs", "HEAD.lock", .file(size: 0)), ("branches", "ann", .file(size: 9)),
      ("objects", "maintenance.lock", .file(size: 0)), ("objects", "pack", .other), ("info", "refs", .file(size: 9)),
      ("objects", "notes", .folder([:])), ("objects", "4B", .folder([:])), ("objects", "4bc", .folder([:])),
    ] as [(String, String, GitFolderEntry)])
  func anUnknownEntryInAFolderOfAToolsCheckoutIsNamed(_ folder: String, _ name: String, _ entry: GitFolderEntry) {
    var entries = Self.toolsGitFolder
    guard case .folder(let inside)? = entries[folder] else {
      Issue.record("no folder \(folder)")
      return
    }
    entries[folder] = .folder(inside.merging([name: entry]) { $1 })

    #expect(DoneWorktree.unknownEntry(inToolsGitFolder: entries) == "\(folder)/\(name)")
  }

  @Test(arguments: ["hooks", "info", "logs", "objects", "refs", "modules"], [GitFolderEntry.file(size: 9), .other])
  func aFolderOfAToolsCheckoutThatIsNoneIsNamed(_ name: String, _ entry: GitFolderEntry) {
    #expect(DoneWorktree.unknownEntry(inToolsGitFolder: Self.toolsGitFolder.merging([name: entry]) { $1 }) == name)
  }

  @Test func aMirrorHasAListOfItsRefsAndNoIndex() {
    var entries = Self.toolsGitFolder
    entries["info"] = .folder(["exclude": .file(size: 240), "refs": .file(size: 90)])

    #expect(DoneWorktree.unknownEntry(inToolsGitFolder: entries, isMirror: true) == "index")
    entries["index"] = nil
    #expect(DoneWorktree.unknownEntry(inToolsGitFolder: entries, isMirror: true) == nil)
  }

  private static let id = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

  @Test(arguments: [
    "4b/\(id.dropFirst(2))", "info/alternates", "info/packs", "info/commit-graph",
    "info/commit-graphs/commit-graph-chain", "info/commit-graphs/graph-\(id).graph", "pack/pack-\(id).pack",
    "pack/pack-\(id).idx", "pack/pack-\(id).rev", "pack/multi-pack-index",
  ])
  func aFileThatGitWritesForItsObjectsIsAllowed(_ path: String) {
    #expect(DoneWorktree.isObjectFile(path))
  }

  @Test(arguments: [
    "", "plan.txt", "4b/plan.txt", "4b/\(id)", "4b/x/\(id.dropFirst(2))", "4b/tmp_obj_a1B2c3", "4B/\(id.dropFirst(2))",
    "info/plan.txt", "info/commit-graphs/plan.txt", "info/x/commit-graph-chain", "pack/plan.txt",
    "pack/pack-\(id).keep", "pack/pack-\(id).txt", "pack/pack-\(id)", "pack/pack-mine.pack", "pack/tmp_pack_a1B2c3",
    "pack/x/pack-\(id).pack", "notes/\(id.dropFirst(2))", "pack/pack-\(id).pack.txt",
  ])
  func anyOtherFileAmongTheObjectsIsNot(_ path: String) {
    #expect(!DoneWorktree.isObjectFile(path))
  }

  @Test func theSettingsOfACloneAreAllowed() {
    let names = [
      "core.bare", "core.longpaths", "remote.origin.url", "remote.origin.fetch", "branch.main.remote",
      "branch.fix/a.b.merge", "submodule.Externals/Nimble.url", "submodule.active",
    ]

    #expect(ToolsGitText.unknownSetting(names) == nil)
    #expect(ToolsGitText.unknownSetting(["core.worktree"], isModule: true) == nil)
    #expect(ToolsGitText.unknownSetting(["core.worktree"]) == "core.worktree")
  }

  /// The part between the dots can hold a URL with a token.
  @Test(arguments: [
    ("branch.main.description", "branch.*.description"),
    ("url.https://ann:s3cret@github.com/.insteadof", "url.*.insteadof"),
    ("user.name", "user.name"), ("include.path", "include.path"), ("remote.fork.url", "remote.*.url"),
    ("remote.origin.pushurl", "remote.*.pushurl"), ("core.x.bare", "core.*.bare"), ("mine", "without a section"),
  ])
  func anyOtherSettingIsNamedWithoutItsMiddlePart(_ name: String, _ expected: String) {
    #expect(ToolsGitText.unknownSetting(["core.bare", name]) == expected)
  }

  @Test(arguments: [
    ("[core]\n\tbare = true\n", false), ("[branch \"fix#1;a\"]\n\tmerge = \"refs/heads/fix#1\"\n", false),
    ("[core]\n\turl = \"a\\\"#b\"\n", false), ("# mine\n", true), ("[core]\n\tbare = true ; mine\n", true),
    ("[core] # mine\n", true), ("[core]\n\turl = \"a\" # mine\n", true), ("[core]\n\turl = \"a\n# mine\n", true),
    ("[core]\r\n# mine\r\n", true),
  ])
  func aCommentInTheConfigIsFound(_ text: String, _ isFound: Bool) {
    #expect(ToolsGitText.holdsComment(config: text) == isFound)
  }

  @Test(arguments: [
    ("", true), ("\(id)\trefs/heads/main\n\(id)\trefs/tags/v1^{}\n", true), ("\(id)\trefs/heads/main\nmine\n", false),
    ("\(id) refs/heads/main\n", false), ("\(id)\trefs/heads/main mine\n", false), ("\(id)\tmine\n", false),
    ("4b82\trefs/heads/main\n", false), ("\(id.uppercased())\trefs/heads/main\n", false),
  ])
  func onlyAListOfRefsIsOne(_ text: String, _ isList: Bool) {
    #expect(ToolsGitText.isRefList(text) == isList)
  }

  @Test(arguments: [
    (0o644, 0o666, 0o022, false), (0o600, 0o666, 0o022, true), (0o640, 0o666, 0o022, true),
    (0o666, 0o666, 0o022, false), (0o744, 0o777, 0o022, true), (0o600, 0o666, 0o077, false),
    (0o644, 0o666, 0o002, true), (0o700, 0o777, 0o077, false), (0o055, 0o777, 0o022, false),
  ])
  func anEntryIsMorePrivateWhenOthersLackWhatGitGives(_ mode: Int, _ made: Int, _ umask: Int, _ expected: Bool) {
    #expect(FolderAccess(mode: mode, group: 20).isMorePrivate(thanMadeWith: made, umask: umask) == expected)
  }

  // MARK: What holds and what cancels a removal

  /// A session that is Done, that nothing holds, and that the settings let go.
  private let ready = DoneWorktree.Facts()

  private func facts(_ change: (inout DoneWorktree.Facts) -> Void) -> DoneWorktree.Facts {
    var facts = ready
    change(&facts)
    return facts
  }

  @Test func aSessionThatNothingHoldsGoesOn() {
    #expect(DoneWorktree.next(ready) == .go)
  }

  static let holds: [Named<@Sendable (inout DoneWorktree.Facts) -> Void>] = [
    Named("a turn runs") { $0.turnRunning = true },
    Named("a subagent runs") { $0.subagentRunning = true },
    Named("a message is on its way") { $0.messageWaits = true },
    Named("is merging its PR") { $0.busy = "is merging its PR" },
    Named("a schedule's run is in flight") { $0.scheduleRunning = true },
    Named("a restore is in flight") { $0.restoring = true },
  ]

  /// The name of each case is its reason.
  @Test(arguments: holds)
  func workInProgressHoldsTheRemovalWithItsReason(
    _ hold: Named<@Sendable (inout DoneWorktree.Facts) -> Void>
  ) {
    #expect(DoneWorktree.next(facts(hold.value)) == .hold(hold.testDescription))
  }

  static let clears: [Named<@Sendable (inout DoneWorktree.Facts) -> Void>] = [
    Named("undone") { $0.done = false },
    Named("a launch of claude") { $0.launchedSinceMark = true },
    Named("a removal") { $0.removalQueued = true },
    Named("a pause") { $0.paused = true },
  ]

  /// Each one cancels also while a turn runs, or a held removal would start after the user changed their mind.
  @Test(arguments: clears, [false, true])
  func aCancelClearsTheRecord(_ cancel: Named<@Sendable (inout DoneWorktree.Facts) -> Void>, held: Bool) {
    let next = DoneWorktree.next(
      facts {
        $0.turnRunning = held
        cancel.value(&$0)
      })

    #expect(next == .clear)
  }

  /// The prompt's own turn runs right after it, so the prompt outweighs the hold.
  @Test(arguments: [false, true])
  func aPromptSinceTheMarkKeepsTheWorktreeWithAReason(held: Bool) {
    let next = DoneWorktree.next(
      facts {
        $0.turnRunning = held
        $0.promptedSinceMark = true
      })

    guard case .keep(let reason) = next else {
      Issue.record("a prompt gives \(next)")
      return
    }
    #expect(reason.contains("prompt") || reason.contains("message"), "\(reason)")
  }

  // MARK: The HEAD log

  private let zero = String(repeating: "0", count: 40)
  private func commit(_ digit: Character) -> String { String(repeating: digit, count: 40) }

  private func log(_ entries: (old: String, new: String, message: String)...) -> String {
    entries.map { "\($0.old) \($0.new) Ann Lee <ann@example.com> 1798085232 -0800\t\($0.message)\n" }.joined()
  }

  @Test func aLogWhoseCommitsAreAllReachableNamesNone() {
    let text = log(
      (zero, commit("a"), ""), (commit("a"), commit("b"), "commit: work"), (commit("b"), commit("b"), "reset: moving"))

    #expect(HeadLog.lost(in: text) { [commit("a"), commit("b")].contains($0) } == [])
  }

  @Test(arguments: ["commit: work", "commit (amend): work", "checkout: moving from a to b", "reset: moving to b", ""])
  func aCommitThatNothingElseReachesIsLost(_ message: String) {
    let text = log((commit("a"), commit("b"), message), (commit("b"), commit("a"), "checkout: moving back"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  @Test(arguments: ["rebase (pick): Work", "rebase (fixup): Work", "rebase -i (squash): Work", "rebase: Work"])
  func aRebasesOwnCommitIsNotLost(_ message: String) {
    let text = log((commit("a"), commit("b"), message), (commit("b"), commit("a"), "rebase (finish): returning"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [])
  }

  /// The first rebase made `b` and the user aborted it, so only the log names `b`. The second one finished.
  @Test(arguments: ["rebase (abort): returning to refs/heads/work", nil])
  func aCommitOfARebaseThatDidNotFinishIsLost(_ end: String?) {
    let first = log(
      (commit("a"), commit("c"), "rebase (start): checkout main"), (commit("c"), commit("b"), "rebase (pick): Work"))
    let abort = end.map { log((commit("b"), commit("a"), $0)) } ?? ""
    let second = log(
      (end == nil ? commit("b") : commit("a"), commit("c"), "rebase (start): checkout main"),
      (commit("c"), commit("d"), "rebase (pick): Work"), (commit("d"), commit("e"), "rebase (squash): Work"),
      (commit("e"), commit("e"), "rebase (finish): returning to refs/heads/work"))

    let lost = HeadLog.lost(in: first + abort + second) { [commit("a"), commit("c"), commit("e")].contains($0) }

    #expect(lost == [commit("b")])
  }

  /// The user left the rebased commits and deleted their branch, so only the log names the result.
  @Test(arguments: ["rebase", "rebase -i", "pull --rebase origin main"])
  func theResultOfAFinishedRebaseThatNothingElseReachesIsLost(_ command: String) {
    let text = log(
      (commit("a"), commit("c"), "\(command) (start): checkout main"),
      (commit("c"), commit("b"), "\(command) (pick): Work"), (commit("b"), commit("d"), "\(command) (pick): More"),
      (commit("d"), commit("d"), "\(command) (finish): returning to refs/heads/temp"),
      (commit("d"), commit("a"), "checkout: moving from temp to work"))

    #expect(HeadLog.lost(in: text) { [commit("a"), commit("c")].contains($0) } == [commit("d")])
    #expect(HeadLog.lost(in: text) { [commit("a"), commit("c"), commit("d")].contains($0) } == [])
  }

  /// A plain pull has no step in parentheses, so its commit counts. It writes its arguments, and a branch's name can end
  /// in a parenthesis.
  @Test(arguments: ["pull", "pull origin feature(x)"])
  func theCommitOfAPullWithoutARebaseIsLost(_ command: String) {
    let text = log(
      (commit("a"), commit("b"), "\(command): Merge made by the 'ort' strategy."),
      (commit("b"), commit("a"), "rebase (finish): returning to refs/heads/work"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// The user moved away from `b` before the rebase went on, so only the log names it. An aborted cherry-pick or
  /// merge writes a reset, and a bisect writes a checkout.
  @Test(arguments: ["reset: moving to HEAD~", "checkout: moving from b to c", "am --abort", ""])
  func aCommitThatTheUserMovedAwayFromInAFinishedRebaseIsLost(_ move: String) {
    let text = log(
      (commit("a"), commit("c"), "rebase (start): checkout main"), (commit("c"), commit("b"), "rebase (pick): Work"),
      (commit("b"), commit("c"), move), (commit("c"), commit("d"), "rebase (continue): More"),
      (commit("d"), commit("d"), "rebase (finish): returning to refs/heads/work"))

    #expect(HeadLog.lost(in: text) { [commit("a"), commit("c"), commit("d")].contains($0) } == [commit("b")])
  }

  /// `git stash` writes a reset to the commit that HEAD already names.
  @Test(arguments: [("reset: moving to HEAD", "b"), ("commit (amend): Work", "e"), ("cherry-pick: Work", "e")])
  func aCommandThatKeepsHeadInAFinishedRebaseLeavesItsCommitsOut(_ message: String, _ next: Character) {
    let text = log(
      (commit("a"), commit("c"), "rebase (start): checkout main"), (commit("c"), commit("b"), "rebase (edit): Work"),
      (commit("b"), commit(next), message), (commit(next), commit("d"), "rebase (pick): More"),
      (commit("d"), commit("d"), "rebase (finish): returning to refs/heads/work"))

    let reached = (["a", "c", "d", "e"] as [Character]).map(commit)
    #expect(HeadLog.lost(in: text) { reached.contains($0) } == [])
    // The user made `e`, so the finished rebase doesn't excuse it.
    let mine = next == "e" ? [commit("e")] : []
    #expect(HeadLog.lost(in: text) { reached.contains($0) && $0 != commit("e") } == mine)
  }

  /// The commit's own message has the word, but the entry is not a rebase's.
  @Test func aCommitWhoseMessageMentionsARebaseIsLost() {
    let text = log((commit("a"), commit("b"), "commit: rebase the queue"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// The user made the commit, and a rebase then moved off it.
  @Test func aCommitThatARebaseEntryAlsoNamesIsStillLost() {
    let text = log(
      (commit("a"), commit("b"), "commit: work"), (commit("b"), commit("a"), "rebase (start): checkout main"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// git cuts the start of an old log, so the first entry's old commit has no entry of its own.
  @Test func theOldCommitOfTheFirstEntryCounts() {
    let text = log((commit("b"), commit("a"), "checkout: moving from b to a"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// git drops old entries that no ref reaches, so an entry's old commit can have no entry of its own.
  @Test func theOldCommitAfterAGapCounts() {
    let text = log(
      (commit("a"), commit("a"), "reset: moving"), (commit("b"), commit("a"), "rebase (start): checkout main"))

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// git writes no tab when the entry has no message.
  @Test func anEntryWithoutAMessageCounts() {
    let text = "\(commit("a")) \(commit("b")) Ann Lee <ann@example.com> 1798085232 -0800\n"

    #expect(HeadLog.lost(in: text) { $0 == commit("a") } == [commit("b")])
  }

  /// nil says that sbd can't read the log, and the caller refuses.
  @Test(arguments: ["not a log line\n", "abc def Ann <a@b> 1 +0000\tcommit: x\n"])
  func aLineThatIsNotALogEntryGivesNoAnswer(_ line: String) {
    #expect(HeadLog.lost(in: line) { _ in true } == nil)
  }
}
