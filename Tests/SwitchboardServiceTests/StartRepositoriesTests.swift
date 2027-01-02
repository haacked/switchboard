import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

@Suite struct StartRepositoriesTests {
  @Test(arguments: [
    ("/home/u/src", true), ("/home/u/src/", true), ("/home//u/./src", true), ("~/src", true), ("~/src/", true),
    ("src", true), ("./src", true), ("~/x/../src", true), ("~", false), ("~u/src", false), ("/home/u/src/app", false),
    ("/home/u/src2", false), ("/home/u", false), ("/src", false),
  ])
  func aFolderMatchesEachWayThatReposTypeIt(configured: String, matches: Bool) {
    let found = SessionHost.repositories(at: "/home/u/src", in: ["Acme/Ledger": configured], home: "/home/u")

    #expect(found == (matches ? ["Acme/Ledger"] : []))
  }

  /// A session in a folder on mini, as sbd saved it when the folder had the repositories `saved`.
  /// `cwd` is its worktree, when it has one.
  private func session(_ folder: String, cwd: String? = nil, saved: [String], started: Bool = false) -> Session {
    var s = Session(id: "s1", name: "s1", cwd: cwd ?? folder, claudeSessionId: "u-s1", created: 5)
    s.host = "mini"
    s.started = started
    s.startRepositories = Box(StartRepositories(folder: folder, names: saved))
    return s
  }

