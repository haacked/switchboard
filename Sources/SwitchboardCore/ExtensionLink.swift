import Foundation

/// What happens to a session on an extension's item, in the order that a session can meet them.
public enum LinkEvent: String, Codable, Sendable, CaseIterable {
  case start, takeover, pullRequest, endWithPullRequest, endMerged, endWithoutPullRequest

  fileprivate var isAfterStart: Bool { self != .start && self != .takeover }

  /// When sbd makes the event's calls, for the person who approves them.
  var text: String {
    switch self {
    case .start: "a session starts on an item"
    case .takeover: "you take an item over from its holder"
    case .pullRequest: "a session's PR appears"
    case .endWithPullRequest: "a session with a PR ends or releases the item"
    case .endMerged: "a session with a merged PR ends or releases the item"
    case .endWithoutPullRequest:
      "a session without a PR that sbd saw ends or releases the item, or a start fails after it took the item"
    }
  }

  /// The placeholders that the event's calls can use. Each always has a value, except that a holder can lack a claim.
  fileprivate func placeholders(item: Set<String>, hasToken: Bool, hasClaim: Bool) -> Set<String> {
    let start = item.union(["session.name", "session.branch"])
    let token: Set = hasToken ? ["link.token"] : []
    return switch self {
    case .start: start
    case .takeover: hasClaim ? start.union(["holder.claim"]) : start
    case .pullRequest, .endWithPullRequest, .endMerged: start.union(["session.id", "pr.url"]).union(token)
    // It also runs when no session came of the start, so it has no session id.
    case .endWithoutPullRequest: start.union(token)
    }
  }
}

extension ExtensionManifest {
  public struct Call: Equatable, Sendable {
    public let tool: String
    public let args: JSON

    /// The names of the placeholders in the arguments, such as `pr.url`.
    public var placeholders: Set<String> { ManifestTemplate.placeholders(in: args) }

    /// Whether the arguments name the claim that the start made.
    public var namesClaim: Bool { placeholders.contains("link.token") }
  }

  /// The calls that tell the server about a session on an item.
  public struct Link: Equatable, Sendable {
    /// An event that the manifest leaves out has no entry.
    public let calls: [LinkEvent: [Call]]
    /// The place of `{link.token}` in the first answer of `start` or `takeover`, whichever ran.
    public let startToken: JSONPath?
    /// Whether the server refuses a call with the id of a claim that no longer holds the item. sbd then ends a claim
    /// by its id, and doesn't compare the item with how the start left it.
    public let isGuarded: Bool
    /// The texts of an error that say that the server ran no start, so no claim can land later.
    public let refusals: [String]

    /// `item` holds the placeholders that a call about one item can use.
    init(_ r: inout ManifestReader, item: Set<String>, holder: Detail.Holder?) throws {
      let hasClaim = holder?.claim != nil
      let startToken = try r.optionalPath("startToken")
      let isGuarded = try r.bool("guarded", default: false)
      let refusals = try r.optionalList("refusals", max: 10)?.map { entry in
        let text = try ManifestReader.text(entry.value, at: entry.place, max: 200)
        // A blank text can stand in every error, so sbd would forget a claim that it may have.
        guard !text.allSatisfy(\.isWhitespace) else { throw APIError("\(entry.place) holds only spaces") }
        return text
      }
      if refusals != nil, !isGuarded { throw APIError("\(r.name("refusals")) needs \(r.name("guarded"))") }
      var calls: [LinkEvent: [Call]] = [:]
      for event in LinkEvent.allCases {
        let known = event.placeholders(item: item, hasToken: startToken != nil, hasClaim: hasClaim)
        calls[event] = try r.optionalList(event.rawValue, max: 5)?.map { entry in
          try ManifestReader.read(entry.value, at: entry.place) { r in
            Call(tool: try r.text("tool"), args: try ExtensionManifest.args(&r, known))
          }
        }
      }
      guard !calls.isEmpty else { throw APIError("\(r.place) needs the calls of at least one event") }
      if calls[.start] == nil, calls[.takeover] == nil {
        if startToken != nil { throw APIError("\(r.name("startToken")) needs link.start or link.takeover") }
        if calls[.endWithoutPullRequest] != nil {
          throw APIError("\(r.name("endWithoutPullRequest")) needs link.start or link.takeover")
        }
      }
      // Without a holder, sbd can't see that another person took the item after the start.
      guard calls[.endWithoutPullRequest] == nil || holder != nil else {
        throw APIError("\(r.name("endWithoutPullRequest")) needs detail.holder")
      }
      self.calls = calls
      self.startToken = startToken
      self.isGuarded = isGuarded
      self.refusals = refusals ?? []
      if isGuarded { try requireGuard(r, holder) }
    }

