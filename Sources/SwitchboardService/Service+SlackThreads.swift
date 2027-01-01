import Foundation
import SwitchboardCore

/// The scan state of the Slack thread poll, on the state queue.
struct SlackPollState {
  var last: Int64 = 0
  var running = false
  /// The last whole-poll error that sbd logged.
  var lastError: String?
  /// Why the last due scan made no call, while the account has no budget.
  var skip: String?
  /// The thread keys that Check now asked for. The next scan that starts reads them first and drops them from here.
  var soon = Set<String>()
}

/// What sbd learned about one account's Slack connector in this run.
struct SlackAccountState {
  /// The user's own Slack id, from the profile call.
  var selfId: String?
  /// The `--disallowedTools` entries that both calls pass, learned from the init messages that listed extra tools.
  var deny: [String] = []
}

/// The outcome of one poll run: the user's Slack id and each asked thread's result in the order of the asks, or why
/// the whole run failed.
typealias SlackPollOutcome = Result<
  (selfId: String, reads: [Result<SlackPoll.ThreadRead, SlackPoll.ReadError>]), SlackPoll.ReadError
>

/// A good set-time read of the Slack thread that a `reply` wait or a Slack pause condition names.
struct SlackProbe {
  var ref: SlackThreadRef
  var ask: SlackPoll.Ask
  var outcome: SlackPollOutcome
  var now: Int64
}

/// The account that a Slack call runs on, sbd's own, and the call's environment.
struct SlackCaller: Sendable {
  var env: [String: String]
  var account: ClaudeAccount
  /// Ends the call's claude once it returns true.
  var cancelled: @Sendable () -> Bool = { false }
}

/// sbd's own account has no usage left for a Slack call.
struct NoSlackBudget: Error {
  var account: ClaudeAccount
}

/// sbd reads the Slack threads among the sessions' links through headless `claude -p` calls on the claude.ai Slack
/// connector of sbd's own account, and keeps one `slack_threads` row per thread.
extension Service {
  static let slackQueue = DispatchQueue(label: "sbd.slack")
  /// The judges run one at a time on their own queue, so a scheduled poll on `slackQueue` doesn't delay them.
  static let slackJudgeQueue = DispatchQueue(label: "sbd.slack-judge")

  /// The threads that the open `reply` waits and the `reply` pause conditions of `waitHolders` name. sbd keeps
  /// their rows whether or not a link lists them. With `answered` false, it leaves out the condition of a pause that
  /// already has its answer, which sbd keeps but doesn't read until Keep Waiting drops the answer. The condition of a
  /// pause that starts when the turn ends counts too, so sbd keeps a reply that comes during the turn.
  func replyWaitThreads(answered: Bool = true) -> [SlackThreadRef] {
    waitHolders().flatMap { s in answered || s.pause?.answer == nil ? s.trackedWaits : s.waits ?? [] }
      .compactMap { wait in wait.kind == .reply ? wait.replyThread.flatMap(SlackThreadRef.init(target:)) : nil }
  }

  /// Whether sbd reads Slack threads: `slack.pollSeconds` is above 0.
  var slackPollOn: Bool { config.slack.pollSeconds > 0 }

  /// Refuses a reply wait or a Check now while the poll is off.
  func requireSlackPoll() throws {
    guard slackPollOn else {
      throw APIError(
        "sbd doesn't read Slack threads while slack.pollSeconds is 0 in \(home.config), so a reply wait would never "
          + "resolve")
    }
  }

  /// The URL of the one Slack thread among the session's listed links, for a reply wait set without a target. A
  /// reply's link and its thread's link name one thread. It refuses a session with no thread or with several.
  func replyTarget(of id: String) throws -> String {
    let e = entries[id]!
    let threads = SlackWatch.uniqueThreads(e.session.links(found: e.facts.links)).map(\.link)
    let name = e.session.name
    guard threads.count == 1 else {
      throw APIError(
        threads.isEmpty
          ? "\(name) has no Slack thread among its links, so give the thread's link as --target"
          : "\(name) has \(threads.count) Slack threads among its links, so give one as --target: "
            + threads.map(\.url).joined(separator: ", "))
    }
    return threads[0].url
  }

  /// The wait with its thread's status, for a `reply` wait whose URL parses. `watched` is the result of
  /// `watchedSlackKeys`. Only a summary calls it, so no stored wait has the status.
  func withThreadStatus(_ wait: Wait, watched: Set<String>) -> Wait {
    guard wait.kind == .reply, let target = wait.replyThread else { return wait }
    var out = wait
    out.threadStatus = slackStatus(target, watched: watched, lookedAt: wait.created)
    return out
  }

