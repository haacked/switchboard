import Foundation
import SwitchboardCore

/// What a brief's job read from GitHub.
struct PRBriefRead {
  let input: String
  let title: String
  let paths: [String]
  let bodyHash: String
  let diffRead: Bool
}

/// The PR brief that this sbd last started or skipped for a session.
struct PRBriefAttempt {
  let id = UUID()
  let repo: String
  let number: Int
  let head: String
  /// The poller's hash of the description when the attempt started.
  var bodyHash: String?
  /// What the job read before the budget skipped its model call.
  var read: PRBriefRead?
  /// Whether the budget skipped it.
  var skipped = false
  /// Whether its job waits or runs.
  var running = true
  /// Whether it wrote a brief.
  var wrote = false

  init(_ pr: PullRequest) {
    repo = pr.repo
    number = pr.number
    head = pr.headSha
    bodyHash = pr.bodyHash
  }

  func isAtHead(of pr: PullRequest) -> Bool {
    number == pr.number && Dependencies.sameRepo(repo, pr.repo) && head == pr.headSha
  }
}

extension Service {
  /// Starts the brief of the session's open PR when no turn runs and sbd has not tried one at the PR's head. sbd calls
  /// it after each event and tick, and once at startup. It reads only the head, so an agent that edits its description
  /// starts no call. An attempt that the budget skipped starts once the budget returns.
  func briefEndedTurn(_ id: String) {
    guard let e = entries[id], let pr = briefablePR(e), e.facts.currentMergeBrief == nil, !e.facts.triedBriefAtHead,
      !turnRuns(e)
    else { return }
    if let last = e.prBrief, last.isAtHead(of: pr), !last.skipped { return }
    startPRBrief(id, pr)
  }

  /// Starts a brief when the user looks at a session whose brief is missing or out of date, also after a failed
  /// attempt and while a turn runs. The poller can see an edited description later than the brief's own read, which
  /// makes a new brief look out of date. So an attempt that wrote a brief starts again only once the poller sees a
  /// change.
  func userLooksAtPR(_ id: String) {
    guard let e = entries[id], let pr = briefablePR(e), PRBriefSummary(e.facts)?.outOfDate ?? true else { return }
    if let last = e.prBrief, last.running || last.wrote, last.isAtHead(of: pr), last.bodyHash == pr.bodyHash { return }
    // The kept read has the description from before the edit that the user looks at.
    if let last = e.prBrief, let read = last.read, read.bodyHash != pr.bodyHash, last.bodyHash != pr.bodyHash {
      entries[id]?.prBrief?.read = nil
    }
    startPRBrief(id, pr)
  }

  /// The session's PR when sbd may brief it. gh reads GitHub, so a GitLab merge request gets no brief. A session on a
  /// host gets one only for a repo that the host may read.
  private func briefablePR(_ e: Entry) -> PullRequest? {
    guard config.triage.enabled, !loading, let pr = e.facts.pr, pr.state == .open, !GitLab.isMR(pr.id),
      e.session.siteKey.map({ hostMayRead(pr.repo, on: $0.host) }) ?? true
    else { return nil }
    return pr
  }

  private func startPRBrief(_ id: String, _ pr: PullRequest) {
    guard let e = entries[id] else { return }
    let skip = briefSkip(id)
    // A running attempt keeps its place, and a skip is recorded once.
    if skip != nil, let last = e.prBrief, last.running || (last.skipped && last.isAtHead(of: pr)) { return }
    var attempt = PRBriefAttempt(pr)
    if let last = e.prBrief, last.isAtHead(of: pr), let read = last.read {
      attempt.read = read
      // The kept read is as old as this hash, so a look after an edit can start another brief.
      attempt.bodyHash = last.bodyHash
    }
    // A skip records an event, which calls `briefEndedTurn` again.
    entries[id]?.prBrief = attempt
    if let skip { return skipPRBrief(id, attempt, skip) }
    prBriefJobs.addOperation { [self] in runPRBrief(id, attempt) }
  }

  private func briefSkip(_ id: String) -> String? {
    entries[id].flatMap { budgetSkip($0.facts.briefCalls, account: triageAccount(for: id).key) }
  }

  private func skipPRBrief(_ id: String, _ attempt: PRBriefAttempt, _ reason: String) {
    entries[id]?.prBrief?.running = false
    entries[id]?.prBrief?.skipped = true
    record(id, PRBrief.event, .object(eventKey(attempt).merging(["skipped": .string(reason)]) { $1 }))
  }

  private func eventKey(_ attempt: PRBriefAttempt) -> [String: JSON] {
    ["repo": .string(attempt.repo), "pr": .number(Double(attempt.number)), "head": .string(attempt.head)]
  }

  /// The PR of `attempt` while it is still the session's last attempt and its PR is still open at its head. It drops an
  /// attempt whose PR moved on, so that sbd can start another. It runs on the state queue.
  private func currentTarget(_ id: String, _ attempt: PRBriefAttempt) -> PullRequest? {
    guard let e = entries[id], e.prBrief?.id == attempt.id else { return nil }
    guard let pr = briefablePR(e), attempt.isAtHead(of: pr) else {
      entries[id]?.prBrief = nil
      return nil
    }
    return pr
  }

