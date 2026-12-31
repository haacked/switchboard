import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

// `mustBeNew` on the start path: a start refuses a branch or a worktree folder that is already there.

private let branch = "robin/new-work"

/// What is in the way of a new worktree on `branch`.
private enum Taken: String, CaseIterable, CustomTestStringConvertible {
  /// The branch, with no worktree.
  case branch
  /// The branch in its own worktree.
  case worktree
  /// The worktree's folder with another branch checked out. `branch` doesn't exist.
  case worktreeOnAnotherBranch
  /// The worktree's folder, which git doesn't know. `branch` doesn't exist.
  case plainFolder
  /// The worktree's folder with nothing in it, which `git worktree add` takes. `branch` doesn't exist.
  case emptyFolder
  /// The branch in a worktree that git lists and whose folder someone deleted.
  case deletedWorktree
  /// The branch in a worktree at another folder.
  case worktreeElsewhere

  /// What a start without `mustBeNew` reuses.
  static let reusable: [Taken] = [.branch, .worktree]
}

/// A repository with one commit on main, and the folder that a worktree on `branch` gets.
private struct Checkout {
  let repo: String
  let folder: String

  /// Every ref, every worktree, and the uncommitted files of `folder`.
  struct State: Equatable {
    var refs: String
    var worktrees: String
    var files: [String: String]?
  }

  init(_ repo: String, in service: Service, at site: any SessionSite) throws {
    self.repo = repo
    try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
    try git(repo, "init", "-q", "-b", "main")
    try git(repo, "commit", "-q", "--allow-empty", "-m", "first")
    folder = try service.worktreeLocation(repo, branch, at: site).dir
  }

  /// Puts `taken` in the way. A branch gets a commit that main lacks, so a branch made again at main differs.
  func put(_ taken: Taken) throws {
    switch taken {
    case .branch, .worktree, .deletedWorktree, .worktreeElsewhere:
      try git(repo, "checkout", "-q", "-b", branch)
      try git(repo, "commit", "-q", "--allow-empty", "-m", "earlier work")
      try git(repo, "checkout", "-q", "main")
      if taken == .worktree || taken == .deletedWorktree { try git(repo, "worktree", "add", "-q", folder, branch) }
      if taken == .deletedWorktree { try FileManager.default.removeItem(atPath: folder) }
      if taken == .worktreeElsewhere { try git(repo, "worktree", "add", "-q", "\(repo)-elsewhere", branch) }
    case .worktreeOnAnotherBranch:
      try git(repo, "worktree", "add", "-q", "-b", "other", folder)
    case .plainFolder, .emptyFolder:
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    if [.worktree, .worktreeOnAnotherBranch, .plainFolder].contains(taken) {
      try "not committed".write(toFile: "\(folder)/draft.txt", atomically: true, encoding: .utf8)
    }
  }

  func state() throws -> State {
    var files: [String: String]?
    if let names = try? FileManager.default.contentsOfDirectory(atPath: folder) {
      files = [:]
      for name in names { files?[name] = (try? String(contentsOfFile: "\(folder)/\(name)", encoding: .utf8)) ?? "" }
    }
    return State(
      refs: try git(repo, "for-each-ref"), worktrees: try git(repo, "worktree", "list", "--porcelain"), files: files)
  }

  /// The commit that `ref` names.
  func commit(_ ref: String) throws -> String { try git(repo, "rev-parse", ref) }
}

/// The config of this Mac, whose sessions run no claude or tmux and use a Claude account below `root`.
private func macConfig(_ root: String) throws -> [String: JSON] {
  let account = "\(root)/account"
  try FileManager.default.createDirectory(atPath: account, withIntermediateDirectories: true)
  try Data("{}".utf8).write(to: URL(fileURLWithPath: "\(account)/.claude.json"))
  let own: [String: JSON] = [
    "claude": "/usr/bin/true", "tmux": "/usr/bin/true", "worktreeRoot": .string("\(root)/trees"),
    "claudeConfigDirs": [.string(account)], "sessionNames": ["enabled": false],
  ]
  return offlineConfig.merging(own) { $1 }
}

private func withCheckout(_ body: (Service, Checkout) throws -> Void) throws {
  let root = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: root) }
  try withService(config: macConfig(root)) { service, _ in
    try body(service, try Checkout("\(root)/repo", in: service, at: service.mac))
  }
}

/// The host mini, whose checkout is a folder of this Mac behind the ssh stand-in.
private func withHostCheckout(_ body: (Service, Checkout) throws -> Void) throws {
  let root = try makeShortTempFolder()
  defer { try? FileManager.default.removeItem(atPath: root) }
  try withReadyService(host: ["worktreeRoot": .string("\(root)/trees")], config: macConfig(root)) { _, service, _ in
    try body(service, try Checkout("\(root)/repo", in: service, at: try service.remoteSite(.host("mini"))))
  }
}

