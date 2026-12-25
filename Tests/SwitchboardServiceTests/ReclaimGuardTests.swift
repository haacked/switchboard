import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private func write(_ path: String, _ text: String = "x") throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try text.write(toFile: path, atomically: true, encoding: .utf8)
}

private func present(_ path: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: path)) != nil }

/// A git checkout with one commit.
private func makeCheckout(_ path: String) throws {
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  try git(path, "init", "-q", "-b", "main")
  try write("\(path)/README", "readme")
  try git(path, "add", ".")
  try git(path, "commit", "-qm", "first")
}

/// An sbd in a temp home with one stopped work session in an acme/widgets checkout that ignores `build` and
/// `node_modules`. The session's id is unique, because the recovery looks for processes that carry it on this Mac.
private final class Fixture {
  let home: Home
  let service: Service
  let id = "t\(UUID().uuidString.prefix(8).lowercased())"
  var cwd: String { "\(home.path)/widgets" }
  var session: Session { service.queue.sync { service.entries[id]!.session } }
  var reclaim: Reclaim? { session.reclaim?.value }

  static let baseConfig: [String: JSON] = [
    "claude": "/usr/bin/false", "tmux": "/usr/bin/true", "github": ["pollSeconds": 0], "depot": ["enabled": false],
  ]

  init(
    repos: [String: JSON] = ["acme/widgets": ["restore": "true"]], keep: [String] = [".notes"],
    config: [String: JSON] = Fixture.baseConfig
  ) throws {
    home = Home(path: try makeShortTempFolder())
    try Self.writeConfig(
      home, reclaim: ["keep": .array(keep.map(JSON.string)), "maxConcurrentRestores": 1, "repos": .object(repos)],
      base: config)
    service = try Service(home: home, sbPath: "/usr/bin/true")
    try makeCheckout(cwd)
    try git(cwd, "remote", "add", "origin", "https://github.com/acme/widgets.git")
    try "build\nnode_modules\n".write(toFile: "\(cwd)/.git/info/exclude", atomically: true, encoding: .utf8)
    let s = Session(id: id, name: "widgets", cwd: cwd, claudeSessionId: "c-\(id)", created: 5)
    try stored { try $0.save(s) }
    service.queue.sync { service.entries[id] = Service.Entry(session: s) }
  }

  deinit {
    // A reclaim's delete on the trash queue ends with a write to the store in the home.
    service.trashQueue.sync {}
    service.queue.sync {}
    try? FileManager.default.removeItem(atPath: home.path)
  }

  /// Uses the store on the state queue. SQLite crashes when two threads use one connection at once.
  func stored<T>(_ use: (Store) throws -> T) rethrows -> T { try service.queue.sync { try use(service.store) } }

  func writeConfig(reclaim: JSON) throws { try Self.writeConfig(home, reclaim: reclaim) }

  static func writeConfig(_ home: Home, reclaim: JSON, base: [String: JSON] = baseConfig) throws {
    var config = base
    config["reclaim"] = reclaim
    try JSON.object(config).text.write(toFile: home.config, atomically: true, encoding: .utf8)
  }

  /// The gate's folder checks of the session.
  func folderPlan() -> ReclaimPlan {
    var plan = ReclaimPlan(session: session, checkedAt: nowMs())
    service.addFolderChecks(to: &plan)
    return plan
  }

  func refusal(_ plan: ReclaimPlan, of check: String) -> String? {
    plan.checks.first { $0.name == check }.flatMap(\.refusal)
  }

  func record(_ reclaim: Reclaim, pause: Pause? = nil, pending: Bool = false) throws {
    try service.queue.sync {
      try service.update(id) {
        $0.reclaim = Box(reclaim)
        $0.pause = pause
      }
      if pending { service.entries[id]?.pending.append(Service.QueuedMessage(text: "hello", sent: nil)) }
    }
  }

  /// Fills the one restore slot, so a restore that begins waits in the queue and runs no command.
  func fillRestoreSlot() { service.queue.sync { _ = service.restoresInFlight.insert("other") } }
}

private func reclaimRecord(_ state: Reclaim.State, paths: [String] = [], launch: LaunchTrigger? = nil) -> Reclaim {
  var reclaim = Reclaim(state: state, at: 1, repository: "acme/widgets", paths: paths)
  reclaim.launch = launch
  return reclaim
}

/// Where another session's folder sits, relative to the fixture session's checkout.
enum OtherFolder: String, CaseIterable {
  case same, subfolder, deeperSubfolder, nestedCheckout, symlinkToTheFolder, symlinkToASubfolder
  case parent, sibling, namePrefix, otherCheckout, samePathOnAHost

  /// Whether a reclaim of the fixture session deletes files at or below the folder.
  var conflicts: Bool {
    switch self {
    case .same, .subfolder, .deeperSubfolder, .nestedCheckout, .symlinkToTheFolder, .symlinkToASubfolder: true
    case .parent, .sibling, .namePrefix, .otherCheckout, .samePathOnAHost: false
    }
  }

  var host: String? { self == .samePathOnAHost ? "devbox" : nil }

  fileprivate func make(for f: Fixture) throws -> String {
    let files = FileManager.default
    let folder: String
    switch self {
    case .same, .samePathOnAHost: return f.cwd
    case .parent: return f.home.path
    case .subfolder: folder = "\(f.cwd)/frontend"
    case .deeperSubfolder: folder = "\(f.cwd)/frontend/src/app"
    case .sibling: folder = "\(f.home.path)/gadgets"
    case .namePrefix: folder = "\(f.cwd)2"
    case .nestedCheckout, .otherCheckout:
      folder = self == .nestedCheckout ? "\(f.cwd)/vendor/lib" : "\(f.home.path)/elsewhere"
      try makeCheckout(folder)
      return folder
    case .symlinkToTheFolder, .symlinkToASubfolder:
      folder = "\(f.home.path)/link"
      let target = self == .symlinkToTheFolder ? f.cwd : "\(f.cwd)/frontend"
      try files.createDirectory(atPath: target, withIntermediateDirectories: true)
      try files.createSymbolicLink(atPath: folder, withDestinationPath: target)
      return folder
    }
    try files.createDirectory(atPath: folder, withIntermediateDirectories: true)
    return folder
  }
}

