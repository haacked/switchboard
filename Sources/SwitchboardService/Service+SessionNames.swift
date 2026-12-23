import Foundation
import SwitchboardCore

/// The model call that says what a new session is for, and names the session when it started without a name.
extension Service {
  /// Queues the call that writes the session's goal and name from its first
  /// prompt, when the prompt has text and `sessionNames` is on. The session
  /// keeps its fallback name until the answer comes, and the call never
  /// delays the start. With `worktree`, sbd made the folder, so the call
  /// doesn't read its branch. With `named`, the caller chose the session's
  /// name or branch, so sbd keeps only the goal, and the call reads only the
  /// prompt. Runs on the state queue.
  func queueSessionName(_ id: String, prompt: String?, worktree: Bool, named: Bool = false) {
    let settings = config.sessionNames
    guard let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, settings.enabled,
      let session = entries[id]?.session, session.kind == .work
    else { return }
    let account = triageAccount(for: id)
    guard quota.hasBudget(account: account.key) else {
      record(id, SessionNamer.event, ["skipped": .string("no quota left for \(account.key)")])
      return
    }
    if !named { entries[id]?.pendingName = session.name }
    let env = headlessEnv(session: id, account: account.account)
    let (site, cwd) = (site(for: session), session.cwd)
    let issue = named ? nil : session.issue
    let branch = worktree || named ? nil : session.branch
    nameJobs.addOperation { [self] in
      let repository = named ? nil : githubRepository(cwd, at: site)
      let input = SessionNamer.input(
        prompt: prompt, repository: repository, branch: branch,
        issue: SessionNamer.issue(issue, repository: repository))
      let call = headlessCall(
        .sessionName, session: id, arguments: SessionNamer.arguments(model: settings.model), input: input, env: env,
        folder: home.path, timeout: settings.timeoutSeconds
      ) { try SessionNamer.parse($0, named: named) }
      waitAtGate("hold-session-name")
      queue.async { [self] in finishSessionName(id, call, named: named) }
    }
  }

  /// Gives the session the model's name, made unique, when nothing renamed
  /// the session since the call was queued. With `named`, the caller chose
  /// the session's name or branch, so it never renames the session. It
  /// records one `session-name` event for a session that still exists. The
  /// event holds the model's goal also when the name is not used. Runs on the
  /// state queue.
  func finishSessionName(_ id: String, _ call: HeadlessOutcome<SessionNamer.Answer>, named: Bool = false) {
    guard let entry = entries[id] else {
      logLine("dropping the name and goal for \(id): the session was removed")
      return
    }
    let fallback = entry.pendingName
    entries[id]?.pendingName = nil
    var data = call.reply?.eventFields ?? [:]
    defer { record(id, SessionNamer.event, .object(data)) }
    if case .success(let answer) = call.result, let goal = answer.goal { data["goal"] = .string(goal) }
    guard named || (fallback != nil && entry.session.name == fallback) else {
      data["skipped"] = "renamed"
      return
    }
    let name: String
    switch call.result {
    case .success(let answer):
      guard !named, let given = answer.name else { return }
      name = given
    case .failure(let error):
      logLine("can't write the name and goal of \(id): \(error)")
      data["error"] = .string("\(error)")
      return
    }
    let others = entries.values.filter { $0.session.id != id }.map { ($0.session.id, $0.session.name) }
    let free = SessionNamer.unique(name) { (try? resolveRef($0, "session", others + [(id, $0)])) == id }
    guard let free else {
      data["skipped"] = "no free name"
      return
    }
    do {
      try renameSession(id, to: free)
      data["name"] = .string(free)
      data["from"] = .string(entry.session.name)
    } catch {
      data["error"] = .string("\(error)")
    }
  }
}