  /// The PR of `attempt` when the budget allows its model call. It records a skip when the budget ran out while the
  /// attempt waited. It runs on the state queue.
  private func affordedTarget(_ id: String, _ attempt: PRBriefAttempt) -> PullRequest? {
    guard let pr = currentTarget(id, attempt) else { return nil }
    if let skip = briefSkip(id) {
      skipPRBrief(id, attempt, skip)
      return nil
    }
    return pr
  }

  /// Reads the PR with gh, calls the model, and records a `mergeBrief` event. It runs off the state queue. It checks
  /// the state and the budget before the reads, because the job may have waited behind many others, and again before
  /// the call.
  private func runPRBrief(_ id: String, _ attempt: PRBriefAttempt) {
    guard let pr = queue.sync(execute: { affordedTarget(id, attempt) }),
      let read = attempt.read ?? readPR(id, attempt, pr),
      let env = queue.sync(execute: { callEnv(id, attempt, read) })
    else { return }
    let call = headlessCall(
      .mergeBrief, session: id, arguments: PRBrief.arguments(model: config.triage.model), input: read.input, env: env,
      folder: home.path, timeout: config.triage.timeoutSeconds
    ) { try JSON(encoding: PRBrief.parse($0, title: read.title, paths: read.paths)).object ?? [:] }
    let source: [String: JSON] = ["bodyHash": .string(read.bodyHash), "diffRead": .bool(read.diffRead)]
    queue.async {
      self.finishPRBrief(
        id, attempt, source.merging(self.briefFields(call, what: "#\(attempt.number) of \(id)")) { $1 })
    }
  }

  /// Reads the PR with two gh requests. It ends the attempt and returns nil when the PR can't be read, is not open, or
  /// has another head.
  private func readPR(_ id: String, _ attempt: PRBriefAttempt, _ polled: PullRequest) -> PRBriefRead? {
    var pr = polled
    let path = "repos/\(pr.repo)/pulls/\(pr.number)"
    let files = ghJSON(["api", "\(path)/files?per_page=100"])?.array
    // The PR comes last, so its head shows a push that landed during the files read.
    let live: JSON
    do { live = try openPull(path) } catch {
      logLine("can't read #\(pr.number) of \(id) for its brief: \(error)")
      queue.async { self.finishPRBrief(id, attempt, [PRBrief.unreadKey: .string("\(error)")]) }
      return nil
    }
    guard live["head"]?["sha"]?.string == attempt.head else {
      // The poller finds the new head, which gets its own brief.
      queue.async { self.finishPRBrief(id, attempt, nil) }
      return nil
    }
    pr.title = live["title"]?.string ?? pr.title
    let body = live["body"]?.string
    let details = MergeDetails.read(body: body ?? "", title: pr.title)
    let diff = files.map { PRDiff.cut($0, changedFiles: live["changed_files"]?.int ?? $0.count) }
    return PRBriefRead(
      input: PRBrief.input(pr, description: details.description, testGaps: details.testGaps, diff: diff),
      title: pr.title, paths: diff?.paths ?? [], bodyHash: PullRequest.hash(body: body), diffRead: diff != nil)
  }

  /// The PR as GitHub's REST API answers it. Throws when gh fails or the PR is not open.
  private func openPull(_ path: String) throws -> JSON {
    guard let pull = JSON.parse(try runGh(["api", path], timeout: 30)), let state = pull["state"]?.string else {
      throw APIError("gh printed no PR")
    }
    guard state == "open" else { throw APIError("the PR is \(state)") }
    return pull
  }

  /// The environment of the attempt's model call, or nil when the call must not run. When the budget skips the call,
  /// the attempt keeps `read`, so the next attempt at this head makes no request. It runs on the state queue.
  private func callEnv(_ id: String, _ attempt: PRBriefAttempt, _ read: PRBriefRead) -> [String: String]? {
    // A look after an edit can have replaced the attempt, and the new one must not get this read.
    guard entries[id]?.prBrief?.id == attempt.id else { return nil }
    entries[id]?.prBrief?.read = read
    guard affordedTarget(id, attempt) != nil else { return nil }
    entries[id]?.prBrief?.read = nil
    return headlessEnv(session: id, account: triageAccount(for: id).account)
  }

  /// Ends the attempt, and records `fields` unless they are nil.
  private func finishPRBrief(_ id: String, _ attempt: PRBriefAttempt, _ fields: [String: JSON]?) {
    if entries[id]?.prBrief?.id == attempt.id {
      entries[id]?.prBrief?.running = false
      entries[id]?.prBrief?.wrote = fields.map { $0["error"] == nil && $0[PRBrief.unreadKey] == nil } ?? false
    }
    guard entries[id] != nil, let fields else { return }
    record(id, PRBrief.event, .object(eventKey(attempt).merging(fields) { $1 }))
  }
}
