import Foundation
import SwitchboardCore

/// Sessions on this Mac that a session on a shared host asks for. The host is not trusted. An ask opens a card and
/// starts nothing, and only the user answers the card. No reply to the host holds a path, a commit, an account, or an
/// error of this Mac.
extension Service {
  static let maxLocalStartsPerHost = 3
  static let localStartCooldownMs: Int64 = 600_000

  /// The one text for a repository, a base, or a branch that this Mac can't start on. The host could otherwise tell
  /// from the text what this Mac holds.
  static let cannotStartHere = APIError(
    "this Mac can't start that. Check that the repository is owner/name, that the branch is new, and that the base exists, or name another --base"
  )

  /// Opens a `localStart` card for a request of the session that sent it, and returns the card's id. A request equal to
  /// the session's open one returns that card. It runs off the state queue, because it runs git and asks the remote.
  func askLocalStart(_ args: JSON, origin: RequestOrigin, sender: Sender) throws -> LocalStartStatus {
    let (key, caller) = try localStartCaller(origin, sender)
    let request = try LocalStartRequest(args)
    try refuseReservedName(request.name)
    let open = try queue.sync { () throws -> Card? in
      try requireLocalStartCaller(caller, at: key)
      if let open = openLocalStart(of: caller, request) { return open }
      try refuseLocalStartOverCap(caller, at: key)
      _ = try shownName(of: caller)
      guard localStartAsks.insert(key).inserted else {
        throw APIError(
          "sbd still checks another request from \(key.host). Ask again in a minute, or tell the user and end your turn"
        )
      }
      return nil
    }
    if let open { return LocalStartStatus(pending: open.id, decision: .pending) }
    defer { queue.sync { _ = localStartAsks.remove(key) } }

    let found: ResolvedLocalStart
    do {
      found = try resolveLocalStart(request)
    } catch {
      logLine("can't start \(request.summary) for \(caller): \(error)".printable)
      throw Self.cannotStartHere
    }
    return try queue.sync {
      // The session, its name, the caps, and the cooldown can have changed while git ran.
      try requireLocalStartCaller(caller, at: key)
      try refuseLocalStartOverCap(caller, at: key)
      return try openLocalStart(request, found, from: caller, at: key)
    }
  }

  /// The status of a card of the session that sent the request. Every other id gets one error, so a host can't learn
  /// which cards this Mac has.
  func localStartStatus(_ args: JSON, origin: RequestOrigin, sender: Sender) throws -> LocalStartStatus {
    let (key, caller) = try localStartCaller(origin, sender)
    guard let id = args["card"]?.int.map(Int64.init) else { throw APIError("name a request by its number") }
    return try queue.sync {
      try requireLocalStartCaller(caller, at: key)
      if entries[caller]?.facts.cards.contains(where: { $0.id == id && $0.kind == .localStart }) == true {
        return LocalStartStatus(pending: id, decision: .pending)
      }
      let decision = try readingLocalStarts { () throws -> LocalStartDecision? in
        guard let opened = try store.event(id: id), opened.session == caller, opened.kind == "local_start_proposed"
        else { return nil }
        return try store.decision(card: id, session: caller, kind: "local_start_decided")?
          .data["decision"]?.string.flatMap(LocalStartDecision.init(rawValue:))
      }
      guard let decision else { throw APIError("no request \(id) of yours") }
      return LocalStartStatus(pending: id, decision: decision)
    }
  }

  /// Records `expired` for each request whose time ran out. A claimed one is starting, so its start decides it. It runs
  /// on the state queue.
  func expireLocalStarts(now: Int64) {
    let due = entries.values.flatMap { e in
      e.facts.cards.filter { $0.starting != true && $0.localStart.map { now >= $0.expires } == true }
    }
    for card in due {
      record(
        card.session, "local_start_decided",
        ["card": .number(Double(card.id)), "decision": .string(LocalStartDecision.expired.rawValue)])
    }
  }

  // MARK: Who asks

