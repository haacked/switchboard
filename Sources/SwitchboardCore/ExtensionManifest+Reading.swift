import Foundation

extension ExtensionManifest {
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

  /// The placeholders that a template can use.
  struct Known {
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

  static func isPrintableASCII(_ text: String) -> Bool {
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
    guard given.array != nil else {
      let path = try ManifestReader.path(given, at: place)
      return List.Rows(paths: [path], text: path.text)
    }
    let paths = try ManifestReader.someEntries(given, at: place, max: 10).map {
      try ManifestReader.path($0.value, at: $0.place)
    }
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
      holder: try r.object("holder") { try Detail.Holder(&$0, known, settings) })
  }

  private static func start(_ r: inout ManifestReader, _ known: Known) throws -> Start {
    let note = try template(&r, "note", known: known.required.union(["item.id", "item.url", "item.repo"]))
    if note?.isBlank == true { throw APIError("start.note holds only spaces") }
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

  static func condition(_ r: inout ManifestReader) throws -> Condition {
    .init(path: try r.path("path"), equals: try r.text("equals"))
  }
}
