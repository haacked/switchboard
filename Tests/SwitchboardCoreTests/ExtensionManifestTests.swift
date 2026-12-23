import Foundation
import Testing

@testable import SwitchboardCore

// MARK: Manifests

private let serverJSON: JSON = [
  "transport": "http", "url": "https://tickets.example.com/mcp", "auth": "apiKey",
  "apiKey": ["header": "X-Acme-Key", "prefix": "Key ", "setting": "token"],
]

private let settingsJSON: JSON = [
  ["key": "team", "label": "Team", "type": "string"],
  ["key": "region", "label": "Region", "type": "string", "optional": true],
  ["key": "token", "label": "API key", "type": "secret"],
]

private let listJSON: JSON = [
  "tool": "list_tickets", "args": ["team": "{setting.team}", "sort": "age"], "rows": "$.tickets", "total": "$.count",
  "paging": ["offset": "skip", "limit": "take", "pageSize": 50], "pollSeconds": 300,
  "views": [
    ["id": "open", "title": "Open", "args": ["state": "open"]],
    ["id": "nearby", "title": "Nearby", "args": ["regions": ["{setting.region}"]], "needs": ["region"]],
  ],
]

private let itemJSON: JSON = [
  "id": "$.key", "title": "$.summary", "url": "$.link", "repo": "$.project.repo", "status": "$.state",
  "createdAt": "$.created", "updatedAt": "$.changed", "caption": ["$.key", "$.labels[0]"],
  "badges": [["value": "$.priority", "tones": ["high": "critical", "low": "info"]]],
  "rank": ["value": "$.priority", "order": ["high", "medium", "low"]],
  "section": ["value": "$.state", "titles": ["open": "To do", "doing": "In progress"]],
]

private let detailJSON: JSON = [
  "tool": "get_ticket", "args": ["key": "{item.id}"], "body": "$.text",
  "fields": [["label": "Reporter", "value": "$.reporter"], ["label": "Votes", "value": "$.votes"]],
  "holder": ["name": "$.owner", "since": "$.ownedAt", "when": ["path": "$.state", "equals": "doing"]],
]

private let actionsJSON: JSON = [
  ["id": "close", "title": "Close", "confirm": "Close it?", "tool": "close_ticket", "args": ["key": "{item.id}"]],
  ["id": "bump", "title": "Bump", "tool": "bump_ticket", "args": ["key": "{item.id}", "by": 1]],
]

/// A valid manifest that uses every key.
private let fullManifest: JSON = [
  "schema": 1, "id": "acme.tickets", "name": "Tickets", "version": "1.2.0", "description": "Acme's tickets.",
  "icon": "ticket", "server": serverJSON, "settings": settingsJSON, "list": listJSON, "item": itemJSON,
  "detail": detailJSON, "start": ["branch": "{item.id}-{item.slug}", "prompt": "Fix {title} at {url}.\n\n{body}"],
  "actions": actionsJSON,
]

/// A valid manifest without the optional parts.
private let smallManifest: JSON = [
  "schema": 1, "id": "acme.tickets", "name": "Tickets", "version": "1.0.0",
  "server": ["transport": "http", "url": "https://tickets.example.com/mcp", "auth": "none"],
  "list": ["tool": "list_tickets", "rows": "$.tickets", "views": [["id": "open", "title": "Open"]]],
  "item": ["id": "$.key", "title": "$.summary"],
]

/// The small manifest with an API key.
private let withKey = smallManifest.replacing(["server"], with: serverJSON)
  .replacing(["settings"], with: [["key": "token", "label": "API key", "type": "secret"]])

/// The small manifest with a browser sign-in that names its client.
private let oauthManifest = smallManifest.replacing(
  ["server"],
  with: [
    "transport": "http", "url": "https://tickets.example.com/mcp", "auth": "oauth",
    "oauth": ["clientId": "switchboard-desktop", "callbackPort": 8765],
  ])

/// The small manifest with a browser sign-in that names no client.
private let bareOAuthManifest = smallManifest.replacing(["server", "auth"], with: "oauth")

private let row: JSON = [
  "key": "T-12", "summary": "Fix the door", "link": "https://tickets.example.com/T-12",
  "project": ["repo": "acme/doors"], "state": "open", "created": "2026-12-01T10:00:00Z",
  "changed": "2026-12-02T10:00:00Z", "labels": ["hinge", "paint"], "priority": "high",
]

private func decode(
  _ json: JSON, allowLoopback: Bool = false, allowOAuth: Bool = false
) throws -> ExtensionManifest {
  try ExtensionManifest(text: json.text, allowLoopback: allowLoopback, allowOAuth: allowOAuth)
}

// MARK: Changing one place

/// A key of an object or an index of an array.
enum ManifestStep: Sendable, ExpressibleByStringLiteral, ExpressibleByIntegerLiteral {
  case key(String)
  case index(Int)

  init(stringLiteral value: String) { self = .key(value) }
  init(integerLiteral value: Int) { self = .index(value) }
}

extension JSON {
  /// The value with the one at `path` replaced, or removed for nil. An index equal to the array's count appends. A
  /// path that names no place changes nothing.
  fileprivate func replacing(_ path: [ManifestStep], with value: JSON?) -> JSON {
    guard let step = path.first else { return value ?? self }
    let rest = Array(path.dropFirst())
    switch (step, self) {
    case (.key(let key), .object(var object)):
      if rest.isEmpty {
        object[key] = value
      } else if let child = object[key] {
        object[key] = child.replacing(rest, with: value)
      }
      return .object(object)
    case (.index(let index), .array(var array)):
      if index == array.count, rest.isEmpty, let value {
        array.append(value)
      } else if array.indices.contains(index) {
        if rest.isEmpty, value == nil {
          array.remove(at: index)
        } else {
          array[index] = array[index].replacing(rest, with: value)
        }
      }
      return .array(array)
    default: return self
    }
  }
}

/// A valid manifest with one place changed.
struct ManifestChange: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let base: JSON
  let path: [ManifestStep]
  let value: JSON?
  /// The texts that the error names, for a change that breaks a rule.
  let named: [String]

  /// `value` nil removes the place.
  init(_ name: String, _ path: [ManifestStep], _ value: JSON?, names named: [String] = [], in base: JSON? = nil) {
    testDescription = name
    self.path = path
    self.value = value
    self.named = named
    self.base = base ?? fullManifest
  }

  /// The changed manifest. It fails the test when the change changes nothing.
  func manifest() throws -> JSON {
    let changed = base.replacing(path, with: value)
    try #require(changed != base, "\(testDescription) names no place in the manifest")
    return changed
  }
}

