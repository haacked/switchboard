import Foundation
import Testing

@testable import SwitchboardCore

/// config.json's `doneWorktrees`: whether sbd removes the worktree of a session that is marked Done. The default is on,
/// so a value that sbd can't read keeps every worktree.
@Suite struct DoneWorktreeSettingsTests {
  /// The reason that the settings keep the repository's worktree, or nil when they remove it or are off.
  func keepReason(_ settings: DoneWorktreeSettings, _ repository: String?) -> String? {
    if case .keep(let reason) = settings.decision(repository: repository) { reason } else { nil }
  }

  // MARK: The default and the global value

  @Test(arguments: [nil, .null, [:], ["repos": [:]]] as [JSON?])
  func aSectionThatSetsNothingRemovesTheWorktree(_ section: JSON?) {
    let settings = DoneWorktreeSettings(parsing: section)

    #expect(settings.unread.isEmpty)
    #expect(settings.decision(repository: "acme/widgets") == .remove)
    #expect(settings.decision(repository: nil) == .remove)
  }

  @Test func anEmptyConfigRemovesTheWorktree() throws {
    let config = try JSONCoding.decode(Config.self, from: "{}")

    #expect(config.doneWorktrees.decision(repository: "acme/widgets") == .remove)
  }

  @Test(arguments: ["acme/widgets", nil] as [String?])
  func aGlobalFalseTurnsTheFeatureOff(_ repository: String?) {
    #expect(DoneWorktreeSettings(parsing: ["remove": false]).decision(repository: repository) == .off)
  }

  @Test(arguments: ["acme/widgets", nil] as [String?])
  func aGlobalTrueRemovesTheWorktree(_ repository: String?) {
    #expect(DoneWorktreeSettings(parsing: ["remove": true]).decision(repository: repository) == .remove)
  }

  // MARK: Overrides

  @Test(arguments: ["Acme/Widgets", "acme/widgets", "ACME/WIDGETS"])
  func anOverrideTurnsTheFeatureOffForItsRepository(_ repository: String) {
    let settings = DoneWorktreeSettings(parsing: ["remove": true, "repos": ["Acme/Widgets": ["remove": false]]])

    #expect(settings.unread.isEmpty)
    #expect(settings.decision(repository: repository) == .off)
  }

  @Test(arguments: ["Acme/Widgets", "acme/widgets", "ACME/WIDGETS"])
  func anOverrideTurnsTheFeatureOnForItsRepository(_ repository: String) {
    let settings = DoneWorktreeSettings(parsing: ["remove": false, "repos": ["Acme/Widgets": ["remove": true]]])

    #expect(settings.unread.isEmpty)
    #expect(settings.decision(repository: repository) == .remove)
  }

  @Test(arguments: ["acme/other", "other/widgets", "acme/widgets2", "widgets"])
  func aRepositoryWithoutAnOverrideFollowsTheGlobalValue(_ repository: String) {
    let on = DoneWorktreeSettings(parsing: ["repos": ["acme/widgets": ["remove": false]]])
    let off = DoneWorktreeSettings(parsing: ["remove": false, "repos": ["acme/widgets": ["remove": true]]])

    #expect(on.decision(repository: repository) == .remove)
    #expect(off.decision(repository: repository) == .off)
  }

  /// sbd can't tell whether an override names a repository that has no origin on GitHub.
  @Test(arguments: [true, false], [true, false])
  func aRepositoryWithoutANameKeepsItsWorktreeWhileOverridesExist(global: Bool, override: Bool) throws {
    let settings = DoneWorktreeSettings(
      parsing: ["remove": .bool(global), "repos": ["acme/widgets": ["remove": .bool(override)]]])

    let reason = try #require(keepReason(settings, nil))

    #expect(reason.contains("doneWorktrees.repos"), "\(reason)")
  }

  // MARK: Values that sbd can't read

  /// A section that sbd can't read in full, and the key that the reason must name.
  struct Unreadable: Sendable, CustomTestStringConvertible {
    let section: JSON
    let key: String
    var testDescription: String { section.text }

    init(_ section: JSON, _ key: String) {
      self.section = section
      self.key = key
    }
  }

