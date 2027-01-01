import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// What the worktree holds besides its one commit.
enum TreeShape: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case clean
  case untrackedFile
  case modifiedFile
}

/// The checks that every removal of a worktree shares: `rm`, the removal job, `cleanup`, and a session's removal of
/// itself.
@Suite struct RemovalCheckServiceTests {
  /// A user's `status.showUntrackedFiles` must not hide a file that the removal would delete.
  @Test(
    arguments: ([nil, "no", "normal", "all"] as [String?]).flatMap { mode in [false, true].map { (mode, $0) } },
    TreeShape.allCases)
  func readStatusCountsAChangeWhateverTheUsersGitConfigSays(_ config: (String?, Bool), tree: TreeShape) throws {
    let (showUntracked, listingIgnored) = config
    try withService(config: ["claude": "/usr/bin/false"]) { service, home in
      let repo = "\(home.path)/repo"
      try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
      try git(repo, "init", "-q", "-b", "main")
      try "readme".write(toFile: "\(repo)/README", atomically: true, encoding: .utf8)
      try git(repo, "add", ".")
      try git(repo, "commit", "-qm", "first")
      if let showUntracked { try git(repo, "config", "status.showUntrackedFiles", showUntracked) }
      switch tree {
      case .clean: break
      case .untrackedFile: try "notes".write(toFile: "\(repo)/notes.txt", atomically: true, encoding: .utf8)
      case .modifiedFile: try "changed".write(toFile: "\(repo)/README", atomically: true, encoding: .utf8)
      }

      let status = try service.readStatus(repo, listingIgnored: listingIgnored, at: service.mac)

      #expect(status.changed == (tree == .clean ? 0 : 1))
      #expect(status.ignored.isEmpty)
    }
  }

  /// Where the other session runs, and whether the removal of the worktree at `/work/a` would delete its folder.
  static let others: [Named<(String, String?, Bool)>] = [
    Named("the same folder", ("/work/a", nil, true)),
    Named("a folder inside", ("/work/a/client", nil, true)),
    Named("a folder deep inside", ("/work/a/client/src", nil, true)),
    Named("a sibling whose name starts the same", ("/work/ab", nil, false)),
    Named("the parent folder", ("/work", nil, false)),
    Named("another folder", ("/work/b", nil, false)),
    Named("the same folder on a host", ("/work/a", "mini", false)),
    Named("a folder inside on a host", ("/work/a/client", "mini", false)),
  ]

  @Test(arguments: others)
  func aSessionInTheWorktreeOrInsideItSharesIt(_ other: Named<(String, String?, Bool)>) throws {
    let (cwd, host, shared) = other.value
    try withService(config: ["claude": "/usr/bin/false"]) { service, _ in
      let session = Session(id: "s1", name: "a", cwd: "/work/a", claudeSessionId: "c-s1", created: 5)
      var beside = Session(id: "s2", name: "b", cwd: cwd, claudeSessionId: "c-s2", created: 5)
      beside.host = host

      let found = service.queue.sync {
        service.entries["s1"] = Service.Entry(session: session)
        service.entries["s2"] = Service.Entry(session: beside)
        return service.sharedSession(session)
      }

      #expect(found == (shared ? "s2" : nil))
    }
  }

  /// What the other session's folder links to, and whether the removal of the worktree at `a` would delete it. The
  /// other session's path is a symlink outside the worktree, so its text doesn't start with the worktree's path.
  @Test(arguments: [("a", true), ("a/client", true), ("a/client/src", true), ("b", false)])
  func aSessionOpenedThroughASymlinkSharesTheWorktree(target: String, shared: Bool) throws {
    try withService(config: ["claude": "/usr/bin/false"]) { service, home in
      for folder in ["a/client/src", "b"] {
        try FileManager.default.createDirectory(atPath: "\(home.path)/\(folder)", withIntermediateDirectories: true)
      }
      try FileManager.default.createSymbolicLink(
        atPath: "\(home.path)/link", withDestinationPath: "\(home.path)/\(target)")
      let session = Session(id: "s1", name: "a", cwd: "\(home.path)/a", claudeSessionId: "c-s1", created: 5)
      let beside = Session(id: "s2", name: "b", cwd: "\(home.path)/link", claudeSessionId: "c-s2", created: 5)

      let found = service.queue.sync {
        service.entries["s1"] = Service.Entry(session: session)
        service.entries["s2"] = Service.Entry(session: beside)
        return service.sharedSession(session)
      }

      #expect(found == (shared ? "s2" : nil))
    }
  }