/// What sits under the ignored `build/dep`.
enum NestedCheckout: String, CaseIterable {
  case plainFiles, cleanClone, modifiedFile, untrackedFile, unpushedCommit, noRemote, brokenGitFile, emptyGitFolder
  case skipWorktreeEdit, assumeUnchangedEdit, ignoredFile, ignoredFolder, bareRepository, bareRepositoryBelow
  case fileNamedHEAD
  case cloneOfTaggedSource, shallowClone, headLogOfPushedCommits, leftoverModuleWithoutWork
  case localTag, localAnnotatedTag, annotatedTagOnPushedCommit, tagOnBlob
  case branchWithoutLog, customRef, detachedHead, headLog, branchLog, origHead, localFetchHead, stash
  case leftoverWorktreeHead, missingHeadLog, emptyHeadLog, malformedHeadLog
  case mergeInProgress, cherryPickInProgress, rebaseInProgress, bisectInProgress
  case emptySubmodule, populatedSubmodule, leftoverModule

  var deleted: Bool {
    switch self {
    case .plainFiles, .cleanClone, .fileNamedHEAD, .cloneOfTaggedSource, .shallowClone, .headLogOfPushedCommits,
      .leftoverModuleWithoutWork:
      true
    default: false
    }
  }

  private static func clone(_ source: String, to folder: String, _ options: String...) throws {
    let parent = (folder as NSString).deletingLastPathComponent
    try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
    let r = try runCommand(
      "/usr/bin/git", ["-c", "protocol.file.allow=always", "clone", "-q"] + options + [source, folder])
    try #require(r.status == 0, Comment(rawValue: r.stderr))
  }

