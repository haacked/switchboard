import Foundation
import SwitchboardCore

/// What an extension tells its server about the sessions on its items. Each call comes from the manifest that the user
/// approved, and goes only to the server that the link started on.
extension ManifestSource {
  private typealias Call = ExtensionManifest.Call

  var takesOver: Bool { manifest.takesOver }

  func newLink(for item: WorkItem, _ plan: StartPlan) throws -> ItemLink? {
    guard let calls = manifest.link?.calls else { return nil }
    var values = ExtensionManifest.values(id: item.id, item: item, settings: installed.settings)
    values["session.name"] = plan.name
    values["session.branch"] = plan.branch
    // A value that the item lacks would stop a later call for good, so the start finds out before it sends anything.
    // These three get their values later.
    let all = values.merging(["session.id": "", "pr.url": "", "link.token": ""]) { own, _ in own }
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
    guard case .start = step else { return try next(event, calls, at, step, link) }
    do {
      return try start(calls, at, link)
    } catch let error where at?.done ?? 0 == 0 && !(error is LinkUnknown) && !(error is LinkRefused) {
      // sbd never sent the call.
      throw LinkRefused(underlying: error)
    }
  }

  /// Makes the next call of a start or a takeover.
  private func start(_ calls: [Call], _ at: ItemLink.Progress?, _ link: ItemLink) throws -> LinkOutcome {
    try requireServer(of: link)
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
    let answer: JSON
    do {
      answer = try send(call, link.values ?? [:], at)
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
    _ event: LinkEvent, _ calls: [Call], _ at: ItemLink.Progress?, _ step: LinkStep, _ link: ItemLink
  ) throws -> LinkOutcome {
    try requireServer(of: link)
    guard let at else { return .left("the manifest of \(manifest.id) has no link.\(event.rawValue)") }
    var values = link.values ?? [:]
    values["session.id"] = link.session
    values["link.token"] = link.token
    let pr = if case .pullRequest(let url) = step { url } else { link.lastPR }
    values["pr.url"] = pr.flatMap { SelfDriving.isAttachablePR($0) ? $0 : nil }
    // The check covers every call, so no list stops halfway over a value that never comes.
    for name in ["link.token", "pr.url"] where values[name] == nil && calls.contains(where: { $0.names(name) }) {
      return .left(
        name == "pr.url"
          ? "link.\(event.rawValue) needs the URL of a PR on github.com"
          : "link.\(event.rawValue) needs {link.token}, and the answer to the start had none")
    }
    let givesBack = event == .endWithoutPullRequest && at.done == 0
    if givesBack, let why = try changeSinceStart(link, unsure: at.unsure) { return .left(why) }
    _ = try send(calls[at.done], values, at)
    return at.done + 1 == calls.count ? .done() : .partly()
  }

  /// Throws unless the source may call the server that the link started on.
  private func requireServer(of link: ItemLink) throws {
    let url = manifest.server.url.absoluteString
    guard SelfDriving.sameEndpoint(link.server, url) else {
      throw APIError(
        "the item was started at \(link.server), and \(manifest.id) now uses \(url), so sbd sends nothing there")
    }
    // An update that the user hasn't approved doesn't decide that a step has no calls either.
    if !isApproved, let refusal { throw refusal }
  }

  /// Every tool call of a link goes through here. `body` makes the call with `ask`. The extension can change while an
  /// earlier call or the handshake runs, so `ask` checks right before the call that this source is still the current one.
  private func answer(
    _ tool: String, _ args: JSON, _ values: [String: String], _ body: (() throws -> JSON) throws -> JSON
  ) throws -> JSON {
    let args = try ExtensionManifest.arguments(args, values)
    return try connected { connection in
      try body {
        guard !isRetired else {
          throw APIError("\(manifest.id) was changed, turned off, or removed before sbd called \(tool)")
        }
        return try connection.answer(tool, args)
      }
    }
  }

  /// Runs the call and returns its answer. A refusal after a try whose result is unknown means that the earlier try
  /// worked, such as "already linked".
  private func send(_ call: Call, _ values: [String: String], _ at: ItemLink.Progress) throws -> JSON {
    try answer(call.tool, call.args, values) { ask in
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
        default: throw LinkUnknown(underlying: said)
        }
      }
    }
  }

  // MARK: Giving an item back

  /// It is nil for a manifest that gives no item back, and when sbd can't read the item. sbd then never gives the item
  /// back.
  func markAfterStart(_ link: ItemLink) -> String? {
    guard manifest.link?.calls[.endWithoutPullRequest] != nil else { return nil }
    do {
      try requireServer(of: link)
      return try mark(link)
    } catch {
      logLine("\(manifest.id): sbd can't read item \(link.itemId) after its start: \(error)")
      return nil
    }
  }

  private func mark(_ link: ItemLink) throws -> String? {
    guard let detail = manifest.detail else { return nil }
    let answer = try answer(detail.tool, detail.args, link.values ?? [:]) { try $0() }
    return manifest.mark(id: link.itemId, answer: answer)
  }

  /// Why sbd must not give the item back, or nil when it still reads as sbd's start left it. A give-back would undo
  /// what another person did to the item since.
  private func changeSinceStart(_ link: ItemLink, unsure: Bool) throws -> String? {
    guard link.took == true else { return "no call of the start took it" }
    guard let left = link.mark else { return "sbd doesn't know how it read after the start" }
    guard let now = try mark(link) else { return "sbd can't tell whether it changed since the start" }
    if now == left { return nil }
    return unsure
      ? "it reads differently, so sbd's earlier try may have run, or someone changed it"
      : "someone changed it since the start"
  }
}
