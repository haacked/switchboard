import Foundation
import Testing

@testable import SwitchboardCore

private let commit = String(repeating: "0123456789", count: 4)
private let sha256 = String(repeating: "0123abcd", count: 8)

private func entry(_ id: String, _ name: String) -> JSON {
  [
    "id": .string(id), "name": .string(name), "description": "Open work.", "publisher": "Acme",
    "source": [
      "repo": "acme/switchboard-extensions", "path": .string("\(id)/switchboard-extension.json"),
      "commit": .string(commit), "sha256": .string(sha256),
    ],
  ]
}

/// A valid marketplace. The tests of a bad entry change the one in the middle.
private let marketplace: JSON = [
  "schema": 1, "name": "Example Marketplace",
  "extensions": [entry("acme.tickets", "Tickets"), entry("acme.bugs", "Bugs"), entry("acme.builds", "Builds")],
]

private func read(_ json: JSON) throws -> MarketplaceFile { try MarketplaceFile(text: json.text) }

// MARK: The file

/// A bad entry is skipped with its reason, and anything bad outside the entries fails the file.
@Suite struct MarketplaceFileTests {
  @Test func aGoodFileGivesItsNameAndEachEntry() throws {
    let file = try read(marketplace)

    #expect(file.name == "Example Marketplace")
    #expect(file.entries.map(\.id) == ["acme.tickets", "acme.bugs", "acme.builds"])
    #expect(file.problems.isEmpty)
  }

  @Test func anEntryHoldsItsTextAndItsPin() throws {
    let entry = try #require(try read(marketplace).entries.first)

    #expect(entry.name == "Tickets")
    #expect(entry.description == "Open work.")
    #expect(entry.publisher == "Acme")
    #expect(entry.source.repo == "acme/switchboard-extensions")
    #expect(entry.source.path == "acme.tickets/switchboard-extension.json")
    #expect(entry.source.commit == commit)
    #expect(entry.source.sha256 == sha256)
  }

  @Test func aFileWithAnEmptyListHasNoEntryAndNoProblem() throws {
    let file = try read(["schema": 1, "name": "Empty", "extensions": []])

    #expect(file.entries.isEmpty && file.problems.isEmpty)
  }

  @Test func theBuiltInMarketplaceOfThisRepoParsesAndIsEmpty() throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let text = try String(contentsOf: root.appendingPathComponent(MarketplaceRef.builtIn.path), encoding: .utf8)

    let file = try MarketplaceFile(text: text)

