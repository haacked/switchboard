import Foundation
import SwitchboardCore

/// The work items that every `WorkItemSource` lists, behind one set of requests.
extension Service {
  static let itemsAppOnly = "sbd starts, changes, and releases work items only from the Switchboard app"

  /// Issues and the sources that config.json sets up, by id.
  func workItemSources(_ settings: ExtensionSettings) -> [String: any WorkItemSource] {
    var sources: [any WorkItemSource] = [IssuesSource(service: self)]
    if let path = settings.fixture { sources.append(FixtureSource(path: path)) }
    return Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
  }

  /// Runs off the state queue, because a source can wait on its tracker. A request that starts, changes, or releases
  /// something checks its caller before it reads anything.
  func itemsRequest(_ op: String, _ args: JSON, origin: RequestOrigin, caller: Caller) throws -> JSON {
    switch op {
    case "items-sources":
      let sources = allItemSources.values.filter { mayRead($0, from: origin) }
      return try JSON(encoding: extensions.inOrder(sources.map { describe($0, for: origin) }, id: \.id))
    case "items-refresh":
      // The read can change the source's views, so it comes before the request's view is looked up.
      try itemSource(args, for: origin).refresh(olderThan: Self.maxAgeMs(args))
      fallthrough
    case "items":
      let (source, view) = try itemView(args, for: origin)
      return try JSON(encoding: shown(source.list(view: view), of: source, to: origin))
    case "item":
      let (source, id) = try itemNamed(args, for: origin)
      if case .remote = origin { try requireListed(id, by: source, for: origin) }
      var detail = try itemDetail(id, of: source)
      detail.item.session = queue.sync { itemSessions(source.id, for: origin)[id] }
      return try JSON(encoding: detail)
    case "items-start":
      try requireApp(args, caller: caller, Self.itemsAppOnly)
      return try JSON(encoding: startItem(args, for: origin))
    case "items-do":
      try requireApp(args, caller: caller, Self.itemsAppOnly)
      let (source, id) = try itemNamed(args, for: origin)
      let asked = args["action"]?.string ?? ""
      let descriptor = cleanDescriptor(source)
      guard let action = descriptor.actions.first(where: { $0.id == asked }) else {
        throw APIError("\(descriptor.id) has no action \(asked)")
      }
      return try perform(action, on: id, of: source)
    case "items-release":
      try requireApp(args, caller: caller, Self.itemsAppOnly)
      return try releaseItem(args)
    case "items-wait":
      try waitForGuardedReleases(of: idList(args, key: "sessions", op: op))
      return [:]
    default:
      throw APIError("unknown request \(op)")
    }
  }

  // MARK: Reads

  /// Issues, the fixture, and the extensions. An extension's id has a dot, so it never is `issues` or `fixture`.
  private var allItemSources: [String: any WorkItemSource] {
    itemSources.merging(extensions.sources) { fixed, _ in fixed }
  }

  /// The source's descriptor as sbd shows and checks it. A source passes on its tracker's text as it is.
  private func cleanDescriptor(_ source: any WorkItemSource) -> SourceDescriptor {
    WorkItems.cleaned(source.descriptor)
  }

  /// The source's descriptor with the count of its waiting links. The count is about sessions on this Mac, so a host
  /// gets 0.
  private func describe(_ source: any WorkItemSource, for origin: RequestOrigin) -> SourceDescriptor {
    var descriptor = cleanDescriptor(source)
    if descriptor.links != nil, origin == .mac {
      descriptor.links?.waiting = queue.sync { links(of: source.id)?.waiting() ?? 0 }
    }
    return descriptor
  }

  private func mayRead(_ source: any WorkItemSource, from origin: RequestOrigin) -> Bool {
    origin == .mac || source.hostsMayRead
  }

  /// The source that the request names. A host gets one error for a source that it may not read and for an unknown one.
  private func itemSource(_ args: JSON, for origin: RequestOrigin) throws -> any WorkItemSource {
    let id = args["source"]?.string ?? ""
    guard let source = allItemSources[id], mayRead(source, from: origin) else {
      throw APIError("no source \(id). sb items lists the sources")
    }
    return source
  }

