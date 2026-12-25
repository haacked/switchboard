import Foundation
import SwitchboardCore
import Testing

/// What only a Mac's tools can set up: a volume that a test mounts without root, and an access control list.
@Suite(.blocking(timeLimit: .seconds(180))) struct DoneWorktreeVolumeTests {
  /// A delete of the folder would delete the files of the volume.
  @Test func aVolumeMountedInARebuildableFolderKeepsTheWorktree() throws {
    let sbd = try Instance(idleStopSeconds: 100_000, config: doneWorktreesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    try sbd.git(repo, "update-ref", "refs/remotes/origin/main", "main")
    try "node_modules\n".write(toFile: "\(repo)/.git/info/exclude", atomically: true, encoding: .utf8)
    let s = try JSONCoding.decode(
      SessionSummary.self, from: sbd.sb("new", repo, "--branch", "haacked/feature", "--json"))
    let volume = "\(s.cwd)/node_modules/volume"
    let image = "\(sbd.home.path)/volume.dmg"
    try FileManager.default.createDirectory(atPath: volume, withIntermediateDirectories: true)
    try hdiutil("create", "-size", "2m", "-fs", "HFS+", "-volname", "sb-test", image)
    try hdiutil("attach", "-nobrowse", "-mountpoint", volume, image)
    defer { try? hdiutil("detach", "-force", volume) }
    try "mine".write(toFile: "\(volume)/mine.txt", atomically: true, encoding: .utf8)

    try sbd.sb("done", s.id)

    let record = try sbd.waitForDoneWorktree(s.id, "kept")
    #expect(record["reason"]?.string?.contains("node_modules/volume") == true, Comment(rawValue: record.text))
    #expect(try String(contentsOfFile: "\(volume)/mine.txt", encoding: .utf8) == "mine")
  }

  /// The worktree is on sbd's volume. git's folder of it is on the repository's.
  @Test func aToolsFileOnAnotherVolumeKeepsTheWorktree() throws {
    let sbd = try Instance(idleStopSeconds: 100_000, config: doneWorktreesOn)
    let volume = "\(sbd.home.path)/volume"
    let image = "\(sbd.home.path)/volume.dmg"
    try FileManager.default.createDirectory(atPath: volume, withIntermediateDirectories: true)
    try hdiutil("create", "-size", "10m", "-fs", "HFS+", "-volname", "sb-test", image)
    try hdiutil("attach", "-nobrowse", "-mountpoint", volume, image)
    defer { try? hdiutil("detach", "-force", volume) }
    let repo = try Repos.create("\(volume)/widgets", origin: "https://github.com/acme/widgets.git")
    let s = try session(sbd, repo)
    let file = "\(try sbd.git(s.cwd, "rev-parse", "--absolute-git-dir"))/codex-thread.json"
    try "mine".write(toFile: file, atomically: true, encoding: .utf8)

    let reason = try keptReason(sbd, s)

    #expect(reason.contains("codex-thread.json") && reason.contains("another volume"), Comment(rawValue: reason))
    #expect(try String(contentsOfFile: file, encoding: .utf8) == "mine")
  }

  /// The mode of a folder doesn't show who a list lets in or keeps out. sbd saves only the mode.
  @Test(arguments: ["", "/config"])
  func aFolderWithAnAccessControlListAboveASavedFileKeepsTheWorktree(_ folder: String) throws {
    let sbd = try Instance(idleStopSeconds: 100_000, config: doneWorktreesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    let s = try session(sbd, repo)
    try "*.local\n".write(toFile: "\(repo)/.git/info/exclude", atomically: true, encoding: .utf8)
    let file = "\(s.cwd)/config/app.local"
    try FileManager.default.createDirectory(atPath: "\(s.cwd)/config", withIntermediateDirectories: false)
    try "mine".write(toFile: file, atomically: true, encoding: .utf8)
    let r = try runCommand("/bin/chmod", ["+a", "nobody deny list,search", s.cwd + folder])
    try #require(r.status == 0, Comment(rawValue: r.stderr))

    let reason = try keptReason(sbd, s)

    #expect(reason.contains("access control list"), Comment(rawValue: reason))
    #expect(try String(contentsOfFile: file, encoding: .utf8) == "mine")
    let fixed = try runCommand("/bin/chmod", ["-N", s.cwd + folder])
    try #require(fixed.status == 0, Comment(rawValue: fixed.stderr))
    try sbd.sb("done", s.id)
    try sbd.waitForDoneWorktree(s.id, "removed")
  }

  /// A resume couldn't make the list of the worktree's folder again, whether or not sbd saves a file from it.
  @Test func aWorktreeWithAnAccessControlListAndNoSavedFileStays() throws {
    let sbd = try Instance(idleStopSeconds: 100_000, config: doneWorktreesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    let s = try session(sbd, repo)
    let r = try runCommand("/bin/chmod", ["+a", "nobody deny list,search", s.cwd])
    try #require(r.status == 0, Comment(rawValue: r.stderr))

    let reason = try keptReason(sbd, s)

    #expect(reason.contains("access control list"), Comment(rawValue: reason))
    #expect(FileManager.default.fileExists(atPath: "\(s.cwd)/.git"))
  }

  /// A list can keep out users that the mode lets in. git makes no list.
  @Test(arguments: ["tool", "tool/run.sh"])
  func aTrackedEntryWithAnAccessControlListKeepsTheWorktree(_ path: String) throws {
    let sbd = try Instance(idleStopSeconds: 100_000, config: doneWorktreesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    try FileManager.default.createDirectory(atPath: "\(repo)/tool", withIntermediateDirectories: false)
    try sbd.commit(repo, "tool/run.sh")
    let s = try session(sbd, repo)
    let r = try runCommand("/bin/chmod", ["+a", "nobody deny read", "\(s.cwd)/\(path)"])
    try #require(r.status == 0, Comment(rawValue: r.stderr))

    let reason = try keptReason(sbd, s)

    #expect(reason.contains("\(path) has an access control list"), Comment(rawValue: reason))
  }

  /// The user removes the cause, and the next resume finishes the work of the one that failed.
  @Test func aRootThatAResumeCannotMakePrivateWaitsForTheNextResume() throws {
    let sbd = try Instance(idleStopSeconds: 100_000, config: doneWorktreesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    let s = try session(sbd, repo)
    let mode = { try FileManager.default.attributesOfItem(atPath: s.cwd)[.posixPermissions] as? Int }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: s.cwd)
    try sbd.sb("done", s.id)
    try sbd.waitForDoneWorktree(s.id, "removed")
    let hook = "\(repo)/.git/hooks/post-checkout"
    try writeScript(hook, "/bin/chmod +a 'nobody deny list' .")

    for command in [["resume", s.id], ["resume", s.id], ["open", s.id], ["send", s.id, "hello"]] {
      let r = try sbd.run(command)
      #expect(r.status != 0, Comment(rawValue: "\(command)"))
      #expect(r.stderr.contains("sb resume \(s.id)"), Comment(rawValue: r.stderr))
    }

    let fixed = try runCommand("/bin/chmod", ["-N", s.cwd])
    try #require(fixed.status == 0, Comment(rawValue: fixed.stderr))
    try sbd.sb("resume", s.id)
    #expect(try mode() == 0o700)
  }

  /// git lists a name in its composed form, and the disk keeps the decomposed one.
  @Test func aBareRepositoryBelowADecomposedNameKeepsTheWorktree() throws {
    let sbd = try Instance(idleStopSeconds: 100_000, config: doneWorktreesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    let s = try session(sbd, repo)
    try "build\n".write(toFile: "\(repo)/.git/info/exclude", atomically: true, encoding: .utf8)
    let bare = "\(s.cwd)/cafe\u{301}/build/cache.git"
    try #require(mkdir("\(s.cwd)/cafe\u{301}", 0o755) == 0)
    try FileManager.default.createDirectory(atPath: bare, withIntermediateDirectories: true)
    let names = try FileManager.default.contentsOfDirectory(atPath: s.cwd)
    try #require(names.contains { $0.unicodeScalars.contains("\u{301}") })
    try sbd.git(bare, "init", "-q", "--bare")

    let reason = try keptReason(sbd, s)

    #expect(reason.contains("cache.git"), Comment(rawValue: reason))
    #expect(FileManager.default.fileExists(atPath: "\(bare)/HEAD"))
  }

  private func session(_ sbd: Instance, _ repo: String) throws -> SessionSummary {
    try sbd.git(repo, "update-ref", "refs/remotes/origin/main", "main")
    return try JSONCoding.decode(
      SessionSummary.self, from: sbd.sb("new", repo, "--branch", "haacked/feature", "--json"))
  }

  /// Marks the session Done, and returns why sbd kept its worktree.
  private func keptReason(_ sbd: Instance, _ s: SessionSummary) throws -> String {
    try sbd.sb("done", s.id)
    let record = try sbd.waitFor("the record", timeout: 60, fetch: { try sbd.doneWorktree(s.id) }) {
      ["kept", "removed"].contains($0["state"]?.string)
    }
    #expect(record["state"]?.string == "kept")
    return record["reason"]?.string ?? record.text
  }

  private func hdiutil(_ args: String...) throws {
    let r = try runCommand("/usr/bin/hdiutil", args)
    guard r.status == 0 else { throw TestError(description: "hdiutil \(args[0]): \(r.stderr)") }
  }
}
