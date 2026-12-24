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
}