    #expect(file.name == "Switchboard")
    #expect(file.entries.isEmpty && file.problems.isEmpty)
  }

  // MARK: docs/extensions.md

  /// The JSON examples of docs/extensions.md, by what each one shows. It throws for one that is none of these.
  private struct DocExamples {
    /// The text of each manifest as a file, which ends with a line break, by the manifest's id.
    var manifests: [String: String] = [:]
    var marketplaces: [String] = []
    var configs: [JSON] = []
    /// The `server` of a manifest without the rest.
    var servers: [JSON] = []
    var toolAnswers: [JSON] = []
    /// The `holder` of `detail`, and the `link`, of a manifest for a server that guards its claims.
    var holders: [JSON] = []
    var links: [JSON] = []

    init() throws {
      let doc = try ProjectDocsTextTests.text("docs/extensions.md")
      for part in doc.components(separatedBy: "\n```json\n").dropFirst() {
        let text = try #require(part.components(separatedBy: "\n```").first) + "\n"
        let json = try #require(JSON.parse(text), "\(text)")
        if let id = json["id"]?.string {
          manifests[id] = text
        } else if json["extensions"]?.array != nil {
          marketplaces.append(text)
        } else if let config = json["extensions"], config.object != nil {
          configs.append(config)
        } else if let server = json["server"] {
          servers.append(server)
        } else if let holder = json["holder"] {
          holders.append(holder)
        } else if let link = json["link"] {
          links.append(link)
        } else if json["bugs"] != nil {
          toolAnswers.append(json)
        } else {
          throw APIError("docs/extensions.md has an example that no test reads: \(text)")
        }
      }
    }
  }

  @Test func theManifestsOfTheDocParse() throws {
    let examples = try DocExamples()

    #expect(examples.manifests.keys.sorted() == ["acme.bugs", "acme.tickets"])
    for (id, text) in examples.manifests { #expect(try ExtensionManifest(text: text).id == id) }
  }

  /// The example with the auth `oauth` stands for the `server` of the doc's full manifest.
  @Test func theSignInOfTheDocParsesInTheFullManifest() throws {
    let examples = try DocExamples()
    let server = try #require(examples.servers.first)
    var manifest = try #require(examples.manifests["acme.tickets"].flatMap(JSON.parse)?.object)
    manifest["server"] = server
    manifest["settings"] = .array(manifest["settings"]?.array?.filter { $0["type"] != "secret" } ?? [])

    #expect(examples.servers.count == 1)
    #expect(try ExtensionManifest(text: JSON.object(manifest).text).server.oauth?.clientId != nil)
  }

  /// The two examples belong together, because a guarded link needs what such a holder has.
  @Test func theGuardedClaimOfTheDocParsesInTheFullManifest() throws {
    let examples = try DocExamples()
    try #require(examples.holders.count == 1 && examples.links.count == 1)
    var manifest = try #require(examples.manifests["acme.tickets"].flatMap(JSON.parse)?.object)
    var detail = try #require(manifest["detail"]?.object)
    detail["holder"] = examples.holders[0]
    manifest["detail"] = .object(detail)
    manifest["link"] = examples.links[0]
    let me: JSON = ["key": "me", "label": "Your id", "type": "string", "optional": true]
    manifest["settings"] = .array((manifest["settings"]?.array ?? []) + [me])

    #expect(try ExtensionManifest(text: JSON.object(manifest).text).permissions.guarded == true)
  }

  @Test func theMarketplaceOfTheDocPinsTheExactBytesOfItsManifest() throws {
    let examples = try DocExamples()
    try #require(examples.marketplaces.count == 1)

    let file = try MarketplaceFile(text: examples.marketplaces[0])

    #expect(file.problems.isEmpty, "\(file.problems)")
    let entry = try #require(file.entries.first)
    #expect(file.entries.count == 1)
    let text = try #require(examples.manifests[entry.id])
    #expect(entry.source.sha256 == sha256Hex(Data(text.utf8)))
  }

  @Test func theToolAnswerOfTheDocGivesAnItemForEachRow() throws {
    let examples = try DocExamples()
    let manifest = try ExtensionManifest(text: try #require(examples.manifests["acme.bugs"]))
    let answer = try #require(examples.toolAnswers.first)

    let rows = try #require(manifest.rows(in: answer))
    let items = rows.compactMap { manifest.item(from: $0) }

    #expect(examples.toolAnswers.count == 1)
    #expect(!rows.isEmpty && items.count == rows.count)
    #expect(items.allSatisfy { $0.title != $0.id && $0.url != nil && $0.repo != nil && !$0.badges.isEmpty }, "\(items)")
  }

  @Test func theConfigOfTheDocNamesTheMarketplaceThatSbdReads() throws {
    let examples = try DocExamples()
    try #require(examples.configs.count == 1)

    let settings = try JSONCoding.convert(examples.configs[0], to: ExtensionSettings.self)

    #expect(
      settings.marketplaces.map(\.text) == [
        MarketplaceRef.builtIn.text, "acme/switchboard-extensions:marketplace.json",
      ])
  }

  // MARK: The whole file

  /// One character over the limit of a name and of a publisher.
  private static let tooLong = String(repeating: "x", count: 61)

  static let badFiles: [ManifestChange] = [
    .init("no schema", ["schema"], nil, names: ["schema"], in: marketplace),
    .init("a schema as text", ["schema"], "1", names: ["schema"], in: marketplace),
    .init("schema 0", ["schema"], 0, names: ["schema"], in: marketplace),
    .init("no name", ["name"], nil, names: ["name"], in: marketplace),
    .init("an empty name", ["name"], "", names: ["name"], in: marketplace),
    .init("a name that isn't text", ["name"], 7, names: ["name"], in: marketplace),
    .init("a bidirectional mark in the name", ["name"], "Example\u{202E}", names: ["name"], in: marketplace),
    .init("no extensions", ["extensions"], nil, names: ["extensions"], in: marketplace),
    .init("a name of 61 characters", ["name"], .string(tooLong), names: ["name"], in: marketplace),
    .init("extensions as an object", ["extensions"], [:], names: ["extensions"], in: marketplace),
    .init("extensions as null", ["extensions"], .null, names: ["extensions"], in: marketplace),
    .init("an unknown key", ["mirror"], "acme/mirror", names: ["mirror"], in: marketplace),
  ]

  @Test(arguments: badFiles)
  func aBadTopLevelFailsTheWholeFileByName(_ change: ManifestChange) throws {
    let json = try change.manifest()

    let error = #expect(throws: APIError.self) { try read(json) }

    let message = try #require(error).description
    #expect(change.named.allSatisfy(message.contains), "\(message)")
  }

  @Test(arguments: ["", "{", "[]", "7", "null", "not JSON"])
  func textThatIsNotAnObjectIsRefused(_ text: String) {
    #expect(throws: APIError.self) { try MarketplaceFile(text: text) }
  }

  static let laterSchemas: [Named<JSON>] = [
    Named("nothing else", ["schema": 2]),
    Named("a bad name", ["schema": 2, "name": 7, "extensions": []]),
    Named("extensions of another kind", ["schema": 2, "name": "Later", "extensions": ["acme.tickets": [:]]]),
    Named("an unknown key", ["schema": 2, "name": "Later", "extensions": [], "mirror": "acme/mirror"]),
    Named("a bad entry", ["schema": 2, "name": "Later", "extensions": [7]]),
  ]

  @Test(arguments: laterSchemas)
  func aLaterSchemaIsReportedBeforeAnyOtherError(_ file: Named<JSON>) throws {
    let error = #expect(throws: APIError.self) { try read(file.value) }

    let message = try #require(error).description
    #expect(message.contains("needs a newer Switchboard"), "\(message)")
  }

  // MARK: One bad entry

  private static func bad(_ name: String, _ path: [ManifestStep], _ value: JSON?, names named: String) -> ManifestChange
  {
    ManifestChange(name, ["extensions", 1] + path, value, names: [named], in: marketplace)
  }

  static let badEntries: [ManifestChange] = [
    bad("no id", ["id"], nil, names: "id"),
    bad("an id that isn't text", ["id"], 7, names: "id"),
    bad("an id without a dot", ["id"], "bugs", names: "id"),
    bad("an id with a capital letter", ["id"], "Acme.bugs", names: "id"),
    bad("an id that starts with a digit", ["id"], "1acme.bugs", names: "id"),
    bad("an id with a folder", ["id"], "../acme.bugs", names: "id"),
    bad("the id of Issues", ["id"], "issues", names: "issues"),
    bad("the id of Self-driving", ["id"], "selfdriving", names: "selfdriving"),
    bad("no name", ["name"], nil, names: "name"),
    bad("an empty name", ["name"], "", names: "name"),
    bad("a name of 61 characters", ["name"], .string(tooLong), names: "name"),
    bad("a publisher of 61 characters", ["publisher"], .string(tooLong), names: "publisher"),
    bad(
      "a description of 501 characters", ["description"], .string(String(repeating: "x", count: 501)),
      names: "description"),
    bad("a zero-width space in the name", ["name"], "Bugs\u{200B}", names: "name"),
    bad("a line break in the name", ["name"], "Bugs\nby Acme", names: "name"),
    bad("a description that isn't text", ["description"], 7, names: "description"),
    bad("an escape code in the description", ["description"], "\u{1B}[31mOpen bugs", names: "description"),
    bad("no publisher", ["publisher"], nil, names: "publisher"),
    bad("an empty publisher", ["publisher"], "", names: "publisher"),
    bad("a bidirectional mark in the publisher", ["publisher"], "Acme\u{202E}", names: "publisher"),
    bad("no source", ["source"], nil, names: "source"),
    bad("a source as text", ["source"], "acme/switchboard-extensions", names: "source"),
    bad("no repo", ["source", "repo"], nil, names: "repo"),
    bad("a repo with one part", ["source", "repo"], "acme", names: "repo"),
    bad("no path", ["source", "path"], nil, names: "path"),
    bad("a path that leaves the folder", ["source", "path"], "../manifest.json", names: "path"),
    bad("no commit", ["source", "commit"], nil, names: "commit"),
    bad("a branch as the commit", ["source", "commit"], "main", names: "commit"),
    bad("no hash", ["source", "sha256"], nil, names: "sha256"),
    bad("a hash that is too short", ["source", "sha256"], .string(commit), names: "sha256"),
    bad("an unknown key", ["homepage"], "https://acme.example.com", names: "homepage"),
    bad("an unknown key of the source", ["source", "ref"], "main", names: "ref"),
    bad("runsCode as text", ["runsCode"], "false", names: "runsCode"),
    bad("runsCode as a number", ["runsCode"], 0, names: "runsCode"),
    bad("runsCode as null", ["runsCode"], .null, names: "runsCode"),
  ]

  @Test(arguments: badEntries)
  func aBadEntryIsSkippedWithItsReasonAndTheRestLoads(_ change: ManifestChange) throws {
    let file = try read(change.manifest())

    #expect(file.entries.map(\.id) == ["acme.tickets", "acme.builds"])
    try #require(file.problems.count == 1, "\(file.problems)")
    let problem = file.problems[0].text
    #expect(problem.contains("extensions[1]") || problem.contains("acme.bugs"), "\(problem)")
    #expect(change.named.allSatisfy(problem.contains), "\(problem)")
  }

  @Test(arguments: [7, "acme.bugs", .null, []] as [JSON])
  func anEntryThatIsNotAnObjectIsSkipped(_ entry: JSON) throws {
    let file = try read(
      ManifestChange("an entry of another kind", ["extensions", 1], entry, in: marketplace).manifest())

    #expect(file.entries.map(\.id) == ["acme.tickets", "acme.builds"])
    #expect(file.problems.count == 1)
  }

  /// `sb` prints the error, so an escape code in it would act on the terminal.
  @Test(arguments: ["\u{1B}[2J", "\u{202E}", "\u{200B}\n"], [[], ["extensions", 1], ["extensions", 1, "source"]])
  func anUnknownKeyIsCleanedInTheError(_ hidden: String, _ place: [ManifestStep]) throws {
    let key = "\(hidden)mirror" + String(repeating: "x", count: 10_000)
    let json = try ManifestChange("a hostile key", place + [.key(key)], 1, in: marketplace).manifest()

    let message: String
    if place.isEmpty {
      message = try #require(#expect(throws: APIError.self) { try read(json) }).description
    } else {
      message = try #require(try read(json).problems.first).text
    }

    #expect(message.contains("mirror"))
    #expect(!ManifestReader.hidesCharacters(message))
    #expect(message.unicodeScalars.count <= 500)
  }

  @Test func anEntryWithoutADescriptionLoads() throws {
    let file = try read(
      ManifestChange("no description", ["extensions", 1, "description"], nil, in: marketplace).manifest())

    #expect(file.entries.map(\.description) == ["Open work.", "", "Open work."])
    #expect(file.problems.isEmpty)
  }

  @Test func eachBadEntryHasItsOwnProblem() throws {
    let file = try read(["schema": 1, "name": "Bad", "extensions": [7, entry("acme.bugs", "Bugs"), [:]]])

    #expect(file.entries.map(\.id) == ["acme.bugs"])
    #expect(file.problems.count == 2)
  }

  // MARK: Code

  @Test func anEntryThatRunsCodeIsSkippedWithTheReason() throws {
    let file = try read(
      ManifestChange("runs code", ["extensions", 1, "runsCode"], true, in: marketplace).manifest())

    #expect(file.entries.map(\.id) == ["acme.tickets", "acme.builds"])
    #expect(file.problems.count == 1)
    #expect(
      file.problems.first?.text.contains("runs code on this Mac, which Switchboard doesn't support yet") == true,
      "\(file.problems)")
  }

  @Test func anEntryThatSaysThatItRunsNoCodeLoads() throws {
    let file = try read(
      ManifestChange("runs no code", ["extensions", 1, "runsCode"], false, in: marketplace).manifest())

    #expect(file.entries.count == 3)
    #expect(file.problems.isEmpty)
  }

  // MARK: One id twice

  /// Which one a person would get must not depend on the order of the file.
  @Test func anIdThatOccursTwiceIsSkippedEachTime() throws {
    let file = try read([
      "schema": 1, "name": "Twice",
      "extensions": [entry("acme.bugs", "Bugs"), entry("acme.tickets", "Tickets"), entry("acme.bugs", "Other bugs")],
    ])

    #expect(file.entries.map(\.id) == ["acme.tickets"])
    #expect(!file.problems.isEmpty && file.problems.allSatisfy { $0.id == "acme.bugs" }, "\(file.problems)")
  }

  static let badTwins: [ManifestChange] = [
    .init("bad for its code", ["runsCode"], true, in: entry("acme.bugs", "Bugs")),
    .init("bad for its pin", ["source", "commit"], "main", in: entry("acme.bugs", "Bugs")),
    .init("bad for its publisher", ["publisher"], nil, in: entry("acme.bugs", "Bugs")),
  ]

  @Test(arguments: badTwins, [true, false])
  func aGoodEntryIsSkippedWhenABadOneHasItsId(_ twin: ManifestChange, _ badFirst: Bool) throws {
    let twins = [try twin.manifest(), entry("acme.bugs", "Bugs")]
    let entries = (badFirst ? twins : twins.reversed()) + [entry("acme.tickets", "Tickets")]

    let file = try read(["schema": 1, "name": "Twice", "extensions": .array(entries)])

    #expect(file.entries.map(\.id) == ["acme.tickets"])
  }

  // MARK: Limits

  private func file(entries count: Int) -> JSON {
    ["schema": 1, "name": "Many", "extensions": .array((0..<count).map { entry("acme.x\($0)", "X") })]
  }

  private func padded(toBytes count: Int) -> String {
    let text = marketplace.text
    return text + String(repeating: " ", count: count - text.utf8.count)
  }

  @Test func aFileOfTheMostEntriesLoadsThemAll() throws {
    #expect(MarketplaceFile.maxEntries == 500)
    #expect(try read(file(entries: MarketplaceFile.maxEntries)).entries.count == MarketplaceFile.maxEntries)
  }

  @Test func aFileOfOneMoreEntryIsRefused() throws {
    let json = file(entries: MarketplaceFile.maxEntries + 1)
    try #require(json.text.utf8.count < MarketplaceFile.maxBytes)

    let error = #expect(throws: APIError.self) { try read(json) }

    #expect(error?.description.contains("500") == true)
  }

  @Test func aFileOfTheMostBytesLoads() throws {
    #expect(MarketplaceFile.maxBytes == 256 * 1024)
    #expect(try MarketplaceFile(text: padded(toBytes: MarketplaceFile.maxBytes)).entries.count == 3)
  }

  @Test func aFileOfOneMoreByteIsRefused() {
    let text = padded(toBytes: MarketplaceFile.maxBytes + 1)

    let error = #expect(throws: APIError.self) { try MarketplaceFile(text: text) }

    #expect(error?.description.contains("256") == true)
  }

  @Test func theSizeLimitCountsBytesAndNotCharacters() throws {
    let text = marketplace.text + String(repeating: "\u{2003}", count: 100_000)
    try #require(text.count < MarketplaceFile.maxBytes)

    let error = #expect(throws: APIError.self) { try MarketplaceFile(text: text) }

    #expect(error?.description.contains("256") == true)
  }
}