/// Checks that the manifest is refused with an error that holds each text.
private func expectRefused(
  _ json: JSON, naming texts: [String], allowLoopback: Bool = false, allowOAuth: Bool = false,
  sourceLocation: SourceLocation = #_sourceLocation
) {
  let error = #expect(throws: APIError.self, sourceLocation: sourceLocation) {
    _ = try decode(json, allowLoopback: allowLoopback, allowOAuth: allowOAuth)
  }
  guard let message = error?.description else { return }
  for text in texts {
    #expect(message.localizedCaseInsensitiveContains(text), "\(message)", sourceLocation: sourceLocation)
  }
}

// MARK: Decoding

@Suite struct ExtensionManifestTests {
  @Test func aManifestThatUsesEveryKeyDecodes() throws {
    let manifest = try decode(fullManifest)

    #expect(manifest.id == "acme.tickets")
    #expect(manifest.name == "Tickets")
    #expect(manifest.version == "1.2.0")
    #expect(manifest.description == "Acme's tickets.")
    #expect(manifest.icon == "ticket")
  }

  @Test func aManifestWithoutTheOptionalPartsDecodes() throws {
    let manifest = try decode(smallManifest)

    #expect(manifest.id == "acme.tickets")
    #expect(manifest.version == "1.0.0")
  }

  static let accepted: [ManifestChange] = [
    .init("any argument name", ["list", "args", "surprise"], [["deep": true], .null, 7]),
    .init("any tone name", ["item", "badges", 0, "tones", "surprise"], "warning"),
    .init("any section name", ["item", "section", "titles", "surprise"], "Later"),
    .init("a key without a prefix", ["server", "apiKey", "prefix"], nil),
    .init("no paging", ["list", "paging"], nil),
    .init("no poll interval", ["list", "pollSeconds"], nil),
    .init("no holder condition", ["detail", "holder", "when"], nil),
    .init("no detail", ["detail"], nil),
    .init("no start", ["start"], nil),
    .init("no actions", ["actions"], nil),
    .init("a page of 1", ["list", "paging", "pageSize"], 1),
    .init("a page of 1000", ["list", "paging", "pageSize"], 1_000),
    .init("a poll each minute", ["list", "pollSeconds"], 60),
    .init("10 views", ["list", "views"], views(10), in: smallManifest),
  ]

  @Test(arguments: accepted)
  func aManifestInsideTheRulesDecodes(_ change: ManifestChange) throws {
    #expect(try decode(change.manifest()).id == "acme.tickets")
  }

  private static func views(_ count: Int) -> JSON {
    .array((0..<count).map { ["id": .string("v\($0)"), "title": .string("View \($0)")] })
  }

  // MARK: Broken rules

  static let unknownKeys: [ManifestChange] = {
    let places: [(String, [ManifestStep])] = [
      ("the top level", []), ("server", ["server"]), ("server.apiKey", ["server", "apiKey"]),
      ("a setting", ["settings", 0]), ("list", ["list"]), ("list.paging", ["list", "paging"]),
      ("a view", ["list", "views", 0]), ("item", ["item"]), ("a badge", ["item", "badges", 0]),
      ("item.rank", ["item", "rank"]), ("item.section", ["item", "section"]), ("detail", ["detail"]),
      ("a field", ["detail", "fields", 0]), ("detail.holder", ["detail", "holder"]),
      ("holder.when", ["detail", "holder", "when"]), ("start", ["start"]), ("an action", ["actions", 0]),
    ]
    return places.map { name, path in
      // The error names the key and the closest key of an object above it.
      let above: [String] = path.compactMap { if case .key(let key) = $0 { key } else { nil } }
      return ManifestChange(name, path + ["surprise"], "x", names: ["surprise"] + above.suffix(1))
    }
  }()

  @Test(arguments: unknownKeys)
  func anUnknownKeyIsRefusedByNameAndPlace(_ change: ManifestChange) throws {
    expectRefused(try change.manifest(), naming: change.named)
  }

  static let brokenRules: [ManifestChange] = [
    .init("link", ["link"], ["start": []], names: ["link"]),
    .init("sessionMcp with an API key", ["sessionMcp"], true, names: ["sessionMcp", "API key"]),
    .init("schema 2", ["schema"], 2, names: ["needs a newer Switchboard"]),

    .init("no schema", ["schema"], nil, names: ["schema"]),
    .init("no name", ["name"], nil, names: ["name"]),
    .init("no version", ["version"], nil, names: ["version"]),
    .init("no server", ["server"], nil, names: ["server"]),
    .init("no URL", ["server", "url"], nil, names: ["url"]),
    .init("no list", ["list"], nil, names: ["list"]),
    .init("no list tool", ["list", "tool"], nil, names: ["tool"]),
    .init("no rows", ["list", "rows"], nil, names: ["rows"]),
    .init("no item", ["item"], nil, names: ["item"]),
    .init("no item id", ["item", "id"], nil, names: ["item"]),
    .init("a name that is a number", ["name"], 7, names: ["name"]),

    .init(
      "oauth", ["server", "auth"], "oauth", names: ["oauth", "isn't supported yet"], in: smallManifest),
    .init(
      "stdio", ["server", "transport"], "stdio", names: ["stdio", "isn't supported yet"], in: smallManifest),
    .init("an unknown sign-in", ["server", "auth"], "basic", names: ["basic"], in: smallManifest),
    .init("an unknown transport", ["server", "transport"], "carrier", names: ["carrier"], in: smallManifest),
    .init("no apiKey object", ["server", "apiKey"], nil, names: ["apiKey"]),
    .init("a key setting that doesn't exist", ["server", "apiKey", "setting"], "ghost", names: ["ghost"]),
    .init("a key setting that isn't a secret", ["server", "apiKey", "setting"], "team", names: ["team"]),
    .init(
      "a second secret", ["settings", 3], ["key": "spare", "label": "Spare", "type": "secret"], names: ["secret"]),
    .init("an unknown setting type", ["settings", 0, "type"], "number", names: ["number"]),

    .init("a page of 0", ["list", "paging", "pageSize"], 0, names: ["pageSize"]),
    .init("a page of 1001", ["list", "paging", "pageSize"], 1_001, names: ["pageSize"]),
    .init("a page of 1.5", ["list", "paging", "pageSize"], 1.5, names: ["pageSize"]),
    .init("a poll each 59 seconds", ["list", "pollSeconds"], 59, names: ["pollSeconds"]),
    .init("no views", ["list", "views"], [], names: ["views"]),
    .init("11 views", ["list", "views"], views(11), names: ["views"]),
    .init("two views with one id", ["list", "views", 1, "id"], "open", names: ["open"]),
    .init("two actions with one id", ["actions", 1, "id"], "close", names: ["close"]),
  ]

