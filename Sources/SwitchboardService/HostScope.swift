import Foundation
import SwitchboardCore

/// What a request that arrived on host h's socket may do. It denies by default: an op that `rules` doesn't name
/// fails, and so does a key that the op's rule doesn't list. Each key that names a session resolves among h's
/// sessions only, and `authorize` replaces it with that session's exact id, so the op's own `lookup` over every
/// session finds the same one.
///
/// `authorize` runs on the state queue before the op. The op checks again in the state queue block that runs it,
/// through `Service.requireOnHost`, that each session the request names is still on h. `create` checks a new
/// session's parent itself, as does `startSession` before it makes the worktree. A host's request never counts as the
/// user's, so no op here answers for the user.
enum HostScope {
  struct Rule {
    /// Every key that the op reads.
    var keys: Set<String>
    /// The keys whose string names one session.
    var refs: [String] = []
    /// The keys whose list of strings names sessions.
    var refLists: [String] = []
    /// `target` names a session when `kind` is `session`.
    var waitTarget = false
    /// The op starts a session, so its `host` is absent or h, and `authorize` sets it to h.
    var creates = false
    /// The op asks for a session, so a per-session box can't send it. `authorize` refuses the boxes of `creates` too.
    var refusesBoxes = false
  }

  private static let session = Rule(keys: ["session"], refs: ["session"])
  /// The keys that `noteRequest`, `makeNote`, and `resolveNote` read.
  private static let noteKeys: Set<String> = ["session", "text", "by", "kind", "note"]
  /// The keys that `sessionLinkRequest` and `requireOwnSession` read.
  private static let linkKeys: Set<String> = ["session", "url", "title", "link", "by", "caller"]
  /// The fields of `WaitRequest`, and the keys that `waitRequest` reads for `clear-wait` and `resolve-wait`.
  private static let waitKeys: Set<String> = [
    "session", "kind", "target", "who", "environment", "service", "state", "until", "since", "note", "then", "by",
    "needsYou", "wait", "outcome", "caller",
  ]

  /// The ops that a host may send, with the keys that each one reads.
  static let rules: [String: Rule] = [
    "ping": Rule(keys: []),
    "ls": Rule(keys: []),
    "get": session, "reply": session, "terminals": session, "stop": session, "brief": session,
    "screen": Rule(keys: ["session", "pane", "colors"], refs: ["session"]),
    "shell": Rule(keys: ["session", "open"], refs: ["session"]),
    "open": Rule(keys: ["session", "terminals"], refs: ["session"]),
    // No `group`, because a project can hold sessions off the host. `attributed` replaces `by` and `insideClaude`, and
    // refuses or drops a `from` that isn't the sender.
    "resume": Rule(
      keys: ["session", "prompt", "message", "by", "from", "insideClaude"], refs: ["session", "from"]),
    "done": Rule(keys: ["session", "done"], refs: ["session"]),
    "rename": Rule(keys: ["session", "name"], refs: ["session"]),
    "issue": Rule(keys: ["session", "issue", "clear"], refs: ["session"]),
    "note": Rule(keys: noteKeys, refs: ["session"]),
    "remove-note": Rule(keys: noteKeys, refs: ["session"]),
    "resolve-note": Rule(keys: noteKeys, refs: ["session"]),
    "link-add": Rule(keys: linkKeys, refs: ["session", "caller"]),
    "link-rm": Rule(keys: linkKeys, refs: ["session", "caller"]),
    "wait": Rule(keys: waitKeys, refs: ["session"], waitTarget: true),
    "clear-wait": Rule(keys: waitKeys, refs: ["session"]),
    "resolve-wait": Rule(keys: waitKeys, refs: ["session"]),
    "events": Rule(
      keys: ["session", "sessions", "since", "limit", "all", "kinds", "full"], refs: ["session"], refLists: ["sessions"]
    ),
    // No `images`, so the path that reads image files never runs. `sb` inside Claude sends `insideClaude`, which
    // `attributed` sets on every host's request anyway.
    "send": Rule(keys: ["session", "text", "from", "insideClaude"], refs: ["session", "from"]),
    "items-sources": Rule(keys: []),
    "items": Rule(keys: ["source", "view"]),
    "item": Rule(keys: ["source", "id"]),
    "summary-set": Rule(keys: ["session", "card"], refs: ["session"]),
    // From a host, the op refuses every group but the one of the session that `session` names.
    "group-show": Rule(keys: ["session", "group"], refs: ["session"]),
    // No `account` or `group`.
    "new": Rule(
      keys: [
        "path", "branch", "base", "name", "worktree", "prompt", "model", "parent", "autoMode", "planMode", "manualMode",
        "host", "issue", "requestId",
      ],
      refs: ["parent"], creates: true),
    // No `account`, `group`, `followup`, or `after`.
    "spawn": Rule(
      keys: [
        "repository", "branch", "prompt", "base", "wait", "parent", "name", "model", "autoMode", "planMode", "host",
      ],
      refs: ["parent"], creates: true),
    // They start nothing, so `authorize` sets no `host`. The user's card shows every key but `caller`.
    "local-start-ask": Rule(
      keys: LocalStartRequest.keys.union(["caller"]), refs: ["caller"], refusesBoxes: true),
    "local-start-pending": Rule(keys: ["card", "caller"], refs: ["caller"], refusesBoxes: true),
  ]