  /// A commit that no ref, log, or file in .git names. It has the files of HEAD, so the working tree stays clean.
  private static func unnamedCommit(in folder: String) throws -> String {
    try git(folder, "commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "local")
  }

  /// Moves HEAD to the commit and back, so that only the log of HEAD names it.
  private static func logInHEAD(_ commit: String, in folder: String) throws {
    let pushed = try git(folder, "rev-parse", "HEAD")
    try git(folder, "update-ref", "--no-deref", "-m", "x", "HEAD", commit)
    try git(folder, "update-ref", "--no-deref", "-m", "x", "HEAD", pushed)
    try git(folder, "symbolic-ref", "-m", "x", "HEAD", "refs/heads/main")
  }

  private static func addSubmodule(_ source: String, to folder: String) throws {
    try git(folder, "-c", "protocol.file.allow=always", "submodule", "--quiet", "add", source, "vendored")
  }

  func make(at folder: String, source: String) throws {
    switch self {
    case .plainFiles:
      try write("\(folder)/out.o")
    case .fileNamedHEAD:
      try write("\(folder)/HEAD")
      try write("\(folder)/objects")
    case .bareRepository, .bareRepositoryBelow:
      let bare = self == .bareRepository ? "\(folder)/vendor.git" : "\(folder)/a/b/store"
      try FileManager.default.createDirectory(
        atPath: (bare as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      let r = try runCommand("/usr/bin/git", ["clone", "-q", "--bare", source, bare])
      try #require(r.status == 0, Comment(rawValue: r.stderr))
    case .cleanClone, .modifiedFile, .untrackedFile, .unpushedCommit, .skipWorktreeEdit, .assumeUnchangedEdit,
      .ignoredFile, .ignoredFolder:
      if self == .ignoredFile || self == .ignoredFolder {
        // A pattern in the clone's own info/exclude would keep the checkout by itself.
        try write("\(source)/.gitignore", "/.env\n/out\n")
        try git(source, "add", ".gitignore")
        try git(source, "commit", "-qm", "ignore")
      }
      try Self.clone(source, to: folder)
      if self == .modifiedFile { try write("\(folder)/README", "edited") }
      if self == .untrackedFile { try write("\(folder)/notes.txt") }
      if self == .skipWorktreeEdit || self == .assumeUnchangedEdit {
        try git(folder, "update-index", self == .skipWorktreeEdit ? "--skip-worktree" : "--assume-unchanged", "README")
        try write("\(folder)/README", "edited")
      }
      if self == .ignoredFile || self == .ignoredFolder {
        try write(self == .ignoredFile ? "\(folder)/.env" : "\(folder)/out/app.bin")
      }
      if self == .unpushedCommit {
        try write("\(folder)/README", "edited")
        try git(folder, "commit", "-qam", "local")
      }
    case .cloneOfTaggedSource:
      try git(source, "update-ref", "refs/tags/v1", "HEAD")
      try Self.clone(source, to: folder)
      try #require(try git(folder, "tag") == "v1")
    case .shallowClone:
      // git makes a full clone when the source has only one commit.
      try git(source, "commit", "-q", "--allow-empty", "-m", "second")
      try Self.clone("file://\(source)", to: folder, "--depth", "1")
      try #require(present("\(folder)/.git/shallow"))
    case .emptySubmodule, .populatedSubmodule:
      try makeCheckout("\(source)-lib")
      try Self.addSubmodule("\(source)-lib", to: source)
      try git(source, "commit", "-qm", "add vendored")
      if self == .emptySubmodule {
        try Self.clone(source, to: folder)
      } else {
        try Self.clone(source, to: folder, "--recurse-submodules")
      }
      try #require(present("\(folder)/vendored/README") == (self == .populatedSubmodule))
    case .leftoverModule, .leftoverModuleWithoutWork:
      try makeCheckout("\(source)-lib")
      try Self.clone(source, to: folder)
      try Self.addSubmodule("\(source)-lib", to: folder)
      if self == .leftoverModule {
        let module = "\(folder)/vendored"
        try git(module, "update-ref", "refs/keep/x", Self.unnamedCommit(in: module))
      }
      try git(folder, "rm", "-qrf", "vendored", ".gitmodules")
      try #require(try git(folder, "status", "--porcelain").isEmpty)
      try #require(present("\(folder)/.git/modules/vendored/HEAD"))
    case .localTag, .localAnnotatedTag, .annotatedTagOnPushedCommit, .tagOnBlob, .branchWithoutLog, .customRef,
      .detachedHead, .headLog, .headLogOfPushedCommits, .branchLog, .origHead, .localFetchHead, .stash,
      .leftoverWorktreeHead, .missingHeadLog, .emptyHeadLog, .malformedHeadLog, .mergeInProgress, .cherryPickInProgress,
      .rebaseInProgress, .bisectInProgress:
      try Self.clone(source, to: folder)
      try addWork(to: folder)
      try #require(try git(folder, "status", "--porcelain", "--ignored").isEmpty)
    case .noRemote:
      try makeCheckout(folder)
    case .brokenGitFile:
      try write("\(folder)/.git", "not a gitdir")
      try write("\(folder)/work.txt")
    case .emptyGitFolder:
      try FileManager.default.createDirectory(atPath: "\(folder)/.git", withIntermediateDirectories: true)
      try write("\(folder)/work.txt")
    }
  }

  /// Changes only .git in a clean clone.
  private func addWork(to folder: String) throws {
    let gitFolder = "\(folder)/.git"
    let pushed = try git(folder, "rev-parse", "HEAD")
    switch self {
    case .localTag: try git(folder, "update-ref", "refs/tags/x", Self.unnamedCommit(in: folder))
    case .localAnnotatedTag:
      try git(folder, "tag", "--no-sign", "-a", "-m", "x", "x", Self.unnamedCommit(in: folder))
    case .annotatedTagOnPushedCommit: try git(folder, "tag", "--no-sign", "-a", "-m", "x", "x", "HEAD")
    case .tagOnBlob:
      try git(folder, "update-ref", "refs/tags/x", git(folder, "hash-object", "-w", "\(gitFolder)/config"))
    case .branchWithoutLog:
      let commit = try Self.unnamedCommit(in: folder)
      try git(folder, "-c", "core.logAllRefUpdates=false", "update-ref", "refs/heads/side", commit)
      try #require(!present("\(gitFolder)/logs/refs/heads/side"))
    case .customRef: try git(folder, "update-ref", "refs/keep/x", Self.unnamedCommit(in: folder))
    case .detachedHead:
      // Every git command that moves HEAD also writes its log.
      try write("\(gitFolder)/HEAD", Self.unnamedCommit(in: folder) + "\n")
    case .headLog: try Self.logInHEAD(Self.unnamedCommit(in: folder), in: folder)
    case .headLogOfPushedCommits: try Self.logInHEAD(pushed, in: folder)
    case .branchLog:
      try git(folder, "update-ref", "-m", "x", "refs/heads/side", Self.unnamedCommit(in: folder))
      try git(folder, "update-ref", "-m", "x", "refs/heads/side", pushed)
    case .origHead: try git(folder, "update-ref", "ORIG_HEAD", Self.unnamedCommit(in: folder))
    case .localFetchHead: try git(folder, "fetch", "-q", ".", Self.unnamedCommit(in: folder))
    case .stash:
      try write("\(folder)/README", "edited")
      try git(folder, "stash", "-q")
    case .leftoverWorktreeHead:
      let worktree = "\(folder)-worktree"
      try git(folder, "worktree", "add", "-q", "--detach", worktree, Self.unnamedCommit(in: folder))
      try FileManager.default.removeItem(atPath: worktree)
    case .missingHeadLog: try FileManager.default.removeItem(atPath: "\(gitFolder)/logs/HEAD")
    case .emptyHeadLog: try write("\(gitFolder)/logs/HEAD", "")
    case .malformedHeadLog:
      let log = try String(contentsOfFile: "\(gitFolder)/logs/HEAD", encoding: .utf8)
      try write("\(gitFolder)/logs/HEAD", log + "not a log entry\n")
    case .mergeInProgress: try write("\(gitFolder)/MERGE_HEAD", pushed + "\n")
    case .cherryPickInProgress: try write("\(gitFolder)/CHERRY_PICK_HEAD", pushed + "\n")
    case .rebaseInProgress:
      try git(folder, "-c", "sequence.editor=echo break >", "rebase", "-q", "-i", "HEAD")
      try #require(present("\(gitFolder)/rebase-merge"))
    case .bisectInProgress: try git(folder, "bisect", "start")
    default: Issue.record("\(self) adds no work")
    }
  }
}

@Suite struct ReclaimDeleteSetTests {
  /// git lists the ignored `build/` as one path, whatever it holds.
  @Test(arguments: NestedCheckout.allCases)
  func aPathHoldingACheckoutWithWorkIsKept(_ nested: NestedCheckout) throws {
    let f = try Fixture()
    let source = "\(f.home.path)/source"
    try makeCheckout(source)
    try nested.make(at: "\(f.cwd)/build/dep", source: source)
    try write("\(f.cwd)/node_modules/left-pad/index.js")

    let plan = f.folderPlan()

    #expect(plan.deletes.contains("build/") == nested.deleted, Comment(rawValue: "\(plan.checks)"))
    #expect(plan.keeps.contains("build/") == !nested.deleted)
    #expect(plan.deletes.contains("node_modules/"))
  }

  @Test func refusesWhenEveryRebuildablePathHoldsWork() throws {
    let f = try Fixture()
    try NestedCheckout.noRemote.make(at: "\(f.cwd)/build/dep", source: "")

    #expect(f.refusal(f.folderPlan(), of: "rebuildable files")?.contains("no remote has") == true)
  }

  /// Each row is the remotes, the repository whose entry applies, and whether that entry's keep rule keeps `build/`.
  @Test(
    arguments: [
      (["origin": "acme/widgets"], "acme/widgets", false),
      (["origin": "alice/widgets", "upstream": "acme/widgets"], "alice/widgets", true),
      (["upstream": "acme/widgets"], nil, false),
    ] as [([String: String], String?, Bool)])
  func readsTheEntryOfTheOriginRemote(_ remotes: [String: String], _ repository: String?, _ keepsBuild: Bool) throws {
    let f = try Fixture(repos: [
      "acme/widgets": ["restore": "true"], "alice/widgets": ["restore": "true", "keep": ["build"]],
    ])
    try git(f.cwd, "remote", "remove", "origin")
    for (name, repo) in remotes { try git(f.cwd, "remote", "add", name, "https://github.com/\(repo).git") }
    try write("\(f.cwd)/build/local-settings")
    try write("\(f.cwd)/node_modules/left-pad/index.js")

    let plan = f.folderPlan()

    #expect(plan.repository == repository)
    #expect((f.refusal(plan, of: "restore command") == nil) == (repository != nil))
    #expect(plan.keeps.contains("build/") == keepsBuild)
    #expect(plan.deletes.contains("build/") == !keepsBuild)
  }

  /// sbd started with no keep rule for `build`. The first edit adds one, and the second leaves config.json invalid.
  @Test(arguments: [false, true])
  func refusesWhileConfigDoesNotDecode(_ invalid: Bool) throws {
    let f = try Fixture()
    try write("\(f.cwd)/build/local-export")
    try write("\(f.cwd)/node_modules/left-pad/index.js")
    try f.writeConfig(reclaim: ["keep": ["build"], "repos": ["acme/widgets": ["restore": "true"]]])
    #expect(f.folderPlan().keeps == ["build/"])
    if invalid { try "{ not json".write(toFile: f.home.config, atomically: true, encoding: .utf8) }

    let plan = f.folderPlan()

    #expect((f.refusal(plan, of: "settings") != nil) == invalid)
    #expect((plan.refusal != nil) == invalid)
    #expect(plan.deletes == (invalid ? [] : ["node_modules/"]))
  }

  /// Each row is a `reclaim` section and the field that the gate names, or nil for a section that sbd reads whole.
  @Test(
    arguments: [
      (["keep": ["build"], "repos": ["acme/widgets": ["restore": "true", "keep": ["dist"]]]], nil),
      (["keep": "build", "repos": ["acme/widgets": ["restore": "true"]]], "reclaim.keep"),
      (["keep": ["build", 3], "repos": ["acme/widgets": ["restore": "true"]]], "reclaim.keep"),
      (["keep": .null, "repos": ["acme/widgets": ["restore": "true"]]], "reclaim.keep"),
      (["repos": ["acme/widgets": ["restore": "true", "keep": "build"]]], "reclaim.repos.acme/widgets.keep"),
      (["repos": ["acme/widgets": ["restore": "true", "keep": ["build", 3]]]], "reclaim.repos.acme/widgets.keep"),
      (
        ["repos": ["acme/widgets": ["restore": "true", "rebuildable": "node_modules"]]],
        "reclaim.repos.acme/widgets.rebuildable"
      ),
      (["repos": ["acme/widgets": ["restore": "true"], "other/repo": "x"]], "reclaim.repos.other/repo"),
      (["repos": ["acme/widgets": ["restore": "true"], "other/repo": ["keep": 1]]], "reclaim.repos.other/repo.keep"),
      (["repos": "acme/widgets"], "reclaim.repos"),
      (
        ["maxConcurrentRestores": "two", "repos": ["acme/widgets": ["restore": "true"]]],
        "reclaim.maxConcurrentRestores"
      ),
      ("build", "reclaim"),
    ] as [(JSON, String?)])
  func refusesWhileAReclaimSettingIsUnread(_ section: JSON, _ unread: String?) throws {
    let f = try Fixture()
    try write("\(f.cwd)/build/local-export")
    try write("\(f.cwd)/node_modules/left-pad/index.js")
    try f.writeConfig(reclaim: section)

    let plan = f.folderPlan()

    #expect(f.refusal(plan, of: "settings")?.contains(unread ?? "") == unread.map { _ in true })
    #expect(plan.deletes == (unread == nil ? ["node_modules/"] : []))
    #expect(present("\(f.cwd)/build/local-export"))
  }

  @Test(arguments: [nil, "no", "normal", "all"] as [String?])
  func listsIgnoredPathsWhateverShowUntrackedFilesSays(_ setting: String?) throws {
    let f = try Fixture()
    if let setting { try git(f.cwd, "config", "status.showUntrackedFiles", setting) }
    try write("\(f.cwd)/build/out.o")

    let listed = try f.service.readStatus(f.cwd, listingIgnored: true, at: f.service.mac)
    let plain = try f.service.readStatus(f.cwd, listingIgnored: false, at: f.service.mac)

    #expect(listed.ignored == ["build/"])
    #expect(listed.changed == 0)
    #expect(plain.ignored.isEmpty)
  }

  @Test(arguments: OtherFolder.allCases)
  func refusesASessionWhoseFolderOrAFolderInsideItAnotherSessionRunsIn(_ folder: OtherFolder) throws {
    let f = try Fixture()
    var other = Session(
      id: "other", name: "second", cwd: try folder.make(for: f), claudeSessionId: "c-other", created: 6)
    other.host = folder.host

    let checks = f.service.queue.sync {
      f.service.entries["other"] = Service.Entry(session: other)
      return f.service.reclaimChecks(f.service.entries[f.id]!)
    }

    #expect((checks.first { $0.name == "not shared" }?.refusal != nil) == folder.conflicts)
  }

  /// Each row is the other session's reclaim state, the second session's folder, and whether sbd refuses.
  @Test(
    arguments: [.reclaimed, .reclaiming, .restoring, .failed].map { ($0, OtherFolder.same, true) }
      + OtherFolder.allCases.map { (.reclaimed, $0, $0.conflicts) } + [(nil, .same, false), (nil, .subfolder, false)]
      as [(Reclaim.State?, OtherFolder, Bool)])
  func refusesToStartInAFolderThatAnotherSessionsReclaimHolds(
    _ state: Reclaim.State?, _ where: OtherFolder, _ refuses: Bool
  ) throws {
    let f = try Fixture()
    if let state { try f.record(reclaimRecord(state)) }
    let folder = try `where`.make(for: f)
    var second = Session(id: "second", name: "second", cwd: folder, claudeSessionId: "c-second", created: 6)
    second.host = `where`.host

    let (existing, created, imported) = f.service.queue.sync { [second] in
      let created = Result {
        try f.service.create(NewSession(path: folder, name: "third"), (cwd: folder, branch: nil, repo: nil))
      }
      f.service.entries["second"] = Service.Entry(session: second)
      return (
        Result { try f.service.requireStartable("second") }, created,
        f.service.reclaimedFolderRefusal(folder: folder, site: second.siteKey)
      )
    }

    for result in [existing.map { _ in "" }, created.map { _ in "" }] where `where`.host == nil {
      var message = ""
      if case .failure(let error) = result { message = "\(error)" }
      #expect(message.contains("sb restore \(f.id)") == refuses, Comment(rawValue: message))
    }
    #expect((imported?.description.contains("sb restore \(f.id)") == true) == refuses)
    if `where`.host == nil {
      #expect(f.service.queue.sync { f.service.entries.values.contains { $0.session.name == "third" } } == !refuses)
    }
  }

  /// Each row is the pane process's command line, its live children, and the shell that tmux starts.
  @Test(
    arguments: [
      ("-zsh", 0, "/bin/zsh", true),
      ("-sh", 0, "/bin/sh", true),
      ("-zsh", 1, "/bin/zsh", false),
      ("watchexec -w . make", 0, "/bin/zsh", false),
      ("zsh watch.zsh", 0, "/bin/zsh", false),
      ("zsh", 0, "/bin/zsh", false),
      (nil, 0, "/bin/zsh", false),
    ] as [(String?, Int, String, Bool)])
  func onlyTheLoginShellAtItsPromptIsIdle(_ command: String?, _ children: Int, _ shell: String, _ idle: Bool) {
    let shells = Service.loginShellNames(listed: "# shells\n/bin/bash\n/bin/zsh\n\n", configured: shell)
    #expect(Service.isIdleShell(command: command, liveChildren: children, shells: shells) == idle)
  }

  @Test(arguments: [false, true])
  func theEstimateIsUnknownWhenDuCannotReadAllOfAPath(_ unreadable: Bool) throws {
    let f = try Fixture()
    try write("\(f.cwd)/node_modules/left-pad/index.js")
    try write("\(f.cwd)/build/cache/big.bin")
    let locked = "\(f.cwd)/build/cache"
    if unreadable { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked) }
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
    var plan = ReclaimPlan(session: f.session, checkedAt: 0)
    plan.deletes = ["node_modules/", "build/"]

    #expect((f.service.estimatedBytes(plan) == nil) == unreadable)
  }
}

@Suite struct ReclaimMoveTests {
  enum Parent: String, CaseIterable { case folder, linkOutside, missing }

  @Test(arguments: Parent.allCases)
  func deletesInPlaceOnlyInsideTheWorktree(_ parent: Parent) throws {
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let cwd = "\(root)/worktree"
    let shared = "\(root)/shared/node_modules/pkg.js"
    try write(shared)
    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    switch parent {
    case .folder: try write("\(cwd)/web/node_modules/pkg.js")
    case .linkOutside:
      try FileManager.default.createSymbolicLink(atPath: "\(cwd)/web", withDestinationPath: "\(root)/shared")
    case .missing: break
    }

    let deleted = Service.deleteInPlace("\(cwd)/web/node_modules", inside: cwd)

    #expect(deleted == (parent == .folder ? .deleted : .refused))
    #expect(!present("\(cwd)/web/node_modules") || parent == .linkOutside)
    #expect(present(shared))
  }

  /// Each row is which of `web/node_modules/` and `node_modules/` sbd can't move, and whether a restart resumed the
  /// moves.
  @Test(
    arguments: [
      ([], false, 2, Reclaim.State.reclaimed),
      (["web"], false, 1, .reclaimed),
      (["web", "."], false, 0, nil),
      (["web", "."], true, 0, .reclaimed),
    ] as [([String], Bool, Int, Reclaim.State?)])
  func recordsOnlyThePathsItMoved(_ locked: [String], _ resumed: Bool, _ moved: Int, _ state: Reclaim.State?) throws {
    let f = try Fixture()
    try write("\(f.cwd)/web/node_modules/pkg.js")
    try write("\(f.cwd)/node_modules/pkg.js")
    let paths = ["web/node_modules/", "node_modules/"]
    try f.record(reclaimRecord(.reclaiming, paths: paths))
    for folder in locked {
      try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: "\(f.cwd)/\(folder)")
    }
    defer {
      for folder in locked {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(f.cwd)/\(folder)")
      }
    }

    let taken = f.service.moveReclaimed(f.id, cwd: f.cwd, paths: paths, resumed: resumed)

    #expect(taken.moved.count == moved)
    #expect(taken.pending.isEmpty)
    #expect(f.reclaim?.state == state)
    let events = try f.stored { try $0.events(session: f.id) }.filter { $0.kind == "reclaimed" }
    #expect(events.compactMap { $0.data["paths"]?.int } == (state == nil ? [] : [moved]))
  }

  /// The trash is on another volume, so the paths are deleted in place. A delete that fails partway leaves the
  /// reclaim recorded, because part of the folder is gone and the restore must run.
  @Test(arguments: [false, true])
  func aFailedDeleteInPlaceKeepsTheReclaim(_ lockedInside: Bool) throws {
    var config = Fixture.baseConfig
    config["testClock"] = true
    config["testTrashOtherVolume"] = true
    let f = try Fixture(config: config)
    try write("\(f.cwd)/node_modules/a/one.js")
    try write("\(f.cwd)/node_modules/z/two.js")
    let locked = "\(f.cwd)/node_modules/z"
    if lockedInside { try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked) }
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
    try f.record(reclaimRecord(.reclaiming, paths: ["node_modules/"]))

    let taken = f.service.moveReclaimed(f.id, cwd: f.cwd, paths: ["node_modules/"])
    #expect(taken.moved.isEmpty)
    #expect(taken.pending == ["node_modules/"])

    try #require(waitUntil(seconds: 30) { f.reclaim?.state == .reclaimed })
    #expect(present("\(f.cwd)/node_modules") == lockedInside)
    let events = try f.stored { try $0.events(session: f.id) }.filter { $0.kind == "reclaimed" }
    #expect(events.compactMap { $0.data["paths"]?.int } == [lockedInside ? 0 : 1])
  }

