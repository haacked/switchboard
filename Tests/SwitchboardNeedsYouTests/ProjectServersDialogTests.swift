import Foundation
import Testing

@testable import SwitchboardCore

/// The servers of servers-358-three.txt.
let capturedServers = ["phrocs", "posthog-local", "trunk"]

/// A `servers_dialog` event 5, as sbd records it when it reads Claude Code's new MCP servers dialog off the screen, so
/// its card's id is 5. A nil count, prompt, or sent leaves its key out.
func serversDialogEvent(
  id: Int64 = 5, t: Int64 = 3, count: Int? = 3, servers: [String] = capturedServers, prompt: String? = "hello",
  sent: Int64? = nil, launch: Int64 = 1
) -> Event {
  var data: [String: JSON] = ["launch": .number(Double(launch)), "servers": .array(servers.map(JSON.string))]
  if let count { data["count"] = .number(Double(count)) }
  if let prompt { data["prompt"] = .string(prompt) }
  if let sent { data["sent"] = .number(Double(sent)) }
  return Event(id: id, session: "s1", t: t, kind: "servers_dialog", data: .object(data))
}

/// The `servers_closed` event that keeps the launch's prompt after claude ended at the dialog. With `left`, the
/// dialog left the screen and claude still runs.
func serversClosed(_ card: Int64 = 5, prompt: String? = "hello", left: Bool = false, t: Int64 = 6) -> Event {
  var data: [String: JSON] = ["card": .number(Double(card))]
  if left { data["left"] = true }
  if let prompt { data["prompt"] = .string(prompt) }
  return Event(id: card + 1, session: "s1", t: t, kind: "servers_closed", data: .object(data))
}

/// A launch that stopped at the servers dialog: sbd started claude with the prompt at t = 1, recorded `running` without
/// a SessionStart, and read the dialog for that launch.
func serversLaunch(count: Int? = 3, servers: [String] = capturedServers, prompt: String? = "hello") -> [Event] {
  [
    event("started", 1, ["prompt": prompt.map(JSON.string) ?? .null]), event("running", 2),
    serversDialogEvent(count: count, servers: servers, prompt: prompt),
  ]
}

/// The card that a `servers_dialog` event opens.
func serversCard(count: Int? = 3, servers: [String] = capturedServers) -> Card {
  facts(serversLaunch(count: count, servers: servers)).cards[0]
}

/// The captured screen with some text drawn differently. Each text must be on the screen exactly once.
private func redrawnScreen(_ fixture: String, _ edits: [(String, String)]) throws -> String {
  var screen = try screenFixture(fixture)
  for (old, new) in edits {
    try #require(screen.components(separatedBy: old).count == 2, "\"\(old)\" is not on \(fixture) once")
    screen = screen.replacingOccurrences(of: old, with: new)
  }
  return screen
}

/// A captured servers dialog, and every server that it offers.
struct ServersScreen: Sendable {
  var fixture: String
  var servers: [String]

  var dialog: ServersDialog { ServersDialog(count: servers.count, servers: servers) }
  var card: Card { serversCard(count: servers.count, servers: servers) }

  static let three = ServersScreen(fixture: "servers-358-three", servers: capturedServers)
  static let one = ServersScreen(fixture: "servers-358-one", servers: ["solo"])
  static let oddNames = ServersScreen(
    fixture: "servers-358-odd-names", servers: ["[✔] x", "Enable selected", "lead", "trail"])
  static let whole = [three, one, oddNames]

  static let narrow = [
    ServersScreen(fixture: "servers-358-narrow", servers: ["alpha", "beta"]),
    ServersScreen(fixture: "servers-358-one-narrow", servers: ["a-rather-long-server-name-for-one"]),
  ]
}

/// A captured dialog with text that changes what an answer does, or that sbd doesn't know.
struct ChangedServersScreen: Sendable, CustomTestStringConvertible {
  var testDescription: String
  var screen: ServersScreen
  var edits: [(String, String)]

