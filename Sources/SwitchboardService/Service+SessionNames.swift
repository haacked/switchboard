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
    let (site, cwd, issue) = (site(for: session), session.cwd, session.issue)
    let branch = worktree ? nil : session.branch
    nameJobs.addOperation { [self] in
      func ask<T>(_ input: String, parse: (String) throws -> T) -> HeadlessOutcome<T> {
        let call = headlessCall(
          .sessionName, session: id, arguments: SessionNamer.arguments(model: settings.model), input: input, env: env,
          folder: home.path, timeout: settings.timeoutSeconds, parse: parse)
        waitAtGate("hold-session-name")
        return call
      }
      if named {
        let input = SessionNamer.input(prompt: prompt, repository: nil, branch: nil, issue: nil)
        let call = ask(input, parse: SessionNamer.parseGoal)
        queue.async { [self] in finishSessionGoal(id, call) }
        return
      }
      let repository = githubRepository(cwd, at: site)
      let issue = SessionNamer.issue(issue, repository: repository)
      let input = SessionNamer.input(prompt: prompt, repository: repository, branch: branch, issue: issue)
      let call = ask(input, parse: SessionNamer.parse)
      queue.async { [self] in finishSessionName(id, call) }
    }
  }

  /// Records one `session-name` event with the goal of a session whose name
  /// the caller chose, if the session still exists. It never renames the
  /// session. Runs on the state queue.
  func finishSessionGoal(_ id: String, _ call: HeadlessOutcome<String?>) {
    guard entries[id] != nil else {
      logLine("dropping the goal for \(id): the session was removed")
      return
    }
    var data = call.reply?.eventFields ?? [:]
    switch call.result {
    case .success(let goal): data["goal"] = goal.map(JSON.string)
    case .failure(let error):
      logLine("can't write the goal of \(id): \(error)")
      data["error"] = .string("\(error)")
    }
    record(id, SessionNamer.event, .object(data))
  }

  /// Gives the session the model's name, made unique, when nothing renamed
  /// the session since the call was queued. It records one `session-name`
  /// event for a session that still exists. The event holds the model's goal
  /// also when the name is not used. Runs on the state queue.
  func finishSessionName(_ id: String, _ call: HeadlessOutcome<SessionNamer.Answer>) {
    guard let entry = entries[id] else {
      logLine("dropping the name for \(id): the session was removed")
      return
    }
    let fallback = entry.pendingName
    entries[id]?.pendingName = nil
    var data = call.reply?.eventFields ?? [:]
    defer { record(id, SessionNamer.event, .object(data)) }
    if case .success(let answer) = call.result, let goal = answer.goal { data["goal"] = .string(goal) }
    guard let fallback, entry.session.name == fallback else {
      data["skipped"] = "renamed"
      return
    }
    let name: String
    switch call.result {
    case .success(let answer): name = answer.name
    case .failure(let error):
      logLine("can't name \(id): \(error)")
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