  /// `wait-check`, the Check now of a reply wait, puts the wait's thread first in the next scheduled scan. It starts
  /// no scan. Only the user sends it, because each scan spends this Mac's tokens.
  func waitCheckRequest(_ args: JSON, origin: RequestOrigin) throws -> JSON {
    let id = try lookup(args)
    try requireUser(args, "Only you can check a reply wait's thread now.")
    try requireSlackPoll()
    let wait = try openWait(id, args["wait"]?.string).wait
    guard wait.kind == .reply, let target = wait.replyThread else {
      throw APIError("wait \(wait.id) isn't a reply wait on a Slack thread")
    }
    slackPoll.soon.insert(target.key)
    return try JSON(encoding: summary(id, for: origin))
  }

  /// The links that every session lists, hidden links excluded.
  private func listedLinks() -> [ExternalLink] {
    entries.values.flatMap { $0.session.links(found: $0.facts.links) }
  }

  /// The keys of the threads that sbd still reads for any session. None while the poll is off.
  func watchedSlackKeys(now: Int64) -> Set<String> {
    guard slackPollOn else { return [] }
    return Set(SlackWatch.threads(listedLinks(), now: now, replyWaits: replyWaitThreads(answered: false)).map(\.key))
  }

  /// The link with its Slack thread's status, when it is a Slack link with a row or a watch. `watched` is the
  /// result of `watchedSlackKeys`.
  func withSlackStatus(_ link: ExternalLink, facts: SessionFacts, watched: Set<String>) -> ExternalLink {
    guard let target = link.linkTarget, target.kind == .slack else { return link }
    var out = link
    out.status = slackStatus(target, watched: watched, lookedAt: SlackThreadStatus.lookedAt(link: link, facts: facts))
    return out
  }

  /// The status of the Slack target from its thread's row. `watched` is the result of `watchedSlackKeys`.
  private func slackStatus(_ target: LinkTarget, watched: Set<String>, lookedAt: Int64) -> SlackThreadStatus? {
    SlackThreadStatus(
      target: target, row: slackThreads[target.key], watched: watched.contains(target.key), lookedAt: lookedAt)
  }

  /// Runs on each tick. Once per `slack.pollSeconds`, it drops the rows that neither a session's link nor an open
  /// reply wait names, and reads the watched threads that `SlackPoll.batch` picks, with the ones that Check now
  /// asked for first.
  func pollSlackThreadsIfDue(now: Int64) {
    guard slackPollOn, !slackPoll.running,
      now - slackPoll.last >= Int64(config.slack.pollSeconds * 1000)
    else { return }
    slackPoll.last = now
    let links = listedLinks()
    let replyWaits = replyWaitThreads()
    let kept = Set(links.compactMap(\.linkTarget).filter { $0.kind == .slack }.map(\.key) + replyWaits.map(\.key))
    let stale = slackThreads.keys.filter { !kept.contains($0) }
    if !stale.isEmpty {
      for key in stale { slackThreads[key] = nil }
      saveSlackThreads([:], deleting: stale)
    }
    let refs = SlackWatch.threads(links, now: now, replyWaits: replyWaitThreads(answered: false))
    guard !refs.isEmpty else { return }
    let slack: SlackCaller
    switch budgetedSlackAccount() {
    case .success(let found):
      slack = found
    case .failure(let none):
      let skip = "skipping the Slack poll: \(none.account.folder) has no usage left"
      if slackPoll.skip != skip { logLine(skip) }
      slackPoll.skip = skip
      return
    }
    slackPoll.skip = nil
    let asks = SlackPoll.batch(refs, rows: slackThreads, first: slackPoll.soon).map { ref in
      (
        key: ref.key,
        ask: SlackPoll.Ask(channel: ref.channel, thread: ref.thread, oldest: slackThreads[ref.key]?.oldest)
      )
    }
    slackPoll.soon.subtract(asks.map(\.key))
    slackPoll.running = true
    let model = config.slack.model
    Service.slackQueue.async { [self] in
      let outcome = runSlackPoll(asks.map(\.ask), slack, model: model, now: now)
      queue.sync {
        slackPoll.running = false
        applySlackPoll(outcome, asks: asks, now: now)
      }
    }
  }

  /// The environment of a Slack call and the account that it runs on, sbd's own, or the account when it has no
  /// usage left. The account comes from the environment, so it builds the environment before the budget check.
  private func budgetedSlackAccount() -> Result<SlackCaller, NoSlackBudget> {
    let env = headlessEnv(session: nil, account: nil)
    let account = ClaudeAccount(folder: env["CLAUDE_CONFIG_DIR"] ?? ClaudeAccount.defaultFolder)
    guard quota.hasBudget(account: account.folder) else { return .failure(NoSlackBudget(account: account)) }
    return .success(SlackCaller(env: env, account: account))
  }

