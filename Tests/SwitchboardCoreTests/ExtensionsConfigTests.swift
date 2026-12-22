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
}
