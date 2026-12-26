import Foundation
import SwitchboardCore

extension Service {
  // MARK: The clones that SwiftPM makes

  /// Throws unless the bare repository at `path` shows that it is a mirror clone as the tool left it. Its settings must
  /// be those of `git clone --mirror` from the network, it must pass `requireFetchedGitFolder`, and its last fetch must
  /// have brought the object of each ref and of HEAD. A push from a checkout beside it leaves a ref that no fetch
  /// brought. SwiftPM keeps such clones in `.build/repositories`.
  func requireUntouchedMirror(_ path: String, movedFrom cwd: String, to folder: String) throws {
    let git = try toolsGit(path, movedFrom: cwd, to: folder)
    let read = { [self] (args: [String]) in try gitOutput(path, Self.inGitFolder + args, at: git.site) }
    let urls = try read(["remote", "get-url", "--all", "origin"]).split(separator: "\n").map(String.init)
    guard try read(["config", "--type=bool", "--get-all", "remote.origin.mirror"]) == "true",
      try read(["config", "--get-all", "remote.origin.fetch"]) == "+refs/*:refs/*", try read(["remote"]) == "origin",
      !urls.isEmpty, urls.allSatisfy(Self.isNetworkURL)
    else { throw APIError("it is no mirror of one repository on the network.") }
    let refs = try requireFetchedGitFolder(path, git, isMirror: true, movedFrom: cwd, to: folder)
    guard refs.isSubset(of: fetchedIds(path)) else {
      throw APIError("its last fetch from the network didn't bring each of its refs.")
    }
  }

  /// The ids that the last fetch of the repository whose git folder is `path` brought from the network. git writes
  /// `FETCH_HEAD` anew on each fetch, with a line `<id><tab><for merge><tab><what> of <URL>` for each ref. It is empty
  /// when git keeps no such file.
  private func fetchedIds(_ path: String) -> Set<String> {
    let lines = mac.machine.text("\(path)/FETCH_HEAD")?.split(separator: "\n") ?? []
    return Set(
      lines.compactMap { line in
        let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 3 else { return nil }
        let url = fields[2].range(of: "' of ", options: .backwards).map { String(fields[2][$0.upperBound...]) }
        return Self.isNetworkURL(url ?? fields[2]) ? fields[0] : nil
      })
  }

  // MARK: The checkouts that a tool makes

  /// The options that make git read the git folder where it runs and not the repository of a parent folder, with each
  /// commit as it was made. git otherwise stops when `core.worktree` names a folder that is gone, as for a submodule
  /// that the checkout no longer has.
  private static let inGitFolder = ["--no-replace-objects", "--git-dir=.", "--work-tree=."]

  /// git for the checkout at `path`, whose git folder is `gitFolder`, or for the git folder at `path` when `gitFolder` is
  /// nil. git reads the borrowed objects at their new places.
  private func toolsGit(
    _ path: String, gitFolder: String? = nil, movedFrom cwd: String, to folder: String
  ) throws -> UntrustedGit {
    try untrustedGit(
      path, gitFolder == nil ? Self.inGitFolder : [],
      at: siteForObjects(borrowedObjects(gitFolder ?? path, movedFrom: cwd, to: folder)))
  }

  /// Throws unless the checkout at `path` shows that it is as the tool left it: `git status` is clean, no file can
  /// hide a change from git, and its git folder passes `requireFetchedGitFolder`. `git status` shows nothing about a
  /// file in the folder of a submodule that git didn't clone, so a submodule throws. It throws `GitUnanswered` when
  /// git didn't answer. `trustsRemoteRefs` is as `requireFetchedGitFolder` takes it.
  func requireUntouchedCheckout(
    _ path: String, movedFrom cwd: String, to folder: String, trustsRemoteRefs: Bool = false
  ) throws {
    let gitFolder = try gitOutput(path, ["rev-parse", "--absolute-git-dir"], at: untrustedGit(path, at: mac).site)
    let git = try toolsGit(path, gitFolder: gitFolder, movedFrom: cwd, to: folder)
    try requireFetchedGitFolder(gitFolder, git, movedFrom: cwd, to: folder, trustsRemoteRefs: trustsRemoteRefs)
    try requireNoSubmodules(stagedEntries(path, at: git.site), naming: path)
    try requireNoHidingAttributes(path, naming: path, at: git.site)
    guard try !checkoutHoldsWork(path, git) else {
      throw APIError("git shows a changed, an ignored, or a hidden file in it, or a commit that no remote has.")
    }
  }

