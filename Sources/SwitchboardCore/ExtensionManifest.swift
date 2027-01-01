import Foundation

/// An extension: a JSON file that maps the tools of one MCP server to a source of work items. sbd calls only the tools
/// that it names, and only on its server.
public struct ExtensionManifest: Equatable, Sendable {
  public static let maxBytes = 64 * 1024
  /// The ids that Switchboard's own views use or will use.
  static let reservedIds: Set<String> = ["issues", "selfdriving"]

  public struct Server: Equatable, Sendable {
    public struct APIKey: Equatable, Sendable {
      public let header: String
      /// What goes before the key in the header's value, such as `Bearer ` with its space.
      public let prefix: String
      /// The key of the manifest's one secret setting.
      public let setting: String
    }

    /// A sign-in in the browser. Both values are nil when the manifest names no client.
    public struct SignIn: Codable, Equatable, Sendable {
      public let clientId: String?
      /// The port of the redirect URI, for a server that matches it exactly.
      public let callbackPort: Int?
    }

    public let url: URL
    /// nil unless the auth is `apiKey`.
    public let apiKey: APIKey?
    /// nil unless the auth is `oauth`.
    public let oauth: SignIn?

    /// The URL's scheme, host, and port, in characters that a Keychain account can hold.
    public var origin: String {
      let scheme = url.scheme ?? ""
      return "\(scheme):\(url.host ?? ""):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }
  }

  /// What sbd adds to its MCP requests. It isn't part of `Server`, because another `Server` ends the browser sign-in.
  public struct Requests: Equatable, Sendable {
    /// The tool that runs every tool that the manifest names, for a server that lists only this one.
    public struct Command: Codable, Equatable, Sendable {
      public let tool: String
      /// The one argument of `tool`.
      public let argument: String
      public let prefix: String?

      /// The arguments of the call of `tool` that runs `inner`. The command is one line.
      public func arguments(running inner: String, _ args: JSON) -> JSON {
        var json = args.text
        // JSON leaves these line breaks as they are. They stand only inside strings, where the escape means the same.
        for (character, escape) in [("\u{85}", "\\u0085"), ("\u{2028}", "\\u2028"), ("\u{2029}", "\\u2029")] {
          json = json.replacingOccurrences(of: character, with: escape, options: .literal)
        }
        return [argument: .string([prefix, inner, json].compactMap { $0 }.joined(separator: " "))]
      }
    }

    /// nil when the manifest names none. sbd then gives its own.
    public let clientName: String?
    /// The headers of every request, each with a template over settings.
    public let headers: [String: String]
    /// The headers that only the requests of a read have besides `headers`.
    public let readHeaders: [String: String]
    public let command: Command?
  }

  public struct Setting: Equatable, Sendable {
    public let key: String
    public let label: String
    public let secret: Bool
    public let optional: Bool
    /// What counts as the value while the user set none. nil for a secret.
    public let defaultValue: String?

    /// Whether the text can be the value of a setting that isn't secret. A list of ids makes a long one.
    public static func takes(_ value: String) -> Bool { WorkItems.isPlainLine(value, max: 2_000) }

    public static let valueRule = "1 to 2,000 characters on one line, without a space at either end"
  }

  public struct Paging: Equatable, Sendable {
    public let offset: String
    public let limit: String
    public let pageSize: Int
  }

  public struct View: Equatable, Sendable {
    public let id: String
    public let title: String
    /// The list's args with the view's own args over them.
    public let args: [String: JSON]
    /// The optional settings that the view reads.
    public let needs: [String]
  }

  public struct List: Equatable, Sendable {
    /// The places of the rows, and how the manifest writes them. The first place that holds a list counts.
    struct Rows: Equatable, Sendable {
      let paths: [JSONPath]
      let text: String
    }

    public let tool: String
    let rows: Rows
    public let total: JSONPath?
    public let paging: Paging?
    public let pollSeconds: Int
    /// The first view is the default.
    public let views: [View]
  }

  struct Item: Equatable, Sendable {
    struct Badge: Equatable, Sendable {
      let value: TextValue
      let tones: [String: WorkItem.Badge.Tone]
    }
    struct Rank: Equatable, Sendable {
      let value: TextValue
      let order: [String]
    }
    struct Section: Equatable, Sendable {
      let value: TextValue
      let titles: [String: String]
    }

    let id: JSONPath
    /// Whether an id is 1 to 64 hex digits and hyphens.
    let hasHexId: Bool
    let idIgnoresCase: Bool
    let title: TextValue
    /// Whether sbd names a session after the title without its conventional-commit prefix.
    let plainTitle: Bool
    let url: TextValue?
    let repo: TextValue?
    let status: TextValue?
    let createdAt: TextValue?
    let updatedAt: TextValue?
    let newestFirst: Bool
    let caption: [TextValue]
    let badges: [Badge]
    let rank: Rank?
    let section: Section?
  }

  /// The text that a place in the detail tool's answer has to hold.
  struct Condition: Equatable, Sendable {
    let path: JSONPath
    let equals: String

    func holds(in answer: JSON) -> Bool { path.text(in: answer) == equals }
  }

  public struct Detail: Equatable, Sendable {
    struct Field: Equatable, Sendable {
      let label: String
      let value: TextValue
    }
    struct Holder: Equatable, Sendable {
      /// The holder's id in the answer, and the setting that holds the user's own.
      struct You: Equatable, Sendable {
        let value: TextValue
        let setting: Setting
      }