  /// The host and the session that sent the request. sbd finds the session itself, so a request can't name another one.
  private func localStartCaller(_ origin: RequestOrigin, _ sender: Sender) throws -> (key: SiteKey, session: String) {
    guard case .remote(let key) = origin else { throw APIError("only a session on a remote host asks this") }
    guard case .session(let id) = sender else {
      throw APIError(
        "sbd can't tell which session on \(key.host) sent this, so it did nothing. Run sb in the session's own Claude Code. If it runs there, tell the user and end your turn"
      )
    }
    return (key, id)
  }

  /// Throws unless the session is still at the site and nothing removes it. It runs on the state queue.
  private func requireLocalStartCaller(_ id: String, at key: SiteKey) throws {
    guard entries[id]?.session.siteKey == key else { throw HostScope.notOnHost(key.host) }
    if let refusal = beingDeletedRefusal(id) { throw refusal }
  }

  /// The session's name, which the host can set to any text. It throws when the card can't show it. It runs on the
  /// state queue.
  private func shownName(of id: String) throws -> String {
    let name = entries[id]!.session.name
    do {
      try LocalStartRequest.requireShown(name, as: "this session's name", max: LocalStartRequest.maxName)
    } catch {
      throw APIError("\(error). Rename the session with sb rename, then ask again")
    }
    return name
  }

  // MARK: Caps

  private func openLocalStart(of id: String, _ request: LocalStartRequest) -> Card? {
    entries[id]?.facts.cards.first { $0.localStart?.request.isSame(as: request) == true }
  }

  /// Throws when the session has an open card, when its host has `maxLocalStartsPerHost`, or when a card of the host
  /// was denied or expired within `localStartCooldownMs`. The store holds the decisions, so a restart keeps the wait.
  /// It runs on the state queue.
  private func refuseLocalStartOverCap(_ id: String, at key: SiteKey) throws {
    if let open = entries[id]?.facts.cards.first(where: { $0.kind == .localStart }) {
      throw APIError(
        "this session's request \(open.id) still waits for the user, and a session has one at a time. Read its decision with: sb spawn --pending \(open.id) --timeout 0. End your turn"
      )
    }
    let atHost = entries.values.filter { $0.session.siteKey == key }
    guard
      atHost.reduce(0, { $0 + $1.facts.cards.count { $0.kind == .localStart } }) < Self.maxLocalStartsPerHost
    else {
      throw APIError(
        "\(key.host) already has \(Self.maxLocalStartsPerHost) requests that wait for the user. Ask again after the user answers one. Tell the user and end your turn"
      )
    }
    let since = nowMs() - Self.localStartCooldownMs
    let refused = try readingLocalStarts {
      try store.events(sessions: atHost.map(\.session.id), kinds: ["local_start_decided"]).contains {
        $0.t > since && ["denied", "expired"].contains($0.data["decision"]?.string)
      }
    }
    if refused {
      throw APIError(
        "the user denied a request from \(key.host), or let one expire, in the last \(Self.localStartCooldownMs / 60_000) minutes, so \(key.host) can't ask yet. Tell the user and end your turn"
      )
    }
  }

  /// The result of `body`, or a fixed error in place of the store's own, which can name this Mac's paths.
  private func readingLocalStarts<T>(_ body: () throws -> T) throws -> T {
    do { return try body() } catch {
      logLine("can't read or store a start for a host: \(error)".printable)
      throw APIError("sbd couldn't read or store the request, so nothing changed. Try again in a minute")
    }
  }

  // MARK: What this Mac would start

  /// The parts of a `LocalStartPlan` that need git.
  private struct ResolvedLocalStart {
    var checkout: String
    var worktree: String
    var baseRef: String
    var baseCommit: String
  }

