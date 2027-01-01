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

private let linkJSON: JSON = [
  "start": [["tool": "take_ticket", "args": ["key": "{item.id}", "note": "Switchboard: {session.name}"]]],
  "startToken": "$.claim.id",
  "takeover": [["tool": "take_over_ticket", "args": ["key": "{item.id}"]]],
  "pullRequest": [
    ["tool": "add_ticket_link", "args": ["key": "{item.id}", "url": "{pr.url}"]],
    ["tool": "note_ticket", "args": ["key": "{item.id}"]],
  ],
  "endWithPullRequest": [["tool": "review_ticket", "args": ["key": "{item.id}"]]],
  "endMerged": [["tool": "finish_ticket", "args": ["key": "{item.id}"]]],
  "endWithoutPullRequest": [["tool": "drop_ticket", "args": ["key": "{item.id}"]]],
]

/// `fullManifest` has a pinned hash, so it can't hold the `link`.
private let linkedManifest = fullManifest.replacing(["link"], with: linkJSON)

/// The full manifest with every key of `server` that says how sbd talks to it.
private let transportManifest = fullManifest.replacing(["server", "clientName"], with: "Acme Desk")
  .replacing(["server", "headers"], with: ["X-Project": "{setting.team}", "X-Mode": "cli"])
  .replacing(["server", "readHeaders"], with: ["X-Read-Only": "true"])
  .replacing(["server", "command"], with: ["tool": "exec", "argument": "command", "prefix": "call --json"])

/// The keys of `link` that hold calls.
private let linkEvents = [
  "start", "takeover", "pullRequest", "endWithPullRequest", "endMerged", "endWithoutPullRequest",
]

private let touchTicket: JSON = ["tool": "touch_ticket", "args": ["key": "{item.id}"]]

/// The full manifest with `touchTicket` as the one call of each event.
private func touching(_ events: [String]) -> JSON {
  fullManifest.replacing(
    ["link"], with: .object(Dictionary(uniqueKeysWithValues: events.map { ($0, JSON.array([touchTicket])) })))
}

private let row: JSON = [
  "key": "T-12", "summary": "Fix the door", "link": "https://tickets.example.com/T-12",
  "project": ["repo": "acme/doors"], "state": "open", "created": "2026-12-01T10:00:00Z",
  "changed": "2026-12-02T10:00:00Z", "labels": ["hinge", "paint"], "priority": "high",
]

/// The manifests and the row above, for the suites in other files.
enum ManifestSamples {
  static let full = fullManifest
  static let small = smallManifest
  static let linked = linkedManifest
  static let ticket = row
}

/// For a test that needs no settings.
extension ExtensionManifest {
  /// `settings` holds the values that `filled(_:)` gives.
  func item(from row: JSON, settings: [String: String] = [:]) -> WorkItem? {
    item(from: row, values: Self.values(settings: settings))
  }

  func detail(id: String, answer: JSON, cached: WorkItem?) throws -> WorkItemDetail {
    try detail(id: id, answer: answer, cached: cached, settings: [:])
  }

  func mark(id: String, answer: JSON) -> String? { mark(id: id, answer: answer, values: [:]) }
}

func decode(_ json: JSON, allowLoopback: Bool = false) throws -> ExtensionManifest {
  try ExtensionManifest(text: json.text, allowLoopback: allowLoopback)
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
  func replacing(_ path: [ManifestStep], with value: JSON?) -> JSON {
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
func expectRefused(
  _ json: JSON, naming texts: [String], allowLoopback: Bool = false, sourceLocation: SourceLocation = #_sourceLocation
) {
  let error = #expect(throws: APIError.self, sourceLocation: sourceLocation) {
    _ = try decode(json, allowLoopback: allowLoopback)
  }
  guard let message = error?.description else { return }
  for text in texts {
    #expect(message.contains(text), "\(message)", sourceLocation: sourceLocation)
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
    .init("every part of a link", ["link"], linkJSON),
    .init("a link without a start token", ["link", "startToken"], nil, in: linkedManifest),
    .init("a link without a start", ["link", "start"], nil, in: linkedManifest),
    .init("a link without a takeover", ["link", "takeover"], nil, in: linkedManifest),
    .init("a link with only a pull request's calls", ["link"], ["pullRequest": [touchTicket]], in: smallManifest),
    .init("a link's call without arguments", ["link", "start", 0, "args"], nil, in: linkedManifest),
  ]

  static let fiveCalls: [ManifestChange] = linkEvents.map { event -> ManifestChange in
    ManifestChange("5 calls in \(event)", ["link", .key(event)], calls(5), in: linkedManifest)
  }

  @Test(arguments: accepted + fiveCalls)
  func aManifestInsideTheRulesDecodes(_ change: ManifestChange) throws {
    #expect(try decode(change.manifest()).id == "acme.tickets")
  }

  private static func views(_ count: Int) -> JSON {
    .array((0..<count).map { ["id": .string("v\($0)"), "title": .string("View \($0)")] })
  }

  private static func calls(_ count: Int) -> JSON { .array(Array(repeating: touchTicket, count: count)) }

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
    let linkPlaces: [(String, [ManifestStep])] =
      [("link", ["link"])] + linkEvents.map { ("a call in link.\($0)", ["link", .key($0), 0]) }
    return places.map { change($0, $1, in: fullManifest) } + linkPlaces.map { change($0, $1, in: linkedManifest) }
      + [change("server.command", ["server", "command"], in: transportManifest)]

    func change(_ name: String, _ path: [ManifestStep], in base: JSON) -> ManifestChange {
      // The error names the key and the closest key of an object above it.
      let above: [String] = path.compactMap { if case .key(let key) = $0 { key } else { nil } }
      return ManifestChange(name, path + ["surprise"], "x", names: ["surprise"] + above.suffix(1), in: base)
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
      "stdio", ["server", "transport"], "stdio", names: ["stdio", "isn't supported yet"], in: smallManifest),
    .init(
      "an unknown sign-in", ["server", "auth"], "basic", names: ["basic", "none", "apiKey", "oauth"],
      in: smallManifest),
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

  static let brokenLinks: [ManifestChange] = [
    .init("an empty link", ["link"], [:], names: ["link"]),
    .init("only a start token", ["link"], ["startToken": "$.claim.id"], names: ["link"]),
    .init(
      "a start token without a start or a takeover", ["link"],
      ["startToken": "$.claim.id", "pullRequest": [touchTicket]], names: ["startToken"]),
    .init(
      "a start token that isn't a path", ["link", "startToken"], "claim.id", names: ["claim.id"], in: linkedManifest),
    .init(
      "a give-back without a start or a takeover", ["link"], ["endWithoutPullRequest": [touchTicket]],
      names: ["endWithoutPullRequest"]),
    .init("a give-back without a detail", ["detail"], nil, names: ["endWithoutPullRequest"], in: linkedManifest),
    .init(
      "a give-back without a holder", ["detail", "holder"], nil, names: ["endWithoutPullRequest", "holder"],
      in: linkedManifest),
  ]

  static let brokenCalls: [ManifestChange] = linkEvents.flatMap { event -> [ManifestChange] in
    let calls: [ManifestStep] = ["link", .key(event)]
    let place = "link.\(event)"
    let noObject: JSON = ["{item.id}"]
    return [
      ManifestChange("no calls in \(event)", calls, .array([]), names: [place], in: linkedManifest),
      ManifestChange("6 calls in \(event)", calls, Self.calls(6), names: [place], in: linkedManifest),
      ManifestChange(
        "a call without a tool in \(event)", calls + [0, "tool"], nil, names: [place + "[0].tool"], in: linkedManifest),
      ManifestChange(
        "arguments that aren't an object in \(event)", calls + [0, "args"], noObject, names: [place + "[0].args"],
        in: linkedManifest),
    ]
  }

  @Test(arguments: brokenLinks + brokenCalls)
  func aLinkThatBreaksARuleIsRefusedByName(_ change: ManifestChange) throws {
    expectRefused(try change.manifest(), naming: change.named)
  }

  static let hiddenNames: [ManifestChange] = [
    .init("list", ["list", "args", "dry_run\u{200B}"], true, names: ["list.args"]),
    .init("a view", ["list", "views", 0, "args", "dry_run\u{200B}"], true, names: ["list.views[0].args"]),
    .init("detail", ["detail", "args", "dry_run\u{200B}"], true, names: ["detail.args"]),
    .init("an action", ["actions", 0, "args", "dry_run\u{200B}"], true, names: ["actions[0].args"]),
    .init("paging", ["list", "paging", "offset"], "skip\u{FE0F}", names: ["list.paging.offset"]),
    .init("a tool", ["list", "tool"], "list_tickets\u{3164}", names: ["list.tool"]),
  ]

  static let hiddenInLinks: [ManifestChange] = linkEvents.flatMap { event -> [ManifestChange] in
    let call: [ManifestStep] = ["link", .key(event), 0]
    let place = "link.\(event)[0]"
    return [
      ManifestChange(
        "a tool in \(event)", call + ["tool"], "take\u{200B}", names: [place + ".tool"], in: linkedManifest),
      ManifestChange(
        "an argument's name in \(event)", call + ["args", "dry_run\u{200B}"], true, names: [place + ".args"],
        in: linkedManifest),
      ManifestChange(
        "an argument's value in \(event)", call + ["args", "key"], "T-1\u{202E}", names: [place + ".args.key"],
        in: linkedManifest),
    ]
  }

  @Test(arguments: hiddenNames + hiddenInLinks)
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
    let wildcard = "$.parts[*].name"
    return places.map { ManifestChange($0.0, $0.1, .string(wildcard), names: [wildcard]) } + [
      ManifestChange("start token", ["link", "startToken"], .string(wildcard), names: [wildcard], in: linkedManifest)
    ]
  }()

  @Test(arguments: pathPlaces)
  func aPathWithAWildcardIsRefusedInEveryPlace(_ change: ManifestChange) throws {
    expectRefused(try change.manifest(), naming: change.named)
  }
}