      let name: TextValue
      let since: TextValue?
      /// Without it, any name that the answer holds is a holder.
      let when: Condition?
      /// The place of the claim's id. A claim counts as a holder without a name too.
      let claim: JSONPath?
      let you: You?
      /// All of them hold for a claim that sbd made. Empty when the manifest doesn't say.
      let ours: [Condition]
    }

    public let tool: String
    public let args: JSON
    let body: TextValue?
    let fields: [Field]
    let holder: Holder?
  }

  public struct Action: Equatable, Sendable {
    /// The places in the action's answer of what it started, and of why that doesn't work.
    struct Result: Equatable, Sendable {
      let url: JSONPath
      let problem: JSONPath?
    }

    public let id: String
    public let title: String
    public let confirm: String?
    public let tool: String
    public let args: JSON
    /// What the item needs before the action runs.
    let when: Condition?
    let result: Result?

    public var hasCondition: Bool { when != nil }
    public var hasResult: Bool { result != nil }
  }

  /// What the manifest says about a session that starts from an item.
  struct Start: Equatable, Sendable {
    var branch: String?
    var prompt: String?
    /// What the item needs before a session starts on it. A takeover doesn't need it.
    var when: Condition?
    /// What every first message says, whatever preset it has.
    var note: String?
  }

  public let id: String
  public let name: String
  public let version: String
  public let description: String
  /// The name of an SF Symbol. The app draws its own for a name that it doesn't have.
  public let icon: String
  public let server: Server
  public let requests: Requests
  public let settings: [Setting]
  public let list: List
  let item: Item
  public let detail: Detail?
  let start: Start
  public let actions: [Action]
  /// Whether a session that starts from an item gets the server too.
  public let sessionMcp: Bool
  /// Whether a session on a remote host can read the items.
  public let hostsMayRead: Bool
  /// nil for an extension whose server hears nothing about sessions.
  public let link: Link?
  /// The file as written.
  public let text: String

  /// Reads a manifest of schema 1. Every error names the place in the file. `allowLoopback` is
  /// `extensions.allowLoopback` of config.json.
  public init(text: String, allowLoopback: Bool = false) throws {
    var r = try ManifestReader(file: text, "the manifest", maxBytes: Self.maxBytes)
    id = try r.extensionId()
    name = try r.text("name", max: 60)
    version = try r.text("version", max: 40)
    description = try r.optionalText("description", max: 500) ?? ""
    icon = try r.optionalText("icon", max: 100) ?? "puzzlepiece.extension"

    let settings = try r.list("settings", max: 20).map { try Self.setting($0.value, at: $0.place) }
    try Self.requireDistinct(settings.map(\.key), at: "settings", "key")
    self.settings = settings
    let known = Known(settings)
    let (server, requests) = try ManifestReader.read(try r.require("server"), at: "server") { r in
      let server = try Self.server(&r, allowLoopback: allowLoopback)
      return (server, try Self.requests(&r, server, known))
    }
    self.server = server
    self.requests = requests
    let secrets = settings.filter(\.secret).map(\.key)
    if let key = server.apiKey?.setting {
      guard secrets == [key] else {
        throw APIError("server.apiKey.setting is \(key), so settings needs \(key) as its one secret setting")
      }
    } else if let key = secrets.first {
      throw APIError("settings has the secret setting \(key), which only the auth apiKey uses")
    }
    sessionMcp = try r.bool("sessionMcp", default: false)
    if sessionMcp, server.apiKey != nil {
      throw APIError("sessionMcp can't be true with the auth apiKey, because sbd never gives a session its API key")
    }

    hostsMayRead = try r.bool("hostsMayRead", default: true)

    list = try ManifestReader.read(try r.require("list"), at: "list") { try Self.list(&$0, known) }
    item = try ManifestReader.read(try r.require("item"), at: "item") { try Self.item(&$0, known) }
    detail = try r.object("detail") { try Self.detail(&$0, known, settings) }
    start = try r.object("start") { try Self.start(&$0, known) } ?? Start()
    actions = try r.list("actions", max: 20).map { entry in
      try ManifestReader.read(entry.value, at: entry.place) { r in
        Action(
          id: try Self.id(&r), title: try r.text("title", max: 60), confirm: try r.optionalText("confirm", max: 500),
          tool: try r.text("tool"), args: try Self.args(&r, known.forItem), when: try r.object("when", Self.condition),
          result: try r.object("result") {
            Action.Result(url: try $0.path("url"), problem: try $0.optionalPath("problem"))
          })
      }
    }
    try Self.requireDistinct(actions.map(\.id), at: "actions", "id")
    if detail == nil {
      let conditions =
        [("start.when", start.when)] + actions.enumerated().map { ("actions[\($0.offset)].when", $0.element.when) }
      if let place = conditions.first(where: { $0.1 != nil })?.0 {
        throw APIError("\(place) needs detail, because sbd reads the item's state with that tool")
      }
    }
    let holder = detail?.holder
    link = try r.object("link") { try Link(&$0, item: known.forItem, holder: holder) }
    try r.finish()
    self.text = text
    if requests.command != nil { try requireToolsForCommand() }
  }