  /// The source and the view that the request names, or the source's first view when it names none.
  private func itemView(_ args: JSON, for origin: RequestOrigin) throws -> (any WorkItemSource, String) {
    let source = try itemSource(args, for: origin)
    let descriptor = cleanDescriptor(source)
    let views = descriptor.views.map(\.id)
    // Swift compares two spellings of one character as equal, so the source gets its own spelling.
    guard let asked = args["view"]?.string ?? views.first, let view = views.first(where: { $0 == asked }) else {
      throw APIError(
        "\(descriptor.id) has no view \(args["view"]?.string ?? ""). Its views: \(views.joined(separator: ", "))")
    }
    return (source, view)
  }

  /// The source and the id that the request names. Every later comparison of the id relies on `validId`.
  private func itemNamed(_ args: JSON, for origin: RequestOrigin) throws -> (any WorkItemSource, String) {
    let source = try itemSource(args, for: origin)
    guard let asked = args["id"]?.string, WorkItems.validId(asked), let id = source.itemId(asked) else {
      throw APIError("name an item by its id, as its source lists it")
    }
    return (source, id)
  }

  /// The session that works on each of the source's items, by the item's id, among the sessions that `origin` may
  /// read. A host would otherwise learn the ids of sessions on this Mac. A session can hold another spelling of an id
  /// from before an update, so each id is as the source lists it now. It runs on the state queue.
  private func itemSessions(_ source: String, for origin: RequestOrigin) -> [String: String] {
    let readable = { (id: String) in self.entries[id].map { origin.reaches($0.session.siteKey) } ?? false }
    let from = allItemSources[source]
    let linked = from?.sessions { summaries(for: origin).filter { readable($0.id) } } ?? [:]
    return entries.values.reduce(into: linked) { found, e in
      guard let item = e.session.item, item.source == source, readable(e.session.id) else { return }
      found[from?.itemId(item.id) ?? item.id] = e.session.id
    }
  }

  /// The source's list with cleaned items of that source, at most `WorkItems.maxItems` of them, and the sessions that
  /// `origin` may read. The items go by rank before the cut, so the cut first drops the ones without a rank, then the
  /// ones with the highest `rank`.
  private func shown(_ list: WorkItemList, of source: any WorkItemSource, to origin: RequestOrigin) -> WorkItemList {
    let sourceId = source.id
    let sessions = queue.sync { itemSessions(sourceId, for: origin) }
    var list = list
    list.source = sourceId
    let given = list.items.count
    list.items = list.items.filter { $0.source == sourceId && WorkItems.validId($0.id) }
    let dropped = given - list.items.count
    list.total = max(max(list.total ?? given, 0) - dropped, list.items.count)
    list.truncated = list.truncated || list.items.count > WorkItems.maxItems
    list.items = WorkItems.ranked(list.items).prefix(WorkItems.maxItems).compactMap(WorkItems.cleaned)
    list.error = list.error.map(WorkItems.cleanedError)
    for i in list.items.indices {
      list.items[i].source = sourceId
      list.items[i].session = sessions[list.items[i].id]
    }
    return list
  }

  /// Throws unless one of the source's views lists the item. A source asks its tracker for a detail with this Mac's
  /// login, so without this check a host could read every item that the login can.
  private func requireListed(_ id: String, by source: any WorkItemSource, for origin: RequestOrigin) throws {
    let descriptor = cleanDescriptor(source)
    let lists = descriptor.views.map { shown(source.list(view: $0.id), of: source, to: origin) }
    guard !lists.contains(where: { $0.items.contains { $0.ref.names(descriptor.id, id) } }) else { return }
    // The source's own error, such as a missing approval, says why the lists lack the item.
    throw APIError(
      lists.lazy.compactMap(\.error).first ?? "no view of \(descriptor.id) lists \(id) as of sbd's last read")
  }

  /// The source's answer for the item, cleaned. It throws when the answer is another item, because the item's id
  /// decides which session works on it.
  private func itemDetail(_ id: String, of source: any WorkItemSource) throws -> WorkItemDetail {
    let sourceId = source.id
    let answer = try cleaningError { try source.detail(id: id) }
    guard let detail = WorkItems.cleaned(answer), detail.item.ref.names(sourceId, id) else {
      throw APIError("\(sourceId) answered another item for \(id)")
    }
    return detail
  }

  /// Runs a call to a source. The error of such a call can quote the tracker's text, so this cleans it.
  private func cleaningError<T>(_ call: () throws -> T) throws -> T {
    do { return try call() } catch { throw APIError(WorkItems.cleanedError("\(error)")) }
  }

