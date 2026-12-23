import Foundation
import SwitchboardCore

extension Service {
  /// Answers a question about a session's last reply with a `claude` turn that runs outside the session, so neither
  /// the question nor the answer enters the session. The turn can only read, and only in a text copy of the transcript
  /// and in the session's worktree. It records no event, only an `explain` headless call. It runs off the state queue
  /// and takes that queue only to read the session. The turn ends when `clientGone` turns true.
  func explain(_ args: JSON, clientGone: @escaping @Sendable () -> Bool) throws -> JSON {
    func text(_ key: String, max: Int) throws -> String {
      let text = args[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard text.count <= max else { throw APIError("a \(key) is at most \(max) characters") }
      return text
    }
    let question = try text("question", max: Explain.maxQuestion)
    let passage = try text("passage", max: Explain.maxPassage)
    let (id, session, facts, findTranscript, account, env) = try queue.sync {
      let id = try lookup(args)
      let e = entries[id]!
      if let host = e.session.siteKey?.host {
        throw APIError("\(e.session.name) runs on \(host), and sbd can explain only a session on this Mac")
      }
      let account = headlessAccount(of: id)
      return (
        id, e.session, e.facts, transcriptFinder(id), account.key, headlessEnv(session: id, account: account.account)
      )
    }
    guard let conversation = findTranscript(), conversation.exists else {
      throw APIError("\(session.name) has no transcript, so sbd has no reply to explain")
    }
    let reply = try Self.lastReply(of: id, conversation, hooked: facts.lastReply).text
    try requireSignedIn(["account": .string(account)])

    let folder = "\(home.explain)/\(UUID().uuidString)"
    try FileManager.default.createDirectory(
      atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let transcript = "\(folder)/transcript.txt"
    try TranscriptText.write(conversation, to: transcript, cancelled: clientGone)
    let worktree = explainWorktree(session)
    let pr = facts.pr.map {
      Explain.PR(repo: $0.repo, number: $0.number, title: $0.title, description: pullRequestDescription($0))
    }
    if clientGone() { throw APIError("cancelled") }
    let model = config.explain.model
    let call = headlessCall(
      .explain, session: id, arguments: Explain.arguments(model: model, worktree: worktree),
      input: Explain.input(
        question: question, passage: passage.isEmpty ? nil : passage, reply: reply, pr: pr, transcript: transcript,
        worktree: worktree),
      env: env, folder: folder, timeout: min(config.explain.timeoutSeconds, Explain.maxTimeout),
      cancelled: clientGone, parse: { try Explain.parse($0, model: model) })
    do {
      return try JSON(encoding: call.result.get())
    } catch {
      logLine("can't explain the reply of \(id): \(error)")
      throw error
    }
  }

  /// The git worktree that holds the session's folder, or nil when there is none that the turn may read. A removed
  /// folder has none.
  private func explainWorktree(_ session: Session) -> String? {
    // The repository's core.worktree can name any folder. The `.git` entry shows that git's answer is a checkout.
    guard mac.machine.isFolder(session.cwd),
      let toplevel = try? gitOutput(session.cwd, ["rev-parse", "--show-toplevel"], at: mac),
      mac.machine.exists("\(toplevel)/.git")
    else { return nil }
    return Explain.worktree(
      toplevel: toplevel, cwd: realFolder(session.cwd), home: realFolder(mac.userHome()),
      state: realFolder(home.path))
  }

  /// The PR's description from GitHub. When GitHub can't be read, it is the summary of the description that the poller
  /// holds, or nil without one. The poller holds none for a GitLab merge request. It can wait on GitHub.
  private func pullRequestDescription(_ pr: PullRequest) -> String? {
    let body = GitLab.isMR(pr.id) ? nil : github?.readDescription(pr)
    return body ?? pr.mergeDetails?.description
  }
}

extension GitHubPoller {
  func readDescription(_ pr: PullRequest) -> String? {
    var stats = Stats()
    do {
      return try client.request(GitHub.descriptionQuery, ["id": .string(pr.id)], stats: &stats)["data"]?["node"]?[
        "body"]?.string
    } catch {
      logLine("can't read the description of \(pr.repo)#\(pr.number): \(error)")
      return nil
    }
  }
}