  /// Why `id` can't name an extension, or nil. The id names the extension's folder, its Keychain item, and the branches
  /// of its sessions. It starts with a letter, because `Issues.branchNumber` reads a number at the start of a
  /// branch's last part as an issue.
  public static func idProblem(_ id: String) -> String? {
    if reservedIds.contains(id) { return "\(id) is the id of a built-in view" }
    let label = "[a-z0-9]([a-z0-9-]*[a-z0-9])?"
    // `\z` and not `$`, which also matches before a last line break.
    guard id.utf8.count <= 64,
      id.range(of: "\\A(?=[a-z])\(label)(\\.\(label))+\\z", options: .regularExpression) != nil
    else {
      return
        "\(id) isn't an extension's id, which has at most 64 lowercase letters, digits, dots, and hyphens, starts with a letter, and has at least one dot, such as acme.tickets"
    }
    return nil
  }

  /// The error on one line, without the characters that a person can't see. An error about a manifest or a marketplace
  /// holds parts of the file as the file spells them.
  public static func plainError(_ error: any Error) -> String {
    var plain = WorkItems.cleanedError("\(error)")
    plain.unicodeScalars.removeAll { ManifestReader.hidesCharacters(String($0)) }
    return plain
  }

  // MARK: Reading

  /// The placeholders that a template can use.
  private struct Known {
    static let item: Set<String> = ["item.id", "item.shortId", "item.slug", "item.url", "item.repo"]
    /// The settings that every source has a value for: the ones with a default too.
    let required: Set<String>
    /// The settings that a source can lack.
    let optional: Set<String>
    var settings: Set<String> { required.union(optional) }
    /// What the template of a text value can use.
    var forText: Set<String> { settings.union(["item.id"]) }
    /// What a call about one item can use.
    var forItem: Set<String> { required.union(Self.item) }

    init(_ settings: [Setting]) {
      let plain = settings.filter { !$0.secret }
      let always = plain.filter { !$0.optional || $0.defaultValue != nil }
      required = Set(always.map { "setting.\($0.key)" })
      optional = Set(plain.map { "setting.\($0.key)" }).subtracting(required)
    }
  }

  private static func requireDistinct(_ ids: [String], at place: String, _ key: String) throws {
    var seen: Set<String> = []
    if let twice = ids.first(where: { !seen.insert($0).inserted }) {
      throw APIError("\(place) has two entries with the \(key) \(twice)")
    }
  }

  private static func id(_ r: inout ManifestReader) throws -> String {
    let id = try r.text("id")
    guard WorkItems.validId(id) else { throw APIError("\(r.name("id")) can't have a space at either end") }
    return id
  }

  static func args(_ r: inout ManifestReader, _ known: Set<String>) throws -> JSON {
    let place = r.name("args")
    let args = r.take("args") ?? [:]
    guard args.object != nil else { throw APIError("\(place) isn't an object") }
    try ManifestTemplate.check(args, known: known, at: place)
    return args
  }

  private static func setting(_ json: JSON, at place: String) throws -> Setting {
    try ManifestReader.read(json, at: place) { r in
      let key = try r.text("key", max: 40)
      guard key.wholeMatch(of: #/[A-Za-z][A-Za-z0-9_]*/#) != nil else {
        throw APIError("\(r.name("key")) \(key) isn't a letter, then letters, digits, or _")
      }
      let label = try r.text("label", max: 60)
      let type = try r.text("type")
      guard ["string", "secret"].contains(type) else {
        throw APIError("\(r.name("type")) \(type) isn't string or secret")
      }
      let optional = try r.bool("optional", default: false)
      let value = try r.optionalText("default", max: 2_000)
      if let value {
        guard type != "secret" else { throw APIError("\(r.name("default")) can't be there for a secret setting") }
        guard Setting.takes(value) else { throw APIError("\(r.name("default")) needs \(Setting.valueRule)") }
      }
      return Setting(key: key, label: label, secret: type == "secret", optional: optional, defaultValue: value)
    }
  }

  /// The headers that HTTP or MCP owns.
  private static let ownedHeaders: Set<String> = [
    "accept", "connection", "content-length", "content-type", "host", "mcp-protocol-version", "mcp-session-id",
    "transfer-encoding",
  ]