  /// Each row is the pause, a held message, and a recorded request to start claude.
  @Test(
    arguments: [
      (false, true, false, Reclaim.State.restoring),
      (false, false, true, .restoring),
      (false, false, false, .reclaimed),
      (true, true, false, .reclaimed),
      (true, false, true, .reclaimed),
    ] as [(Bool, Bool, Bool, Reclaim.State)])
  func theEndOfTheMovesRestoresOnlyAnUnpausedSessionThatWasAsked(
    _ paused: Bool, _ pending: Bool, _ asked: Bool, _ state: Reclaim.State
  ) throws {
    let f = try Fixture()
    try write("\(f.cwd)/node_modules/pkg.js")
    f.fillRestoreSlot()
    try f.record(
      reclaimRecord(.reclaiming, paths: ["node_modules/"], launch: asked ? .resume : nil),
      pause: paused ? Pause(by: .you, since: 1) : nil, pending: pending)

    f.service.moveReclaimed(f.id, cwd: f.cwd, paths: ["node_modules/"])

    #expect(f.reclaim?.state == state)
  }

  @Test(
    arguments: [
      (false, true, false, Reclaim.State.restoring),
      (false, false, true, .restoring),
      (false, false, false, .reclaimed),
      (true, true, false, .reclaimed),
    ] as [(Bool, Bool, Bool, Reclaim.State)])
  func aRestartRestoresAReclaimedSessionThatWasAsked(
    _ paused: Bool, _ pending: Bool, _ asked: Bool, _ state: Reclaim.State
  ) throws {
    let f = try Fixture()
    f.fillRestoreSlot()
    try f.record(
      reclaimRecord(.reclaimed, launch: asked ? .resume : nil), pause: paused ? Pause(by: .you, since: 1) : nil,
      pending: pending)

    f.service.queue.sync { f.service.recoverReclaims() }

    #expect(f.reclaim?.state == state)
    #expect(f.reclaim?.launch == (asked ? .resume : nil))
  }