  /// How a refusal names the account: `~/.claude` or the account's folder.
  private static func label(_ account: ClaudeAccount) -> String {
    account.isDefault ? "~/.claude" : account.folder
  }

  /// The thread of a request that may set a wait or a pause condition on a Slack thread, read without the state
  /// queue: the `until` link of a `pause` whose condition `surfacesAnswer`, or a `reply` `wait`, whose thread can
  /// come from the session's links. `wait` is the `wait` request's arguments, which it decodes when nil.
  private enum SlackProbeCandidate {
    case pause(link: String)
    case wait(WaitRequest)

    init?(_ request: Request, wait: WaitRequest?) {
      switch request.op {
      case "pause":
        // The condition's kind doesn't depend on the clock, so any `now` reads it.
        guard let text = request.args["until"]?.string, let until = try? Pause.parseUntil(text, now: 0),
          until.surfacesAnswer, let link = until.target
        else { return nil }
        self = .pause(link: link)
      case "wait":
        guard let wait = wait ?? (try? JSONCoding.convert(request.args, to: WaitRequest.self)),
          wait.kind == Wait.Kind.reply.rawValue
        else { return nil }
        self = .wait(wait)
      default:
        return nil
      }
    }
  }

  /// The Slack thread that the candidate's request sets a wait or a pause condition on, with its URL: the thread of
  /// a `reply` `wait`, or the `until` of a `pause` that names one session. It returns nil for a group pause and
  /// for a target that isn't a Slack thread, which the request itself refuses. It refuses what the request would
  /// refuse about its target or scope first. It runs on the state queue.
  private func slackThreadToProbe(_ candidate: SlackProbeCandidate, args: JSON) throws -> (
    ref: SlackThreadRef, url: String
  )? {
    let target: String
    switch candidate {
    case .pause(let link):
      // A group pause refuses a Slack condition itself.
      guard case .session = try pauseTarget(args) else { return nil }
      try refuseSlackPauseWhenDone(args)
      target = link
    case .wait(let wait):
      let id = try lookup(args)
      target = try wait.target ?? replyTarget(of: id)
    }
    return SlackThreadRef.link(target).map { ($0.ref, $0.url) }
  }

  /// Reads the thread that a `reply` `wait` or a Slack pause condition names, with the poll's own calls and checks.
  /// It refuses a thread that the poll could never read, so the request that sets the wait or the condition fails.
  /// A thread with a row reads from the row's `oldest`, as the poll does. It refuses while the poll is off or the
  /// account has no usage left. It returns nil for any other request. `wait` is the `wait` request's arguments when
  /// the caller already decoded them. It runs on the request's thread, outside the state queue and `slackQueue`,
  /// because the read can take minutes. The read ends when `clientGone` turns true, and then it throws. It reads
  /// nothing for a request that `requireOnHost` refuses.
  func probeSlackThread(
    for request: Request, wait: WaitRequest? = nil, origin: RequestOrigin = .mac,
    clientGone: @escaping @Sendable () -> Bool
  ) throws -> SlackProbe? {
    guard let candidate = SlackProbeCandidate(request, wait: wait) else { return nil }
    let setup = try queue.sync {
      () throws -> (ref: SlackThreadRef, url: String, ask: SlackPoll.Ask, slack: SlackCaller, now: Int64)? in
      try requireOnHost(request, origin: origin)
      guard let (ref, url) = try slackThreadToProbe(candidate, args: request.args) else { return nil }
      try requireSlackPoll()
      let slack = try budgetedSlackAccount().mapError {
        APIError("can't check the Slack thread now: \(Self.label($0.account)) has no usage left; try again later")
      }.get()
      let ask = SlackPoll.Ask(channel: ref.channel, thread: ref.thread, oldest: slackThreads[ref.key]?.oldest)
      return (ref, url, ask, slack, nowMs())
    }
    guard let setup else { return nil }
    var slack = setup.slack
    slack.cancelled = clientGone
    let outcome = runSlackPoll([setup.ask], slack, model: config.slack.model, now: setup.now)
    // A client with a shorter timeout can disconnect during the read. Its caller saw a failure, so sbd sets nothing.
    if clientGone() { throw APIError("cancelled") }
    let connector = "the claude.ai Slack connector of \(Self.label(setup.slack.account))"
    switch outcome {
    case .failure(let error):
      throw APIError("can't read Slack threads with \(connector): \(error.reason)")
    case .success(let poll):
      if case .failure(let error) = poll.reads[0] {
        throw APIError(
          "can't read the Slack thread \(setup.url) with \(connector): \(error.reason). sbd would never see a reply")
      }
    }
    return SlackProbe(ref: setup.ref, ask: setup.ask, outcome: outcome, now: setup.now)
  }

