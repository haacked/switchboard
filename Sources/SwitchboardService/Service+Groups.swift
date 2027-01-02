import Foundation
import SwitchboardCore

extension Service {
  /// Runs a group request. `fromApp` is true when `sender` found the app. A description or link that a
  /// client other than the app writes waits for the user's approval in the app.
  func groupRequest(_ op: String, _ args: JSON, fromApp: Bool) throws -> JSON {
    switch op {
    case "group-ls":
      return try JSON(encoding: groupList())
    case "group-add":
      guard let name = args["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
        throw APIError("project add needs a name")
      }
      let ids = try sessionRefs(args)
      let notes = try args["note"].map { try [groupNote($0.string, args, after: [])] } ?? []
      let description = try SessionGroup.cleanDescription(args["description"]?.string)
      let by = try Author(parsing: args["by"]?.string)
      try refuseUngroupable(ids)
      let id = try createGroup(name, description: description, by: by, approved: fromApp, notes: notes).id
      try place(ids, in: id)
      return try JSON(encoding: groupSummary(id))
    case "group-rm":
      let id = try lookupGroup(args)
      let members = members(id).map(\.id)
      // This skips `place`, so a session that took its parent's group stays open to suggestions.
      for member in members { try update(member) { $0.group = nil } }
      try deleteGroup(id)
      return ["removed": .string(id), "ungrouped": .array(members.map(JSON.string))]
    case "group-move":
      let ids = try sessionRefs(args)
      guard !ids.isEmpty else { throw APIError("project move needs a session") }
      let group = args["ungrouped"]?.bool == true ? nil : try lookupGroup(args)
      try place(ids, in: group)
      let watched = watchedSlackKeys(now: nowMs())
      return try JSON(encoding: ids.map { summary($0, watchedSlack: watched) })
    case "group-note":
      return try updateGroup(args) { group in
        group.notes.append(try groupNote(args["text"]?.string, args, after: group.notes))
      }
    case "group-describe":
      let by = try Author(parsing: args["by"]?.string)
      return try updateGroup(args) { group in
        // A clear is allowed from anywhere, because it removes text.
        let clear = args["clear"]?.bool == true
        guard clear || args["text"]?.string != nil else { throw APIError("project describe needs text, or clear") }
        group.describe(
          clear ? nil : try SessionGroup.cleanDescription(args["text"]?.string), by: by, approved: fromApp)
      }
    case "group-describe-approve":
      guard fromApp else {
        throw APIError("a project description can be approved only from the Switchboard app, where the user sees it")
      }
      return try updateGroup(args, exactId: true) { group in
        // The approval binds to the text that the app showed.
        guard let text = group.description, args["text"]?.string?.hasSameBytes(as: text) == true else {
          throw APIError(
            "the description of \(group.name) changed since the app showed it. Look at it again, then approve it")
        }
        group.describe(text, by: .you, approved: true)
      }
    case "group-link-add":
      let by = try Author(parsing: args["by"]?.string)
      return try updateGroup(args) { group in
        let url = try ExternalLink.cleanURL(args["url"]?.string)
        if by == .claude {
          guard ArtifactLink.normalized(url) != nil else {
            throw APIError(
              "Claude can add only a claude.ai artifact link to a project, and a command that runs inside a session "
                + "counts as Claude's. Ask the user to add the link in the Switchboard app")
          }
          // A link's title reaches other sessions as text. Claude's link therefore has its URL as its title.
          guard args["title"]?.string == nil else {
            throw APIError("Claude can't title a link: its title is its URL. Add it without a title")
          }
        }
        let title = try ExternalLink.cleanTitle(args["title"]?.string, url: url)
        let link = ExternalLink(
          id: shortId("l"), title: title, url: url, by: LinkAuthor(by), t: nowMs(), approved: fromApp)
        guard group.addLink(link) else { throw APIError("\(group.name) already has a link to \(url)") }
      }
    case "group-link-approve":
      guard fromApp else {
        throw APIError("a project link can be approved only from the Switchboard app, where the user sees it")
      }
      return try updateGroup(args, exactId: true) { group in
        let id = args["link"]?.string ?? ""
        let (index, link) = try group.link(id: id)
        guard link.by == .you else {
          throw APIError("\(id) is Claude's link to an artifact. Only a link that the user added can be approved")
        }
        // The approval binds to the URL and title that the app showed.
        guard args["url"]?.string?.hasSameBytes(as: link.url) == true,
          args["title"]?.string?.hasSameBytes(as: link.title) == true
        else {
          throw APIError("the link \(id) changed since the app showed it. Look at it again, then approve it")
        }
        group.links?[index].approved = true
      }
    case "group-link-rm":
      let by = try Author(parsing: args["by"]?.string)
      return try updateGroup(args) { group in
        let linkId = args["link"]?.string ?? ""
        let link = try group.link(id: linkId).link
        guard by == .you || link.by == .claude else {
          throw APIError(
            "Only you can remove a link you added, and a command that runs inside a session counts as Claude's. "
              + "Ask the user to remove it from the project's Links in the Switchboard app")
        }
        _ = group.removeLink(id: linkId)
      }
    case "group-account":
      // Without an account or clear, it answers with the group unchanged.
      let id = try lookupGroup(args)
      var group = groups[id]!
      let onHosts = hostMembers(id)
      if args["clear"]?.bool == true {
        group.account = nil
        try saveGroup(group)
      } else if let ref = args["account"]?.string {
        guard !ref.isEmpty else { throw APIError("name an account") }
        let account = try resolveAccount(ref)
        let target = self.account(folder: account.folder)
        let blocked = members(id).compactMap { groupAccountMismatch($0, target) }
        if !blocked.isEmpty {
          throw APIError(
            "the project \(group.name) can't run its sessions under \(account.name): \(blocked.joined(separator: "; ")). Move those sessions out of the project first"
          )
        }
        group.account = account.folder
        try saveGroup(group)
        let kept = onHosts.map { "; \($0.session) stays: \($0.reason)" }.joined()
        logLine("the group \(id) runs its sessions under \(group.account!)\(kept)")
      }
      var summary = groupSummary(id)
      if group.account != nil, !onHosts.isEmpty { summary.unaffected = onHosts }
      return try JSON(encoding: summary)
    case "group-suggest":
      let declinedGroupSuggestions = { DeclinedSuggestions.groupSuggestionIDs(try self.store.declinedSuggestions()) }
      if args["declined"]?.bool == true { return try JSON(encoding: declinedGroupSuggestions()) }
      if let id = args["undecline"]?.string {
        guard try declinedGroupSuggestions().contains(id) else {
          throw APIError("no declined suggestion \(id). List them with: sb project suggest --declined")
        }
        try store.removeDeclined([id])
        return ["undeclined": .string(id)]
      }
      let suggestions = try groupSuggestions()
      let accept = args["accept"]?.string
      guard let id = accept ?? args["decline"]?.string else { return try JSON(encoding: suggestions) }
      guard let suggestion = suggestions.first(where: { $0.id == id }) else {
        throw APIError("no suggestion \(id). List them with: sb project suggest")
      }
      if accept != nil { return try JSON(encoding: groupSummary(try acceptSuggestion(suggestion))) }
      try store.decline(suggestion: id)
      return ["declined": .string(id)]
    case "send-group":
      return try JSON(encoding: sendGroup(args))
    case "send-pending":
      return try JSON(encoding: groupMessageStatus(args))
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// The group of the session that `id` names, or nil without one.
  /// A chat's group is the one it manages, while that group exists.
  func groupOf(_ id: String?) -> String? {
    guard let session = id.flatMap({ entries[$0]?.session }) else { return nil }
    if let chat = session.chat { return groups[chat] == nil ? nil : chat }
    return session.group
  }

  /// The group that a new session joins: the one that `ref` names, else its parent's.
  func groupOfNew(_ ref: String?, parent: String?) throws -> String? {
    guard let ref else { return groupOf(parent) }
    return try lookupGroup(["group": .string(ref)])
  }

  /// Finds a group by id, by unique id prefix, or by unique name.
  func lookupGroup(_ args: JSON) throws -> String {
    guard let key = args["group"]?.string, !key.isEmpty else { throw APIError("name a project") }
    return try resolveRef(key, "project", groups.values.map { ($0.id, $0.name) })
  }

  private func sessionRefs(_ args: JSON) throws -> [String] {
    try (args["sessions"]?.array ?? []).compactMap(\.string).map { try lookup(["session": .string($0)]) }
  }

  /// A note with the request's `by` and `kind`. It throws for a to-do, which a group can't have.
  private func groupNote(_ text: String?, _ args: JSON, after notes: [Note]) throws -> Note {
    let note = try makeNote(text, by: args["by"]?.string, kind: args["kind"]?.string, after: notes)
    guard note.kind != .todo else { throw APIError("To-dos belong on sessions, not projects.") }
    return note
  }

  /// Refuses a name that another group has. A name then finds one group.
  private func createGroup(
    _ name: String, description: String? = nil, by: Author? = nil, approved: Bool? = nil, notes: [Note] = []
  ) throws -> SessionGroup {
    if groups.values.contains(where: { $0.name == name }) { throw APIError("a project named \(name) exists") }
    var generator = SystemRandomNumberGenerator()
    let group = SessionGroup(
      id: try newGroupID(using: &generator), name: name, description: description, descriptionBy: by,
      descriptionApproved: approved, notes: notes, created: nowMs())
    try saveGroup(group)
    return group
  }

  /// A group id that no live group has. A removed group's chat and closing records keep the group's id, so a new
  /// group never takes that id. It throws when the store can't read the records.
  func newGroupID(using generator: inout some RandomNumberGenerator) throws -> String {
    let taken = Set(groups.keys).union(entries.values.compactMap(\.session.chat)).union(try store.recordedProjects())
    return shortId("g", taken: taken, using: &generator)
  }

  /// A change to the description that `GroupContext.userDescription` returns also rewrites the group chat's guide
  /// and tells the chat. A change to a description that it doesn't trust tells the chat nothing. A change of author
  /// alone can change what it returns. A failure there is logged, because the group is already saved and a merge
  /// still has to move its plans and closing records and delete the absorbed group.
  private func saveGroup(_ group: SessionGroup) throws {
    let described =
      groups[group.id].map { GroupContext.userDescription($0) != GroupContext.userDescription(group) } ?? false
    try store.save(group: group)
    groups[group.id] = group
    guard described else { return }
    logFailure("groups: can't update the chat of \(group.id) with its description") {
      try groupDescribed(group)
    }
  }

  /// Applies `change` to the request's group, saves the group as `saveGroup` does, and answers with its summary. A
  /// throw from `change` saves nothing. With `exactId`, the request must name the group by its id. An approval
  /// names the group that the app showed, and a name or a prefix could find another group once that one is gone.
  private func updateGroup(_ args: JSON, exactId: Bool = false, _ change: (inout SessionGroup) throws -> Void)
    throws -> JSON
  {
    let id = exactId ? args["group"]?.string ?? "" : try lookupGroup(args)
    guard var group = groups[id] else { throw APIError("no project \(id)") }
    try change(&group)
    try saveGroup(group)
    return try JSON(encoding: groupSummary(id))
  }

  /// Deletes the group, detaches its plans, and marks its chats done.
  private func deleteGroup(_ id: String) throws {
    try retireChats(of: id)
    try store.delete(group: id)
    try detachPlans { $0.group == id }
    groups[id] = nil
    pruneDeclinedSuggestions()
  }

  /// Deletes the declined ids that name a group or a session that sbd no
  /// longer has. It logs a failure instead of throwing, because the caller's
  /// own change is already done.
  func pruneDeclinedSuggestions() {
    logFailure("groups: can't prune the declined suggestions") {
      let gone = DeclinedSuggestions.prunable(
        declined: try store.declinedSuggestions(), groups: Set(groups.keys), sessions: Set(entries.keys))
      if !gone.isEmpty { try store.removeDeclined(gone) }
    }
  }

  /// Moves the sessions into the group, or into no group, and marks them
  /// placed by hand, so suggestions leave them out. A group with an account takes only sessions that can run under it,
  /// and one session that can't refuses the whole move.
  private func place(_ ids: [String], in group: String?) throws {
    try refuseUngroupable(ids)
    if let group = group.flatMap({ groups[$0] }), let bound = group.account.map(account(folder:)) {
      let blocked = ids.compactMap { entries[$0].flatMap { groupAccountMismatch($0.session, bound) } }
      if !blocked.isEmpty {
        throw APIError(
          "the project \(group.name) runs its sessions under \(Account.name(ofFolder: group.account!)), so it can't take \(blocked.joined(separator: "; "))"
        )
      }
    }
    for id in ids {
      try update(id) {
        $0.group = group
        $0.placedByHand = true
      }
    }
  }

  /// The Manager and the group chats belong to no group.
  func groupable(_ session: Session) -> Bool { session.kind == .work }

  /// Why the session can't join the group: the group names an account that the session can't run under.
  func joinRefusal(_ session: Session, _ group: SessionGroup) -> String? {
    group.account.flatMap { groupAccountMismatch(session, account(folder: $0)) }
  }

  private func refuseUngroupable(_ ids: [String]) throws {
    if let session = ids.compactMap({ entries[$0]?.session }).first(where: { !groupable($0) }) {
      throw APIError("\(session.id) is \(session.kind.label ?? "a work session"), which belongs to no project")
    }
  }

  /// The group's members on a host, which run under the host's Claude login whatever account the group names.
  private func hostMembers(_ group: String) -> [AccountMove.Blocked] {
    members(group).compactMap { s in
      s.host.map { AccountMove.Blocked(session: s.id, name: s.name, reason: Self.hostLogin($0)) }
    }
  }

  func members(_ group: String) -> [Session] {
    entries.values.map(\.session).filter { $0.group == group }.sorted { $0.id < $1.id }
  }

  /// The group whose artifact list shows the session's artifacts: a work session's group, or the group whose
  /// chat it is. The Manager and the operator have none.
  func artifactGroup(of session: Session) -> String? {
    switch session.kind {
    case .work: session.group
    case .chat: session.chat
    case .manager, .operator, .operatorChat: nil
    }
  }

  /// The sessions' artifacts as group rows, each row with its session's id and name.
  func artifactRows(of sessions: some Sequence<Entry>) -> [GroupArtifact] {
    sessions.flatMap { e in
      e.facts.artifacts.map { GroupArtifact($0, session: e.session.id, sessionName: e.session.name) }
    }
  }

  /// The group with the sessions' artifacts added to its kept rows.
  func keepingArtifacts(of sessions: [Entry], in group: SessionGroup) -> SessionGroup {
    group.keeping(artifactRows(of: sessions))
  }

  private func groupSummary(_ id: String, rowFollowups: PlanRowFollowups? = nil) -> GroupSummary {
    var summary = GroupSummary(groups[id]!, sessions: members(id).map(\.id))
    summary.plans = planSummaries(group: id, rowFollowups: rowFollowups)
    let artifacts = groupArtifacts(id)
    if !artifacts.isEmpty { summary.artifacts = artifacts }
    return summary
  }

  /// The artifacts of the group's sessions, its chat, its removed sessions, and its artifact links, newest first.
  private func groupArtifacts(_ id: String) -> [GroupArtifact] {
    let live = artifactRows(of: entries.values.filter { artifactGroup(of: $0.session) == id })
    let linked = (groups[id]?.links ?? []).compactMap(GroupArtifact.init(link:))
    return GroupArtifacts.list(live + (groups[id]?.keptArtifacts ?? []) + linked)
  }

  /// The group that `group-show` reads: the one that `group` names, else the group of the session that `session`
  /// names. A request from a host reads only the group of the host's session that it names, so it never learns
  /// the name or text of a group that holds none of the host's sessions. Any process on the host can name any of
  /// the host's sessions.
  func groupShow(_ args: JSON, origin: RequestOrigin) throws -> GroupSummary {
    if origin == .mac, args["group"] != nil { return groupSummary(try lookupGroup(args)) }
    guard args["session"] != nil else {
      throw APIError(
        origin == .mac
          ? "name a project. In a Switchboard session, the project defaults to the session's project"
          : "a request from a host reads the project of the session that SB_SESSION_ID names")
    }
    let session = try lookup(args)
    guard let own = groupOf(session).flatMap({ groups[$0] }) else {
      throw APIError(
        origin == .mac
          ? "\(session) is in no project. Name a project: sb project show <project>"
          : "\(session) is in no project")
    }
    if case .remote(let site) = origin, let key = args["group"]?.string,
      (try? resolveRef(key, "project", [(own.id, own.name)])) == nil
    {
      throw APIError("a request from \(site.host) reads only the project of the session that it names")
    }
    return groupSummary(own.id)
  }

  /// The group whose context a work session hears in its system prompt and its change notices, or nil for a
  /// session of another kind or in no group.
  private func contextGroup(of session: Session) -> SessionGroup? {
    guard session.kind == .work else { return nil }
    return session.group.flatMap { groups[$0] }
  }

  /// The group block of a work session's appended system prompt, or nil when the session has no context group.
  func groupPromptBlock(for session: Session) -> String? {
    contextGroup(of: session).map { GroupContext.systemPromptBlock($0, artifacts: groupArtifacts($0.id).count) }
  }

  /// Records that a work session heard its group's current context, because a launch passes the context in the
  /// system prompt. A session in no group hears an empty context, so joining a group later counts as a change. It
  /// records nothing, and returns false, when the session already heard the same context.
  @discardableResult func hearGroupContext(_ id: String) -> Bool {
    guard let e = entries[id], e.session.kind == .work else { return false }
    let context = contextGroup(of: e.session).map(GroupContext.fingerprint) ?? ""
    guard e.facts.groupContextHeard != context else { return false }
    record(id, GroupContext.heardEvent, ["context": .string(context)])
    return true
  }

  /// The line that tells a work session its group's context changed since the session last heard it, or nil. It
  /// records the current context as heard, so each change reaches the session once. A session that never heard a
  /// context, such as one that an older sbd launched, hears the current one without a notice. A session in no group
  /// hears an empty context, so it gets a notice once it joins a group.
  func groupContextNotice(_ id: String) -> String? {
    guard let e = entries[id] else { return nil }
    let heardBefore = e.facts.groupContextHeard != nil
    guard hearGroupContext(id), heardBefore, let group = contextGroup(of: e.session) else { return nil }
    return GroupContext.changedNotice(name: group.name, id: group.id)
  }

  func groupList() -> GroupList {
    let sorted = groups.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    let ungrouped = entries.values.map(\.session).filter { groupable($0) && $0.group.map { groups[$0] == nil } ?? true }
      .map(\.id).sorted()
    let rowFollowups = planRowFollowups()
    return GroupList(groups: sorted.map { groupSummary($0.id, rowFollowups: rowFollowups) }, ungrouped: ungrouped)
  }

  func groupSuggestions() throws -> [GroupSuggestion] {
    let now = nowMs()
    let candidates = entries.values.filter { groupable($0.session) }.map { e in
      let state = evaluate(e.session, e.facts, now: now).state
      return GroupSuggestions.Candidate(
        id: e.session.id, branch: e.branch, prTitle: e.facts.pr?.title, group: e.session.group,
        placedByHand: e.session.placedByHand ?? false, repo: e.facts.pr?.repo, pr: e.facts.pr?.number,
        dependencies: e.facts.dependencies, finished: MergeBoard.isDone(state: state, pr: e.facts.pr))
    }
    return GroupSuggestions.make(
      candidates: candidates, groups: Array(groups.values), declined: try store.declinedSuggestions())
  }

  /// Returns the id of the group that the suggestion filled.
  private func acceptSuggestion(_ suggestion: GroupSuggestion) throws -> String {
    let id: String
    if let group = suggestion.group {
      id = group
    } else {
      // Sessions choose the branch names and PR titles that the description comes from.
      id = try createGroup(suggestion.name, description: suggestion.description, by: .claude).id
    }
    try place(suggestion.sessions, in: id)
    if let merged = suggestion.merge?.group, members(merged).isEmpty {
      // The merged group's chat keeps its group id after `deleteGroup`, so its artifacts would show on no group.
      let chats = entries.values.filter { $0.session.chat == merged }.sorted { $0.session.id < $1.session.id }
      try saveGroup(keepingArtifacts(of: chats, in: groups[id]!.absorbing(groups[merged]!, now: nowMs())))
      try movePlans(from: merged, to: id)
      try store.moveRecords(from: merged, to: groups[id]!)
      try deleteGroup(merged)
    }
    return id
  }

  /// Sends the text to every member of the group that can take a message,
  /// only when `confirmed` is true. Without it, it returns the targets. A
  /// confirmed send names the targets that the user confirmed. It refuses
  /// when the group's targets changed since then. A confirmed request with
  /// `from` comes from inside Claude, so it opens a card that lists the
  /// current targets for the user's decision, and sends nothing. A confirmed
  /// request that the user didn't send and that names no `from` is refused,
  /// because the card needs the session that asks.
  private func sendGroup(_ args: JSON) throws -> GroupSend {
    let id = try lookupGroup(args)
    guard let text = args["text"]?.string, !text.isEmpty else { throw APIError("send needs text") }
    let from = args["from"]?.string
    if args["confirmed"]?.bool == true, from == nil, !Self.isUser(args) {
      throw APIError(
        "sbd can't tell which session sent the project message, so only you can send it, from the Switchboard app")
    }
    let targets = members(id).filter { $0.runsClaude && $0.id != from }
    let list = targets.map { GroupSend.Target(id: $0.id, name: $0.name) }
    guard args["confirmed"]?.bool == true else { return GroupSend(group: id, targets: list, sent: false) }
    if let from { return try openGroupMessage(from: from, group: id, text: text, targets: list) }
    let confirmed = args["targets"]?.array?.compactMap(\.string) ?? []
    guard confirmed.sorted() == targets.map(\.id).sorted() else {
      throw APIError("the sessions to send to changed since they were confirmed. List them again, and confirm again")
    }
    recordSendActivity(nil, text, via: "group", nil, targets: targets.count)
    return GroupSend(
      group: id, targets: list, sent: true, deliveries: deliver(text, to: targets.map(\.id), userWrote: true))
  }

  /// Sends the text to each session. A session's failure doesn't stop the
  /// others. The message can't answer a session's deferred question, because
  /// the user confirmed the group and not each session's question. `userWrote` says that the text is the user's own.
  /// All the sessions share one host limit, as `withSharedHostLimit` says.
  func deliver(_ text: String, to ids: [String], userWrote: Bool = false) -> [GroupSend.Result] {
    let extra: [String: JSON] = userWrote ? [MessageAuthor.userWroteKey: true] : [:]
    return withSharedHostLimit {
      ids.map { id in
        do {
          return GroupSend.Result(
            session: id, delivery: try deliver(id, text, by: .sbd, trigger: .group, extra: extra).delivery)
        } catch {
          return GroupSend.Result(session: id, error: "\(error)")
        }
      }
    }
  }

  /// Runs `body`, which acts on several sessions, with one `HostReadLimit.request` for all of them, because each start
  /// on a host can hold the state queue until its command's deadline. A request that already has a limit keeps it.
  func withSharedHostLimit<T>(_ body: () throws -> T) rethrows -> T {
    let limit = HostReadLimit.request ?? HostReadLimit(seconds: config.hostReadSeconds, work: work)
    return try HostReadLimit.$request.withValue(limit, operation: body)
  }
}