// MARK: - Pins and refs

/// Both types go into a `gh api` path, so neither can hold text that changes which path that is.
@Suite struct ExtensionPinTests {
  private static let goodRepo = "acme/switchboard-extensions"
  private static let goodPath = "tickets/switchboard-extension.json"

  private func pin(
    repo: String = goodRepo, path: String = goodPath, commit: String = commit, sha256: String = sha256
  ) throws -> ExtensionPin {
    try ExtensionPin(repo: repo, path: path, commit: commit, sha256: sha256)
  }

  private func fields(
    repo: String = goodRepo, path: String = goodPath, commit: String = commit, sha256: String = sha256
  ) -> [String: JSON] {
    ["repo": .string(repo), "path": .string(path), "commit": .string(commit), "sha256": .string(sha256)]
  }

  private func decoded(_ fields: [String: JSON]) throws -> ExtensionPin {
    try JSONCoding.convert(JSON.object(fields), to: ExtensionPin.self)
  }

  static let badRepos: [Named<String>] = [
    Named("empty", ""), Named("one part", "acme"), Named("three parts", "acme/switchboard/extensions"),
    Named("no owner", "/extensions"), Named("no name", "acme/"), Named("a parent folder", "acme/.."),
    Named("this folder", "./extensions"), Named("a query", "acme/extensions?ref=main"),
    Named("a fragment", "acme/extensions#x"), Named("an escaped dot", "acme/%2e%2e"),
    Named("placeholders of gh", "{owner}/{repo}"), Named("a space", "acme/my extensions"),
    Named("a leading space", " acme/extensions"), Named("a trailing line break", "acme/extensions\n"),
    Named("a NUL", "acme/extensions\u{0}"), Named("a colon", "acme/extensions:x"),
    Named("a backslash", "acme\\extensions/x"), Named("a letter with an accent", "acm\u{E9}/extensions"),
    Named("a combining accent", "acme\u{301}/extensions"), Named("a non-ASCII digit", "acme/extensions\u{663}"),
  ]