  /// Finds the request's checkout, commit, and worktree folder, and throws unless the branch is new. It changes nothing
  /// on disk, and only `remoteHolding` contacts a remote. It runs off the state queue. Its errors name this Mac's
  /// folders, so the host never gets one.
  private func resolveLocalStart(_ request: LocalStartRequest) throws -> ResolvedLocalStart {
    let checkout = try checkout(of: request.repository)
    // git would otherwise fetch a base that a partial clone lacks.
    let disk = CheckedSite(mac, machine: DiskOnlyGit(base: mac.machine))
    let base = try request.base.map { (ref: $0, shown: $0) } ?? originDefaultBranch(checkout, at: disk)
    let commit = try gitOutput(
      checkout, ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(base.ref)^{commit}"], at: disk)
    guard !commit.isEmpty, commit.allSatisfy(\.isHexDigit) else { throw APIError("git printed no commit: \(commit)") }
    let branch = request.branch
    let worktree = try worktreeLocation(checkout, branch, at: disk).dir
    guard try !branchOrFolderTaken(checkout, branch, at: disk), try !clashesWithARef(branch, in: checkout, at: disk),
      try remoteHolding(branch, of: checkout, at: mac) == nil
    else { throw APIError("branch \(branch) or its worktree exists") }
    return ResolvedLocalStart(checkout: checkout, worktree: worktree, baseRef: base.shown, baseCommit: commit)
  }

  /// The branch that `origin/HEAD` names as last fetched. The checkout's own HEAD can hold work that the user has not
  /// pushed. `ref` is the full name, because a local branch or a tag can also be called `origin/main`.
  private func originDefaultBranch(_ checkout: String, at site: any SessionSite) throws -> (ref: String, shown: String)
  {
    let remotes = "refs/remotes/"
    let ref = try gitOutput(checkout, ["symbolic-ref", "refs/remotes/origin/HEAD"], at: site)
    let shown = String(ref.dropFirst(remotes.count))
    guard ref.hasPrefix("\(remotes)origin/"), LocalStartRequest.isRefName(shown) else {
      throw APIError("origin/HEAD names \(ref)")
    }
    return (ref, shown)
  }

  /// Whether the repo has a branch, a remote-tracking branch, or a tag of that name when case is ignored, or a branch
  /// whose name is a folder of the other's. The Mac's file system ignores case, so a new `Main` could hide `main`, and a
  /// new branch `origin/main` would hide the remote's.
  private func clashesWithARef(_ branch: String, in checkout: String, at site: any SessionSite) throws -> Bool {
    let name = branch.lowercased()
    let refs = try gitOutput(
      checkout, ["for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes", "refs/tags"], at: site)
    return refs.lowercased().split(separator: "\n").contains { ref in
      // `refs/heads/robin/fix` is `robin/fix`.
      guard let taken = ref.split(separator: "/", maxSplits: 2).last.map(String.init) else { return false }
      return taken == name
        || ref.hasPrefix("refs/heads/") && (taken.hasPrefix("\(name)/") || name.hasPrefix("\(taken)/"))
    }
  }

  // MARK: The card

  /// Records the event that opens the card, with everything that the start will use. It runs on the state queue.
  private func openLocalStart(
    _ request: LocalStartRequest, _ found: ResolvedLocalStart, from caller: String, at key: SiteKey
  ) throws -> LocalStartStatus {
    let callerName = try shownName(of: caller)
    var probe = Session(id: "", name: "", cwd: "", branch: nil, claudeSessionId: "", model: nil, created: 0)
    let mode = request.mode ?? (defaultAutoMode ? .auto : .manual)
    probe.manualMode = mode == .manual
    let proposal = LocalStartProposal(
      request: request, callerName: callerName, host: key.host,
      expires: nowMs() + LocalStartProposal.expirySeconds * 1000,
      mac: LocalStartPlan(
        checkout: found.checkout, worktree: found.worktree, baseRef: found.baseRef, baseCommit: found.baseCommit,
        account: activeAccount.folder, model: startModel(of: probe, requested: request.model) ?? config.model,
        mode: mode, claudeArgs: launchClaudeArgs(probe, nil), requestId: UUID().uuidString.lowercased()))
    // `record` would fold an event that the store refused, and its card would have no id.
    let event = try readingLocalStarts {
      try recordStored(caller, "local_start_proposed", try JSON(encoding: proposal))
    }
    return LocalStartStatus(pending: event.id, decision: .pending)
  }
}