  // MARK: Actions

  /// Runs the action once. One that needs a state of the item holds the item's slot, so it never overlaps a start, and
  /// it runs only when a fresh read says that the state allows it.
  private func perform(
    _ action: SourceDescriptor.Action, on id: String, of source: any WorkItemSource
  ) throws -> JSON {
    let run = { try self.cleaningError { try source.perform(action: action.id, id: id) } }
    guard action.needsDetail == true else { return try run() }
    return try holdingItem(id, of: source) {
      if let refusal = try itemDetail(id, of: source).actionRefusals?[action.id] {
        throw APIError("\(refusal), so sbd didn't run \(action.title)")
      }
      return try run()
    }
  }

  // MARK: Links

  /// The links of the source, or nil for Self-driving before sbd started it. A source without an engine gets one, also
  /// when its extension is off or gone, because its links stay in the store.
  func links(of source: String) -> ItemLinks? {
    if source == SelfDriving.sourceId { return selfDrivingLinks }
    return itemLinks.withLock { engines in
      if let engine = engines[source] { return engine }
      let engine = ItemLinks(
        service: self,
        ItemLinks.Setup(
          source: source, current: { [unowned self] in extensions.sources[source] },
          whileOff: { [unowned self] in extensions.source(source) },
          holdsSlot: { [itemSlots] in itemSlots.holds(Self.itemSlot(source, $0)) },
          session: { [unowned self] in sessionWorking(onItem: $0, of: source) },
          gates: "items", needsToken: false, waitsAfterFailedPR: true,
          words: ItemLinks.LinkWords(log: source, item: "item", tracker: source)))
      engines[source] = engine
      return engine
    }
  }

  /// Waits until sbd's try to end the guarded links of the removed `sessions` is over, for every source except
  /// Self-driving. It runs off the state queue.
  func waitForGuardedReleases(of sessions: [String]) throws {
    for source in try queue.sync(execute: { try store.linkSources() }) {
      try links(of: source)?.waitForReleases(of: sessions)
    }
  }

  /// How many guarded links sbd holds for the source, or nil without one. A removal of the extension ends their claims
  /// first, whatever its manifest says now. It runs off the state queue.
  func guardedLinks(of source: String) -> Int? {
    let count = (try? queue.sync { try store.links(source: source).count(where: \.isGuarded) }) ?? 0
    return count > 0 ? count : nil
  }

  /// Settles the links of every source except Self-driving, whose own timer does that. It runs on the state queue.
  func settleItemLinks() {
    logFailure("can't read the links of the work items") {
      for source in try store.linkSources() { links(of: source)?.kick() }
    }
  }

  /// Tries the links of a changed extension again at once, whatever waits they had. Any id can come from a request, so
  /// it makes no engine and never reaches Self-driving's.
  func retryLinks(of source: String) {
    itemLinks.withLock { $0[source] }?.retryAll()
  }

  /// Drops the links of an extension that is gone, and returns how many there were. Their items stay as they are in the
  /// tracker.
  func dropLinks(of source: String) throws -> Int {
    do {
      return try queue.sync { try store.deleteLinks(source: source) }
    } catch {
      throw APIError(
        "sbd removed \(source), but not its records of the items that its sessions took: \(error). Add it and remove it again"
      )
    }
  }

  /// `items-release`: ends the link of a session with its item. The session's `item` stays, because clearing it would
  /// let a second session start on the item.
  private func releaseItem(_ args: JSON) throws -> JSON {
    let source = try queue.sync {
      let session = try lookup(args)
      guard let link = try store.link(session: session), link.source != SelfDriving.sourceId, link.state == .held else {
        throw APIError("\(mention(session)) holds no claim on an item, so sbd released nothing")
      }
      return link.source
    }
    let answer = try links(of: source)?.release(args).object ?? [:]
    return .object(answer.merging(["source": .string(source)]) { $1 })
  }

  // MARK: Start

  /// The slot that a start of the item holds, and an action that needs a state of the item.
  private static func itemSlot(_ source: String, _ id: String) -> String { "\(source)\n\(id)" }

  private func holdingItem<T>(_ id: String, of source: any WorkItemSource, _ body: () throws -> T) throws -> T {
    try itemSlots.hold(
      Self.itemSlot(source.id, id), busy: "a start or an action of this item is already in flight", body)
  }