  private static let stops =
    "sbd can't tell whether a client on a host runs inside the session that this would stop. Run it on this Mac"
  private static let reaches = "it reaches sessions on this Mac"
  private static let actsHere = "it acts on this Mac, on GitHub with this Mac's login, or on every session"

  /// Every other op of the service's routers, with the reason a host can't send it. `hook` and `cli` take their
  /// own paths in `handleHostRequest`.
  static let refused: [String: String] = {
    var refused: [String: String] = [:]
    for op in ["rm", "cleanup", "rm-done", "manager-end"] { refused[op] = stops }
    for op in [
      "send-group", "send-pending", "group-ls", "group-add", "group-rm", "group-move", "group-note", "group-describe",
      "group-describe-approve", "group-link-add", "group-link-approve", "group-link-rm", "group-account",
      "group-suggest", "manager",
      "manager-ls", "manager-hint",
      "manager-mcp", "manager-skills", "chat", "chat-log", "chat-ls",
      "parent",
      // The records hold replies from sessions on this Mac.
      "project-history", "project-history-forget", "project-history-backfill",
    ] {
      refused[op] = reaches
    }
    for op in [
      "import", "importable", "accounts", "account-use", "account-move", "account-add", "usage", "mcp", "hosts",
      "host-connect", "host-setup", "host-doctor",
      "slash-commands", "removed-ls", "manager-pin", "manager-model", "operator-model", "operator-judge",
      "item-context", "manager-mcp-request", "operator", "operator-chat",
      "operator-report", "operator-reports", "operator-tasks", "finish-task", "wait-approve", "wait-check", "quick-ask",
      "ref-details", "pause",
      "pause-reminder", "pause-keep-waiting",
      "highlight",
      "schedule",
      "schedules", "remove-schedule", "pause-schedule", "edit-schedule", "run-schedule", "schedule-log",
      "schedule-pending", "type-held", "rm-plan",
      "rm-queue",
      "rm-cancel", "rm-keep", "rm-retry",
      "removal-notices", "removal-notice-dismiss",
      "host-disconnect", "live", "live-next", "auto-mode", "open-shell", "auto-remove", "done-worktree",
      "autocontinue", "snapshots",
      "reclaim", "restore",
      "poll", "poll-health", "sources",
      "repos",
      "repo-add",
      "clock",
      "triage", "choose", "decisions", "decision-answer", "decision-submit", "decision-resend", "decision-discard",
      "decision-ask",
      "plan-attach", "plan-update", "plan-propose", "plan-apply", "plan-artifact-read", "plan-artifact-rewrite",
      "plan-artifact-apply", "plan-artifact-reject", "plan-artifact-report", "plan-followup", "plan-ls", "plan-get",
      "plan-detach", "plan-auto", "plan-proposals", "plan-reject", "followup-add", "followup-ls", "followup-start",
      "followup-rm", "followup-import", "docket-start", "merge", "review", "ack", "resolved-todos",
      "dependency-resolved", "activity", "activity-report", "activity-clear", "activity-record", "activity-metrics",
      "headless-usage", "session-tokens",
      "stats", "draft-post", "draft-check", "issues",
      "issues-refresh", "issues-start", "issues-clone", "issues-source-add", "issues-source-rm", "issues-settings",
      "issues-dismiss", "link-open",
      // They read the PostHog key from this Mac's Keychain. selfdriving-key writes it there. selfdriving-run starts a
      // cloud task. selfdriving-start and selfdriving-release write claims to PostHog and start or keep sessions,
      // which can run on this Mac or on another host.
      "selfdriving", "selfdriving-refresh", "selfdriving-report", "selfdriving-run", "selfdriving-settings",
      "selfdriving-setup", "selfdriving-key", "selfdriving-start", "selfdriving-release",
      "selfdriving-wait",
      // The source runs on this Mac with this Mac's login, and a start makes a session here.
      "items-refresh", "items-start", "items-do", "items-release",
      // An extension's server and its API key are this Mac's.
      "extensions", "extension-add", "extension-rm", "extension-enable", "extension-approve", "extension-settings",
      "extension-signin", "extension-signin-wait", "extension-signin-cancel", "extension-signout",
      "extension-browse", "extension-preview", "extension-install", "extension-order",
    ] {
      refused[op] = actsHere
    }
    for op in ["argocd-login-start", "argocd-login-wait", "argocd-status"] {
      refused[op] = "the ArgoCD login runs on the Mac, in its browser"
    }
    refused["answer"] = "only you can answer a card, from the Switchboard app"
    // A terminal on this Mac can't clear the chat either, so the refusal names the app.
    refused["operator-clear"] = Service.operatorClearRefusal
    refused["explain"] = "sbd can explain only a session on this Mac"
    refused["profile"] = "only this Mac's user reads or changes the profile"
    return refused
  }()