  static let hiddenNames: [ManifestChange] = [
    .init("list", ["list", "args", "dry_run\u{200B}"], true, names: ["list.args"]),
    .init("a view", ["list", "views", 0, "args", "dry_run\u{200B}"], true, names: ["list.views[0].args"]),
    .init("detail", ["detail", "args", "dry_run\u{200B}"], true, names: ["detail.args"]),
    .init("an action", ["actions", 0, "args", "dry_run\u{200B}"], true, names: ["actions[0].args"]),
    .init("paging", ["list", "paging", "offset"], "skip\u{FE0F}", names: ["list.paging.offset"]),
    .init("a tool", ["list", "tool"], "list_tickets\u{3164}", names: ["list.tool"]),
  ]

  @Test(arguments: hiddenNames)
  func aNameWithACharacterThatNobodySeesIsRefused(_ change: ManifestChange) throws {
    expectRefused(try change.manifest(), naming: change.named)
  }

  @Test(arguments: brokenRules)
  func aManifestThatBreaksARuleIsRefusedByName(_ change: ManifestChange) throws {
    expectRefused(try change.manifest(), naming: change.named)
  }

  @Test(arguments: ["", "{", "[]", "7", "null", "not JSON"])
  func textThatIsNotAnObjectIsRefused(_ text: String) {
    #expect(throws: APIError.self) { try ExtensionManifest(text: text) }
  }

  // MARK: Size

  private func padded(toBytes count: Int) -> String {
    let text = fullManifest.text
    return text + String(repeating: " ", count: count - text.utf8.count)
  }

  @Test func aManifestOfTheMostBytesDecodes() throws {
    #expect(ExtensionManifest.maxBytes == 64 * 1024)
    #expect(try ExtensionManifest(text: padded(toBytes: ExtensionManifest.maxBytes)).id == "acme.tickets")
  }

  @Test func aManifestOfOneMoreByteIsRefused() {
    let text = padded(toBytes: ExtensionManifest.maxBytes + 1)

    let error = #expect(throws: APIError.self) { try ExtensionManifest(text: text) }

    #expect(error?.description.contains("64") == true)
  }

  @Test func theSizeLimitCountsBytesAndNotCharacters() throws {
    let json = fullManifest.replacing(["description"], with: .string(String(repeating: "é", count: 40_000)))
    try #require(json.text.count < ExtensionManifest.maxBytes)

    expectRefused(json, naming: ["64"])
  }

  // MARK: Ids

  @Test(arguments: [
    "acme.tickets", "a.b", "acme.tickets.eu", "acme2.tickets", "acme.2tickets", "acme-corp.my--tickets",
    "a." + String(repeating: "b", count: 62),
  ])
  func aWellFormedIdNamesAnExtension(_ id: String) throws {
    #expect(ExtensionManifest.idProblem(id) == nil)
    #expect(try decode(fullManifest.replacing(["id"], with: .string(id))).id == id)
  }

  @Test(arguments: [
    Named("reserved for Issues", "issues"), Named("reserved for Self-driving", "selfdriving"), Named("empty", ""),
    Named("one label", "acme"), Named("a capital letter", "Acme.tickets"), Named("an underscore", "acme.my_tickets"),
    Named("a leading digit", "1acme.tickets"), Named("a number and a hyphen", "1-acme.tickets"),
    Named("a leading dot", ".acme.tickets"), Named("a trailing dot", "acme.tickets."),
    Named("an empty label", "acme..tickets"), Named("only dots", ".."), Named("a leading hyphen", "-acme.tickets"),
    Named("a hyphen that ends a label", "acme-.tickets"), Named("a hyphen that starts a label", "acme.-tickets"),
    Named("a trailing hyphen", "acme.tickets-"), Named("a space", "acme.my tickets"),
    Named("a trailing newline", "acme.tickets\n"), Named("a slash", "acme.tickets/x"),
    Named("a parent folder", "../acme.tickets"), Named("a NUL", "acme.tick\u{0}ets"),
    Named("a letter with an accent", "acme.tick\u{E9}ts"), Named("a combining accent", "acme.ticke\u{301}ts"),
    Named("an Arabic digit", "acme.tickets\u{663}"), Named("a Cyrillic letter", "\u{430}cme.tickets"),
    Named("65 characters", "a." + String(repeating: "b", count: 63)),
  ])
  func anIdThatBreaksTheFormatIsRefused(_ id: Named<String>) throws {
    let json = fullManifest.replacing(["id"], with: .string(id.value))

    #expect(ExtensionManifest.idProblem(id.value)?.isEmpty == false)
    let error = #expect(throws: APIError.self) { try decode(json) }
    let message = try #require(error).description
    #expect(message.contains(#/\bid\b/#) || (!id.value.isEmpty && message.contains(id.value)), "\(message)")
  }

  // MARK: Server URL

  @Test(arguments: [
    "http://tickets.example.com/mcp", "http://127.0.0.1:8080/mcp", "ftp://tickets.example.com/mcp",
    "file:///tmp/tickets", "tickets.example.com/mcp", "", "https://", "https:///mcp",
    "https://ana@tickets.example.com/mcp", "https://ana:pw@tickets.example.com/mcp",
    "https://:pw@tickets.example.com/mcp", "https://tickets.example.com/mcp#top",
  ])
  func aServerURLThatIsNotPlainHTTPSIsRefused(_ url: String) {
    expectRefused(fullManifest.replacing(["server", "url"], with: .string(url)), naming: ["url"])
  }

  @Test(arguments: ["http://127.0.0.1/mcp", "http://127.0.0.1:8080/mcp", "https://tickets.example.com/mcp"])
  func theLoopbackSwitchAcceptsTheLoopbackAddressAndHTTPS(_ url: String) throws {
    let json = fullManifest.replacing(["server", "url"], with: .string(url))

    #expect(try decode(json, allowLoopback: true).id == "acme.tickets")
  }

  @Test(arguments: [
    "http://tickets.example.com/mcp", "http://127.0.0.1.example.com/mcp", "http://127.0.0.1@tickets.example.com/mcp",
    "http://127.0.0.1:80@tickets.example.com/mcp", "http://tickets.example.com/127.0.0.1",
    "http://ana:pw@127.0.0.1:8080/mcp", "http://127.0.0.1:8080/mcp#top",
  ])
  func theLoopbackSwitchAcceptsNoOtherHTTPServer(_ url: String) {
    expectRefused(
      fullManifest.replacing(["server", "url"], with: .string(url)), naming: ["url"], allowLoopback: true)
  }

  // MARK: Key header

  @Test(arguments: [
    "Accept", "Content-Type", "Content-Length", "Host", "Connection", "Transfer-Encoding", "Mcp-Session-Id",
    "MCP-Protocol-Version", "host", "CONTENT-TYPE", "mcp-session-id", "mcp-protocol-version",
  ])
  func aHeaderThatHTTPOrMCPOwnsCanNotCarryTheKey(_ header: String) {
    expectRefused(fullManifest.replacing(["server", "apiKey", "header"], with: .string(header)), naming: [header])
  }

  @Test func theAuthorizationHeaderCanCarryTheKey() throws {
    let json = fullManifest.replacing(["server", "apiKey", "header"], with: "Authorization")

    #expect(try decode(json).id == "acme.tickets")
  }