  /// The holder that a request's `takeover` names.
  private static func seenHolder(_ takeover: JSON) throws -> WorkItemHolder {
    guard let name = takeover["name"]?.string, !name.isEmpty else {
      throw APIError("takeover names the holder that you saw, as an object with a name")
    }
    let claim = takeover["claimId"]
    guard claim == nil || claim?.string.map(WorkItems.validId) == true else {
      throw APIError("takeover.claimId isn't the id of a claim")
    }
    return WorkItemHolder(name: name, since: takeover["since"]?.string, claimId: claim?.string)
  }

  /// The session that works on the item. Any session that sbd still holds counts, also a paused, stopped, or done
  /// one, because its branch still exists. It runs on the state queue.
  func sessionWorking(onItem id: String, of source: String) -> String? {
    let from = allItemSources[source]
    let listed = from?.itemId(id) ?? id
    var found: String?
    for e in entries.values {
      guard let item = e.session.item, item.source == source else { continue }
      // Sessions from before an update can hold two spellings of one id, and each one's link asks with its own.
      if item.id == id { return e.session.id }
      if (from?.itemId(item.id) ?? item.id) == listed { found = e.session.id }
    }
    return found ?? from?.sessions { summaries() }[listed]
  }

  /// `items-start`: makes a worktree and a session on the item. Unless the source starts its own sessions, the session
  /// is in manual mode, because an item's text can come from anyone. It answers `heldBy` when someone holds the item
  /// in its tracker. `host` names the host that the session runs on, and without it the session runs on this Mac.
  /// Every check of this Mac or the host runs before sbd tells the tracker anything.
  private func startItem(_ args: JSON, for origin: RequestOrigin) throws -> ItemStart {
    let target = try StartTarget(args)
    let takeover = try args["takeover"].map(Self.seenHolder)
    let (source, id) = try itemNamed(args, for: origin)
    if takeover != nil, source.descriptor.links?.takesOver != true {
      throw APIError("\(source.id) can't take an item over from its holder")
    }
    // One start of an item runs at a time, so the check for a session on it holds until the new session is saved.
    return try holdingItem(id, of: source) {
      try startItem(id, of: source, on: target, takeover: takeover, args)
    }
  }

  private func startItem(
    _ id: String, of source: any WorkItemSource, on target: StartTarget, takeover: WorkItemHolder?, _ args: JSON
  ) throws -> ItemStart {
    let sourceId = source.id
    let (group, named, usual) = try queue.sync {
      if let session = sessionWorking(onItem: id, of: sourceId) {
        throw APIError(
          "\(mention(session)) already works on this item. Remove the session and its branch to start the item again")
      }
      let group = try args["group"]?.string.map { try lookupGroup(["group": .string($0)]) }
      let preset = try args["preset"]?.string.map { try IssuePreset.named($0, in: issueSettings.allPresets) }
      return (group, preset, issueSettings.startPreset)
    }
    if let answer = try source.start(id: id, preset: named ?? usual, group: group, on: target) {
      return answer
    }
    if let host = target.host, source.descriptor.sessionMcp == true {
      throw APIError(
        "\(sourceId) gives its MCP server only to sessions on this Mac, so sbd can't start its item on \(host)")
    }
    let detail = try itemDetail(id, of: source)
    if let held = try heldAnswer(of: detail, takeover: takeover) { return held }
    let plan = source.startPlan(detail.item, branchPrefix: config.branchPrefix)
    let preset = named ?? plan.preset ?? usual
    let prompt = WorkItems.prompt(detail, preset: preset, note: plan.note, extra: plan.promptValues)
    try refuseLongPrompt(
      prompt, from: named == nil && plan.preset != nil ? "the source's own prompt" : "the preset \(preset.name)",
      noun: "item", on: target)
    // The checks of the link come before the wait for a host, because that wait can start a stopped devbox.
    let link = try source.newLink(for: detail.item, plan, takeover: detail.holder)
    // An update can have removed the manifest's link while the record of the last one waits.
    try links(of: sourceId)?.requireNoRecord { source.itemId($0) == id }
    let request = NewSession(
      path: "", branch: plan.branch, name: plan.name, worktree: true, prompt: prompt, group: group,
      manualMode: true, item: detail.item.ref)
    return try placeItem(request, for: detail, of: source, on: target, plan, link: link, takeover: takeover)
  }