  static func notOnHost(_ host: String) -> APIError { APIError("that session is not on \(host)") }

  static let boxCreates = APIError("a session on a per-session box can't start sessions. Start them from the Mac")

  /// The request with each session reference replaced by the exact id of a session at site `key`, and the `host`
  /// of `new` and `spawn` set to the site's host. It throws for an op that `rules` doesn't name, for arguments
  /// that aren't an object, for a key outside the op's rule, and for a reference that names no single session at
  /// `key`. `sessions` is every session that sbd holds. It runs on the state queue.
  static func authorize(_ request: Request, site key: SiteKey, sessions: [Session]) throws -> Request {
    let op = request.op
    let host = key.host
    guard let rule = rules[op] else {
      throw APIError("\(op) can't run from \(host)\(refused[op].map { ": \($0)" } ?? "")")
    }
    // A child would get a billed box of its own, which its parent's box could not see.
    if rule.creates || rule.refusesBoxes, case .box = key { throw boxCreates }
    guard var args = request.args.object else { throw APIError("\(op) from \(host) takes an object of arguments") }
    let unread = Set(args.keys).subtracting(rule.keys)
    guard unread.isEmpty else {
      throw APIError("\(op) from \(host) doesn't take \(unread.sorted().joined(separator: ", "))")
    }
    try mapRefs(&args, rule) { value, field in
      guard let ref = value.string else { throw APIError("\(field) names a session by its id or name") }
      return .string(try resolve(ref, site: key, sessions: sessions))
    }
    if rule.waitTarget, !namesSessionTarget(args), let text = args["target"]?.string,
      Wait.PullRequest(parsing: text)?.repository != nil
    {
      // This Mac's GitHub login polls the PR, so a host may name only a PR of its session's own repo.
      throw APIError("a wait from \(host) names a PR by its number in the session's repo")
    }
    if rule.creates {
      var named: String?
      if let value = args["host"] {
        guard let name = value.string else { throw APIError("host is a host name") }
        named = name
      }
      args["host"] = try SessionHost.choose(named: named, parent: nil, origin: .remote(key)).map(JSON.string)
    }
    return Request(op: op, args: .object(args))
  }