  // MARK: Paths in the manifest

  static let pathPlaces: [ManifestChange] = {
    let places: [(String, [ManifestStep])] = [
      ("rows", ["list", "rows"]), ("total", ["list", "total"]), ("item id", ["item", "id"]),
      ("title", ["item", "title"]), ("url", ["item", "url"]), ("repo", ["item", "repo"]),
      ("status", ["item", "status"]), ("createdAt", ["item", "createdAt"]), ("updatedAt", ["item", "updatedAt"]),
      ("caption", ["item", "caption", 1]), ("badge", ["item", "badges", 0, "value"]),
      ("rank", ["item", "rank", "value"]), ("section", ["item", "section", "value"]), ("body", ["detail", "body"]),
      ("field", ["detail", "fields", 1, "value"]), ("holder name", ["detail", "holder", "name"]),
      ("holder since", ["detail", "holder", "since"]), ("holder when", ["detail", "holder", "when", "path"]),
    ]
    return places.map { ManifestChange($0.0, $0.1, "$.parts[*].name", names: ["$.parts[*].name"]) }
  }()

  @Test(arguments: pathPlaces)
  func aPathWithAWildcardIsRefusedInEveryPlace(_ change: ManifestChange) throws {
    expectRefused(try change.manifest(), naming: change.named)
  }
}

// MARK: Browser sign-in and the session's server

@Suite struct ExtensionManifestOAuthTests {
  @Test func aManifestCanNameItsClientAndItsPort() throws {
    let server = try decode(oauthManifest, allowOAuth: true).server

    #expect(server.oauth?.clientId == "switchboard-desktop")
    #expect(server.oauth?.callbackPort == 8765)
    #expect(server.apiKey == nil)
  }

  static let accepted: [ManifestChange] = [
    .init("no oauth object", ["server", "oauth"], nil, in: oauthManifest),
    .init("an empty oauth object", ["server", "oauth"], [:], in: oauthManifest),
    .init("no port", ["server", "oauth", "callbackPort"], nil, in: oauthManifest),
    .init("the lowest port", ["server", "oauth", "callbackPort"], 1_024, in: oauthManifest),
    .init("the highest port", ["server", "oauth", "callbackPort"], 65_535, in: oauthManifest),
    .init("a client id of 1 character", ["server", "oauth", "clientId"], "a", in: oauthManifest),
    .init("a client id of 200 characters", ["server", "oauth", "clientId"], clientId(200), in: oauthManifest),
    .init("a client id with each symbol", ["server", "oauth", "clientId"], "aZ9._~:/@+=-", in: oauthManifest),
    .init("the session's server", ["sessionMcp"], true, in: oauthManifest),
  ]

  @Test(arguments: accepted)
  func aSignInInsideTheRulesDecodes(_ change: ManifestChange) throws {
    #expect(try decode(change.manifest(), allowOAuth: true).id == "acme.tickets")
  }

  private static func clientId(_ count: Int) -> JSON { .string(String(repeating: "c", count: count)) }

  static let refused: [ManifestChange] = {
    let clientIds: [(String, JSON)] = [
      ("empty", ""), ("a space", "acme app"), ("a variable", "${HOME}"), ("201 characters", clientId(201)),
      ("a newline at the end", "acme\n"), ("a quote", "acme\""), ("an ampersand", "acme&scope=admin"),
      ("a letter with an accent", "acm\u{E9}"), ("a Kelvin sign", "acme\u{212A}"),
      ("a full-width digit", "acme\u{FF11}"), ("a number", 7),
      ("null", .null),
    ]
    let ports: [(String, JSON)] = [
      ("port 80", 80), ("port 0", 0), ("port 1023", 1_023), ("port 65536", 65_536), ("a negative port", -1),
      ("half a port", 8_765.5), ("a port as text", "8765"), ("null", .null),
    ]
    let badClientIds: [ManifestChange] = clientIds.map {
      ManifestChange(
        "client id: \($0.0)", ["server", "oauth", "clientId"], $0.1, names: ["server.oauth.clientId"], in: oauthManifest
      )
    }
    let badPorts: [ManifestChange] = ports.map {
      ManifestChange(
        "port: \($0.0)", ["server", "oauth", "callbackPort"], $0.1, names: ["server.oauth.callbackPort"],
        in: oauthManifest)
    }
    let others: [ManifestChange] = [
      .init(
        "an unknown key", ["server", "oauth", "surprise"], "x", names: ["server.oauth.surprise"], in: oauthManifest),
      .init(
        "a client secret", ["server", "oauth", "clientSecret"], "x", names: ["server.oauth.clientSecret"],
        in: oauthManifest),
      .init("a port without a client", ["server", "oauth", "clientId"], nil, names: ["clientId"], in: oauthManifest),
      .init("oauth that is text", ["server", "oauth"], "x", names: ["server.oauth"], in: oauthManifest),
      .init("oauth with the auth none", ["server", "auth"], "none", names: ["server.oauth"], in: oauthManifest),
      .init(
        "an empty oauth object with the auth none", ["server", "oauth"], [:], names: ["server.oauth"],
        in: smallManifest),
      .init(
        "oauth with the auth apiKey", ["server", "oauth"], ["clientId": "acme"], names: ["server.oauth"]),
      .init(
        "apiKey with the auth oauth", ["server", "apiKey"], ["header": "X-Acme-Key", "setting": "token"],
        names: ["apiKey"], in: oauthManifest),
      .init(
        "a secret setting", ["settings"], [["key": "token", "label": "API key", "type": "secret"]], names: ["token"],
        in: oauthManifest),
    ]
    return badClientIds + badPorts + others
  }()

  @Test(arguments: refused)
  func aSignInThatBreaksARuleIsRefusedByName(_ change: ManifestChange) throws {
    expectRefused(try change.manifest(), naming: change.named, allowOAuth: true)
  }

  /// The base manifests pass, so each refusal above comes from its one change.
  @Test(arguments: [oauthManifest, bareOAuthManifest])
  func aBrowserSignInNeedsTheInternalSwitch(_ json: JSON) throws {
    #expect(try decode(json, allowOAuth: true).id == "acme.tickets")
    for allowLoopback in [false, true] {
      let error = #expect(throws: APIError.self) {
        try ExtensionManifest(text: json.text, allowLoopback: allowLoopback)
      }
      #expect(error?.description.contains("oauth isn't supported yet") == true)
    }
  }

  // MARK: sessionMcp

  @Test(arguments: [(nil, false), (false, false), (true, true)] as [(JSON?, Bool)])
  func sessionMcpIsOffUnlessTheManifestTurnsItOn(_ value: JSON?, _ expected: Bool) throws {
    #expect(try decode(smallManifest.replacing(["sessionMcp"], with: value)).sessionMcp == expected)
    #expect(
      try decode(oauthManifest.replacing(["sessionMcp"], with: value), allowOAuth: true).sessionMcp == expected)
  }

  @Test(arguments: ["yes", "true", 1, 0, .null, [], [:]] as [JSON])
  func sessionMcpThatIsNotTrueOrFalseIsRefused(_ value: JSON) {
    expectRefused(smallManifest.replacing(["sessionMcp"], with: value), naming: ["sessionMcp"])
  }

  @Test func anAPIKeyServerCanSayThatSessionsDoNotGetIt() throws {
    #expect(try !decode(fullManifest.replacing(["sessionMcp"], with: false)).sessionMcp)
  }
}