  @Test func aRequestToStartClaudeIsSavedWithTheReclaim() throws {
    let f = try Fixture()
    f.fillRestoreSlot()
    try f.record(reclaimRecord(.reclaimed))

    f.service.queue.sync { f.service.holdForRestore(f.id, trigger: .resume) }

    let stored = try #require(try f.stored { try $0.sessions() }.first { $0.id == f.id }?.reclaim)
    #expect(stored.launch == .resume)
    #expect(stored.waitsForSlot)
  }

  /// What became of the saved `build/` while sbd was down.
  enum Change: String, CaseIterable { case none, tracked, keptByConfig, configInvalid, folderInUse }

  @Test(arguments: Change.allCases)
  func aRestartMovesOnlyThePathsThatTheGateWouldStillDelete(_ change: Change) throws {
    let f = try Fixture()
    try write("\(f.cwd)/build/src.c", "int main;")
    try write("\(f.cwd)/node_modules/pkg.js")
    try f.record(reclaimRecord(.reclaiming, paths: ["build/", "node_modules/"]))
    var user: Process?
    defer { user?.terminate() }
    switch change {
    case .none: break
    case .tracked:
      try "node_modules\n".write(toFile: "\(f.cwd)/.git/info/exclude", atomically: true, encoding: .utf8)
      try git(f.cwd, "add", "build/src.c")
      try git(f.cwd, "commit", "-qm", "track build")
      try write("\(f.cwd)/build/src.c", "int main; // edited")
    case .keptByConfig:
      try f.writeConfig(reclaim: ["keep": ["build"], "repos": ["acme/widgets": ["restore": "true"]]])
    case .configInvalid:
      try "{ not json".write(toFile: f.home.config, atomically: true, encoding: .utf8)
    case .folderInUse:
      let p = Process()
      p.executableURL = URL(fileURLWithPath: "/bin/sleep")
      p.arguments = ["600"]
      p.currentDirectoryURL = URL(fileURLWithPath: "\(f.cwd)/build")
      try p.run()
      user = p
    }

    f.service.resumeReclaim(f.session, saved: ["build/", "node_modules/"])

    #expect(f.reclaim?.state == .reclaimed)
    #expect(present("\(f.cwd)/build/src.c") == (change != .none))
    #expect(present("\(f.cwd)/node_modules") == (change == .configInvalid || change == .folderInUse))
  }

