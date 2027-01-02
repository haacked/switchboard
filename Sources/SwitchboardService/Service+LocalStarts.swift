import Foundation
import SwitchboardCore

/// Sessions on this Mac that a session on a shared host asks for. The host is not trusted. An ask opens a card and
/// starts nothing, and only the user answers the card, in the app. No reply to the host holds a path, a commit, an
/// account, or an error of this Mac.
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
    guard let number = args["card"]?.double, number.rounded() == number else {
      throw APIError("name a request by its number")
    }
    // `sb` sends the number as a Double, so a whole number can be one that no Int holds.
    guard let id = Int64(exactly: number) else {
      throw APIError("no request \(String(format: "%.0f", number)) of yours")
    }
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

  /// Records `expired` for each request whose time ran out. A claimed one is starting, so its start decides it. A card
  /// whose expiry the store refuses stays open, and the next call tries again. The host's wait reads the stored event,
  /// and a restart would open the card again. It runs on the state queue.
  func expireLocalStarts(now: Int64) {
    let due = entries.values.flatMap { e in
      e.facts.cards.filter { $0.starting != true && $0.localStart.map { now >= $0.expires } == true }
    }
    for card in due {
      do {
        try recordStored(card.session, "local_start_decided", decided(card, .expired))
      } catch  where unstoredExpiries.insert(card.id).inserted {
        logLine("can't store the expiry of card \(card.id) of \(card.session): \(error)")
      } catch {
        // The log has the card's first failure, and this runs each second.
      }
    }
  }

  /// Stores the decision of a claimed card, which closes the card. A card whose decision the store refuses stays open,
  /// and `storeLocalStartDecisions` tries again. A host so reads no decision that a restart could change. It runs on
  /// the state queue.
  private func storeDecision(of card: Card, _ data: JSON) {
    do {
      try recordStored(card.session, "local_start_decided", data)
      unstoredLocalStartDecisions[card.id] = nil
    } catch {
      // The tick tries again each second, so the log has the card's first failure only.
      if unstoredLocalStartDecisions.updateValue((card.session, data), forKey: card.id) == nil {
        logLine("can't store the decision of card \(card.id) of \(card.session): \(error)")
      }
    }
  }

  /// Stores each decision of a claimed card that the store refused before. It drops the decision of a card that closed
  /// since, which the removal of its session does. It runs on the state queue.
  func storeLocalStartDecisions() {
    for (id, waiting) in unstoredLocalStartDecisions.sorted(by: { $0.key < $1.key }) {
      guard let card = entries[waiting.session]?.facts.cards.first(where: { $0.id == id }) else {
        unstoredLocalStartDecisions[id] = nil
        continue
      }
      storeDecision(of: card, waiting.data)
    }
  }

  // MARK: The user's answer

  /// A claimed card, with everything that its start needs.
  private struct ClaimedLocalStart {
    var card: Card
    var request: LocalStartRequest
    var mac: LocalStartPlan
    var start: NewSession

    /// Nil when the card holds no plan.
    init?(_ card: Card) {
      guard let proposal = card.localStart?.value, let mac = proposal.mac, let start = proposal.newSession() else {
        return nil
      }
      (self.card, request, self.mac, self.start) = (card, proposal.request, mac, start)
    }

    var promptBy: PromptAuthor { PromptAuthor(by: .claude, from: card.session) }
  }

  /// Answers a `localStart` card, which only the app may do. A deny closes the card. An allow starts exactly what the
  /// card showed and returns once the start ended. A refusal before the claim leaves the card open, except that an allow
  /// past the expiry closes it as expired. After the claim, the card closes as approved or failed, once the store takes
  /// that decision. It runs off the state queue, which the start takes itself.
  func answerLocalStart(_ args: JSON, caller: Caller) throws -> LocalStartStatus {
    guard let id = args["card"]?.int.map(Int64.init) else { throw APIError("name the card by its number") }
    guard let claimed = try queue.sync(execute: { try claimLocalStart(args, caller: caller) }) else {
      return LocalStartStatus(pending: id, decision: .denied)
    }
    do {
      try requireSamePlan(claimed)
      _ = try startOnce(claimed.start, origin: .mac, promptBy: claimed.promptBy, approved: true)
    } catch {
      _ = queue.sync { closeLocalStart(claimed, error: "\(error)") }
      throw error
    }
    guard queue.sync(execute: { closeLocalStart(claimed, error: nil) }) == .approved else {
      throw APIError(Self.removedDuringStart)
    }
    return LocalStartStatus(pending: id, decision: .approved)
  }

  /// Checks the answer, then records the deny and returns nil, or records the claim and returns what to start. The
  /// checks and the event are one block of the state queue, so a card gets one answer. The store must take the event:
  /// a restart would otherwise open a denied card again, or find no trace of a start.
  private func claimLocalStart(_ args: JSON, caller: Caller) throws -> ClaimedLocalStart? {
    let refusal = "only you can answer a request to start a session on this Mac, from the Switchboard app"
    // A request with `group` comes from a project chat's scoped MCP server.
    guard args["group"] == nil else { throw APIError(refusal) }
    try requireApp(args, caller: caller, refusal)
    let card = try chosenCard(args)
    guard card.kind == .localStart else { throw APIError("card \(card.id) asks for no session on this Mac") }
    // `place` says where in the app the user clicked.
    let extra = Set((args.object ?? [:]).keys).subtracting(["session", "card", "behavior", "place"])
    guard extra.isEmpty, let behavior = args["behavior"]?.string, behavior == "allow" || behavior == "deny" else {
      throw APIError("card \(card.id) asks to start a session on this Mac. Allow it or deny it, with nothing else")
    }
    guard card.starting != true else {
      throw APIError("you already allowed card \(card.id), and its session is starting")
    }
    if let refusal = beingDeletedRefusal(card.session) { throw refusal }
    guard behavior == "allow" else {
      try recordStored(card.session, "local_start_decided", decided(card, .denied))
      return nil
    }
    guard let claimed = ClaimedLocalStart(card), let expires = card.localStart?.value.expires else {
      throw APIError("card \(card.id) doesn't say what to start. Deny it")
    }
    guard nowMs() < expires else {
      try recordStored(card.session, "local_start_decided", decided(card, .expired))
      throw APIError("card \(card.id) expired, so nothing started")
    }
    try recordStored(card.session, "local_start_claimed", ["card": .number(Double(card.id))])
    return claimed
  }

  /// Throws unless this Mac would still start what the card showed. It asks no remote, and the base is the stored
  /// commit, so neither a moved base nor a branch that a remote got since the ask matters. It runs off the state queue.
  private func requireSamePlan(_ claimed: ClaimedLocalStart) throws {
    let mac = claimed.mac
    try requireSameSettings(mac)
    let checkout = try checkout(of: claimed.request.repository)
    guard checkout == mac.checkout else {
      throw APIError("the checkout of \(claimed.request.repository) is now \(checkout), not \(mac.checkout)")
    }
    guard try commit(of: mac.baseCommit, in: checkout) == mac.baseCommit else {
      throw APIError("\(checkout) no longer has the commit \(mac.baseCommit)")
    }
    let worktree = try worktreeOfNewBranch(claimed.request.branch, in: checkout)
    guard worktree == mac.worktree else {
      throw APIError("the worktree would now be \(worktree), not \(mac.worktree)")
    }
  }

  /// Throws unless the account and the Claude arguments are still the ones that the card showed.
  private func requireSameSettings(_ mac: LocalStartPlan) throws {
    guard case .claude(let account) = try resolveAccount(mac.account), account.folder == mac.account else {
      throw APIError("\(mac.account) is no longer the Claude account that the card showed")
    }
    guard mac.mode == .manual || config.claudeArgs == mac.claudeArgs else {
      throw APIError("claudeArgs in \(home.config) changed since the card opened")
    }
  }

  private static let removedDuringStart = "the session was removed before its start ended"

  /// Closes a claimed card as approved when the session of its start exists now, and as failed otherwise, and returns
  /// which. The user can remove the session at any time before this. It runs on the state queue.
  private func closeLocalStart(_ claimed: ClaimedLocalStart, error: String?) -> LocalStartDecision {
    guard let left = approvedSession(claimed.mac.requestId)?.id else {
      closeLocalStart(claimed.card, .failed, error: error ?? Self.removedDuringStart)
      return .failed
    }
    closeLocalStart(claimed.card, .approved, session: left, error: error)
    return .approved
  }

  /// Records what became of a claimed card. It runs on the state queue.
  private func closeLocalStart(
    _ card: Card, _ decision: LocalStartDecision, session: String? = nil, error: String? = nil
  ) {
    guard entries[card.session] != nil else {
      return logLine(
        "card \(card.id) ended as \(decision.rawValue), and sbd removed \(card.session), which asked for it. Session: \(session ?? "none"). Error: \(error ?? "none")"
          .printable)
    }
    storeDecision(of: card, decided(card, decision, session: session, error: error))
  }

  /// The data of a `local_start_decided` event. A host reads only `card` and `decision`.
  private func decided(
    _ card: Card, _ decision: LocalStartDecision, session: String? = nil, error: String? = nil
  ) -> JSON {
    var data: [String: JSON] = ["card": .number(Double(card.id)), "decision": .string(decision.rawValue)]
    if let session { data["session"] = .string(session) }
    if let error { data["error"] = .string(error) }
    return .object(data)
  }

  // MARK: Recovery

  /// Closes each card whose start ran when sbd stopped. It makes no session. It runs on the state queue before sbd
  /// takes a request, so each claimed card that it finds is from before the restart.
  func recoverLocalStarts() {
    let claimed = entries.values.flatMap(\.facts.cards).filter { $0.kind == .localStart && $0.starting == true }
      .sorted { $0.id < $1.id }
    guard !claimed.isEmpty else { return }
    LargeStackThread.start { [self] in
      for card in claimed { recoverLocalStart(card) }
    }
  }

  /// Closes the card as failed when its start saved no session. Otherwise it starts claude in that session if it never
  /// started there, and closes the card as approved. It runs off the state queue.
  private func recoverLocalStart(_ card: Card) {
    guard let claimed = ClaimedLocalStart(card) else {
      return queue.sync { closeLocalStart(card, .failed, error: "the card doesn't say what to start") }
    }
    guard let made = queue.sync(execute: { approvedSession(claimed.mac.requestId)?.id }) else {
      let error =
        "sbd stopped before it made the session, and it starts nothing now. The branch \(claimed.request.branch) in \(claimed.mac.checkout) or the worktree \(claimed.mac.worktree) can be left over"
      return queue.sync { closeLocalStart(card, .failed, error: error) }
    }
    var problem: String?
    do {
      try requireSameSettings(claimed.mac)
      // `startOnce` would make another session when the user removes this one first.
      try finishStart(made, claimed.start, promptBy: claimed.promptBy)
    } catch {
      problem = "\(error)"
    }
    _ = queue.sync { closeLocalStart(claimed, error: problem) }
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
      try store.refusedLocalStart(sessions: atHost.map(\.session.id), since: since)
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
    var baseIsMerged: Bool
  }

  /// Finds the request's checkout, commit, and worktree folder, and throws unless the branch is new. It changes nothing
  /// on disk, and only `remoteHolding` contacts a remote. It runs off the state queue. Its errors name this Mac's
  /// folders, so the host never gets one.
  private func resolveLocalStart(_ request: LocalStartRequest) throws -> ResolvedLocalStart {
    let checkout = try checkout(of: request.repository)
    let base = try request.base.map { (ref: $0, shown: $0) } ?? originDefaultBranch(checkout)
    let commit = try commit(of: base.ref, in: checkout)
    let worktree = try worktreeOfNewBranch(request.branch, in: checkout)
    guard try remoteHolding(request.branch, of: checkout, at: mac) == nil else {
      throw APIError("a remote of \(checkout) has the branch \(request.branch)")
    }
    return ResolvedLocalStart(
      checkout: checkout, worktree: worktree, baseRef: base.shown, baseCommit: commit,
      baseIsMerged: isMerged(commit, in: checkout))
  }

  /// This Mac with a git that reads only the disk. git would otherwise fetch a commit that a partial clone lacks.
  private var diskOnlyMac: any SessionSite { CheckedSite(mac, machine: DiskOnlyGit(base: mac.machine)) }

  /// The full id of the commit that `ref` names on the disk. It throws when the checkout doesn't hold one.
  private func commit(of ref: String, in checkout: String) throws -> String {
    let commit = try gitOutput(
      checkout, ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(ref)^{commit}"], at: diskOnlyMac)
    guard !commit.isEmpty, commit.allSatisfy(\.isHexDigit) else { throw APIError("git printed no commit: \(commit)") }
    return commit
  }

  /// The folder that a worktree on the new branch gets. It throws when the folder exists, or when a ref of the checkout
  /// has the branch's name or clashes with it. It asks no remote.
  private func worktreeOfNewBranch(_ branch: String, in checkout: String) throws -> String {
    let site = diskOnlyMac
    let dir = try worktreeLocation(checkout, branch, at: site).dir
    guard try !branchExists(checkout, branch, at: site), !site.machine.exists(dir),
      try !clashesWithARef(branch, in: checkout)
    else { throw APIError("branch \(branch) or its worktree exists in \(checkout)") }
    return dir
  }

  /// The branch that `origin/HEAD` names as last fetched. The checkout's own HEAD can hold work that the user has not
  /// pushed. `ref` is the full name, because a local branch or a tag can also be called `origin/main`.
  private func originDefaultBranch(_ checkout: String) throws -> (ref: String, shown: String) {
    let remotes = "refs/remotes/"
    let ref = try gitOutput(checkout, ["symbolic-ref", "refs/remotes/origin/HEAD"], at: diskOnlyMac)
    let shown = String(ref.dropFirst(remotes.count))
    guard ref.hasPrefix("\(remotes)origin/"), LocalStartRequest.isRefName(shown) else {
      throw APIError("origin/HEAD names \(ref)")
    }
    return (ref, shown)
  }

  /// Whether origin's default branch holds the commit. It is false when git can't tell, so that the card warns.
  private func isMerged(_ commit: String, in checkout: String) -> Bool {
    guard let main = try? originDefaultBranch(checkout).ref else { return false }
    let ancestor = ["merge-base", "--is-ancestor", commit, main]
    return (try? runGit(checkout, ancestor, at: diskOnlyMac).status) == 0
  }

  /// Whether the repo has a branch, a remote-tracking branch, or a tag of that name when case is ignored, or a branch
  /// whose name is a folder of the other's. The Mac's file system ignores case, so a new `Main` could hide `main`, and a
  /// new branch `origin/main` would hide the remote's.
  private func clashesWithARef(_ branch: String, in checkout: String) throws -> Bool {
    let name = branch.lowercased()
    let refs = try gitOutput(
      checkout, ["for-each-ref", "--format=%(refname)", "refs/heads", "refs/remotes", "refs/tags"], at: diskOnlyMac)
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
    var probe = try probeSession(parent: nil, group: nil)
    let mode = request.mode ?? (defaultAutoMode ? .auto : .manual)
    probe.manualMode = mode == .manual
    let proposal = LocalStartProposal(
      request: request, callerName: callerName, host: key.host,
      expires: nowMs() + LocalStartProposal.expirySeconds * 1000,
      mac: LocalStartPlan(
        checkout: found.checkout, worktree: found.worktree, baseRef: found.baseRef, baseCommit: found.baseCommit,
        baseIsMerged: found.baseIsMerged, account: activeAccount.folder,
        model: startModel(of: probe, requested: request.model) ?? config.model,
        mode: mode, claudeArgs: launchClaudeArgs(probe, nil), requestId: UUID().uuidString.lowercased()))
    // `record` would fold an event that the store refused, and its card would have no id.
    let event = try readingLocalStarts {
      try recordStored(caller, "local_start_proposed", try JSON(encoding: proposal))
    }
    return LocalStartStatus(pending: event.id, decision: .pending)
  }
}