// MARK: Placeholders

/// A place in the manifest that holds a template.
enum TemplatePlace: String, CaseIterable, Sendable {
  case listArgs, viewArgs, detailArgs, actionArgs, branch, prompt

  var path: [ManifestStep] {
    switch self {
    case .listArgs: ["list", "args", "extra"]
    case .viewArgs: ["list", "views", 0, "args", "extra"]
    case .detailArgs: ["detail", "args", "extra"]
    case .actionArgs: ["actions", 0, "args", "extra"]
    case .branch: ["start", "branch"]
    case .prompt: ["start", "prompt"]
    }
  }

  var allowed: Set<String> {
    let item: Set = ["item.id", "item.slug", "item.url", "item.repo"]
    return switch self {
    case .listArgs, .viewArgs: ["setting.team"]
    case .detailArgs, .actionArgs: item.union(["setting.team"])
    case .branch: item
    case .prompt: item.union(["setting.team", "title", "url", "body"])
    }
  }
}

@Suite struct ExtensionManifestPlaceholderTests {
  static let known = TemplatePlace.prompt.allowed.sorted()
  static let argumentPlaces: [TemplatePlace] = [.listArgs, .viewArgs, .detailArgs, .actionArgs]

  @Test(arguments: TemplatePlace.allCases, known)
  func aPlaceholderIsAcceptedOnlyWhereItsValueExists(_ place: TemplatePlace, _ name: String) throws {
    let json = fullManifest.replacing(place.path, with: .string("x {\(name)} y"))

    if place.allowed.contains(name) {
      #expect(try decode(json).id == "acme.tickets")
    } else {
      expectRefused(json, naming: [name])
    }
  }

  @Test(
    arguments: TemplatePlace.allCases,
    ["surprise", "item.title", "setting.ghost", "pr.url", "session.id", "session.name", "session.branch", "link.token"])
  func anUnknownPlaceholderIsRefusedInEveryPlace(_ place: TemplatePlace, _ name: String) {
    expectRefused(fullManifest.replacing(place.path, with: .string("x {\(name)} y")), naming: [name])
  }

  @Test(arguments: TemplatePlace.allCases)
  func aSecretIsRefusedInEveryTemplate(_ place: TemplatePlace) {
    expectRefused(fullManifest.replacing(place.path, with: "{setting.token}"), naming: ["token"])
  }

  @Test func aSecretThatAViewNeedsIsStillRefusedInItsArguments() {
    let view: JSON = ["id": "open", "title": "Open", "args": ["key": "{setting.token}"], "needs": ["token"]]

    expectRefused(fullManifest.replacing(["list", "views", 0], with: view), naming: ["token"])
  }

  /// The base manifest's second view uses the optional setting and lists it in `needs`.
  @Test(arguments: TemplatePlace.allCases)
  func anOptionalSettingIsRefusedOutsideAViewThatNeedsIt(_ place: TemplatePlace) {
    expectRefused(fullManifest.replacing(place.path, with: "{setting.region}"), naming: ["region"])
  }

  @Test func aViewThatDropsItsNeedForAnOptionalSettingIsRefused() {
    expectRefused(fullManifest.replacing(["list", "views", 1, "needs"], with: nil), naming: ["region"])
  }

  @Test(arguments: argumentPlaces)
  func aPlaceholderDeepInTheArgumentsIsChecked(_ place: TemplatePlace) {
    let deep: JSON = ["filters": [["any": ["fine", "{surprise}"]]]]

    expectRefused(fullManifest.replacing(place.path, with: deep), naming: ["surprise"])
  }

  @Test(arguments: argumentPlaces)
  func aGoodPlaceholderDeepInTheArgumentsIsAccepted(_ place: TemplatePlace) throws {
    let deep: JSON = ["filters": [["any": ["fine", "{setting.team}"]], 7, true, .null]]

    #expect(try decode(fullManifest.replacing(place.path, with: deep)).id == "acme.tickets")
  }
}

// MARK: Paths

@Suite struct JSONPathTests {
  private let json: JSON = [
    "name": "door", "size": ["width": 80], "parts": [["name": "hinge"], ["name": "lock"]], "grid": [[1, 2], [3, 4]],
  ]

  @Test(
    arguments: [
      ("$.name", "door"), ("$.size", ["width": 80]), ("$.size.width", 80), ("$.parts[1]", ["name": "lock"]),
      ("$.parts[0].name", "hinge"), ("$.grid[1][0]", 3),
    ] as [(String, JSON)])
  func aPathWalksNamesAndIndexes(_ path: String, _ value: JSON) throws {
    #expect(try JSONPath(path).value(in: json) == value)
  }

  @Test func aPathCanStartWithAnIndex() throws {
    #expect(try JSONPath("$[1].name").value(in: [["name": "a"], ["name": "b"]]) == "b")
  }

  @Test(arguments: [
    "$.ghost", "$.size.ghost", "$.name.ghost", "$.parts[2]", "$.parts.name", "$.size[0]", "$.name[0]",
    "$.ghost.name", "$.ghost[0]",
  ])
  func aPathThatFindsNothingGivesNil(_ path: String) throws {
    #expect(try JSONPath(path).value(in: json) == nil)
    #expect(try JSONPath(path).text(in: json) == nil)
  }

  @Test(arguments: [
    Named("empty", ""), Named("no root", "name"), Named("a dot and no root", ".name"),
    Named("no dot after the root", "$name"), Named("a dot and no name", "$."), Named("a trailing dot", "$.name."),
    Named("a descent", "$..name"), Named("a wildcard name", "$.*"), Named("a wildcard index", "$.parts[*]"),
    Named("a wildcard in the middle", "$.parts[*].name"), Named("a filter", "$.parts[?(@.name == 'lock')]"),
    Named("an expression", "$.parts[(@.length-1)]"), Named("a slice", "$.parts[0:1]"),
    Named("a union", "$.parts[0,1]"), Named("a negative index", "$.parts[-1]"),
    Named("a quoted name", "$['name']"), Named("an index with no number", "$.parts[]"),
    Named("an index that is a name", "$.parts[first]"), Named("an open bracket", "$.parts[0"),
    Named("a name right after an index", "$.parts[0]name"),
  ])
  func aPathWithAnythingElseIsRefusedByName(_ path: Named<String>) throws {
    let error = #expect(throws: APIError.self) { try JSONPath(path.value) }

    let message = try #require(error).description
    #expect(path.value.isEmpty || message.contains(path.value), "\(message)")
  }

