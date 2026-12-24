import Foundation
import SwitchboardCore
import Testing

/// The gate files that hold sbd while it removes the worktree of a session that was marked Done. sbd handles one
/// session at a time, so a held gate holds every later session too.
enum DoneGate {
  /// Before the first check of a due session. The record is `waiting`, and claude still runs. sbd also reaches it
  /// after a restart, once the recovery is done.
  static let check = "hold-done-worktree"
  /// After the second check, once `worktree-head` is stored. The panes are closed, the record is `waiting`, and the
  /// folder is at `cwd`.
  static let rename = "hold-done-worktree-rename"
  /// After the rename and before the checks at the new path. The record is `movingAside`.
  static let aside = "hold-done-worktree-aside"
  /// After sbd stored `releasing` and before git drops its record of the worktree.
  static let releasing = "hold-done-worktree-releasing"
  /// After git dropped its record of the worktree and before sbd stores `removed`.
  static let dropped = "hold-done-worktree-dropped"
  /// At the start of sbd, before the recovery looks at any folder that an earlier sbd set aside.
  static let recovery = "hold-done-worktree-recovery"
  /// Holds nothing. While it exists, each look at the processes before the stop takes 0.6 s longer.
  static let slowLook = "slow-done-worktree-look"

  /// The gates between the moves of a user's files. Each one is after the nth move, and `n` counts the file in git's
  /// folder too. The folder is set aside during `save` and `rollback`.
  ///
  /// `save` moves a file out of the worktree. The record is `movingAside`.
  static func save(_ n: Int) -> String { "hold-done-worktree-save-\(n)" }
  /// `rollback` moves a saved file back into the folder that is set aside, after an error or a restart of sbd.
  static func rollback(_ n: Int) -> String { "hold-done-worktree-rollback-\(n)" }
  /// `putBack` moves a saved file into the worktree that a resume made again, before claude starts.
  static func putBack(_ n: Int) -> String { "hold-done-worktree-put-back-\(n)" }
}

/// The config.json key that makes sbd remove the worktree of a session that is marked Done.
let doneWorktreesOn: [String: JSON] = ["doneWorktrees": ["remove": true]]

/// The file that `pushedSession` commits.
let workFile = "work.txt"

/// Whether anything is at the path, a dangling symlink included.
func itemExists(at path: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: path)) != nil }

/// Starts a process outside the worktree that only has the folder open, and returns its pid.
func holdFolder(_ strays: Strays, _ folder: String) throws -> pid_t {
  try strays.spawn("/bin/sh", ["-c", "exec 3<\"$0\"; exec /bin/sleep 600", folder], cwd: "/")
  let pid = try #require(strays.spawned.last?.processIdentifier)
  try strays.sbd.waitFor("the process to run sleep") { runsSleep(pid) }
  return pid
}

/// What a move must keep of a file, a folder, or a symlink.
struct FileCopy: Equatable {
  var type: FileAttributeType
  var mode: Int
  var bytes: Data?
  var target: String?

  /// Nil when nothing is at the path. It reads only regular files, because a read of a pipe never ends.
  init?(at path: String) {
    let fm = FileManager.default
    guard let attributes = try? fm.attributesOfItem(atPath: path), let type = attributes[.type] as? FileAttributeType,
      let mode = attributes[.posixPermissions] as? Int
    else { return nil }
    self.type = type
    self.mode = mode
    bytes = type == .typeRegular ? fm.contents(atPath: path) : nil
    target = type == .typeSymbolicLink ? try? fm.destinationOfSymbolicLink(atPath: path) : nil
  }
}

/// The user's own files in a worktree, as they were before the removal: ignored files that no tool makes again, and
/// one file of a tool in git's folder of the worktree.
struct UserFiles {
  static let oddName = "two words\nand a line.local"
  /// The paths that git lists as ignored. sbd moves each one as a whole.
  static let listed = [
    ".env", ".notes", ".claude/settings.local.json", "config/app.local", "run.local", oddName, "outside",
  ]
  static let toolFile = "hogli-preflight-fetched"
  /// How many moves take every file out of the worktree, or back.
  static let moves = listed.count + 1