  /// The answer of a start that may not take the item from its holder, or nil when the start may go on. The user agreed
  /// to take the item from `takeover`, the holder that they saw, and from no one else. It throws for a takeover when no
  /// one holds the item, and when sbd can't tell which claim holds it or whether the holder is the user. It also throws
  /// for an item that no one holds when the item's state allows no start. A takeover doesn't need the state, because a
  /// tracker gives a held item another one.
  private func heldAnswer(of detail: WorkItemDetail, takeover: WorkItemHolder?) throws -> ItemStart? {
    guard let holder = detail.holder else {
      guard takeover == nil else { throw APIError("no one holds the item any more. Start it again") }
      if let refusal = detail.startRefusal { throw APIError("\(refusal), so sbd didn't start a session") }
      return nil
    }
    guard let takeover, !holder.isYou, holder.isSame(as: takeover) else { return ItemStart(heldBy: holder) }
    if holder.claimIsUnusable == true {
      throw APIError("sbd can't use the id of the claim that holds this item, so it took nothing over")
    }
    if let setting = holder.youNeeds {
      throw APIError(
        "sbd can't tell whether you hold this item, so it took nothing over. It compares your id in the setting \(setting) with the holder's id, and one of the two is missing"
      )
    }
    return nil
  }

  /// Finds the target's checkout, then makes the item's session there.
  private func placeItem(
    _ request: NewSession, for detail: WorkItemDetail, of source: any WorkItemSource, on target: StartTarget,
    _ plan: StartPlan, link: ItemLink?, takeover: WorkItemHolder?
  ) throws -> ItemStart {
    var request = request
    var use: SiteKey?
    defer { endSiteUse(use) }
    let place = try place(&request, on: target, of: plan.repo, noun: "item", use: &use)
    // Two ids can have one slug and so one branch, and two checkouts can have one folder name. One start on a worktree
    // folder runs at a time, so the check that the folder and its branch are free holds until the worktree exists. An
    // item's key has one line break, so the keys never meet. The disk can take two cases of a name for one folder,
    // and a symlink gives one folder two paths.
    let folder = try resolvedNewFolder(place.folder, at: place.site)
    return try itemSlots.hold(
      "worktree\n\n\(target.host ?? "")\n\(folder.lowercased())",
      busy: "a start on the branch \(plan.branch) is already in flight"
    ) {
      if let held = try recheck(detail, of: source, place, plan, takeover: takeover) { return held }
      return try makeItemSession(request, for: detail, of: source, on: target, plan, link: link, takeover: takeover)
    }
  }

  /// The path of a folder that doesn't exist yet, with every symlink resolved in the deepest of its parents that
  /// exists.
  private func resolvedNewFolder(_ folder: String, at site: any SessionSite) throws -> String {
    var parent = folder
    var missing: [String] = []
    while parent.count > 1 {
      missing.insert((parent as NSString).lastPathComponent, at: 0)
      parent = (parent as NSString).deletingLastPathComponent
      if let real = try site.realPath(parent) {
        return missing.reduce(real) { ($0 as NSString).appendingPathComponent($1) }
      }
    }
    return folder
  }

  /// Checks again, right before sbd tells the tracker anything, what can have changed since `place` and the first read
  /// of the item. It returns the answer of a start that may not take the item from a new holder. The caller holds the
  /// slot of the worktree's folder.
  private func recheck(
    _ detail: WorkItemDetail, of source: any WorkItemSource, _ place: StartPlace, _ plan: StartPlan,
    takeover: WorkItemHolder?
  ) throws -> ItemStart? {
    let id = detail.item.id
    let sourceTitle = cleanDescriptor(source).title
    // Each change of an extension makes a new source. The start follows the old one's manifest and approval, so sbd
    // asks the old one nothing more and uses none of its answers.
    func requireSameSource(afterWaitFor host: String) throws {
      guard allItemSources[source.id] === source else {
        throw APIError("\(sourceTitle) changed while sbd waited for \(host). Start the item again")
      }
    }
    // The wait for a host can take many seconds, and someone can take or change the item meanwhile.
    if let host = place.site.hostName {
      try requireSameSource(afterWaitFor: host)
      let read = Result { try itemDetail(id, of: source) }
      try requireSameSource(afterWaitFor: host)
      let again = try read.get()
      if let held = try heldAnswer(of: again, takeover: takeover) { return held }
      // `place` checked a checkout of the repository that the item had. Any other field can differ in every read, such
      // as a text with a time in it, so a change there refuses nothing.
      guard let now = again.item.repo, let checked = plan.repo, Dependencies.sameRepo(now, checked) else {
        throw APIError("the item's repository changed in \(sourceTitle) while sbd waited for \(host). Start it again")
      }
    }
    // Another start can have made the worktree before this one got the slot. On a host, this is also the answer that
    // shows that the host still runs after the read of the item.
    try place.site.scoped("the checkout \(place.checkout)") { scope in
      _ = try requireNewBranch(plan.branch, in: place.checkout, at: scope.site)
    }
    // The extension can also change during the check above.
    if let host = place.site.hostName { try requireSameSource(afterWaitFor: host) }
    return nil
  }

