import Foundation
import SwitchboardCore

/// The plan documents that groups and sessions have attached.
extension Service {
  /// The requests that don't read or write the document. They run on the state queue.
  func planRequest(_ op: String, _ args: JSON) throws -> JSON {
    switch op {
    case "plan-ls":
      var list = plans.values.sorted { $0.id < $1.id }
      if args["group"] != nil {
        let group = try lookupGroup(args)
        list = list.filter { $0.group == group }
      }
      if args["session"] != nil {
        let session = try lookup(args)
        list = list.filter { $0.session == session }
      }
      let rowFollowups = planRowFollowups()
      return try JSON(encoding: list.map { PlanSummary(reported($0, rowFollowups)) })
    case "plan-get":
      return try JSON(encoding: reportedPlan(try lookupPlan(args)))
    case "plan-detach":
      let id = try lookupPlan(args)
      try detachPlans { $0.id == id }
      return ["detached": .string(id)]
    case "plan-auto":
      let id = try lookupPlan(args)
      guard let on = args["on"]?.bool else { throw APIError("plan auto needs on or off") }
      if on, plans[id]?.source.kind == .artifact {
        throw APIError(
          "auto update is off for artifacts, because each table change would spend a chat turn. Run sb plan update to propose the table"
        )
      }
      updatePlan(id) { $0.autoUpdate = on }
      return try JSON(encoding: reportedPlan(id))
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// The requests that read or write a document. They run off the state
  /// queue, because they wait on GitHub or the disk.
  func planDocumentRequest(_ op: String, _ args: JSON) throws -> JSON {
    switch op {
    case "plan-attach":
      var plan = try queue.sync { try newPlan(args) }
      // sbd can't read an artifact. The group's chat reads it after the save.
      let artifact = plan.source.kind == .artifact
      if !artifact {
        guard let github else { throw APIError("sbd has no GitHub poller") }
        var stats = GitHubPoller.Stats()
        let now = nowMs()
        let text = try github.queue.sync { try github.fetchPlan(plan, all: true, now: now, stats: &stats) }
        plan.update(from: text ?? "", now: now)
      }
      try queue.sync {
        if let taken = plans.values.first(where: {
          $0.source == plan.source && $0.group == plan.group && $0.session == plan.session
        }) {
          throw APIError("\(plan.source.text) is attached as \(taken.id)")
        }
        try savePlan(plan)
        joinPlanGroups()
      }
      if artifact { askChatToRead(plan.id) }
      return try queue.sync { try JSON(encoding: reportedPlan(plan.id)) }
    case "plan-update":
      let id = try queue.sync { try lookupPlan(args) }
      let wrote: Bool
      if queue.sync(execute: { plans[id]?.source.kind == .artifact }) {
        wrote = try queue.sync { try proposeArtifactTable(id) }
      } else {
        guard let github else { throw APIError("sbd has no GitHub poller") }
        var stats = GitHubPoller.Stats()
        wrote = try github.queue.sync { try github.writePlan(id, now: nowMs(), stats: &stats) }
      }
      return try queue.sync {
        guard var out = try JSON(encoding: reportedPlan(id)).object else { throw APIError("no plan \(id)") }
        out["wrote"] = .bool(wrote)
        return .object(out)
      }
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// A plan for the document that `doc` names, attached to `group` or
  /// `session`, which sbd hasn't read or saved yet.
  private func newPlan(_ args: JSON) throws -> PlanDocument {
    guard let doc = args["doc"]?.string, !doc.isEmpty else { throw APIError("plan attach needs a document") }
    let source = try PlanSource(parsing: doc, path: args["path"]?.string, cwd: args["cwd"]?.string ?? home.path)
    let group = try args["group"].map { _ in try lookupGroup(args) }
    let session = try args["session"].map { _ in try lookup(args) }
    guard (group == nil) != (session == nil) else { throw APIError("attach the plan to a project or to a session") }
    if source.kind == .artifact, group == nil {
      throw APIError("an artifact plan needs a project, because the project's chat reads it. Attach it with --project")
    }
    return PlanDocument(
      id: shortId("p", taken: plans.keys), source: source, group: group, session: session, attached: nowMs())
  }

  /// Finds a plan by id or unique id prefix, or by its document's text.
  func lookupPlan(_ args: JSON) throws -> String {
    guard let key = args["plan"]?.string, !key.isEmpty else { throw APIError("name a plan") }
    return try resolveRef(key, "plan", plans.values.map { ($0.id, $0.source.text) })
  }

  func reportedPlan(_ id: String) throws -> PlanDocument {
    guard let plan = plans[id] else { throw APIError("no plan \(id)") }
    return reported(plan, planRowFollowups())
  }

  private func savePlan(_ plan: PlanDocument) throws {
    try store.save(plan: plan)
    plans[plan.id] = plan
  }

  /// Changes the plan and saves it when it changed. A plan that was detached
  /// meanwhile stays detached.
  func updatePlan(_ id: String, _ change: (inout PlanDocument) -> Void) {
    guard var plan = plans[id] else { return }
    change(&plan)
    guard plan != plans[id] else { return }
    logFailure("plans: can't save \(id)") { try savePlan(plan) }
  }

  func recordPlanError(_ id: String, _ error: Error) {
    updatePlan(id) { $0.error = "\(error)" }
  }

  /// Moves the plans of a group that another group absorbed into that group.
  /// A plan whose document the group already has is detached, so the group
  /// keeps one plan per document.
  func movePlans(from old: String, to new: String) throws {
    for plan in plans.values where plan.group == old {
      if plans.values.contains(where: { $0.group == new && $0.source == plan.source }) {
        try detachPlans { $0.id == plan.id }
      } else {
        var moved = plan
        moved.group = new
        try savePlan(moved)
      }
    }
  }

  /// Detaches the plans of a group or a session that is going away.
  func detachPlans(where owned: (PlanDocument) -> Bool) throws {
    for plan in plans.values where owned(plan) {
      try store.delete(plan: plan.id)
      plans[plan.id] = nil
    }
  }

  /// Moves each session whose PR a group's plan links into that group. A
  /// session that the user placed by hand stays, and so does one whose PR
  /// the plans of more than one group link, or one that can't run under the
  /// group's account.
  func joinPlanGroups() {
    var linkedBy: [PlanLink: Set<String>] = [:]
    for plan in plans.values {
      guard let group = plan.group, groups[group] != nil else { continue }
      for link in plan.links { linkedBy[link.key, default: []].insert(group) }
    }
    guard !linkedBy.isEmpty else { return }
    for (id, e) in entries where groupable(e.session) && e.session.placedByHand != true {
      guard let pr = e.facts.pr, let linking = linkedBy[PlanLink(repo: pr.repo, number: pr.number).key],
        linking.count == 1, let group = linking.first, e.session.group != group,
        joinRefusal(e.session, groups[group]!) == nil
      else { continue }
      logFailure("plans: can't move \(id) into \(group)") { try update(id) { $0.group = group } }
    }
  }

  /// The group's sessions, or the plan's session.
  func planSessions(_ plan: PlanDocument) -> [Session] {
    plan.group.map(members) ?? plan.session.flatMap { entries[$0]?.session }.map { [$0] } ?? []
  }

  /// The generated table for the plan.
  func planTable(_ plan: PlanDocument) -> String {
    let rowFollowups = planRowFollowups()
    let watched = watchedSlackKeys(now: nowMs())
    return Plans.table(planSessions(plan).map { summary($0.id, rowFollowups: rowFollowups, watchedSlack: watched) })
  }

  /// The plans of a group, or nil when it has none. `rowFollowups` defaults to
  /// `planRowFollowups()`, which a caller that summarizes many groups or
  /// sessions computes once and passes.
  func planSummaries(group: String, rowFollowups: PlanRowFollowups? = nil) -> [PlanSummary]? {
    nonEmpty(plans.values.filter { $0.group == group }, rowFollowups: rowFollowups)
  }

  /// The plans attached to the session and to its group, or nil when there are none.
  func planSummaries(session s: Session, rowFollowups: PlanRowFollowups? = nil) -> [PlanSummary]? {
    nonEmpty(
      plans.values.filter { $0.session == s.id || ($0.group != nil && $0.group == s.group) }, rowFollowups: rowFollowups
    )
  }

  private func nonEmpty(_ list: [PlanDocument], rowFollowups: PlanRowFollowups?) -> [PlanSummary]? {
    guard !list.isEmpty else { return nil }
    let rowFollowups = rowFollowups ?? planRowFollowups()
    return list.sorted { $0.id < $1.id }.map { PlanSummary(reported($0, rowFollowups)) }
  }
}