  /// Each listed path and each entry below it, by its path in the worktree.
  let copies: [String: FileCopy]
  let tool: FileCopy
  /// git's folder of the worktree before the removal.
  let gitFolder: String
  /// The folder outside the worktree that the symlink names.
  let outside: String
}

/// What a removal could change: every file of the worktree, git's records of the worktrees, and every ref.
struct WorktreeState: Equatable {
  var files: [String: FileCopy]
  var worktrees: String
  var refs: String
  var head: String
}

extension Instance {
  /// An sbd that removes the worktree of a session that is marked Done. `delay` is the seconds that it waits first.
  /// With a delay, no test runs long enough for the removal to start before the test moves the clock.
  static func removingDoneWorktrees(delay: Int = 0, config extra: [String: JSON] = [:]) throws -> Instance {
    let config = doneWorktreesOn.merging(["removalDelaySeconds": .number(Double(delay))]) { $1 }
    let sbd = try Instance(idleStopSeconds: 100_000, config: config.merging(extra) { $1 })
    // After a restart, sbd asks `claude agents` whether a turn runs.
    sbd.hold("list-status")
    return sbd
  }

  /// Makes the next start of sbd run `script` before each git command, with git's arguments in `$*`.
  func putBeforeGit(_ script: String) throws {
    let bin = "\(home.path)/test-git"
    try IntegrationSupport.writeScript("\(bin)/git", "\(script)\nexec /usr/bin/git \"$@\"")
    sbdEnvironment["PATH"] = "\(bin):" + (ProcessInfo.processInfo.environment["PATH"] ?? "")
  }

  // MARK: Repositories and sessions

  /// A checkout whose origin is the GitHub repository. Its remote-tracking main holds main, so sbd counts main as
  /// pushed without a network.
  func gitHubCheckout(_ repository: String) throws -> String {
    let name = (repository as NSString).lastPathComponent
    let repo = try makeRepo(name, origin: "https://github.com/\(repository).git")
    try git(repo, "update-ref", "refs/remotes/origin/main", "main")
    return repo
  }

  /// A session in a worktree that sbd made, with one pushed commit of `workFile`. Nothing keeps sbd from removing it.
  func pushedSession(_ repo: String, branch: String = "haacked/feature") throws -> SessionSummary {
    let s = try worktreeSession(repo, branch: branch)
    try commit(s.cwd, workFile)
    try push(s)
    _ = try waitForClaudePid(s.id)
    return s
  }

  func push(_ s: SessionSummary) throws { try git(s.cwd, "push", "-q", "--force-with-lease", "origin", "HEAD") }

  func tip(_ s: SessionSummary) throws -> String { try git(s.cwd, "rev-parse", "HEAD") }

  /// The worktree's own folder inside the repository's git folder.
  func gitFolder(_ s: SessionSummary) throws -> String { try git(s.cwd, "rev-parse", "--absolute-git-dir") }

  /// Stops the session's claude and closes its shell pane, so no process of the session is left.
  func closePanes(_ id: String) throws {
    let terminals = try client.terminals(id)
    try stop(id)
    _ = try tmux("kill-session", "-t", "=\(terminals.shell)")
    try waitFor("\(id)'s shell to close") { try !paneExists(terminals, terminals.shell) }
  }

  func ignore(_ patterns: String..., in repo: String) throws {
    try (patterns.joined(separator: "\n") + "\n").write(
      toFile: "\(repo)/.git/info/exclude", atomically: true, encoding: .utf8)
  }

  /// Stops sbd, changes the stored session, and starts sbd again.
  func editStoredSession(_ id: String, _ change: (inout Session) -> Void) throws {
    stopSbd()
    let store = try Store(path: home.database)
    var session = try #require(try store.sessions().first { $0.id == id })
    change(&session)
    try store.save(session)
    try startSbd()
  }

  /// The commit of the session's last `worktree-head` event.
  func storedHead(_ id: String) throws -> String? {
    try events(id, kind: WorktreeHead.event).last?.data["commit"]?.string
  }

  // MARK: The record

  /// The `doneWorktree` record of `sb get --json`, or nil when the session has none.
  func doneWorktree(_ id: String) throws -> JSON? {
    let record = try summaryJSON(id)["doneWorktree"]
    return record == .null ? nil : record
  }

