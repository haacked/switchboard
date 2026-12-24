/// The set as a person reads it.
extension ExtensionPermissions {
  /// One value of the set. Two rows are equal when their values are, although the text can leave a difference out, such
  /// as a blank line in the prompt.
  enum Row: Equatable, Sendable {
    case server(String)
    case signIn(keyHeader: String?, browser: ExtensionManifest.Server.SignIn?)
    /// `takesOver` is true for a call that sbd also makes when the user takes an item over from its holder.
    case call(Call, takesOver: Bool)
    case sessionServer(signsIn: Bool)
    case startToken(String)
    /// An entry of `LinkSources`.
    case source(place: String, value: String)
    case prompt(String)

    var text: String {
      switch self {
      case .server(let url): url
      case .signIn(let keyHeader?, _): "an API key in the header \(keyHeader)"
      case .signIn(nil, nil): "none"
      case .signIn(nil, let signIn?):
        "in the browser" + (signIn.clientId.map { ", as the client \($0)" } ?? "")
          + (signIn.callbackPort.map { ", with the callback port \($0)" } ?? "")
      case .call(let call, let takesOver):
        "\(call.tool) \(call.args.text), when \(call.use.text)"
          + (takesOver ? ", or you take one over from its holder" : "")
      case .sessionServer(let signsIn):
        "each session that you start from it on this Mac gets this server, with every tool that it has"
          + (signsIn ? ", and signs in itself" : "")
      case .startToken(let path):
        "the value at \(path) in the first answer when an item is started or taken over"
      case .source(let place, let value): "\(place): \(value)"
      case .prompt(let prompt): prompt
      }
    }
  }

  struct Section: Equatable, Sendable {
    var title: String
    var rows: [Row]
    /// What stands after the title of a section without rows, or nil for the title alone.
    var empty: String?

    fileprivate var lines: [String] {
      switch rows.first {
      case nil: return [empty.map { "\(title): \($0)" } ?? "\(title):"]
      case .server, .signIn, .sessionServer, .startToken: return rows.map { "\(title): \($0.text)" }
      case .prompt(let prompt): return ["\(title):"] + prompt.split(separator: "\n").map { "  \($0)" }
      case .call, .source: return ["\(title):"] + rows.map { "  \($0.text)" }
      }
    }
  }

  /// The whole set. A part that the set doesn't have gives no section, except that a set without a sign-in or a write
  /// says so.
  var sections: [Section] {
    let hasTakeover = writes.contains { $0.use == .link(.takeover) }
    func calls(_ calls: [Call]) -> [Row] {
      calls.map { .call($0, takesOver: $0.use == .link(.start) && !hasTakeover) }
    }
    func places(_ sources: [String: String]) -> [Row] {
      sources.sorted { $0.key < $1.key }.map { .source(place: $0.key, value: $0.value) }
    }
    var sections = [
      Section(title: "server", rows: [.server(server)]),
      Section(title: "sign-in", rows: [.signIn(keyHeader: keyHeader, browser: signIn)]),
      Section(title: "tools that read", rows: calls(reads)),
      Section(title: "tools that write", rows: calls(writes), empty: "none"),
    ]
    if sessionServer == true {
      sections.append(Section(title: "sessions", rows: [.sessionServer(signsIn: signIn != nil)]))
    }
    if let startToken { sections.append(Section(title: "{link.token}", rows: [.startToken(startToken)])) }
    if let linkSources {
      sections.append(
        Section(title: "where the calls for a session get their values", rows: places(linkSources.values)))
      if let checks = linkSources.checks {
        sections.append(
          Section(title: "what sbd checks before it takes an item or gives it back", rows: places(checks)))
      }
    }
    if let prompt { sections.append(Section(title: "first message of a session", rows: [.prompt(prompt)])) }
    return sections
  }

  /// The set as lines of text for a person.
  public var lines: [String] { sections.flatMap(\.lines) }
}