/// Expects the refusal of a taken branch, which names the branch.
private func expectTaken<T>(_ result: Result<T, any Error>, sourceLocation: SourceLocation = #_sourceLocation) {
  switch result {
  case .success(let made): Issue.record("nothing refused the start: \(made)", sourceLocation: sourceLocation)
  case .failure(let error):
    #expect("\(error)".contains("branch \(branch) or its worktree exists"), "\(error)", sourceLocation: sourceLocation)
  }
}

private func savedIds(_ service: Service) throws -> [String] {
  try service.queue.sync { try service.store.sessions().map(\.id) }
}

/// The functions that start a session and take `mustBeNew`.
private enum Entrance: String, CaseIterable, CustomTestStringConvertible {
  case startOnce, startOnceWithARequestId, newSession, startSession

  func start(_ service: Service, _ args: NewSession, mustBeNew: Bool) -> Result<SessionSummary, any Error> {
    var args = args
    if self == .startOnceWithARequestId { args.requestId = "r1" }
    let request = args
    return Result {
      try onLargeStack {
        switch self {
        case .startOnce, .startOnceWithARequestId:
          try service.startOnce(request, origin: .mac, promptBy: .you, mustBeNew: mustBeNew)
        case .newSession: try service.newSession(request, mustBeNew: mustBeNew)
        case .startSession: try service.startSession(request, origin: .mac, mustBeNew: mustBeNew)
        }
      }
    }
  }
}

@Suite struct LocalStartFolderTests {
  // MARK: prepareFolder

  @Test(arguments: Taken.allCases)
  fileprivate func mustBeNewRefusesWhatIsThereAndChangesNothing(_ taken: Taken) throws {
    try withCheckout { service, checkout in
      try checkout.put(taken)
      let before = try checkout.state()

      let result = Result {
        try service.prepareFolder(
          NewSession(path: checkout.repo, branch: branch), at: service.mac, mustBeNew: true)
      }

      expectTaken(result)
      #expect(try checkout.state() == before)
    }
  }

  /// A link whose target is missing reads as no folder, so git refuses it after the branch exists.
  @Test func mustBeNewRefusesABrokenLinkAndRemovesTheBranch() throws {
    try withCheckout { service, checkout in
      try FileManager.default.createDirectory(
        atPath: (checkout.folder as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(
        atPath: checkout.folder, withDestinationPath: "\(checkout.repo)-missing")
      let before = try checkout.state()

      #expect(throws: (any Error).self) {
        try service.prepareFolder(NewSession(path: checkout.repo, branch: branch), at: service.mac, mustBeNew: true)
      }

      #expect(try checkout.state() == before)
    }
  }

  /// Without a branch, the session would run in the checkout itself.
  @Test(arguments: [nil, ""] as [String?])
  func mustBeNewRefusesAStartWithNoBranch(_ branch: String?) throws {
    try withCheckout { service, checkout in
      let args = NewSession(path: checkout.repo, branch: branch)

      let error = #expect(throws: APIError.self) {
        try service.prepareFolder(args, at: service.mac, mustBeNew: true)
      }

      #expect(error.map { "\($0)" }?.contains("name the new branch") == true)
      let reused = try service.prepareFolder(args, at: service.mac, mustBeNew: false)
      #expect(reused.cwd == checkout.repo)
    }
  }

  @Test func mustBeNewMakesAFreeBranchAtItsBase() throws {
    try withCheckout { service, checkout in
      let base = try checkout.commit("main")
      try git(checkout.repo, "commit", "-q", "--allow-empty", "-m", "second")

      let made = try service.prepareFolder(
        NewSession(path: checkout.repo, branch: branch, base: base), at: service.mac, mustBeNew: true)

      #expect(made.cwd == checkout.folder)
      #expect(made.branch == branch)
      #expect(try git(checkout.folder, "branch", "--show-current") == branch)
      #expect(try checkout.commit(branch) == base)
    }
  }

