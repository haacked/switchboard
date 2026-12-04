import Foundation
import SwitchboardCore
import os

/// Looks up and reads GitLab merge requests. The token comes from `glab`, or
/// from `GITLAB_TOKEN` in config.json's `env`, or from the process environment
/// for the host that variable applies to. A failure of one merge request or
/// lookup is logged once, until that same read or lookup succeeds. GitHub's requests are
/// caught around these calls, and the GitHub error is rethrown after the
/// merge requests are read.
extension GitHubPoller {
  /// The node id of each key's merge request, or nil when the project has
  /// none. A key whose request failed is left out, so the next poll asks again.
  /// Up to `gitlabReadCap` keys are looked up at once.
  func lookUpGitLab(_ keys: [PRKey]) -> [PRKey: String?] {
    let answers = together(keys) { [self] key -> String?? in
      do {
        let id: String?
        switch key {
        case .gitlabBranch(let host, let project, let branch, let source):
          id = try gitlabBranchID(host: host, project: project, branch: branch, source: source)
        case .gitlabNumber(let host, let project, let number):
          id = try gitlabNumberID(host: host, project: project, number: number)
        case .branch, .number:
          return nil
        }
        gitlabClient.forget(lookup: key)
        return .some(id)
      } catch {
        gitlabClient.logFailure(key, error)
        return nil
      }
    }
    var found: [PRKey: String?] = [:]
    for (key, answer) in zip(keys, answers) {
      if let answer { found[key] = answer }
    }
    return found
  }

  /// How many GitLab lookups or reads one poll runs at once. Each one is a few requests, and they used to run one
  /// after another on the poller queue, ahead of the GitHub reads.
  private static let gitlabReadCap = 4

  /// Reads each merge request and stores it. Returns the ids GitLab reports
  /// gone. A merge request whose read fails in another way keeps its last read.
  /// A merge request in `reviewed` also reads its notes back to the time it
  /// maps to. The notes read comes first, so a note after a merge that the read
  /// of the merge request missed can't count. A merge request whose notes read
  /// fails joins `gitlabNotesUnread`. More than one read runs at once, up to `gitlabReadCap`. The caller
  /// stores the results.
  func readGitLab(_ ids: [String], now: Int64, reviewed: [String: Int64] = [:]) -> Set<String> {
    let reads = together(ids) { [self] in readOne($0, notesSince: reviewed[$0]) }
    var gone: Set<String> = []
    for read in reads {
      switch read {
      case .gone(let id):
        gone.insert(id)
      case .stored(let pr, let notesRead):
        store(pr, comments: [], polled: now)
        if notesRead { gitlabNotesUnread.remove(pr.id) } else { gitlabNotesUnread.insert(pr.id) }
      case .skipped:
        break
      }
    }
    return gone
  }

  private enum GitLabRead {
    case gone(String)
    /// `notesRead` is false when the read needed the notes and could not read all of them.
    case stored(PullRequest, notesRead: Bool)
    case skipped
  }

  /// `work` for each item, in the items' order. One item runs on the caller. More run off the caller's queue, up to
  /// `gitlabReadCap` at once, and the caller waits for all of them, so `work` must not need the poller queue.
  private func together<Item, Answer: Sendable>(_ items: [Item], _ work: @escaping (Item) -> Answer) -> [Answer] {
    guard items.count > 1 else { return items.map(work) }
    let queue = DispatchQueue(label: "sbd.gitlab-read", attributes: .concurrent)
    let gate = DispatchSemaphore(value: Self.gitlabReadCap)
    let found = OSAllocatedUnfairLock(initialState: [Answer?](repeating: nil, count: items.count))
    let group = DispatchGroup()
    for (index, item) in items.enumerated() {
      // Waiting here, not in the block, keeps an item that waits its turn from holding a thread.
      gate.wait()
      group.enter()
      queue.async {
        let answer = work(item)
        found.withLock { $0[index] = answer }
        gate.signal()
        group.leave()
      }
    }
    group.wait()
    return found.withLock { $0.compactMap { $0 } }
  }