  static let unreadable: [Unreadable] = [
    // The section is not an object.
    Unreadable(false, "doneWorktrees"),
    Unreadable("off", "doneWorktrees"),
    Unreadable(0, "doneWorktrees"),
    Unreadable([], "doneWorktrees"),
    // `remove` is not a boolean.
    Unreadable(["remove": "false"], "doneWorktrees.remove"),
    Unreadable(["remove": 0], "doneWorktrees.remove"),
    Unreadable(["remove": 1], "doneWorktrees.remove"),
    Unreadable(["remove": .null], "doneWorktrees.remove"),
    Unreadable(["remove": [:]], "doneWorktrees.remove"),
    // A key is misspelled.
    Unreadable(["removed": false], "doneWorktrees.removed"),
    Unreadable(["Remove": false], "doneWorktrees.Remove"),
    Unreadable(["remove": true, "repo": ["acme/widgets": ["remove": false]]], "doneWorktrees.repo"),
    Unreadable(["acme/widgets": ["remove": false]], "doneWorktrees.acme/widgets"),
    // `repos` is not an object.
    Unreadable(["repos": []], "doneWorktrees.repos"),
    Unreadable(["repos": "acme/widgets"], "doneWorktrees.repos"),
    Unreadable(["repos": .null], "doneWorktrees.repos"),
    // An override is not an object.
    Unreadable(["repos": ["acme/widgets": false]], "doneWorktrees.repos.acme/widgets"),
    Unreadable(["repos": ["acme/widgets": .null]], "doneWorktrees.repos.acme/widgets"),
    // An override has no `remove`.
    Unreadable(["repos": ["acme/widgets": [:]]], "doneWorktrees.repos.acme/widgets"),
    // An override's `remove` is not a boolean.
    Unreadable(["repos": ["acme/widgets": ["remove": "false"]]], "doneWorktrees.repos.acme/widgets.remove"),
    Unreadable(["repos": ["acme/widgets": ["remove": 0]]], "doneWorktrees.repos.acme/widgets.remove"),
    Unreadable(["repos": ["acme/widgets": ["remove": .null]]], "doneWorktrees.repos.acme/widgets.remove"),
    // An override's key is misspelled, with and without a `remove` beside it.
    Unreadable(["repos": ["acme/widgets": ["removed": false]]], "doneWorktrees.repos.acme/widgets.removed"),
    Unreadable(
      ["repos": ["acme/widgets": ["remove": true, "keep": true]]], "doneWorktrees.repos.acme/widgets.keep"),
    // An override's name can't match an `owner/name` that sbd reads from an origin.
    Unreadable(["repos": ["widgets": ["remove": false]]], "doneWorktrees.repos.widgets"),
    Unreadable(["repos": ["acme/": ["remove": false]]], "doneWorktrees.repos.acme/"),
    Unreadable(["repos": ["acme/*": ["remove": false]]], "doneWorktrees.repos.acme/*"),
    Unreadable(["repos": [" acme/widgets": ["remove": false]]], "doneWorktrees.repos. acme/widgets"),
    Unreadable(["repos": ["acme/widgets/sub": ["remove": false]]], "doneWorktrees.repos.acme/widgets/sub"),
    Unreadable(["repos": ["acme/widgets.git": ["remove": false]]], "doneWorktrees.repos.acme/widgets.git"),
    Unreadable(
      ["repos": ["https://github.com/acme/widgets": ["remove": false]]],
      "doneWorktrees.repos.https://github.com/acme/widgets"),
    // The global value is off, which doesn't outweigh a value that sbd can't read.
    Unreadable(["remove": false, "keep": true], "doneWorktrees.keep"),
    // Two overrides name one repository.
    Unreadable(
      ["repos": ["acme/widgets": ["remove": true], "Acme/Widgets": ["remove": false]]],
      "doneWorktrees.repos.acme/widgets"),
    Unreadable(
      ["repos": ["acme/widgets": ["remove": true], "Acme/Widgets": ["remove": true]]],
      "doneWorktrees.repos.acme/widgets"),
  ]