  /// Refuses a `reply` wait or a Slack pause condition unless `probed`, the thread that `route` read before the
  /// request, is its thread. A caller that skips `route` skips the read, so it fails here.
  func requireProbed(_ wait: Wait, _ probed: SlackThreadRef?) throws {
    guard let thread = wait.replyThread, probed?.key == thread.key else {
      throw APIError(
        "sbd sets a reply wait or a Slack --until only after it checked that it can read the thread, and it didn't "
          + "check \(wait.url ?? "this thread")")
    }
  }

  /// Refuses a Slack pause condition on a session that is marked done. `waitHolders` leaves that session out, so sbd
  /// would never see the answer. The session can be marked done during the thread's read, so `route` checks again
  /// after it. It runs on the state queue.
  func refuseSlackPauseWhenDone(_ args: JSON) throws {
    guard case .session(let id) = try pauseTarget(args), let session = entries[id]?.session, session.done else {
      return
    }
    throw APIError(
      "\(session.name) is marked done, so sbd wouldn't look for the answer. Mark it not done first")
  }

  /// Stores the probe's read in its thread's row, so the first scheduled poll reads only what came after it. Then it
  /// throws when the client is gone, because a request can wait on a host for seconds after the read, and the client
  /// can cancel meanwhile. It runs on the state queue.
  func applySlackProbe(_ probe: SlackProbe, clientGone: () -> Bool) throws {
    applySlackPoll(probe.outcome, asks: [(key: probe.ref.key, ask: probe.ask)], now: probe.now)
    if clientGone() { throw APIError("cancelled") }
  }

  /// Learns the user's Slack id when this run doesn't know it yet, then reads the threads. It runs on `slackQueue`
  /// or on a request's thread.
  private func runSlackPoll(_ asks: [SlackPoll.Ask], _ slack: SlackCaller, model: String, now: Int64)
    -> SlackPollOutcome
  {
    slackSelfId(slack, model: model).flatMap { selfId in
      readSlackThreads(asks, selfId: selfId, slack, model: model, now: now).map { (selfId: selfId, reads: $0) }
    }
  }

  /// The user's Slack id, from a profile call when this run doesn't know it yet. A successful call caches the id.
  func slackSelfId(_ slack: SlackCaller, model: String) -> Result<String, SlackPoll.ReadError> {
    if let known = slackAccounts.withLock({ $0[slack.account.folder]?.selfId }) { return .success(known) }
    let profile = slackCall(
      .slackSelf, allowed: SlackPoll.profileTool, schema: SlackPoll.selfSchema, system: SlackPoll.selfSystem,
      model: model, input: SlackPoll.selfInput, timeout: 60, slack, parse: SlackPoll.parseSelf)
    switch profile {
    case .success(let id):
      slackAccounts.withLock { $0[slack.account.folder, default: SlackAccountState()].selfId = id }
      return .success(id)
    case .failure(let error):
      return .failure(SlackPoll.ReadError("can't read your Slack profile: \(error)"))
    }
  }

  /// Reads the asked threads in one call. `selfId` is the user's Slack id, which a read excludes from the replies that
  /// aren't yours.
  func readSlackThreads(
    _ asks: [SlackPoll.Ask], selfId: String, _ slack: SlackCaller, model: String, now: Int64
  ) -> Result<[Result<SlackPoll.ThreadRead, SlackPoll.ReadError>], SlackPoll.ReadError> {
    slackCall(
      .slackThreads, allowed: SlackPoll.readTool, schema: SlackPoll.threadsSchema, system: SlackPoll.threadsSystem,
      model: model, input: SlackPoll.threadsInput(asks), timeout: 60 + 20 * Double(asks.count), slack,
      parse: { try SlackPoll.parseThreads($0, asked: asks, you: selfId, now: now) })
  }

