import Foundation
import SwitchboardCore

/// The work items that every `WorkItemSource` lists, behind one set of requests.
extension Service {
  static let itemsAppOnly = "sbd starts, changes, and releases work items only from the Switchboard app"

  /// The sources that config.json sets up, by id.
  static func workItemSources(_ settings: ExtensionSettings) -> [String: any WorkItemSource] {
    var sources: [any WorkItemSource] = []
    if let path = settings.fixture { sources.append(FixtureSource(path: path)) }
    return Dictionary(uniqueKeysWithValues: sources.map { ($0.descriptor.id, $0) })
  }

  /// Runs off the state queue, because a source can wait on its tracker. A request that starts, changes, or releases
  /// something checks its caller before it reads anything.
  func itemsRequest(_ op: String, _ args: JSON, origin: RequestOrigin, caller: Caller) throws -> JSON {
    switch op {
    case "items-sources":
      return try JSON(encoding: itemSources.values.map(\.descriptor).sorted { $0.id < $1.id })
    case "items":
      let (source, view) = try itemView(args)
      return try JSON(encoding: shown(source.list(view: view), to: origin))
    case "items-refresh":
      let (source, view) = try itemView(args)
      return try JSON(encoding: shown(source.refresh(view: view, olderThan: Self.maxAgeMs(args)), to: origin))
    case "item":
      let (source, id) = try itemNamed(args)
      var detail = try itemDetail(id, of: source)
      detail.item.session = itemSessions(detail.item.source, for: origin)[id]
      return try JSON(encoding: detail)
    case "items-start":
      try requireApp(args, caller: caller, Self.itemsAppOnly)
      return try JSON(encoding: startItem(args))
    case "items-do":
      try requireApp(args, caller: caller, Self.itemsAppOnly)
      let (source, id) = try itemNamed(args)
      let action = args["action"]?.string ?? ""
      let descriptor = source.descriptor
      guard descriptor.actions.contains(where: { $0.id == action }) else {
        throw APIError("\(descriptor.id) has no action \(action)")
      }
      return try source.perform(action: action, id: id)
    case "items-release":
      try requireApp(args, caller: caller, Self.itemsAppOnly)
      // sbd claims no item in its tracker yet, so there is never a claim to release. The session's `item` stays,
      // because clearing it would let a second session start on the item.
      let session = try queue.sync { mention(try lookup(args)) }
      throw APIError("\(session) holds no claim on an item, so sbd released nothing")
    default:
      throw APIError("unknown request \(op)")
    }
  }

  // MARK: Reads

  private func itemSource(_ args: JSON) throws -> any WorkItemSource {
    let id = args["source"]?.string ?? ""
    guard let source = itemSources[id] else { throw APIError("no source \(id). sb items lists the sources") }
    return source
  }

  /// The source and the view that the request names, or the source's first view when it names none.
  private func itemView(_ args: JSON) throws -> (any WorkItemSource, String) {
    let source = try itemSource(args)
    let descriptor = source.descriptor
    let views = descriptor.views.map(\.id)
    guard let view = args["view"]?.string ?? views.first, views.contains(view) else {
      throw APIError(
        "\(descriptor.id) has no view \(args["view"]?.string ?? ""). Its views: \(views.joined(separator: ", "))")
    }
    return (source, view)
  }

  private func itemNamed(_ args: JSON) throws -> (any WorkItemSource, String) {
    let source = try itemSource(args)
    guard let id = args["id"]?.string, !id.isEmpty else { throw APIError("name an item by its id") }
    return (source, id)
  }

  /// The session that works on each of the source's items, by the item's id, among the sessions that `origin` may
  /// read. A host would otherwise learn the ids of sessions on this Mac.
  private func itemSessions(_ source: String, for origin: RequestOrigin) -> [String: String] {
    queue.sync {
      entries.values.reduce(into: [:]) { found, e in
        guard let item = e.session.item, item.source == source, origin.reaches(e.session.siteKey) else { return }
        found[item.id] = e.session.id
      }
    }
  }

  /// The source's list with cleaned items, at most `WorkItems.maxItems` of them, and the sessions that `origin` may
  /// read.
  private func shown(_ list: WorkItemList, to origin: RequestOrigin) -> WorkItemList {
    let sessions = itemSessions(list.source, for: origin)
    var list = list
    list.total = list.total ?? list.items.count
    list.truncated = list.truncated || list.items.count > WorkItems.maxItems
    list.items = list.items.prefix(WorkItems.maxItems).compactMap(WorkItems.cleaned)
    for i in list.items.indices { list.items[i].session = sessions[list.items[i].id] }
    return list
  }