  /// The exact id of the session at site `key` that `ref` names: its id, a unique prefix of an id, or a unique
  /// name, among the site's sessions only. An exact id of a session elsewhere fails before any name is read.
  private static func resolve(_ ref: String, site key: SiteKey, sessions: [Session]) throws -> String {
    guard !ref.isEmpty else { throw APIError("name a session") }
    if let exact = sessions.first(where: { $0.id == ref }), exact.siteKey != key { throw notOnHost(key.host) }
    let atSite = sessions.filter { $0.siteKey == key }.map { (id: $0.id, name: $0.name) }
    guard atSite.contains(where: { $0.id.hasPrefix(ref) || $0.name == ref }) else { throw notOnHost(key.host) }
    return try resolveRef(ref, "session", atSite)
  }

  /// The ids of the sessions that a request which `authorize` returned names.
  static func sessionIds(of request: Request) -> [String] {
    guard let rule = rules[request.op], var args = request.args.object else { return [] }
    var ids: [String] = []
    try? mapRefs(&args, rule) { value, _ in
      if let id = value.string { ids.append(id) }
      return value
    }
    return ids
  }

  /// Replaces each value of `args` that names a session under `rule` with what `body` returns for it and its key.
  /// It throws when a key of `refLists` holds no list. `authorize` and `sessionIds` both walk through here, so the
  /// recheck in `Service.requireOnHost` reads the same references that `authorize` resolved.
  private static func mapRefs(
    _ args: inout [String: JSON], _ rule: Rule, _ body: (JSON, String) throws -> JSON
  ) throws {
    for key in rule.refs { if let value = args[key] { args[key] = try body(value, key) } }
    for key in rule.refLists {
      guard let value = args[key] else { continue }
      guard let items = value.array else { throw APIError("\(key) is a list of sessions") }
      args[key] = .array(try items.map { try body($0, key) })
    }
    if rule.waitTarget, namesSessionTarget(args), let target = args["target"] {
      args["target"] = try body(target, "target")
    }
  }

  /// Whether a wait's `target` names a session, which it does when `kind` is `session`.
  private static func namesSessionTarget(_ args: [String: JSON]) -> Bool {
    args["kind"] == .string(Wait.Kind.session.rawValue)
  }
}

extension RequestOrigin {
  /// Whether a request from this origin may read a session at `site`, nil for this Mac. A request from this Mac
  /// reads every session, and a request from a site reads only that site's sessions.
  func reaches(_ site: SiteKey?) -> Bool {
    guard case .remote(let origin) = self else { return true }
    return site == origin
  }
}

/// What a host may read of the data that this Mac's GitHub login read. A process on the box chooses its session's
/// repo through the git remote and the transcript that the poller reads. `GitHubPoller.mayRead` keeps the poller
/// from reading a repo that the host's `repos` don't list. The event log can still hold data that sbd read while the
/// host's `repos` listed the repo, or that an older sbd read. The copies that reach the box leave that data out.
extension Service {
  /// The event kinds whose data comes from this Mac's GitHub login, or from a model call whose input held it. The
  /// data of `decision_asked` holds a copy of the session's verdict and Inbox item, which can come from either.
  static let gitHubEventKinds: Set<String> = [
    "pr", "dependencies", "merge", "cleanup", "worktree", "triage", "digest", "decision_asked", PRBrief.event,
    ReviewRequestAttempt.event, AutoContinue.eventKind, DraftReplies.targetEvent, DraftReplies.postingEvent,
    DraftReplies.postedEvent, DraftReplies.failedEvent, DraftReplies.unknownEvent,
  ]