    /// Throws unless sbd can tell its own claim from another one, and every later call names the claim. Without that,
    /// a call could change an item that someone else holds, or a claim could stay for good.
    private func requireGuard(_ r: ManifestReader, _ holder: Detail.Holder?) throws {
      let guarded = r.name("guarded")
      guard startToken != nil else { throw APIError("\(guarded) needs \(r.name("startToken"))") }
      guard let holder, holder.claim != nil else { throw APIError("\(guarded) needs detail.holder.claim") }
      guard !holder.ours.isEmpty else { throw APIError("\(guarded) needs detail.holder.ours") }
      guard holder.you != nil else { throw APIError("\(guarded) needs detail.holder.you") }
      guard calls[.start] != nil else { throw APIError("\(guarded) needs \(r.name("start"))") }
      if let call = calls[.takeover]?.first, !call.placeholders.contains("holder.claim") {
        throw APIError("\(guarded) needs {holder.claim} in \(r.name("takeover"))[0]")
      }
      for event in LinkEvent.allCases where event.isAfterStart {
        for (i, call) in (calls[event] ?? []).enumerated() where !call.namesClaim {
          throw APIError("\(guarded) needs {link.token} in \(r.name(event.rawValue))[\(i)]")
        }
      }
      for event in [LinkEvent.endWithoutPullRequest, .endWithPullRequest] where calls[event] == nil {
        throw APIError("\(guarded) needs \(r.name(event.rawValue)), or a claim could stay for good")
      }
    }
  }

  /// Whether an item that someone holds can be taken over. The calls of `link.start` name no claim that they replace, so
  /// a guarded link needs `link.takeover`.
  public var takesOver: Bool {
    guard detail?.holder != nil, let link else { return false }
    return link.calls[.takeover] != nil || (link.calls[.start] != nil && !link.isGuarded)
  }

  /// Where the values of the link's calls come from, or nil without a link.
  var linkSources: ExtensionPermissions.LinkSources? {
    guard let link else { return nil }
    var used = link.calls.values.joined().reduce(into: Set<String>()) {
      $0.formUnion($1.placeholders)
    }
    var values = ["list.rows": list.rows.text, "item.id": item.id.text]
    if item.idIgnoresCase { values["item.idIgnoresCase"] = "true" }
    if item.plainTitle { values["item.plainTitle"] = "true" }
    if used.contains("session.branch"), let branch = start.branch {
      values["start.branch"] = branch
      used.formUnion(ManifestTemplate.placeholders(in: branch))
    }
    // sbd makes the session's name from the title, and the branch too when the template gives none.
    if !used.isDisjoint(with: ["item.slug", "session.name", "session.branch"]) {
      values["item.title"] = item.title.text
    }
    if used.contains("item.url") { values["item.url"] = item.url?.text }
    if used.contains("item.repo") { values["item.repo"] = item.repo?.text }

    var checks: [String: String]?
    // A give-back always comes with a start or a takeover, so this covers its holder too.
    if link.calls[.start] != nil || link.calls[.takeover] != nil, let holder = detail?.holder {
      var read = ["detail.holder.name": holder.name.text]
      read["detail.holder.since"] = holder.since?.text
      read["detail.holder.when.path"] = holder.when?.path.text
      read["detail.holder.when.equals"] = holder.when?.equals
      read["detail.holder.claim"] = holder.claim?.text
      read["detail.holder.you.value"] = holder.you?.value.text
      read["detail.holder.you.equals"] = holder.you.map { "{setting.\($0.setting.key)}" }
      for (i, condition) in holder.ours.enumerated() {
        read["detail.holder.ours[\(i)].path"] = condition.path.text
        read["detail.holder.ours[\(i)].equals"] = condition.equals
      }
      if link.calls[.endWithoutPullRequest] != nil { read["item.status"] = item.status?.text }
      checks = read
    }
    return .init(values: values, checks: checks)
  }