  /// The characters that a client id can hold. None of them can start a `${VAR}`, which Claude Code expands.
  private static let clientIdBytes = Set(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~:/@+=-".utf8)

  private static func signIn(_ r: inout ManifestReader) throws -> Server.SignIn {
    let clientId = try r.optionalText("clientId")
    guard clientId?.utf8.allSatisfy(clientIdBytes.contains) != false else {
      throw APIError("server.oauth.clientId can hold only letters, digits, and ._~:/@+=-")
    }
    let port = try r.optionalInt("callbackPort", in: 1_024...65_535)
    if port != nil, clientId == nil { throw APIError("server.oauth.callbackPort needs server.oauth.clientId") }
    return Server.SignIn(clientId: clientId, callbackPort: port)
  }

  private static func server(_ r: inout ManifestReader, allowLoopback: Bool) throws -> Server {
    let transport = try r.text("transport")
    guard transport == "http" else {
      throw APIError("server.transport \(transport) isn't \(transport == "stdio" ? "supported yet" : "http")")
    }
    let url = try MCPOAuth.url(try r.text("url", max: 2_000), allowLoopback: allowLoopback, at: "server.url")
    let auth = try r.text("auth")
    let key = try r.object("apiKey") { r in
      let header = try r.text("header", max: 100)
      guard isHeaderName(header), !ownedHeaders.contains(header.lowercased()) else {
        throw APIError("server.apiKey.header can't be \(header)")
      }
      let prefix = try r.optionalText("prefix", max: 40) ?? ""
      guard isPrintableASCII(prefix) else {
        throw APIError("server.apiKey.prefix holds a character that isn't ASCII")
      }
      return Server.APIKey(header: header, prefix: prefix, setting: try r.text("setting"))
    }
    let signIn = try r.object("oauth", signIn)
    switch auth {
    case "none", "apiKey", "oauth": break
    default: throw APIError("server.auth \(auth) isn't none, apiKey, or oauth")
    }
    if key != nil, auth != "apiKey" { throw APIError("server.apiKey needs the auth apiKey") }
    if key == nil, auth == "apiKey" { throw APIError("server.apiKey is missing") }
    if signIn != nil, auth != "oauth" { throw APIError("server.oauth needs the auth oauth") }
    return Server(
      url: url, apiKey: key, oauth: auth == "oauth" ? signIn ?? .init(clientId: nil, callbackPort: nil) : nil)
  }

  private static func requests(_ r: inout ManifestReader, _ server: Server, _ known: Known) throws -> Requests {
    // The headers that a set can't have, in lowercase, each with the reason.
    var taken = Dictionary(uniqueKeysWithValues: ownedHeaders.map { ($0, "HTTP or MCP sets it") })
    if let key = server.apiKey { taken[key.header.lowercased()] = "server.apiKey sets it" }
    if server.oauth != nil { taken["authorization"] = "the sign-in sets it" }
    return Requests(
      clientName: try r.optionalText("clientName", max: 60),
      headers: try headers(&r, "headers", known, &taken), readHeaders: try headers(&r, "readHeaders", known, &taken),
      command: try r.object("command") { r in
        Requests.Command(
          tool: try r.text("tool"), argument: try r.text("argument"), prefix: try r.optionalText("prefix"))
      })
  }

  /// The headers of one set. It adds them to `taken`, because a read sends both sets.
  private static func headers(
    _ r: inout ManifestReader, _ key: String, _ known: Known, _ taken: inout [String: String]
  ) throws -> [String: String] {
    let place = r.name(key)
    let headers = try texts(&r, key, max: 500)
    guard headers.count <= 10 else { throw APIError("\(place) holds more than 10 headers") }
    for (name, value) in headers.sorted(by: { $0.key < $1.key }) {
      guard isHeaderName(name) else {
        throw APIError("\(place) has the header \(name), whose name isn't 1 to 100 letters, digits, _, or -")
      }
      if let why = taken.updateValue("\(place) has \(name)", forKey: name.lowercased()) {
        throw APIError("\(place) can't have the header \(name), because \(why)")
      }
      guard isPrintableASCII(value) else {
        throw APIError("\(place).\(name) holds a character that isn't printable ASCII")
      }
      try ManifestTemplate.check(value, known: known.settings, at: "\(place).\(name)")
    }
    return headers
  }

  /// These look at bytes, because a regex or a `Character` takes a letter such as the Kelvin sign for a K.
  private static let nameBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-".utf8)

  private static func isHeaderName(_ text: String) -> Bool {
    (1...100).contains(text.utf8.count) && text.utf8.allSatisfy(nameBytes.contains)
  }

  private static func isPrintableASCII(_ text: String) -> Bool {
    text.utf8.allSatisfy { (0x20...0x7E).contains($0) }
  }

  /// Another character, such as a space, could end the tool's name inside the command.
  private func requireToolsForCommand() throws {
    var tools = [("list.tool", list.tool)]
    if let detail { tools.append(("detail.tool", detail.tool)) }
    tools += actions.enumerated().map { ("actions[\($0.offset)].tool", $0.element.tool) }
    for event in LinkEvent.allCases {
      tools += (link?.calls[event] ?? []).enumerated().map {
        ("link.\(event.rawValue)[\($0.offset)].tool", $0.element.tool)
      }
    }
    let allowed = Self.nameBytes.union(".".utf8)
    for (place, tool) in tools where !tool.utf8.allSatisfy(allowed.contains) {
      throw APIError("\(place) \(tool) can hold only letters, digits, _, -, and . with server.command")
    }
  }

  private static func list(_ r: inout ManifestReader, _ known: Known) throws -> List {
    let tool = try r.text("tool")
    let shared = try args(&r, known.settings).object ?? [:]
    let paging = try r.object("paging") { r in
      let paging = Paging(
        offset: try r.text("offset"), limit: try r.text("limit"),
        pageSize: try r.int("pageSize", in: 1...WorkItems.maxItems))
      guard paging.offset != paging.limit else { throw APIError("list.paging names one argument twice") }
      return paging
    }
    let views = try r.list("views", max: 10).map { entry in
      try ManifestReader.read(entry.value, at: entry.place) { r in
        let needs = try r.list("needs", max: 20).map { try ManifestReader.text($0.value, at: $0.place, max: 40) }
        if let key = needs.first(where: { !known.settings.contains("setting.\($0)") }) {
          throw APIError("\(r.name("needs")) names \(key), which isn't a string setting")
        }
        let usable = known.required.union(needs.map { "setting.\($0)" })
        let own = try args(&r, usable).object ?? [:]
        let all = shared.merging(own) { $1 }
        try ManifestTemplate.check(.object(all), known: usable, at: "list.args")
        return View(id: try id(&r), title: try r.text("title", max: 60), args: all, needs: needs)
      }
    }
    guard !views.isEmpty else { throw APIError("list.views needs at least one view") }
    try requireDistinct(views.map(\.id), at: "list.views", "id")
    return List(
      tool: tool, rows: try rows(&r), total: try r.optionalPath("total"), paging: paging,
      pollSeconds: try r.int("pollSeconds", in: 60...86_400, default: 600), views: views)
  }

  private static func rows(_ r: inout ManifestReader) throws -> List.Rows {
    let place = r.name("rows")
    let given = try r.require("rows")
    guard let list = given.array else {
      let path = try ManifestReader.path(given, at: place)
      return List.Rows(paths: [path], text: path.text)
    }
    guard (1...10).contains(list.count) else { throw APIError("\(place) needs 1 to 10 paths") }
    let paths = try list.enumerated().map { try ManifestReader.path($0.element, at: "\(place)[\($0.offset)]") }
    return List.Rows(paths: paths, text: JSON.array(paths.map { .string($0.text) }).text)
  }

  private static func item(_ r: inout ManifestReader, _ settings: Known) throws -> Item {
    let known = settings.forText
    let pattern = try r.optionalText("idPattern")
    guard pattern == nil || pattern == "hex" else { throw APIError("item.idPattern \(pattern ?? "") isn't hex") }
    let createdAt = try r.optionalTextValue("createdAt", known: known)
    let newestFirst = try r.bool("newestFirst", default: false)
    if newestFirst, createdAt == nil { throw APIError("item.newestFirst needs item.createdAt") }
    return Item(
      id: try r.path("id"), hasHexId: pattern != nil, idIgnoresCase: try r.bool("idIgnoresCase", default: false),
      title: try r.textValue("title", known: known), plainTitle: try r.bool("plainTitle", default: false),
      url: try r.optionalTextValue("url", known: known, isURL: true),
      repo: try r.optionalTextValue("repo", known: known),
      status: try r.optionalTextValue("status", known: known), createdAt: createdAt,
      updatedAt: try r.optionalTextValue("updatedAt", known: known), newestFirst: newestFirst,
      caption: try r.list("caption", max: 10).map { try TextValue($0.value, at: $0.place, known: known) },
      badges: try r.list("badges", max: 10).map { entry in
        try ManifestReader.read(entry.value, at: entry.place) { r in
          let tones = try texts(&r, "tones").map { value, tone in
            guard let tone = WorkItem.Badge.Tone(rawValue: tone) else {
              throw APIError("\(r.name("tones")) names the tone \(tone), which Switchboard doesn't have")
            }
            return (value, tone)
          }
          return Item.Badge(
            value: try r.textValue("value", known: known), tones: Dictionary(uniqueKeysWithValues: tones))
        }
      },
      rank: try r.object("rank") { r in
        let order = try r.list("order", max: 100).map { try ManifestReader.text($0.value, at: $0.place, max: 200) }
        guard !order.isEmpty else { throw APIError("item.rank.order needs at least one value") }
        return Item.Rank(value: try r.textValue("value", known: known), order: order)
      },
      section: try r.object("section") { r in
        Item.Section(value: try r.textValue("value", known: known), titles: try texts(&r, "titles"))
      })
  }

  /// The key's object of texts, or an empty one when the manifest leaves the key out.
  private static func texts(_ r: inout ManifestReader, _ key: String, max: Int = 200) throws -> [String: String] {
    guard let given = r.take(key) else { return [:] }
    guard let object = given.object else { throw APIError("\(r.name(key)) isn't an object") }
    return try object.reduce(into: [:]) {
      $0[$1.key] = try ManifestReader.text($1.value, at: "\(r.name(key)).\($1.key)", max: max)
    }
  }

  private static func detail(_ r: inout ManifestReader, _ known: Known, _ settings: [Setting]) throws -> Detail {
    Detail(
      tool: try r.text("tool"), args: try args(&r, known.forItem),
      body: try r.optionalTextValue("body", known: known.forText),
      fields: try r.list("fields", max: 50).map { entry in
        try ManifestReader.read(entry.value, at: entry.place) { r in
          Detail.Field(label: try r.text("label", max: 60), value: try r.textValue("value", known: known.forText))
        }
      },
      holder: try r.object("holder") { try holder(&$0, known, settings) })
  }

  private static func holder(
    _ r: inout ManifestReader, _ known: Known, _ settings: [Setting]
  ) throws -> Detail.Holder {
    let claim = try r.optionalPath("claim")
    let ours = try r.optionalList("ours", max: 10)?.map { try ManifestReader.read($0.value, at: $0.place, condition) }
    if ours != nil, claim == nil { throw APIError("\(r.name("ours")) needs \(r.name("claim"))") }
    return Detail.Holder(
      name: try r.textValue("name", known: known.forText),
      since: try r.optionalTextValue("since", known: known.forText), when: try r.object("when", condition),
      claim: claim,
      you: try r.object("you") { r in
        let value = try r.textValue("value", known: known.forText)
        let equals = try r.text("equals")
        try ManifestTemplate.check(equals, known: known.settings, at: r.name("equals"))
        guard let setting = settings.first(where: { equals == "{setting.\($0.key)}" }) else {
          throw APIError("\(r.name("equals")) isn't the placeholder of one setting, such as {setting.me}")
        }
        return .init(value: value, setting: setting)
      },
      ours: ours ?? [])
  }

  private static func start(_ r: inout ManifestReader, _ known: Known) throws -> Start {
    let note = try template(&r, "note", known: known.required.union(["item.id", "item.url", "item.repo"]))
    if note?.allSatisfy(\.isWhitespace) == true { throw APIError("start.note holds only spaces") }
    return Start(
      branch: try r.optionalText("branch").map {
        try ManifestTemplate.check($0, known: Known.item, at: "start.branch")
        return $0
      },
      prompt: try template(&r, "prompt", known: known.forItem.union(["title", "url", "body"])),
      when: try r.object("when", condition), note: note)
  }

  /// The key's text for a first message, which can have many lines.
  private static func template(_ r: inout ManifestReader, _ key: String, known: Set<String>) throws -> String? {
    guard let value = r.take(key) else { return nil }
    guard let text = value.string, !text.isEmpty else {
      throw APIError("\(r.name(key)) isn't text")
    }
    try ManifestTemplate.check(text, known: known, at: r.name(key))
    return text
  }

  private static func condition(_ r: inout ManifestReader) throws -> Condition {
    .init(path: try r.path("path"), equals: try r.text("equals"))
  }
}

// MARK: - Mapping

extension ExtensionManifest {
  /// The settings' values: the user's own, and the default of each setting that the user gave none.
  public func filled(_ own: [String: String]) -> [String: String] {
    settings.reduce(into: own) { values, setting in
      if values[setting.key] == nil { values[setting.key] = setting.defaultValue }
    }
  }