  @Test func anIndexThatNoIntHoldsIsRefused() {
    #expect(throws: APIError.self) { try JSONPath("$.parts[99999999999999999999]") }
  }

  @Test(
    arguments: [
      ("door", "door"), (42, "42"), (0, "0"), (-7, "-7"), (1.5, "1.5"), (1_000_000, "1000000"),
      (9_007_199_254_740_991, "9007199254740991"), (true, "true"), (false, "false"),
    ] as [(JSON, String)])
  func aScalarReadsAsText(_ value: JSON, _ text: String) throws {
    #expect(try JSONPath("$.value").text(in: ["value": value]) == text)
  }

  @Test(arguments: [.null, [], ["a"], [:], ["a": "b"], 9_007_199_254_740_992, -9_007_199_254_740_992] as [JSON])
  func nullAnArrayAnObjectAndAnInexactNumberHaveNoText(_ value: JSON) throws {
    #expect(try JSONPath("$.value").text(in: ["value": value]) == nil)
  }
}

// MARK: Mapping

@Suite struct ExtensionManifestMappingTests {
  @Test func aRowMapsToAnItem() throws {
    let item = try #require(try decode(fullManifest).item(from: row))

    var expected = WorkItem(
      source: "acme.tickets", id: "T-12", title: "Fix the door", url: "https://tickets.example.com/T-12",
      caption: ["T-12", "hinge"], badges: [.init(text: "high", tone: .critical)], status: "open", section: "To do",
      repo: "acme/doors", createdAt: "2026-12-01T10:00:00Z", updatedAt: "2026-12-02T10:00:00Z")
    expected.rank = item.rank
    #expect(item == expected)
  }

  @Test func aNumberIsAnIdAsText() throws {
    #expect(try decode(fullManifest).item(from: row.replacing(["key"], with: 12))?.id == "12")
  }

  @Test(
    arguments: [
      Named("missing", nil), Named("null", .null), Named("empty", ""), Named("an object", ["n": 12]),
      Named("a list", ["T-12"]), Named("two lines", "T\n12"), Named("a leading space", " T-12"),
      Named("over 200 characters", .string(String(repeating: "a", count: 201))),
    ] as [Named<JSON?>])
  func aRowWithoutAUsableIdIsNoItem(_ id: Named<JSON?>) throws {
    #expect(try decode(fullManifest).item(from: row.replacing(["key"], with: id.value)) == nil)
  }

  @Test(arguments: [.null, "T-12", 7, ["T-12"]] as [JSON])
  func aRowThatIsNotAnObjectIsNoItem(_ row: JSON) throws {
    #expect(try decode(fullManifest).item(from: row) == nil)
  }

  @Test func aRowThatLacksTheOtherValuesIsAnItemWithoutThem() throws {
    let item = try #require(try decode(fullManifest).item(from: ["key": "T-12", "summary": "Fix the door"]))

    #expect(item.url == nil && item.repo == nil && item.status == nil && item.section == nil)
    #expect(item.createdAt == nil && item.updatedAt == nil)
    #expect(item.caption == ["T-12"])
    #expect(item.badges == [])
  }

  @Test func aManifestThatMapsOnlyTheIdAndTheTitleGivesAPlainItem() throws {
    let item = try decode(smallManifest).item(from: row)

    #expect(item == WorkItem(source: "acme.tickets", id: "T-12", title: "Fix the door"))
  }

  @Test(arguments: [("high", .critical), ("low", .info), ("medium", .neutral)] as [(String, WorkItem.Badge.Tone)])
  func aBadgeTakesTheToneOfItsValueOrNone(_ priority: String, _ tone: WorkItem.Badge.Tone) throws {
    let item = try decode(fullManifest).item(from: row.replacing(["priority"], with: .string(priority)))

    #expect(item?.badges == [.init(text: priority, tone: tone)])
  }

  @Test(arguments: [("open", "To do"), ("doing", "In progress")])
  func aSectionTakesTheTitleOfItsValue(_ state: String, _ title: String) throws {
    let item = try decode(fullManifest).item(from: row.replacing(["state"], with: .string(state)))

    #expect(item?.section == title)
    #expect(item?.status == state)
  }

  /// The rank's order names high, medium, and low.
  @Test func rowsSortInTheRanksOrderWithTheOthersLast() throws {
    let manifest = try decode(fullManifest)
    let priorities: [JSON?] = [nil, "low", "medium", "high"]
    let items = try priorities.map { priority in
      try #require(
        manifest.item(from: ["key": priority ?? "none", "summary": "x", "priority": priority ?? .null]))
    }
    let unlisted = try #require(manifest.item(from: ["key": "urgent", "summary": "x", "priority": "urgent"]))

    let ids = WorkItems.ranked([unlisted] + items).map(\.id)

    #expect(ids.prefix(3) == ["high", "medium", "low"])
  }
}

// MARK: Detail

@Suite struct ExtensionManifestDetailTests {
  private let answer: JSON =
    row
    .replacing(["text"], with: "The door sticks.").replacing(["reporter"], with: "Ana")
    .replacing(["votes"], with: 3).replacing(["owner"], with: "Bo")
    .replacing(["ownedAt"], with: "2026-12-03T10:00:00Z")

