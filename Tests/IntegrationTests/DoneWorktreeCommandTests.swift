import Foundation
import SwitchboardCore
import Testing

/// config.json's `doneWorktrees`, the `done-worktree` op, and `sb done-worktree`. Only the user changes the setting,
/// and a config.json that sbd can't read never reads as on.
@Suite(.blocking(timeLimit: .seconds(120))) struct DoneWorktreeCommandTests {
  func remove(_ sbd: Instance) throws -> Bool? {
    try sbd.client.call("done-worktree")["remove"]?.bool
  }

  func bytes(_ sbd: Instance) throws -> Data {
    try Data(contentsOf: URL(fileURLWithPath: sbd.home.config))
  }

  func write(_ sbd: Instance, _ config: String) throws {
    try config.write(toFile: sbd.home.config, atomically: true, encoding: .utf8)
  }

  /// Checks that neither the op nor the command says that the setting is on, and that the command names config.json.
  func expectUnreadable(_ sbd: Instance) throws {
    #expect((try? remove(sbd)) != true)
    let printed = try sbd.run("done-worktree")
    #expect((printed.stdout + printed.stderr).contains("config.json"), "\(text(printed))")
  }

  // MARK: Reads

  @Test func theSettingIsOnByDefault() throws {
    let sbd = try Instance(config: ["doneWorktrees": .null])

    #expect(try remove(sbd) == true)
  }

  /// Another program that saves config.json by renaming can remove it for a moment. A save during that time must not
  /// create a file without the user's section.
  @Test func aConfigThatGoesMissingNeverReadsAsOn() throws {
    let sbd = try Instance(config: ["doneWorktrees": ["remove": false]])
    let aside = "\(sbd.home.path)/aside.json"
    try FileManager.default.moveItem(atPath: sbd.home.config, toPath: aside)

    try expectUnreadable(sbd)
    let save = try sbd.run("live", "--set", "9")

    #expect(save.status != 0, "\(text(save))")
    #expect(save.stderr.contains("config.json is missing"), "\(text(save))")
    #expect(!FileManager.default.fileExists(atPath: sbd.home.config))
    try FileManager.default.moveItem(atPath: aside, toPath: sbd.home.config)
    #expect(try remove(sbd) == false)
  }

  /// The suites that mark a session done keep its worktree unless they turn the setting on.
  @Test func aTestInstanceTurnsTheSettingOff() throws {
    let sbd = try Instance()

    #expect(try remove(sbd) == false)
  }

  @Test func aReadPrintsEachOverrideAndChangesNothing() throws {
    let sbd = try Instance(
      config: [
        "doneWorktrees": ["remove": true, "repos": ["acme/kept": ["remove": false], "acme/gone": ["remove": true]]]
      ])
    let before = try bytes(sbd)

    let printed = try sbd.sb("done-worktree")

    let lines = printed.split(separator: "\n").map(String.init)
    let kept = try #require(lines.first { $0.contains("acme/kept") }, "\(printed)")
    let gone = try #require(lines.first { $0.contains("acme/gone") }, "\(printed)")
    #expect(
      kept.replacingOccurrences(of: "acme/kept", with: "") != gone.replacingOccurrences(of: "acme/gone", with: ""),
      "\(printed)")
    #expect(try bytes(sbd) == before)
  }

  @Test func aReadNamesAValueThatSbdCanNotRead() throws {
    let sbd = try Instance(config: ["doneWorktrees": ["removed": false]])

    let printed = try sbd.run("done-worktree")

    #expect((printed.stdout + printed.stderr).contains("doneWorktrees.removed"), "\(text(printed))")
  }

  @Test func anEditOfConfigAppliesWithoutARestart() throws {
    let sbd = try Instance(config: ["doneWorktrees": ["remove": false]])
    #expect(try remove(sbd) == false)

    try sbd.set("doneWorktrees", to: ["remove": true])

    #expect(try remove(sbd) == true)
  }

  // MARK: Changes

  @Test func aChangeIsSavedAndSurvivesARestart() throws {
    let sbd = try Instance(config: ["doneWorktrees": ["remove": true]])
    let on = try sbd.sb("done-worktree")

    let answer = try #require(JSON.parse(try sbd.sb("done-worktree", "off", "--json")))

    #expect(answer["remove"] == false)
    sbd.stopSbd()
    try sbd.startSbd()
    #expect(try remove(sbd) == false)
    #expect(try sbd.sb("done-worktree") != on)
    #expect(try sbd.sb("done-worktree", "on") == on)
    #expect(try sbd.config()["doneWorktrees"]?["remove"] == true)
  }

  @Test func aChangeKeepsTheOverridesAndEveryOtherKey() throws {
    let repos: JSON = ["Acme/Widgets": ["remove": false], "acme/tools": ["remove": true]]
    let sbd = try Instance(
      config: ["doneWorktrees": ["remove": true, "repos": repos], "keyThatSbdDoesNotKnow": ["a": [1, "b", .null]]])
    var expected = try sbd.config()
    expected["doneWorktrees"] = ["remove": false, "repos": repos]

    _ = try sbd.client.call("done-worktree", ["remove": false])

    #expect(try sbd.config() == expected)
  }

  @Test func aChangeAddsAMissingSection() throws {
    let sbd = try Instance(startingSbd: false)
    var config = try sbd.config()
    config["doneWorktrees"] = nil
    try write(sbd, JSON.object(config).text)
    try sbd.startSbd()

    _ = try sbd.client.call("done-worktree", ["remove": false])

    config["doneWorktrees"] = ["remove": false]
    #expect(try sbd.config() == config)
  }

  /// A null section means the defaults, so a change there must work as for a missing section.
  @Test func aChangeReplacesANullSection() throws {
    let sbd = try Instance(config: ["doneWorktrees": .null])
    var expected = try sbd.config()
    expected["doneWorktrees"] = ["remove": false]

    #expect(try sbd.client.call("done-worktree", ["remove": false])["remove"] == false)

    #expect(try sbd.config() == expected)
  }

  // MARK: Refusals

  @Test(arguments: [["maybe"], ["true"], ["0"], ["on", "off"]])
  func theCommandRefusesAnythingButOnOrOff(_ words: [String]) throws {
    let sbd = try Instance(config: ["doneWorktrees": ["remove": true]])
    let before = try bytes(sbd)

    let r = try sbd.run(["done-worktree"] + words)

    #expect(r.status != 0, "\(text(r))")
    #expect(r.stderr.contains("done-worktree"), "\(text(r))")
    #expect(try bytes(sbd) == before)
  }

  @Test(arguments: ["off", 0, 1, .null, [:]] as [JSON])
  func theOpRefusesAValueThatIsNotABoolean(_ value: JSON) throws {
    let sbd = try Instance(config: ["doneWorktrees": ["remove": true]])
    let before = try bytes(sbd)

    #expect(throws: (any Error).self) { try sbd.client.call("done-worktree", ["remove": value]) }

    #expect(try bytes(sbd) == before)
    #expect(try remove(sbd) == true)
  }

  /// A session that read injected instructions could otherwise have sbd delete the user's worktrees.
  @Test(arguments: ["on", "off"])
  func aChangeRefusesToRunInsideClaudeCodeAndAReadDoesNot(_ word: String) throws {
    let sbd = try Instance(config: ["doneWorktrees": ["remove": .bool(word == "off")]])
    let before = try bytes(sbd)

    let change = try sbd.run(["done-worktree", word], env: ["CLAUDECODE": "1"])

    #expect(change.status != 0, "\(text(change))")
    #expect(change.stderr.contains("needs the user"), "\(text(change))")
    #expect(try bytes(sbd) == before)
    _ = try sbd.sb("done-worktree", env: ["CLAUDECODE": "1"])
  }

  @Test(arguments: ["on", "off"])
  func aTerminalsChangeIsRefusedAndItsReadIsNot(_ word: String) throws {
    let sbd = try Instance(config: ["doneWorktrees": ["remove": .bool(word == "off")]], besideApp: true)
    let before = try bytes(sbd)

    let change = try sbd.run("done-worktree", word)

    #expect(change.status != 0, "\(text(change))")
    #expect(change.stderr.contains("only you can change"), "\(text(change))")
    #expect(try bytes(sbd) == before)
    _ = try sbd.sb("done-worktree")
  }

  // MARK: A config.json that sbd can't read

  /// `chmod` leaves the file's modification date as it was, so a read cached by that date must not stand for a file
  /// that sbd can't read now. A read of the defaults during that time must not outlast it either. With `edited`, the
  /// file also changed since sbd last read it.
  @Test(arguments: [false, true])
  func aConfigThatSbdMayNotReadNeverReadsAsOn(edited: Bool) throws {
    let sbd = try Instance(config: ["doneWorktrees": ["remove": false]])
    #expect(try remove(sbd) == false)
    if edited { try sbd.set("keyThatSbdDoesNotKnow", to: 1) }
    let before = try bytes(sbd)
    #expect(chmod(sbd.home.config, 0o000) == 0)
    defer { chmod(sbd.home.config, 0o600) }

    try expectUnreadable(sbd)
    #expect(throws: (any Error).self) { try sbd.client.call("done-worktree", ["remove": true]) }

    #expect(chmod(sbd.home.config, 0o600) == 0)
    #expect(try bytes(sbd) == before)
    #expect(try remove(sbd) == false)
  }

  /// sbd read a setting that was on before the file changed, and that value must not stand for the new file.
  @Test(arguments: [
    "{", "[]", #"{"doneWorktrees": {"remove": false}"#,
    #"{"doneWorktrees": {"remove": false}, "repos": {"acme/widgets": {"remove": false}}}"#,
    #"{"doneWorktrees": {"remove": true, "remove": false}}"#,
    #"{"doneWorktrees": {}, "doneWorktrees": {"remove": false}}"#,
  ])
  func aConfigThatDoesNotDecodeNeverReadsAsOn(_ config: String) throws {
    let sbd = try Instance(config: ["doneWorktrees": ["remove": true]])
    #expect(try remove(sbd) == true)

    try write(sbd, config)

    try expectUnreadable(sbd)
  }

  /// A dotfiles manager may link config.json to a volume that is not mounted.
  @Test func aLinkToAMissingConfigNeverReadsAsOn() throws {
    let sbd = try Instance(config: ["doneWorktrees": ["remove": false]])
    let target = "\(sbd.home.path)/elsewhere.json"
    try FileManager.default.removeItem(atPath: sbd.home.config)
    try FileManager.default.createSymbolicLink(atPath: sbd.home.config, withDestinationPath: target)

    try expectUnreadable(sbd)
    #expect(throws: (any Error).self) { try sbd.client.call("done-worktree", ["remove": true]) }

    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: sbd.home.config) == target)
  }

  /// The save of another setting must not drop the value that keeps the worktrees.
  @Test func aSaveOfAnotherSettingLeavesARepeatedKey() throws {
    let config = #"{"doneWorktrees": {"remove": true, "remove": false}}"#
    let sbd = try Instance()
    try write(sbd, config)

    let save = try sbd.run("live", "--set", "9")

    #expect(save.status != 0, "\(text(save))")
    #expect(save.stderr.contains("the same key twice"), "\(text(save))")
    #expect(try bytes(sbd) == Data(config.utf8))
    try expectUnreadable(sbd)
  }

  @Test(arguments: [
    "{", "[]", #"{"doneWorktrees": "off"}"#, #"{"repos": {"acme/widgets": {"remove": false}}}"#,
  ])
  func aChangeLeavesAConfigThatItCanNotEdit(_ config: String) throws {
    let sbd = try Instance()
    try write(sbd, config)

    #expect(throws: (any Error).self) { try sbd.client.call("done-worktree", ["remove": true]) }

    #expect(try bytes(sbd) == Data(config.utf8))
  }
}