  /// Whether `host` may read this Mac's GitHub data about `repo`: `repo` is a key of the host's `repos`, compared
  /// without case as `spawn` compares it. A nil repo is refused.
  func hostMayRead(_ repo: String?, on host: String) -> Bool {
    guard let repo, let repos = config.hosts[host]?.repos else { return false }
    return Self.configuredCheckout(repo, in: repos) != nil
  }

  /// Whether a request from `origin` may read the GitHub data of session `id`. A request from this Mac reads all
  /// of it. A request from host h reads it only for a session on h whose repo h may read. The session's repo is
  /// its PR's, else the one that its origin remote names. It runs on the state queue.
  func showsGitHub(_ id: String, to origin: RequestOrigin) -> Bool {
    guard case .remote(let key) = origin else { return true }
    guard let e = entries[id], e.session.siteKey == key else { return false }
    return hostMayRead(e.facts.pr?.repo ?? repository(of: e.session), on: key.host)
  }

  /// The facts of session `id` as `origin` may read them: without the GitHub data when `showsGitHub` is false.
  /// What sbd derives from these facts, such as the state, the reason, the Inbox item, and the board column, then
  /// derives from no PR. No host reads what sbd resolved on this Mac for a `localStart` card. It runs on the state queue.
  func shownFacts(_ id: String, for origin: RequestOrigin) -> SessionFacts {
    var facts = entries[id]!.facts
    guard case .remote = origin else { return facts }
    facts.cards = facts.cards.map(\.withoutMacPlan)
    return showsGitHub(id, to: origin) ? facts : facts.withoutGitHub
  }

  /// The fields that a host may read of the events of a `localStart` card. The other fields hold this Mac's paths, its
  /// new session, and its errors.
  private static let localStartFields: [String: Set<String>] = [
    "local_start_proposed": ["expires"], "local_start_claimed": [], "local_start_decided": ["card", "decision"],
  ]

  /// The event as site `key` may read it. An event of `gitHubEventKinds`, or a `wait-resolved` of a wait that
  /// the GitHub poller resolves, loses its data unless `showsGitHub` holds and any PR that the event names is in a
  /// repo that the host may read. A `wait-resolved` keeps its wait. An event of a pause loses what the Slack judge
  /// or its failed call wrote. A `session-name` loses its goal unless `showsGitHub` holds, and
  /// its error, which can quote the model's answer. An event of a `localStart` card keeps only its `localStartFields`.
  /// It runs on the state queue.
  func event(_ event: Event, shownTo key: SiteKey) -> Event {
    if let fields = Self.localStartFields[event.kind] {
      var shown = event
      shown.data = .object((event.data.object ?? [:]).filter { fields.contains($0.key) })
      return shown
    }
    let event = event.withoutJudgeNote
    let fromGitHub =
      Self.gitHubEventKinds.contains(event.kind)
      || (event.kind == "wait-resolved"
        && event.data["wait"].flatMap { try? JSONCoding.convert($0, to: Wait.self) }
          .map { GitHubPoller.waitKinds.contains($0.kind) } == true)
    if event.kind == Triage.sessionEvent, !showsGitHub(event.session, to: .remote(key)) {
      var shown = event
      shown.data = .object((event.data.object ?? [:]).filter { $0.key != "seen" })
      return shown
    }
    if event.kind == SessionNamer.event, !showsGitHub(event.session, to: .remote(key)) {
      var shown = event
      shown.data = .object((event.data.object ?? [:]).filter { $0.key != "goal" && $0.key != "error" })
      return shown
    }
    guard fromGitHub else { return event }
    // The `pr` of a brief is a number, so the brief names its repo itself.
    let named = event.data["pr"]?["repo"] ?? (event.kind == PRBrief.event ? event.data["repo"] : nil)
    if showsGitHub(event.session, to: .remote(key)), named == nil || hostMayRead(named?.string, on: key.host) {
      return event
    }
    var shown = event
    shown.data = event.kind == "wait-resolved" ? ["wait": event.data["wait"] ?? .null] : [:]
    return shown
  }