  private func cached(_ manifest: ExtensionManifest) throws -> WorkItem { try #require(manifest.item(from: row)) }

  @Test func anAnswerMapsToADetail() throws {
    let manifest = try decode(fullManifest)
    let item = try cached(manifest)

    let detail = try manifest.detail(id: "T-12", answer: answer, cached: nil)

    #expect(detail.item == item)
    #expect(detail.body == "The door sticks.")
    #expect(detail.fields == [.init(label: "Reporter", value: "Ana"), .init(label: "Votes", value: "3")])
  }

  @Test func theCachedRowFillsWhatTheAnswerLacks() throws {
    let manifest = try decode(fullManifest)
    let cached = try cached(manifest)

    let detail = try manifest.detail(id: "T-12", answer: ["key": "T-12", "text": "It sticks."], cached: cached)

    #expect(detail.item == cached)
    #expect(detail.body == "It sticks.")
  }

  @Test func theAnswersValuesWinOverTheCachedRow() throws {
    let manifest = try decode(fullManifest)
    var expected = try cached(manifest)
    expected.title = "Fix the gate"

    let detail = try manifest.detail(
      id: "T-12", answer: ["key": "T-12", "summary": "Fix the gate"], cached: cached(manifest))

    #expect(detail.item == expected)
  }

  @Test func anAnswerWithoutAnIdIsTheItemThatWasAskedFor() throws {
    let manifest = try decode(fullManifest)

    let detail = try manifest.detail(id: "T-12", answer: ["text": "It sticks."], cached: cached(manifest))

    #expect(detail.item.id == "T-12")
    #expect(detail.body == "It sticks.")
  }

  @Test(arguments: [nil, .null] as [JSON?])
  func anAnswerWithoutAnIdStillChangesTheItem(_ id: JSON?) throws {
    let manifest = try decode(fullManifest)
    var bare = try cached(manifest)
    bare.repo = nil
    let answer: JSON = ["summary": "Fix the gate", "project": ["repo": "acme/gates"]]

    let detail = try manifest.detail(
      id: "T-12", answer: answer.replacing(["key"], with: id), cached: bare)

    var expected = bare
    expected.title = "Fix the gate"
    expected.repo = "acme/gates"
    #expect(detail.item == expected)
  }

  @Test func anAnswerWithoutAnIdOrARowIsRefused() throws {
    let manifest = try decode(fullManifest)

    #expect(throws: APIError.self) { try manifest.detail(id: "T-12", answer: ["text": "It sticks."], cached: nil) }
  }

  @Test(arguments: [true, false])
  func anAnswerThatNamesAnotherItemIsRefused(_ hasCachedRow: Bool) throws {
    let manifest = try decode(fullManifest)
    let cached = try hasCachedRow ? cached(manifest) : nil

    let error = #expect(throws: APIError.self) {
      try manifest.detail(id: "T-12", answer: answer.replacing(["key"], with: "T-99"), cached: cached)
    }

    #expect(error?.description.contains("T-") == true)
  }

  @Test func aNumberAndItsTextNameOneItem() throws {
    let detail = try decode(fullManifest).detail(id: "12", answer: answer.replacing(["key"], with: 12), cached: nil)

    #expect(detail.item.id == "12")
  }

  @Test func aFieldWithoutAValueIsLeftOut() throws {
    let detail = try decode(fullManifest).detail(
      id: "T-12", answer: answer.replacing(["reporter"], with: nil), cached: nil)

    #expect(detail.fields == [.init(label: "Votes", value: "3")])
  }

  // MARK: Holder

  @Test func anItemWhoseConditionMatchesHasItsHolder() throws {
    let detail = try decode(fullManifest).detail(
      id: "T-12", answer: answer.replacing(["state"], with: "doing"), cached: nil)

    #expect(detail.holder?.name == "Bo")
    #expect(detail.holder?.since == "2026-12-03T10:00:00Z")
  }

  @Test(arguments: ["open", nil, "DOING"] as [JSON?])
  func anItemWhoseConditionDoesNotMatchHasNoHolder(_ state: JSON?) throws {
    let detail = try decode(fullManifest).detail(
      id: "T-12", answer: answer.replacing(["state"], with: state), cached: nil)

    #expect(detail.holder == nil)
  }

  @Test func aHolderWithoutANameIsNone() throws {
    let unowned = answer.replacing(["state"], with: "doing").replacing(["owner"], with: .null)

    #expect(try decode(fullManifest).detail(id: "T-12", answer: unowned, cached: nil).holder == nil)
  }

  @Test func aHolderWithoutAConditionIsAlwaysRead() throws {
    let manifest = try decode(fullManifest.replacing(["detail", "holder", "when"], with: nil))

    #expect(try manifest.detail(id: "T-12", answer: answer, cached: nil).holder?.name == "Bo")
  }
}

// MARK: Permissions

@Suite struct ExtensionPermissionsTests {
  private func hash(_ json: JSON) throws -> String {
    try decode(json, allowOAuth: true).permissions.hash
  }

  @Test func theHashIs64HexDigits() throws {
    #expect(try hash(fullManifest).wholeMatch(of: #/[0-9a-f]{64}/#) != nil)
  }

  /// Users have approvals stored under these hashes. A changed hash asks each of them again.
  static let storedHashes: [Named<(manifest: JSON, hash: String)>] = [
    Named("small", (smallManifest, "4d007ac00149dce22b02846714b907cd880f9ea02b515e285bdfa52fb70dfd10")),
    Named("full", (fullManifest, "b8e81d1c3a04f08c886d9367aa8baa56509df0f8d8bd8839f4b10c8dc9907cce")),
    Named("with a key", (withKey, "6eb1fcb9e2ffa61876665b47ef46a72912a04a5b0050f32921eef85ccbdcbd56")),
  ]

  @Test(arguments: storedHashes)
  func aStoredApprovalKeepsItsHash(_ stored: Named<(manifest: JSON, hash: String)>) throws {
    let hash = try hash(stored.value.manifest)

    #expect(hash == stored.value.hash)
  }

  static let permissionChanges: [ManifestChange] = [
    .init("the server", ["server", "url"], "https://other.example.com/mcp"),
    .init("the path on the server", ["server", "url"], "https://tickets.example.com/admin"),
    .init("the port", ["server", "url"], "https://tickets.example.com:8443/mcp"),
    .init("the key's header", ["server", "apiKey", "header"], "Authorization"),
    .init("the list tool", ["list", "tool"], "find_tickets"),
    .init("a list argument", ["list", "args", "sort"], "size"),
    .init("a new list argument", ["list", "args", "extra"], true),
    .init("no list arguments", ["list", "args"], nil),
    .init("the paging offset's argument", ["list", "paging", "offset"], "start"),
    .init("a view's argument", ["list", "views", 0, "args", "state"], "closed"),
    .init("a value deep in a view's arguments", ["list", "views", 1, "args", "regions", 0], "north"),
    .init(
      "a view with other arguments", ["list", "views", 2], ["id": "all", "title": "All", "args": ["state": "any"]]),
    .init("the detail tool", ["detail", "tool"], "read_ticket"),
    .init("a detail argument", ["detail", "args", "key"], "{item.slug}"),
    .init("an action's tool", ["actions", 0, "tool"], "delete_ticket"),
    .init("an action's argument", ["actions", 1, "args", "by"], 2),
    .init("an argument's type", ["actions", 1, "args", "by"], "1"),
    .init("an action that no longer asks first", ["actions", 0, "confirm"], nil),
    .init("a new action", ["actions", 2], ["id": "drop", "title": "Drop", "tool": "drop_ticket"]),
    .init("one action less", ["actions", 1], nil),
    .init("the start prompt", ["start", "prompt"], "Close {title}."),
    .init("none to a browser sign-in", ["server", "auth"], "oauth", in: smallManifest),
    .init("a new client id", ["server", "oauth"], ["clientId": "acme-app"], in: bareOAuthManifest),
    .init("another client id", ["server", "oauth", "clientId"], "acme-app", in: oauthManifest),
    .init("no client id and no port", ["server", "oauth"], nil, in: oauthManifest),
    .init(
      "a new port", ["server", "oauth", "callbackPort"], 8765,
      in: oauthManifest.replacing(["server", "oauth", "callbackPort"], with: nil)),
    .init("another port", ["server", "oauth", "callbackPort"], 8766, in: oauthManifest),
    .init("no port", ["server", "oauth", "callbackPort"], nil, in: oauthManifest),
    .init("the session's server without a sign-in", ["sessionMcp"], true, in: smallManifest),
    .init("the session's server with a sign-in", ["sessionMcp"], true, in: oauthManifest),
  ]

