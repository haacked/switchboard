import Foundation
import SwitchboardCore

extension Service {
  /// `caller` sent the request. A `choose` passes it on with `origin`, so the request that the option makes checks
  /// the sender of the click as that request's own command does. A `choose` from the phone page passes its caller
  /// on with `chosen` set. That caller may send only the `send` or `answer` that the option makes.
  func triageRequest(_ request: Request, origin: RequestOrigin, caller: Caller) throws -> Response {
    let args = request.args
    switch request.op {
    case "triage":
      return .success(try queue.sync { try JSON(encoding: Triage.order(summaries())) })
    case "choose":
      let chosen = try queue.sync { try chooseRequest(args, caller: caller) }
      let next: Caller = if case .web(let device, _) = caller { .web(device: device, chosen: true) } else { caller }
      return handle(chosen, origin: origin, caller: next)
    case "summary-set":
      return .success(
        try queue.sync {
          try requireOnHost(request, origin: origin)
          return try setSummary(args, origin: origin)
        })
    case "item-context":
      return .success(try itemContext(args))
    default:
      return .success(try reply(request, origin: origin))
    }
  }

  /// Records the card that the session wrote for its current turn. A new
  /// prompt drops it. When the card asks the user something, `childItems`
  /// lists the session's children that ask the user in their own Inbox item,
  /// so the CLI can say not to ask their questions again. A clarifying turn's card would replace the item that
  /// the user asked from, so sbd refuses it.
  private func setSummary(_ args: JSON, origin: RequestOrigin) throws -> JSON {
    let id = try lookup(args)
    if let ask = entries[id]!.facts.clarifying, ask.started {
      throw APIError(
        "This turn answers a question about decision \(ask.number). Switchboard did not save a summary card. Reply in text, and Switchboard shows your reply under that decision."
      )
    }
    guard let raw = args["card"] else { throw APIError("summary set needs the card as JSON") }
    // A host that may not read the session's repo sees no PR, so `clean` checks its calls against no PR.
    let cleaned = try TriageCard.clean(raw, now: nowMs(), pr: shownFacts(id, for: origin).pr)
    var card = cleaned.card
    let shown = summary(id)
    card.seen = TriageSeen(pr: shown.pr?.line, state: shown.state)
    let event = record(id, Triage.sessionEvent, try JSON(encoding: card))
    let asks = !cleaned.card.options.isEmpty || !cleaned.card.decisions.isEmpty
    return [
      "session": .string(id), "event": .number(Double(event.id)),
      "options": .number(Double(cleaned.card.options.count)),
      "callouts": .number(Double(cleaned.card.callouts.count)),
      "decisions": .number(Double(cleaned.card.decisions.count)),
      "drafts": .number(Double(cleaned.card.drafts.count)),
      "reviewCalls": .number(Double(card.reviewCalls.count)),
      "dropped": .array(cleaned.dropped.map(JSON.string)),
      "childItems": .array(asks ? childItems(of: id, for: origin) : []),
    ]
  }

  /// The children of `id` that ask the user in their Inbox item, sorted by name. A child asks when it is in Needs
  /// you, or when its item is the card that it wrote. The list leaves out a Ready to merge child that shows only
  /// sbd's merge item, because whether to merge is the parent's own decision.
  private func childItems(of id: String, for origin: RequestOrigin) -> [JSON] {
    let watched = watchedSlackKeys(now: nowMs())
    let children: [SessionSummary] = entries.values.filter { parentOf($0.session) == id }
      .map { summary($0.session.id, watchedSlack: watched, for: origin) }
    var items: [JSON] = []
    for child in children.sorted(by: { $0.name < $1.name }) {
      guard let item = child.triage, child.state == .needsYou || item.source == .session else { continue }
      let url = SessionLink.url(for: child.id).absoluteString
      items.append(
        ["session": .string(child.id), "name": .string(child.name), "url": .string(url), "title": .string(item.title)])
    }
    return items
  }