  /// Whether the folder, which holds a `.git` entry, has changed, untracked, or ignored files, a tracked file whose
  /// changes `git status` skips, or a ref with a commit that none of its remotes or tags has. An ignored file counts
  /// because no rule of the session's repository sorts a path inside another checkout. A folder that git can't read as
  /// a checkout of its own counts, because nothing shows that it holds no work. It misses a commit that only a tag or a
  /// log names, so only `requireUntouchedCheckout` shows that a delete is safe. It throws `GitUnanswered` when git
  /// didn't answer. `git` is the one for the folder.
  func checkoutHoldsWork(_ folder: String, _ git: UntrustedGit) throws -> Bool {
    let site = git.site
    do {
      let top = try gitOutput(folder, ["rev-parse", "--show-toplevel"], at: site)
      guard try mac.samePath(top, folder) else { return true }
      try requireNoHiddenChanges(folder, naming: folder, strict: true, at: site)
      // This status misses a change in a submodule. `requireUntouchedCheckout` refuses a checkout that has one.
      let status = try readStatus(folder, listingIgnored: true, strict: true, at: site)
      let unpushed = try gitOutput(folder, ["rev-list", "-n", "1", "--all", "--not", "--remotes", "--tags"], at: site)
      return status.changed > 0 || !status.ignored.isEmpty || !unpushed.isEmpty
    } catch let unanswered as GitUnanswered {
      throw unanswered
    } catch {
      return true
    }
  }

  /// Throws unless the git folder at `path` holds only what git leaves there while no operation runs, and a fetch from
  /// the network brought every commit that a ref, HEAD, `ORIG_HEAD`, `FETCH_HEAD`, or a log names. A remote-tracking
  /// ref shows nothing, because the URL of its remote can have changed since git wrote it. With `trustsRemoteRefs`, it
  /// counts as such a fetch, because a plain `git clone` writes no `FETCH_HEAD`, and a shallow clone passes. The same
  /// holds for each repository below `modules`. Unless it is a mirror, HEAD must have a log with an entry, and the index
  /// must be the one of HEAD. Every rule for a git folder belongs here, so that it reaches mirrors, checkouts, and
  /// submodules. `git` is that repository's own. It returns the ids that the refs and HEAD name.
  @discardableResult
  private func requireFetchedGitFolder(
    _ path: String, _ git: UntrustedGit, isMirror: Bool = false, isModule: Bool = false, movedFrom cwd: String,
    to folder: String, trustsRemoteRefs: Bool = false
  ) throws -> Set<String> {
    var entries = try gitFolderEntries(path)
    if trustsRemoteRefs, case .file = entries["shallow"] { entries["shallow"] = nil }
    if let entry = DoneWorktree.unknownEntry(inToolsGitFolder: entries, isMirror: isMirror) {
      throw APIError("its git folder holds \(entry), which git doesn't leave there when no operation runs.")
    }
    if let object = try files(below: "\(path)/objects").first(where: { !DoneWorktree.isObjectFile($0) }) {
      throw APIError("its git folder holds objects/\(object), which git doesn't leave there.")
    }
    let site = git.site
    try requireToolsText(path, entries, isModule: isModule, at: site)
    if !isMirror {
      // An expired log is an empty file.
      guard case .folder(let logs) = entries["logs"], case .file(1...) = logs["HEAD"] else {
        throw APIError("git keeps no log of its HEAD.")
      }
    }

    let borrowed = try borrowedObjects(path, movedFrom: cwd, to: folder)
    let options = Self.inGitFolder
    let refs = try strictGitOutput(path, options + ["for-each-ref", "--format=%(objectname) %(refname)"], at: site)
      .split(separator: "\n").map { $0.split(separator: " ", maxSplits: 1).map(String.init) }
    let names = Set(refs.map { $0[1] })
    // git ignores a lock and any other file there that is no ref.
    if let other = try files(below: "\(path)/refs").first(where: { !names.contains("refs/\($0)") }) {
      throw APIError("its git folder holds refs/\(other), which is no ref.")
    }
    let head = try gitOutput(path, options + ["rev-parse", "--verify", "HEAD"], at: site)
    let current = Set(refs.map { $0[0] } + [head])
    var named = current.union(try loggedIds(path))
    if entries["ORIG_HEAD"] != nil {
      named.formUnion(try gitFolderText("\(path)/ORIG_HEAD").split(separator: "\n").map(String.init))
    }
    if entries["FETCH_HEAD"] != nil {
      let lines = try gitFolderText("\(path)/FETCH_HEAD").split(separator: "\n")
      named.formUnion(lines.map { String($0.prefix { $0 != "\t" }) })
    }
    let sources = borrowed.values.filter { $0.hasSuffix("/objects") }
      .map { ($0 as NSString).deletingLastPathComponent }
    var fetched = ([path] + sources).reduce(into: Set<String>()) { $0.formUnion(fetchedIds($1)) }
    if trustsRemoteRefs { fetched.formUnion(refs.filter { $0[1].hasPrefix("refs/remotes/") }.map { $0[0] }) }
    try requireFetched(named, from: fetched, in: path, at: site)

    if entries["index"] != nil {
      let r = try runGit(
        path, options + ["diff-index", "--cached", "--quiet", "--no-ext-diff", "HEAD", "--"], at: site)
      guard r.status == 0 else { throw APIError("the index in \(path) has staged changes, or git can't read it.") }
    }
    if entries["modules"] != nil {
      try requireFetchedModules("\(path)/modules", movedFrom: cwd, to: folder, trustsRemoteRefs: trustsRemoteRefs)
    }
    return current
  }