  init(_ name: String, _ screen: ServersScreen, _ edits: [(String, String)]) {
    testDescription = "\(screen.fixture): \(name)"
    self.screen = screen
    self.edits = edits
  }

  func text() throws -> String { try redrawnScreen(screen.fixture, edits) }

  private static let fourth = ("    [✔] trunk\n", "    [✔] trunk\n    [✔] extra\n")
  private static let title = "3 new MCP servers"

  /// Dialogs that sbd can't read whole.
  static let unreadable: [ChangedServersScreen] = [
    .init("first box unticked", .three, [("❯ [✔] phrocs", "❯ [ ] phrocs")]),
    .init("middle box unticked", .three, [("[✔] posthog-local", "[ ] posthog-local")]),
    .init("last box unticked", .three, [("[✔] trunk", "[ ] trunk")]),
    .init("a zero-width space in a name", .three, [("[✔] trunk", "[✔] tru\u{200B}nk")]),
    .init("a right-to-left override in a name", .three, [("[✔] trunk", "[✔] \u{202E}trunk")]),
    .init("a row removed", .three, [("    [✔] posthog-local\n", "")]),
    .init("a row added", .three, [fourth]),
    .init("a higher count", .three, [(title, "4 new MCP servers")]),
    .init("a lower count", .three, [(title, "2 new MCP servers")]),
    .init("no title", .three, [("  3 new MCP servers found in this project\n", "")]),
    .init("another title", .three, [("found in this project", "found in your home folder")]),
    .init("another risk", .three, [("may execute code", "never execute code")]),
    .init("no approval", .three, [("require approval", "run without approval")]),
    .init(
      "a risk line added", .three, [("  documentation.\n", "  documentation.\n  Enabling also trusts this folder.\n")]),
    .init(
      "an extra menu item", .three,
      [("       Enable selected\n", "       Enable selected\n       Enable all future servers\n")]),
    .init("another menu item", .three, [("       Enable selected\n", "       Enable all future servers\n")]),
    .init(
      "another title", .one, [("New MCP server found in this project", "New MCP server found in your home folder")]),
    .init("another risk", .one, [("may execute code", "never execute code")]),
    .init("no approval", .one, [("require approval", "run without approval")]),
    .init(
      "an extra menu item", .one, [("    Use this MCP server\n", "    Use this MCP server\n    Use every MCP server\n")]
    ),
    .init("a menu item removed", .one, [("    Use this and all future MCP servers in this project\n", "")]),
    .init("another first item", .one, [("    Use this MCP server\n", "    Use every MCP server\n")]),
  ]

  /// Dialogs that sbd may read whole, and that offer other servers than the card.
  static let otherServers: [ChangedServersScreen] = [
    .init("a longer name", .three, [("[✔] trunk", "[✔] trunk-evil")]),
    .init("a shorter name", .three, [("[✔] posthog-local", "[✔] posthog")]),
    .init("another case", .three, [("[✔] trunk", "[✔] Trunk")]),
    .init("changed order", .three, [("[✔] phrocs", "[✔] SWAP"), ("[✔] trunk", "[✔] phrocs"), ("SWAP", "trunk")]),
    .init("one server fewer", .three, [(title, "2 new MCP servers"), ("    [✔] trunk\n", "")]),
    .init("one server more", .three, [(title, "4 new MCP servers"), fourth]),
    .init("another name", .one, [("project: solo", "project: other")]),
    .init("a longer name", .one, [("project: solo", "project: solo-evil")]),
  ]
}

@Suite struct ServersDialogCompleteness {
  @Test(
    arguments: [
      (3, capturedServers, true), (1, ["solo"], true), (nil, ["a"], false), (nil, [], false),
      (7, ["s1", "s2", "s3", "s4", "s5"], false), (2, ["a", "b", "c"], false), (2, [], false),
    ] as [(Int?, [String], Bool)])
  func isCompleteOnlyWhenTheCountIsTheNumberOfServers(_ count: Int?, _ servers: [String], _ complete: Bool) {
    #expect(ServersDialog(count: count, servers: servers).isComplete == complete)
  }

