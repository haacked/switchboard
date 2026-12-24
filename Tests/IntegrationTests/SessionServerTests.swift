import Foundation
import SwitchboardCore
import Testing

/// The MCP server of an extension with `sessionMcp` in the launches of the sessions that start from it. Each test reads
/// the claude.sh of the launch, against `FakeMCP`, `FakeOAuth`, and the claude stub.
@Suite(.blocking(timeLimit: .seconds(180))) struct SessionServerTests {
  private static let name = "ext_acme_tickets"
  private let conversations = ManagerConversationsTests()

  /// A session that `items-start` made on the item, after its first turn ended.
  private func start(_ b: ExtensionBench, _ item: String = "T-1") throws -> SessionSummary {
    let answer = try b.sbd.appCall(
      "items-start", ["source": .string(ExtensionBench.id), "id": .string(item)], as: ItemStart.self)
    return try b.sbd.waitForReply(try #require(answer.started))
  }

  /// Stops the session, resumes it, and returns the arguments of the new launch, which the claude stub has run.
  private func relaunch(_ b: ExtensionBench, _ s: SessionSummary) throws -> [String] {
    try b.sbd.stop(s.id)
    let before = conversations.launches(b.sbd, s).count
    try b.sbd.sb("resume", s.id)
    try conversations.launch(b.sbd, s, after: before)
    return try conversations.scriptArgs(b.sbd, s.id)
  }

  /// The extension's entry in each `--mcp-config` that has one.
  private func entries(_ args: [String]) -> [JSON] {
    conversations.mcpConfigs(args).compactMap { $0["mcpServers"]?[Self.name] }
  }

  private func count(_ args: [String]) -> Int { args.count { $0 == "--mcp-config" } }

  private func entry(_ b: ExtensionBench, _ more: [String: JSON] = [:]) -> JSON {
    .object(["type": "http", "url": .string(b.fake.url.absoluteString)].merging(more) { $1 })
  }

  /// sbd is signed in for the first launch. It has no sign-in for the second one, because the manifest names another
  /// client.
  @Test func aSessionGetsTheServerAndNoneOfSbdsCredentials() throws {
    let b = try ExtensionBench(besideApp: true, signIn: true)
    try b.add(b.withSignIn().merging(["sessionMcp": true]) { $1 })
    try b.signIn()

    let s = try start(b)
    let first = try conversations.scriptArgs(b.sbd, s.id)

    #expect(count(first) == 1, "\(first)")
    #expect(entries(first) == [entry(b)], "\(first)")
    let secrets = b.oauth.secrets
    try #require(secrets.count >= 4, "the sign-in gave no code, tokens, and verifier")
    #expect(!secrets.contains { first.joined(separator: "\n").contains($0) }, "\(first)")

    let client: JSON = ["clientId": "switchboard-desktop", "callbackPort": 8765]
    try b.add(b.withSignIn(client: client).merging(["sessionMcp": true]) { $1 })
    let second = try relaunch(b, s)

    #expect(try b.state() == .needsSignIn)
    #expect(entries(second) == [entry(b, ["oauth": client])], "\(second)")
    #expect(!secrets.contains { second.joined(separator: "\n").contains($0) }, "\(second)")
  }

  /// Each change starts from an approved manifest with `sessionMcp`, and the server comes back once it is undone.
  @Test func aResumeGetsTheServerOnlyWhileTheExtensionIsOnAndApproved() throws {
    let b = try ExtensionBench(besideApp: true)
    let good: [String: JSON] = ["sessionMcp": true]
    try b.add(good)
    let s = try start(b)
    #expect(entries(try conversations.scriptArgs(b.sbd, s.id)) == [entry(b)])
    #expect(entries(try relaunch(b, s)) == [entry(b)], "no change")

    let changes: [(why: String, make: () throws -> Void)] = [
      ("off", { _ = try b.ext(["off", ExtensionBench.id]) }),
      (
        "not approved",
        {
          let info = try b.add(good.merging(["start": ["prompt": "Solve {item.id}."]]) { $1 }, approve: false)
          try #require(info.state == .needsApproval)
        }
      ),
      ("approved without sessionMcp", { try b.add() }),
      ("removed", { try b.sbd.sb("ext", "rm", ExtensionBench.id) }),
    ]
    for change in changes {
      try change.make()
      let args = try relaunch(b, s)
      #expect(count(args) == 0, "\(change.why): \(args)")

      try b.add(good)
      _ = try b.ext(["on", ExtensionBench.id])
      #expect(entries(try relaunch(b, s)) == [entry(b)], "after \(change.why)")
    }
  }

  @Test func onlyTheSessionOnTheItemGetsTheServer() throws {
    let b = try ExtensionBench(besideApp: true)
    try b.add(["sessionMcp": true])
    let s = try start(b)

    let plain = try b.sbd.waitForReply(try b.sbd.new(prompt: "hello"))
    let child = try b.sbd.waitForReply(
      try decode(
        b.sbd.sb(
          ["spawn", "--json", "--repo", "acme/ledger", "--branch", "kid", "--prompt", "hello"], env: inside(s.id))))

    #expect(entries(try conversations.scriptArgs(b.sbd, s.id)).count == 1)
    #expect(child.parent == s.id)
    for other in [plain, child] {
      let args = try conversations.scriptArgs(b.sbd, other.id)
      #expect(count(args) == 0, "\(args)")
    }
  }

  @Test func theUsersOwnServerOfTheSameNameWins() throws {
    let b = try ExtensionBench(besideApp: true)
    try b.add(["sessionMcp": true])
    b.sbd.stopSbd()
    try b.sbd.setConfig(["mcpServers": [Self.name: Instance.stubServer(Self.name)]])
    try b.sbd.startSbd()
    let shared = try b.sbd.waitForRunning(Self.name)

    let args = try conversations.scriptArgs(b.sbd, try start(b).id)

    #expect(entries(args) == [["type": "http", "url": .string(shared.url)]], "\(args)")
    #expect(count(args) == 1, "\(args)")
    let named = b.log.split(separator: "\n").filter { $0.contains(Self.name) && $0.contains(ExtensionBench.id) }
    #expect(!named.isEmpty, "\(b.log)")
  }

  /// Claude Code replaces `${HOME}` in a server's URL with the variable. `URL` writes the braces of a path and of a
  /// query as %7B and %7D, which Claude Code doesn't replace. A host name and a client id can't hold them.
  @Test func noEntryHoldsAVariableOfTheSession() throws {
    let b = try ExtensionBench(besideApp: true)
    for (item, end) in [("T-1", "/${HOME}"), ("T-2", "?home=${HOME}")] {
      let url = b.fake.url.absoluteString + end
      try b.add(["sessionMcp": true, "server": ["transport": "http", "url": .string(url), "auth": "none"]])

      let args = try conversations.scriptArgs(b.sbd, try start(b, item).id)

      #expect(!args.contains { $0.contains("${") }, "\(args)")
      let encoded = url.replacingOccurrences(of: "${HOME}", with: "$%7BHOME%7D")
      #expect(entries(args).allSatisfy { $0["url"]?.string == encoded }, "\(args)")
    }
  }
}