  /// The actions that the phone page may pick.
  static let webActions: Set<TriageAction> = [.send, .reply, .answer]

  /// The request that does what a click on the option does. Each action is a
  /// request that sbd already has, which makes its own checks. A choice from the phone page must name one option
  /// with its `ref`, `label`, and `action`, so every stale-item check runs. It may pick only `webActions`. It may not
  /// reply to the operator's report.
  private func chooseRequest(_ args: JSON, caller: Caller) throws -> Request {
    let id = try lookup(args)
    let name = entries[id]!.session.name
    let shown = summary(id)
    guard let item = shown.triage else { throw APIError("\(name) needs nothing from you") }
    guard !item.options.isEmpty else { throw APIError("\(name) offers no options. Send it a message instead") }
    let web = caller.isWeb
    if web {
      guard args["options"] == nil, args["option"]?.string != nil else {
        throw APIError("the phone page picks one option at a time")
      }
      guard args["ref"]?.string != nil, args["label"]?.string != nil, args["action"]?.string != nil else {
        throw APIError("a choice from the phone page names the item's ref and the option's label and action")
      }
    }
    // The caller's `ref` names the item that the user saw.
    if let ref = args["ref"]?.string, ref != item.ref {
      throw APIError("\(name) has a new item since you looked. Look again")
    }
    let option: TriageOption
    if let keys = args["options"]?.array {
      option = Triage.combined(try item.picks(keys.map { $0.string ?? "" }))
    } else {
      guard let key = args["option"]?.string else { throw APIError("name an option, by number or label") }
      option = try item.option(key)
      // A poll can change the rules beside a reply's ask without a new ref, which moves the options under a number.
      if let action = args["action"]?.string, action != option.action.rawValue {
        throw APIError("\(name) has a new item since you looked. Look again")
      }
      if let label = args["label"]?.string, label != option.label {
        throw APIError("\(name) has a new item since you looked. Look again")
      }
    }
    if web, !Self.webActions.contains(option.action) || item.source == .report {
      throw APIError("\"\(oneLine(option.label, max: 80))\" can't be picked from the phone page. Pick it on your Mac")
    }
    // Only Address reads the thread ids. Another option that ignored them would run without the user's picks.
    if option.action != .addressThreads, let key = ["threads", "seen"].first(where: { args[$0] != nil }) {
      throw APIError(
        "the option \"\(oneLine(option.label, max: 80))\" doesn't address review threads, so it takes no \(key)")
    }
    // Claude Code may not approve its own prompt, act on its own PR, or answer the operator's report for the user.
    if item.source == .card || item.source == .report || option.action.needsClick {
      try Service.refuseClaude(args, "choose answers a prompt, answers a report, or acts on a PR")
    }
    let session = JSON.string(id)
    // The ref lets `send` record that the user's message answered a rule's item. `send` drops it for a choice
    // made inside Claude Code, as by the Manager.
    let insideClaude = args["insideClaude"] ?? false
    func send(_ text: String, via: String) -> Request {
      Request(
        op: "send",
        args: [
          "session": session, "text": .string(text), "ref": .string(item.ref), "insideClaude": insideClaude,
          "via": .string(via),
        ])
    }
    func reviewed() throws -> (MergeReview, PRSummary) {
      guard let review = item.review, let pr = shown.pr else { throw APIError("\(name) has no review threads") }
      return (review, pr)
    }
    switch option.action {
    case .send:
      return send(option.message ?? option.label, via: "option")
    case .reply:
      let text = args["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !text.isEmpty else { throw APIError("\(option.label) needs the text to send") }
      if item.source == .report { return try operatorReply(id, item, text, insideClaude: insideClaude) }
      return send(text, via: "inbox")
    case .merge:
      return Request(op: "merge", args: ["session": session])
    case .dismiss:
      return Request(op: "merge", args: ["session": session, "dismiss": true])
    case .requestReview:
      let reviewers = ReviewRequests.reviewers(in: args["text"]?.string ?? "")
      guard !reviewers.isEmpty else {
        throw APIError("\(option.label) needs the reviewers. `sb review \(name)` lists the suggested ones")
      }
      return Request(op: "review", args: ["session": session, "reviewers": .array(reviewers.map(JSON.string))])
    case .wait:
      // A card stored before `TriageCard.clean` refused actions may still hold one.
      if let action = option.wait?.actionKind { throw TriageCard.armsAction(action) }
      var wait = try option.wait.map { try JSON(encoding: $0).object ?? [:] } ?? [:]
      wait["session"] = session
      return Request(op: "wait", args: .object(wait))
    case .done:
      return Request(op: "done", args: ["session": session])
    case .evaluateThreads:
      let (review, pr) = try reviewed()
      return send(review.evaluateMessage(pr: pr), via: "option")
    case .addressThreads:
      let (review, pr) = try reviewed()
      // The app sends the covered threads that it showed. A poll can add a thread without a new ref. Address would
      // then draft a decline on a thread that the user never saw.
      if let seen = try args["seen"].map({ try Service.threadIDs($0, "seen") }),
        !review.coveredIDs.isSubset(of: seen)
      {
        throw APIError("\(name) has review threads that you haven't seen. Look again")
      }
      // A missing list means the legit threads. An empty list means that the user unchecked every thread.
      let fix = try args["threads"].map { try Service.threadIDs($0, "threads") } ?? review.defaultPicks
      return send(try review.addressMessage(pr: pr, fix: fix), via: "option")
    case .allow, .deny, .allowAutoMode, .answer:
      // A conversation's item can name a card behind a send card.
      guard item.source == .card, let card = entries[id]!.facts.cards.first(where: { $0.ref == item.ref }) else {
        throw APIError("\(name) has no prompt to answer")
      }
      var answer: [String: JSON] = ["session": session, "card": .number(Double(card.id))]
      switch option.action {
      case .answer: answer["answers"] = [.string(option.message ?? option.label)]
      case .allowAutoMode:
        answer["behavior"] = "allow"
        answer[AllowExtra.autoMode.argument] = true
      default: answer["behavior"] = .string(option.action.rawValue)
      }
      return Request(op: "answer", args: .object(answer))
    }
  }

  /// The root ids that the `key` argument of a `choose` of Address review comments names, each as a string.
  private static func threadIDs(_ threads: JSON, _ key: String) throws -> Set<Int64> {
    guard let list = threads.array else { throw APIError("\(key) must be a list of review thread ids") }
    return Set(
      try list.map { value in
        guard let text = value.string, let id = Int64(text.trimmingCharacters(in: .whitespaces)) else {
          throw APIError("\(oneLine(value.string ?? value.text, max: 40)) is not a review thread id")
        }
        return id
      })
  }

  /// The request that sends the reply on `id`'s ask item to the operator. It names the session, unless `id` is the
  /// operator, and carries the ids of the asks on `id` up to the one that the item's ref names. The `sent` event
  /// closes exactly those reports.
  private func operatorReply(_ id: String, _ item: TriageItem, _ text: String, insideClaude: JSON) throws -> Request {
    guard let op = operatorID() else { throw APIError("there is no operator to answer") }
    guard let latest = Triage.reportID(ref: item.ref) else {
      throw APIError("\(entries[id]!.session.name) has no question from the operator to answer")
    }
    let ids = entries[id]!.facts.operatorItems.asks.map(\.id).filter { $0 <= latest }
    return Request(
      op: "send",
      args: [
        "session": .string(op), "text": .string(id == op ? text : "About \(entries[id]!.session.name): \(text)"),
        "reports": .array(ids.map { .number(Double($0)) }), "ref": .string(item.ref), "insideClaude": insideClaude,
        "via": "inbox",
      ])
  }

  /// The session's last assistant reply from its transcript, which is read
  /// off the state queue, else the one its Stop hook reported. The Stop
  /// hook's reply also answers when the read takes longer than
  /// `Config.hostReadSeconds`.
  private func reply(_ request: Request, origin: RequestOrigin) throws -> JSON {
    let limit = HostReadLimit(seconds: config.hostReadSeconds)
    let (id, findTranscript, held) = try queue.sync { () -> (String, () -> (any Conversation)?, HookReply) in
      try requireOnHost(request, origin: origin)
      let id = try lookup(request.args)
      return (id, transcriptFinder(id, within: limit), HookReply(entries[id]!.facts))
    }
    return try reply(of: id, held: held, within: limit, findTranscript: findTranscript)
  }

  /// With `Config.hostReadSeconds`, it stays below the 30 s that the MCP `read_reply` tool waits.
  private static let heldReplyWaitSeconds: Double = 2

  /// What sbd holds of a session's last turn.
  struct HookReply: Sendable {
    var text: String?
    var turnRunning: Bool

    init(_ facts: SessionFacts) {
      text = facts.lastReply
      turnRunning = facts.turnRunning
    }
  }

  /// The answer of `reply` for the session, where `held` is what sbd held before the read. A reply from the transcript
  /// goes with `held.turnRunning`, because the turn can write more after the read. Without one, the answer takes what
  /// sbd holds after the read ended or was cut off, so a Stop hook that arrives during the read counts. The state
  /// queue can be busy with another request's tmux command. After `heldReplyWaitSeconds` the answer is `held`.
  func reply(
    of id: String, held: HookReply, within limit: HostReadLimit, findTranscript: @escaping () -> (any Conversation)?
  ) throws -> JSON {
    func answer(_ reply: String, source: String, turnRunning: Bool) -> JSON {
      [
        "session": .string(id), "reply": .string(reply), "source": .string(source), "turnRunning": .bool(turnRunning),
      ]
    }
    let read = Result { try limit.run("the read of \(id)'s transcript") { findTranscript()?.tail().lastReply } }
    if let text = try? read.get() { return answer(text, source: "transcript", turnRunning: held.turnRunning) }
    let current = LargeStackThread.run(until: .now() + Self.heldReplyWaitSeconds) { [self] in
      queue.sync { entries[id].map { HookReply($0.facts) } }
    }
    guard let hook = current ?? held else { throw APIError("no session \(id)") }
    guard let reply = hook.text else {
      _ = try read.get()
      throw APIError("\(id) has no reply yet")
    }
    return answer(reply, source: "hook", turnRunning: hook.turnRunning)
  }

  /// The `item-context` request: the transcript steps that lead up to the
  /// session's current item, as `ItemContext`. `steps` counts the steps
  /// before the anchor, from 1 to `ItemContext.maxSteps`. Like `chatLog`'s
  /// assistant-only read, it returns only Claude's steps, so it serves any
  /// session. It reads the transcript off the state queue, and fails when
  /// the read takes longer than `Config.hostReadSeconds`.
  private func itemContext(_ args: JSON) throws -> JSON {
    let limit = HostReadLimit(seconds: config.hostReadSeconds)
    let (id, ref, anchor, findTranscript) = try queue.sync {
      () -> (String, String?, TranscriptAnchor, () -> (any Conversation)?) in
      let id = try lookup(args)
      let item = summary(id).triage
      let facts = entries[id]!.facts
      let anchor = TranscriptAnchor.of(item: item, facts: facts)
      return (id, item?.ref, anchor, transcriptFinder(id, within: limit))
    }
    let steps = min(max(args["steps"]?.int ?? ItemContext.defaultSteps, 1), ItemContext.maxSteps)
    let read = try limit.run("the read of \(id)'s transcript") {
      findTranscript()?.context(anchor: anchor, steps: steps)
    }
    return try JSON(
      encoding: ItemContext(
        session: id, ref: ref, anchor: anchor.kind, anchored: read?.anchored ?? false, more: read?.more ?? false,
        steps: read?.steps ?? []))
  }

  /// Runs on the state queue. It returns a function that finds the session's
  /// transcript, so that the file checks and the folder search run off the queue.
  /// With a `limit`, it gives the transcript the machine that `limit.gate` returns.
  func transcriptFinder(_ id: String, within limit: HostReadLimit? = nil) -> () -> (any Conversation)? {
    let e = entries[id]!
    let session = e.session
    // A host whose site is not ready has no known folder, so the finder searches nothing.
    let account = try? conversationAccount(of: session)
    let base = site(for: session).machine
    let machine = limit?.gate(base) ?? base
    let conversation = adapter(for: session).conversation
    let known = e.facts.transcriptPath.map { conversation.init(path: $0, machine: machine) }
    return {
      if let known, known.exists { return known }
      guard session.started, let account else { return nil }
      return conversation.find(session.claudeSessionId, account: account, cwd: session.cwd, on: machine)
    }
  }

  /// Checks the options of `out`'s item against what sbd knows of the PRs that they ask to merge: the session's own
  /// PR, another session's PR as `origin` may read it, and a PR of the stack that no session owns. It reads only
  /// memory, because the app asks for every summary each second. It runs on the state queue.
  func checkPRs(_ out: inout SessionSummary, of id: String, for origin: RequestOrigin) {
    guard var item = out.triage else { return }
    PRCrossCheck.apply(
      to: &item, list: &out.decisions, repo: out.pr?.repo ?? out.repository, own: out.pr.map(PRCrossCheck.KnownPR.init)
    ) {
      repo, number in
      if let owner = prOwner(besides: id, where: { $0.number == number && Dependencies.sameRepo($0.repo, repo) }) {
        guard showsGitHub(owner, to: origin), let e = entries[owner], let pr = e.facts.pr else { return nil }
        return PRCrossCheck.KnownPR(pr, owner: e.session.name)
      }
      return out.stack?.entries.first {
        $0.session == nil && $0.number == number && Dependencies.sameRepo($0.repo, repo)
      }
      .map(PRCrossCheck.KnownPR.init)
    }
    out.triage = item
  }

  // MARK: Summaries

  /// The account of a one-shot call that sbd makes for the session `id`: `triage.account` when it is set, or else
  /// `headlessAccount(of:)`.
  func triageAccount(for id: String) -> (key: String, account: ClaudeAccount?) {
    if let account = triageClaudeAccount { return (account.folder, account) }
    return headlessAccount(of: id)
  }

  /// The account of a one-shot call that runs as the session `id`. `key` is the account that the call's quota
  /// counts against. `account` is the override that `headlessEnv` applies. It is nil when the call takes the
  /// session's pane environment. A session whose account is a Codex folder takes `headlessStandIn`, because
  /// claude can't run under a Codex folder.
  func headlessAccount(of id: String) -> (key: String, account: ClaudeAccount?) {
    let own = claudeAccount(of: id)
    switch own {
    case .local, .host: return (own.key, nil)
    case .codex: return (headlessStandIn.folder, headlessStandIn)
    }
  }

  /// The Claude account that a one-shot turn runs under in place of a Codex folder: `triage.account`, else the
  /// active account.
  var headlessStandIn: ClaudeAccount { triageClaudeAccount ?? activeAccount }

  /// `triage.account`, or nil when it is unset or names a Codex folder.
  var triageClaudeAccount: ClaudeAccount? {
    config.triage.account.flatMap { claudeAccount(folder: $0) }
  }

  /// Starts the summary of the turn that just ended, when `Triage.needsSummary` says that its item shows one. The
  /// result is a `triage` event keyed by the Stop event.
  /// sbd calls it after each event and tick, and once at startup. A turn gets
  /// one attempt per run of sbd.
  func summarizeTurn(_ id: String, _ verdict: Verdict) {
    guard config.triage.enabled, !loading, let e = entries[id], Triage.needsSummary(e.facts, verdict) else { return }
    let stop = e.facts.lastStop
    guard e.summaryAttempt != stop else { return }
    // A skip records an event, which calls this again. Setting `summaryAttempt` first makes that call return at the
    // guard above.
    entries[id]?.summaryAttempt = stop
    let triage = triageAccount(for: id)
    let skip = e.facts.sessionSummary != nil ? "the session wrote its card" : budgetSkip(e.facts, account: triage.key)
    if let skip {
      record(id, "triage", ["stop": .number(Double(stop)), "skipped": .string(skip)])
      return
    }
    let reply = e.facts.lastReply ?? ""
    let state = verdict.state
    guard Triage.summarizes(e.session.kind) else { return }
    let also = Triage.rulesBesideAsk(e.facts, verdict).map(\.reason)
    // `fold` calls this deep inside whatever recorded the event, such as a `queue.async` block on a GCD thread with a
    // 512 KB stack. `summary` and the evaluation under it take about 190 KB of stack in a debug build. The block
    // below runs them later on a state-queue thread, whose stack holds only that block.
    queue.async { [self] in
      // A turn that ended after this one gets its own summary.
      guard entries[id]?.facts.lastStop == stop else { return }
      var session = summary(id)
      // The summary describes the turn for when the item shows, so the model reads sbd's state, not a snooze's Waiting.
      session.state = state
      let input = TriageSummarizer.input(session: session, reply: reply, also: also)
      let seen = TriageSeen(pr: session.pr?.line, state: state)
      let env = headlessEnv(session: id, account: triage.account)
      triageJobs.addOperation { [self] in
        let call = headlessCall(
          .triage, session: id, arguments: TriageSummarizer.arguments(model: config.triage.model), input: input,
          env: env, folder: home.path, timeout: config.triage.timeoutSeconds
        ) { try TriageSummarizer.parse($0, reply: reply) }
        queue.async { self.finishSummary(id, stop: stop, seen: seen, call) }
      }
    }
  }

  /// Starts the model's brief of the session's PR when `verdict` asks the
  /// user to merge or enqueue it, the poller read the PR's details at its
  /// head, and no brief exists for that head. The result is a `mergeBrief`
  /// event. A head gets one call per run of sbd. A head whose call the budget
  /// skipped gets its call on the first tick after the budget returns. A
  /// session that wrote its own card gets none, because its card shows no
  /// rule's summary.
  func summarizeMerge(_ id: String, _ verdict: Verdict) {
    guard config.triage.enabled, verdict.summarizesPR, let e = entries[id], e.facts.sessionSummary == nil,
      let pr = e.facts.pr, let details = pr.mergeDetails, e.facts.currentMergeBrief == nil
    else { return }
    let key: [String: JSON] = ["pr": .number(Double(pr.number)), "head": .string(pr.headSha)]
    guard
      let triage = claimBrief(
        id, \.mergeBrief, attempt: "#\(pr.number)@\(pr.headSha)", event: MergeBrief.event, key: key)
    else { return }
    let title = pr.title
    runBrief(
      id, .mergeBrief, event: MergeBrief.event, key: key, input: MergeBrief.input(pr, description: details.description),
      arguments: MergeBrief.arguments(model: config.triage.model), account: triage.account,
      what: "#\(pr.number) of \(id)"
    ) { try MergeBrief.parse($0, title: title) }
  }

  /// Starts the model's TL;DR of the plan that the session's first plan card asks the user to approve, when the
  /// session is in the Inbox and no brief exists for that card. The result is a `planBrief` event keyed by the
  /// card's id. The model reads only the plan. A card whose call the budget skipped gets its call on the first tick
  /// after the budget returns.
  func summarizePlan(_ id: String, _ verdict: Verdict) {
    guard config.triage.enabled, !loading, AttentionState.inbox.contains(verdict.state), let e = entries[id],
      let card = e.facts.cards.first(where: { $0.markdown != nil }), let plan = card.markdown, card.id != 0,
      e.facts.planBrief(for: card) == nil
    else { return }
    let key: [String: JSON] = ["card": .number(Double(card.id))]
    guard let triage = claimBrief(id, \.planBrief, attempt: String(card.id), event: PlanBrief.event, key: key)
    else { return }
    runBrief(
      id, .planBrief, event: PlanBrief.event, key: key, input: PlanBrief.input(plan),
      arguments: PlanBrief.arguments(model: config.triage.model), account: triage.account,
      what: "the plan of \(id)", parse: PlanBrief.parse)
  }

  /// Returns the account for a brief's call when `attempt` has not had its call in this run of sbd. When the budget
  /// skips the call, it records one `event` with `key`'s fields and a `skipped` reason, and returns nil until the
  /// budget returns.
  private func claimBrief(
    _ id: String, _ field: WritableKeyPath<Entry, BriefAttempt>, attempt: String, event: String, key: [String: JSON]
  ) -> (key: String, account: ClaudeAccount?)? {
    guard let e = entries[id] else { return nil }
    let last = e[keyPath: field]
    guard last.key != attempt || last.skipped else { return nil }
    let triage = triageAccount(for: id)
    let skip = budgetSkip(e.facts, account: triage.key)
    if last.key == attempt, skip != nil { return nil }
    // A skip records an event, which calls the brief's summarize function again.
    entries[id]?[keyPath: field] = BriefAttempt(key: attempt, skipped: skip != nil)
    if let skip {
      record(id, event, .object(key.merging(["skipped": .string(skip)]) { $1 }))
      return nil
    }
    return triage
  }

  /// Runs a brief's model call on `triageJobs` and records its text or its error as an `event` with `key`'s fields.
  /// `what` names the brief in sbd's log.
  private func runBrief(
    _ id: String, _ kind: HeadlessKind, event: String, key: [String: JSON], input: String, arguments: [String],
    account: ClaudeAccount?, what: String, parse: @escaping (String) throws -> String
  ) {
    let env = headlessEnv(session: id, account: account)
    triageJobs.addOperation { [self] in
      let call = headlessCall(
        kind, session: id, arguments: arguments, input: input, env: env, folder: home.path,
        timeout: config.triage.timeoutSeconds, parse: parse)
      queue.async {
        guard self.entries[id] != nil else { return }
        var data = key.merging(call.reply?.eventFields ?? [:]) { $1 }
        switch call.result {
        case .success(let text): data["text"] = .string(text)
        case .failure(let error):
          logLine("can't summarize \(what): \(error)")
          data["error"] = .string("\(error)")
        }
        self.record(id, event, .object(data))
      }
    }
  }

  /// Why a model call does not run: the account has no quota left, or the
  /// session had its calls for the hour.
  private func budgetSkip(_ facts: SessionFacts, account: String) -> String? {
    if !quota.hasBudget(account: account) { return "no quota left for \(account)" }
    let now = nowMs()
    let calls = facts.summaryCalls.filter { now - $0 < AutoContinue.hourMs }.count
    if calls >= config.triage.perHour { return "\(calls) summaries in the last hour" }
    return nil
  }

  /// `seen` is what the model's input said about the PR and the state. The item compares its PR line with the PR later.
  private func finishSummary(_ id: String, stop: Int64, seen: TriageSeen, _ call: HeadlessOutcome<TriageSummary>) {
    // A call for a turn the user moved on from still counts toward
    // `triage.perHour`. applyTriage ignores its summary because its stop no
    // longer matches.
    guard entries[id] != nil else { return }
    var data: [String: JSON]
    switch call.result {
    case .success(var summary):
      summary.seen = seen
      data = (try? JSON(encoding: summary).object) ?? [:]
    case .failure(let error):
      logLine("can't summarize the reply of \(id): \(error)")
      data = ["error": .string("\(error)")]
    }
    data["stop"] = .number(Double(stop))
    data.merge(call.reply?.eventFields ?? [:]) { $1 }
    record(id, "triage", .object(data))
  }
}

/// The brief whose call this sbd last started or skipped. A key gets one call per run of sbd. A key whose call the
/// budget skipped gets its call once the budget returns.
struct BriefAttempt {
  var key: String?
  var skipped = false
}