  func doneWorktreeState(_ id: String) throws -> String? { try doneWorktree(id)?["state"]?.string }

  /// A wait for `removed` fails as soon as sbd keeps the worktree, and the error has the reason.
  @discardableResult
  func waitForDoneWorktree(_ id: String, _ state: String, timeout: Double = 60) throws -> JSON {
    let record = try waitFor("\(id)'s worktree to be \(state)", timeout: timeout, fetch: { try doneWorktree(id) }) {
      $0["state"]?.string == state || (state == "removed" && $0["state"] == "kept")
    }
    guard record["state"]?.string == state else {
      throw TestError(description: "sbd kept the worktree of \(id): \(record["reason"]?.string ?? record.text)")
    }
    return record
  }

  /// Waits until the record says why sbd holds or kept the worktree, and the reason has one of the words.
  @discardableResult
  func waitForDoneWorktreeReason(_ id: String, _ words: String...) throws -> JSON {
    try waitFor("a reason with \(words)", timeout: 60, fetch: { try doneWorktree(id) }) { record in
      guard let reason = record["reason"]?.string else { return false }
      return words.contains(where: reason.contains)
    }
  }

  /// Waits until sbd is neither about to remove the worktree nor in the middle of it.
  func waitUntilDoneWorktreeSettles(_ id: String) throws {
    try waitFor("\(id)'s worktree to settle", timeout: 60) {
      try !["waiting", "movingAside", "releasing"].contains(doneWorktreeState(id))
    }
  }

  /// Where the worktree's folder is while sbd has it set aside.
  func asideFolder(_ id: String) -> String { "\(home.path)/done-worktrees/\(id)/worktree" }

  func waitUntilAside(_ s: SessionSummary) throws {
    try waitFor("\(s.id)'s folder to be set aside", timeout: 60) {
      itemExists(at: asideFolder(s.id)) && !itemExists(at: s.cwd)
    }
  }

  // MARK: The user's files

  /// The folder that holds everything sbd keeps for the session's worktree.
  func savedFolder(_ id: String) -> String { "\(home.path)/done-worktrees/\(id)" }

  /// Where the ignored files are while the worktree is gone, by their paths in the worktree.
  func savedFiles(_ id: String) -> String { "\(savedFolder(id))/files" }

  /// Where the tools' files from git's folder of the worktree are while the worktree is gone.
  func savedGitFiles(_ id: String) -> String { "\(savedFolder(id))/admin" }