  /// A git command that uses the session's folder, and who started it.
  enum GitUser: String, CaseIterable { case sbdBriefly, sbdWhileWorkAppears, sbdPastTheTimeout, anotherProgram }

  /// sbd reads each worktree's HEAD when it starts, which is when it finishes the moves. git runs in the folder until
  /// its stdin closes. The shell isn't sbd's git, so a wait for the shell's git would last the whole timeout.
  /// A checkout with a commit that no remote has can appear during the wait, and then the path stays.
  @Test(arguments: GitUser.allCases)
  func aRestartWaitsOnlyForSbdsOwnGit(_ user: GitUser) throws {
    let timeout: Double = user == .sbdPastTheTimeout ? 0.5 : 60
    let f = try Fixture(config: Fixture.baseConfig.merging(["gitTimeoutSeconds": .number(timeout)]) { $1 })
    try write("\(f.cwd)/node_modules/pkg.js")
    try f.record(reclaimRecord(.reclaiming, paths: ["node_modules/"]))
    let git = Process()
    let stdin = Pipe()
    let read = ["-C", f.cwd, "cat-file", "--batch"]
    git.executableURL = URL(fileURLWithPath: user == .anotherProgram ? "/bin/sh" : "/usr/bin/git")
    git.arguments = user == .anotherProgram ? ["-c", "/usr/bin/git \"$@\"; exit 0", "sh"] + read : read
    git.standardInput = stdin
    git.standardOutput = FileHandle.nullDevice
    try git.run()
    defer {
      try? stdin.fileHandleForWriting.close()
      git.waitUntilExit()
    }
    try #require(waitUntil(seconds: 20) { (try? f.service.mac.folderUsers(f.cwd))?.isEmpty == false })
    if user == .sbdBriefly || user == .sbdWhileWorkAppears {
      let dependency = "\(f.cwd)/node_modules/dep"
      DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
        if user == .sbdWhileWorkAppears { try? makeCheckout(dependency) }
        try? stdin.fileHandleForWriting.close()
      }
    }
    let start = ContinuousClock.now

