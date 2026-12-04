import Foundation
import SwitchboardCore

/// A client for the PostHog REST API at `appURL`, which setup reads the key's facts, projects, and members from. Every
/// request of one client shares one `PostHogHTTP` deadline. It builds every URL from `appURL`, a fixed path, and
/// numeric paging values. It never follows a `next` link, so the key goes to no other host.
struct PostHogRESTClient {
  static let pageSize = 200
  static let maxPages = 20

  let appURL: URL
  let http: PostHogHTTP

  init(
    appURL: URL, key: String,
    transport: @escaping PostHogHTTP.Transport = PostHogHTTP.live, deadline: TimeInterval = 30
  ) {
    self.appURL = appURL
    http = PostHogHTTP(key: key, transport: transport, deadline: deadline)
  }

  /// What PostHog says about the key. This request needs no scope. An answer without a list of scopes doesn't show
  /// that PostHog knows the key, so it throws.
  func currentKey() throws -> PostHogKeyFacts {
    let value = try get("/api/personal_api_keys/@current/")
    guard value["scopes"]?.strings != nil else {
      throw SelfDrivingError(code: .other, message: "PostHog's answer about the key has no list of scopes")
    }
    return PostHogKeyFacts(posthog: value)
  }

  /// The organization's projects, and whether the list stopped at the page limit.
  func projects(organization: String) throws -> (rows: [PostHogProject], cut: Bool) {
    let (rows, cut) = try pages("/api/organizations/\(try Self.organizationPath(organization))/projects/")
    return (rows.compactMap(PostHogREST.project), cut)
  }

  /// The projects with these ids, one request each, and whether the list stopped at `maxPages` ids. An id that PostHog
  /// doesn't return as a project, such as a deleted project, is left out. The call throws only when every request fails.
  func projects(ids: [Int]) throws -> (rows: [PostHogProject], cut: Bool) {
    let read = ids.prefix(Self.maxPages)
    var rows: [PostHogProject] = []
    var firstError: Error?
    for id in read {
      do {
        if let project = PostHogREST.project(try get("/api/projects/\(id)/")) { rows.append(project) }
      } catch {
        firstError = firstError ?? error
      }
    }
    if rows.isEmpty, let firstError { throw firstError }
    return (rows, ids.count > read.count)
  }

  /// The organization's members, and whether the list stopped at the page limit.
  func members(organization: String, owner: String?) throws -> (rows: [PostHogMember], cut: Bool) {
    let (rows, cut) = try pages("/api/organizations/\(try Self.organizationPath(organization))/members/")
    return (rows.compactMap { PostHogREST.member($0, owner: owner) }, cut)
  }

  /// The members of the key's organization, or nil when the key is limited to projects or PostHog names no
  /// organization that the key can read.
  func members(of facts: PostHogKeyFacts) throws -> (rows: [PostHogMember], cut: Bool)? {
    // PostHog refuses organization routes to a key that is limited to projects.
    guard facts.scopedTeams.isEmpty, let found = facts.organization else { return nil }
    return try members(organization: try Self.organizationPath(found), owner: facts.userDistinctId)
  }

  /// The uuid of the key's owner among the organization's members, or nil when PostHog lists no members for the key
  /// or doesn't list the owner.
  func keyOwnerUUID() throws -> String? {
    try members(of: try currentKey())?.rows.first(where: \.isKeyOwner)?.uuid
  }

  /// The organization id, which goes into a path only when it is a UUID.
  static func organizationPath(_ id: String) throws -> String {
    guard UUID(uuidString: id) != nil else {
      throw SelfDrivingError(code: .other, message: "PostHog sent an organization id that isn't a UUID")
    }
    return id.lowercased()
  }

  private func pages(_ path: String) throws -> (rows: [JSON], cut: Bool) {
    var rows: [JSON] = []
    for page in 0..<Self.maxPages {
      let (found, more) = try PostHogREST.page(
        try get(path, query: ["limit": Self.pageSize, "offset": page * Self.pageSize]))
      rows += found
      if !more { return (rows, false) }
    }
    return (rows, true)
  }

  private func get(_ path: String, query: [String: Int] = [:]) throws -> JSON {
    var parts = URLComponents()
    parts.scheme = appURL.scheme
    parts.host = appURL.host
    parts.port = appURL.port
    parts.path = appURL.path.trimmingSuffix("/") + path
    if !query.isEmpty {
      parts.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0, value: "\($1)") }
    }
    guard let url = parts.url else {
      throw SelfDrivingError(code: .other, message: "sbd couldn't build a PostHog URL for \(path)")
    }
    var request = URLRequest(url: url)
    request.setValue("Bearer \(http.key)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (status, _, body) = try http.send(request)
    guard status == 200 else {
      var error = PostHogREST.classify(status: status, body: body, host: appURL.host ?? appURL.absoluteString)
      error.message = PostHogMCP.redact(error.message, key: http.key)
      error.scopes = error.scopes.map { PostHogMCP.redact($0, key: http.key) }
      throw error
    }
    guard let value = JSON.parse(body) else {
      throw SelfDrivingError(
        code: .other, message: "PostHog's answer to \(path) isn't JSON: \(oneLine(body, max: 300))")
    }
    return redacted(value)
  }

  /// The value without the key in any string. `PostHogHTTP` redacts the raw body, but a JSON escape can spell the key
  /// in a way that only decoding shows.
  private func redacted(_ value: JSON) -> JSON {
    switch value {
    case .string(let s): .string(PostHogMCP.redact(s, key: http.key))
    case .array(let a): .array(a.map(redacted))
    case .object(let o): .object(o.mapValues(redacted))
    case .null, .bool, .number: value
    }
  }
}

extension String {
  fileprivate func trimmingSuffix(_ suffix: String) -> String {
    var s = self
    while s.hasSuffix(suffix) { s.removeLast(suffix.count) }
    return s
  }
}
