import Foundation
import SwitchboardCore

/// The machine that a start of a tracker's item names.
enum StartTarget {
  /// This Mac, in the checkout at `path`, or in the one that sbd finds for the item's repository.
  case mac(path: String?)
  /// A host of config.json, in the checkout that its `repos` name.
  case host(String)

  init(_ args: JSON) throws {
    let path = args["path"]?.string
    if let value = args["host"], value != .null, value.string == nil {
      throw APIError("host is the name of a host, not \(value.text)")
    }
    guard let host = try SessionHost.choose(named: args["host"]?.string, parent: nil, origin: .mac) else {
      self = .mac(path: path)
      return
    }
    guard path == nil else {
      throw APIError(
        "a start on \(host) uses the checkout that the repos of \(host) name, so it takes no folder")
    }
    self = .host(host)
  }

  /// nil for this Mac.
  var host: String? {
    if case .host(let host) = self { host } else { nil }
  }
}

/// Where a start that passed the checks makes its worktree.
struct StartPlace {
  var site: any SessionSite
  /// The checkout that the worktree starts from.
  var checkout: String
  /// The folder of the new worktree.
  var folder: String
  /// The repositories that the host's `repos` give the folder that they name for the checkout. nil on this Mac.
  var startRepositories: Box<StartRepositories>?
}

/// The checks and the start that every source shares for a session on one of its items.
extension Service {
  /// Refuses a first prompt that is longer than claude's argument can be on the target. `blamed` names what made the
  /// prompt. A caller runs it before `place`, because the wait there can start a stopped devbox.
  func refuseLongPrompt(_ prompt: String, from blamed: String, noun: String, on target: StartTarget) throws {
    let most = target.host == nil ? WorkItems.maxPrompt : WorkItems.maxHostPrompt
    let bytes = prompt.utf8.count
    guard bytes > most else { return }
    let place = target.host.map { " on \($0)" } ?? ""
    throw APIError(
      "\(blamed) gives this \(noun) a first prompt of \(bytes) bytes, and claude starts with at most \(most)\(place)")
  }

  /// Points the request at the target's checkout of `repository`, once every check of this Mac or the host passed. A
  /// caller runs it before it claims the item. The caller ends `use` after the start, so sbd doesn't close the idle
  /// link between the checks and the start. `noun` is what the source calls an item, such as `report`.
  func place(
    _ request: inout NewSession, on target: StartTarget, of repository: String?, noun: String, use: inout SiteKey?
  ) throws -> StartPlace {
    let branch = request.branch ?? ""
    try requireBranchName(branch)
    switch target {
    case .mac(let path):
      let place = try worktreeCheckout(of: repository, path: path, branch: branch)
      request.path = place.checkout
      // `newSession` makes the same check, but only after the claim, which a takeover takes from its holder.
      let placed = request
      _ = try queue.sync { try codexFolderForNew(placed) }
      return place
    case .host(let host):
      let site = try sharedSite(ofHost: host, noun: noun)
      use = beginSiteUse(site)
      request.host = host
      let place = try worktreeCheckout(
        of: repository, branch: branch, group: request.group, onHost: host, at: site, noun: noun)
      request.path = place.checkout
      return place
    }
  }

  /// The site of a host that its sessions share. A perSession host has no devbox to check before the claim.
  private func sharedSite(ofHost host: String, noun: String) throws -> RemoteSite {
    guard try !isPerSession(host) else {
      throw APIError(
        "\(host) makes a new devbox for each session, so sbd can't check the devbox before it claims the \(noun)")
    }
    return try hostSite(host)
  }

