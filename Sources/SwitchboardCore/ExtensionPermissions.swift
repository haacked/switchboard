import Foundation

/// What an extension can do. The user approves this set, and sbd calls the extension's server only while its manifest
/// gives the same one.
public struct ExtensionPermissions: Codable, Equatable, Sendable {
  /// When sbd calls a tool.
  public enum Use: Codable, Equatable, Sendable {
    case list(view: String)
    case detail
    case action(title: String, confirmed: Bool)
    case link(LinkEvent)

    var text: String {
      switch self {
      case .list(let view): "sbd lists \(view)"
      case .detail: "sbd shows an item"
      case .action(let title, let confirmed):
        // The quotes, with JSON's escapes, keep a title from reading like the words after it.
        "you choose \(JSON.string(title).text)\(confirmed ? " and confirm it" : "")"
      case .link(let event): event.text
      }
    }
  }

  public struct Call: Codable, Equatable, Sendable {
    public var use: Use
    public var tool: String
    /// The arguments as the manifest writes them. One tool can take a command as an argument, so its name alone
    /// doesn't say what it does.
    public var args: JSON
    /// What the item needs before sbd makes the call. nil when the manifest doesn't say.
    public var when: Condition?
    /// What sbd reads in the answer of an action. nil when the manifest doesn't say.
    public var result: Result?
  }

  /// A path in the detail tool's answer, and the text that has to be there.
  public struct Condition: Codable, Equatable, Sendable {
    public var path: String
    public var equals: String

    init(_ condition: ExtensionManifest.Condition) {
      path = condition.path.text
      equals = condition.equals
    }
  }

  /// The paths in the answer of an action.
  public struct Result: Codable, Equatable, Sendable {
    public var url: String
    public var problem: String?
  }

  /// Places in the manifest, such as `item.id`, each with the path, the text, or the JSON that the manifest has there.
  public struct LinkSources: Codable, Equatable, Sendable {
    /// What the link's calls are filled in from.
    public var values: [String: String]
    /// What decides whether sbd takes an item or gives it back. nil for a manifest without a holder, and for one whose
    /// link has no start or takeover.
    public var checks: [String: String]?
  }

  public var server: String
  /// The header that holds the API key, or nil for a server without one.
  public var keyHeader: String?
  public var reads: [Call]
  public var writes: [Call]
  /// The first message of a session that starts from the extension.
  public var prompt: String?
  /// The path of `{link.token}` in the answer of a start.
  public var startToken: String?
  /// nil without a link. sbd makes a link's calls without a click, so a value from another place needs a new approval.
  public var linkSources: LinkSources?
  /// nil for a server without a sign-in in the browser. An empty value still tells the auth `oauth` from `none`.
  public var signIn: ExtensionManifest.Server.SignIn?
  /// true when a session gets the server, else nil. A false would change the hash of every stored approval.
  public var sessionServer: Bool?
  /// nil when sbd gives its own name.
  public var clientName: String?
  /// The headers of every request, as the manifest writes them. nil without one.
  public var headers: [String: String]?
  /// The headers that only a read has besides `headers`. nil without one.
  public var readHeaders: [String: String]?
  /// The tool that runs the tools of `reads` and `writes`, or nil when sbd calls them itself.
  public var command: ExtensionManifest.Requests.Command?
  /// The value of each setting that has one while the user sets none, by the setting's key. nil without one.
  public var defaults: [String: String]?
  /// false when a session on a remote host can't read the items, else nil.
  public var hostsMayRead: Bool?
  /// What an item needs before a session starts on it. nil when the manifest doesn't say.
  public var startWhen: Condition?
  /// What the first message of every session says, whatever preset it has. nil without one.
  public var startNote: String?
  /// true when the server refuses a call with the id of a claim that no longer holds the item, else nil. sbd then ends a
  /// claim without a look at who changed the item, and also while the extension is off.
  public var guarded: Bool?
  /// The texts of an error after which sbd forgets a start of a guarded link. nil without one.
  public var refusals: [String]?
  /// An item's link and its repository, by the place in the manifest, each when the manifest writes a part of it. nil when
  /// only the answer gives them. It leaves out a place that `linkSources` holds.
  public var itemTexts: [String: String]?

  /// The SHA-256 of the set, as 64 hex digits. The set holds only what the manifest says, because a change in sbd's own
  /// words would ask every user for the approval again.
  public var hash: String {
    // `JSONCoding.encoder` sorts keys, so one set always gives one hash.
    sha256Hex((try? JSONCoding.encoder.encode(self)) ?? Data())
  }
}

extension ExtensionManifest {
  public var permissions: ExtensionPermissions {
    var reads = list.views.map { view in
      var args = view.args
      if let paging = list.paging {
        args[paging.offset] = "(offset)"
        args[paging.limit] = "(page size)"
      }
      return ExtensionPermissions.Call(use: .list(view: view.id), tool: list.tool, args: .object(args))
    }
    if let detail { reads.append(.init(use: .detail, tool: detail.tool, args: detail.args)) }
    let links = LinkEvent.allCases.flatMap { event in
      (link?.calls[event] ?? []).map {
        ExtensionPermissions.Call(use: .link(event), tool: $0.tool, args: $0.args)
      }
    }
    let defaults = settings.reduce(into: [:]) { $0[$1.key] = $1.defaultValue }
    let itemTexts = ["item.url": item.url, "item.repo": item.repo]
      .compactMapValues { $0?.hasTemplate == true ? $0?.text : nil }
      .filter { linkSources?.values[$0.key] == nil }
    return ExtensionPermissions(
      server: server.url.absoluteString, keyHeader: server.apiKey?.header, reads: reads,
      writes: actions.map {
        .init(
          use: .action(title: $0.title, confirmed: $0.confirm != nil), tool: $0.tool, args: $0.args,
          when: $0.when.map(ExtensionPermissions.Condition.init),
          result: $0.result.map { .init(url: $0.url.text, problem: $0.problem?.text) })
      } + links,
      prompt: start.prompt, startToken: link?.startToken?.text, linkSources: linkSources, signIn: server.oauth,
      sessionServer: sessionMcp ? true : nil, clientName: requests.clientName,
      headers: requests.headers.nilIfEmpty,
      readHeaders: requests.readHeaders.nilIfEmpty, command: requests.command,
      defaults: defaults.nilIfEmpty, hostsMayRead: hostsMayRead ? nil : false,
      startWhen: start.when.map(ExtensionPermissions.Condition.init), startNote: start.note,
      guarded: link?.isGuarded == true ? true : nil, refusals: link?.refusals.nilIfEmpty,
      itemTexts: itemTexts.nilIfEmpty)
  }
}