// MARK: Browser sign-in and the session's server

@Suite struct ExtensionManifestOAuthTests {
  @Test func aManifestCanNameItsClientAndItsPort() throws {
    let server = try decode(oauthManifest).server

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
    #expect(try decode(change.manifest()).id == "acme.tickets")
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
    expectRefused(try change.manifest(), naming: change.named)
  }

  /// The base manifests pass, so each refusal above comes from its one change.
  @Test(arguments: [oauthManifest, bareOAuthManifest], [false, true])
  func aBrowserSignInIsRead(_ json: JSON, _ allowLoopback: Bool) throws {
    #expect(try decode(json, allowLoopback: allowLoopback).server.oauth != nil)
  }

  // MARK: sessionMcp

  @Test(arguments: [(nil, false), (false, false), (true, true)] as [(JSON?, Bool)])
  func sessionMcpIsOffUnlessTheManifestTurnsItOn(_ value: JSON?, _ expected: Bool) throws {
    #expect(try decode(smallManifest.replacing(["sessionMcp"], with: value)).sessionMcp == expected)
    #expect(
      try decode(oauthManifest.replacing(["sessionMcp"], with: value)).sessionMcp == expected)
  }

  @Test(arguments: ["yes", "true", 1, 0, .null, [], [:]] as [JSON])
  func sessionMcpThatIsNotTrueOrFalseIsRefused(_ value: JSON) {
    expectRefused(smallManifest.replacing(["sessionMcp"], with: value), naming: ["sessionMcp"])
  }

  @Test func anAPIKeyServerCanSayThatSessionsDoNotGetIt() throws {
    #expect(try !decode(fullManifest.replacing(["sessionMcp"], with: false)).sessionMcp)
  }
}

// MARK: Headers, the client name, and the command tool

@Suite struct ExtensionManifestServerTests {
  static let headerSets = ["headers", "readHeaders"]

  /// `transportManifest` with only these headers in the set.
  private func manifest(_ set: String, _ headers: [String: JSON]) -> JSON {
    transportManifest.replacing(["server", .key(set)], with: .object(headers))
  }

  private static func headers(_ count: Int) -> [String: JSON] {
    Dictionary(uniqueKeysWithValues: (0..<count).map { ("X-Extra-\($0)", "1") })
  }

  // MARK: Accepted

  static let accepted: [ManifestChange] = [
    .init("every key of the transport", ["version"], "2.0.0", in: transportManifest),
    .init("only a client name", ["server", "clientName"], "Acme Desk", in: smallManifest),
    .init("only headers", ["server", "headers"], ["X-Mode": "cli"], in: smallManifest),
    .init("only headers of reads", ["server", "readHeaders"], ["X-Mode": "cli"], in: smallManifest),
    .init(
      "only a command", ["server", "command"], ["tool": "exec", "argument": "command", "prefix": "call --json"],
      in: smallManifest),
    .init("headers beside a browser sign-in", ["server", "headers"], ["X-Mode": "cli"], in: oauthManifest),
  ]

  @Test(arguments: accepted)
  func aTransportInsideTheRulesDecodes(_ change: ManifestChange) throws {
    #expect(try decode(change.manifest()).id == "acme.tickets")
  }

  @Test(
    arguments: headerSets,
    ["cli", "{setting.team}", "team {setting.team}/{setting.region}", "{setting.region}", "!\"#$%&'()*+,-./:;<=>?@~"])
  func aHeadersValueCanHoldPrintableASCIIAndSettings(_ set: String, _ value: String) throws {
    #expect(try decode(manifest(set, ["X-Extra": .string(value)])).id == "acme.tickets")
  }

  @Test(arguments: headerSets) func aValueOf500CharactersDecodesAndALongerOneIsRefused(_ set: String) throws {
    let longest = String(repeating: "x", count: 500)

    #expect(try decode(manifest(set, ["X-Extra": .string(longest)])).id == "acme.tickets")
    expectRefused(manifest(set, ["X-Extra": .string(longest + "x")]), naming: ["server.\(set).X-Extra", "500"])
  }

  /// An empty object adds nothing to approve.
  @Test(arguments: headerSets) func noHeadersInASetKeepTheHash(_ set: String) throws {
    let empty = smallManifest.replacing(["server", .key(set)], with: [:])
    let hash = try decode(empty).permissions.hash

    #expect(try hash == decode(smallManifest).permissions.hash)
  }

  @Test func aClientNameOf60CharactersAndACommandWithoutAPrefixDecode() throws {
    let name = String(repeating: "x", count: 60)

    let named = try decode(transportManifest.replacing(["server", "clientName"], with: .string(name)))
    let bare = try decode(transportManifest.replacing(["server", "command", "prefix"], with: nil))

    #expect(named.requests.clientName == name)
    let command = try #require(bare.requests.command)
    #expect(command.arguments(running: "close_ticket", ["key": "T-1"]) == ["command": #"close_ticket {"key":"T-1"}"#])
  }

  /// JSON leaves these line breaks unescaped, and a command is one line.
  @Test(arguments: ["\u{85}", "\u{2028}", "\u{2029}", "\n", "\r\n", "\u{B}", "\u{C}"])
  func aCommandIsOneLineWhateverTheArgumentsHold(_ lineBreak: String) throws {
    let args: JSON = ["no\(lineBreak)te": [.string("a\(lineBreak)b\\u2028")]]
    let command = try #require(try decode(transportManifest).requests.command)

    let text = try #require(command.arguments(running: "close_ticket", args)["command"]?.string)

    let start = "call --json close_ticket "
    try #require(text.hasPrefix(start))
    #expect(text.split(omittingEmptySubsequences: false) { $0.isNewline }.count == 1)
    #expect(JSON.parse(String(text.dropFirst(start.count))) == args)
  }

  // MARK: Filled in