  private func readOne(_ id: String, notesSince: Int64?) -> GitLabRead {
    guard let ref = GitLab.ref(id) else { return .skipped }
    let logKey = "read \(id)"
    do {
      let notes = notesSince.flatMap { gitlabNotes(ref, id: id, since: $0) }
      let (status, json) = try gitlabClient.get(ref.host, GitLab.apiPath(project: ref.project, number: ref.number))
      if status == 404 {
        gitlabClient.forget(logKey)
        return .gone(id)
      }
      guard status == 200, let json else {
        gitlabClient.logOnce(logKey, "gitlab: \(ref.project)!\(ref.number) answered \(status) \(GitHub.message(json))")
        return .skipped
      }
      let approvals = gitlabApprovals(ref, id: id)
      let project = try gitlabProject(ref.host, ref.project)
      guard
        let pr = GitLab.pullRequest(
          mr: json, approvals: approvals, notes: notes, host: ref.host, project: ref.project,
          defaultBranch: project?.defaultBranch, mergeTrain: project?.mergeTrains == true)
      else { return .skipped }
      gitlabClient.forget(logKey)
      return .stored(pr, notesRead: notesSince == nil || notes != nil)
    } catch {
      gitlabClient.logOnce(logKey, "gitlab: \(ref.project)!\(ref.number): \(error)")
      return .skipped
    }
  }

  /// Merges the merge request when its head is still `pr.headSha`. GitLab
  /// refuses the merge otherwise. Returns by throwing GitLab's error.
  func mergeGitLab(_ pr: PullRequest) throws {
    guard let ref = GitLab.ref(pr.id) else { throw APIError("\(pr.url) is not a GitLab merge request") }
    let (status, json) = try gitlabClient.send(
      ref.host, "\(GitLab.apiPath(project: ref.project, number: ref.number))/merge", method: "PUT",
      body: .object(["sha": .string(pr.headSha)]))
    guard status == 200 || status == 201 else {
      throw APIError("GitLab answered \(status) \(GitHub.message(json))")
    }
  }

  private func gitlabBranchID(host: String, project: String, branch: String, source: String) throws -> String? {
    // The source project is the one the session pushes to. Another fork can
    // have an open merge request from a branch of the same name.
    guard let sourceID = try gitlabProject(host, source)?.id else { return nil }
    let opened = try gitlabMergeRequests(host: host, project: project, branch: branch, state: "opened")
    // Another fork's open merge request must not hide this project's merged one.
    let chosen: JSON?
    if let open = GitLab.choose(opened, sourceProjectID: sourceID) {
      chosen = open
    } else {
      let all = try gitlabMergeRequests(host: host, project: project, branch: branch, state: "all")
      chosen = GitLab.choose(all, sourceProjectID: sourceID)
    }
    guard let mr = chosen, let number = mr["iid"]?.int else { return nil }
    return GitLab.page(host: host, project: project, number: number)
  }

  private func gitlabNumberID(host: String, project: String, number: Int) throws -> String? {
    let (status, _) = try gitlabClient.get(host, GitLab.apiPath(project: project, number: number))
    if status == 404 { return nil }
    guard status == 200 else { throw APIError("GitLab \(host) \(project)!\(number) answered \(status)") }
    return GitLab.page(host: host, project: project, number: number)
  }

  private func gitlabMergeRequests(host: String, project: String, branch: String, state: String) throws -> [JSON] {
    var found: [JSON] = []
    for page in 1...Self.gitlabBranchPages {
      let (status, json) = try gitlabClient.get(
        host, "\(GitLab.apiPath(project: project))/merge_requests",
        [
          "source_branch": branch, "state": state, "scope": "all", "order_by": "created_at", "sort": "desc",
          "per_page": "\(Self.gitlabPageSize)", "page": "\(page)",
        ])
      if status == 404 { return found }
      guard status == 200, let list = json?.array else {
        throw APIError("GitLab \(host) \(project) merge requests answered \(status) \(GitHub.message(json))")
      }
      found += list
      if list.count < Self.gitlabPageSize { break }
    }
    return found
  }