  /// Throws when a text file of the git folder at `path`, which `entries` lists, holds something that neither git nor
  /// the package manager writes there. The error names a setting and never its value.
  private func requireToolsText(
    _ path: String, _ entries: [String: GitFolderEntry], isModule: Bool, at site: any SessionSite
  ) throws {
    let settings = try strictGitOutput(
      path, Self.inGitFolder + ["config", "--file", "config", "--no-includes", "--list", "--name-only", "-z"], at: site)
    if let setting = ToolsGitText.unknownSetting(
      settings.split(separator: "\0").map(String.init), isModule: isModule)
    {
      throw APIError("its config has the setting \(setting), which the clone didn't write.")
    }
    if ToolsGitText.holdsComment(config: try gitFolderText("\(path)/config")) {
      throw APIError("its config holds a comment.")
    }
    if entries["description"] != nil, try gitFolderText("\(path)/description") != ToolsGitText.description {
      throw APIError("its description is not the text that git writes.")
    }
    let info = entries["info"]?.names ?? []
    if info.contains("exclude"), !ToolsGitText.isExcludeWithoutPatterns(try gitFolderText("\(path)/info/exclude")) {
      throw APIError("its info/exclude holds a pattern.")
    }
    if info.contains("refs"), !ToolsGitText.isRefList(try gitFolderText("\(path)/info/refs")) {
      throw APIError("its info/refs holds more than a list of refs.")
    }
  }

  /// Throws unless `folder`, a `modules` folder or a folder in one, holds only repositories that pass
  /// `requireFetchedGitFolder` and folders of such. A submodule's name can hold a slash.
  private func requireFetchedModules(
    _ modules: String, movedFrom cwd: String, to folder: String, trustsRemoteRefs: Bool
  ) throws {
    for (name, entry) in try gitFolderEntries(modules).sorted(by: { $0.key < $1.key }) {
      guard let inside = entry.names else { throw APIError("\(modules)/\(name) is no folder of a submodule.") }
      if inside.contains("HEAD") {
        let module = "\(modules)/\(name)"
        try requireFetchedGitFolder(
          module, toolsGit(module, movedFrom: cwd, to: folder), isModule: true,
          movedFrom: cwd, to: folder, trustsRemoteRefs: trustsRemoteRefs)
      } else {
        try requireFetchedModules(
          "\(modules)/\(name)", movedFrom: cwd, to: folder, trustsRemoteRefs: trustsRemoteRefs)
      }
    }
  }

  /// Throws unless each of `ids` is in `fetched` or is a commit that one of `fetched` reaches. An object that git can't
  /// find throws too.
  private func requireFetched(
    _ ids: Set<String>, from fetched: Set<String>, in path: String, at site: any SessionSite
  ) throws {
    let others = ids.subtracting(fetched).sorted()
    guard !others.isEmpty else { return }
    let git = Self.inGitFolder
    let input = { (lines: [String]) in Data(lines.map { "\($0)\n" }.joined().utf8) }
    let types = try gitOutput(
      path, git + ["cat-file", "--batch-check=%(objectname) %(objecttype)"], at: site, input: input(others))
    // git prints `<name> missing` for an object that it can't find.
    guard types.split(separator: "\n").map(String.init) == others.map({ "\($0) commit" }) else {
      throw APIError("it names an object that no fetch from the network brought and that is no commit.")
    }
    // The checkout can lack an object that the mirror fetched, and `--ignore-missing` skips that one.
    let commit = try gitOutput(
      path, git + ["rev-list", "-n", "1", "--ignore-missing", "--stdin"], at: site,
      input: input(others + fetched.sorted().map { "^\($0)" }))
    guard commit.isEmpty else {
      throw APIError("no fetch from the network that git recorded brought its commit \(commit.prefix(7)).")
    }
  }