  /// Makes the item's session, through the item's link when it has one. The caller holds the slot of the worktree's
  /// folder, and the request names the checkout.
  private func makeItemSession(
    _ request: NewSession, for detail: WorkItemDetail, of source: any WorkItemSource, on target: StartTarget,
    _ plan: StartPlan, link: ItemLink?, takeover: WorkItemHolder?
  ) throws -> ItemStart {
    let id = detail.item.id
    let sourceId = source.id
    let sourceTitle = cleanDescriptor(source).title
    let links = link.flatMap { _ in self.links(of: sourceId) }
    var unanswered: HostUnread?
    func make() throws -> SessionSummary {
      let made = try newItemSession(request) {
        guard let url = detail.item.url else { return }
        _ = try? $0.addLink(url: url, title: sourceTitle, by: .you, found: [], now: nowMs())
      }
      unanswered = made.unanswered
      return made.session
    }
    func failure(_ error: any Error) -> any Error {
      itemStartFailure(
        error, id: id, of: sourceId, repo: request.path, branch: plan.branch, host: target.host)
    }
    func started(_ session: SessionSummary, keeps claim: String?) throws -> ItemStart {
      if let unanswered {
        throw unansweredStartError(
          of: session, noun: "item", unanswered, keeps: claim,
          undo: "remove the session and its branch to start the item again")
      }
      return ItemStart(started: session)
    }
    guard let link, let links else {
      waitAtGate("hold-items-session")
      let session: SessionSummary
      do { session = try make() } catch { throw failure(error) }
      return try started(session, keeps: nil)
    }
    let begun = try links.begin(
      link, takeover: detail.holder, pass: LinkPass(), make: make,
      failed: { error, released in failure(APIError("\(error). \(released)")) })
    switch begun {
    case .started(let session, let link):
      // A manifest whose link only sends the PR takes nothing.
      return try started(session, keeps: link.took == true ? "the \(sourceId) claim" : nil)
    // This holder comes from the answer of a link's call, which `itemDetail` didn't clean.
    case .heldBy(let holder): return ItemStart(heldBy: WorkItems.cleaned(holder))
    case .refused(let error): throw error
    }
  }

  /// The error of a start that failed after `place` found the branch and its worktree free, with what now
  /// stops another start. A failure after sbd saved the session's record, such as a pane that tmux didn't make, leaves
  /// the session. A failure between the worktree and the record, such as a project that moved to a Codex account,
  /// leaves the branch and its worktree. Someone else can have made those two since the check, so the error doesn't
  /// say to remove them. `host` is the host of the start, or nil for this Mac.
  func itemStartFailure(
    _ error: Error, id: String, of source: String, repo: String, branch: String, host: String? = nil
  ) -> Error {
    if let left = queue.sync(execute: { sessionWorking(onItem: id, of: source).map(mention) }) {
      return failedStartError(
        of: left, noun: "item", error, undo: "Remove the session and its branch to start the item again")
    }
    guard let site: any SessionSite = try? host.map({ try hostSite($0) }) ?? mac else { return error }
    let place = host.map { " on \($0)" } ?? ""
    var taken: [String] = []
    if (try? branchExists(repo, branch, at: site)) == true { taken.append("the branch \(branch) of \(repo)\(place)") }
    if let folder = try? worktreeLocation(repo, branch, at: site).dir, site.machine.exists(folder) {
      taken.append("the folder \(folder)\(place)")
    }
    guard !taken.isEmpty else { return error }
    return APIError(
      "\(error). sbd made no session, but \(taken.joined(separator: " and ")) now exists and stops another start of the item. Check what it holds before you remove it"
    )
  }
}