  static let badPaths: [Named<String>] = [
    Named("empty", ""), Named("a leading slash", "/manifest.json"), Named("a trailing slash", "tickets/"),
    Named("an empty part", "tickets//manifest.json"), Named("a parent folder", "../manifest.json"),
    Named("a parent folder in the middle", "tickets/../manifest.json"),
    Named("a parent folder at the end", "tickets/.."), Named("this folder", "."),
    Named("this folder in the middle", "tickets/./manifest.json"), Named("a query", "manifest.json?ref=main"),
    Named("a fragment", "manifest.json#x"), Named("an escaped dot", "%2e%2e/manifest.json"),
    Named("an escaped slash", "tickets%2fmanifest.json"), Named("a placeholder of gh", "{owner}/manifest.json"),
    Named("a space", "my manifest.json"), Named("a trailing line break", "manifest.json\n"),
    Named("a carriage return and a line break", "manifest.json\r\n"),
    Named("a line break in the middle", "tickets\n/manifest.json"), Named("a NUL", "manifest\u{0}.json"),
    Named("a second colon", "tickets:manifest.json"), Named("a backslash", "tickets\\manifest.json"),
    Named("a letter with an accent", "tick\u{E9}ts.json"), Named("a combining accent", "ticke\u{301}ts.json"),
    Named("a non-ASCII digit", "tickets\u{663}.json"),
  ]