    f.service.resumeReclaim(f.session, saved: ["node_modules/"])

    #expect(f.reclaim?.state == .reclaimed)
    #expect(present("\(f.cwd)/node_modules") == (user != .sbdBriefly))
    #expect(ContinuousClock.now - start < .seconds(50))
  }

  /// The session's shell runs a command with `exec` while sbd waits for its own git, so the command has the pid of the
  /// shell that was idle. With `losesPanes`, tmux can't list the panes from then on.
  @Test(arguments: [false, true])
  func aCommandThatReplacesTheShellDuringTheWaitKeepsTheFiles(_ losesPanes: Bool) throws {
    let bin = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: bin) }
    let (tmux, panes) = ("\(bin)/tmux", "\(bin)/panes")
    try write(
      tmux,
      """
      #!/bin/sh
      case " $* " in
      *" list-panes "*)
        if [ ! -f '\(panes)' ]; then echo "server exited unexpectedly" >&2; exit 1; fi
        cat '\(panes)'
        ;;
      esac
      exit 0

      """)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmux)
    try write(panes, "")
    let f = try Fixture(
      config: Fixture.baseConfig.merging(["tmux": .string(tmux), "gitTimeoutSeconds": 60]) { $1 })
    try write("\(f.cwd)/node_modules/pkg.js")
    try f.record(reclaimRecord(.reclaiming, paths: ["node_modules/"]))
    func start(_ program: String, _ arguments: [String]) throws -> (process: Process, stdin: FileHandle) {
      let (process, stdin) = (Process(), Pipe())
      process.executableURL = URL(fileURLWithPath: program)
      process.arguments = arguments
      process.currentDirectoryURL = URL(fileURLWithPath: f.cwd)
      process.standardInput = stdin
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      return (process, stdin.fileHandleForWriting)
    }
    let shell = try start("/bin/bash", ["-c", "exec -a -sh /bin/sh"])
    let git = try start("/usr/bin/git", ["cat-file", "--batch"])
    defer {
      try? git.stdin.close()
      try? shell.stdin.close()
      shell.process.terminate()
      git.process.waitUntilExit()
      shell.process.waitUntilExit()
    }
    let pid = Int(shell.process.processIdentifier)
    try write(panes, "\(f.id)-shell\t\(pid)\t0\t0\t1\tsh\n")
    let isIdle = waitUntil(seconds: 20) {
      guard let fresh = f.service.buildSnapshot() else { return false }
      return f.service.queue.sync {
        f.service.install(fresh)
        return f.service.idleShell(f.id) == pid
      }
    }
    try #require(isIdle)
    @Sendable func isReplaced() -> Bool {
      ProcessTable.readLocal().command(of: pid)?.hasPrefix("/bin/sleep") == true
    }
    let (shellInput, gitInput) = (shell.stdin, git.stdin)
    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
      if losesPanes { try? FileManager.default.removeItem(atPath: panes) }
      try? shellInput.write(contentsOf: Data("exec /bin/sleep 600\n".utf8))
      _ = waitUntil(seconds: 20, isReplaced)
      try? gitInput.close()
    }

    f.service.resumeReclaim(f.session, saved: ["node_modules/"])

    #expect(waitUntil(seconds: 20, isReplaced))
    #expect(present("\(f.cwd)/node_modules"))
  }

  /// The session's folder is gone, so claude can't start. Each row is the reclaim's state before the request.
  @Test(arguments: [Reclaim.State.reclaimed, .failed])
  func startWithoutRestoringKeepsTheReclaimWhenClaudeCannotStart(_ state: Reclaim.State) throws {
    let f = try Fixture()
    var record = reclaimRecord(state)
    record.failure = state == .failed ? "exited with status 1" : nil
    try f.record(record)
    try FileManager.default.removeItem(atPath: f.cwd)

    #expect(throws: (any Error).self) {
      try f.service.queue.sync { try f.service.restoreRequest(["session": .string(f.id), "skipCommand": true]) }
    }

    #expect(f.reclaim == record)
    #expect(try f.stored { try $0.events(session: f.id) }.filter { $0.kind == "restored" }.isEmpty)
  }
}

@Suite struct RestoreQueueTests {
  /// The restore waits for a slot. Each row is whether the session is paused when the slot frees, and whether a
  /// restart of sbd found the waiting restore.
  @Test(arguments: [(false, false), (true, false), (false, true), (true, true)])
  func aQueuedRestoreOfAPausedSessionDoesNotStart(_ paused: Bool, _ restarted: Bool) throws {
    let f = try Fixture(repos: ["acme/widgets": ["restore": "sleep 600"]])
    try f.record(reclaimRecord(.restoring, launch: .resume), pause: paused ? Pause(by: .you, since: 1) : nil)

    let (running, record) = f.service.queue.sync { () -> (Bool, Reclaim?) in
      if restarted {
        f.service.recoverReclaims()
      } else {
        f.service.restoreQueue.append(f.id)
        f.service.startQueuedRestores()
      }
      return (f.service.restoresInFlight.contains(f.id), f.service.entries[f.id]?.session.reclaim?.value)
    }
    defer {
      f.service.queue.sync { f.service.cancelRestore(of: f.id) }
      _ = waitUntil(seconds: 30) { f.service.queue.sync { !f.service.restoresInFlight.contains(f.id) } }
    }

    #expect(running == !paused)
    #expect(record?.state == (paused ? .reclaimed : .restoring))
    #expect(record?.launch == .resume)
    #expect(f.service.queue.sync { f.service.restoreQueue.isEmpty })
  }