  /// The id as sbd keeps and compares it, or nil when it can't name an item of this extension.
  public func itemId(_ id: String) -> String? {
    guard WorkItems.validId(id), !item.hasHexId || WorkItems.isHexId(id) else { return nil }
    let id = caseless(id)
    return WorkItems.validId(id) ? id : nil
  }

  private func caseless(_ id: String) -> String { item.idIgnoresCase ? id.lowercased() : id }

  /// The rows of the list tool's answer, or nil when it holds no list where `list.rows` says.
  public func rows(in answer: JSON) -> [JSON]? {
    list.rows.paths.lazy.compactMap { $0.value(in: answer)?.array }.first
  }

  /// The items in the manifest's own order, which `WorkItems.ranked` keeps within a rank.
  public func sorted(_ items: [WorkItem]) -> [WorkItem] {
    guard item.newestFirst else { return items }
    let dated: [(item: WorkItem, at: Int64)] = items.map {
      ($0, $0.createdAt.flatMap(GitHubEventStream.milliseconds) ?? 0)
    }
    let sorted = dated.sorted { a, b in
      if a.at != b.at { return a.at > b.at }
      return a.item.id < b.item.id
    }
    return sorted.map(\.item)
  }

  /// The item with the title that names its session and its branch. A second call can drop a second prefix.
  public func named(_ item: WorkItem) -> WorkItem {
    guard self.item.plainTitle else { return item }
    var named = item
    // An item without a title shows its id, which is no text for a branch or a name.
    named.title = item.title == item.id ? "" : ConventionalCommit.plainTitle(item.title)
    return named
  }