  /// When the other session appears, counted from the caller's read of `sharedWith`.
  enum Appears: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case never
    case beforeTheRead
    case afterTheRead
  }

  /// The job reads the sharing session once and runs the check three times: before the stop, after it, and in the
  /// trash. Each run must see a session that started in the folder since that read.
  @Test(arguments: Appears.allCases)
  func theLosslessCheckReadsTheSharingSessionAgain(_ appears: Appears) throws {
    try withService(config: ["claude": "/usr/bin/false"]) { service, home in
      let cwd = "\(home.path)/a"
      try FileManager.default.createDirectory(atPath: "\(cwd)/client", withIntermediateDirectories: true)
      var session = Session(id: "s1", name: "a", cwd: cwd, claudeSessionId: "c-s1", created: 5)
      session.repo = home.path
      let beside = Session(id: "s2", name: "b", cwd: "\(cwd)/client", claudeSessionId: "c-s2", created: 5)
      let sharedWith = service.queue.sync {
        service.entries["s1"] = Service.Entry(session: session)
        if appears == .beforeTheRead { service.entries["s2"] = Service.Entry(session: beside) }
        let read = service.sharedSession(session)
        if appears == .afterTheRead { service.entries["s2"] = Service.Entry(session: beside) }
        return read
      }

      var refusal = ""
      do {
        _ = try service.checkWorktreeIsLossless(
          session, mergedPR: false, sharedWith: sharedWith, onlyBuildOutputIgnored: false, at: service.mac)
      } catch { refusal = "\(error)" }

      #expect(refusal.contains("s2 also runs in") == (appears != .never), "\(refusal)")
    }
  }

  /// A session can start in the folder after the job's last lossless check. The job looks once more in the block
  /// that moves the folder, and before it deletes one in place. A removal that leaves the folder doesn't look.
  @Test(arguments: [false, true], [false, true])
  func theJobLooksForASharingSessionBeforeTheFolderGoes(shared: Bool, withFolder: Bool) throws {
    try withService(config: ["claude": "/usr/bin/false"]) { service, home in
      let cwd = "\(home.path)/a"
      try FileManager.default.createDirectory(atPath: "\(cwd)/client", withIntermediateDirectories: true)
      let session = Session(id: "s1", name: "a", cwd: cwd, claudeSessionId: "c-s1", created: 5)
      let beside = Session(id: "s2", name: "b", cwd: "\(cwd)/client", claudeSessionId: "c-s2", created: 5)

      let refusal: String = service.queue.sync {
        service.entries["s1"] = Service.Entry(session: session)
        if shared { service.entries["s2"] = Service.Entry(session: beside) }
        do { try service.requireStillRemovable(session, withFolder: withFolder) } catch { return "\(error)" }
        return ""
      }

      #expect(refusal.contains("s2 also runs in") == (shared && withFolder), "\(refusal)")
    }
  }
  /// Two sessions share a folder that is gone. The job looks once more in the block that deletes the folder's record,
  /// because a `resume` of the other session can be putting the folder back.
  @Test(arguments: [false, true])
  func theJobStopsWhileAResumeRecreatesTheFolder(recreates: Bool) throws {
    try withService(config: ["claude": "/usr/bin/false"]) { service, home in
      let cwd = "\(home.path)/a"
      let session = Session(id: "s1", name: "a", cwd: cwd, claudeSessionId: "c-s1", created: 5)
      let beside = Session(id: "s2", name: "b", cwd: cwd, claudeSessionId: "c-s2", created: 5)

      let refusal: String = service.queue.sync {
        service.entries["s1"] = Service.Entry(session: session)
        service.entries["s2"] = Service.Entry(session: beside)
        if recreates { service.recreating = ["s2"] }
        do { try service.requireStillRemovable(session, withFolder: false) } catch { return "\(error)" }
        return ""
      }

      #expect(refusal.contains("sbd is recreating the worktree") == recreates, "\(refusal)")
    }
  }

  /// A host can hold the same path as this Mac, and each holds a folder of its own there.
  @Test(arguments: [nil, "mini", "maxi"], [nil, "mini", "maxi"])
  func aRecreateHoldsItsFolderOnlyOnItsOwnMachine(host: String?, other: String?) throws {
    try withService(config: ["claude": "/usr/bin/false"]) { service, home in
      let refuses: Bool = service.queue.sync {
        for (id, host, cwd) in [("s1", host, "/r/a"), ("s2", other, "/r/a/app")] {
          var session = Session(id: id, name: id, cwd: cwd, claudeSessionId: "c-\(id)", created: 5)
          session.host = host
          service.entries[id] = Service.Entry(session: session)
        }
        service.recreating = ["s1"]
        return service.recreatingRefusal("s2") != nil
      }

      #expect(refuses == (host == other))
    }
  }

  @Test(arguments: [false, true])
  func aResumeWaitsForTheRemovalOfASessionWithTheSameFolder(deletes: Bool) throws {
    try withService(config: ["claude": "/usr/bin/false"]) { service, home in
      let cwd = "\(home.path)/a"
      service.queue.sync {
        for id in ["s1", "s2"] {
          var session = Session(id: id, name: "name-\(id)", cwd: cwd, claudeSessionId: "c-\(id)", created: 5)
          session.repo = home.path
          session.started = true
          service.entries[id] = Service.Entry(session: session)
        }
        if deletes { service.deletingInPlace = "s1" }
      }

      let response = service.handleOnLargeStack(Request(op: "resume", args: ["session": "s2"]))

      #expect(!response.ok)
      #expect(response.error?.contains("which has the same folder") == deletes, "\(response.error ?? "")")
    }
  }
}