  struct Change: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var saved = ["Acme/Ledger"]
    var now: [String]
    var remotes: [String] = []
    var started = false
    var refusedFor: String?
  }

  @Test(
    .timeLimit(.minutes(2)),
    arguments: [
      Change(testDescription: "unchanged, without a remote", now: ["Acme/Ledger"]),
      Change(testDescription: "a key in another case", now: ["acme/ledger"]),
      Change(
        testDescription: "given to another repository", now: ["Acme/Charts"], remotes: ["Acme/Charts"],
        refusedFor: "Acme/Ledger"),
      Change(testDescription: "given to another, without a remote", now: ["Acme/Charts"], refusedFor: "Acme/Ledger"),
      Change(
        testDescription: "given to another as well", now: ["Acme/Charts", "Acme/Ledger"], remotes: ["Acme/Charts"],
        refusedFor: "Acme/Ledger"),
      Change(testDescription: "given to none", now: [], remotes: ["Acme/Charts"], refusedFor: "Acme/Ledger"),
      Change(testDescription: "given to none, still holds it", now: [], remotes: ["Acme/Ledger"]),
      Change(testDescription: "still holds it", now: ["Acme/Charts"], remotes: ["acme/LEDGER"]),
      Change(
        testDescription: "holds it as a second remote", now: ["Acme/Charts"], remotes: ["me/fork", "Acme/Ledger"]),
      Change(
        testDescription: "one of two is gone", saved: ["Acme/Charts", "Acme/Ledger"], now: ["Acme/Charts"],
        remotes: ["Acme/Charts"], refusedFor: "Acme/Ledger"),
      Change(
        testDescription: "claude started before", now: ["Acme/Charts"], remotes: ["Acme/Charts"], started: true),
    ])
  func aFirstLaunchNeedsTheSavedRepositoriesOnceReposChanged(_ change: Change) throws {
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let remotes = change.remotes.enumerated().map { "git remote add r\($0) https://github.com/\($1).git" }
    let git = gitShell((["git init -q"] + remotes).joined(separator: " && "), in: root)
    try git.run()
    git.waitUntilExit()
    try #require(git.terminationStatus == 0)
    let repos = JSON.object(Dictionary(uniqueKeysWithValues: change.now.map { ($0, .string(root)) }))

    try withReadyService(host: ["repos": repos]) { _, service, _ in
      let s = session(root, saved: change.saved, started: change.started)
      let result = Result { try onQueue(service) { try service.requireStartRepositories(s) } }

      if let refused = change.refusedFor {
        let error = #expect(throws: APIError.self) { try result.get() }
        #expect(error?.description.contains("was started for \(refused)") == true, "\(String(describing: error))")
      } else {
        try result.get()
      }
    }
  }

  /// The check finds the saved folder in `repos` and reads the remotes of the worktree.
  @Test(.timeLimit(.minutes(2)), arguments: ["Acme/Ledger", "Acme/Charts"])
  func aWorktreeSessionIsCheckedByItsSavedFolderAndItsOwnRemotes(now: String) throws {
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let (folder, tree) = ("\(root)/repo", "\(root)/tree")
    // While `repos` are unchanged, the worktree needs no remote.
    let remote = now == "Acme/Ledger" ? "" : " && git -C tree remote add origin https://github.com/Acme/Ledger.git"
    let git = gitShell("git init -q repo && git init -q tree\(remote)", in: root)
    try git.run()
    git.waitUntilExit()
    try #require(git.terminationStatus == 0)

    try withReadyService(host: ["repos": [now: .string(folder)]]) { _, service, _ in
      let s = session(folder, cwd: tree, saved: ["Acme/Ledger"])

      try onQueue(service) { try service.requireStartRepositories(s) }
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aFolderThatIsNoCheckoutIsRefusedOnceReposChanged() throws {
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    try withReadyService { _, service, _ in
      let s = session(root, saved: ["Acme/Ledger"])

      #expect(throws: APIError.self) { try onQueue(service) { try service.requireStartRepositories(s) } }
    }
  }

  /// A missing answer must not read as a checkout without the remote.
  @Test(.timeLimit(.minutes(2)))
  func aGitThatGivesNoAnswerIsNoRefusal() throws {
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    try withReadyService { _, service, _ in
      let site = try service.remoteSite(.host("mini"))
      service.gitStalls.record(
        SitePath(root, at: site), command: "status", seconds: RemoteSite.commandSeconds, now: nowMs())
      let s = session(root, saved: ["Acme/Ledger"])

      #expect(throws: GitUnanswered.self) { try onQueue(service) { try service.requireStartRepositories(s) } }
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aRemoteReadThatWasNotSentHoldsTheHostsStarts() throws {
    let root = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let ssh = AnswerHookSSH()
    try withReadyService(runtime: ssh.runtime) { _, service, _ in
      let s = session(root, saved: ["Acme/Ledger"])
      service.queue.sync { service.entries["s1"] = Service.Entry(session: s) }
      ssh.beforeSend(where: { $0.contains("remote") }) { try Unsent.shellBusy.refuse(on: $0) }

      #expect(throws: HostUnread.self) { try onQueue(service) { try service.requireStartRepositories(s) } }

      #expect(ssh.ran)
      #expect(service.queue.sync { service.siteHoldsStarts(service.entries["s1"]!, now: nowMs()) })
    }
  }

  /// git prints the real path of the checkout, which `repos` don't name.
  @Test(.timeLimit(.minutes(2)), arguments: ["o/n", "~/src"])
  func aSpawnThroughASymlinkSavesTheRepositoriesOfTheFolderThatReposName(repository: String) throws {
    try withReadyService(host: ["repos": ["o/n": "~/src"]], config: ["sessionNames": ["enabled": false]]) {
      _, service, facts in
      try makeListedCheckout("\(facts.home)/data/src")
      try FileManager.default.createSymbolicLink(
        atPath: "\(facts.home)/src", withDestinationPath: "\(facts.home)/data/src")
      let args: JSON = ["repository": .string(repository), "branch": "b1", "prompt": "hello", "host": "mini"]

      let s = try onLargeStack { try service.spawn(args) }

      let saved = service.queue.sync { service.entries[s.id]?.session.startRepositories?.value }
      #expect(saved == StartRepositories(folder: "\(facts.home)/src", names: ["o/n"]))
    }
  }

  /// The start of an issue, an item, or a report.
  @Test(.timeLimit(.minutes(2)))
  func anItemStartThroughASymlinkSavesTheRepositoriesOfTheFolderThatReposName() throws {
    try withReadyService(host: ["repos": ["o/n": "~/src"]], config: ["sessionNames": ["enabled": false]]) {
      _, service, facts in
      try makeListedCheckout("\(facts.home)/data/src")
      try FileManager.default.createSymbolicLink(
        atPath: "\(facts.home)/src", withDestinationPath: "\(facts.home)/data/src")
      var request = NewSession(path: "", branch: "b1", worktree: true, prompt: "hello")
      var use: SiteKey?
      defer { service.endSiteUse(use) }

      let id = try onLargeStack {
        let place = try service.place(&request, on: .host("mini"), of: "o/n", noun: "issue", use: &use)
        return try service.newItemSession(request, at: place).session.id
      }

      let saved = service.queue.sync { service.entries[id]?.session.startRepositories?.value }
      #expect(saved == StartRepositories(folder: "\(facts.home)/src", names: ["o/n"]))
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [nil, "b1"] as [String?])
  func aNewSessionSavesTheRepositoriesOfTheFolderItAskedFor(branch: String?) throws {
    try withReadyService(host: ["repos": ["o/n": "~/src", "o/other": "~/other"]]) { _, service, facts in
      let src = "\(facts.home)/src"
      try makeListedCheckout(src)

      let s = try onLargeStack { try service.newSession(NewSession(path: "~/src", branch: branch, host: "mini")) }

      let saved = service.queue.sync { service.entries[s.id]?.session.startRepositories?.value }
      #expect(saved == StartRepositories(folder: src, names: ["o/n"]))
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aNewSessionInAFolderThatNoRepositoryHasSavesNone() throws {
    try withReadyService(host: ["repos": ["o/n": "~/src"]]) { _, service, facts in
      try FileManager.default.createDirectory(atPath: "\(facts.home)/plain", withIntermediateDirectories: true)

      let s = try onLargeStack { try service.newSession(NewSession(path: "~/plain", host: "mini")) }

      #expect(service.queue.sync { service.entries[s.id]?.session.startRepositories } == nil)
    }
  }
}