  /// The item of one row, cleaned as sbd cleans every item, or nil when the row has no id that can name an item. A row
  /// without a title gets its id as the title. `settings` holds the values that `filled(_:)` gives.
  public func item(from row: JSON, settings: [String: String] = [:]) -> WorkItem? {
    guard let id = item.id.text(in: row).flatMap(itemId) else { return nil }
    let values = Self.values(id: id, item: nil, settings: settings)
    return item(id: id) { $0.text(in: row, values) }
  }

  /// `read` gives the text of each place.
  private func item(id: String, _ read: (TextValue) -> String?) -> WorkItem? {
    let rank = item.rank.flatMap { rank in read(rank.value).flatMap(rank.order.firstIndex) }
    let section = item.section.flatMap { section in read(section.value).map { section.titles[$0] ?? $0 } }
    return WorkItems.cleaned(
      WorkItem(
        source: self.id, id: id, title: read(item.title) ?? id, url: item.url.flatMap(read),
        caption: item.caption.compactMap(read), badges: badges(read).compactMap { $0 },
        status: item.status.flatMap(read), section: section, rank: rank, repo: item.repo.flatMap(read),
        createdAt: item.createdAt.flatMap(read), updatedAt: item.updatedAt.flatMap(read)))
  }

  private func badges(_ read: (TextValue) -> String?) -> [WorkItem.Badge?] {
    item.badges.map { badge in read(badge.value).map { .init(text: $0, tone: badge.tones[$0] ?? .neutral) } }
  }