  /// The app's headline shows the count, because an incomplete card doesn't name every server.
  @Test(arguments: [(1, "1 new MCP server"), (7, "7 new MCP servers"), (nil, "new MCP servers")] as [(Int?, String)])
  func countedSaysHowManyServersTheDialogHas(_ count: Int?, _ text: String) {
    #expect(ServersDialog(count: count, servers: ["a"]).counted == text)
  }
}

@Suite struct ClaudeScreenServers {
  /// Every captured screen that shows no servers dialog.
  static func otherFixtures() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: coreFixtures.appendingPathComponent("screens").path)
      .filter { $0.hasSuffix(".txt") && !$0.hasPrefix("servers-") }
      .map { String($0.dropLast(".txt".count)) }.sorted()
  }

  static let highlights: [(ServersScreen, [(String, String)])] = [
    (.three, []), (.three, [("❯ [✔] phrocs", "  [✔] phrocs"), ("    [✔] posthog-local", "  ❯ [✔] posthog-local")]),
    (.three, [("❯ [✔] phrocs", "  [✔] phrocs"), ("    [✔] trunk", "  ❯ [✔] trunk")]),
    (.three, [("❯ [✔] phrocs", "  [✔] phrocs"), ("       Enable selected", "  ❯    Enable selected")]), (.one, []),
    (.one, [("❯ Continue", "  Continue"), ("    Use this MCP server\n", "  ❯ Use this MCP server\n")]),
    (.one, [("❯ Continue", "  Continue"), ("    Use this and all", "  ❯ Use this and all")]),
  ]

  // MARK: Reading

  @Test(arguments: ServersScreen.whole)
  func readsEveryServerOfAWholeDialog(_ screen: ServersScreen) throws {
    let read = try #require(ClaudeScreen.serversDialog(try screenFixture(screen.fixture)))

    #expect(read == screen.dialog)
    #expect(read.isComplete)
  }

  @Test(
    arguments: [
      ("servers-358-seven", ServersDialog(count: 7, servers: ["s1", "s2", "s3", "s4", "s5"])),
      ("servers-358-short", ServersDialog(count: nil, servers: ["a"])),
    ])
  func readsOnlyTheServersThatShow(_ fixture: String, _ expected: ServersDialog) throws {
    let read = try #require(ClaudeScreen.serversDialog(try screenFixture(fixture)))

    #expect(read == expected)
    #expect(!read.isComplete)
  }

  @Test func aCutNameIsIncomplete() throws {
    let read = try #require(ClaudeScreen.serversDialog(try screenFixture("servers-358-cut-name")))

    #expect(!read.isComplete)
  }

  /// Only the text around the names wraps.
  @Test(arguments: ServersScreen.narrow)
  func readsEveryServerInANarrowPane(_ screen: ServersScreen) throws {
    let read = try #require(ClaudeScreen.serversDialog(try screenFixture(screen.fixture)))

    #expect(read == screen.dialog)
  }

  @Test(arguments: try otherFixtures())
  func anotherScreenIsNoServersDialog(_ fixture: String) throws {
    #expect(ClaudeScreen.serversDialog(try screenFixture(fixture)) == nil)
  }

  /// The conversation can quote the dialog.
  @Test(arguments: [ServersScreen.three, .one])
  func aDialogAboveThePromptBoxIsNoServersDialog(_ screen: ServersScreen) throws {
    let rule = String(repeating: "─", count: 120)
    let quoted = try screenFixture(screen.fixture).trimmingCharacters(in: .newlines)

    #expect(ClaudeScreen.serversDialog("\(quoted)\n\n\(rule)\n❯ \n\(rule)\n  ? for shortcuts\n") == nil)
  }

  @Test(arguments: ["", "\n\n\n"])
  func aBlankScreenIsNoServersDialog(_ screen: String) {
    #expect(ClaudeScreen.serversDialog(screen) == nil)
  }

  @Test(arguments: ChangedServersScreen.unreadable)
  func aChangedDialogIsNotComplete(_ changed: ChangedServersScreen) throws {
    #expect(ClaudeScreen.serversDialog(try changed.text())?.isComplete == false)
  }

  @Test(arguments: highlights)
  func theHighlightDoesNotChangeTheReading(_ screen: ServersScreen, _ edits: [(String, String)]) throws {
    #expect(ClaudeScreen.serversDialog(try redrawnScreen(screen.fixture, edits)) == screen.dialog)
  }

  // MARK: Typing

  @Test(arguments: highlights)
  func typingAcceptsAHighlightOnAnyRow(_ screen: ServersScreen, _ edits: [(String, String)]) throws {
    let text = try redrawnScreen(screen.fixture, edits)

    #expect(throws: Never.self) { try ClaudeScreen.typingDialog(screen.card, screen: text) }
  }

  @Test(arguments: ChangedServersScreen.unreadable + ChangedServersScreen.otherServers)
  func typingRefusesAChangedDialog(_ changed: ChangedServersScreen) throws {
    let text = try changed.text()

    #expect(throws: APIError.self) { try ClaudeScreen.typingDialog(changed.screen.card, screen: text) }
  }

  /// The card holds exactly what sbd read, so only `isComplete` decides.
  @Test(arguments: [
    "servers-358-three", "servers-358-one", "servers-358-odd-names", "servers-358-seven", "servers-358-short",
    "servers-358-cut-name", "servers-358-narrow", "servers-358-one-narrow",
  ])
  func typingAcceptsADialogsOwnCardExactlyWhenItIsComplete(_ fixture: String) throws {
    let text = try screenFixture(fixture)
    let read = try #require(ClaudeScreen.serversDialog(text))
    let card = serversCard(count: read.count, servers: read.servers)

    let accepted = (try? ClaudeScreen.typingDialog(card, screen: text)) != nil

    #expect(accepted == read.isComplete)
  }

  /// Two names that end in "…" can be cut from different names, so equal text proves nothing.
  @Test func typingRefusesACutNameThatTheCardAlsoHolds() throws {
    let text = try redrawnScreen("servers-358-three", [("[✔] trunk", "[✔] trun…")])
    let card = serversCard(servers: ["phrocs", "posthog-local", "trun…"])

    #expect(throws: APIError.self) { try ClaudeScreen.typingDialog(card, screen: text) }
  }

  /// `==` calls two spellings of one character equal, but .mcp.json can hold both as two servers.
  @Test func typingRefusesANameWithOtherBytes() throws {
    let text = try redrawnScreen("servers-358-three", [("[✔] trunk", "[✔] cafe\u{301}")])
    let card = serversCard(servers: ["phrocs", "posthog-local", "caf\u{E9}"])

    #expect(throws: APIError.self) { try ClaudeScreen.typingDialog(card, screen: text) }
  }

  @Test(arguments: ["trust-355-plain", "account-open", "perm-open", "q-open", "prompt-empty", "servers-358-one"])
  func typingRefusesAnotherScreen(_ fixture: String) throws {
    let text = try screenFixture(fixture)

    #expect(throws: APIError.self) { try ClaudeScreen.typingDialog(serversCard(), screen: text) }
  }

  @Test func typingRefusesWithoutAScreen() {
    #expect(throws: APIError.self) { try ClaudeScreen.typingDialog(serversCard(), screen: nil) }
  }

  @Test(arguments: [trustCard(), accountCard(), bashCard("touch x"), fruitCard()])
  func typingRefusesTheServersDialogForAnotherCard(_ card: Card) throws {
    let text = try screenFixture("servers-358-three")

    #expect(throws: APIError.self) { try ClaudeScreen.typingDialog(card, screen: text) }
  }
}