  @Test(arguments: Taken.reusable)
  fileprivate func withoutMustBeNewTheBranchAndItsWorktreeAreReused(_ taken: Taken) throws {
    try withCheckout { service, checkout in
      try checkout.put(taken)
      let before = try checkout.state()

      let made = try service.prepareFolder(
        NewSession(path: checkout.repo, branch: branch), at: service.mac, mustBeNew: false)

      let after = try checkout.state()
      #expect(made.cwd == checkout.folder)
      #expect(made.branch == branch)
      #expect(after.refs == before.refs)
      #expect(try checkout.commit(branch) == git(checkout.folder, "rev-parse", "HEAD"))
      if taken == .worktree { #expect(after == before) }
    }
  }

  // MARK: The start path on this Mac

  @Test(.timeLimit(.minutes(1)), arguments: Entrance.allCases, Taken.reusable)
  fileprivate func aStartThatMustBeNewIsRefusedAndSavesNoSession(_ entrance: Entrance, _ taken: Taken) throws {
    try withCheckout { service, checkout in
      try checkout.put(taken)
      let before = try checkout.state()

      let result = entrance.start(service, NewSession(path: checkout.repo, branch: branch), mustBeNew: true)

      expectTaken(result)
      #expect(try savedIds(service).isEmpty)
      #expect(try checkout.state() == before)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Entrance.allCases)
  fileprivate func aStartReusesTheWorktreeWithoutMustBeNew(_ entrance: Entrance) throws {
    try withCheckout { service, checkout in
      try checkout.put(.worktree)

      let made = try entrance.start(service, NewSession(path: checkout.repo, branch: branch), mustBeNew: false).get()

      #expect(made.cwd == checkout.folder)
      #expect(try savedIds(service) == [made.id])
    }
  }

  /// The session's own branch exists when the request comes again, and the repeat makes no folder. `mustBeNew` is no
  /// part of the request, so a repeat that differs only in it is the same request.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aRepeatOfAStartThatHadToBeNewGetsTheSameSession(repeatMustBeNew: Bool) throws {
    try withCheckout { service, checkout in
      let args = NewSession(path: checkout.repo, branch: branch, requestId: "r1")
      let first = try onLargeStack {
        try service.startOnce(args, origin: .mac, promptBy: .you, mustBeNew: true)
      }

      let again = try onLargeStack {
        try service.startOnce(args, origin: .mac, promptBy: .you, mustBeNew: repeatMustBeNew)
      }

      #expect(again.id == first.id)
      #expect(try savedIds(service) == [first.id])
    }
  }

  /// A client can't send `mustBeNew`, so a `new` that names it reuses the worktree.
  @Test(.timeLimit(.minutes(1)))
  func aNewRequestThatNamesMustBeNewReusesTheWorktree() throws {
    try withCheckout { service, checkout in
      try checkout.put(.worktree)

      let answer = service.handleOnLargeStack(
        Request(op: "new", args: ["path": .string(checkout.repo), "branch": .string(branch), "mustBeNew": true]))

      #expect(answer.ok, "\(answer.error ?? "")")
      #expect(answer.result?["cwd"]?.string == checkout.folder)
    }
  }

  // MARK: Items and hosts

  /// A session on a work item gets a worktree of its own on either machine, also when the caller passes no `mustBeNew`.
  @Test(.timeLimit(.minutes(2)), arguments: [nil, "mini"] as [String?], Taken.reusable)
  fileprivate func aStartOnAnItemIsRefusedWithoutMustBeNew(_ host: String?, _ taken: Taken) throws {
    try (host == nil ? withCheckout : withHostCheckout) { service, checkout in
      try checkout.put(taken)
      let before = try checkout.state()
      let args = NewSession(
        path: checkout.repo, branch: branch, host: host, item: WorkItemRef(source: "fixture", id: "SEC-12"))

      let result = Result { try onLargeStack { try service.newSession(args) } }

      expectTaken(result)
      #expect(try savedIds(service).isEmpty)
      #expect(try checkout.state() == before)
    }
  }

  /// sbd can't read the branches of a box that doesn't exist yet.
  @Test func aStartOnAPerSessionBoxThatMustBeNewIsRefused() throws {
    let hosts: [String: JSON] = ["boxes": ["kind": "hogli", "layout": "perSession"]]
    try withService(config: offlineConfig.merging(["hosts": .object(hosts)]) { $1 }) { service, _ in
      let args = NewSession(path: "~/ledger", branch: branch, host: "boxes")

      let error = #expect(throws: APIError.self) { try service.newSession(args, mustBeNew: true) }

      #expect(error.map { "\($0)" }?.contains("can't check that the branch is new on boxes") == true)
      let saved = try savedIds(service)
      #expect(saved.isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: Taken.reusable)
  fileprivate func aStartOnAHostThatMustBeNewIsRefused(_ taken: Taken) throws {
    try withHostCheckout { service, checkout in
      try checkout.put(taken)
      let before = try checkout.state()
      let args = NewSession(path: checkout.repo, branch: branch, host: "mini")

      let result = Result { try onLargeStack { try service.newSession(args, mustBeNew: true) } }

      expectTaken(result)
      #expect(try savedIds(service).isEmpty)
      #expect(try checkout.state() == before)
    }
  }
}