  /// The detail in the detail tool's answer. `cached` is the item's row, which fills what the answer doesn't say. A
  /// template says nothing about the item, so the row wins over it too. It throws when the answer has the id of another
  /// item, and when neither names the item. `settings` holds the values that `filled(_:)` gives.
  public func detail(
    id: String, answer: JSON, cached: WorkItem?, settings: [String: String] = [:]
  ) throws -> WorkItemDetail {
    let answered = self.item.id.text(in: answer)
    if namesAnother(than: id, in: answer) {
      throw APIError("\(self.id) answered another item for \(id)")
    }
    let unnamed = APIError("\(self.id)'s answer for \(id) doesn't name the item")
    // Without an id in the answer, only the row shows that the item exists.
    guard answered != nil || cached != nil, let own = itemId(answered ?? id) else { throw unnamed }
    let values = Self.values(id: own, item: nil, settings: settings)
    let read = { (value: TextValue) in value.text(in: answer, values) }
    let said = { (value: TextValue) in
      value.find(in: answer, values).flatMap { $0.isTemplate ? nil : $0.text }
    }
    guard var item = self.item(id: own, cached == nil ? read : said) else { throw unnamed }
    if let cached {
      if said(self.item.title) == nil { item.title = cached.title }
      item.url = item.url ?? cached.url
      item.repo = item.repo ?? cached.repo
      item.status = item.status ?? cached.status
      item.section = item.section ?? cached.section
      item.rank = item.rank ?? cached.rank
      item.createdAt = item.createdAt ?? cached.createdAt
      item.updatedAt = item.updatedAt ?? cached.updatedAt
      item.caption = Self.filled(self.item.caption.map(said), from: cached.caption)
      item.badges = Self.filled(badges(said), from: cached.badges)
      item = WorkItems.cleaned(item) ?? item
    }
    var detail = detail(of: item)
    detail.fields =
      self.detail?.fields.compactMap { field in
        read(field.value).map { .init(label: field.label, value: $0) }
      } ?? []
    detail.body = self.detail?.body.flatMap(read)
    detail.holder = holder(in: answer, values)
    detail.startRefusal = start.when.flatMap { refusal($0, in: answer) }
    let refused = actions.reduce(into: [String: String]()) { refused, action in
      refused[action.id] = action.when.flatMap { refusal($0, in: answer) }
    }
    detail.actionRefusals = refused.isEmpty ? nil : refused
    return detail
  }

  /// Names the state that the answer has instead of the one that the condition needs, or nil when the condition holds.
  private func refusal(_ condition: Condition, in answer: JSON) -> String? {
    guard !condition.holds(in: answer) else { return nil }
    let state = condition.path.text(in: answer).flatMap { $0.allSatisfy(\.isWhitespace) ? nil : $0 }
    return "\(name) says the item is \(state ?? "in no known state")"
  }

  /// What the action's answer says that it started, or nil for an action whose manifest names no result. It throws when
  /// the answer has no plain https URL there, because the tool answered and can have run.
  public func actionResult(of action: String, in answer: JSON) throws -> WorkItemActionResult? {
    guard let action = actions.first(where: { $0.id == action }), let result = action.result else { return nil }
    let problem = result.problem?.text(in: answer).map(WorkItems.cleanedError).flatMap { $0.isEmpty ? nil : $0 }
    guard let url = result.url.text(in: answer), WorkItems.plainHTTPS(url) else {
      throw APIError(
        "\(name)'s answer has no https URL where result.url says, so \(action.title) may have run. Check the item in \(name)"
          + (problem.map { ". \(name) says: \($0)" } ?? ""))
    }
    return WorkItemActionResult(url: url, problem: problem)
  }

  /// The detail that the item's row alone gives.
  public func detail(of item: WorkItem) -> WorkItemDetail {
    let heading = named(item).title
    return WorkItemDetail(item: item, heading: self.item.plainTitle && !heading.isEmpty ? heading : nil)
  }

  /// The entries of the answer, with the gaps filled from the row. A row that lacks a value itself doesn't say which
  /// entry each of its values is, so then the longer list counts.
  private static func filled<Entry>(_ said: [Entry?], from cached: [Entry]) -> [Entry] {
    if said.count == cached.count { return zip(said, cached).map { $0 ?? $1 } }
    let given = said.compactMap { $0 }
    return given.count < cached.count ? cached : given
  }

  /// `values` has the values of the placeholders of a text value.
  func holder(in answer: JSON, _ values: [String: String]) -> WorkItemHolder? {
    detail?.holder?.when?.holds(in: answer) == false ? nil : holding(in: answer, values)
  }

  /// `holder(in:_:)` whatever `holder.when` says.
  func holding(in answer: JSON, _ values: [String: String]) -> WorkItemHolder? {
    guard let holder = detail?.holder else { return nil }
    let name = holder.name.text(in: answer, values).flatMap { $0.isEmpty ? nil : $0 }
    let claim = claimId(in: answer)
    // The answer has a claim there, so the item isn't free.
    let isUnreadable = claim == nil && hasClaim(answer)
    guard name != nil || claim != nil || isUnreadable || meetsOurs(answer) else { return nil }
    let isYou = holder.you.flatMap { isYou($0, in: answer, values) }
    return WorkItemHolder(
      name: name ?? WorkItemHolder.unnamed, since: holder.since?.text(in: answer, values), isYou: isYou == true,
      claimId: claim, youNeeds: isYou == nil ? holder.you?.setting.label : nil,
      claimIsUnusable: isUnreadable ? true : nil)
  }

  /// nil when the setting or the answer has no id. A template isn't an id that the answer gave.
  func isYou(_ you: Detail.Holder.You, in answer: JSON, _ values: [String: String]) -> Bool? {
    guard let mine = values["setting.\(you.setting.key)"], let theirs = you.value.find(in: answer, values),
      !theirs.isTemplate, !theirs.text.isEmpty
    else { return nil }
    return theirs.text.lowercased() == mine.lowercased()
  }

  /// The claim's id as the answer has it. `WorkItems.cleaned` drops one that isn't a valid id.
  func claimId(in answer: JSON) -> String? {
    detail?.holder?.claim?.text(in: answer).flatMap { $0.isEmpty ? nil : $0 }
  }

  /// Whether the answer has something at the claim's path, also when it can't be an id.
  func hasClaim(_ answer: JSON) -> Bool {
    let value = detail?.holder?.claim?.value(in: answer) ?? .null
    return value != .null && value != ""
  }