@Suite struct ServersCards {
  @Test func aServersDialogOpensAServersCard() throws {
    let card = try #require(facts(serversLaunch()).cards.first)

    #expect(card.id == 5)
    #expect(card.session == "s1")
    #expect(card.kind == .projectServers)
    #expect(card.since == 3)
    #expect(!card.deferred)
  }

  @Test(
    arguments: [(3, capturedServers), (7, ["s1", "s2"]), (nil, ["a"]), (nil, []), (1, ["solo"])]
      as [(Int?, [String])])
  func theCardKeepsWhatSbdRead(_ count: Int?, _ servers: [String]) {
    #expect(serversCard(count: count, servers: servers).serversDialog == ServersDialog(count: count, servers: servers))
  }

  @Test(arguments: [trustCard(), accountCard(), bashCard("touch x"), fruitCard(), mcpCard()])
  func onlyAServersCardHasAServersDialog(_ card: Card) {
    #expect(card.serversDialog == nil)
  }

  @Test(arguments: ["hello", "null", "  42  ", "Say \"hi\"\nthen\tstop", ""])
  func theCardKeepsTheLaunchPromptExactly(_ prompt: String) {
    #expect(facts(serversLaunch(prompt: prompt)).cards.first?.input["prompt"] == .string(prompt))
  }