  /// Texts that are nearly `count` lowercase hex digits.
  private static func badDigits(_ count: Int) -> [Named<String>] {
    let digits = String(repeating: "a1b2", count: count / 4)
    let short = String(digits.dropLast())
    return [
      Named("empty", ""), Named("\(count - 1) digits", short), Named("\(count + 1) digits", digits + "a"),
      Named("uppercase", digits.uppercased()), Named("one uppercase digit", short + "A"),
      Named("a letter after f", short + "g"), Named("a trailing line break", digits + "\n"),
      Named("a line break as the last character", short + "\n"), Named("a leading space", " " + digits),
      Named("an Arabic digit", short + "\u{663}"), Named("a fullwidth digit", short + "\u{FF11}"),
      Named("a combining accent on the last digit", digits + "\u{301}"), Named("a NUL", short + "\u{0}"),
      Named("a second query value", short + "&"),
    ]
  }

  static let badCommits = badDigits(40) + [Named("a branch", "main"), Named("a hash of 64 digits", sha256)]
  static let badHashes = badDigits(64) + [Named("a commit", commit)]

  // MARK: The pin

  @Test func aGoodPinKeepsItsValues() throws {
    let pin = try pin()

    #expect(pin.repo == Self.goodRepo)
    #expect(pin.path == Self.goodPath)
    #expect(pin.commit == commit)
    #expect(pin.sha256 == sha256)
  }

