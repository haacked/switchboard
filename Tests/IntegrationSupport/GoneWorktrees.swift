import Foundation
import SwitchboardCore
import Testing

extension Instance {
  /// Waits until the claude that the pause stopped has exited.
  @discardableResult
  func waitForPausedExit(_ id: String) throws -> SessionSummary {
    try waitFor(id, "claude to exit after the pause") { !$0.live && $0.claudePid == nil }
  }

  /// The session's `started` and `resumed` events after the mark.
  func launchEvents(_ id: String, after mark: Int64) throws -> [Event] {
    try events(id, after: mark).filter { ["started", "resumed"].contains($0.kind) }
  }

  /// Advances the clock by three ticks of 6 s each. Each tick passes the 5 s limit between stops of a paused claude.
  func tickThrice() throws {
    for _ in 0..<3 { try advanceClock(6_000) }
    usleep(500_000)
  }

  /// Runs `sb pause <id> --json` with the extra arguments and returns what it printed.
  @discardableResult
  func pauseJSON(_ id: String, _ more: [String] = [], env: [String: String] = [:]) throws -> JSON {
    try #require(JSON.parse(try sb(["pause", id, "--json"] + more, env: env)))
  }
}

/// Whose schedule runs a script while the resume arrives, and how that session's path names the folder.
enum ScriptRunOwner: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case ownSchedule = "the session's own schedule"
  case physicalPath = "another session at the physical path"
  case symlink = "another session at a symlink to the folder"
  case parentGone = "another session at the physical path, with the folder's parent gone too"
  case goneFolder = "another session in another folder that is gone"
  case removed = "another session that is removed while its run ends"
  case unreadableFolder = "another session in a folder that sbd can't read"
  case otherLetterCase = "another session at the path in other letter case"

  var testDescription: String { rawValue }
}

/// A suite that resumes a session whose worktree folder is gone.
protocol ResumesInGoneWorktrees {}

extension ResumesInGoneWorktrees {
  static var branch: String { "haacked/feature" }
  var branch: String { Self.branch }

  /// A session whose claude has stopped and whose worktree folder is deleted. The folder's branch has one commit that
  /// main lacks. `change` runs in the folder before the deletion. `tip` is the folder's last HEAD.
  func goneSession(
    _ sbd: Instance, _ repo: String, paused: Bool = false, _ change: (SessionSummary) throws -> Void = { _ in }
  ) throws -> (s: SessionSummary, tip: String) {
    let s = try sbd.worktreeSession(repo, branch: branch)
    try sbd.commit(s.cwd, "a.txt")
    if paused {
      try sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
      try sbd.pauseJSON(s.id)
      try sbd.waitForPausedExit(s.id)
    } else {
      try sbd.stop(s.id)
    }
    try change(s)
    let tip = try sbd.git(s.cwd, "rev-parse", "HEAD")
    try FileManager.default.removeItem(atPath: s.cwd)
    return (s, tip)
  }

  func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

  /// Every ref and every worktree record of the repo.
  func repoState(_ sbd: Instance, _ repo: String) throws -> String {
    try sbd.git(repo, "for-each-ref") + "\n" + sbd.git(repo, "worktree", "list", "--porcelain")
  }

  /// Checks that the folder is back on `branch` at `tip`, and that claude resumed the same conversation once and
  /// answered "go on".
  func expectResumed(
    _ sbd: Instance, _ s: SessionSummary, after mark: Int64, on branch: String = Self.branch, at tip: String,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    try expectResumed(
      sbd, s.id, in: s.cwd, claudeSessionId: s.claudeSessionId, after: mark, on: branch, at: tip,
      sourceLocation: sourceLocation)
  }

  func expectResumed(
    _ sbd: Instance, _ id: String, in cwd: String, claudeSessionId: String, after mark: Int64, on branch: String,
    at tip: String, sourceLocation: SourceLocation
  ) throws {
    let now = try sbd.waitFor(id, "the reply after the resume", timeout: 30) {
      $0.lastReply?.hasSuffix("go on") == true
    }
    #expect(now.cwd == cwd, sourceLocation: sourceLocation)
    #expect(now.claudeSessionId == claudeSessionId, sourceLocation: sourceLocation)
    #expect(try sbd.launchEvents(id, after: mark).map(\.kind) == ["resumed"], sourceLocation: sourceLocation)
    #expect(try sbd.git(cwd, "symbolic-ref", "--short", "HEAD") == branch, sourceLocation: sourceLocation)
    #expect(try sbd.git(cwd, "rev-parse", "HEAD") == tip, sourceLocation: sourceLocation)
    #expect(try sbd.git(cwd, "status", "--porcelain") == "", sourceLocation: sourceLocation)
  }