  @Test func theCardOfALaunchWithoutAPromptHasNone() throws {
    let card = try #require(facts(serversLaunch(prompt: nil)).cards.first)

    #expect(card.input["prompt"]?.string == nil)
  }

  /// The prompt goes back to the queue with its own `sent` event, so it keeps the send's details.
  @Test func theCardKeepsTheIdOfThePromptsSentEvent() {
    #expect(facts([serversDialogEvent(sent: 4)]).cards.first?.input["sent"] == 4)
  }

  // MARK: One card

  /// sbd reads the dialog again once a taller or wider pane shows all of it. Only an incomplete card gives way.
  @Test(
    arguments: [(nil, ["phrocs"], Int64(9)), (3, ["phrocs"], 9), (3, capturedServers, 5)] as [(Int?, [String], Int64)])
  func aCompleteDialogReplacesOnlyAnIncompleteCard(_ count: Int?, _ servers: [String], _ id: Int64) {
    let f = facts(serversLaunch(count: count, servers: servers) + [serversDialogEvent(id: 9, t: 5)])

    #expect(f.cards.map(\.id) == [id])
    #expect(f.cards.first?.serversDialog?.isComplete == true)
  }

  @Test func anIncompleteDialogLeavesACompleteCard() {
    let f = facts(serversLaunch() + [serversDialogEvent(id: 9, t: 5, count: nil, servers: ["phrocs"])])

    #expect(f.cards.map(\.id) == [5])
  }

  /// The user can answer the trust dialog in the terminal, and claude then draws the servers dialog.
  @Test func aServersDialogRemovesAnOpenTrustCard() {
    let f = facts(trustLaunch() + [serversDialogEvent(id: 8, t: 4)])

    #expect(f.cards.map(\.id) == [8])
    #expect(f.cards.map(\.kind) == [.projectServers])
    #expect(!f.exitedAtTrust)
  }

  @Test func aServersDialogLeavesACardOfAnotherKind() {
    let f = facts([sendPending(), serversDialogEvent(id: 8, t: 11)])

    #expect(f.cards.map(\.kind) == [.send, .projectServers])
  }

  // MARK: What closes it, and what doesn't

  @Test func sessionStartClosesTheCard() {
    let f = facts(serversLaunch() + [sendPending(), event("SessionStart", 11)])

    #expect(f.cards.map(\.kind) == [.send])
  }

  @Test(arguments: turnEnds)
  func theCardOutlivesTheTurnsEnds(_ end: Event) {
    #expect(facts(serversLaunch() + [end]).cards.map(\.kind) == [.projectServers])
  }