  /// `region` is the optional setting.
  @Test func aHeaderIsLeftOutOnlyWithoutAnOptionalSetting() throws {
    let headers: JSON = ["X-Team": "{setting.team}", "X-Both": "{setting.team}/{setting.region}"]
    let manifest = try decode(transportManifest.replacing(["server", "headers"], with: headers))

    #expect(
      try manifest.headers(isRead: true, ["setting.team": "infra"]) == ["X-Team": "infra", "X-Read-Only": "true"])
    #expect(
      try manifest.headers(isRead: false, ["setting.team": "infra", "setting.region": "{setting.team}"])
        == ["X-Team": "infra", "X-Both": "infra/{setting.team}"])
    let error = #expect(throws: APIError.self) {
      try manifest.headers(isRead: false, ["setting.region": "north"])
    }
    #expect(error?.description.contains("{setting.team}") == true)
  }

  @Test(arguments: headerSets) func tenHeadersDecode(_ set: String) throws {
    #expect(try decode(manifest(set, Self.headers(10))).id == "acme.tickets")
  }

  // MARK: Refused headers

  @Test(arguments: headerSets) func anEleventhHeaderIsRefused(_ set: String) {
    expectRefused(manifest(set, Self.headers(11)), naming: ["server.\(set)", "10"])
  }

  @Test(
    arguments: headerSets,
    [
      "Accept", "Content-Type", "Content-Length", "Host", "Connection", "Transfer-Encoding", "Mcp-Session-Id",
      "MCP-Protocol-Version", "host", "CONTENT-TYPE",
    ])
  func aHeaderThatHTTPOrMCPOwnsIsRefused(_ set: String, _ header: String) {
    expectRefused(manifest(set, [header: "x"]), naming: ["server.\(set)", header])
  }

  @Test(arguments: headerSets, ["X-Acme-Key", "x-acme-key"])
  func theHeaderOfTheAPIKeyIsRefused(_ set: String, _ header: String) {
    expectRefused(manifest(set, [header: "x"]), naming: ["server.\(set)", header])
  }

  /// The sign-in's token goes there.
  @Test(arguments: headerSets, ["Authorization", "AUTHORIZATION"])
  func theHeaderOfTheBrowserSignInIsRefused(_ set: String, _ header: String) {
    expectRefused(
      oauthManifest.replacing(["server", .key(set)], with: [header: "x"]), naming: ["server.\(set)", header])
  }

  @Test(arguments: headerSets) func oneNameInTwoCasesIsRefused(_ set: String) {
    expectRefused(manifest(set, ["X-Extra": "1", "x-extra": "2"]), naming: ["server.\(set)", "x-extra"])
  }

  /// A read sends both sets, so one of the two values would win.
  @Test(arguments: ["X-Mode", "x-mode"]) func oneNameInBothSetsIsRefused(_ header: String) {
    expectRefused(manifest("readHeaders", [header: "x"]), naming: ["X-Mode"])
  }

  static let badNames = [
    Named("empty", ""), Named("a space", "X Extra"), Named("a colon", "X-Extra:"), Named("an accent", "X-\u{C9}tra"),
    Named("a line break", "X-Extra\r\nX-Other"), Named("an invisible character", "X-Extra\u{200B}"),
    Named("a Kelvin sign", "X-\u{212A}ey"),
  ]

  @Test(arguments: headerSets, badNames)
  func aNameThatNoHeaderCanHaveIsRefused(_ set: String, _ name: Named<String>) {
    expectRefused(manifest(set, [name.value: "x"]), naming: ["server.\(set)"])
  }

  static let badValues: [Named<JSON>] = [
    Named("an accent", "caf\u{E9}"), Named("a line feed", "a\nX-Other: b"), Named("a line break", "a\r\nX-Other: b"),
    Named("a tab", "a\tb"), Named("a delete", "a\u{7F}b"), Named("an invisible character", "a\u{200B}b"),
    Named("a full-width digit", "\u{FF11}"), Named("an accent beside a setting", "{setting.team}\u{E9}"),
    Named("no text", ""), Named("a number", 7), Named("true", true), Named("null", .null), Named("a list", ["x"]),
  ]

  @Test(arguments: headerSets, badValues)
  func aValueThatIsNotPrintableASCIIIsRefused(_ set: String, _ value: Named<JSON>) {
    expectRefused(manifest(set, ["X-Extra": value.value]), naming: ["server.\(set)", "X-Extra"])
  }

  /// `token` is the secret setting. A header is filled in for calls that are about no item.
  @Test(arguments: headerSets, ["setting.token", "setting.ghost", "item.id", "session.name", "link.token", "surprise"])
  func aPlaceholderThatIsNotAPlainSettingIsRefused(_ set: String, _ name: String) {
    expectRefused(manifest(set, ["X-Extra": .string("x {\(name)}")]), naming: [name])
  }

  @Test(arguments: headerSets, ["X-Mode: cli", ["X-Mode"], .null, 7] as [JSON])
  func headersThatAreNotAnObjectAreRefused(_ set: String, _ value: JSON) {
    expectRefused(transportManifest.replacing(["server", .key(set)], with: value), naming: ["server.\(set) isn't"])
  }

  // MARK: The client name and the command

  static let refused: [ManifestChange] = [
    .init(
      "a client name that is a number", ["server", "clientName"], 7, names: ["server.clientName isn't text"],
      in: transportManifest),
    .init(
      "an empty client name", ["server", "clientName"], "", names: ["server.clientName needs"], in: transportManifest),
    .init(
      "a client name of 61 characters", ["server", "clientName"], .string(String(repeating: "x", count: 61)),
      names: ["server.clientName needs", "60"], in: transportManifest),
    .init(
      "an empty prefix", ["server", "command", "prefix"], "", names: ["server.command.prefix"],
      in: transportManifest),
    .init(
      "a client name of two lines", ["server", "clientName"], "Acme\nDesk", names: ["server.clientName needs"],
      in: transportManifest),
    .init(
      "a client name with an invisible character", ["server", "clientName"], "Acme\u{200B}",
      names: ["server.clientName needs"], in: transportManifest),
    .init(
      "a command that is text", ["server", "command"], "exec", names: ["server.command isn't"], in: transportManifest),
    .init(
      "a command without a tool", ["server", "command", "tool"], nil, names: ["server.command.tool"],
      in: transportManifest),
    .init(
      "a command without an argument", ["server", "command", "argument"], nil, names: ["server.command.argument"],
      in: transportManifest),
    .init(
      "a prefix of two lines", ["server", "command", "prefix"], "call\n--json", names: ["server.command.prefix"],
      in: transportManifest),
    .init(
      "a prefix that is a number", ["server", "command", "prefix"], 7, names: ["server.command.prefix"],
      in: transportManifest),
  ]

  @Test(arguments: refused)
  func aTransportThatBreaksARuleIsRefusedByName(_ change: ManifestChange) throws {
    expectRefused(try change.manifest(), naming: change.named)
  }

  /// Every place that names an inner tool.
  static let toolPlaces: [Named<[ManifestStep]>] =
    [
      Named("the list", ["list", "tool"]), Named("the detail", ["detail", "tool"]),
      Named("an action", ["actions", 1, "tool"]), Named("the link's second call", ["link", "pullRequest", 1, "tool"]),
    ] + linkEvents.map { Named("link.\($0)", ["link", .key($0), 0, "tool"]) }

  static let linkedTransport = transportManifest.replacing(["link"], with: linkJSON)

  /// Each of these would end the tool's name in the command, or start its arguments.
  @Test(
    arguments: toolPlaces,
    [
      "close ticket", "close\"ticket", "close/ticket", "close{x}", "close;ticket", "cl\u{F4}se", "close\u{FF11}",
      "{item.id}",
    ])
  func aToolNameThatWouldBreakTheCommandIsRefused(_ place: Named<[ManifestStep]>, _ tool: String) {
    let json = Self.linkedTransport.replacing(place.value, with: .string(tool))

    expectRefused(json, naming: [tool])
  }

  @Test(arguments: toolPlaces)
  func aToolNameOfPlainCharactersIsAcceptedWithACommand(_ place: Named<[ManifestStep]>) throws {
    let json = Self.linkedTransport.replacing(place.value, with: "Close-ticket_2.v1")

    #expect(try decode(json).id == "acme.tickets")
  }

  @Test(arguments: toolPlaces)
  func anyToolNameIsAcceptedWithoutACommand(_ place: Named<[ManifestStep]>) throws {
    let json = linkedManifest.replacing(place.value, with: "close ticket/2")

    #expect(try decode(json).id == "acme.tickets")
  }
}

// MARK: Placeholders

/// A place in the manifest that holds a template.
enum TemplatePlace: String, CaseIterable, Sendable {
  case listArgs, viewArgs, detailArgs, actionArgs, branch, prompt, note
  case linkStart, linkTakeover, linkPullRequest, linkEndWithPullRequest, linkEndMerged, linkEndWithoutPullRequest

  static let afterTheStart: [TemplatePlace] = [
    .linkPullRequest, .linkEndWithPullRequest, .linkEndMerged, .linkEndWithoutPullRequest,
  ]

  var path: [ManifestStep] {
    switch self {
    case .listArgs: ["list", "args", "extra"]
    case .viewArgs: ["list", "views", 0, "args", "extra"]
    case .detailArgs: ["detail", "args", "extra"]
    case .actionArgs: ["actions", 0, "args", "extra"]
    case .branch: ["start", "branch"]
    case .prompt: ["start", "prompt"]
    case .note: ["start", "note"]
    case .linkStart: ["link", "start", 0, "args", "extra"]
    case .linkTakeover: ["link", "takeover", 0, "args", "extra"]
    case .linkPullRequest: ["link", "pullRequest", 0, "args", "extra"]
    case .linkEndWithPullRequest: ["link", "endWithPullRequest", 0, "args", "extra"]
    case .linkEndMerged: ["link", "endMerged", 0, "args", "extra"]
    case .linkEndWithoutPullRequest: ["link", "endWithoutPullRequest", 0, "args", "extra"]
    }
  }

  private var base: JSON {
    switch self {
    case .listArgs, .viewArgs, .detailArgs, .actionArgs, .branch, .prompt, .note: fullManifest
    case .linkStart, .linkTakeover, .linkPullRequest, .linkEndWithPullRequest, .linkEndMerged,
      .linkEndWithoutPullRequest:
      linkedManifest
    }
  }

  /// A valid manifest with `value` in this place. It fails the test when the manifest has no such place.
  func manifest(with value: JSON) throws -> JSON {
    try ManifestChange(rawValue, path, value, in: base).manifest()
  }

  var allowed: Set<String> {
    let item: Set = ["item.id", "item.shortId", "item.slug", "item.url", "item.repo"]
    let linkStart = item.union(["setting.team", "session.name", "session.branch"])
    return switch self {
    case .listArgs, .viewArgs: ["setting.team"]
    case .detailArgs, .actionArgs: item.union(["setting.team"])
    case .branch: item
    case .prompt: item.union(["setting.team", "title", "url", "body"])
    case .note: ["item.id", "item.url", "item.repo", "setting.team"]
    case .linkStart, .linkTakeover: linkStart
    case .linkPullRequest, .linkEndWithPullRequest, .linkEndMerged:
      linkStart.union(["session.id", "pr.url", "link.token"])
    case .linkEndWithoutPullRequest: linkStart.union(["link.token"])
    }
  }
}

@Suite struct ExtensionManifestPlaceholderTests {
  static let known = TemplatePlace.allCases.reduce(into: Set()) { $0.formUnion($1.allowed) }.sorted()
  static let argumentPlaces = TemplatePlace.allCases.filter { ![.branch, .prompt, .note].contains($0) }

  @Test(arguments: TemplatePlace.allCases, known)
  func aPlaceholderIsAcceptedOnlyWhereItsValueExists(_ place: TemplatePlace, _ name: String) throws {
    let json = try place.manifest(with: .string("x {\(name)} y"))

    if place.allowed.contains(name) {
      #expect(try decode(json).id == "acme.tickets")
    } else {
      expectRefused(json, naming: [name])
    }
  }

  @Test(arguments: TemplatePlace.allCases, ["surprise", "item.title", "setting.ghost", "session.title", "link.id"])
  func anUnknownPlaceholderIsRefusedInEveryPlace(_ place: TemplatePlace, _ name: String) throws {
    expectRefused(try place.manifest(with: .string("x {\(name)} y")), naming: [name])
  }

  @Test(arguments: TemplatePlace.afterTheStart)
  func theStartsTokenIsRefusedInALinkThatReadsNone(_ place: TemplatePlace) throws {
    let json = try place.manifest(with: "{link.token}").replacing(["link", "startToken"], with: nil)

    expectRefused(json, naming: ["{link.token}"])
  }