  /// A branch name that other forks reuse can fill several pages, so the lookup reads up to this many.
  static let gitlabBranchPages = 5
  static let gitlabPageSize = 100

  /// The project's id, default branch, and whether it uses a merge train, or
  /// nil when GitLab has no such project. A cached answer lasts one idle poll.
  /// The default branch is what blocks a merge request that targets another
  /// branch. A merge train keeps the Merge button hidden, because the merge
  /// API merges at once and skips the train.
  private func gitlabProject(_ host: String, _ project: String) throws -> GitLabProjectInfo? {
    let key = "\(host)\n\(project.lowercased())"
    let now = nowMs()
    if let info = gitlabProjects.withLock({ $0[key] }), now - info.readAt < settings.idleMs { return info }
    let (status, json) = try gitlabClient.get(host, GitLab.apiPath(project: project))
    if status == 404 { return nil }
    guard status == 200, let id = json?["id"]?.int else {
      throw APIError("GitLab \(host) projects/\(project) answered \(status) \(GitHub.message(json))")
    }
    let info = GitLabProjectInfo(
      id: id, defaultBranch: json?["default_branch"]?.string,
      mergeTrains: json?["merge_trains_enabled"]?.bool == true, readAt: now)
    gitlabProjects.withLock { $0[key] = info }
    return info
  }

  /// The merge request's notes from the newest back to the first one at or
  /// before `since`, or nil when a read failed or `gitlabBranchPages` pages
  /// don't reach back that far.
  private func gitlabNotes(_ ref: GitLab.Ref, id: String, since: Int64) -> JSON? {
    var notes: [JSON] = []
    for page in 1...Self.gitlabBranchPages {
      let query = [
        "sort": "desc", "order_by": "created_at", "per_page": "\(Self.gitlabPageSize)", "page": "\(page)",
      ]
      guard let list = gitlabRead(ref, id: id, "notes", query, valid: { $0.array != nil })?.array else { return nil }
      notes += list
      let oldest = list.compactMap { $0["created_at"]?.string.flatMap(SwitchboardCore.Transcript.milliseconds) }.min()
      if list.count < Self.gitlabPageSize || oldest.map({ $0 <= since }) == true {
        gitlabClient.forget("notes \(id)")
        return .array(notes)
      }
    }
    gitlabClient.logOnce(
      "notes \(id)", "gitlab: notes for \(ref.project)!\(ref.number) go back further than \(notes.count) notes")
    return nil
  }

  /// The approvals object, or nil when the read failed. A 404 means the
  /// merge request needs no approval rules.
  private func gitlabApprovals(_ ref: GitLab.Ref, id: String) -> JSON? {
    gitlabRead(
      ref, id: id, "approvals", missing: .object(["approvals_required": .number(0), "approved": .bool(false)]))
  }

  /// The merge request's `what` endpoint, `missing` when it answers 404, or nil when the read failed or the
  /// answer isn't `valid`. A failure logs once, until a read of the same endpoint of the same merge request
  /// succeeds.
  private func gitlabRead(
    _ ref: GitLab.Ref, id: String, _ what: String, _ query: [String: String] = [:], missing: JSON? = nil,
    valid: (JSON) -> Bool = { _ in true }
  ) -> JSON? {
    let logKey = "\(what)\(query["page"].map { " page \($0)" } ?? "") \(id)"
    do {
      let (status, json) = try gitlabClient.get(
        ref.host, "\(GitLab.apiPath(project: ref.project, number: ref.number))/\(what)", query)
      if status == 404, let missing {
        gitlabClient.forget(logKey)
        return missing
      }
      guard status == 200, let json, valid(json) else {
        gitlabClient.logOnce(logKey, "gitlab: \(what) for \(ref.project)!\(ref.number) answered \(status)")
        return nil
      }
      gitlabClient.forget(logKey)
      return json
    } catch {
      gitlabClient.logOnce(logKey, "gitlab: \(what) for \(ref.project)!\(ref.number): \(error)")
      return nil
    }
  }
}