  /// Resumes the session and checks that sbd refused, launched nothing, made no folder, and left the repo's refs and
  /// worktree records as they were. It returns the error without the session's folder and mention, because both can
  /// hold the branch's name.
  func refusal(
    _ sbd: Instance, _ s: SessionSummary, repo: String? = nil, sourceLocation: SourceLocation = #_sourceLocation,
    justBefore: () throws -> Void = {}
  ) throws -> String {
    let mark = try sbd.lastEventId(s.id)
    let before = try repo.map { try repoState(sbd, $0) }
    try justBefore()

    let r = try sbd.run("resume", s.id, "--message", "go on")

    #expect(r.status != 0, sourceLocation: sourceLocation)
    #expect(!exists(s.cwd), sourceLocation: sourceLocation)
    #expect(try sbd.launchEvents(s.id, after: mark).isEmpty, sourceLocation: sourceLocation)
    #expect(try repo.map { try repoState(sbd, $0) } == before, sourceLocation: sourceLocation)
    return r.stderr.replacingOccurrences(of: s.cwd, with: "<folder>")
      .replacingOccurrences(of: "\(s.name) (\(s.id))", with: "<session>")
  }

  func expectRefusalWhileAScriptRuns(_ row: ScriptRunOwner) throws {
    let sbd = try Instance(startingSbd: false)
    let home = sbd.home.path
    try FileManager.default.createDirectory(atPath: "\(home)/root", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: "\(home)/link", withDestinationPath: "\(home)/root")
    try sbd.set("worktreeRoot", to: .string("\(home)/link/worktrees"))
    try sbd.startSbd()
    let repo = try sbd.makeRepo()
    let started = "\(home)/run-started"
    let hold = "\(home)/run-hold"
    FileManager.default.createFile(atPath: hold, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: hold) }
    var owner = ""
    let (s, tip) = try goneSession(sbd, repo) { s in
      try #require(s.cwd.hasPrefix("\(home)/link/"), Comment(rawValue: s.cwd))
      owner = s.id
      if row != .ownSchedule {
        var path = "\(home)/root/\(s.cwd.dropFirst("\(home)/link/".count))"
        if row == .symlink {
          path = "\(home)/alias"
          try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: s.cwd)
        } else if row == .otherLetterCase {
          let name = (path as NSString).lastPathComponent
          path = "\((path as NSString).deletingLastPathComponent)/\(name.uppercased())"
          try #require(path.hasSuffix("/\(name)") == false && exists(path))
        } else if row == .goneFolder || row == .unreadableFolder {
          path = "\(home)/elsewhere"
          try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let created = try sbd.client.call("new", ["path": .string(path), "prompt": "hello"], as: SessionSummary.self)
        let other = try sbd.waitFor(created.id, "the first reply") { $0.lastReply == "Done: hello" }
        try #require(other.cwd == path)
        try sbd.stop(other.id)
        owner = other.id
      }
      try sbd.sb(
        "schedule", owner, "--every", "1h", "--script",
        "trap '' TERM; : > '\(started)'; while [ -e '\(hold)' ]; do sleep 0.1; done")
      try sbd.advanceClock(2 * 3_600_000)
      try sbd.tickThrice()
      try sbd.waitFor("the script's run to start", timeout: 30) { exists(started) }
    }
    if row == .parentGone { try FileManager.default.removeItem(atPath: "\(home)/root/worktrees") }
    if row == .goneFolder { try FileManager.default.removeItem(atPath: "\(home)/elsewhere") }
    if row == .unreadableFolder {
      try FileManager.default.removeItem(atPath: "\(home)/elsewhere")
      // `stat` of a symlink to a folder below a file fails with ENOTDIR.
      try "x".write(toFile: "\(home)/file", atomically: true, encoding: .utf8)
      try FileManager.default.createSymbolicLink(
        atPath: "\(home)/elsewhere", withDestinationPath: "\(home)/file/folder")
    }
    // The run ignores SIGTERM, so it lives until sbd's SIGKILL 5 seconds later. The removal comes last before the
    // resume, so that the resume arrives in that time.
    let error = try refusal(sbd, s, repo: repo) { if row == .removed { try sbd.sb("rm", owner) } }

    #expect(error.contains("runs a command"), "\(error)")
    try FileManager.default.removeItem(atPath: hold)
    let mark = try sbd.lastEventId(s.id)
    try sbd.waitFor("the resume after the run ended", timeout: 30) {
      try sbd.run("resume", s.id, "--message", "go on").status == 0
    }
    try expectResumed(sbd, s, after: mark, at: tip)
  }
}