  /// Puts every kind of file that the removal must save in the worktree. It pushes a commit first, so that `config`
  /// holds a tracked file too.
  func addUserFiles(_ repo: String, _ s: SessionSummary) throws -> UserFiles {
    try ignore(".env", ".notes", ".claude/settings.local.json", "*.local", "outside", "node_modules", in: repo)
    try FileManager.default.createDirectory(atPath: "\(s.cwd)/config", withIntermediateDirectories: false)
    try commit(s.cwd, "config/tracked.txt")
    try push(s)
    let outside = "\(home.path)/outside"
    try write("not in the worktree", to: "\(outside)/theirs.txt")
    let files: [(path: String, mode: Int)] = [
      (".env", 0o600), (".notes/plan.md", 0o644), (".notes/private/key", 0o400),
      (".claude/settings.local.json", 0o640), ("config/app.local", 0o644), ("run.local", 0o755),
      (UserFiles.oddName, 0o644),
    ]
    for (path, mode) in files {
      try write("mine: \(path)", to: "\(s.cwd)/\(path)")
      try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: "\(s.cwd)/\(path)")
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: "\(s.cwd)/.notes/private")
    try FileManager.default.createSymbolicLink(atPath: "\(s.cwd)/outside", withDestinationPath: outside)
    let gitFolder = try gitFolder(s)
    try write("mine: the tool", to: "\(gitFolder)/\(UserFiles.toolFile)")
    var copies: [String: FileCopy] = [:]
    for path in UserFiles.listed + [".notes/plan.md", ".notes/private", ".notes/private/key"] {
      let copy = try #require(FileCopy(at: "\(s.cwd)/\(path)"))
      copies[path] = copy
    }
    return UserFiles(
      copies: copies, tool: try #require(FileCopy(at: "\(gitFolder)/\(UserFiles.toolFile)")), gitFolder: gitFolder,
      outside: outside)
  }

  /// The paths of `UserFiles.listed`, and the tool's file, that are saved now.
  func savedPaths(_ id: String) -> [String] {
    UserFiles.listed.filter { itemExists(at: "\(savedFiles(id))/\($0)") }
      + [UserFiles.toolFile].filter { itemExists(at: "\(savedGitFiles(id))/\($0)") }
  }

  /// Every saved entry besides folders, by its path in the session's saved folder. It leaves out the worktree that is
  /// set aside, which sbd deletes only after the record says `removed`.
  func leftInSavedFolder(_ id: String) -> [String] {
    let folder = savedFolder(id)
    let paths = (try? FileManager.default.subpathsOfDirectory(atPath: folder)) ?? []
    return paths.filter { !$0.hasPrefix("worktree") && FileCopy(at: "\(folder)/\($0)")?.type != .typeDirectory }
      .sorted()
  }

  /// Waits until exactly `count` paths are saved. The gate after a move keeps the count.
  func waitForSavedPaths(_ id: String, _ count: Int) throws {
    try waitFor("\(count) saved paths of \(id)", timeout: 60) {
      if try doneWorktreeState(id) == "kept" {
        throw TestError(description: "sbd kept the worktree of \(id): \(try doneWorktree(id)?.text ?? "")")
      }
      return savedPaths(id).count == count
    }
  }

  /// Expects each file at exactly one of its possible places, with the bytes, the mode, and the target that it had.
  func expectEachFileOnce(
    _ files: UserFiles, _ s: SessionSummary, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    func expect(_ name: String, _ copy: FileCopy, at places: [String]) {
      let found = places.filter(itemExists)
      #expect(found.count == 1, "\(name) is at \(found)", sourceLocation: sourceLocation)
      for place in found { #expect(FileCopy(at: place) == copy, "\(place)", sourceLocation: sourceLocation) }
    }
    for (path, copy) in files.copies.sorted(by: { $0.key < $1.key }) {
      expect(path, copy, at: [s.cwd, asideFolder(s.id), savedFiles(s.id)].map { "\($0)/\(path)" })
    }
    expect(
      UserFiles.toolFile, files.tool, at: [files.gitFolder, savedGitFiles(s.id)].map { "\($0)/\(UserFiles.toolFile)" })
    #expect(
      FileCopy(at: "\(files.outside)/theirs.txt")?.bytes == Data("not in the worktree".utf8),
      sourceLocation: sourceLocation)
  }

  /// Expects every file at its place in the worktree at `cwd`, and nothing saved.
  func expectFilesInPlace(
    _ files: UserFiles, _ s: SessionSummary, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    for (path, copy) in files.copies.sorted(by: { $0.key < $1.key }) {
      #expect(FileCopy(at: "\(s.cwd)/\(path)") == copy, "\(path)", sourceLocation: sourceLocation)
    }
    let gitFolder = (try? gitFolder(s)) ?? ""
    #expect(
      FileCopy(at: "\(gitFolder)/\(UserFiles.toolFile)") == files.tool, "\(gitFolder)", sourceLocation: sourceLocation)
    #expect(leftInSavedFolder(s.id).isEmpty, sourceLocation: sourceLocation)
  }

  /// Expects every file in the saved folder.
  func expectFilesSaved(
    _ files: UserFiles, _ s: SessionSummary, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    expectEachFileOnce(files, s, sourceLocation: sourceLocation)
    #expect(savedPaths(s.id).count == UserFiles.moves, "\(savedPaths(s.id))", sourceLocation: sourceLocation)
  }

  // MARK: What stays and what goes

  func worktreeState(_ repo: String, _ s: SessionSummary) throws -> WorktreeState {
    let fm = FileManager.default
    let folder = real(s.cwd)
    var files: [String: FileCopy] = [:]
    for path in try fm.subpathsOfDirectory(atPath: folder) { files[path] = FileCopy(at: "\(folder)/\(path)") }
    return WorktreeState(
      files: files, worktrees: try git(repo, "worktree", "list", "--porcelain"), refs: try git(repo, "for-each-ref"),
      head: try git(s.cwd, "rev-parse", "HEAD"))
  }

  /// The number that the file system gives the folder. A rename keeps it, and a folder that a resume makes again has
  /// another one.
  func folderNumber(_ path: String) throws -> Int {
    try #require(try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int)
  }

  /// Marks the session Done and expects sbd to keep its worktree, to leave claude running, and to store a reason that
  /// holds one of `words`. With `fix`, it then repairs the one condition, marks the session Done again, and expects
  /// the removal, which shows that nothing else kept the worktree.
  func expectDoneKeeps(
    _ repo: String, _ s: SessionSummary, because words: [String], fix: (() throws -> Void)? = nil,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let claude = try waitForClaudePid(s.id)
    let before = try worktreeState(repo, s)
    try #require(before.files[".git"] != nil, sourceLocation: sourceLocation)

    try sb("done", s.id)

    let record = try waitForDoneWorktree(s.id, "kept")
    let reason = try #require(
      record["reason"]?.string, Comment(rawValue: record.text), sourceLocation: sourceLocation)
    #expect(words.contains(where: reason.contains), Comment(rawValue: reason), sourceLocation: sourceLocation)
    #expect(try worktreeState(repo, s) == before, sourceLocation: sourceLocation)
    #expect(!itemExists(at: asideFolder(s.id)), sourceLocation: sourceLocation)
    #expect(Processes.exists(claude), "sbd ended claude", sourceLocation: sourceLocation)
    #expect(try get(s.id).claudePid == claude, sourceLocation: sourceLocation)
    guard let fix else { return }
    try fix()
    try sb("done", s.id)
    try waitForDoneWorktree(s.id, "removed")
    #expect(!itemExists(at: s.cwd), sourceLocation: sourceLocation)
  }

  /// Waits for the removal, and expects that the folder and git's record of it are gone and that the session and its
  /// branch at `tip` stay. It returns the record.
  @discardableResult
  func expectDoneRemoved(
    _ repo: String, _ s: SessionSummary, at tip: String, sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> JSON {
    let record = try waitForDoneWorktree(s.id, "removed")
    // sbd stores `removed` before it deletes the folder and lets the session start again.
    try waitFor("sbd to delete the folder of \(s.id)", timeout: 60) { !itemExists(at: asideFolder(s.id)) }
    let branch = try #require(s.branch, sourceLocation: sourceLocation)
    #expect(!itemExists(at: s.cwd), sourceLocation: sourceLocation)
    #expect(try !listsWorktree(repo, s), sourceLocation: sourceLocation)
    #expect(try git(repo, "rev-parse", "refs/heads/\(branch)") == tip, sourceLocation: sourceLocation)
    #expect(try get(s.id).state == .done, sourceLocation: sourceLocation)
    return record
  }

  /// Resumes the session, and expects its folder back at `tip` on its branch with the same conversation.
  func expectResumeWorks(
    _ s: SessionSummary, at tip: String, sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let mark = try lastEventId(s.id)
    try sb("resume", s.id, "--message", "go on")
    try RecreateWorktreeTests().expectResumed(
      self, s, after: mark, on: try #require(s.branch), at: tip, sourceLocation: sourceLocation)
  }

  /// Marks another session Done and waits until its worktree is gone. sbd takes the due sessions in turn, so by then
  /// it has passed over every session that was due before.
  func passTheDoneQueue(_ repo: String, advancing ms: Int64 = 0) throws {
    let last = try worktreeSession(repo, branch: "haacked/last-in-line")
    try sb("done", last.id)
    if ms > 0 { try advanceClock(ms) }
    try waitForDoneWorktree(last.id, "removed")
  }
}

/// A Done session whose removal sbd holds at a gate.
struct HeldDoneWorktree {
  let sbd: Instance
  let repo: String
  let s: SessionSummary
  let tip: String
  /// The number of the worktree's folder before the removal.
  let folder: Int
  /// The user's files in the worktree, or nil when it has none.
  let files: UserFiles?

  /// Starts a removal and waits until sbd reaches `gate`, which is none of `check` and `recovery`.
  init(at gate: String, config: [String: JSON] = [:]) throws {
    try self.init(at: gate, saving: nil, config: config)
  }

  /// Starts a removal of a worktree that holds `UserFiles`, and waits until sbd made `count` moves out of it.
  init(afterSaving count: Int) throws { try self.init(at: DoneGate.save(count), saving: count) }

  /// Starts a removal of a worktree that holds `UserFiles`, and waits until sbd saved them all and reaches `gate`.
  init(withFilesAt gate: String) throws { try self.init(at: gate, saving: UserFiles.moves) }

  private init(at gate: String, saving count: Int?, config: [String: JSON] = [:]) throws {
    sbd = try Instance.removingDoneWorktrees(config: config)
    repo = try sbd.repoWithOrigin()
    s = try sbd.pushedSession(repo)
    files = try count == nil ? nil : sbd.addUserFiles(repo, s)
    if gate == DoneGate.rename { try Self.commitUnseen(sbd, s) }
    tip = try sbd.tip(s)
    folder = try sbd.folderNumber(s.cwd)
    sbd.hold(gate)
    try sbd.sb("done", s.id)
    if let count { try sbd.waitForSavedPaths(s.id, count) }
    switch gate {
    case _ where count.map(DoneGate.save) == gate: break
    case DoneGate.rename:
      // Only the removal reads this commit, and it stores the commit right before the gate.
      try sbd.waitFor("the removal to store the commit", timeout: 60) { try sbd.storedHead(s.id) == tip }
    case DoneGate.aside:
      try sbd.waitUntilAside(s)
    case DoneGate.releasing:
      try sbd.waitForDoneWorktree(s.id, "releasing")
      try #require(try sbd.listsWorktree(repo, s))
    default:
      try sbd.waitFor("git to drop the worktree", timeout: 60) { try !sbd.listsWorktree(repo, s) }
    }
  }

  /// Stops claude, then pushes a commit that no turn's end reads, so the stored `worktree-head` stays behind it.
  static func commitUnseen(_ sbd: Instance, _ s: SessionSummary) throws {
    try sbd.stop(s.id)
    try sbd.waitFor("claude's SessionEnd") { try !sbd.events(s.id, kind: "SessionEnd").isEmpty }
    let read = try sbd.tip(s)
    try sbd.waitFor("the read after claude's exit") { try sbd.storedHead(s.id) == read }
    try sbd.commit(s.cwd, "unseen.txt")
    try sbd.push(s)
    try #require(try sbd.storedHead(s.id) == read)
  }

  /// Waits until the worktree's own folder is back at `cwd`, and expects the session to resume in it.
  func expectBackAndResumes(sourceLocation: SourceLocation = #_sourceLocation) throws {
    try sbd.waitFor("the folder to be back at \(s.cwd)", timeout: 60) {
      itemExists(at: s.cwd) && !itemExists(at: sbd.asideFolder(s.id))
    }
    try sbd.waitUntilDoneWorktreeSettles(s.id)
    #expect(try sbd.doneWorktreeState(s.id) != "removed", sourceLocation: sourceLocation)
    try sbd.passTheDoneQueue(repo)
    try sbd.expectResumeWorks(s, at: tip, sourceLocation: sourceLocation)
    #expect(try sbd.folderNumber(s.cwd) == folder, "sbd removed the folder", sourceLocation: sourceLocation)
  }

  /// Kills sbd at the gate that it waits at, changes the stored session, and starts sbd again. A power loss can keep
  /// a rename and lose the state that sbd stored before it.
  func restart(from gate: String, storing change: (inout Session) -> Void) throws {
    try restart(from: gate) {
      let store = try Store(path: sbd.home.database)
      var session = try #require(try store.sessions().first { $0.id == s.id })
      change(&session)
      try store.save(session)
    }
  }

  /// Kills sbd at the gate that it waits at, runs `whileDown`, and starts sbd again. With `holding`, the new sbd waits
  /// at that gate.
  func restart(from gate: String, holding next: String? = nil, whileDown: () throws -> Void = {}) throws {
    sbd.killSbd()
    try sbd.release(gate)
    if let next { sbd.hold(next) }
    try whileDown()
    try sbd.startSbd()
  }
}