  /// The place on the host of a new worktree on `branch`. It returns only when the host answered every command on one
  /// connection, and the answers show a checkout of `repository` where `requireNewBranch` passes. The checks that need
  /// no answer from the host come first, because the wait for the site can start a stopped devbox.
  private func worktreeCheckout(
    of repository: String?, branch: String, group: String?, onHost host: String, at site: RemoteSite, noun: String
  ) throws -> StartPlace {
    guard let repository else {
      throw APIError("the \(noun) names no repository, so sbd can't find its checkout on \(host)")
    }
    let configured = try configuredCheckout(
      of: repository, in: hostConfig(host).repos, onHost: host, hint: "Add it to those repos")
    try queue.sync {
      try refuseGroup(of: probeSession(parent: nil, group: group), onHost: host)
    }
    for path in [configured, site.config.worktreeRoot] { try site.refuseOtherHome(path) }
    try awaitSiteToStart(site)
    let startRepositories = try startRepositories(at: configured, on: site)
    return try site.scoped("the checkout of \(repository)") { scope in
      let checkout = try hostCheckout(configured, of: repository, onHost: host, at: scope.site)
      // The scope's site refuses every command once the link leaves its connection, so the place gets the host's own.
      return StartPlace(
        site: site, checkout: checkout, folder: try requireNewBranch(branch, in: checkout, at: scope.site),
        startRepositories: startRepositories)
    }
  }

  /// Refuses a branch or a worktree folder that exists, and a branch that git can't make. It returns the folder that
  /// the branch's worktree gets.
  func requireNewBranch(_ branch: String, in checkout: String, at site: any SessionSite) throws -> String {
    let place = site.hostName.map { "\(checkout) on \($0)" } ?? checkout
    guard let folder = try freeWorktreeFolder(checkout, branch, at: site) else {
      throw APIError("branch \(branch) or its worktree exists in \(place)")
    }
    // git can't make `a/b` next to a branch `a` or `a/b/c`. `verify` without a value means that the ref must not
    // exist. git prepares the ref as for a new branch, and then changes nothing. It runs `reference-transaction` hooks
    // for `verify` too.
    let probe = ["-c", "core.hooksPath=/dev/null", "update-ref", "--stdin"]
    let r = try runGit(checkout, probe, at: site, input: Data("verify refs/heads/\(branch)\n".utf8))
    guard r.status == 0 else { throw APIError("git can't make the branch \(branch) in \(place): \(r.problem)") }
    return folder
  }

  /// Makes an item's session at the place that `place` returned for the request. `unanswered` is set when the host gave
  /// no answer after sbd saved the session. Claude may then run with the item's prompt, so a claim has to stay. A start
  /// that was not sent throws, because no claude runs.
  func newItemSession(
    _ request: NewSession, at place: StartPlace, configure: (inout Session) -> Void = { _ in }
  ) throws -> (session: SessionSummary, unanswered: HostUnread?) {
    var id: String?
    do {
      let made = try newSession(request) {
        id = $0.id
        if let startRepositories = place.startRepositories { $0.startRepositories = startRepositories }
        configure(&$0)
      }
      return (made, nil)
    } catch let unread as HostUnread where !unread.unsent {
      guard let id, let made = queue.sync(execute: { entries[id] == nil ? nil : summary(id) }) else { throw unread }
      return (made, unread)
    }
  }

  /// The error of a start whose host gave no answer after sbd saved the session. `keeps` names what sbd keeps for the
  /// session in the tracker, and `undo` says how the user takes the start back.
  func unansweredStartError(
    of session: SessionSummary, noun: String, _ unread: HostUnread, keeps: String?, undo: String
  ) -> APIError {
    let name = queue.sync { mention(session.id) }
    let kept = keeps.map { " and keeps \($0)" } ?? ""
    return APIError(
      "sbd made \(name) for the \(noun)\(kept), but \(WorkItems.unansweredStart): \(unread). Open the session to check that claude has its first prompt, or \(undo)"
    )
  }

  /// The error of a start that failed after sbd saved the session, such as at a pane that tmux didn't make. `session`
  /// is the session's `mention`, and `undo` says how the user can start the item again.
  func failedStartError(of session: String, noun: String, _ error: any Error, undo: String) -> APIError {
    APIError("sbd made \(session) for the \(noun), but \(WorkItems.failedStart): \(error). \(undo)")
  }
}
