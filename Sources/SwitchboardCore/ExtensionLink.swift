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
    public let placeholders: Set<String>

    init(tool: String, args: JSON) {
      self.tool = tool
      self.args = args
      placeholders = ManifestTemplate.placeholders(in: args)
    }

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
        guard !text.isBlank else { throw APIError("\(entry.place) holds only spaces") }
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
      var read = holder.approved
      if link.calls[.endWithoutPullRequest] != nil { read["item.status"] = item.status?.text }
      checks = read
    }
    return .init(values: values, checks: checks)
  }
}