  @Test(arguments: permissionChanges)
  func theHashChangesWithEachPermission(_ change: ManifestChange) throws {
    #expect(try hash(change.manifest()) != hash(change.base))
  }

  @Test func theHashChangesWithTheSignInKind() throws {
    #expect(try hash(withKey) != hash(smallManifest))
  }

  @Test func theHashChangesWhenTwoActionsSwapTheirTools() throws {
    let swapped = fullManifest.replacing(["actions", 0, "tool"], with: "bump_ticket")
      .replacing(["actions", 1, "tool"], with: "close_ticket")

    #expect(try hash(swapped) != hash(fullManifest))
  }

  static let otherChanges: [ManifestChange] = [
    .init("the version", ["version"], "2.0.0"), .init("the name", ["name"], "Acme Tickets"),
    .init("a view's title", ["list", "views", 0, "title"], "Still open"),
    .init("an item path", ["item", "title"], "$.headline"),
    .init("sessionMcp false without a sign-in", ["sessionMcp"], false, in: smallManifest),
    .init("sessionMcp false with an API key", ["sessionMcp"], false),
    .init("sessionMcp false with a browser sign-in", ["sessionMcp"], false, in: oauthManifest),
    .init("an empty oauth object", ["server", "oauth"], [:], in: bareOAuthManifest),
  ]

  @Test(arguments: otherChanges)
  func theHashStaysForAChangeThatGrantsNothing(_ change: ManifestChange) throws {
    #expect(try hash(change.manifest()) == hash(change.base))
  }

  @Test func theHashStaysForAnotherLayoutOfTheSameFile() throws {
    let members = try #require(fullManifest.object).sorted { $0.key > $1.key }
      .map { "\(JSON.string($0.key).text): \($0.value.text)" }
    let reversed = "{\n" + members.joined(separator: ",\n") + "\n}"
    try #require(reversed != fullManifest.text)

    #expect(try ExtensionManifest(text: reversed).permissions.hash == hash(fullManifest))
    #expect(try ExtensionManifest(text: fullManifest.prettyText).permissions.hash == hash(fullManifest))
  }

  @Test func permissionsKeepTheirHashThroughJSON() throws {
    let permissions = try decode(fullManifest).permissions

    let read = try JSONCoding.convert(permissions, to: ExtensionPermissions.self)

    #expect(read == permissions)
    #expect(read.hash == permissions.hash)
  }

  @Test func aBrowserSignInAndASessionsServerKeepTheirHashThroughJSON() throws {
    let json = oauthManifest.replacing(["sessionMcp"], with: true)
    let permissions = try decode(json, allowOAuth: true).permissions

    let read = try JSONCoding.convert(permissions, to: ExtensionPermissions.self)

    #expect(read == permissions)
    #expect(read.hash == permissions.hash)
  }

  /// An approval from before these fields holds neither key.
  @Test(arguments: [smallManifest, fullManifest, withKey])
  func aManifestWithoutTheNewPowersEncodesNoKeyForThem(_ json: JSON) throws {
    let permissions = try decode(json).permissions

    let encoded = try JSONCoding.convert(permissions, to: JSON.self)

    #expect(encoded["signIn"] == nil)
    #expect(encoded["sessionServer"] == nil)
  }

  @Test func theLinesNameTheBrowserSignInAndItsClient() throws {
    let lines = try decode(oauthManifest, allowOAuth: true).permissions.lines

    #expect(
      lines.contains { $0.hasPrefix("sign-in: in the browser") && $0.contains("switchboard-desktop") }, "\(lines)")
  }

  @Test func theLinesSayBrowserForASignInWithoutAClient() throws {
    let lines = try decode(bareOAuthManifest, allowOAuth: true).permissions.lines

    #expect(lines.contains { $0.hasPrefix("sign-in: in the browser") }, "\(lines)")
    #expect(!lines.contains("sign-in: none"), "\(lines)")
    #expect(!lines.contains { $0.contains("port") }, "\(lines)")
  }

  /// A changed port asks for the approval again, so the user has to see it.
  @Test func theLinesNameTheCallbackPort() throws {
    let lines = try decode(oauthManifest, allowOAuth: true).permissions.lines

    #expect(lines.contains { $0.hasPrefix("sign-in: ") && $0.contains("port 8765") }, "\(lines)")
  }

  @Test(arguments: [true, false])
  func theLinesSayWhenASessionGetsTheServer(_ sessionMcp: Bool) throws {
    let json = smallManifest.replacing(["sessionMcp"], with: .bool(sessionMcp))
    let line =
      "sessions: each session that you start from it on this Mac gets this server, with every tool that it has, and signs in itself"

    #expect(try decode(json).permissions.lines.contains(line) == sessionMcp)
  }

  @Test(arguments: [
    "https://tickets.example.com/mcp", "X-Acme-Key", "list_tickets", "get_ticket", "close_ticket", "bump_ticket",
  ])
  func theLinesNameTheServerTheHeaderAndEachTool(_ text: String) throws {
    let lines = try decode(fullManifest).permissions.lines

    #expect(lines.contains { $0.contains(text) }, "\(lines)")
  }

  @Test func theLinesShowEachCallsArgumentsAndThePrompt() throws {
    let lines = try decode(fullManifest).permissions.lines
    let writes = try #require(lines.firstIndex(of: "tools that write:"))

    #expect(lines[..<writes].contains(#"  get_ticket {"key":"{item.id}"}, when sbd shows an item"#), "\(lines)")
    #expect(
      lines[writes...].contains(#"  close_ticket {"key":"{item.id}"}, when you choose Close and confirm it"#),
      "\(lines)")
    #expect(lines.contains("  Fix {title} at {url}."), "\(lines)")
    #expect(lines.contains("  {body}"), "\(lines)")
  }
}

@Suite struct WorkItemListTests {
  @Test(
    arguments: [
      (false, 9, nil), (true, 9, "Showing the first 1 of 9 items."),
      (true, 1, "Showing the first 1 items. There may be more."),
      (true, nil, "Showing the first 1 items. There may be more."),
    ] as [(Bool, Int?, String?)])
  func aCutListSaysHowMuchItShows(_ truncated: Bool, _ total: Int?, _ notice: String?) {
    let item = WorkItem(source: "acme.tickets", id: "T-1", title: "Fix the door")
    let list = WorkItemList(source: "acme.tickets", view: "all", items: [item], total: total, truncated: truncated)

    #expect(list.cutNotice == notice)
  }
}