  /// Starts the judge of the session's Slack condition on `slackJudgeQueue`, and applies its result to the session on
  /// the state queue. The judge sets the session's `lastTry` when it starts. It starts nothing and returns false
  /// while the account has no usage left. It runs on the state queue.
  func startSlackJudge(
    _ id: String, condition: String, candidate: SlackPoll.Header, ask: SlackJudge.Ask, now: Int64
  ) -> Bool {
    guard case .success(let slack) = budgetedSlackAccount() else { return false }
    let model = config.slack.model
    Service.slackJudgeQueue.async { [self] in
      queue.sync { entries[id]?.slackJudge?.lastTry = nowMs() }
      let result = slackSelfId(slack, model: model).flatMap { selfId in
        slackCall(
          .slackJudge, allowed: SlackPoll.readTool, schema: SlackJudge.schema, system: SlackJudge.system,
          model: model, input: SlackJudge.input(ask, you: selfId), timeout: 80, slack,
          parse: { try SlackJudge.parse($0, ask: ask, you: selfId, now: now) })
      }
      queue.sync { applySlackJudgment(id, condition: condition, candidate: candidate, ask: ask, result) }
    }
    return true
  }

  /// One Slack call whose one tool is `allowed`, with the deny entries that the account's state holds. When its init
  /// lists tools beyond its own, sbd adds deny entries for them to the account's state and retries once. It doesn't
  /// hold the lock while claude runs, so Slack calls on other threads don't wait. A failure comes back on one line.
  private func slackCall<T>(
    _ kind: HeadlessKind, allowed: String, schema: JSON, system: String, model: String, input: String,
    timeout: Double, _ slack: SlackCaller, parse: (String) throws -> T
  ) -> Result<T, SlackPoll.ReadError> {
    let label = Self.label(slack.account)
    let folder = slack.account.folder
    func attempt(deny: [String]) -> (Result<T, any Error>, extra: [String]) {
      let handler = SlackPoll.LineHandler(allowed: allowed, account: label)
      let call = headlessCall(
        kind, session: nil,
        arguments: SlackPoll.arguments(model: model, schema: schema, system: system, allowed: allowed, deny: deny),
        input: input, env: slack.env, folder: home.path, timeout: timeout, cancelled: slack.cancelled,
        onLine: handler.onLine, parse: parse)
      return (call.result, handler.extraTools)
    }
    let first = attempt(deny: slackAccounts.withLock { $0[folder]?.deny ?? [] })
    var result = first.0
    if case .failure(let error) = result, error is Headless.Refused, !first.extra.isEmpty {
      let entries = SlackPoll.denyEntries(for: first.extra)
      let deny = slackAccounts.withLock { accounts in
        var state = accounts[folder] ?? SlackAccountState()
        for entry in entries where !state.deny.contains(entry) { state.deny.append(entry) }
        accounts[folder] = state
        return state.deny
      }
      result = attempt(deny: deny).0
    }
    return result.mapError { SlackPoll.ReadError(oneLine("\($0)", max: 300)) }
  }

  /// Updates each asked thread's row. A failed read sets the row's error and keeps what an earlier read found. A
  /// successful read records `now`, the scan's time, so a read never claims a time after a reply that it missed.
  private func applySlackPoll(_ outcome: SlackPollOutcome, asks: [(key: String, ask: SlackPoll.Ask)], now: Int64) {
    switch outcome {
    case .failure(let error):
      if slackPoll.lastError != error.reason { logLine("Slack poll failed: \(error.reason)") }
      slackPoll.lastError = error.reason
    case .success:
      slackPoll.lastError = nil
    }
    var changed: [String: SlackThread] = [:]
    for (i, (key, ask)) in asks.enumerated() {
      let before = slackThreads[key]
      var row = before ?? SlackThread(channel: ask.channel, thread: ask.thread)
      row.tried = now
      switch outcome {
      case .failure(let error):
        row.error = error.reason
      case .success(let poll):
        switch poll.reads[i] {
        case .success(let read):
          if let other = read.lastOther { row.record(other: other) }
          // A read that started before another read of this thread applied its result would count the same replies
          // twice.
          guard before?.oldest == ask.oldest else { break }
          row.replies = ask.oldest == nil ? read.count : (row.replies ?? 0) + read.count
          if let ts = read.lastReplyTs, let user = read.lastReplyUser {
            row.lastReplyTs = ts
            row.lastReplyUser = user
            row.lastReplyName = read.lastReplyName
            row.lastReplyYou = user == poll.selfId
          }
          row.read = now
          row.error = nil
        case .failure(let error):
          if row.error != error.reason { logLine("can't read the Slack thread \(key): \(error.reason)") }
          row.error = error.reason
        }
      }
      if row != before {
        slackThreads[key] = row
        changed[key] = row
      }
    }
    if !changed.isEmpty { saveSlackThreads(changed, deleting: []) }
  }

  private func saveSlackThreads(_ threads: [String: SlackThread], deleting: [String]) {
    logFailure("can't store the Slack threads") { try store.save(slackThreads: threads, deleting: deleting) }
  }
}