  @Test(arguments: TemplatePlace.allCases)
  func aSecretIsRefusedInEveryTemplate(_ place: TemplatePlace) throws {
    expectRefused(try place.manifest(with: "{setting.token}"), naming: ["token"])
  }

  @Test func aSecretThatAViewNeedsIsStillRefusedInItsArguments() {
    let view: JSON = ["id": "open", "title": "Open", "args": ["key": "{setting.token}"], "needs": ["token"]]

    expectRefused(fullManifest.replacing(["list", "views", 0], with: view), naming: ["token"])
  }

  /// The base manifest's second view uses the optional setting and lists it in `needs`.
  @Test(arguments: TemplatePlace.allCases)
  func anOptionalSettingIsRefusedOutsideAViewThatNeedsIt(_ place: TemplatePlace) throws {
    expectRefused(try place.manifest(with: "{setting.region}"), naming: ["region"])
  }

  @Test func aViewThatDropsItsNeedForAnOptionalSettingIsRefused() {
    expectRefused(fullManifest.replacing(["list", "views", 1, "needs"], with: nil), naming: ["region"])
  }

  @Test(arguments: argumentPlaces)
  func aPlaceholderDeepInTheArgumentsIsChecked(_ place: TemplatePlace) throws {
    let deep: JSON = ["filters": [["any": ["fine", "{surprise}"]]]]

    expectRefused(try place.manifest(with: deep), naming: ["surprise"])
  }

  @Test(arguments: argumentPlaces)
  func aGoodPlaceholderDeepInTheArgumentsIsAccepted(_ place: TemplatePlace) throws {
    let deep: JSON = ["filters": [["any": ["fine", "{setting.team}"]], 7, true, .null]]

    #expect(try decode(place.manifest(with: deep)).id == "acme.tickets")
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
  private func hash(_ json: JSON) throws -> String { try decode(json).permissions.hash }

  @Test func theHashIs64HexDigits() throws {
    #expect(try hash(fullManifest).wholeMatch(of: #/[0-9a-f]{64}/#) != nil)
  }

  /// Users have approvals stored under these hashes. A changed hash asks each of them again.
  static let storedHashes: [Named<(manifest: JSON, hash: String)>] = [
    Named("small", (smallManifest, "4d007ac00149dce22b02846714b907cd880f9ea02b515e285bdfa52fb70dfd10")),
    Named("full", (fullManifest, "b8e81d1c3a04f08c886d9367aa8baa56509df0f8d8bd8839f4b10c8dc9907cce")),
    Named("with a key", (withKey, "6eb1fcb9e2ffa61876665b47ef46a72912a04a5b0050f32921eef85ccbdcbd56")),
    Named("with a link", (linkedManifest, "c30a9dcefbab0c0d37ddbc1d7ff50f395edaa0d63a17b044a07cbb6b8bd7b9a2")),
    Named(
      "with a browser sign-in",
      (
        oauthManifest.replacing(["sessionMcp"], with: true),
        "b23392d4cdeb9f9775e2087b7989f8284d3b509bd581b0d2f6efc9d55f9da694"
      )),
    Named(
      "with a browser sign-in and no client",
      (bareOAuthManifest, "250ff3be4bf3ef351d2035af601292c996000f867b5a3a731ce5cba4f8cc6de8")),
    Named(
      "with a link and no holder",
      (
        fullManifest.replacing(["detail", "holder"], with: nil).replacing(["link"], with: ["start": [touchTicket]]),
        "5ac36d32f022a30d35d32cc2849571c98b84c5910ea1a72dc24ca4c28f953eb2"
      )),
    Named(
      "with a guarded link",
      (GuardedSamples.withRefusals, "ba5357f33101783e7e33a17d57c1ee37942418c4869267fe84f6cd23111d3235")),
  ]

  @Test(arguments: storedHashes)
  func aStoredApprovalKeepsItsHash(_ stored: Named<(manifest: JSON, hash: String)>) throws {
    let hash = try hash(stored.value.manifest)

    #expect(hash == stored.value.hash)
  }

  static let permissionChanges: [ManifestChange] =
    [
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
      .init("a new client name", ["server", "clientName"], "Acme Desk"),
      .init("another client name", ["server", "clientName"], "Acme Phone", in: transportManifest),
      .init("no client name", ["server", "clientName"], nil, in: transportManifest),
      .init("new headers", ["server", "headers"], ["X-Mode": "cli"]),
      .init("a header's value", ["server", "headers", "X-Project"], "{setting.region}", in: transportManifest),
      .init("one more header", ["server", "headers", "X-Extra"], "1", in: transportManifest),
      .init("one header less", ["server", "headers", "X-Mode"], nil, in: transportManifest),
      .init("no headers", ["server", "headers"], nil, in: transportManifest),
      .init("new headers of reads", ["server", "readHeaders"], ["X-Read-Only": "true"]),
      .init("the value of a read's header", ["server", "readHeaders", "X-Read-Only"], "false", in: transportManifest),
      .init("one more header of reads", ["server", "readHeaders", "X-Extra"], "1", in: transportManifest),
      .init("no headers of reads", ["server", "readHeaders"], nil, in: transportManifest),
      .init(
        "a new command", ["server", "command"], ["tool": "exec", "argument": "command", "prefix": "call --json"]),
      .init("the command's tool", ["server", "command", "tool"], "shell", in: transportManifest),
      .init("the command's argument", ["server", "command", "argument"], "line", in: transportManifest),
      .init("the command's prefix", ["server", "command", "prefix"], "call --force", in: transportManifest),
      .init("no command", ["server", "command"], nil, in: transportManifest),
      .init("a link", ["link"], linkJSON),
      .init("no link", ["link"], nil, in: linkedManifest),
      .init(
        "a new start token", ["link", "startToken"], "$.claim.id",
        in: linkedManifest.replacing(["link", "startToken"], with: nil)),
      .init("another start token", ["link", "startToken"], "$.claim.key", in: linkedManifest),
      .init("no start token", ["link", "startToken"], nil, in: linkedManifest),
      .init("hidden from hosts", ["hostsMayRead"], false),
      .init("shown to hosts again", ["hostsMayRead"], nil, in: hiddenFromHosts),
      .init("a new default", ["settings", 0, "default"], "infra"),
      .init("another default", ["settings", 0, "default"], "ops", in: withDefault),
      .init("no default", ["settings", 0, "default"], nil, in: withDefault),
      .init("a default that nothing uses", ["settings", 1, "default"], "north", in: unusedRegion),
      .init("a text in place of the item's url", ["item", "url"], writtenURL),
      .init(
        "another text for the item's url", ["item", "url", 1, "text"], "https://other.example.com", in: withWrittenURL),
      .init("a text in place of the item's repository", ["item", "repo"], ["text": "acme/other"]),
    ] + conditionChanges

  /// The keys that say when a start or an action may run, what an action answers, and what every session reads first.
  static let conditionChanges: [ManifestChange] = {
    let all = ConditionSamples.full
    let when: JSON = ["path": "$.state", "equals": "open"]
    return [
      .init("a new condition of a start", ["start", "when"], when),
      .init("the path of a start's condition", ["start", "when", "path"], "$.phase", in: all),
      .init("the state that a start needs", ["start", "when", "equals"], "doing", in: all),
      .init("a start without a condition", ["start", "when"], nil, in: all),
      .init("a new note", ["start", "note"], "Read {item.url} first."),
      .init("another note", ["start", "note"], "Never open {item.url}.", in: all),
      .init("no note", ["start", "note"], nil, in: all),
      .init("a new condition of an action", ["actions", 0, "when"], when),
      .init("the path of an action's condition", ["actions", 0, "when", "path"], "$.phase", in: all),
      .init("the state that an action needs", ["actions", 0, "when", "equals"], "doing", in: all),
      .init("an action without a condition", ["actions", 0, "when"], nil, in: all),
      .init("a new result", ["actions", 0, "result"], ["url": "$.task_url"]),
      .init("the path of a result's URL", ["actions", 0, "result", "url"], "$.link", in: all),
      .init("the path of a result's problem", ["actions", 0, "result", "problem"], "$.why", in: all),
      .init("a result without a problem", ["actions", 0, "result", "problem"], nil, in: all),
      .init("an action without a result", ["actions", 0, "result"], nil, in: all),
    ]
  }()

  private static let writtenURL: JSON = ["$.link", ["text": "https://tickets.example.com/{item.id}"]]
  private static let withWrittenURL = fullManifest.replacing(["item", "url"], with: writtenURL)
  private static let unusedRegion = fullManifest.replacing(["list", "views", 1], with: nil)
  private static let hiddenFromHosts = fullManifest.replacing(["hostsMayRead"], with: false)
  /// The list and a header use the setting.
  private static let withDefault = transportManifest.replacing(["settings", 0, "default"], with: "infra")

  static let linkChanges: [ManifestChange] = linkEvents.flatMap { event -> [ManifestChange] in
    let calls: [ManifestStep] = ["link", .key(event)]
    let count = linkJSON[event]?.array?.count ?? 0
    return [
      ManifestChange("the tool of \(event)", calls + [0, "tool"], "delete_ticket", in: linkedManifest),
      ManifestChange("an argument of \(event)", calls + [0, "args", "key"], "{item.slug}", in: linkedManifest),
      ManifestChange("a new argument of \(event)", calls + [0, "args", "extra"], true, in: linkedManifest),
      ManifestChange(
        "one more call of \(event)", calls + [.index(count)], touchTicket, in: linkedManifest),
      ManifestChange("no \(event)", calls, nil, in: linkedManifest),
    ]
  }

  @Test(arguments: permissionChanges + linkChanges)
  func theHashChangesWithEachPermission(_ change: ManifestChange) throws {
    #expect(try hash(change.manifest()) != hash(change.base))
  }

  @Test func theHashChangesWithTheSignInKind() throws {
    #expect(try hash(withKey) != hash(smallManifest))
  }

  /// The names and values stay, and only the requests that carry the header change.
  @Test func theHashChangesWhenAHeaderMovesFromReadsToEveryRequest() throws {
    let base = fullManifest.replacing(["server", "readHeaders"], with: ["X-Read-Only": "true"])
    let moved = fullManifest.replacing(["server", "headers"], with: ["X-Read-Only": "true"])

    #expect(try hash(moved) != hash(base))
  }

  @Test func theHashChangesWhenTwoActionsSwapTheirTools() throws {
    let swapped = fullManifest.replacing(["actions", 0, "tool"], with: "bump_ticket")
      .replacing(["actions", 1, "tool"], with: "close_ticket")

    #expect(try hash(swapped) != hash(fullManifest))
  }

  @Test func theHashChangesWhenTwoCallsOfALinkSwapPlaces() throws {
    let calls = try #require(linkJSON["pullRequest"]?.array)
    let swapped = linkedManifest.replacing(["link", "pullRequest"], with: .array(calls.reversed()))

    #expect(try hash(swapped) != hash(linkedManifest))
  }

  /// Only the event of one call differs between these manifests.
  @Test func theHashChangesWhenAToolMovesToAnotherEvent() throws {
    let manifests =
      [touching(["start"]), touching(["takeover"])]
      + linkEvents.dropFirst(2).map { touching(["start", $0]) }

    #expect(try Set(manifests.map(hash)).count == manifests.count)
  }

  static let otherChanges: [ManifestChange] = [
    .init("the version", ["version"], "2.0.0"), .init("the name", ["name"], "Acme Tickets"),
    .init("a view's title", ["list", "views", 0, "title"], "Still open"),
    .init("an item path", ["item", "title"], "$.headline"),
    .init("the path of the item's url", ["item", "url"], "$.parent.link"),
    .init("the path of the item's repository", ["item", "repo"], "$.parent.repo"),
    .init("sessionMcp false without a sign-in", ["sessionMcp"], false, in: smallManifest),
    .init("sessionMcp false with an API key", ["sessionMcp"], false),
    .init("sessionMcp false with a browser sign-in", ["sessionMcp"], false, in: oauthManifest),
    .init("an empty oauth object", ["server", "oauth"], [:], in: bareOAuthManifest),
    .init("the version with a link", ["version"], "2.0.0", in: linkedManifest),
    .init("the name with a link", ["name"], "Acme Tickets", in: linkedManifest),
    .init("hostsMayRead true", ["hostsMayRead"], true),
    .init("ids in any case without a link", ["item", "idIgnoresCase"], true),
    .init("plain titles without a link", ["item", "plainTitle"], true),
    .init("ids in one case with a link", ["item", "idIgnoresCase"], false, in: linkedManifest),
    .init("whole titles with a link", ["item", "plainTitle"], false, in: linkedManifest),
    .init("another form of the title", ["item", "title"], ["$.summary", ["text": "No title"]]),
    .init("another form of the rows", ["list", "rows"], ["$.tickets", "$"]),
  ]

  /// A manifest whose setting `team` one place uses.
  static let defaultUses: [ManifestChange] = {
    let base = smallManifest.replacing(["settings"], with: [["key": "team", "label": "Team", "type": "string"]])
    let args: JSON = ["team": "{setting.team}"]
    let detail: JSON = ["tool": "get_ticket", "args": args]
    let action: JSON = ["id": "close", "title": "Close", "tool": "close_ticket", "args": args]
    return [
      ManifestChange("a list argument", ["list", "args"], args, in: base),
      ManifestChange("a view's argument", ["list", "views", 0, "args"], args, in: base),
      ManifestChange("a detail argument", ["detail"], detail, in: base),
      ManifestChange("an action's argument", ["actions"], [action], in: base),
      ManifestChange("a header", ["server", "headers"], ["X-Team": "team {setting.team}"], in: base),
      ManifestChange("a header of reads", ["server", "readHeaders"], ["X-Team": "{setting.team}"], in: base),
      ManifestChange(
        "a link's argument", ["link"], ["pullRequest": [["tool": "note_ticket", "args": args]]], in: base),
    ]
  }()

  /// The user approves what sbd sends, and sbd sends the default while the user sets no value.
  @Test(arguments: defaultUses)
  func theHashCoversADefaultThatACallOrAHeaderUses(_ use: ManifestChange) throws {
    let plain = try use.manifest()
    let infra = plain.replacing(["settings", 0, "default"], with: "infra")
    let ops = plain.replacing(["settings", 0, "default"], with: "ops")

    #expect(try Set([plain, infra, ops].map(hash)).count == 3)
    let lines = try decode(infra).permissions.lines
    #expect(lines.contains { $0.contains("team") && $0.contains("infra") }, "\(lines)")
  }

  @Test(arguments: otherChanges)
  func theHashStaysForAChangeThatGrantsNothing(_ change: ManifestChange) throws {
    #expect(try hash(change.manifest()) == hash(change.base))
  }

  @Test func theLinesShowTheItemsLinkAndRepositoryThatTheManifestWrites() throws {
    let lines = try decode(Self.withWrittenURL.replacing(["item", "repo"], with: ["text": "acme/other"])).permissions
      .lines

    #expect(
      lines.contains { $0.contains("item.url") && $0.contains("https://tickets.example.com/{item.id}") }, "\(lines)")
    #expect(lines.contains { $0.contains("item.repo") && $0.contains("acme/other") }, "\(lines)")
  }

