import Foundation
import SwitchboardCore

/// A `new` request with a `requestId`, which its client sends again when an earlier try failed or got no answer. The
/// tries with one id make at most one session.
extension Service {
  /// Runs a `new` request. It waits for an earlier try that still runs, which can take as long as `git worktree add`.
  /// It then returns the session that the earlier try made, and first starts a claude that never started there. When no
  /// try made a session, it makes one. It runs off the state queue.
  ///
  /// `approved` marks the start that a `localStart` card's allow makes. Its branch and its worktree must be new, as
  /// `mustBeNew` of `startSession` says, but the session of an earlier try is still returned. A host picks the ids of its
  /// own requests, so neither a session on a host nor a running `new` counts as a try of that start.
  func startOnce(
    _ args: NewSession, origin: RequestOrigin, promptBy: PromptAuthor, approved: Bool = false
  ) throws -> SessionSummary {
    guard let requestId = args.requestId else {
      return try newSession(args, origin: origin, promptBy: promptBy, mustBeNew: approved)
    }
    guard !requestId.isEmpty, requestId.utf8.count <= 100 else { throw APIError("a requestId has 1 to 100 bytes") }
    let request = try StartRequest(id: requestId, of: args)
    let key = StartKey(id: requestId, approved: approved)
    let done = DispatchGroup()
    done.enter()
    while let earlier = queue.sync(execute: { claimStart(key, done) }) { earlier.wait() }
    defer {
      queue.sync { startsRunning[key] = nil }
      done.leave()
    }

    let made = queue.sync { session(startedBy: request, for: origin, approved: approved) }
    if let made, made.startRequest?.digest != request.digest {
      throw APIError(
        "an earlier try of this start made \(made.mention) with other settings. Open that session, or remove it and start again"
      )
    }
    do {
      guard let id = made?.id else {
        return try newSession(args, origin: origin, promptBy: promptBy, mustBeNew: approved) {
          $0.startRequest = Box(request)
        }
      }
      try finishStart(id, args, promptBy: promptBy)
      return try queue.sync {
        guard entries[id] != nil else { throw APIError("sbd removed \(mention(id)) during its start") }
        return summary(id, for: origin)
      }
    } catch {
      guard let left = queue.sync(execute: { session(startedBy: request, for: origin, approved: approved) }) else {
        throw error
      }
      let next = hasPrompt(args) ? "and check that claude has the first prompt" : "to continue"
      throw APIError("sbd made \(left.mention), but couldn't finish its start: \(error). Open that session \(next)")
    }
  }

  /// Names a start that runs. A host and this Mac can send the same `new` request, so the key holds no origin. An
  /// approved start has a key of its own, so that no request can hold it up.
  struct StartKey: Hashable {
    var id: String
    var approved: Bool
  }

  /// Returns the group of the try that runs with the key, or nil after it made `done` that group. It runs on the state
  /// queue.
  private func claimStart(_ key: StartKey, _ done: DispatchGroup) -> DispatchGroup? {
    if let earlier = startsRunning[key] { return earlier }
    startsRunning[key] = done
    return nil
  }

  /// The session that a try of the request made. A host sees only its own sessions, so a host and this Mac can each
  /// make a session with one id, and this Mac reaches both. The one with the request's settings is then the session.
  /// A host's request names that host, so two sessions that an origin reaches never have the same id and settings.
  /// When none has the settings, this returns a session with other settings, which the caller refuses. With `approved`,
  /// it returns `approvedSession`. It runs on the state queue.
  private func session(startedBy request: StartRequest, for origin: RequestOrigin, approved: Bool) -> Session? {
    if approved { return approvedSession(request.id) }
    let made = entries.values.map(\.session)
      .filter { $0.startRequest?.id == request.id && origin.reaches($0.siteKey) }
      .sorted { $0.id < $1.id }
    return made.first { $0.startRequest?.digest == request.digest } ?? made.first
  }

  /// The session that the approved start with the id made. A host picks the ids of its own sessions, so only a session
  /// on this Mac counts. It runs on the state queue.
  func approvedSession(_ requestId: String) -> Session? {
    entries.values.first { $0.session.siteKey == nil && $0.session.startRequest?.id == requestId }?.session
  }