  /// The value that sbd can't read may be the one that keeps this worktree, so every repository keeps its own. Letter
  /// case doesn't count in the key, because either of two matching overrides may be the one that the reason names.
  @Test(arguments: unreadable, ["acme/widgets", "acme/other", nil] as [String?])
  func aValueThatSbdCanNotReadKeepsEveryWorktree(_ bad: Unreadable, _ repository: String?) throws {
    let settings = DoneWorktreeSettings(parsing: bad.section)

    #expect(!settings.unread.isEmpty)
    let reason = try #require(keepReason(settings, repository))
    #expect(reason.lowercased().contains(bad.key.lowercased()), "\(reason)")
  }

  @Test func theReasonNamesEachValueThatSbdCanNotRead() throws {
    let settings = DoneWorktreeSettings(
      parsing: ["removed": false, "repos": ["acme/widgets": ["remove": "no"], "acme/tools": 3]])

    let reason = try #require(keepReason(settings, "acme/other"))

    for key in [
      "doneWorktrees.removed", "doneWorktrees.repos.acme/widgets.remove", "doneWorktrees.repos.acme/tools",
    ] {
      #expect(reason.contains(key), "\(reason)")
    }
  }

  @Test(arguments: [#""off""#, "[]", #"{"remove": "false"}"#, #"{"remove": 0}"#, #"{"repos": {"acme/widgets": {}}}"#])
  func aBadSectionLeavesTheRestOfTheConfig(_ section: String) throws {
    let config = try JSONCoding.decode(Config.self, from: #"{"liveCap": 7, "doneWorktrees": \#(section)}"#)

    #expect(config.liveCap == 7)
    #expect(keepReason(config.doneWorktrees, "acme/widgets") != nil)
  }

  // MARK: A misspelled section name

  @Test(arguments: [
    "doneworktrees", "DoneWorktrees", "DONEWORKTREES", "doneWorktree", "Doneworktree", " doneWorktrees",
    "doneWorktrees ", "doneWorktrees\n", "\tdoneworktree ",
    "done-worktrees", "done_worktrees", "done worktrees", "Done-Worktree", "DONE_WORKTREES", "doneWorktreess",
    "-doneWorktrees_",
  ])
  func aMisspelledSectionNameKeepsEveryWorktree(_ key: String) throws {
    for config: JSON in [
      .object([key: ["remove": false]]), .object([key: ["remove": false], "doneWorktrees": ["remove": true]]),
    ] {
      var settings = DoneWorktreeSettings(parsing: config["doneWorktrees"])
      settings.skipMisspelledSections(of: config)

      for repository in ["acme/widgets", nil] {
        let reason = try #require(keepReason(settings, repository))
        #expect(reason.contains(JSON.string(key).text), "\(reason)")
      }
    }
  }

  @Test func otherTopLevelNamesAreNotMisspellings() {
    var settings = DoneWorktreeSettings()

    settings.skipMisspelledSections(of: [
      "doneWorktrees": [:], "worktreeRoot": "/tmp", "done": 1, "doneWorktreesX": 1, "done-work": 1, "worktrees": 1,
    ])

    #expect(settings.unread.isEmpty)
  }

  // MARK: Keys that repeat

  @Test(arguments: [
    #"{"a": 1, "a": 2}"#, #"{"a": {"b": 1}, "a": {}}"#, #"{"a": [{"b": 1, "\u0062" : 2}]}"#,
  ])
  func aRepeatedKeyIsLost(_ text: String) throws {
    #expect(try !#require(JSON.parse(text)).holdsEveryKey(of: text))
  }

  @Test(arguments: [
    "{}", "[]", #"{"a": {"a": 1}, "b": [{"a": 2}, {"a": 3}]}"#, #"{"a": "\"b\": 1", "c\\" : "d"}"#,
    "{\"a\"\n:\n\"\u{301}:\"}",
  ])
  func aTextWithoutARepeatedKeyKeepsEveryKey(_ text: String) throws {
    #expect(try #require(JSON.parse(text)).holdsEveryKey(of: text))
  }

  /// A save refuses a text that fails this check, so a long prompt template in config.json must pass it.
  @Test func aLongStringKeepsEveryKey() throws {
    let text = JSON.object(["prompt": .string(String(repeating: "\"x\": \n", count: 100_000))]).text

    #expect(try #require(JSON.parse(text)).holdsEveryKey(of: text))
  }
}
