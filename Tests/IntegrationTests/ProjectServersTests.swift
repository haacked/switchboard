import Foundation
import SwitchboardCore
import Testing

/// Claude Code's new MCP servers dialog, as the stub draws it while `$SB_HOME/ask-servers` names servers. It opens a
/// card that lists the servers. Allow and deny answer it by typing.
@Suite(.blocking(timeLimit: .seconds(120))) struct ProjectServersTests {
  static let three = ["phrocs", "posthog-local", "trunk"]

  func instance(_ servers: [String] = three) throws -> Instance {
    let sbd = try Instance()
    try show(sbd, servers)
    return sbd
  }

  /// The stub reads the names again at each key.
  func show(_ sbd: Instance, _ servers: [String]) throws {
    try (servers.joined(separator: "\n") + "\n").write(
      toFile: "\(sbd.home.path)/ask-servers", atomically: true, encoding: .utf8)
  }

  /// Starts a session whose claude stops at the dialog, and returns it with its card.
  func stopped(_ sbd: Instance) throws -> (id: String, card: Card) {
    let s = try decode(SessionSummary.self, sbd.sb("new", "--json", "--prompt", "hello", sbd.work))
    let shown = try sbd.waitFor(s.id, "the servers card") { $0.cards.contains { $0.kind == .projectServers } }
    #expect(shown.state == .needsYou)
    #expect(shown.cards.count == 1)
    return (s.id, try #require(shown.cards.first))
  }

  func file(_ sbd: Instance, _ name: String) -> String? {
    try? String(contentsOfFile: "\(sbd.home.path)/\(name)", encoding: .utf8)
  }

  func prompts(_ sbd: Instance, _ id: String) throws -> [String] {
    try sbd.events(id).filter { $0.kind == "UserPromptSubmit" }.compactMap { $0.data["prompt"]?.string }
  }

  func waitForTheReply(_ sbd: Instance, _ id: String) throws {
    let s = try sbd.waitFor(id, "the launch prompt's reply") { $0.lastReply == "Done: hello" }
    #expect(s.cards.isEmpty)
    // A second delivery would come with a later tick.
    sleep(3)
    #expect(try prompts(sbd, id) == ["hello"])
    #expect(try sbd.events(id).filter { $0.kind == "servers_dialog" }.count == 1)
  }

  @Test(arguments: [
    (three, "allow", "enabled phrocs posthog-local trunk\n"), (three, "deny", "rejected\n"),
    (["solo"], "allow", "enabled solo\n"), (["solo"], "deny", "rejected\n"),
  ])
  func anAnswerReachesTheDialogAndClaudeTakesThePromptOnce(_ servers: [String], _ verb: String, _ chosen: String)
    throws
  {
    let sbd = try instance(servers)
    let (id, card) = try stopped(sbd)
    #expect(card.serversDialog == ServersDialog(count: servers.count, servers: servers))
    let printed = try sbd.sb("cards")
    #expect(servers.allSatisfy { printed.contains($0) })
    #expect(file(sbd, "servers-keys") == nil)

    let result = try JSON.parse(sbd.sb(verb, "--json", id))

    #expect(result?["delivery"]?.string == "terminal")
    #expect(file(sbd, "servers-answer") == chosen)
    try waitForTheReply(sbd, id)
  }

  /// `key` makes the stub draw the dialog again with `shown`. An answer then types nothing.
  @Test(arguments: [
    (["phrocs", "posthog-local", "evil"], "Up"), (three + ["evil"], "Up"), (["phrocs", "trunk"], "Up"),
    (three, "Space"),
  ])
  func anAnswerIsRefusedWhenTheDialogIsNotTheCards(_ shown: [String], _ key: String) throws {
    let sbd = try instance()
    let (id, card) = try stopped(sbd)
    try show(sbd, shown)
    try sbd.press(id, key)
    let keys = "\(key.lowercased())\n"
    try sbd.waitFor("the changed dialog") {
      let dialog = ClaudeScreen.serversDialog(try sbd.screen(id))
      return file(sbd, "servers-keys") == keys && dialog != nil && dialog != card.serversDialog
    }

    for verb in ["allow", "deny"] {
      let result = try sbd.run(verb, id)
      #expect(result.status != 0)
      #expect(result.stderr.contains("Answer it in the terminal"))
    }

    sleep(1)
    #expect(file(sbd, "servers-keys") == keys)
    #expect(file(sbd, "servers-answer") == nil)
    #expect(try sbd.get(id).cards.map(\.id) == [card.id])
  }

  @Test func aListThatScrollsOpensACardThatOnlyTheTerminalAnswers() throws {
    let sbd = try instance((1...7).map { "s\($0)" })
    let (id, card) = try stopped(sbd)
    #expect(card.serversDialog == ServersDialog(count: 7, servers: (1...5).map { "s\($0)" }))

    for verb in ["allow", "deny"] {
      let result = try sbd.run(verb, id)
      #expect(result.status != 0)
      #expect(result.stderr.contains("Answer it in the terminal"))
    }
    #expect(file(sbd, "servers-keys") == nil)

    try sbd.press(id, "Escape")
    try waitForTheReply(sbd, id)
  }

  /// sbd reads the dialog again while the card can only be answered in the terminal.
  @Test func aDialogThatSbdCanReadLaterReplacesTheCard() throws {
    let sbd = try instance((1...7).map { "s\($0)" })
    let (id, first) = try stopped(sbd)
    try #require(first.serversDialog?.isComplete == false)
    try show(sbd, Self.three)

    try sbd.press(id, "Up")

    try sbd.waitFor(id, "the complete card") {
      $0.cards.map(\.serversDialog) == [ServersDialog(count: 3, servers: Self.three)]
    }
    try sbd.sb("allow", id)
    #expect(file(sbd, "servers-answer") == "enabled phrocs posthog-local trunk\n")
    try sbd.waitFor(id, "the launch prompt's reply") { $0.lastReply == "Done: hello" }
  }

  /// The next dialog's card keeps the id of the launch prompt's `sent` event, whether the user trusts the folder in the
  /// terminal or on the card.
  @Test(arguments: [true, false])
  func theCardAfterATrustCardAndARestartKeepsTheLaunchPromptsSentEvent(_ inTerminal: Bool) throws {
    let sbd = try instance()
    FileManager.default.createFile(atPath: "\(sbd.home.path)/ask-trust", contents: nil)
    let s = try decode(SessionSummary.self, sbd.sb("new", "--json", sbd.work))
    try sbd.waitFor(s.id, "the trust card") { $0.cards.map(\.kind) == [.trust] }
    try sbd.sb("stop", s.id)
    try sbd.waitFor(s.id, "the stop") { $0.claudePid == nil && $0.cards.isEmpty }
    try sbd.sb("send", s.id, "hello")
    let trust = try sbd.waitFor(s.id, "the resume's trust card") { $0.cards.contains { $0.input["sent"] != nil } }
    let sent = try #require(trust.cards.first?.input["sent"])

    sbd.stopSbd()
    try sbd.startSbd()
    if inTerminal {
      try sbd.press(s.id, "Down")
      try sbd.press(s.id, "Enter")
    } else {
      try sbd.sb("allow", s.id)
    }

    let shown = try sbd.waitFor(s.id, "the servers card alone") { $0.cards.map(\.kind) == [.projectServers] }
    #expect(shown.cards.first?.input["sent"] == sent)
    #expect(shown.cards.first?.input["prompt"] == "hello")
  }

  /// The user answers the trust dialog in the terminal, so no event closes its card before the next dialog shows.
  @Test func theDialogReplacesATrustCardThatTheTerminalAnswered() throws {
    let sbd = try instance()
    FileManager.default.createFile(atPath: "\(sbd.home.path)/ask-trust", contents: nil)
    let s = try decode(SessionSummary.self, sbd.sb("new", "--json", "--prompt", "hello", sbd.work))
    try sbd.waitFor(s.id, "the trust card") { $0.cards.map(\.kind) == [.trust] }

    try sbd.press(s.id, "Down")
    try sbd.press(s.id, "Enter")

    try sbd.waitFor(s.id, "the servers card alone") { $0.cards.map(\.kind) == [.projectServers] }
    try sbd.sb("allow", s.id)
    try waitForTheReply(sbd, s.id)
  }

  /// A dialog that sbd can't read follows the one that the user answers in the terminal (#1192). An exit there does not
  /// put the prompt back, because sbd can't tell whether claude read it.
  @Test(arguments: ["ask-trust", "ask-servers"], [true, false])
  func aCardThatTheTerminalAnsweredLeavesWhileTheNextDialogShows(_ dialog: String, _ exits: Bool) throws {
    let sbd = try Instance()
    if dialog == "ask-servers" { try show(sbd, Self.three) } else { sbd.hold(dialog) }
    sbd.hold("ask-startup-unknown")
    let s = try decode(SessionSummary.self, sbd.sb("new", "--json", "--prompt", "hello", sbd.work))
    try sbd.waitFor(s.id, "the first dialog's card") { $0.cards.count == 1 }

    if dialog == "ask-trust" { try sbd.press(s.id, "Down") }
    try sbd.press(s.id, dialog == "ask-trust" ? "Enter" : "Escape")

    try sbd.waitFor("the next dialog") { try sbd.screen(s.id).contains("Try the new renderer?") }
    try sbd.waitFor(s.id, "the card to leave") { $0.cards.isEmpty && $0.claudePid != nil }
    try sbd.press(s.id, exits ? "Escape" : "Enter")
    if exits {
      try sbd.waitFor(s.id, "the exit") { $0.claudePid == nil }
      #expect(try sbd.events(s.id).filter { $0.kind.hasSuffix("_closed") }.map { $0.data["left"]?.bool } == [true])
      #expect(try sbd.events(s.id).allSatisfy { !$0.kind.hasSuffix("_closed") || $0.data["prompt"] == nil })
    } else {
      try sbd.waitFor(s.id, "the launch prompt's reply") { $0.lastReply == "Done: hello" }
      #expect(try prompts(sbd, s.id) == ["hello"])
    }
  }

  @Test func aStopAtTheDialogKeepsTheMessage() throws {
    let sbd = try instance()
    let (id, _) = try stopped(sbd)

    try sbd.sb("stop", id)

    let exited = try sbd.waitFor(id, "the exit's reason") {
      $0.reason.hasPrefix("claude exited at the new MCP servers prompt")
    }
    #expect(exited.cards.isEmpty)
    try FileManager.default.removeItem(atPath: "\(sbd.home.path)/ask-servers")
    try sbd.sb("open", id)
    try waitForTheReply(sbd, id)
  }

  @Test func theCardSurvivesARestartOfSbd() throws {
    let sbd = try instance()
    let (id, card) = try stopped(sbd)

    sbd.stopSbd()
    try sbd.startSbd()

    #expect(try sbd.get(id).cards.map(\.id) == [card.id])
    try sbd.sb("allow", id)
    try waitForTheReply(sbd, id)
  }

  /// The box's stub reads its own `~/.sb`.
  @Test func aSessionOnAHostShowsTheCardAndTakesTheAnswer() throws {
    let sbd = try Instance.remote()
    try sbd.makeBoxFolder()
    let home = "\(sbd.boxHome)/.sb"
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    try Self.three.joined(separator: "\n").appending("\n").write(
      toFile: "\(home)/ask-servers", atomically: true, encoding: .utf8)
    let summary = try #require(
      JSON.parse(try sbd.sb("new", "~/sb-box-repo", "--host", "mini", "--json", "--prompt", "hello")))
    let id = try sbd.id(of: summary)

    let shown = try sbd.waitFor(id, "the servers card") { $0.cards.contains { $0.kind == .projectServers } }
    #expect(shown.state == .needsYou)
    #expect(shown.cards.first?.serversDialog?.servers == Self.three)
    try sbd.sb("allow", id)

    #expect(
      try String(contentsOfFile: "\(home)/servers-answer", encoding: .utf8) == "enabled phrocs posthog-local trunk\n")
    try waitForTheReply(sbd, id)
  }
}
