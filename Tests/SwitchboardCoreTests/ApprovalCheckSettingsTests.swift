import Foundation
import Testing

@testable import SwitchboardCore

/// The `github.approvalChecks` setting in config.json.
@Suite struct ApprovalCheckSettingsTests {
  /// A config whose `github.approvalChecks` is the JSON text `value`, beside other settings.
  static func config(_ value: String) throws -> Config {
    try JSONCoding.decode(
      Config.self,
      from: #"{"idleStopSeconds": 30, "github": {"pollSeconds": 7, "approvalChecks": \#(value)}}"#)
  }

  @Test func noKeyNamesNoChecks() throws {
    let c = try JSONCoding.decode(Config.self, from: #"{"github": {"pollSeconds": 7}}"#)

    #expect(c.github.approvalChecks.isEmpty)
    #expect(c.github.approvalChecks(of: "acme/widgets") == [])
  }

  @Test func aListNamesTheReposChecks() throws {
    let c = try Self.config(#"{"acme/widgets": ["Team sign-off", "Security sign-off"]}"#)

    #expect(c.github.approvalChecks(of: "acme/widgets") == ["Team sign-off", "Security sign-off"])
  }

  @Test(arguments: ["acme/widgets", "Acme/Widgets", "ACME/WIDGETS"])
  func theRepoMatchesInAnyCase(_ repository: String) throws {
    let c = try Self.config(#"{"Acme/widgets": ["Team sign-off"]}"#)

    #expect(c.github.approvalChecks(of: repository) == ["Team sign-off"])
  }

  @Test(arguments: ["acme/gadgets", "widgets", "acme/widgets-2", ""])
  func anotherRepoHasNoChecks(_ repository: String) throws {
    let c = try Self.config(#"{"acme/widgets": ["Team sign-off"]}"#)

    #expect(c.github.approvalChecks(of: repository) == [])
  }

  @Test func keysThatDifferOnlyInCaseAreJoined() throws {
    let c = try Self.config(#"{"acme/widgets": ["Team sign-off"], "Acme/Widgets": ["Security sign-off"]}"#)

    #expect(Set(c.github.approvalChecks(of: "acme/widgets")) == ["Team sign-off", "Security sign-off"])
  }

  @Test(arguments: [
    #""Team sign-off""#, "3", "true", "null", #"{"name": "Team sign-off"}"#, #"[""]"#, #"["  "]"#, #"["\t\n"]"#, "[3]",
    #"["Team sign-off", 3]"#, #"["Team sign-off", " "]"#,
  ])
  func aBadEntryIsSkippedAndTheRestStillDecodes(_ entry: String) throws {
    let c = try Self.config(#"{"acme/widgets": \#(entry), "acme/gadgets": ["Team sign-off"]}"#)

    #expect(c.github.approvalChecks(of: "acme/widgets") == [])
    #expect(c.github.approvalChecks(of: "acme/gadgets") == ["Team sign-off"])
    #expect(c.github.pollSeconds == 7)
    #expect(c.idleStopSeconds == 30)
  }

  @Test(arguments: ["widgets", "", "acme/", "acme/widgets/extra", "https://github.com/acme/widgets", "acme/my widgets"])
  func aKeyThatIsNotAnOwnerAndNameIsSkippedAndTheRestStillDecodes(_ key: String) throws {
    let c = try Self.config(#"{"\#(key)": ["Security sign-off"], "acme/gadgets": ["Team sign-off"]}"#)

    #expect(c.github.approvalChecks == ["acme/gadgets": ["Team sign-off"]])
    #expect(c.github.pollSeconds == 7)
  }

  @Test(arguments: [#""Team sign-off""#, "3", "true", "null", #"["Team sign-off"]"#])
  func aValueThatIsNotAnObjectNamesNoChecksAndTheRestStillDecodes(_ value: String) throws {
    let c = try Self.config(value)

    #expect(c.github.approvalChecks.isEmpty)
    #expect(c.github.pollSeconds == 7)
    #expect(c.idleStopSeconds == 30)
  }

  @Test func theSettingSurvivesARoundTrip() throws {
    var s = GitHubSettings()
    s.approvalChecks = ["acme/widgets": ["Team sign-off"]]

    #expect(try JSONCoding.convert(s, to: GitHubSettings.self) == s)
  }
}