  /// Starts claude with the request's prompt in the session `id` when no claude ever started there. When claude started
  /// or may have had the prompt, or something else will start it, this throws unless the prompt went out. It runs off
  /// the state queue.
  func finishStart(_ id: String, _ args: NewSession, promptBy: PromptAuthor) throws {
    guard let session = try queue.sync(execute: { try sessionToStart(id, args.prompt) }) else { return }
    let site = self.site(for: session)
    try withSiteUse(site) {
      try awaitSiteToStart(site)
      // A read of this Mac's panes that failed gives nil. The panes that sbd holds are then older than this request.
      guard let read = try freshSnapshot(of: session) else {
        throw APIError("sbd couldn't read the panes of this Mac")
      }
      // This read comes after the panes' read. In the other order, claude could get the prompt and end between them.
      let mayHavePrompt = try hasPrompt(args) && mayHaveHadFirstPrompt(id, at: site)
      if session.host == nil { awaitMCPServers() }
      try queue.sync {
        install(read, of: session)
        // The read can show the claude of a start whose answer got lost. The session can have changed during the read.
        guard let current = try sessionToStart(id, args.prompt) else { return }
        switch claudeState(id) {
        case .running, .starting: return try requirePromptSent(id, args.prompt, claudeRuns: true)
        // `requireStartable` refuses an unknown state.
        case .stopped, .unknown: break
        }
        // `install` drops the read when sbd started another pane at the site since it began.
        let pane = paneRow(id, .claude) ?? read.panes[Service.paneName(id, .claude)]
        let hadPrompt = APIError("its claude may have had the first prompt")
        if mayHavePrompt || (pane != nil && hasPrompt(args)) { throw hadPrompt }
        // `launch` checks this too, but only after the shell started, such as in a folder that a removal deletes.
        _ = try requireStartable(id)
        if current.shellClosed != true { try startShell(id) }
        try launch(id, prompt: args.prompt, by: promptBy.by, from: promptBy.from, trigger: .create) {
          // sbd pastes a queued prompt later. The host can still run the `claude.sh` of an earlier try, which has it too.
          // A start that runs now must not do this, because its own `claude.sh` makes the folder.
          guard session.host != nil, hasPrompt(args) else { return }
          // The folder may now exist without a claude that had the prompt. A later try that finds the pane of the earlier
          // launch then can't take that launch's prompt as sent, unless the host answered that the folder existed.
          var existed = false
          defer { if !existed { entries[id]?.unansweredLaunchPrompt = nil } }
          existed = try !claimFirstPrompt(id, at: site)
          if existed { throw hadPrompt }
        }
        let named = args.name != nil || !(args.branch ?? "").isEmpty
        queueSessionName(id, prompt: args.prompt, worktree: args.worktree == true, named: named)
      }
    }
  }

  private func hasPrompt(_ args: NewSession) -> Bool { args.prompt?.isEmpty == false }

  /// Whether a launch of the session on a host may have reached the point where claude gets the first prompt. It is
  /// false only when the host answered that `RemoteSite.firstPromptFolder` doesn't exist, and on this Mac, where
  /// nothing makes that folder. It throws when the host gave no answer.
  private func mayHaveHadFirstPrompt(_ id: String, at site: any SessionSite) throws -> Bool {
    guard site.hostName != nil else { return false }
    return try !site.folderGone("\(site.sessionFolder(id))/\(RemoteSite.firstPromptFolder)")
  }

  /// The session when `finishStart` must start its claude, or nil when the prompt went out. It runs on the state queue.
  private func sessionToStart(_ id: String, _ prompt: String?) throws -> Session? {
    if let session = unstarted(id) { return session }
    try requirePromptSent(id, prompt)
    return nil
  }

  /// Throws when the request has a prompt and sbd can't show that it went out, as after an `open` between two tries.
  /// A saved event shows it: a launch with the prompt, or a `sent` event, which a box's creation records. So does the
  /// last launch that sbd tried, when it carried the prompt and got no answer, and claude runs now. `claudeRuns` says
  /// that a read shows a live Claude pane. It runs on the state queue.
  private func requirePromptSent(_ id: String, _ prompt: String?, claudeRuns: Bool = false) throws {
    guard let prompt, !prompt.isEmpty, let e = entries[id] else { return }
    if e.unansweredLaunchPrompt == prompt, e.session.started || claudeRuns { return }
    let events = try store.events(session: id, kinds: ["started", "resumed", "sent"])
    let went = events.contains { event in
      guard event.kind == "sent" else { return event.data["prompt"]?.string == prompt }
      // A `resumed` message is recorded before the launch that carries it, and that launch can fail.
      return event.data["text"]?.string == prompt && Delivery(of: event) != .resumed
    }
    if !went { throw APIError("sbd has no record that it sent claude the first prompt") }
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
