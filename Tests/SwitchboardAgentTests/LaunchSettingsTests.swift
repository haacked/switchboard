import Foundation
import Testing

@testable import SwitchboardCore

private let codeMode = "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE"

/// Values that a decoder, a shell, or a merge that tests a key's value instead of its presence could change.
private let edgeValues: [String] = ["", "null", "0", "007", "  42  ", "~/x", #"{"a":"b\"c"}"#, "1"]

/// config.env shapes, each with values from `edgeValues`.
private let edgeEnvs: [[String: String]] = [
  [:],
  ["EMPTY": ""],
  ["NULLISH": "null"],
  ["PADDED": "007", "SPACED": "  42  "],
  ["TILDE": "~/x", "JSONISH": #"{"a":"b\"c"}"#],
  [codeMode: "1", "SB_BUILD_SLOTS": "3"],
  ["CLAUDE_CODE_AUTO_COMPACT_WINDOW": "50000"],
]

/// claudeArgs shapes.
private let edgeArgs: [[String]] = [
  [],
  ["--verbose"],
  ["--add-dir", "/tmp/a b", "--verbose"],
  ["--model", "sonnet", "--permission-mode", "default"],
  ["--", "null", ""],
]

/// `LaunchSettings` is what config.json's `env` and `claudeArgs` held when a session started its conversation. A launch applies
/// the current env plus each saved key that the current env lacks, and passes the saved claudeArgs in place of the
/// current ones. Without a snapshot, a launch gets the current values exactly.
@Suite struct LaunchSettingsTests {
  // MARK: env

  @Test func theMergeFillsOnlyTheDeletedKeys() {
    let saved = LaunchSettings(env: [codeMode: "1", "SB_BUILD_SLOTS": "3", "GONE": "x"], claudeArgs: [])

    let merged = saved.merged(env: ["SB_BUILD_SLOTS": "5", "NEW": "y"])

    #expect(merged == [codeMode: "1", "SB_BUILD_SLOTS": "5", "GONE": "x", "NEW": "y"])
  }

  /// Only a deleted key falls back to the snapshot. A value that is empty, `null`, or `0` is still the config's.
  @Test(arguments: edgeValues)
  func theConfigsValueWinsWhateverItHolds(_ value: String) {
    let saved = LaunchSettings(env: ["SB_TEST_MARK": "saved"], claudeArgs: [])

    #expect(saved.merged(env: ["SB_TEST_MARK": value]) == ["SB_TEST_MARK": value])
  }

  /// The merge returns a saved value as config.json had it. sbd expands a `~` afterwards, as for config.env.
  @Test(arguments: edgeValues)
  func aSavedValueComesBackUnchanged(_ value: String) {
    let saved = LaunchSettings(env: ["SB_TEST_MARK": value], claudeArgs: [])

    #expect(saved.merged(env: [:]) == ["SB_TEST_MARK": value])
  }

  /// Environment names are case-sensitive, so a key that differs only in case is another key.
  @Test func aKeyThatDiffersOnlyInCaseIsAnotherKey() {
    let saved = LaunchSettings(env: ["Sb_Mark": "saved"], claudeArgs: [])

    #expect(saved.merged(env: ["SB_MARK": "current"]) == ["Sb_Mark": "saved", "SB_MARK": "current"])
  }

  /// A variable that a pane also gets from sbd's environment or from an attaching terminal, such as SSH_AUTH_SOCK,
  /// falls back to that value once config.env drops it, as it did before snapshots.
  @Test(arguments: PaneEnvironment.fallsBack.sorted())
  func aSavedKeyThatFallsBackIsNotKept(_ key: String) {
    let saved = LaunchSettings(env: [key: "/tmp/config-agent", codeMode: "1"], claudeArgs: [])
    let optional: LaunchSettings? = saved

    #expect(saved.merged(env: [:]) == [codeMode: "1"])
    #expect(optional.merged(env: [:]) == [codeMode: "1"])
  }

  @Test(arguments: PaneEnvironment.fallsBack.sorted())
  func aKeyThatFallsBackKeepsTheConfigsValue(_ key: String) {
    let saved = LaunchSettings(env: [key: "saved"], claudeArgs: [])

    #expect(saved.merged(env: [key: "current"]) == [key: "current"])
  }

  @Test func theKeysThatFallBackHoldWhatSbdGivesPanesAndSshAuthSock() {
    #expect(PaneEnvironment.fallsBack.isSuperset(of: PaneEnvironment.inherited))
    #expect(PaneEnvironment.fallsBack.isSuperset(of: PaneEnvironment.setBySbd(shell: "/bin/zsh").keys))
    #expect(PaneEnvironment.fallsBack.isSuperset(of: ["PATH", "SHELL", "TERM"]))
    #expect(PaneEnvironment.fallsBack.contains("SSH_AUTH_SOCK"))
    #expect(!PaneEnvironment.fallsBack.contains(codeMode))
  }

  // MARK: claudeArgs

  /// A session that started with no claudeArgs keeps none. An empty saved list is a list, not a missing one.
  @Test(arguments: edgeArgs)
  func savedClaudeArgsComeBackInTheirOrder(_ args: [String]) {
    let saved: LaunchSettings? = LaunchSettings(env: [:], claudeArgs: args)

    #expect(saved.args(current: ["--debug", "--model", "opus"]) == args)
  }

  // MARK: No snapshot

  @Test(arguments: edgeEnvs)
  func noSnapshotGivesTheCurrentEnvExactly(_ env: [String: String]) {
    let none: LaunchSettings? = nil

    #expect(none.merged(env: env) == env)
  }

  @Test(arguments: edgeArgs)
  func noSnapshotGivesTheCurrentClaudeArgsExactly(_ args: [String]) {
    let none: LaunchSettings? = nil

    #expect(none.args(current: args) == args)
  }

  @Test func aSnapshotOnTheOptionalAppliesAsItDoesUnwrapped() {
    let saved: LaunchSettings? = LaunchSettings(env: [codeMode: "1"], claudeArgs: ["--verbose"])

    #expect(saved.merged(env: ["NEW": "y"]) == [codeMode: "1", "NEW": "y"])
    #expect(saved.args(current: ["--debug"]) == ["--verbose"])
  }

  // MARK: A snapshot of the current config

  /// A session whose config.json has not changed since it started launches with the config's env and claudeArgs.
  @Test(arguments: edgeEnvs, edgeArgs)
  func aSnapshotThatMatchesTheConfigGivesTheConfigExactly(_ env: [String: String], _ args: [String]) {
    let saved: LaunchSettings? = LaunchSettings(env: env, claudeArgs: args)

    #expect(saved.merged(env: env) == env)
    #expect(saved.args(current: args) == args)
  }

  // MARK: Codable

  @Test func aSessionThatAnOlderSbdStoredHasNoLaunchSettings() throws {
    let json = #"{"id":"s1","name":"one","cwd":"/a","claudeSessionId":"u1","created":5,"started":true,"done":false}"#

    #expect(try JSONCoding.decode(Session.self, from: json).launchSettings == nil)
  }

  @Test(arguments: edgeEnvs)
  func aSessionKeepsItsLaunchSettings(_ env: [String: String]) throws {
    var s = Session(id: "s1", name: "one", cwd: "/a", claudeSessionId: "u1", created: 5)
    s.launchSettings = LaunchSettings(env: env, claudeArgs: ["--add-dir", "/tmp/a b", ""])

    let decoded = try JSONCoding.decode(Session.self, from: try JSONCoding.encode(s))

    #expect(decoded.launchSettings == s.launchSettings)
  }

  /// The store holds this shape, and `IntegrationTests.LaunchSettingsTests` reads it.
  @Test func launchSettingsDecodeFromTheStoredShape() throws {
    let json = #"{"env":{"CLAUDE_CODE_EXPERIMENTAL_CODE_MODE":"1"},"claudeArgs":["--verbose"]}"#

    let decoded = try JSONCoding.decode(LaunchSettings.self, from: json)

    #expect(decoded == LaunchSettings(env: [codeMode: "1"], claudeArgs: ["--verbose"]))
  }

  @Test func aSessionStoresItsLaunchSettingsUnderLaunchSettings() throws {
    var s = Session(id: "s1", name: "one", cwd: "/a", claudeSessionId: "u1", created: 5)
    s.launchSettings = LaunchSettings(env: [codeMode: "1"], claudeArgs: [])

    let stored = try JSON(encoding: s)

    #expect(stored["launchSettings"] == ["env": [codeMode: "1"], "claudeArgs": []])
  }
}