  @Test func theCardSurvivesARestart() {
    var replay = SessionReplay.replaying(permissionTurn() + serversLaunch(), session: session())

    replay.restarted()

    let card = replay.facts.cards.first { $0.kind == .projectServers }
    #expect(card?.serversDialog == ServersDialog(count: 3, servers: capturedServers))
    #expect(card?.hookClosed == false)
  }

  @Test(arguments: [(3, capturedServers), (nil, ["a"]), (nil, [])] as [(Int?, [String])])
  func theCardSurvivesEncoding(_ count: Int?, _ servers: [String]) throws {
    let card = serversCard(count: count, servers: servers)

    #expect(try JSONCoding.decode(Card.self, from: try JSONCoding.encode(card)) == card)
  }

  @Test func theCardIsNotFindable() {
    #expect(!serversCard().findable)
    #expect(!DialogWatch.watches(serversCard()))
  }

  @Test func theCardOffersNoAutoMode() {
    #expect(!serversCard().offers(.autoMode))
  }

  /// A turn that runs, which a servers card never has in practice, shows whether the answer touched it.
  @Test(arguments: [
    ["card": 5, "behavior": "allow"] as [String: JSON], ["card": 5, "behavior": "deny"],
    ["card": 5, "behavior": "deny", "interrupted": true], ["card": 5, "behavior": "deny", "message": "no"],
  ])
  func answeringTheCardLeavesTheTurnAlone(_ answer: [String: JSON]) {
    let make = tool("Bash", ["command": "make"], id: "m1")
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), event("PreToolUse", 1, make), serversDialogEvent(),
      event("answered", 4, answer),
    ])

    #expect(f.cards.isEmpty)
    #expect(f.turnRunning)
    #expect(f.runningTool?.id == "m1")
  }

  @Test(arguments: ["allow", "deny"])
  func answeringTheCardLeavesAnOpenPermissionAlone(_ behavior: String) {
    let f = facts(
      permissionTurn() + [
        serversDialogEvent(id: 7, t: 3), event("answered", 4, ["card": 7, "behavior": .string(behavior)]),
      ])

    #expect(f.cards.map(\.id) == [3])
    #expect(f.openPermission != nil)
    #expect(f.turnRunning)
  }

  /// claude goes on after either answer.
  @Test(arguments: ["allow", "deny"])
  func anAnswerIsNoExit(_ behavior: String) {
    let f = facts(serversLaunch() + [event("answered", 4, ["card": 5, "behavior": .string(behavior)])])

    #expect(!f.exitedAtServers)
  }

  @Test func serversClosedClosesTheCard() {
    #expect(facts(serversLaunch() + [serversClosed(5)]).cards.isEmpty)
  }

  /// The exit moves the launch's prompt to the queue, so it is no longer on its way.
  @Test func serversClosedClearsThePromptOnItsWay() throws {
    try #require(facts(serversLaunch()).promptOnItsWaySince != nil)

    #expect(facts(serversLaunch() + [serversClosed(5)]).promptOnItsWaySince == nil)
  }

  @Test func serversClosedForAnotherCardLeavesIt() {
    #expect(facts(serversLaunch() + [serversClosed(99)]).cards.map(\.id) == [5])
  }

  @Test func anOpenCardIsNotAnExit() {
    #expect(!facts(serversLaunch()).exitedAtServers)
  }

  @Test func serversClosedIsAnExitAtTheServersDialogOnly() {
    let f = facts(serversLaunch() + [serversClosed(5)])

    #expect(f.exitedAtServers)
    #expect(!f.exitedAtTrust)
  }
}

@Suite struct ServersAttention {
  private func expectExitReason(_ f: SessionFacts, sourceLocation: SourceLocation = #_sourceLocation) {
    let verdict = Attention.evaluate(session(), f, now: 8)

    #expect(verdict.state == .needsYou, sourceLocation: sourceLocation)
    #expect(verdict.reason.contains("MCP server"), "\(verdict.reason)", sourceLocation: sourceLocation)
  }

