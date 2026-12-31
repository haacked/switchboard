import Foundation
import SwitchboardCore

/// What an extension tells its server about the sessions on its items. Each call comes from the manifest that the user
/// approved, and goes only to the server that the link started on.
extension ManifestSource {
  private typealias Call = ExtensionManifest.Call

  func refreshLater() {
    DispatchQueue.global(qos: .utility).async { [self] in
      if !isRetired { refresh(olderThan: 0) }
    }
  }

  func newLink(for item: WorkItem, _ plan: StartPlan, takeover: WorkItemHolder?) throws -> ItemLink? {
    guard let calls = manifest.link?.calls else { return nil }
    var values = ExtensionManifest.values(id: item.id, item: manifest.named(item), settings: settings)
    values["session.name"] = plan.name
    values["session.branch"] = plan.branch
    // A value that the item lacks would stop a later call for good, so the start finds out before it sends anything.
    // These three get their values later.
    var all = values.merging(["session.id": "", "pr.url": "", "link.token": ""]) { own, _ in own }
    // Only a takeover makes the calls that name the holder's claim.
    all["holder.claim"] = takeover == nil ? "" : takeover?.claimId
    for call in LinkEvent.allCases.compactMap({ calls[$0] }).joined() {
      _ = try ExtensionManifest.arguments(call.args, all)
    }
    var link = ItemLink(
      source: manifest.id, itemId: item.id, server: manifest.server.url.absoluteString, state: .starting,
      createdMs: nowMs())
    link.values = values
    return link
  }

  // MARK: Steps

  /// The event of the step and the manifest's calls for it.
  private func calls(for step: LinkStep) -> (event: LinkEvent, calls: [Call])? {
    let calls = manifest.link?.calls ?? [:]
    let event: LinkEvent
    switch step {
    case .reconcile: return nil
    case .start(let takeover): event = takeover != nil && calls[.takeover] != nil ? .takeover : .start
    case .pullRequest: event = .pullRequest
    case .end(.withoutPullRequest): event = .endWithoutPullRequest
    case .end(.withPullRequest): event = .endWithPullRequest
    case .end(.merged): event = calls[.endMerged] == nil ? .endWithPullRequest : .endMerged
    }
    return (event, calls[event] ?? [])
  }

  func progress(of step: LinkStep, _ link: ItemLink) -> ItemLink.Progress? {
    guard let (event, calls) = calls(for: step), !calls.isEmpty else { return nil }
    var name = event.rawValue
    if case .pullRequest(let url) = step { name += " \(url)" }
    let digest = sha256Hex(Data(JSON.array(calls.map { ["tool": .string($0.tool), "args": $0.args] }).text.utf8))
    if let saved = link.progress, saved.step == name, saved.calls == digest { return saved }
    return ItemLink.Progress(step: name, calls: digest)
  }