  /// Every id that a log in the git folder names. It throws when a file there is no log.
  private func loggedIds(_ gitFolder: String) throws -> Set<String> {
    let logs = "\(gitFolder)/logs"
    guard linkStatus(logs) != nil else { return [] }
    return try files(below: logs).reduce(into: []) { ids, name in
      guard let logged = HeadLog.commits(in: try gitFolderText("\(logs)/\(name)")) else {
        throw APIError("\(logs)/\(name) is no log of git.")
      }
      ids.formUnion(logged)
    }
  }

  private func gitFolderText(_ path: String) throws -> String {
    guard let text = mac.machine.text(path) else { throw APIError("sbd can't read \(path).") }
    return text
  }

  /// The path of every file at any depth below the folder. It throws when something there is neither a file nor a
  /// folder.
  private func files(below folder: String) throws -> [String] {
    func files(_ entries: [String: GitFolderEntry], _ prefix: String) throws -> [String] {
      try entries.sorted { $0.key < $1.key }.flatMap { name, entry in
        switch entry {
        case .file: return [prefix + name]
        case .folder(let inside): return try files(inside, "\(prefix)\(name)/")
        case .socket, .other: throw APIError("\(folder)/\(prefix)\(name) is neither a file nor a folder.")
        }
      }
    }
    return try files(gitFolderEntries(folder, depth: .max), "")
  }

  /// The path in `folder` of what was at `path` below `cwd` before sbd moved `cwd` there, or nil when `path` is not
  /// below `cwd`.
  private func copy(of path: String, movedFrom cwd: String, to folder: String) -> String? {
    let old = resolvedFolder(cwd)
    // git writes the path with its symlinks resolved, and the user can write it as sbd has it.
    let places = [cwd, old.gone.reduce(old.real) { ($0 as NSString).appendingPathComponent($1) }]
    guard let place = places.first(where: { path.hasPrefix($0 + "/") }), !path.contains("/../") else { return nil }
    return folder + path.dropFirst(place.count)
  }

  /// Whether git reads the URL over the network: a known scheme, or `host:path` without a slash before the colon.
  static func isNetworkURL(_ url: String) -> Bool {
    if url.contains("://") { return ["https://", "http://", "ssh://", "git://"].contains(where: url.hasPrefix) }
    guard let colon = url.firstIndex(of: ":"), colon != url.startIndex else { return false }
    // `ext::command` names a transport program.
    return !url[..<colon].contains("/") && !url[colon...].hasPrefix("::")
  }

  /// The folders of objects that the repository of the git folder borrows, each with the place where it is now.
  /// SwiftPM's checkouts name their mirror's objects by the full path, and that path names nothing while the worktree
  /// is set aside.
  private func borrowedObjects(
    _ gitFolder: String, movedFrom cwd: String, to folder: String
  ) throws -> [String: String] {
    let list = "\(gitFolder)/objects/info/alternates"
    guard linkStatus(list) != nil else { return [:] }
    let lines = try gitFolderText(list).split(separator: "\n").map(String.init)
    guard lines.allSatisfy({ $0.hasPrefix("/") }) else { throw APIError("\(list) holds more than full paths.") }
    return Dictionary(lines.map { ($0, copy(of: $0, movedFrom: cwd, to: folder) ?? $0) }) { first, _ in first }
  }

  /// This Mac, where git reads each of the borrowed folders that moved at its new place. This leaves out a folder that
  /// isn't there, so git can't read the checkout.
  private func siteForObjects(_ borrowed: [String: String]) -> any SessionSite {
    let copies = borrowed.filter { old, new in
      // A colon separates the paths in git's variable, and a quote starts a quoted one.
      old != new && !new.contains(":") && !new.contains("\"") && mac.machine.isFolder(new)
    }
    return copies.isEmpty ? mac : CheckedSite(mac, machine: BorrowingMachine(base: mac.machine, copies: copies))
  }
}

/// This Mac, where git also reads the objects in each of `copies`, by the path that git no longer finds. It drops only
/// git's message about each such path. Every other message stays, and the strict checks refuse it.
private struct BorrowingMachine: WrappingMachine {
  let base: any Machine
  let copies: [String: String]

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    var env = env ?? ProcessInfo.processInfo.environment
    env["GIT_ALTERNATE_OBJECT_DIRECTORIES"] = copies.values.sorted().joined(separator: ":")
    // git translates its messages.
    env["LC_ALL"] = "C"
    var result = try base.run(executable, args, env: env, input: input, timeout: timeout)
    // The version of git decides which of the two it prints.
    let expected = Set(
      copies.keys.flatMap {
        [
          "error: unable to normalize alternate object path: \($0)",
          "error: object directory \($0) does not exist; check .git/objects/info/alternates",
        ]
      })
    result.stderr = result.stderr.split(separator: "\n").filter { !expected.contains(String($0)) }
      .joined(separator: "\n")
    return result
  }
}
