import Foundation
import SwitchboardCore

/// A `new` request with a `requestId`, which its client sends again when an earlier try failed or got no answer. The
/// tries with one id make at most one session.
extension Service {
  /// The id of a `new` request and the machine that sent it.
  struct StartKey: Hashable {
    var site: SiteKey?
    var id: String
  }

  /// Runs a `new` request. It waits for an earlier try that still runs, which can take as long as `git worktree add`.
  /// It then returns the session that the earlier try made, and first starts a claude that never started there. When no
  /// try made a session, it makes one. It runs off the state queue.
  func startOnce(_ args: NewSession, origin: RequestOrigin, promptBy: PromptAuthor) throws -> SessionSummary {
    guard let requestId = args.requestId else { return try newSession(args, origin: origin, promptBy: promptBy) }
    guard !requestId.isEmpty, requestId.utf8.count <= 100 else { throw APIError("a requestId has 1 to 100 bytes") }
    let request = try StartRequest(id: requestId, of: args)
    var key = StartKey(id: requestId)
    if case .remote(let site) = origin { key.site = site }
    let done = DispatchGroup()
    done.enter()
    while let earlier = queue.sync(execute: { claimStart(key, done) }) { earlier.wait() }
    defer {
      queue.sync { startsRunning[key] = nil }
      done.leave()
    }

    let made = queue.sync { session(startedBy: request.id, for: origin) }
    if let made, made.startRequest?.digest != request.digest {
      throw APIError(
        "an earlier try of this start made \(made.mention) with other settings. Open that session, or remove it and start again"
      )
    }
    do {
      guard let id = made?.id else {
        return try newSession(args, origin: origin, promptBy: promptBy) { $0.startRequest = Box(request) }
      }
      try finishStart(id, args, promptBy: promptBy)
      return try queue.sync {
        guard entries[id] != nil else { throw APIError("sbd removed \(mention(id)) during its start") }
        return summary(id, for: origin)
      }
    } catch {
      guard let left = queue.sync(execute: { session(startedBy: request.id, for: origin) }) else { throw error }
      throw APIError(
        "sbd made \(left.mention), but couldn't finish its start: \(error). Open it, or send the same start again")
    }
  }

  /// Returns the group of the try that runs under `key`, or nil after it made `done` that group. It runs on the state
  /// queue.
  private func claimStart(_ key: StartKey, _ done: DispatchGroup) -> DispatchGroup? {
    if let earlier = startsRunning[key] { return earlier }
    startsRunning[key] = done
    return nil
  }

  /// The session that a try with the id made. A host sees only its own sessions. It runs on the state queue.
  private func session(startedBy id: String, for origin: RequestOrigin) -> Session? {
    entries.values.first { $0.session.startRequest?.id == id && origin.reaches($0.session.siteKey) }?.session
  }

  /// Starts claude with the request's prompt in the session `id` when no claude ever started there. It runs off the
  /// state queue.
  private func finishStart(_ id: String, _ args: NewSession, promptBy: PromptAuthor) throws {
    guard let session = queue.sync(execute: { unstarted(id) }) else { return }
    let site = self.site(for: session)
    try withSiteUse(site) {
      try awaitSiteToStart(site)
      let snapshot = try freshSnapshot(of: session)
      if session.host == nil { awaitMCPServers() }
      try queue.sync {
        install(snapshot, of: session)
        // The read can show the claude of a start whose answer got lost.
        guard unstarted(id) != nil else { return }
        switch claudeState(id) {
        case .running, .starting: return
        // `launch` refuses an unknown state.
        case .stopped, .unknown: break
        }
        if paneRow(id, .claude) != nil, args.prompt?.isEmpty == false {
          throw APIError("its claude ended, and may have had the first prompt")
        }
        if session.shellClosed != true { try startShell(id) }
        try launch(id, prompt: args.prompt, by: promptBy.by, from: promptBy.from, trigger: .create)
        let named = args.name != nil || !(args.branch ?? "").isEmpty
        queueSessionName(id, prompt: args.prompt, worktree: args.worktree == true, named: named)
      }
    }
  }

  /// The session when sbd never saw its claude start and nothing else will start it: no queued start, no waiting
  /// message, no box that is still being made, and no hold. It runs on the state queue.
  private func unstarted(_ id: String) -> Session? {
    guard let e = entries[id], !e.session.started, e.queuedSince == nil, e.pending.isEmpty, e.session.box == nil,
      e.session.startHold == nil, e.session.pendingPause == nil
    else { return nil }
    return e.session
  }
}