  /// A session that stayed `restoring` with no command running would refuse every restore until sbd restarts.
  @Test func aRestoreWhoseStartCantBeSavedFails() throws {
    let f = try Fixture(repos: ["acme/widgets": ["restore": "sleep 600"]])
    try f.record(reclaimRecord(.restoring, launch: .resume))
    try refuseSessionSaves(f.home)

    f.service.queue.sync {
      f.service.restoreQueue.append(f.id)
      f.service.startQueuedRestores()
    }

    #expect(f.reclaim?.state == .failed)
    #expect(f.reclaim?.failure?.contains(refusedSave) == true, "\(String(describing: f.reclaim))")
    #expect(f.service.queue.sync { f.service.restoresInFlight.isEmpty })
  }

  /// The pause put the queued restore off. The resume starts it.
  @Test func theResumeStartsTheRestoreThatThePausePutOff() throws {
    let f = try Fixture(repos: ["acme/widgets": ["restore": "sleep 600"]])
    try f.record(reclaimRecord(.restoring, launch: .resume), pause: Pause(by: .you, since: 1))

    let running = try f.service.queue.sync { () -> Bool in
      f.service.restoreQueue.append(f.id)
      f.service.startQueuedRestores()
      try f.service.unpause(f.id, outcome: nil, message: nil, trigger: .resume, by: .you, from: nil)
      return f.service.restoresInFlight.contains(f.id)
    }
    defer {
      f.service.queue.sync { f.service.cancelRestore(of: f.id) }
      _ = waitUntil(seconds: 30) { f.service.queue.sync { !f.service.restoresInFlight.contains(f.id) } }
    }

    #expect(running)
    #expect(f.reclaim?.state == .restoring)
  }
}

@Suite struct ReclaimReplyTests {
  /// With the trash on another volume, sbd deletes the paths in place after it answers, and a delete can refuse.
  @Test(arguments: [false, true])
  func theReplyCountsOnlyThePathsThatAreGone(_ otherVolume: Bool) throws {
    var config = Fixture.baseConfig
    config["testClock"] = true
    if otherVolume { config["testTrashOtherVolume"] = true }
    let f = try Fixture(config: config)
    try write("\(f.cwd)/node_modules/left-pad/index.js")

    let reply = try f.service.reclaimRequest(["session": .string(f.id)])

    let gone = ["node_modules/"]
    #expect(reply["deletes"]?.array?.compactMap(\.string) == (otherVolume ? [] : gone))
    #expect(reply["pending"]?.array?.compactMap(\.string) == (otherVolume ? gone : []))
    try #require(waitUntil(seconds: 30) { f.reclaim?.state == .reclaimed })
    #expect(!present("\(f.cwd)/node_modules"))
  }
}

@Suite struct RestoreOrphanTests {
  /// Each row is whether the restore ran when sbd last exited, and what cancels it.
  @Test(arguments: [(true, false), (true, true), (false, false)])
  func aCancelOfAnOrphanedRestoreLeavesNoCancelBehind(_ orphan: Bool, _ viaRuns: Bool) throws {
    let f = try Fixture()
    var record = reclaimRecord(.restoring)
    record.restoreSince = 5
    record.restorePid = 2_000_000_000
    record.restoreStart = 7
    try f.record(record)

    let (cancelled, refusal) = f.service.queue.sync { () -> (Bool, Bool) in
      if orphan { f.service.recoverReclaims() } else { f.service.restoresInFlight.insert(f.id) }
      if viaRuns { f.service.cancelRuns(of: f.id) } else { f.service.cancelRestore(of: f.id) }
      return (
        f.service.cancelledRestores.withLock { $0.contains(f.id) }, f.service.orphanedRestoreRefusal(f.id) != nil
      )
    }

    #expect(cancelled == !orphan)
    #expect(refusal == orphan)
    guard orphan else { return }
    try #require(waitUntil(seconds: 30) { f.reclaim?.state == .failed })
    #expect(
      f.service.queue.sync { f.service.orphanedRestores.isEmpty && f.service.orphanedRestoreRefusal(f.id) == nil })
    #expect(f.service.cancelledRestores.withLock { $0.isEmpty })
  }

  private static func row(_ pid: Int, pgid: Int, start: Int64) -> ProcessRow {
    ProcessRow(pid: pid, ppid: 1, pgid: pgid, startTime: start)
  }

  /// The restore's leader was pid 500, started at 100. Each row is the process table and the pids that sbd may stop.
  @Test(
    arguments: [
      ([row(500, pgid: 500, start: 100), row(501, pgid: 500, start: 110)], [500, 501]),
      ([row(500, pgid: 500, start: 100), row(400, pgid: 500, start: 90)], [500]),
      ([row(500, pgid: 500, start: 300), row(501, pgid: 500, start: 310)], []),
      ([row(501, pgid: 500, start: 110), row(502, pgid: 500, start: 120)], []),
      ([row(600, pgid: 600, start: 100)], []),
    ] as [([ProcessRow], Set<Int>)])
  func stopsAGroupOnlyWhileItsRecordedLeaderRuns(_ rows: [ProcessRow], _ stopped: Set<Int>) {
    let members = Service.restoreGroup(pid: 500, start: 100, in: ProcessTable(nativeRows: rows))

    #expect(Set(members.keys) == stopped)
  }

  /// The record names the restore's process until sbd has stopped it, so a second restart finds the orphan again.
  @Test func aRestartKeepsTheRestoresPidUntilItHasStoppedTheOrphan() throws {
    let f = try Fixture()
    var record = reclaimRecord(.restoring)
    record.restoreSince = 5
    record.restorePid = 2_000_000_000
    record.restoreStart = 7
    try f.record(record)

    let atRecovery = f.service.queue.sync { () -> Reclaim? in
      f.service.recoverReclaims()
      return f.service.entries[f.id]?.session.reclaim?.value
    }

    #expect(atRecovery == record)
    try #require(waitUntil(seconds: 30) { f.reclaim?.state == .failed })
    #expect(f.reclaim?.restorePid == nil)
    #expect(f.service.queue.sync { f.service.restoresInFlight.isEmpty })
  }
}
