import Foundation
import SwitchboardCore

extension Service {
  /// `caller` sent the request. A `choose` passes it on with `origin`, so the request that the option makes checks
  /// the sender of the click as that request's own command does. A `choose` from the phone page passes its caller
  /// on with `chosen` set. That caller may send only the `send` or `answer` that the option makes. A chosen request
  /// that reads a Slack thread first checks `hookGone`, so it sets nothing for a client that is gone.
  func triageRequest(
    _ request: Request, origin: RequestOrigin, caller: Caller, hookGone: @escaping @Sendable () -> Bool
  ) throws -> Response {
    let args = request.args
    switch request.op {
    case "triage":
      return .success(try queue.sync { try JSON(encoding: Triage.order(summaries())) })
    case "choose":
      let chosen = try queue.sync { try chooseRequest(args, caller: caller) }
      let next: Caller = if case .web(let device, _) = caller { .web(device: device, chosen: true) } else { caller }
      return handle(chosen, origin: origin, caller: next, hookGone: hookGone)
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
  /// sbd's merge item, because whether to merge is the parent's own decision. It also leaves out a paused child that
  /// isn't marked done, because a parent hears nothing about one.
  private func childItems(of id: String, for origin: RequestOrigin) -> [JSON] {
    let watched = watchedSlackKeys(now: nowMs())
    let children: [SessionSummary] = entries.values
      .filter { parentOf($0.session) == id && !$0.session.isPausedNotDone }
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
  /// with its `ref`, `label`, and `action`, and with its `message` when it sends one, so every stale-item check runs.
  /// It may pick only `webActions`. It may not reply to the operator's report.
  func chooseRequest(_ args: JSON, caller: Caller) throws -> Request {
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
    let stale = APIError("\(name) has a new item since you looked. Look again")
    // The caller's `ref` names the item that the user saw.
    if let ref = args["ref"]?.string, ref != item.ref {
      throw stale
    }
    let option: TriageOption
    if let keys = args["options"]?.array {
      let keys = keys.map { $0.string ?? "" }
      let checks: [(field: String, now: (TriageOption) -> String?)] = [
        ("labels", { $0.label }), ("messages", { $0.sentText }),
      ]
      for (field, now) in checks {
        guard let value = args[field] else { continue }
        guard let seen = value.strings, seen.count == keys.count else {
          throw APIError("\(field) must list one text for each of the options")
        }
        // `picks` merges two identical options, so its result can hold fewer options than there are texts.
        guard zip(keys, seen).allSatisfy({ (try? item.option($0)).flatMap(now) == $1 }) else { throw stale }
      }
      option = Triage.combined(try item.picks(keys))
    } else {
      guard let key = args["option"]?.string else { throw APIError("name an option, by number or label") }
      option = try item.option(key)
      // A poll can change the rules beside a reply's ask without a new ref, which moves the options under a number.
      if let action = args["action"]?.string, action != option.action.rawValue {
        throw stale
      }
      if let label = args["label"]?.string, label != option.label {
        throw stale
      }
      // Two PR rules can write the same label with different messages.
      if let message = args["message"] {
        guard let message = message.string else { throw APIError("message must be the text that the option sends") }
        guard message == option.sentText else { throw stale }
      } else if web, option.sentText != nil {
        throw APIError("a choice from the phone page names the message that the option sends")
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
    // Only `choose` knows whose option the user picked. The text can be the same as a PR rule's message.
    // `send` checks the item's ref again for each request that carries `answersCard`, whether it is true or false.
    let answersCard = item.answersCard(option)
    func send(_ text: String, via: String) -> Request {
      Request(
        op: "send",
        args: [
          "session": session, "text": .string(text), "ref": .string(item.ref), "insideClaude": insideClaude,
          "via": .string(via), "answersCard": .bool(answersCard),
        ])
    }
    func reviewed() throws -> (MergeReview, PRSummary) {
      guard let review = item.review, let pr = shown.pr else { throw APIError("\(name) has no review threads") }
      return (review, pr)
    }
    switch option.action {
    case .send:
      return send(option.messageOrLabel, via: "option")
    case .reply:
      let text = args["text"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !text.isEmpty else { throw APIError("\(option.label) needs the text to send") }
      if item.source == .report { return try operatorReply(id, item, text, insideClaude: insideClaude) }
      return send(text, via: "inbox")
    case .merge:
      return Request(op: "merge", args: ["session": session])
    case .dismiss:
      return Request(op: "merge", args: ["session": session, "dismiss": true, "ref": .string(item.ref)])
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
    case .pause:
      guard let link = option.until ?? args["text"]?.string, !link.allSatisfy(\.isWhitespace) else {
        throw APIError("\(option.label) needs the link of the Slack message, as its text")
      }
      var pause: [String: JSON] = ["session": session, "until": .string(try SlackThreadRef.requireLink(link))]
      if let reason = option.reason { pause["reason"] = .string(reason) }
      return Request(op: "pause", args: .object(pause))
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
      case .answer: answer["answers"] = [.string(option.messageOrLabel)]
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
  /// hook's reply also answers when the read fails, as `TranscriptRead.run`
  /// says.
  private func reply(_ request: Request, origin: RequestOrigin) throws -> JSON {
    let limit = HostReadLimit(seconds: config.hostReadSeconds)
    let (transcript, held) = try queue.sync { () -> (TranscriptRead, HookReply) in
      try requireOnHost(request, origin: origin)
      let id = try lookup(request.args)
      return (transcriptRead(of: id, within: limit), HookReply(entries[id]!.facts))
    }
    return try reply(of: transcript.id, held: held) { try transcript.run { $0?.tail().lastReply } }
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

  /// The answer of `reply` for the session, where `held` is what sbd held before `readLastReply`, which reads the
  /// transcript. A reply from the transcript goes with `held.turnRunning`, because the turn can write more after the
  /// read. Without one, the answer takes what sbd holds after the read ended or failed, so a Stop hook that arrives
  /// during the read counts. The state queue can be busy with another request's tmux command. After
  /// `heldReplyWaitSeconds` the answer is `held`.
  func reply(of id: String, held: HookReply, readLastReply: () throws -> String?) throws -> JSON {
    func answer(_ reply: String, source: String, turnRunning: Bool) -> JSON {
      [
        "session": .string(id), "reply": .string(reply), "source": .string(source), "turnRunning": .bool(turnRunning),
      ]
    }
    let read = Result { try readLastReply() }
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

  /// The last reply in the conversation of session `id`, else `hooked`, the one that its Stop hook reported. It reads
  /// the transcript, so it runs off the state queue.
  static func lastReply(
    of id: String, _ conversation: (any Conversation)?, hooked: String?
  ) throws -> String {
    if let text = conversation?.tail().lastReply { return text }
    guard let hooked else { throw APIError("\(id) has no reply yet") }
    return hooked
  }

  /// The `item-context` request: the transcript steps that lead up to the
  /// session's current item, as `ItemContext`. `steps` counts the steps
  /// before the anchor, from 1 to `ItemContext.maxSteps`. Like `chatLog`'s
  /// assistant-only read, it returns only Claude's steps, so it serves any
  /// session. It reads the transcript off the state queue, and fails as
  /// `TranscriptRead.run` says.
  private func itemContext(_ args: JSON) throws -> JSON {
    let limit = HostReadLimit(seconds: config.hostReadSeconds)
    let (transcript, ref, anchor) = try queue.sync { () -> (TranscriptRead, String?, TranscriptAnchor) in
      let id = try lookup(args)
      let item = summary(id).triage
      let facts = entries[id]!.facts
      let anchor = TranscriptAnchor.of(item: item, facts: facts)
      return (transcriptRead(of: id, within: limit), item?.ref, anchor)
    }
    let steps = min(max(args["steps"]?.int ?? ItemContext.defaultSteps, 1), ItemContext.maxSteps)
    let read = try transcript.run { $0?.context(anchor: anchor, steps: steps) }
    return try JSON(
      encoding: ItemContext(
        session: transcript.id, ref: ref, anchor: anchor.kind, anchored: read?.anchored ?? false,
        more: read?.more ?? false, steps: read?.steps ?? []))
  }

  /// Runs on the state queue. It returns a function that finds the session's
  /// transcript, so that the file checks and the folder search run off the queue.
  /// On a host, a command without an answer reads as a missing file or folder. `transcriptRead` fails instead.
  func transcriptFinder(_ id: String) -> () -> (any Conversation)? {
    let machine = site(for: entries[id]!.session).machine
    // A host whose site is not ready has no known folder, so the finder searches nothing.
    let find = transcriptLookup(id, account: try? conversationAccount(of: entries[id]!.session))
    return { find?(machine) }
  }

  /// One request's read of a session's transcript.
  struct TranscriptRead {
    let id: String
    fileprivate let site: any SessionSite
    fileprivate let limit: HostReadLimit
    /// Nil when the session has no transcript to look for.
    fileprivate let find: ((any Machine) throws -> (any Conversation)?)?

    /// Runs `body` off the state queue with the transcript, or with nil when the session has none. It throws when the
    /// read outlasts the limit. On a host it also throws when the host isn't connected or set up, or left any command
    /// of the read without an answer, because the transcript could then look missing or empty.
    func run<T: Sendable>(_ body: @escaping @Sendable ((any Conversation)?) throws -> T) throws -> T {
      let what = "the read of \(id)'s transcript"
      return try limit.run(what) { [self] in
        guard let find else { return try body(nil) }
        return try site.scoped(what) { scope in try body(find(limit.gate(scope.site.machine))) }
      }
    }
  }

  /// The read of the session's transcript for a request with `limit`. It runs on the state queue.
  func transcriptRead(of id: String, within limit: HostReadLimit) -> TranscriptRead {
    let session = entries[id]!.session
    // The home folder of a host that isn't set up is unknown. Only `run` throws that error, so that `reply` can still
    // answer from the Stop hook.
    let account = Result { try conversationAccount(of: session) }
    let lookup = transcriptLookup(id, account: try? account.get())
    return TranscriptRead(
      id: id, site: site(for: session), limit: limit,
      find: lookup.map { lookup in
        { machine in
          _ = try account.get()
          return lookup(machine)
        }
      })
  }

  /// As `transcriptFinder`, but the returned function searches on the machine that it gets, and gives it to the
  /// transcript. It searches the folders of `account`, and none without one. It returns nil for a session that sbd
  /// hasn't seen start and whose hooks named no transcript, because there is nothing to look for.
  func transcriptLookup(_ id: String, account: String?) -> ((any Machine) -> (any Conversation)?)? {
    let e = entries[id]!
    let session = e.session
    let conversation = adapter(for: session).conversation
    let known = e.facts.transcriptPath
    guard session.started || known != nil else { return nil }
    return { machine in
      if let known = known.map({ conversation.init(path: $0, machine: machine) }), known.exists { return known }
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
  /// result is a `triage` event keyed by `lastStop`.
  /// sbd calls it after each event and tick, and once at startup. A turn gets
  /// one attempt per run of sbd.
  /// The turn of a paused session gets its summary too, from the unpaused verdict, so the item has it when it shows.
  func summarizeTurn(_ id: String, _ verdict: Verdict) {
    guard config.triage.enabled, !loading, let e = entries[id], e.facts.lastStop != e.summaryAttempt,
      Triage.mayNeedSummary(e.facts)
    else { return }
    let readsUnpaused = e.session.isPausedNotDone && verdict.pauseDue == nil
    let verdict = readsUnpaused ? unpaused(e.session, e.facts, now: nowMs()) : verdict
    guard Triage.needsSummary(e.facts, verdict) else { return }
    let stop = e.facts.lastStop
    // A skip records an event, which calls this again. Setting `summaryAttempt` first makes that call return at the
    // guard above.
    entries[id]?.summaryAttempt = stop
    let triage = triageAccount(for: id)
    let skip =
      e.facts.sessionSummary != nil
      ? "the session wrote its card" : budgetSkip(e.facts.summaryCalls, account: triage.key)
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
      // The summary describes the turn for when the item shows, so the model reads sbd's state, not the Waiting of an
      // acknowledged item.
      session.state = state
      if readsUnpaused { session.reason = verdict.reason }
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
    let last = e.planBrief
    guard last.card != card.id || last.skipped else { return }
    let triage = triageAccount(for: id)
    let skip = budgetSkip(e.facts.summaryCalls, account: triage.key)
    if last.card == card.id, skip != nil { return }
    // A skip records an event, which calls this again.
    entries[id]?.planBrief = PlanBriefAttempt(card: card.id, skipped: skip != nil)
    if let skip {
      record(id, PlanBrief.event, .object(key.merging(["skipped": .string(skip)]) { $1 }))
      return
    }
    let env = headlessEnv(session: id, account: triage.account)
    triageJobs.addOperation { [self] in
      let call = headlessCall(
        .planBrief, session: id, arguments: PlanBrief.arguments(model: config.triage.model),
        input: PlanBrief.input(plan), env: env, folder: home.path, timeout: config.triage.timeoutSeconds
      ) { ["text": JSON.string(try PlanBrief.parse($0))] }
      queue.async {
        guard self.entries[id] != nil else { return }
        self.record(
          id, PlanBrief.event, .object(key.merging(self.briefFields(call, what: "the plan of \(id)")) { $1 }))
      }
    }
  }

  /// The fields that a brief's event records of its call: the tokens and the model, with either the brief or the error.
  /// `what` names the brief in sbd's log.
  func briefFields(_ call: HeadlessOutcome<[String: JSON]>, what: String) -> [String: JSON] {
    let fields = call.reply?.eventFields ?? [:]
    switch call.result {
    case .success(let brief): return fields.merging(brief) { $1 }
    case .failure(let error):
      logLine("can't summarize \(what): \(error)")
      return fields.merging(["error": .string("\(error)")]) { $1 }
    }
  }

  /// Why a model call does not run: the account has no quota left, or the session had its calls for the hour. `calls`
  /// holds the times of the session's calls that count against the same `triage.perHour`, and `what` names them in the
  /// reason.
  func budgetSkip(_ calls: [Int64], of what: String = "summaries", account: String) -> String? {
    if !quota.hasBudget(account: account) { return "no quota left for \(account)" }
    let now = nowMs()
    let count = calls.filter { now - $0 < AutoContinue.hourMs }.count
    if count >= config.triage.perHour { return "\(count) \(what) in the last hour" }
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

/// The plan card whose brief this sbd last started or skipped. A card gets one call per run of sbd. A card whose call
/// the budget skipped gets its call once the budget returns.
struct PlanBriefAttempt {
  var card: Int64?
  var skipped = false
}