  /// Whether the answer names a claim that sbd made. A claim without a valid id doesn't count, because sbd can't name
  /// it to release it.
  func isOurs(in answer: JSON) -> Bool {
    guard detail?.holder?.when?.holds(in: answer) != false, let claim = claimId(in: answer) else { return false }
    return WorkItems.validId(claim) && meetsOurs(answer)
  }

  func meetsOurs(_ answer: JSON) -> Bool {
    guard let ours = detail?.holder?.ours, !ours.isEmpty else { return false }
    return ours.allSatisfy { $0.holds(in: answer) }
  }

  /// Whether the answer has an id that isn't `id`. An answer without an id can still be about the item.
  func namesAnother(than id: String, in answer: JSON) -> Bool {
    (item.id.value(in: answer) ?? .null) != .null && item.id.text(in: answer).map(caseless) != caseless(id)
  }

  // MARK: Templates

  /// The values of the placeholders for a call about the item. `item` is what `named(_:)` gives. It is nil for an item
  /// that sbd has no row of, and only its id then has a value.
  public static func values(id: String, item: WorkItem?, settings: [String: String]) -> [String: String] {
    var values = self.values(settings: settings)
    values["item.id"] = id
    values["item.shortId"] = shortId(id)
    values["item.slug"] = item.map(WorkItems.titleSlug)
    values["item.url"] = item?.url
    values["item.repo"] = item?.repo
    return values
  }

  /// The last 12 ASCII letters and digits of the id, in lowercase.
  public static func shortId(_ id: String) -> String {
    String(id.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.suffix(12)).lowercased()
  }

  public static func values(settings: [String: String]) -> [String: String] {
    Dictionary(uniqueKeysWithValues: settings.map { ("setting.\($0.key)", $0.value) })
  }

  /// A tool's arguments with their placeholders filled in. It throws when one has no value.
  public static func arguments(_ args: JSON, _ values: [String: String]) throws -> JSON {
    try ManifestTemplate.expand(args, values)
  }

  /// The headers of a request, filled in. It leaves out a header that names an optional setting without a value. It
  /// throws when a required setting has none, and when a value would hold a character that a header can't.
  ///
  /// `values` can be a link's own, from before an update gave an optional setting its default. The start then sent no
  /// such header, so the later calls leave it out too.
  public func headers(isRead: Bool, _ values: [String: String]) throws -> [String: String] {
    let required = Set(settings.filter { !$0.optional }.map { "setting.\($0.key)" })
    var filled: [String: String] = [:]
    for (name, template) in requests.headers.merging(isRead ? requests.readHeaders : [:], uniquingKeysWith: { $1 })
      .sorted(by: { $0.key < $1.key })
    {
      let missing = ManifestTemplate.placeholders(in: template).filter { values[$0] == nil }
      if let setting = missing.intersection(required).min() {
        throw APIError("the header \(name) needs {\(setting)}, which has no value")
      }
      guard missing.isEmpty else { continue }
      let value = try ManifestTemplate.expand(template, values)
      guard Self.isPrintableASCII(value) else {
        throw APIError(
          "the header \(name) can hold only printable ASCII, and a setting in \(template) has another character")
      }
      filled[name] = value
    }
    return filled
  }

  /// The branch of a session on the item, or nil when the manifest has no template or the template gives no letters or
  /// digits. A branch whose last part would start with a digit gets the source's id in front, because
  /// `Issues.branchNumber` reads such a number as an issue.
  public func branch(for item: WorkItem, prefix: String) -> String? {
    let values = Self.values(id: item.id, item: named(item), settings: [:]).merging(["item.url": "", "item.repo": ""]) {
      a, _ in a
    }
    guard let branch = start.branch, let text = try? ManifestTemplate.expand(branch, values) else { return nil }
    let slug = Followup.slug(text, max: 80)
    guard let first = slug.first else { return nil }
    return prefix + (first.isNumber ? "\(id)-\(slug)" : slug)
  }

  /// The name of a session on the item. `branch` is its branch without the prefix, which names the session when
  /// `item.plainTitle` is set and the title has no ASCII letters or digits.
  public func sessionName(for item: WorkItem, branch: String) -> String {
    let named = named(item)
    return self.item.plainTitle && WorkItems.titleSlug(named).isEmpty ? branch : WorkItems.sessionName(for: named)
  }

  public var startHasCondition: Bool { start.when != nil }

  /// What every first message says, or nil when the manifest has no note.
  public var note: String? { start.note }

  /// The manifest's own prompt as a preset, or nil when it has none.
  public var preset: IssuePreset? { start.prompt.map { IssuePreset(name: id, prompt: $0) } }

  // MARK: Permissions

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
      headers: requests.headers.isEmpty ? nil : requests.headers,
      readHeaders: requests.readHeaders.isEmpty ? nil : requests.readHeaders, command: requests.command,
      defaults: defaults.isEmpty ? nil : defaults, hostsMayRead: hostsMayRead ? nil : false,
      startWhen: start.when.map(ExtensionPermissions.Condition.init), startNote: start.note,
      guarded: link?.isGuarded == true ? true : nil, refusals: link.flatMap { $0.refusals.isEmpty ? nil : $0.refusals })
  }
}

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

  /// The SHA-256 of the set, as 64 hex digits. The set holds only what the manifest says, because a change in sbd's own
  /// words would ask every user for the approval again.
  public var hash: String {
    // `JSONCoding.encoder` sorts keys, so one set always gives one hash.
    sha256Hex((try? JSONCoding.encoder.encode(self)) ?? Data())
  }
}