  /// Whether the manifest says how sbd knows its own claim of an item.
  public var knowsOwnClaim: Bool { detail?.holder.map { $0.claim != nil && !$0.ours.isEmpty } ?? false }

  /// Whether the manifest says how sbd knows the user's claims.
  public var knowsYou: Bool { detail?.holder?.you != nil }

  /// Who holds the item in the answer of the detail tool or of a start, or nil when the answer doesn't say. Anything at
  /// the claim's path holds the item, whatever `holder.when` says, because sbd drops its record of a claim when the item
  /// is free. So the item counts as free only in an answer that names it and holds nothing unreadable at the places that
  /// decide. It is also nil for a manifest that doesn't say how sbd knows its own claim. `values` fills in the templates.
  public func claim(on id: String, in answer: JSON, values: [String: String] = [:]) -> ItemClaim? {
    guard let place = detail?.holder, let claim = place.claim, knowsOwnClaim, !namesAnother(than: id, in: answer),
      !claim.isHidden(in: answer)
    else { return nil }
    let isOurs: Bool? =
      if place.ours.contains(where: { !$0.path.isUnreadable(in: answer) && !$0.holds(in: answer) }) {
        false
      } else if meetsOurs(answer) {
        true
      } else {
        // A holder without a claim, such as a plain name, holds none of sbd's.
        hasClaim(answer) ? nil : false
      }
    let holder = hasClaim(answer) ? holding(in: answer, values) : holder(in: answer, values)
    guard let holder else {
      let paths = place.ours.map(\.path) + [claim] + (place.when.map { [$0.path] } ?? [])
      guard item.id.text(in: answer) != nil, !place.name.isUnreadable(in: answer, values),
        !paths.contains(where: { $0.isUnreadable(in: answer) })
      else { return nil }
      return .free
    }
    return .held(.init(holder: holder, isOurs: isOurs, isYou: place.you.flatMap { isYou($0, in: answer, values) }))
  }

  /// How the item reads in the detail tool's answer: its holder's name and `since`, its status, and with
  /// `holder.claim` the claim's id, as text. Two equal marks mean that nobody changed them. It is nil when the answer
  /// names another item, when it holds neither a holder nor a status, when it holds a holder without a name and without
  /// a claim's id, and when one of the values that the mark reads isn't text, a number, or a boolean. It is also nil
  /// for a holder whose name comes from a template, because two holders would then read alike. A status from a template
  /// doesn't count as one that the answer holds. `values` fills in the templates.
  public func mark(id: String, answer: JSON, values: [String: String] = [:]) -> String? {
    let read = [detail?.holder?.name, detail?.holder?.since, item.status].compactMap { $0 }
    var paths = [detail?.holder?.when?.path, detail?.holder?.claim, item.id].compactMap { $0 }
    let holder = holder(in: answer, values)
    // These conditions decide that no one holds the item only when the answer has neither a name nor a claim's id.
    if holder == nil { paths += detail?.holder?.ours.map(\.path) ?? [] }
    guard !namesAnother(than: id, in: answer), !paths.contains(where: { $0.isUnreadable(in: answer) }),
      !read.contains(where: { $0.isUnreadable(in: answer, values) })
    else { return nil }
    let claim = claimId(in: answer)
    let status = item.status?.find(in: answer, values)
    if holder != nil {
      let name = detail?.holder?.name.find(in: answer, values)
      guard name?.isTemplate != true, claim != nil || name?.text.isEmpty == false else { return nil }
    } else {
      guard let status, !status.isTemplate, !status.text.isEmpty else { return nil }
    }
    var parts = [holder?.name, holder?.since, status?.text]
    if detail?.holder?.claim != nil { parts.append(claim) }
    return JSON.array(parts.map { $0.map(JSON.string) ?? .null }).text
  }
}
