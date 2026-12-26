import Foundation
import Testing

@testable import SwitchboardCore

/// `extensions` in config.json. A bad section names no fixture and leaves the other keys alone.
@Suite struct ExtensionsConfigTests {
  func config(_ section: String) throws -> Config {
    try JSONCoding.decode(Config.self, from: #"{"liveCap": 7, "extensions": \#(section)}"#)
  }

  @Test func theSectionNamesTheFixtureFile() throws {
    #expect(try config(#"{"fixture": "~/items.json"}"#).extensions.fixture == "~/items.json")
  }

  @Test(arguments: ["7", #""~/items.json""#, #"{"fixture": 7}"#, #"{"fixture": {"path": "x"}}"#, "null", "{}"])
  func aBadSectionNamesNoFixtureAndKeepsTheRestOfTheConfig(_ text: String) throws {
    let config = try config(text)

    #expect(config.extensions.fixture == nil)
    #expect(config.liveCap == 7)
  }

  @Test func theBrowserSignInHasDefaults() throws {
    let usual = try config("{}").extensions
    let own = try config(#"{"open": "/tmp/open", "signInSeconds": 5}"#).extensions

    #expect(usual.open == "/usr/bin/open" && usual.signInSeconds == 300)
    #expect(own.open == "/tmp/open" && own.signInSeconds == 5)
  }

  // MARK: Installed extensions

  private static let good = #"{"approved": "abc123", "enabled": true, "settings": {"team": "doors"}}"#

  @Test func theSectionHoldsTheInstalledExtensions() throws {
    let extensions = try config(
      #"{"installed": {"acme.tickets": \#(Self.good), "acme.bugs": {"enabled": false, "settings": {}}}}"#
    ).extensions

    let tickets = try #require(extensions.installed["acme.tickets"])
    #expect(tickets.approved == "abc123")
    #expect(tickets.enabled)
    #expect(tickets.settings == ["team": "doors"])
    let bugs = try #require(extensions.installed["acme.bugs"])
    #expect(bugs.approved == nil)
    #expect(!bugs.enabled)
    #expect(bugs.settings == [:])
  }

  @Test(arguments: [
    "7", #""on""#, "[]", #"{"approved": 7, "enabled": true, "settings": {}}"#,
    #"{"approved": "abc123", "enabled": "yes", "settings": {}}"#,
    #"{"approved": "abc123", "enabled": true, "settings": []}"#,
    #"{"approved": "abc123", "enabled": true, "settings": {"team": 7}}"#,
  ])
  func aBadInstalledEntryIsSkippedAndTheRestStays(_ entry: String) throws {
    let config = try config(
      #"{"fixture": "~/items.json", "installed": {"acme.bugs": \#(entry), "acme.tickets": \#(Self.good)}}"#)

    #expect(config.extensions.installed["acme.bugs"] == nil)
    #expect(config.extensions.installed["acme.tickets"]?.settings == ["team": "doors"])
    #expect(config.extensions.fixture == "~/items.json")
    #expect(config.liveCap == 7)
  }

  @Test func theSectionRoundTrips() throws {
    let extensions = try config(
      #"{"fixture": "~/items.json", "installed": {"acme.tickets": \#(Self.good)}, "allowLoopback": true, "security": "/tmp/security"}"#
    ).extensions

    #expect(try JSONCoding.convert(extensions, to: ExtensionSettings.self) == extensions)
  }

  // MARK: Test switches

  @Test func theSectionTurnsOnLoopbackAndNamesTheSecurityProgram() throws {
    let extensions = try config(#"{"allowLoopback": true, "security": "/tmp/security"}"#).extensions

    #expect(extensions.allowLoopback == true)
    #expect(extensions.security == "/tmp/security")
  }

  @Test(arguments: ["{}", #"{"allowLoopback": false}"#, #"{"allowLoopback": "yes"}"#, #"{"allowLoopback": 1}"#])
  func loopbackIsOffUnlessTheSectionSaysTrue(_ section: String) throws {
    let config = try config(section)

    #expect(config.extensions.allowLoopback != true)
    #expect(config.liveCap == 7)
  }

  @Test func aSectionWithoutInstalledExtensionsHasNone() throws {
    #expect(try config("{}").extensions.installed.isEmpty)
  }

  // MARK: Marketplaces

  private static let acme = "acme/switchboard-extensions:marketplace.json"

  private func marketplaces(_ list: String) throws -> [String] {
    try config(#"{"marketplaces": \#(list)}"#).extensions.marketplaces.map(\.text)
  }

  private static let builtIn = MarketplaceRef.builtIn.text

  @Test(arguments: ["{}", #"{"marketplaces": []}"#])
  func aSectionWithoutMarketplacesHasTheBuiltInOne(_ section: String) throws {
    #expect(try config(section).extensions.marketplaces == [.builtIn])
  }

  @Test(arguments: [#"{"liveCap": 7}"#, #"{"extensions": 7}"#])
  func aConfigWithoutAGoodSectionHasTheBuiltInMarketplace(_ text: String) throws {
    #expect(try JSONCoding.decode(Config.self, from: text).extensions.marketplaces == [.builtIn])
  }

  @Test func theBuiltInMarketplaceComesFirst() throws {
    #expect(
      try marketplaces(#"["\#(Self.acme)", "example/lists:a.json"]"#)
        == [Self.builtIn, Self.acme, "example/lists:a.json"])
  }

  @Test func theBuiltInMarketplaceStaysFirstWhenTheListNamesItToo() throws {
    #expect(
      try marketplaces(#"["\#(Self.acme)", "Haacked/Switchboard:extensions/marketplace.json"]"#)
        == [Self.builtIn, Self.acme])
  }

  @Test func aMarketplaceThatTheListNamesTwiceIsReadOnce() throws {
    let list = #"["\#(Self.acme)", "\#(Self.acme)", "ACME/switchboard-extensions:marketplace.json"]"#

    #expect(try marketplaces(list) == [Self.builtIn, Self.acme])
  }

  @Test(arguments: [
    "7", "null", "{}", #""acme""#, #""acme/lists""#, #""../lists:a.json""#, #""acme/lists:../a.json""#,
    #""acme/lists:a.json?ref=main""#, #""acme/lists:a:b.json""#,
  ])
  func aBadMarketplaceIsSkippedAndTheOthersStay(_ entry: String) throws {
    #expect(try marketplaces(#"[\#(entry), "\#(Self.acme)"]"#) == [Self.builtIn, Self.acme])
  }

  @Test func aLongListOfMarketplacesIsCutAt20() throws {
    let refs = (0..<30).map { "acme/lists:\($0).json" }

    let read = try marketplaces(JSON.array(refs.map(JSON.string)).text)

    #expect(read.count == 20)
    #expect(read == Array(([Self.builtIn] + refs).prefix(read.count)))
  }

  // MARK: Order

  /// `issues` is no extension, and a later version can use it.
  @Test func theOrderKeepsEachIdAlsoOneThatSbdDoesNotKnow() throws {
    let order = try config(#"{"order": ["issues", "acme.tickets", "acme.gone"]}"#).extensions.order

    #expect(order == ["issues", "acme.tickets", "acme.gone"])
  }

  @Test func anIdThatTheOrderHoldsTwiceKeepsItsFirstPlace() throws {
    let order = try config(#"{"order": ["acme.tickets", "acme.bugs", "acme.tickets"]}"#).extensions.order

    #expect(order == ["acme.tickets", "acme.bugs"])
  }

  @Test func aSectionWithoutAnOrderHasNone() throws {
    #expect(try config("{}").extensions.order.isEmpty)
  }

  @Test func anEntryOfTheOrderThatIsNotTextIsSkipped() throws {
    #expect(try config(#"{"order": [7, "acme.tickets", null, {}]}"#).extensions.order == ["acme.tickets"])
  }

  // MARK: A bad list

  @Test(
    arguments: ["marketplaces", "order"], ["7", "true", #""acme.tickets""#, #"{"acme.tickets": 1}"#, "null", "[1e999]"])
  func aBadListIsSkippedAndTheOtherKeysStay(_ key: String, _ value: String) throws {
    let config = try config(
      #"{"\#(key)": \#(value), "installed": {"acme.tickets": \#(Self.good)}, "allowLoopback": true}"#)

    #expect(config.extensions.marketplaces == [.builtIn])
    #expect(config.extensions.order.isEmpty)
    #expect(config.extensions.installed["acme.tickets"]?.approved == "abc123")
    #expect(config.extensions.allowLoopback)
    #expect(config.liveCap == 7)
  }

  // MARK: Where an extension came from

  private static let source: [String: JSON] = [
    "marketplace": .string(acme), "publisher": "Acme", "repo": "acme/switchboard-extensions",
    "path": "tickets/switchboard-extension.json", "commit": .string(String(repeating: "a1", count: 20)),
    "sha256": .string(String(repeating: "b2", count: 32)),
  ]

  /// The config of one extension from `source` beside one from a local file.
  private func config(source: JSON) throws -> Config {
    let bugs: JSON = ["approved": "abc123", "enabled": true, "settings": [:], "source": source]
    return try config(#"{"installed": {"acme.bugs": \#(bugs.text), "acme.tickets": \#(Self.good)}}"#)
  }

  @Test func anInstalledExtensionNamesItsSource() throws {
    let source = try #require(try config(source: .object(Self.source)).extensions.installed["acme.bugs"]?.source)

    #expect(source.marketplace.text == Self.acme)
    #expect(source.publisher == "Acme")
    #expect(try JSONCoding.convert(source, to: JSON.self) == .object(Self.source))
  }

  @Test func anExtensionFromALocalFileHasNoSource() throws {
    let tickets = try #require(try config(source: .object(Self.source)).extensions.installed["acme.tickets"])

    #expect(tickets.source == nil)
    #expect(try JSONCoding.convert(tickets, to: JSON.self)["source"] == nil)
  }

  static let badSources: [Named<JSON>] =
    [
      Named("null", .null), Named("text", .string(acme)), Named("empty", [:]),
      Named("a bad marketplace", .object(source.merging(["marketplace": "acme"]) { $1 })),
      Named("a bad repo", .object(source.merging(["repo": "acme"]) { $1 })),
      Named("a bad path", .object(source.merging(["path": "../manifest.json"]) { $1 })),
      Named("a branch as the commit", .object(source.merging(["commit": "main"]) { $1 })),
      Named(
        "an uppercase hash", .object(source.merging(["sha256": .string(String(repeating: "B2", count: 32))]) { $1 })),
      Named("a publisher that isn't text", .object(source.merging(["publisher": 7]) { $1 })),
    ] + source.keys.sorted().map { key in Named("no \(key)", .object(source.filter { $0.key != key })) }

  /// Read as a local file, such an entry would run without the check of its hash.
  @Test(arguments: badSources)
  func anInstalledEntryWithABadSourceIsSkippedAndTheRestStays(_ source: Named<JSON>) throws {
    let config = try config(source: source.value)

    #expect(config.extensions.installed["acme.bugs"] == nil)
    #expect(config.extensions.installed["acme.tickets"]?.approved == "abc123")
    #expect(config.liveCap == 7)
  }

  @Test func theMarketplaceKeysRoundTrip() throws {
    let installed = JSON.object(["acme.bugs": ["enabled": true, "source": .object(Self.source)]])
    let extensions = try config(
      #"{"marketplaces": ["\#(Self.acme)"], "order": ["acme.bugs"], "installed": \#(installed.text)}"#
    ).extensions
    try #require(extensions.installed["acme.bugs"]?.source != nil)

    #expect(try JSONCoding.convert(extensions, to: ExtensionSettings.self) == extensions)
  }

  // MARK: The yes to a sign-in

  @Test func aYesToASignInRoundTripsAndOneThatCannotBeReadIsNone() throws {
    let yes = ApprovedSignIn(
      server: "https://tickets.example.com/mcp", hosts: .init(issuer: "a.test", page: "b.test", token: "a.test"))
    let entry = InstalledExtension(approved: "abc123", approvedSignIn: yes)
    #expect(try JSONCoding.convert(entry, to: InstalledExtension.self) == entry)

    for damaged in [JSON.null, "yes", ["server": "https://tickets.example.com/mcp"]] {
      let json = JSON.object(["approved": "abc123", "enabled": true, "approvedSignIn": damaged])
      #expect(try JSONCoding.convert(json, to: InstalledExtension.self) == InstalledExtension(approved: "abc123"))
    }
  }

  // MARK: The list of extensions

  @Test func anExtensionInfoWithoutASourceDecodesFromAnAnswerThatLacksTheKeys() throws {
    let info = ExtensionInfo(id: "acme.tickets", name: "Tickets", enabled: true, state: .ready)
    var answer = try #require(try JSONCoding.convert(info, to: JSON.self).object)
    answer["source"] = nil
    answer["updateAvailable"] = nil

    let decoded = try JSONCoding.convert(JSON.object(answer), to: ExtensionInfo.self)

    #expect(decoded.source == nil)
    #expect(decoded.updateAvailable != true)
  }

  @Test func anExtensionInfoKeepsItsSourceAndItsUpdateThroughJSON() throws {
    var info = ExtensionInfo(id: "acme.tickets", name: "Tickets", enabled: true, state: .ready)
    info.source = try JSONCoding.convert(JSON.object(Self.source), to: ExtensionOrigin.self)
    info.updateAvailable = true

    #expect(try JSONCoding.convert(info, to: ExtensionInfo.self) == info)
  }
}