  /// Throws when site `key` sets a wait that the GitHub poller resolves on session `id`, unless the session is at
  /// `key` and has a PR in a repo that the site's host may read. Before a PR exists, the poller takes the repo from the
  /// branch's tracking remote or the transcript, which the box chooses, so an origin remote alone doesn't count.
  /// A deploy wait that names a service also reads the charts repo, so `host` must list that repo too. It runs on
  /// the state queue.
  func requireGitHubWait(_ wait: Wait, on id: String, from key: SiteKey) throws {
    guard GitHubPoller.waitKinds.contains(wait.kind) else { return }
    let host = key.host
    guard let e = entries[id], e.session.siteKey == key, hostMayRead(e.facts.pr?.repo, on: host) else {
      throw APIError(
        "a \(wait.kind.rawValue) wait from \(host) reads GitHub with this Mac's login, so it needs the session's PR open in a repo that the repos of \(host) in \(home.config) name"
      )
    }
    if wait.service != nil, !hostMayRead(Wait.chartsRepository, on: host) {
      throw APIError(
        "a deploy wait with a service from \(host) reads \(Wait.chartsRepository) with this Mac's login, which the repos of \(host) in \(home.config) don't name"
      )
    }
  }
}

extension Event {
  /// The event without what the Slack judge or its failed call wrote. A `pause-judged` keeps only the reply's ts and
  /// the count of failed calls. A pause or an answer that doesn't decode is left out.
  fileprivate var withoutJudgeNote: Event {
    var event = self
    switch kind {
    case "pause-judged":
      event.data = .object((data.object ?? [:]).filter { ["ts", "failures"].contains($0.key) })
    case "pause-answer":
      let answer = try? JSONCoding.convert(data, to: Pause.Answer.self).withoutJudgeNote
      event.data = answer.flatMap { try? JSON(encoding: $0) } ?? [:]
    case "unpaused":
      guard var fields = data.object, let raw = fields["pause"] else { break }
      let pause = try? JSONCoding.convert(raw, to: Pause.self).withoutJudgeNote
      fields["pause"] = pause.flatMap { try? JSON(encoding: $0) }
      event.data = .object(fields)
    default: break
    }
    return event
  }
}

extension SessionFacts {
  /// The facts without what this Mac's GitHub login read, and without what sbd derived from it: the PR, its
  /// comments, dependencies, merge and review-request attempts, the model's briefs, the drafts' targets, the
  /// cleanup checks, the board moves, a pause's wake for the PR, and the outcome of a wait that the GitHub poller
  /// resolved. The turn summary
  /// and the last ask's summary go too, because their model calls read the session's summary with its PR. The
  /// last ask's reply stays, so the host's item of a kept ask falls back to that reply. The hold of a question about a
  /// decision goes too, because its saved verdict and item can come from the PR. The host then sees the verdict and
  /// the item of the clarifying turn. The session's goal goes too, because a host reads it only where it may read the
  /// PR's brief.
  var withoutGitHub: SessionFacts {
    var f = self
    f.pr = nil
    f.prNumbers = []
    f.prComments = []
    f.readySince = nil
    f.dependencies = []
    f.goal = nil
    f.mergeBrief = nil
    f.briefAttempts = nil
    f.merge = nil
    f.reviewRequest = nil
    f.draftReplies = DraftReplyFacts()
    f.cleanupChecked = nil
    f.cleanedUp = nil
    f.boardSince = nil
    f.boardBack = nil
    f.triage = nil
    f.heldAsk = nil
    f.pauseWatch = f.pauseWatch.map { Box($0.withoutGitHub) }
    if var ask = f.lastAsk?.value, ask.triage != nil {
      ask.triage = nil
      f.lastAsk = Box(ask)
    }
    if var card = f.sessionSummary?.value, card.seen != nil {
      card.seen = nil
      f.sessionSummary = Box(card)
    }
    if f.waitOutcomeKind.map(GitHubPoller.waitKinds.contains) == true {
      f.waitOutcome = nil
      f.waitOutcomeKind = nil
    }
    return f
  }
}
