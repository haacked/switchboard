import Foundation
import SwitchboardCore

/// What an extension tells its server about the sessions on its items. Each call comes from the manifest that the user
/// approved, and goes only to the server that the link started on.
extension ManifestSource {
  private typealias Call = ExtensionManifest.Call

  /// The server answered a call of a guarded link with an error. The tool can have run before that.
  private struct ToolRefusal: Error {
    var said: APIError
    /// Whether the error holds a text of `link.refusals`, so the server ran no start.
    var isDefinite = false
  }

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
      createdMs: nil)
    link.values = values
    (link.headers, link.readHeaders) = try manifest.startHeaders(values)
    if manifest.link?.isGuarded == true {
      link.guarded = true
      link.takenFrom = takeover?.claimId
    }
    return link
  }

  // MARK: Steps

  /// The event of the step and the manifest's calls for it.
  private func calls(for step: LinkStep, _ link: ItemLink) -> (event: LinkEvent, calls: [Call])? {
    let calls = manifest.link?.calls ?? [:]
    let event: LinkEvent
    switch step {
    case .reconcile: return nil
    case .start(let takeover):
      event = takeover != nil && (link.isGuarded || calls[.takeover] != nil) ? .takeover : .start
    case .pullRequest: event = .pullRequest
    case .end(.withoutPullRequest): event = .endWithoutPullRequest
    case .end(.withPullRequest): event = .endWithPullRequest
    case .end(.merged): event = calls[.endMerged] == nil ? .endWithPullRequest : .endMerged
    }
    if link.isGuarded, case .end = step {
      // These calls need no PR, so a PR that sbd can't name to the server doesn't keep the claim.
      let other = LinkEvent.endWithoutPullRequest
      let values = values(for: step, link)
      func canMake(_ event: LinkEvent) -> Bool { problem(event, calls[event] ?? [], values, link) == nil }
      if !canMake(event), canMake(other) { return (other, calls[other] ?? []) }
    }
    return (event, calls[event] ?? [])
  }

  /// Why sbd can't make the calls of a PR or an end, or nil. It covers every call, so no list stops halfway over a value
  /// that never comes.
  private func problem(
    _ event: LinkEvent, _ calls: [Call], _ values: [String: String], _ link: ItemLink
  ) -> String? {
    if calls.isEmpty { return "the manifest of \(manifest.id) has no link.\(event.rawValue)" }
    if link.isGuarded, !calls.allSatisfy(\.namesClaim) {
      return "a call of link.\(event.rawValue) no longer names the claim, so the server can't guard it"
    }
    let missing = calls.reduce(into: Set<String>()) { $0.formUnion($1.placeholders) }.filter { values[$0] == nil }
    guard let name = missing.min() else { return nil }
    let why =
      switch name {
      case "pr.url": "the URL of a PR on github.com"
      case "link.token": "{link.token}, and the answer to the start had none"
      default: "{\(name)}, and sbd has no value for it"
      }
    return "link.\(event.rawValue) needs \(why)"
  }

  func progress(of step: LinkStep, _ link: ItemLink) -> ItemLink.Progress? {
    guard let (event, calls) = calls(for: step, link), !calls.isEmpty else { return nil }
    return progress(event, calls, step, link)
  }

  private func progress(
    _ event: LinkEvent, _ calls: [Call], _ step: LinkStep, _ link: ItemLink
  ) -> ItemLink.Progress {
    var name = event.rawValue
    if case .pullRequest(let url) = step { name += " \(url)" }
    let digest = sha256Hex(Data(JSON.array(calls.map { ["tool": .string($0.tool), "args": $0.args] }).text.utf8))
    if let saved = link.progress, saved.step == name, saved.calls == digest { return saved }
    return ItemLink.Progress(step: name, calls: digest)
  }

  func linkStep(_ step: LinkStep, _ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome {
    guard let (event, calls) = calls(for: step, link) else {
      if link.isGuarded { return try reconcile(link, pass) }
      // Only a start whose end sbd didn't see gets here, and the server can't say what became of it.
      return link.took == true
        ? .done(token: link.token) : .left("sbd stopped before it knew whether the call for the start worked")
    }
    guard case .start(let takeover) = step else { return try next(event, calls, step, link, pass) }
    let at = progress(of: step, link)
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
    let isClaim = Self.isClaim(link)
    // sbd ends the link as its record says. Its first call therefore has to come from a manifest that guards it the
    // same way.
    if link.took != true, link.isGuarded != (manifest.link?.isGuarded == true) { throw changed }
    guard let at else {
      if link.took == true || link.isGuarded { throw changed }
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
      answer = try send(call, values, at, link, pass)
    } catch let refusal as ToolRefusal {
      guard isClaim else { throw LinkRefused(underlying: refusal.said) }
      return .heldBy(try holder(after: refusal, link, pass))
    } catch let unknown as LinkUnknown {
      let next =
        isClaim ? "releases its claim if it finds one" : "can't find out, so check the item in \(manifest.name)"
      throw LinkUnknown(
        underlying: APIError("\(unknown). sbd can't tell whether \(call.tool) ran, and \(next)"))
    }
    let token = at.done == 0 ? startToken?.text(in: answer) : nil
    if isClaim, let holder = try otherHolder(in: answer, token, link) { return .heldBy(holder) }
    // The engine saves that the item is taken before the next step throws over a missing token.
    let isLast = at.done + 1 == calls.count && (startToken == nil || (token ?? link.token) != nil)
    return isLast ? .done(token: token) : .partly(token: token)
  }

  // MARK: The claim of a guarded link

  /// Whether the link's next call is the one that claims the item.
  private static func isClaim(_ link: ItemLink) -> Bool {
    link.isGuarded && link.state == .starting && link.took != true
  }

  /// The holder in the answer to the call that claims the item, or nil when sbd's claim has the id `token`. It throws
  /// `LinkUnknown`, which keeps the record, when the answer shows neither.
  private func otherHolder(in answer: JSON, _ token: String?, _ link: ItemLink) throws -> WorkItemHolder? {
    func unknown(_ why: String) -> LinkUnknown {
      LinkUnknown(
        underlying: APIError("\(manifest.name) answered the start, and \(why), so sbd started no session"))
    }
    let claim = manifest.claim(on: link.itemId, in: answer, values: values(of: link))
    switch link.verdict(on: claim, .start) {
    case .unclear(let why): throw unknown(why)
    case .sbds(let id):
      guard id == token else {
        throw unknown("the answer has another id where link.startToken says than where detail.holder.claim says")
      }
      return nil
    case .notSbds(var holder?):
      // The server gave sbd's caller a claim that the user made elsewhere, unless it names another person.
      if !holder.isSomeoneElse {
        holder.isYou = true
        holder.youNeeds = nil
      }
      return holder
    case .notSbds(nil): throw unknown("the answer names no holder")
    }
  }

  /// The holder whose claim made the server refuse sbd's. After a definite refusal no claim of sbd's can land and
  /// `send` has deleted the record, so that is whoever holds the item, and without one this throws `LinkRefused`. After
  /// any other error, sbd's claim can be there or still land, so this throws `LinkUnknown` unless someone else holds
  /// the item. `readClaim` refuses for a source that an update replaced, whose read a newer manifest could send to
  /// another place.
  private func holder(after refusal: ToolRefusal, _ link: ItemLink, _ pass: LinkPass) throws -> WorkItemHolder {
    let said = refusal.said
    do {
      let claim = try readClaim(link, pass)
      if refusal.isDefinite {
        if case .held(let held) = claim { return held.holder }
      } else if case .notSbds(let holder?) = link.verdict(on: claim, .start) {
        return holder
      }
    } catch {
      logLine("\(manifest.id): sbd can't read item \(link.itemId) after its refused start: \(error)")
    }
    if refusal.isDefinite { throw LinkRefused(underlying: said) }
    throw LinkUnknown(
      underlying: APIError("\(said). sbd started no session. If its claim is there or still lands, sbd releases it"))
  }

  /// Reads the item and decides with `ItemLink.verdict`. While the item shows no claim of sbd's, a record whose claim
  /// sbd never saw land stays until `ItemLinks.claimLandsMs` after sbd wrote it.
  private func reconcile(_ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome {
    let claim = try readClaim(link, pass)
    let canLand = link.createdMs.map { nowMs() - $0 < ItemLinks.claimLandsMs } ?? false
    switch link.verdict(on: claim, .later(canLand: canLand)) {
    case .sbds(let id): return .done(token: id)
    case .notSbds: return .gone
    case .unclear(let why): throw APIError("sbd read the item in \(manifest.name), and \(why)")
    }
  }

  /// Who holds the item now. It throws when the answer doesn't say, so nothing ends or drops a claim then.
  private func readClaim(_ link: ItemLink, _ pass: LinkPass) throws -> ItemClaim {
    try requireUnblocked(for: link, pass)
    // Without a token, only `you` tells sbd's claim from the one of another person's Switchboard.
    guard manifest.knowsOwnClaim, link.token != nil || manifest.knowsYou, let answer = try read(link)
    else {
      throw LinkBlocked(
        why: "the manifest of \(manifest.id) no longer says how sbd reads the item and knows its own claim")
    }
    guard let claim = manifest.claim(on: link.itemId, in: answer, values: values(of: link)) else {
      throw APIError("\(manifest.name)'s answer doesn't say who holds the item")
    }
    return claim
  }

  /// What became of a link whose PR or end the server refused. The refusal stands unless a read of the item shows that
  /// the link's claim no longer holds it.
  private func outcome(after refusal: ToolRefusal, _ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome {
    do {
      if case .notSbds = link.verdict(on: try readClaim(link, pass), .later(canLand: false)) { return .gone }
    } catch {
      logLine("\(manifest.id): sbd can't read item \(link.itemId) after a refused call: \(error)")
    }
    throw LinkRefused(underlying: refusal.said)
  }

  // MARK: The later calls

  /// What fills in the calls of a PR or an end.
  private func values(for step: LinkStep, _ link: ItemLink) -> [String: String] {
    var values = values(of: link)
    values["session.id"] = link.session
    values["link.token"] = link.token
    let pr = if case .pullRequest(let url) = step { url } else { link.lastPR }
    values["pr.url"] = pr.flatMap { GitHubRef.isPullURL($0) ? $0 : nil }
    return values
  }

  /// Makes the next call about a PR or the end of a session.
  private func next(
    _ event: LinkEvent, _ calls: [Call], _ step: LinkStep, _ link: ItemLink, _ pass: LinkPass
  ) throws -> LinkOutcome {
    try requireUnblocked(for: link, pass)
    let values = values(for: step, link)
    if let why = problem(event, calls, values, link) {
      // An update can leave a guarded link without a call that ends its claim. The claim would then stay for good, so the
      // link waits for another update. A PR that sbd can't send holds nothing up.
      if link.isGuarded, case .end = step { throw LinkBlocked(why: why) }
      return .left(why)
    }
    let at = progress(event, calls, step, link)
    // The server itself refuses to end a claim that no longer holds the item.
    let givesBack = !link.isGuarded && event == .endWithoutPullRequest && at.done == 0
    // The record still has the progress of a list of calls that an update replaced.
    let triedBefore = link.progress.map { $0.step == at.step && ($0.done > 0 || $0.unsure) } ?? false
    if givesBack, let why = try changeSinceStart(link, triedBefore: triedBefore) { return .left(why) }
    do {
      _ = try send(calls[at.done], values, at, link, pass)
    } catch let refusal as ToolRefusal {
      return try outcome(after: refusal, link, pass)
    }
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

  /// The headers of a call of the link, without the credential's. They can name where the server keeps the item, such
  /// as a project, so the link sends the ones that its start saved. A record without saved headers gets the manifest's
  /// of now, filled in with the link's own values. It throws `LinkBlocked` when those values can't fill in every header
  /// that the manifest has now for a read and for a write, also for a link with saved headers.
  func headers(of link: ItemLink, isRead: Bool) throws -> [String: String] {
    let values = link.values ?? [:]
    do {
      let now = try manifest.headers(isRead: true, values)
      return try link.savedHeaders(isRead: isRead) ?? (isRead ? now : manifest.headers(isRead: false, values))
    } catch {
      throw LinkBlocked(why: "\(error). The headers get only values from the start, so sbd sends nothing")
    }
  }

  /// Every tool call of a link goes through here. `body` makes the call with `ask`. The extension can change while an
  /// earlier call or the handshake runs, so `ask` checks right before the call that this source is still the current one.
  private func answer(
    _ tool: String, _ args: JSON, of link: ItemLink, isRead: Bool, _ body: (() throws -> JSON) throws -> JSON
  ) throws -> JSON {
    try connected(isRead: isRead, headers: try headers(of: link, isRead: isRead)) { ask in
      try body {
        try requireCurrent()
        return try ask(tool, args)
      }
    }
  }

  /// Runs the call and returns its answer. A refusal after a try whose result is unknown means that the earlier try
  /// worked, such as "already linked". For a guarded link, a refusal is a `ToolRefusal`, and the item says what it means.
  /// An HTTP 401 or 403 to the call that claims an item is a `LinkRefused`, because the server ran no tool. Another HTTP
  /// 4xx to that call is a refusal too, and so is a 4xx to a later call, except for a 401 and for the two that ask for
  /// another try. Nothing is definite after a try whose result is unknown.
  ///
  /// A definite refusal of the claim runs `pass.claimRefused` before anything else, which deletes the record of the
  /// start. A stop of sbd during the renewal of the sign-in or the read of the holder then leaves no record, whose
  /// reconcile would take another Switchboard's claim for its own. When the deletion throws, its error leaves here, and
  /// sbd makes neither call.
  private func send(
    _ call: Call, _ values: [String: String], _ at: ItemLink.Progress, _ link: ItemLink, _ pass: LinkPass
  ) throws -> JSON {
    var gotUnauthorized = false
    let isFirstClaimTry = Self.isClaim(link) && !at.unsure
    func refusal(_ said: APIError, _ text: String?) throws -> ToolRefusal {
      // Only the server's own words count, not the ones that sbd puts around them.
      let isListed = text.map { manifest.link?.refusals.contains(where: $0.contains) == true } ?? false
      if isFirstClaimTry, isListed { try pass.claimRefused?() }
      return ToolRefusal(said: said, isDefinite: isFirstClaimTry && isListed)
    }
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
            if link.isGuarded { throw try refusal(said, Self.serverText(of: error)) }
            guard at.unsure else { throw LinkRefused(underlying: said) }
            logLine("\(manifest.id): \(call.tool) refused a second try, so the first one counts as done: \(said)")
            return .null
          case .http(status: 403, _) where isFirstClaimTry:
            try pass.claimRefused?()
            throw LinkRefused(underlying: said)
          case .http(status: 401, _):
            if isFirstClaimTry { try pass.claimRefused?() }
            // `connected` renews the sign-in after this error, with the secret that this call sent.
            gotUnauthorized = true
            throw error
          case .http(let status, let body)
          where link.isGuarded && (400..<500).contains(status)
            && (Self.isClaim(link) || ![408, 429].contains(status)):
            throw try refusal(said, body)
          default: throw LinkUnknown(underlying: said)
          }
        }
      }
    } catch let error where gotUnauthorized {
      // The error says what the renewal did: sbd renewed the sign-in, the renewal failed, or the sign-in ended.
      if isFirstClaimTry { throw LinkRefused(underlying: error) }
      // A server behind a proxy can answer 401 after the tool ran.
      throw LinkUnknown(underlying: error)
    }
  }

  /// The text that the server itself put in its error.
  private static func serverText(of error: MCPError) -> String? {
    switch error {
    case .tool(_, let text): text
    case .rpc(_, let error): error["message"]?.string
    default: nil
    }
  }

  // MARK: Giving an item back

  /// It is nil for a guarded link, whose end compares nothing, and for a manifest that gives no item back. It is also nil
  /// when sbd can't read the item, and sbd then never gives the item back.
  func markAfterStart(_ link: ItemLink, _ pass: LinkPass) -> String? {
    guard !link.isGuarded, manifest.link?.calls[.endWithoutPullRequest] != nil else { return nil }
    do {
      try requireUnblocked(for: link, pass)
      return try mark(link)
    } catch {
      logLine("\(manifest.id): sbd can't read item \(link.itemId) after its start: \(error)")
      return nil
    }
  }

  private func mark(_ link: ItemLink) throws -> String? {
    try read(link).flatMap { manifest.mark(id: link.itemId, answer: $0, values: values(of: link)) }
  }

  /// The detail tool's answer for the link's item, or nil when sbd can't make the call.
  private func read(_ link: ItemLink) throws -> JSON? {
    // A value that the link lacks never comes, so an error here would make sbd try for ever.
    guard let detail = manifest.detail, let args = try? ExtensionManifest.arguments(detail.args, values(of: link))
    else { return nil }
    return try answer(detail.tool, args, of: link, isRead: true) { try $0() }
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