  /// One value of an item's link or repository, and the same value with one of its parts changed.
  struct WrittenText: Sendable, CustomTestStringConvertible {
    let name: String
    /// `url` or `repo`.
    var place = "url"
    let value: JSON
    let changed: JSON
    /// Whether the manifest writes the changed part itself, so the approval holds it.
    let isWritten: Bool

    var testDescription: String { "\(name) of item.\(place)" }

    init(_ name: String, _ value: JSON, _ changed: JSON, isWritten: Bool) {
      self.name = name
      self.value = value
      self.changed = changed
      self.isWritten = isWritten
    }

    func at(_ place: String) -> WrittenText {
      var row = self
      row.place = place
      return row
    }
  }

  static let writtenTexts: [WrittenText] = {
    let join: JSON = ["join": ["$.scheme", "$.path"], "with": "://one.example/"]
    let moved = join.replacing(["with"], with: "://two.example/")
    let text: JSON = ["text": "https://one.example/{item.id}"]
    let other: JSON = ["text": "https://two.example/{item.id}"]
    let rows: [WrittenText] = [
      .init("a path", "$.link", "$.parent.link", isWritten: false),
      .init("one of two paths", ["$.link", "$.web"], ["$.link", "$.parent.link"], isWritten: false),
      .init("the separator of a join", join, moved, isWritten: true),
      .init("a path of a join", join, join.replacing(["join", 1], with: "$.key"), isWritten: true),
      .init("a join in place of a path", "$.link", join, isWritten: true),
      .init("the separator of a join after a path", ["$.link", join], ["$.link", moved], isWritten: true),
      .init("a text", text, other, isWritten: true),
      .init("a text after a path", ["$.link", text], ["$.link", other], isWritten: true),
    ]
    return ["url", "repo"].flatMap { place in rows.map { $0.at(place) } }
  }()

  /// A link that reads the place holds the whole value in `linkSources`, so every change of it counts there.
  @Test(
    arguments: writtenTexts,
    [
      Named("without a link", fullManifest), Named("with a link that reads neither", using("pr.url")),
      Named("with a link that reads item.url", using("item.url")),
      Named("with a link that reads item.repo", using("item.repo")),
    ])
  func theHashHoldsEachPartOfAnItemsLinkAndRepositoryThatTheManifestWrites(
    _ row: WrittenText, _ base: Named<JSON>
  ) throws {
    let old = base.value.replacing(["item", .key(row.place)], with: row.value)
    let new = base.value.replacing(["item", .key(row.place)], with: row.changed)
    let isRead = base.testDescription.hasSuffix("item.\(row.place)")

    #expect((try hash(new) != hash(old)) == (row.isWritten || isRead))
  }

  @Test func theHashStaysForAnotherLayoutOfTheSameFile() throws {
    let members = try #require(fullManifest.object).sorted { $0.key > $1.key }
      .map { "\(JSON.string($0.key).text): \($0.value.text)" }
    let reversed = "{\n" + members.joined(separator: ",\n") + "\n}"
    try #require(reversed != fullManifest.text)

    #expect(try ExtensionManifest(text: reversed).permissions.hash == hash(fullManifest))
    #expect(try ExtensionManifest(text: fullManifest.prettyText).permissions.hash == hash(fullManifest))
  }

