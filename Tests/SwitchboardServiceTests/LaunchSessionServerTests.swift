import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// Which sessions `launchMCPArgs` gives an extension's server. No request makes an item's session on a host or with
/// its own server list, so these tests hand the session records to a service that runs no session.
@Suite struct LaunchSessionServerTests {
  private static let id = "acme.tickets"
  private static let url = "https://tickets.example.com/mcp"

  struct Shape: Sendable, CustomTestStringConvertible {
    var testDescription: String
    var change: @Sendable (inout Session) -> Void

    init(_ description: String, _ change: @escaping @Sendable (inout Session) -> Void) {
      testDescription = description
      self.change = change
    }
  }

  private func manifest(id: String, server: [String: JSON]) -> JSON {
    [
      "schema": 1, "id": .string(id), "name": "Tickets", "version": "1.0.0", "sessionMcp": true,
      "server": .object(["transport": "http", "url": .string(Self.url)].merging(server) { $1 }),
      "list": ["tool": "list_tickets", "rows": "$.tickets", "views": [["id": "open", "title": "Open"]]],
      "item": ["id": "$.key", "title": "$.name"],
    ]
  }

  /// A service with the approved extension. The stand-in for `security` fails every call.
  private func service(in home: Home, id: String, server: [String: JSON]) throws -> Service {
    let service = try makeService(
      home: home, config: ["extensions": ["allowLoopback": true, "security": "/usr/bin/false"]])
    let file = "\(home.path)/tickets.json"
    try manifest(id: id, server: server).text.write(toFile: file, atomically: true, encoding: .utf8)
    let info = try service.extensions.add(path: file) { _, _ in }
    let hash = try #require(info.permissions).hash
    try #require(try service.extensions.approve(id, permissions: hash) { _, _ in }.approved)
    return service
  }

  /// The arguments that the launch of a session on the item T-1 gets, once `change` ran on the session.
  private func args(
    id: String = LaunchSessionServerTests.id, server: [String: JSON] = ["auth": "none"],
    _ change: (inout Session) -> Void = { _ in }
  ) throws -> [String] {
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    let service = try service(in: home, id: id, server: server)
    try service.addLive("s1", name: "work")
    var session = makeSession("s1", name: "work")
    session.item = Box(WorkItemRef(source: id, id: "T-1"))
    change(&session)
    // sbd builds a launch on its state queue.
    return service.queue.sync { service.launchMCPArgs("s1", session) }
  }

  @Test(arguments: [
    (id, "ext_acme_tickets"), ("acme.my-tickets", "ext_acme_my-tickets"), ("acme.eu.tickets", "ext_acme_eu_tickets"),
  ])
  func aWorkSessionOnAnItemGetsTheServerUnderTheExtensionsName(_ id: String, _ name: String) throws {
    let args = try args(id: id)

    try #require(args.count == 2 && args[0] == "--mcp-config", "\(args)")
    #expect(JSON.parse(args[1]) == ["mcpServers": [name: ["type": "http", "url": .string(Self.url)]]])
  }

  /// The `server.oauth` of the manifest, and the `oauth` of the entry.
  @Test(
    arguments: [
      (nil, nil), ([:], nil),
      (["clientId": "switchboard-desktop"], ["clientId": "switchboard-desktop"]),
      (
        ["clientId": "switchboard-desktop", "callbackPort": 8765],
        ["clientId": "switchboard-desktop", "callbackPort": 8765]
      ),
    ] as [(JSON?, JSON?)])
  func theEntryNamesTheClientThatTheManifestNames(_ client: JSON?, _ oauth: JSON?) throws {
    var server: [String: JSON] = ["auth": "oauth"]
    server["oauth"] = client
    var entry: [String: JSON] = ["type": "http", "url": .string(Self.url)]
    entry["oauth"] = oauth

    let args = try args(server: server)

    try #require(args.count == 2 && args[0] == "--mcp-config", "\(args)")
    #expect(JSON.parse(args[1]) == ["mcpServers": ["ext_acme_tickets": .object(entry)]])
  }

  /// `URL` writes the braces of a path and of a query as %7B and %7D, which Claude Code doesn't replace. A host name
  /// and a client id can't hold them.
  @Test(arguments: ["/${HOME}", "?home=${HOME}"])
  func noEntryHoldsAVariableOfTheSession(_ end: String) throws {
    let args = try args(server: ["auth": "none", "url": .string(Self.url + end)])

    #expect(!args.contains { $0.contains("${") }, "\(args)")
    try #require(args.count == 2 && args[0] == "--mcp-config", "\(args)")
    let encoded = Self.url + end.replacingOccurrences(of: "${HOME}", with: "$%7BHOME%7D")
    #expect(JSON.parse(args[1])?["mcpServers"]?["ext_acme_tickets"]?["url"]?.string == encoded, "\(args)")
  }

  /// Claude Code would replace `${HOME}` with the session's variable. No manifest is known to reach this rule, because
  /// `URL` encodes the braces and a client id can't hold them.
  @Test func anEntryWithAVariableIsLeftOut() {
    func entry(_ url: String, _ client: String? = nil) -> JSON? {
      Service.sessionServerEntry(url: url, clientId: client, callbackPort: nil)
    }
    #expect(entry("https://tickets.example.com/${HOME}") == nil)
    #expect(entry("https://tickets.example.com/mcp?home=${HOME:-x}") == nil)
    #expect(entry(Self.url, "${HOME}") == nil)
    #expect(entry("https://tickets.example.com/$HOME", "client") != nil)
  }

  /// A sign-out can hold the library's lock for more than 30 seconds, and a launch runs on sbd's state queue.
  @Test func aLaunchDoesNotWaitForAChangeOfTheExtension() throws {
    let home = Home(path: try makeShortTempFolder())
    defer { try? FileManager.default.removeItem(atPath: home.path) }
    let service = try service(in: home, id: Self.id, server: ["auth": "none"])
    var work = makeSession("s1", name: "work")
    work.item = Box(WorkItemRef(source: Self.id, id: "T-1"))
    let session = work

    let launched = DispatchSemaphore(value: 0)
    _ = try service.extensions.enable(Self.id, true) { _, _ in
      DispatchQueue.global().async {
        if !service.queue.sync(execute: { service.sessionServerArgs(session) }).isEmpty { launched.signal() }
      }
      #expect(launched.wait(timeout: .now() + 10) == .success)
    }
  }

  @Test(arguments: [
    Shape("no item") { $0.item = nil },
    Shape("an item of another source") { $0.item = Box(WorkItemRef(source: "acme.other", id: "T-1")) },
    Shape("on a host") { $0.host = "mini" },
    Shape("an empty server list") { $0.mcp = [] },
    Shape("a server list that names the extension's server") { $0.mcp = ["ext_acme_tickets"] },
    Shape("a Manager conversation") { $0.manager = true },
    Shape("the operator") { ($0.manager, $0.isOperator) = (true, true) },
    Shape("the Operator chat") { ($0.manager, $0.operatorChat) = (true, true) },
    Shape("a group's chat") { $0.chat = "g1" },
  ])
  func anotherSessionGetsNoServer(_ shape: Shape) throws {
    let args = try args(shape.change)

    #expect(!args.joined(separator: " ").contains("tickets"), "\(args)")
  }
}