  @Test(arguments: [(3, capturedServers), (nil, [])] as [(Int?, [String])])
  func anOpenCardNeedsYou(_ count: Int?, _ servers: [String]) {
    let f = facts(serversLaunch(count: count, servers: servers))

    #expect(Attention.evaluate(session(), f, now: 4).state == .needsYou)
  }

  @Test(arguments: [nil, "allow", "deny"])
  func anExitAtTheDialogSaysSo(_ answer: String?) {
    let answered = answer.map { [event("answered", 5, ["card": 5, "behavior": .string($0)])] } ?? []

    expectExitReason(facts(serversLaunch() + answered + [serversClosed(5), event("exited", 7)]))
  }

  @Test func anExitAtTheDialogKeepsSayingSoAfterARestart() {
    var replay = SessionReplay.replaying(serversLaunch() + [serversClosed(5)], session: session())

    replay.restarted()

    expectExitReason(replay.facts)
  }

  @Test(arguments: ["started", "resumed"])
  func aNewLaunchClearsTheExit(_ kind: String) {
    let f = facts(serversLaunch() + [serversClosed(5), event(kind, 9, ["prompt": .null])])

    #expect(!f.exitedAtServers)
    #expect(!Attention.evaluate(session(), f, now: 10).reason.contains("MCP server"))
  }

  @Test func theNextLaunchsDialogShowsItsCard() {
    let f = facts(
      serversLaunch() + [
        serversClosed(5), event("resumed", 9, ["prompt": .null]), serversDialogEvent(id: 11, t: 10, launch: 9),
      ])

    #expect(f.cards.map(\.id) == [11])
    #expect(Attention.evaluate(session(), f, now: 11).state == .needsYou)
  }

  @Test func serversLaunchIsTheLaunchThatShowedTheDialog() {
    var f = SessionFacts()

    f.apply(event("started", 1, ["prompt": "hello"]))
    #expect(f.serversLaunch == nil)

    f.apply(serversDialogEvent(t: 3, launch: 1))
    #expect(f.serversLaunch == 1)
    #expect(f.serversLaunch == f.lastLaunch)

    f.apply(event("resumed", 7, ["prompt": .null]))
    #expect(f.lastLaunch == 7)
    #expect(f.serversLaunch != f.lastLaunch)
  }
}

/// What a restart of sbd rebuilds after claude ended at the servers dialog. The launch's prompt goes to the front of
/// `pending`, and later messages go behind it.
@Suite struct ReplayServersTests {
  private func sent(_ text: String, _ delivery: Delivery, _ t: Int64) -> Event {
    event("sent", t, ["text": .string(text), "delivery": .string(delivery.rawValue)])
  }

  private func after(_ kind: String, _ text: String, _ t: Int64) -> Event { event(kind, t, ["text": .string(text)]) }

  private func replay(_ events: [Event]) -> SessionReplay { .replaying(events, session: session()) }

  /// A launch that carried `prompt` and stopped at the dialog, a message queued while the card was open, the end of
  /// claude, and a message queued after it.
  private func exitAtTheDialog(_ prompt: String) -> [Event] {
    [
      sent(prompt, .resumed, 1), event("started", 1, ["prompt": .string(prompt)]), event("running", 2),
      serversDialogEvent(prompt: prompt), sent("queued before the exit", .queued, 4), serversClosed(5, prompt: prompt),
      sent("queued after the exit", .queued, 7),
    ]
  }

  @Test(arguments: ["hello", "null", "  42  ", "Say \"hi\"\nthen\tstop", "queued before the exit"])
  func serversClosedPutsThePromptFirstOnce(_ prompt: String) {
    let r = replay(exitAtTheDialog(prompt))

    #expect(r.pending.map(\.text) == [prompt, "queued before the exit", "queued after the exit"])
    #expect(r.uncertain.isEmpty)
  }

  @Test(arguments: [nil, ""] as [String?])
  func serversClosedWithoutAPromptAddsNothing(_ prompt: String?) {
    let r = replay([serversDialogEvent(prompt: nil), sent("queued", .queued, 4), serversClosed(5, prompt: prompt)])

    #expect(r.pending.map(\.text) == ["queued"])
  }