  @Test func aPinsAPIPathNamesItsCommit() throws {
    #expect(
      try pin().apiPath
        == "repos/acme/switchboard-extensions/contents/tickets/switchboard-extension.json?ref=\(commit)")
  }

  @Test(arguments: badRepos)
  func aPinRefusesABadRepo(_ repo: Named<String>) {
    #expect(throws: (any Error).self) { try pin(repo: repo.value) }
    #expect(throws: (any Error).self) { try decoded(fields(repo: repo.value)) }
  }

  @Test(arguments: badPaths)
  func aPinRefusesABadPath(_ path: Named<String>) {
    #expect(throws: (any Error).self) { try pin(path: path.value) }
    #expect(throws: (any Error).self) { try decoded(fields(path: path.value)) }
  }

  @Test(arguments: badCommits)
  func aPinRefusesACommitThatIsNot40LowercaseHexDigits(_ commit: Named<String>) {
    #expect(throws: (any Error).self) { try pin(commit: commit.value) }
    #expect(throws: (any Error).self) { try decoded(fields(commit: commit.value)) }
  }

  @Test(arguments: badHashes)
  func aPinRefusesAHashThatIsNot64LowercaseHexDigits(_ sha256: Named<String>) {
    #expect(throws: (any Error).self) { try pin(sha256: sha256.value) }
    #expect(throws: (any Error).self) { try decoded(fields(sha256: sha256.value)) }
  }

  @Test(arguments: ["repo", "path", "commit", "sha256"])
  func halfAPinDoesNotDecode(_ key: String) throws {
    var fields = fields()
    #expect(try decoded(fields) == pin())

    fields[key] = nil

    #expect(throws: (any Error).self) { try decoded(fields) }
  }

  // MARK: The origin

  private func origin() throws -> ExtensionOrigin {
    ExtensionOrigin(
      marketplace: try MarketplaceRef("acme/switchboard-extensions:marketplace.json"), publisher: "Acme",
      pin: try pin())
  }

  /// config.json and the requests hold the origin as one flat object.
  private func originFields() -> [String: JSON] {
    fields().merging(["marketplace": "acme/switchboard-extensions:marketplace.json", "publisher": "Acme"]) { $1 }
  }

  @Test func anOriginIsOneFlatObject() throws {
    #expect(try JSONCoding.convert(origin(), to: JSON.self) == .object(originFields()))
  }

  @Test func anOriginDecodesFromItsFlatObject() throws {
    #expect(try JSONCoding.convert(JSON.object(originFields()), to: ExtensionOrigin.self) == origin())
  }

  @Test(arguments: ["marketplace", "publisher", "repo", "path", "commit", "sha256"])
  func anOriginThatLacksAFieldDoesNotDecode(_ key: String) {
    var fields = originFields()
    fields[key] = nil

    #expect(throws: (any Error).self) { try JSONCoding.convert(JSON.object(fields), to: ExtensionOrigin.self) }
  }

  @Test(arguments: [
    ("marketplace", "acme/switchboard-extensions"), ("repo", "acme"), ("path", "../manifest.json"),
    ("commit", "main"), ("sha256", "abc"),
  ])
  func anOriginChecksEachOfItsFields(_ key: String, _ value: String) {
    let fields = originFields().merging([key: .string(value)]) { $1 }

    #expect(throws: (any Error).self) { try JSONCoding.convert(JSON.object(fields), to: ExtensionOrigin.self) }
  }

  // MARK: The marketplace's ref

  @Test func aRefSplitsAtTheColon() throws {
    let ref = try MarketplaceRef("acme/switchboard-extensions:lists/marketplace.json")

    #expect(ref.repo == "acme/switchboard-extensions")
    #expect(ref.path == "lists/marketplace.json")
    #expect(ref.text == "acme/switchboard-extensions:lists/marketplace.json")
  }

  @Test func aRefsAPIPathNamesNoCommit() throws {
    #expect(
      try MarketplaceRef("acme/switchboard-extensions:marketplace.json").apiPath
        == "repos/acme/switchboard-extensions/contents/marketplace.json")
  }

  @Test func theBuiltInMarketplaceIsInSwitchboardsRepo() {
    #expect(MarketplaceRef.builtIn.text == "haacked/switchboard:extensions/marketplace.json")
  }

  private func expectRefused(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(throws: (any Error).self, sourceLocation: sourceLocation) { try MarketplaceRef(text) }
    #expect(throws: (any Error).self, sourceLocation: sourceLocation) {
      try JSONCoding.convert(JSON.string(text), to: MarketplaceRef.self)
    }
  }

  @Test(arguments: badRepos)
  func aRefRefusesABadRepo(_ repo: Named<String>) { expectRefused("\(repo.value):marketplace.json") }

  @Test(arguments: badPaths)
  func aRefRefusesABadPath(_ path: Named<String>) { expectRefused("acme/switchboard-extensions:\(path.value)") }

  @Test(arguments: ["", ":", "acme/switchboard-extensions", "acme/switchboard-extensions/marketplace.json"])
  func aRefWithoutBothPartsIsRefused(_ text: String) { expectRefused(text) }

  @Test func aRefIsTextInJSON() throws {
    let ref = try MarketplaceRef("acme/switchboard-extensions:marketplace.json")

    let json = try JSONCoding.convert(ref, to: JSON.self)

    #expect(json == "acme/switchboard-extensions:marketplace.json")
    #expect(try JSONCoding.convert(json, to: MarketplaceRef.self) == ref)
  }

  /// GitHub ignores the case of a repository's name and not the case of a path.
  @Test func refsAreEqualWhenOnlyTheCaseOfTheRepoDiffers() throws {
    let ref = try MarketplaceRef("acme/switchboard-extensions:marketplace.json")
    let sameRepo = try MarketplaceRef("Acme/Switchboard-Extensions:marketplace.json")
    let otherPath = try MarketplaceRef("acme/switchboard-extensions:Marketplace.json")

    #expect(ref == sameRepo)
    #expect(Set([ref, sameRepo]).count == 1)
    #expect(ref != otherPath)
  }
}