  /// The source's answer for the item, cleaned. It throws when the answer is another item, because the item's id
  /// decides which session works on it.
  private func itemDetail(_ id: String, of source: any WorkItemSource) throws -> WorkItemDetail {
    let sourceId = source.descriptor.id
    let answer = try source.detail(id: id)
    guard let detail = WorkItems.cleaned(answer), detail.item.ref.names(sourceId, id) else {
      throw APIError("\(sourceId) answered another item for \(id)")
    }
    return detail
  }

  // MARK: Start

  /// The session that works on the item. Any session that sbd still holds counts, also a paused, stopped, or done
  /// one, because its branch still exists. It runs on the state queue.
  func sessionWorking(onItem id: String, of source: String) -> String? {
    entries.first { $0.value.session.item?.value.names(source, id) == true }?.key
  }

  /// `items-start`: makes a worktree and a session on the item in manual mode, because an item's text can come from
  /// anyone. It answers `heldBy` when someone holds the item in its tracker.
  private func startItem(_ args: JSON) throws -> ItemStart {
    if args["host"] != nil { throw APIError("sbd can't start an item's session on a host yet") }
    if args["takeover"] != nil { throw APIError("sbd can't take an item over from its holder yet") }
    let (source, id) = try itemNamed(args)
    // One start of an item runs at a time, so the check for a session on it holds until the new session is saved.
    return try itemSlots.hold("\(source.descriptor.id)\n\(id)", busy: "a start of this item is already in flight") {
      try startItem(id, of: source, args)
    }
  }

  private func startItem(_ id: String, of source: any WorkItemSource, _ args: JSON) throws -> ItemStart {
    let descriptor = source.descriptor
    let sourceId = descriptor.id
    let (group, preset) = try queue.sync {
      if let session = sessionWorking(onItem: id, of: sourceId) {
        throw APIError(
          "\(mention(session)) already works on this item. Remove the session and its branch to start the item again")
      }
      let group = try args["group"]?.string.map { try lookupGroup(["group": .string($0)]) }
      let preset = try args["preset"]?.string.map { try IssuePreset.named($0, in: issueSettings.allPresets) }
      return (group, preset ?? issueSettings.startPreset)
    }
    if config.claudeArgs.contains(where: Self.skipsPermissions) {
      throw APIError(
        "claudeArgs in \(home.config) holds --dangerously-skip-permissions, and an item's session runs in manual mode, so sbd started nothing"
      )
    }
    let detail = try itemDetail(id, of: source)
    if let holder = detail.holder { return ItemStart(heldBy: holder) }
    let plan = source.startPlan(detail.item, branchPrefix: config.branchPrefix)
    let repo = try worktreeCheckout(of: plan.repo, path: args["path"]?.string, branch: plan.branch)
    waitAtGate("hold-items-session")
    do {
      let session = try newSession(
        NewSession(
          path: repo, branch: plan.branch, name: plan.name, worktree: true,
          prompt: WorkItems.prompt(detail, preset: preset),
          group: group, manualMode: true, item: detail.item.ref)
      ) {
        guard let url = detail.item.url else { return }
        _ = try? $0.addLink(url: url, title: descriptor.title, by: .you, found: [], now: nowMs())
      }
      return ItemStart(started: session)
    } catch {
      // A failure after sbd saved the session's record, such as a pane that tmux didn't make, leaves the session.
      if let left = queue.sync(execute: { sessionWorking(onItem: id, of: sourceId).map(mention) }) {
        throw APIError(
          "sbd made \(left) for the item, but couldn't start it: \(error). Remove the session and its branch to start the item again"
        )
      }
      throw error
    }
  }

  /// The claudeArgs of a launch of the session with `settings`. It throws when they turn off the permission checks of
  /// an item's session, because config.json can gain the flag after `items-start` checked it.
  func launchClaudeArgs(_ session: Session, _ settings: LaunchSettings?) throws -> [String] {
    let args = settings.args(current: config.claudeArgs)
    if session.item != nil, args.contains(where: Self.skipsPermissions) {
      throw APIError(
        "claudeArgs holds --dangerously-skip-permissions, and an item's session runs in manual mode, so sbd didn't start claude"
      )
    }
    return args
  }

  /// Whether the claude argument turns every permission check off, whatever the permission mode says.
  static func skipsPermissions(_ arg: String) -> Bool {
    arg == "--dangerously-skip-permissions" || arg.hasPrefix("--dangerously-skip-permissions=")
  }
}