  @Test(arguments: [
    Named("without a link", fullManifest), Named("with a link", linkedManifest),
    Named("with headers, a client name, and a command", transportManifest),
    Named("with a default", withDefault), Named("hidden from hosts", hiddenFromHosts),
    Named("with conditions, a result, and a note", ConditionSamples.full),
  ])
  func permissionsKeepTheirHashThroughJSON(_ manifest: Named<JSON>) throws {
    let permissions = try decode(manifest.value).permissions

    let read = try JSONCoding.convert(permissions, to: ExtensionPermissions.self)

    #expect(read == permissions)
    #expect(read.hash == permissions.hash)
  }

  @Test func aBrowserSignInAndASessionsServerKeepTheirHashThroughJSON() throws {
    let json = oauthManifest.replacing(["sessionMcp"], with: true)
    let permissions = try decode(json).permissions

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
    let lines = try decode(oauthManifest).permissions.lines

    #expect(
      lines.contains { $0.hasPrefix("sign-in: in the browser") && $0.contains("switchboard-desktop") }, "\(lines)")
  }

  @Test func theLinesSayBrowserForASignInWithoutAClient() throws {
    let lines = try decode(bareOAuthManifest).permissions.lines

    #expect(lines.contains { $0.hasPrefix("sign-in: in the browser") }, "\(lines)")
    #expect(!lines.contains("sign-in: none"), "\(lines)")
    #expect(!lines.contains { $0.contains("port") }, "\(lines)")
  }

  /// A changed port asks for the approval again, so the user has to see it.
  @Test func theLinesNameTheCallbackPort() throws {
    let lines = try decode(oauthManifest).permissions.lines

    #expect(lines.contains { $0.hasPrefix("sign-in: ") && $0.contains("port 8765") }, "\(lines)")
  }

  @Test(arguments: [true, false], [true, false])
  func theLinesSayWhenASessionGetsTheServer(_ sessionMcp: Bool, _ signsIn: Bool) throws {
    let json = (signsIn ? bareOAuthManifest : smallManifest).replacing(["sessionMcp"], with: .bool(sessionMcp))
    let line =
      "sessions: each session that you start from it on this Mac gets this server, with every tool that it has"
      + (signsIn ? ", and signs in itself" : "")

    #expect(try decode(json).permissions.lines.filter { $0.hasPrefix("sessions: ") } == (sessionMcp ? [line] : []))
  }

  @Test(arguments: [
    "https://tickets.example.com/mcp", "X-Acme-Key", "list_tickets", "get_ticket", "close_ticket", "bump_ticket",
  ])
  func theLinesNameTheServerTheHeaderAndEachTool(_ text: String) throws {
    let lines = try decode(fullManifest).permissions.lines

    #expect(lines.contains { $0.contains(text) }, "\(lines)")
  }

  @Test(arguments: [
    ["Acme Desk"], ["X-Project", "{setting.team}"], ["X-Mode", "cli"], ["X-Read-Only", "true"],
    ["exec", "command", "call --json"],
  ])
  func aLineShowsEachPartOfTheTransport(_ texts: [String]) throws {
    let lines = try decode(transportManifest).permissions.lines

    #expect(lines.contains { line in texts.allSatisfy { line.contains($0) } }, "\(lines)")
  }

  /// A header of the reads that reads like one of every request would hide which calls lack it.
  @Test func theLinesTellTheHeadersOfReadsFromTheOthers() throws {
    let inReads = fullManifest.replacing(["server", "readHeaders"], with: ["X-Mode": "cli"])
    let inAll = fullManifest.replacing(["server", "headers"], with: ["X-Mode": "cli"])

    #expect(try decode(inReads).permissions.lines != decode(inAll).permissions.lines)
  }

  /// The user approves the inner tools, because the outer one is the same for every call.
  @Test func theCallsOfAManifestWithACommandNameTheirInnerTools() throws {
    let plain = try decode(fullManifest).permissions
    let wrapped = try decode(transportManifest).permissions

    #expect(wrapped.reads == plain.reads)
    #expect(wrapped.writes == plain.writes)
  }

  @Test func theLinesShowEachCallsArgumentsAndThePrompt() throws {
    let lines = try decode(fullManifest).permissions.lines
    let writes = try #require(lines.firstIndex(of: "tools that write:"))

    #expect(lines[..<writes].contains(#"  get_ticket {"key":"{item.id}"}, when sbd shows an item"#), "\(lines)")
    #expect(
      lines[writes...].contains(#"  close_ticket {"key":"{item.id}"}, when you choose "Close" and confirm it"#),
      "\(lines)")
    #expect(lines.contains("  Fix {title} at {url}."), "\(lines)")
    #expect(lines.contains("  {body}"), "\(lines)")
  }

  @Test func theLinesOfALinkAndABrowserSignInReadInFull() throws {
    let server = try #require(oauthManifest["server"])
    let json = linkedManifest.replacing(["server"], with: server).replacing(["settings", 2], with: nil)
      .replacing(["sessionMcp"], with: true)

    let lines = try decode(json).permissions.lines

    #expect(
      lines.joined(separator: "\n") == #"""
        server: https://tickets.example.com/mcp
        sign-in: in the browser, as the client switchboard-desktop, with the callback port 8765
        tools that read:
          list_tickets {"skip":"(offset)","sort":"age","state":"open","take":"(page size)","team":"{setting.team}"}, when sbd lists open
          list_tickets {"regions":["{setting.region}"],"skip":"(offset)","sort":"age","take":"(page size)","team":"{setting.team}"}, when sbd lists nearby
          get_ticket {"key":"{item.id}"}, when sbd shows an item
        tools that write:
          close_ticket {"key":"{item.id}"}, when you choose "Close" and confirm it
          bump_ticket {"by":1,"key":"{item.id}"}, when you choose "Bump"
          take_ticket {"key":"{item.id}","note":"Switchboard: {session.name}"}, when a session starts on an item
          take_over_ticket {"key":"{item.id}"}, when you take an item over from its holder
          add_ticket_link {"key":"{item.id}","url":"{pr.url}"}, when a session's PR appears
          note_ticket {"key":"{item.id}"}, when a session's PR appears
          review_ticket {"key":"{item.id}"}, when a session with a PR ends or releases the item
          finish_ticket {"key":"{item.id}"}, when a session with a merged PR ends or releases the item
          drop_ticket {"key":"{item.id}"}, when a session without a PR that sbd saw ends or releases the item, or a start fails after it took the item
        sessions: each session that you start from it on this Mac gets this server, with every tool that it has, and signs in itself
        {link.token}: the value at $.claim.id in the first answer when an item is started or taken over
        where the calls for a session get their values:
          item.id: $.key
          item.title: $.summary
          list.rows: $.tickets
        what sbd checks before it takes an item or gives it back:
          detail.holder.name: $.owner
          detail.holder.since: $.ownedAt
          detail.holder.when.equals: doing
          detail.holder.when.path: $.state
          item.status: $.state
        first message of a session:
          Fix {title} at {url}.
          {body}
        """#)
  }

  @Test func theLinesOfASmallManifestReadInFull() throws {
    let lines = try decode(smallManifest).permissions.lines

    #expect(
      lines == [
        "server: https://tickets.example.com/mcp", "sign-in: none", "tools that read:",
        "  list_tickets {}, when sbd lists open", "tools that write: none",
      ])
  }

  @Test func theLinesOfAnAPIKeyAndALinkWithoutChecksReadInFull() throws {
    let lines = try decode(Self.using("pr.url")).permissions.lines

    #expect(
      lines.joined(separator: "\n") == #"""
        server: https://tickets.example.com/mcp
        sign-in: an API key in the header X-Acme-Key
        tools that read:
          list_tickets {"skip":"(offset)","sort":"age","state":"open","take":"(page size)","team":"{setting.team}"}, when sbd lists open
          list_tickets {"regions":["{setting.region}"],"skip":"(offset)","sort":"age","take":"(page size)","team":"{setting.team}"}, when sbd lists nearby
          get_ticket {"key":"{item.id}"}, when sbd shows an item
        tools that write:
          close_ticket {"key":"{item.id}"}, when you choose "Close" and confirm it
          bump_ticket {"by":1,"key":"{item.id}"}, when you choose "Bump"
          note_ticket {"deep":[{"x":"a {pr.url}"}]}, when a session's PR appears
        where the calls for a session get their values:
          item.id: $.key
          list.rows: $.tickets
        first message of a session:
          Fix {title} at {url}.
          {body}
        """#)
  }

  /// `sb ext` also prints a set that it decoded from sbd's answer, which no manifest's rules checked.
  @Test func theLinesOfASetWithEmptyPartsKeepTheirTitles() {
    let permissions = ExtensionPermissions(
      server: "https://tickets.example.com/mcp", reads: [], writes: [], prompt: "\n\na\r\nb\n",
      linkSources: .init(values: [:], checks: [:]))

    #expect(
      permissions.lines == [
        "server: https://tickets.example.com/mcp", "sign-in: none", "tools that read:", "tools that write: none",
        "where the calls for a session get their values:", "what sbd checks before it takes an item or gives it back:",
        "first message of a session:", "  a\r\nb",
      ])
  }

  // MARK: The lines of a link

  private func touchLines(_ events: [String]) throws -> [String] {
    try decode(touching(events)).permissions.lines.filter { $0.hasPrefix("  touch_ticket ") }
  }

  @Test func theLineOfAStartNamesTheTakeoverOnlyWithoutItsOwnCalls() throws {
    let start = #"  touch_ticket {"key":"{item.id}"}, when a session starts on an item"#

    #expect(try touchLines(["start"]) == [start + ", or you take one over from its holder"])
    #expect(try touchLines(["start", "takeover"]).contains(start))
  }

  @Test func theLinesOfAnEndAlsoCoverARelease() throws {
    let lines = try touchLines(linkEvents).filter { $0.contains(" ends") }

    #expect(lines.count == 3)
    #expect(lines.allSatisfy { $0.contains("releases the item") }, "\(lines)")
  }

  // MARK: Where a link's values come from

  /// `linkedManifest` with one call that uses the placeholder and no give-back.
  private static func using(_ placeholder: String) -> JSON {
    fullManifest.replacing(
      ["link"],
      with: ["pullRequest": [["tool": "note_ticket", "args": ["deep": [["x": .string("a {\(placeholder)}")]]]]]])
  }

  /// `linkedManifest` without its give-back. sbd still reads the holder before a start.
  private static let takingOnly = linkedManifest.replacing(["link", "endWithoutPullRequest"], with: nil)

  static let sourceChanges: [ManifestChange] = [
    .init("the id's path, without a placeholder", ["item", "id"], "$.parent.key", in: using("pr.url")),
    .init("the rows", ["list", "rows"], "$.parents", in: using("pr.url")),
    .init("the url's path", ["item", "url"], "$.parent.link", in: using("item.url")),
    .init("the repo's path", ["item", "repo"], "$.parent.repo", in: using("item.repo")),
    .init("the title's path for the slug", ["item", "title"], "$.headline", in: using("item.slug")),
    .init("the title's path for the name", ["item", "title"], "$.headline", in: using("session.name")),
    .init("the title's path for the branch", ["item", "title"], "$.headline", in: using("session.branch")),
    .init("the branch", ["start", "branch"], "x-{item.id}", in: using("session.branch")),
    .init("no branch", ["start", "branch"], nil, in: using("session.branch")),
    .init(
      "the url's path in the branch", ["item", "url"], "$.parent.link",
      in: using("session.branch").replacing(["start", "branch"], with: "{item.url}")),
    .init(
      "the repo's path in the branch", ["item", "repo"], "$.parent.repo",
      in: using("session.branch").replacing(["start", "branch"], with: "{item.repo}")),
    .init("the holder's name", ["detail", "holder", "name"], "$.reporter", in: linkedManifest),
    .init("the holder's time", ["detail", "holder", "since"], "$.changed", in: linkedManifest),
    .init("no holder's time", ["detail", "holder", "since"], nil, in: linkedManifest),
    .init("the condition's path", ["detail", "holder", "when", "path"], "$.phase", in: linkedManifest),
    .init("the condition's value", ["detail", "holder", "when", "equals"], "open", in: linkedManifest),
    .init("no condition", ["detail", "holder", "when"], nil, in: linkedManifest),
    .init("the status", ["item", "status"], "$.phase", in: linkedManifest),
    .init("ids in any case", ["item", "idIgnoresCase"], true, in: linkedManifest),
    .init("plain titles", ["item", "plainTitle"], true, in: linkedManifest),
    .init("the holder's name before a start", ["detail", "holder", "name"], "$.reporter", in: takingOnly),
    .init("no holder before a start", ["detail", "holder"], nil, in: takingOnly),
    .init(
      "no holder before a takeover", ["detail", "holder"], nil,
      in: takingOnly.replacing(["link", "start"], with: nil)),
    .init("one more place for the rows", ["list", "rows"], ["$.tickets", "$"], in: using("pr.url")),
    .init("one more path of the title", ["item", "title"], ["$.summary", "$.headline"], in: using("item.slug")),
    .init(
      "the order of the title's paths", ["item", "title"], ["$.headline", "$.summary"],
      in: using("session.name").replacing(["item", "title"], with: ["$.summary", "$.headline"])),
    .init("the title as a join", ["item", "title"], ["join": ["$.summary"], "with": " "], in: using("item.slug")),
    .init(
      "the separator of a join", ["item", "title", "with"], "-",
      in: using("item.slug").replacing(["item", "title"], with: ["join": ["$.key", "$.summary"], "with": " "])),
    .init(
      "a text in place of the url", ["item", "url"], ["text": "https://tickets.example.com/{item.id}"],
      in: using("item.url")),
    .init("one more path of the repo", ["item", "repo"], ["$.project.repo", "$.repo"], in: using("item.repo")),
    .init("one more path of the status", ["item", "status"], ["$.state", "$.phase"], in: linkedManifest),
    .init(
      "one more path of the holder's name", ["detail", "holder", "name"], ["$.owner", "$.reporter"],
      in: linkedManifest),
    .init(
      "one more path of the holder's time", ["detail", "holder", "since"], ["$.ownedAt", "$.changed"],
      in: linkedManifest),
    .init("a new claim", ["detail", "holder", "claim"], "$.claim.id", in: linkedManifest),
    .init("another claim", ["detail", "holder", "claim"], "$.assignee.id", in: HolderSamples.linked),
    .init(
      "a new holder.you", ["detail", "holder", "you"], ["value": "$.ownerId", "equals": "{setting.team}"],
      in: linkedManifest),
    .init("the value of you", ["detail", "holder", "you", "value", 1], "$.author.uuid", in: HolderSamples.linked),
    .init("one value of you less", ["detail", "holder", "you", "value", 1], nil, in: HolderSamples.linked),
    .init("the setting of you", ["detail", "holder", "you", "equals"], "{setting.team}", in: HolderSamples.linked),
    .init("no holder.you", ["detail", "holder", "you"], nil, in: HolderSamples.linked),
    .init(
      "a new holder.ours", ["detail", "holder", "ours"], [["path": "$.kind", "equals": "agent"]],
      in: HolderSamples.linked.replacing(["detail", "holder", "ours"], with: nil)),
    .init("the path of ours", ["detail", "holder", "ours", 0, "path"], "$.kind", in: HolderSamples.linked),
    .init("the value of ours", ["detail", "holder", "ours", 1, "equals"], "Acme Desk", in: HolderSamples.linked),
    .init("one condition of ours less", ["detail", "holder", "ours", 1], nil, in: HolderSamples.linked),
    .init(
      "one more condition of ours", ["detail", "holder", "ours", 2], ["path": "$.state", "equals": "doing"],
      in: HolderSamples.linked),
    .init("no holder.ours", ["detail", "holder", "ours"], nil, in: HolderSamples.linked),
  ]

  @Test(arguments: sourceChanges)
  func theHashChangesWithEachPlaceThatALinkReads(_ change: ManifestChange) throws {
    #expect(try hash(change.manifest()) != hash(change.base))
  }

  static let unusedSources: [ManifestChange] = [
    .init("a caption", ["item", "caption", 0], "$.votes", in: linkedManifest),
    .init("the url", ["item", "url"], "$.parent.link", in: using("pr.url")),
    .init("the repo", ["item", "repo"], "$.parent.repo", in: using("pr.url")),
    .init("the title", ["item", "title"], "$.headline", in: using("pr.url")),
    .init("the branch", ["start", "branch"], "x-{item.id}", in: using("pr.url")),
    .init("the holder without a start", ["detail", "holder", "name"], "$.reporter", in: using("pr.url")),
    .init("the status without a give-back", ["item", "status"], "$.phase", in: takingOnly),
    .init("the id without a link", ["item", "id"], "$.parent.key"),
    .init("the rows without a link", ["list", "rows"], "$.parents"),
    .init("the holder without a link", ["detail", "holder", "name"], "$.reporter"),
  ]

  @Test(arguments: unusedSources)
  func theHashStaysWhenAPlaceThatNoLinkReadsChanges(_ change: ManifestChange) throws {
    #expect(try hash(change.manifest()) == hash(change.base))
  }

  @Test func theLinesShowEachPlaceThatALinkReads() throws {
    let lines = try decode(linkedManifest).permissions.lines

    for line in [
      "  item.id: $.key", "  item.title: $.summary", "  list.rows: $.tickets", "  detail.holder.name: $.owner",
      "  detail.holder.since: $.ownedAt", "  detail.holder.when.path: $.state",
      "  detail.holder.when.equals: doing", "  item.status: $.state",
    ] {
      #expect(lines.contains(line), "\(line) in \(lines)")
    }
  }

  @Test func aLineShowsTheStartTokensPath() throws {
    let token = "$.claim.ids[0]"
    let lines = try decode(linkedManifest.replacing(["link", "startToken"], with: .string(token))).permissions.lines

    #expect(
      lines.contains { $0.contains("{link.token}") && $0.contains("\(token) ") && $0.contains("taken over") },
      "\(lines)")
    #expect(try !decode(fullManifest).permissions.lines.contains { $0.contains("{link.token}") })
  }

  @Test func eachEventOfALinkHasALineOfItsOwn() throws {
    let lines = try touchLines(linkEvents)

    #expect(lines.count == linkEvents.count, "\(lines)")
    #expect(Set(lines).count == linkEvents.count, "\(lines)")
  }

  @Test func theCallsOfALinkAreWritesInTheOrderThatTheyRun() throws {
    let lines = try decode(linkedManifest).permissions.lines
    let writes = try #require(lines.firstIndex(of: "tools that write:"))

    let indexes = try ["take_ticket", "add_ticket_link", "note_ticket", "review_ticket"].map { tool in
      try #require(lines.firstIndex { $0.hasPrefix("  \(tool) ") }, "\(lines)")
    }

    #expect(indexes == indexes.sorted(), "\(lines)")
    #expect(indexes.allSatisfy { $0 > writes }, "\(lines)")
  }
}

// MARK: Link

@Suite struct ExtensionLinkTests {
  private func call(_ tool: String, _ args: JSON = ["key": "{item.id}"]) -> ExtensionManifest.Call {
    ExtensionManifest.Call(tool: tool, args: args)
  }

  @Test func eachEventReadsItsOwnCalls() throws {
    let expected: [LinkEvent: [ExtensionManifest.Call]] = [
      .start: [call("take_ticket", ["key": "{item.id}", "note": "Switchboard: {session.name}"])],
      .takeover: [call("take_over_ticket")],
      .pullRequest: [call("add_ticket_link", ["key": "{item.id}", "url": "{pr.url}"]), call("note_ticket")],
      .endWithPullRequest: [call("review_ticket")],
      .endMerged: [call("finish_ticket")],
      .endWithoutPullRequest: [call("drop_ticket")],
    ]

    let link = try #require(try decode(linkedManifest).link)

    #expect(link.calls == expected)
    #expect(try link.startToken == JSONPath("$.claim.id"))
  }

  @Test func aManifestWithoutALinkHasNone() throws {
    #expect(try decode(fullManifest).link == nil)
  }

  @Test func aCallWithoutArgumentsSendsAnEmptyObject() throws {
    let manifest = try decode(linkedManifest.replacing(["link", "start", 0, "args"], with: nil))

    #expect(manifest.link?.calls[.start] == [call("take_ticket", [:])])
  }

  @Test func theApprovalHoldsTheStartTokensPath() throws {
    #expect(try decode(linkedManifest).permissions.startToken == "$.claim.id")
    #expect(try decode(fullManifest).permissions.startToken == nil)
  }

  // MARK: Taking an item over

  @Test(arguments: [["start", "takeover"], ["start"], ["takeover"]])
  func anItemWithAHolderCanBeTakenOverByATakeoverOrAStart(_ events: [String]) throws {
    #expect(try decode(touching(events)).takesOver)
  }

  @Test(arguments: [
    Named("no link", fullManifest),
    Named("neither a start nor a takeover", touching(["pullRequest", "endWithPullRequest", "endMerged"])),
    Named("no holder", touching(["start", "takeover"]).replacing(["detail", "holder"], with: nil)),
    Named("no detail", touching(["start", "takeover"]).replacing(["detail"], with: nil)),
  ])
  func aManifestThatLacksAPartOfTheTakeoverTakesNothingOver(_ manifest: Named<JSON>) throws {
    #expect(try !decode(manifest.value).takesOver)
  }

  // MARK: The mark

  /// The holder's condition reads the same place as the status, so a new status would also drop the holder.
  private static let unconditional = fullManifest.replacing(["detail", "holder", "when"], with: nil)
  private static let answer = row.replacing(["owner"], with: "Bo").replacing(["ownedAt"], with: "2026-12-03")

  private func mark(_ answer: JSON, id: String = "T-12") throws -> String? {
    try decode(Self.unconditional).mark(id: id, answer: answer)
  }

  @Test(
    arguments: [
      ("owner", "Ana"), ("owner", nil), ("ownedAt", "2026-12-04"), ("ownedAt", nil), ("state", "done"),
      ("state", nil),
    ] as [(String, JSON?)])
  func theMarkChangesWithTheHolderItsTimeAndTheStatus(_ key: String, _ value: JSON?) throws {
    let before = try #require(try mark(Self.answer))
    let after = try #require(try mark(Self.answer.replacing([.key(key)], with: value)))

    #expect(after != before)
  }

  @Test(arguments: ["summary", "priority", "changed", "votes"])
  func theMarkStaysWhenAnythingElseChanges(_ key: String) throws {
    let before = try #require(try mark(Self.answer))

    #expect(try mark(Self.answer.replacing([.key(key)], with: "another")) == before)
  }

  /// A mark that only joined its parts would read these two answers alike.
  @Test(
    arguments: [
      (["owner": "Bo", "ownedAt": "x"], ["owner": "Bo", "state": "x"]),
      (["owner": "x"], ["state": "x"]),
      (["owner": "Bo x"], ["owner": "Bo", "ownedAt": "x"]),
      (["owner": "Bo\nx"], ["owner": "Bo", "ownedAt": "x"]),
      (["owner": "Bo|x"], ["owner": "Bo", "ownedAt": "x"]),
      (["owner": "Bo,x"], ["owner": "Bo", "ownedAt": "x"]),
      (["owner": "Bo", "ownedAt": "x y"], ["owner": "Bo", "ownedAt": "x", "state": "y"]),
    ] as [([String: JSON], [String: JSON])])
  func oneTextInTwoPlacesGivesTwoMarks(_ one: [String: JSON], _ other: [String: JSON]) throws {
    let marks = try [one, other].map { try #require(try mark(.object($0.merging(["key": "T-12"]) { $1 }))) }

    #expect(marks[0] != marks[1])
  }

  @Test(arguments: ["T-99", ["n": 12]] as [JSON])
  func anAnswerThatNamesAnotherItemHasNoMark(_ id: JSON) throws {
    #expect(try mark(Self.answer.replacing(["key"], with: id)) == nil)
  }

  @Test func aNumberAndItsTextGiveOneItemsMark() throws {
    #expect(try mark(Self.answer.replacing(["key"], with: 12), id: "12") != nil)
  }

  /// The full manifest reads a holder only in the state `doing`.
  @Test(arguments: [("doing", true), ("open", false)])
  func aNewOwnerChangesTheMarkOnlyWhereTheConditionMakesItAHolder(_ state: String, _ changes: Bool) throws {
    let manifest = try decode(fullManifest)
    let answer = Self.answer.replacing(["state"], with: .string(state))

    let before = try #require(manifest.mark(id: "T-12", answer: answer))
    let after = try #require(manifest.mark(id: "T-12", answer: answer.replacing(["owner"], with: "Ana")))

    #expect((after != before) == changes)
  }

  @Test func anOwnerWhoseConditionFailsGivesNoMarkWithoutAStatus() throws {
    let answer = Self.answer.replacing(["state"], with: nil)

    #expect(try decode(fullManifest).mark(id: "T-12", answer: answer) == nil)
  }

  /// Two holders that sbd can't read as text would otherwise give one mark.
  @Test(
    arguments: [
      ("owner", ["name": "Bo"]), ("owner", ["Bo"]), ("owner", 9_007_199_254_740_993), ("ownedAt", ["at": "x"]),
      ("state", ["name": "doing"]),
    ] as [(String, JSON)])
  func aValueThatSbdCannotReadGivesNoMark(_ key: String, _ value: JSON) throws {
    #expect(try mark(Self.answer.replacing([.key(key)], with: value)) == nil)
  }

  /// Each path goes on past a value that can't have the next step.
  @Test(
    arguments: [
      (["detail", "holder", "name"], "$.owner.name", "owner"), (["detail", "holder", "name"], "$.owner[0]", "owner"),
      (["detail", "holder", "since"], "$.ownedAt.at", "ownedAt"),
      (["detail", "holder", "since"], "$.ownedAt[0]", "ownedAt"),
      (["item", "status"], "$.state.name", "state"), (["item", "status"], "$.state[0]", "state"),
      (["detail", "holder", "when"], "$.phase.name", "phase"), (["detail", "holder", "when"], "$.phase[0]", "phase"),
    ] as [([ManifestStep], String, String)])
  func aPathThatStopsAtAnotherKindOfValueGivesNoMark(_ place: [ManifestStep], _ path: String, _ key: String) throws {
    let value: JSON = key == "phase" ? ["path": .string(path), "equals": "x"] : .string(path)
    let manifest = try decode(Self.unconditional.replacing(place, with: value))
    func mark(_ value: JSON?) -> String? {
      manifest.mark(id: "T-12", answer: Self.answer.replacing([.key(key)], with: value))
    }

    for wrong: JSON in ["Bo", 7, true, path.hasSuffix("]") ? ["name": "Bo"] : ["Bo"]] {
      #expect(mark(wrong) == nil, "\(wrong.text)")
    }
    for nothing: JSON? in [nil, .null, path.hasSuffix("]") ? [] : [:]] {
      #expect(mark(nothing) != nil, "\(nothing?.text ?? "missing")")
    }
  }

  @Test func anIdThatSbdCannotReachGivesNoMark() throws {
    let manifest = try decode(Self.unconditional.replacing(["item", "id"], with: "$.key.id"))

    #expect(manifest.mark(id: "T-12", answer: Self.answer) == nil)
  }

  @Test func aConditionThatSbdCannotReadGivesNoMark() throws {
    let manifest = try decode(
      fullManifest.replacing(["detail", "holder", "when"], with: ["path": "$.phase", "equals": "doing"]))

    #expect(manifest.mark(id: "T-12", answer: Self.answer.replacing(["phase"], with: ["name": "doing"])) == nil)
    #expect(manifest.mark(id: "T-12", answer: Self.answer.replacing(["phase"], with: "doing")) != nil)
  }

  @Test func anAnswerWithoutAnIdIsAboutTheItemThatSbdAskedFor() throws {
    #expect(try mark(Self.answer.replacing(["key"], with: nil)) == mark(Self.answer))
  }

  @Test func anEmptyHolderAndAnEmptyStatusGiveNoMark() throws {
    #expect(try mark(["key": "T-12", "owner": "", "state": ""]) == nil)
  }

  @Test func anAnswerWithoutAHolderAndAStatusHasNoMark() throws {
    #expect(try mark(["key": "T-12", "summary": "Fix the door"]) == nil)
    #expect(try decode(smallManifest).mark(id: "T-12", answer: Self.answer) == nil)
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