  /// claude goes on after either answer and takes the prompt itself, so a queued copy would send it twice.
  @Test(arguments: ["allow", "deny"])
  func anAnswerQueuesNothing(_ behavior: String) {
    let r = replay(
      [sent("hello", .resumed, 1)] + serversLaunch()
        + [event("answered", 4, ["card": 5, "behavior": .string(behavior)]), event("SessionStart", 5)])

    #expect(r.pending.isEmpty)
    #expect(r.uncertain.isEmpty)
  }

  @Test func theKeptPromptLeavesPendingWhenItsPasteIsDelivered() {
    let r = replay(
      exitAtTheDialog("hello") + [
        event("resumed", 8, ["prompt": .null]), event("SessionStart", 9), after("pasting", "hello", 10),
        after("delivered", "hello", 11),
      ])

    #expect(r.pending.map(\.text) == ["queued before the exit", "queued after the exit"])
    #expect(r.uncertain.isEmpty)
  }
}

@Suite struct TriageServersCards {
  @Test(
    arguments: [
      (capturedServers, ["Enable selected", "Reject all"]), (["a", "b"], ["Enable selected", "Reject all"]),
      (["solo"], ["Enable", "Reject"]),
    ])
  func aServersCardOffersToEnableAndToReject(_ servers: [String], _ labels: [String]) throws {
    let shown = try #require(item(facts(serversLaunch(count: servers.count, servers: servers))))

    #expect(shown.source == .card)
    #expect(shown.kind == .approval)
    #expect(shown.ref == "card:5")
    #expect(shown.options.map(\.label) == labels)
    #expect(shown.options.map(\.action) == [.allow, .deny])
  }

  /// Enabling a server runs its command, so ⌘⇧Return must not do it.
  @Test(arguments: [(3, capturedServers), (1, ["solo"]), (nil, ["a"])] as [(Int?, [String])])
  func neitherAnswerIsRecommended(_ count: Int?, _ servers: [String]) throws {
    let shown = try #require(item(facts(serversLaunch(count: count, servers: servers))))

    #expect(shown.options.allSatisfy { !$0.recommended })
    #expect(shown.primary == nil)
  }

  @Test(arguments: [(["solo"], "asks about it before"), (["a", "b"], "asks about them before")])
  func theSummaryCountsTheServersItAsksAbout(_ servers: [String], _ words: String) throws {
    let shown = try #require(item(facts(serversLaunch(count: servers.count, servers: servers))))

    #expect(shown.summary.contains(words), "\(shown.summary)")
  }

  /// The app draws the summary as Markdown.
  @Test(arguments: [capturedServers, ["solo"], ["__init__", "*b*"], ["[docs](https://example.com)"], ["a`b"]])
  func theSummaryShowsEachNameInACodeSpan(_ servers: [String]) throws {
    let shown = try #require(item(facts(serversLaunch(count: servers.count, servers: servers))))

    for server in servers { #expect(shown.summary.contains(Triage.codeSpan(server)), "\(shown.summary)") }
  }

  @Test(arguments: [(7, ["s1", "s2", "s3", "s4", "s5"]), (nil, ["a"]), (nil, [])] as [(Int?, [String])])
  func anIncompleteCardSaysToAnswerInTheTerminal(_ count: Int?, _ servers: [String]) throws {
    let shown = try #require(item(facts(serversLaunch(count: count, servers: servers))))

    #expect(shown.summary.contains("can't read every server"))
    #expect(shown.options.map(\.detail) == Array(repeating: "Answer it in the terminal", count: 2))
  }

  @Test func anExitAtTheDialogIsARuleItem() throws {
    let shown = try #require(item(facts(serversLaunch() + [serversClosed(5)])))

    #expect(shown.source == .rule)
    #expect(shown.summary.contains("MCP server"))
  }
}
