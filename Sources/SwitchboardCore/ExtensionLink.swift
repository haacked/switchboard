import Foundation

/// What happens to a session on an extension's item, in the order that a session can meet them.
public enum LinkEvent: String, Codable, Sendable, CaseIterable {
  case start, takeover, pullRequest, endWithPullRequest, endMerged, endWithoutPullRequest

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
  }

  /// The calls that tell the server about a session on an item.
  public struct Link: Equatable, Sendable {
    /// An event that the manifest leaves out has no entry.
    public let calls: [LinkEvent: [Call]]
    /// The place of `{link.token}` in the first answer of `start` or `takeover`, whichever ran.
    public let startToken: JSONPath?

    /// `item` holds the placeholders that a call about one item can use.
    init(_ r: inout ManifestReader, item: Set<String>, hasHolder: Bool, hasClaim: Bool) throws {
      let startToken = try r.optionalPath("startToken")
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
      guard calls[.endWithoutPullRequest] == nil || hasHolder else {
        throw APIError("\(r.name("endWithoutPullRequest")) needs detail.holder")
      }
      self.calls = calls
      self.startToken = startToken
    }
  }

  /// Whether an item that someone holds can be taken over.
  public var takesOver: Bool {
    detail?.holder != nil && (link?.calls[.takeover] ?? link?.calls[.start]) != nil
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