  func linkStep(_ step: LinkStep, _ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome {
    guard let (event, calls) = calls(for: step) else {
      // Only a start whose end sbd didn't see gets here, and the server can't say what became of it.
      return link.took == true
        ? .done(token: link.token) : .left("sbd stopped before it knew whether the call for the start worked")
    }
    let at = progress(of: step, link)
    guard case .start(let takeover) = step else { return try next(event, calls, at, step, link, pass) }
    do {
      return try start(calls, at, link, takeover, pass)
    } catch let error where at?.done ?? 0 == 0 && !(error is LinkUnknown) && !(error is LinkRefused) {
      // sbd never sent the call.
      throw LinkRefused(underlying: error)
    }
  }

  /// Makes the next call of a start or a takeover.
  private func start(
    _ calls: [Call], _ at: ItemLink.Progress?, _ link: ItemLink, _ takeover: WorkItemHolder?, _ pass: LinkPass
  ) throws -> LinkOutcome {
    try requireUnblocked(for: link, pass)
    let changed = APIError("\(manifest.name) changed during the start")
    guard let at else {
      if link.took == true { throw changed }
      return .done()
    }
    let startToken = manifest.link?.startToken
    if at.done > 0, let startToken, link.token == nil {
      throw APIError("\(manifest.name)'s answer has no value at \(startToken.text), where link.startToken says")
    }
    // An update of the extension can change the calls while a start is in flight. Beginning again would take the item
    // twice.
    guard link.took == true ? (1..<calls.count).contains(at.done) : at.done == 0 else {
      throw changed
    }
    let call = calls[at.done]
    var values = link.values ?? [:]
    values["holder.claim"] = takeover?.claimId
    let answer: JSON
    do {
      answer = try send(call, values, at, link)
    } catch let unknown as LinkUnknown {
      throw LinkUnknown(
        underlying: APIError(
          "\(unknown). sbd can't tell whether \(call.tool) ran, so check the item in \(manifest.name)"))
    }
    let token = at.done == 0 ? startToken?.text(in: answer) : nil
    // The engine saves that the item is taken before the next step throws over a missing token.
    let isLast = at.done + 1 == calls.count && (startToken == nil || (token ?? link.token) != nil)
    return isLast ? .done(token: token) : .partly(token: token)
  }

  /// Makes the next call about a PR or the end of a session.
  private func next(
    _ event: LinkEvent, _ calls: [Call], _ at: ItemLink.Progress?, _ step: LinkStep, _ link: ItemLink,
    _ pass: LinkPass
  ) throws -> LinkOutcome {
    try requireUnblocked(for: link, pass)
    guard let at else { return .left("the manifest of \(manifest.id) has no link.\(event.rawValue)") }
    var values = values(of: link)
    values["session.id"] = link.session
    values["link.token"] = link.token
    let pr = if case .pullRequest(let url) = step { url } else { link.lastPR }
    values["pr.url"] = pr.flatMap { GitHubRef.isPullURL($0) ? $0 : nil }
    // The check covers every call, so no list stops halfway over a value that never comes.
    let used = calls.reduce(into: Set<String>()) { $0.formUnion($1.placeholders) }
    if let name = used.filter({ values[$0] == nil }).min() {
      let why =
        switch name {
        case "pr.url": "the URL of a PR on github.com"
        case "link.token": "{link.token}, and the answer to the start had none"
        default: "{\(name)}, and sbd has no value for it"
        }
      return .left("link.\(event.rawValue) needs \(why)")
    }
    let givesBack = event == .endWithoutPullRequest && at.done == 0
    // The record still has the progress of a list of calls that an update replaced.
    let triedBefore = link.progress.map { $0.step == at.step && ($0.done > 0 || $0.unsure) } ?? false
    if givesBack, let why = try changeSinceStart(link, triedBefore: triedBefore) { return .left(why) }
    _ = try send(calls[at.done], values, at, link)
    return at.done + 1 == calls.count ? .done() : .partly()
  }

  /// Throws `LinkBlocked` unless the source can call the server that the link started on. An update that the user hasn't
  /// approved doesn't decide that a step has no calls either. It reads the key last, because each read runs a program.
  private func requireUnblocked(for link: ItemLink, _ pass: LinkPass) throws {
    try requireCurrent()
    if !isApproved, let refusal { throw LinkBlocked(why: "\(refusal)") }
    let url = manifest.server.url.absoluteString
    guard MCPEndpoint.same(link.server, url) else {
      throw LinkBlocked(
        why: "the item was started at \(link.server), and \(manifest.id) now uses \(url), so sbd sends nothing there")
    }
    pass.loadKey(of: self) { loadKey() }
    if let refusal { throw LinkBlocked(why: "\(refusal)") }
  }

  private func requireCurrent() throws {
    if isRetired { throw LinkBlocked(why: "\(manifest.id) was changed, turned off, or removed meanwhile") }
  }

  /// The values for the arguments of the link's calls, and not for their headers. A setting that the manifest of the
  /// start didn't have gets its value of now, or its default.
  private func values(of link: ItemLink) -> [String: String] {
    var now = ExtensionManifest.values(settings: settings)
    // A link from before sbd had this placeholder doesn't hold it.
    now["item.shortId"] = ExtensionManifest.shortId(link.itemId)
    return now.merging(link.values ?? [:]) { $1 }
  }

  /// Every tool call of a link goes through here. `body` makes the call with `ask`. The extension can change while an
  /// earlier call or the handshake runs, so `ask` checks right before the call that this source is still the current one.
  ///
  /// The headers can name where the server keeps the item, such as a project, so only the link's own values fill them
  /// in. It throws `LinkBlocked` when they can't fill in every header of a read and of a write.
  private func answer(
    _ tool: String, _ args: JSON, of link: ItemLink, isRead: Bool, _ body: (() throws -> JSON) throws -> JSON
  ) throws -> JSON {
    let values = link.values ?? [:]
    do {
      _ = try manifest.headers(isRead: true, values)
    } catch {
      throw LinkBlocked(why: "\(error). The headers get only values from the start, so sbd sends nothing")
    }
    return try connected(isRead: isRead, values) { ask in
      try body {
        try requireCurrent()
        return try ask(tool, args)
      }
    }
  }

  /// Runs the call and returns its answer. A refusal after a try whose result is unknown means that the earlier try
  /// worked, such as "already linked".
  private func send(
    _ call: Call, _ values: [String: String], _ at: ItemLink.Progress, _ link: ItemLink
  ) throws -> JSON {
    var gotUnauthorized = false
    do {
      return try answer(call.tool, ExtensionManifest.arguments(call.args, values), of: link, isRead: false) { ask in
        do {
          return try ask()
        } catch MCPError.notJSON(_, let text) {
          // The tool ran, so its prose is an answer and not a failure.
          return .string(text)
        } catch let error as MCPError {
          let said = APIError(error.message(server: manifest.name))
          switch error {
          case .tool, .rpc:
            guard at.unsure else { throw LinkRefused(underlying: said) }
            logLine("\(manifest.id): \(call.tool) refused a second try, so the first one counts as done: \(said)")
            return .null
          case .http(status: 401, _):
            // `connected` renews the sign-in after this error.
            gotUnauthorized = true
            throw error
          default: throw LinkUnknown(underlying: said)
          }
        }
      }
    } catch let error where gotUnauthorized {
      // A server behind a proxy can answer 401 after the tool ran.
      throw LinkUnknown(underlying: error)
    }
  }

  // MARK: Giving an item back

  /// It is nil for a manifest that gives no item back, and when sbd can't read the item. sbd then never gives the item
  /// back.
  func markAfterStart(_ link: ItemLink, _ pass: LinkPass) -> String? {
    guard manifest.link?.calls[.endWithoutPullRequest] != nil else { return nil }
    do {
      try requireUnblocked(for: link, pass)
      return try mark(link)
    } catch {
      logLine("\(manifest.id): sbd can't read item \(link.itemId) after its start: \(error)")
      return nil
    }
  }

  private func mark(_ link: ItemLink) throws -> String? {
    // A value that the link lacks never comes, so an error here would make sbd try for ever.
    let values = values(of: link)
    guard let detail = manifest.detail, let args = try? ExtensionManifest.arguments(detail.args, values)
    else { return nil }
    let answer = try answer(detail.tool, args, of: link, isRead: true) { try $0() }
    return manifest.mark(id: link.itemId, answer: answer, values: values)
  }

  /// Why sbd must not give the item back, or nil when it still reads as sbd's start left it. A give-back would undo
  /// what another person did to the item since. `triedBefore` says whether an earlier give-back call ran or may have run.
  private func changeSinceStart(_ link: ItemLink, triedBefore: Bool) throws -> String? {
    guard link.took == true else { return "no call of the start took it" }
    guard let left = link.mark else { return "sbd doesn't know how it read after the start" }
    guard let now = try mark(link) else { return "sbd can't tell whether it changed since the start" }
    if now == left { return nil }
    return triedBefore
      ? "it reads differently, so an earlier call of sbd's may have changed it, or someone else did"
      : "someone changed it since the start"
  }
}