// MARK: - GitHub's answer

@Suite struct GitHubContentsTests {
  private static let bytes = Data(marketplace.text.utf8)

  /// GitHub's answer for a file, which breaks the base64 into lines. A nil in `changes` removes the key.
  private static func answer(_ bytes: Data = bytes, _ changes: [String: JSON?] = [:]) -> String {
    var object: [String: JSON] = [
      "type": "file", "encoding": "base64", "name": "marketplace.json", "path": "marketplace.json",
      "sha": .string(commit),
      "content": .string(
        bytes.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]) + "\n"),
    ]
    for (key, value) in changes { object[key] = value }
    return JSON.object(object).text
  }

  private func data(_ answer: String, maxBytes: Int = 10_000) throws -> Data {
    try GitHubContents.data(answer, maxBytes: maxBytes)
  }

  @Test func base64WithLineBreaksGivesTheFilesBytes() throws {
    let answer = Self.answer()
    try #require(answer.components(separatedBy: "\\n").count > 3)

    #expect(try data(answer) == Self.bytes)
  }

  @Test func base64WithoutLineBreaksGivesTheFilesBytes() throws {
    let answer = Self.answer(Self.bytes, ["content": .string(Self.bytes.base64EncodedString())])

    #expect(try data(answer) == Self.bytes)
  }

  /// The hash of a pin covers the exact bytes, so nothing may repair or trim them.
  @Test(arguments: [
    Named("an invalid UTF-8 byte", Data([0x7B, 0xFF, 0x7D])), Named("no last line break", Data("{}".utf8)),
    Named("a last line break", Data("{}\n".utf8)), Named("a byte order mark", Data([0xEF, 0xBB, 0xBF, 0x7B, 0x7D])),
    Named("a carriage return", Data("{\r\n}".utf8)), Named("a NUL", Data([0x7B, 0x00, 0x7D])),
  ])
  func theBytesStayAsTheyAre(_ bytes: Named<Data>) throws {
    #expect(try data(Self.answer(bytes.value)) == bytes.value)
  }

  static let badAnswers: [Named<String>] = [
    Named("a folder's list", "[\(answer())]"),
    Named("an empty folder's list", "[]"),
    Named("a folder", answer(bytes, ["type": "dir"])),
    Named("a symbolic link", answer(bytes, ["type": "symlink"])),
    Named("a submodule", answer(bytes, ["type": "submodule"])),
    Named("no type", answer(bytes, ["type": nil])),
    Named("a file over 1 MB", answer(bytes, ["encoding": "none", "content": ""])),
    Named("no encoding", answer(bytes, ["encoding": nil])),
    Named("another encoding", answer(bytes, ["encoding": "utf-8"])),
    Named("no content", answer(bytes, ["content": nil])),
    Named("content that isn't text", answer(bytes, ["content": 7])),
    Named("GitHub's error", #"{"message": "Not Found", "status": "404"}"#),
    Named("text", "not JSON"), Named("nothing", ""), Named("a cut answer", String(answer().dropLast(5))),
  ]

  @Test(arguments: badAnswers)
  func anAnswerThatIsNotAFileInBase64IsRefused(_ answer: Named<String>) {
    #expect(throws: APIError.self) { try data(answer.value) }
  }

  /// Only line breaks are ignored. A decoder that skips every unknown character would read these.
  @Test(arguments: ["aGVs*bG8=", "aGVs bG8=", "aGVs\\nbG8=", "aGVs-G8_", "aGVsbG8", "****"])
  func contentThatIsNotBase64IsRefused(_ content: String) {
    #expect(throws: APIError.self) { try data(Self.answer(Self.bytes, ["content": .string(content)])) }
  }

  @Test func aFileOfTheMostBytesIsRead() throws {
    let bytes = Data(repeating: 0x20, count: 1_000)

    #expect(try data(Self.answer(bytes), maxBytes: 1_000) == bytes)
  }

  @Test func aFileOfOneMoreByteIsRefused() {
    #expect(throws: APIError.self) {
      try data(Self.answer(Data(repeating: 0x20, count: 1_001)), maxBytes: 1_000)
    }
  }
}
