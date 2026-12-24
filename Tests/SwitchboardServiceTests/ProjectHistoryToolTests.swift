import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let secret = "other-project-text"

/// A removed project whose name the live Flags has now.
private let oldFlags = SessionGroup(id: "gold", name: "Flags", created: 1)

/// A `project_history` call's text, and whether the call failed.
private struct ToolAnswer {
  let text: String
  let isError: Bool

  init(_ server: MCPToolServer, _ args: JSON) throws {
    let result = server.call("project_history", args)
    text = try #require(result["content"]?.array?.first?["text"]?.string, "\(result.text)")
    isError = result["isError"]?.bool == true
    try #require(!text.contains("no tool"), "\(text)")
  }

  /// The ids of the records that the answer lists.
  func ids() throws -> [String] { try JSONCoding.decode(ProjectHistory.self, from: text).ids }
}

/// The server of the Flags project's chat.
private func chatServer(_ client: Client) throws -> MCPToolServer {
  try MCPToolServer.scoped(to: historyFlags.id, client: client, caller: "schat")
}

/// Runs `body` with a client of a service whose Flags project has a removed session `own`. Billing, an older project
/// named Flags, and no project each have one whose record holds `secret`.
private func withHistory(_ body: (Client) throws -> Void) throws {
  // sbd reads tmux's panes for a client's request, and no test here starts any.
  try withHostService(hosts: [:], config: ["claude": "/usr/bin/true", "tmux": "/usr/bin/true"]) { service, home in
    let hide = { (r: inout SessionRecord) in
      r.prompt = secret
      r.card = SessionRecord.Card(title: secret, summary: secret)
    }
    try service.seedHistory(
      groups: [historyFlags, historyBilling],
      [
        historyRecord("own") { $0.prompt = "Cache the flags." }, historyRecord("billed", in: historyBilling, hide),
        historyRecord("older", in: oldFlags, hide), historyRecord("loose", in: nil, hide),
      ])
    var chat = session("schat", .chat)
    chat.chat = historyFlags.id
    let kept = [chat, session("smanager", .manager), session("soperator", .operator), session("sask", .operatorChat)]
    try service.queue.sync { for s in kept { try service.addEntry(s) } }
    let server = try Server(service: service)
    server.run()
    defer { server.stop() }
    try body(Client(home: home))
  }
}

/// The `project_history` tool through `MCPToolServer` and sbd's own socket.
@Suite struct ProjectHistoryToolTests {
  // MARK: A project chat

  @Test(.timeLimit(.minutes(1)), arguments: [[:], ["project": "Flags"], ["project": "gflag"]] as [JSON])
  func aProjectChatListsItsOwnProjectsRecords(_ args: JSON) throws {
    try withHistory { client in
      let answer = try ToolAnswer(chatServer(client), args)

      #expect(!answer.isError, "\(answer.text)")
      #expect(try answer.ids() == ["own"])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aProjectChatReadsARecordOfItsOwnProject() throws {
    try withHistory { client in
      let answer = try ToolAnswer(chatServer(client), ["session": "own"])

      #expect(!answer.isError, "\(answer.text)")
      #expect(answer.text.contains("Cache the flags."), "\(answer.text)")
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ["session": "billed"], ["session": "older"], ["session": "loose"], ["session": "work billed"],
      ["session": "billed", "project": "Billing"], ["session": "billed", "project": "Flags"],
      ["session": "loose", "no_project": true], ["project": "Billing"], ["project": "gbill"], ["project": "gold"],
    ] as [JSON])
  func aProjectChatIsRefusedTheRecordsOfOthers(_ args: JSON) throws {
    try withHistory { client in
      let answer = try ToolAnswer(chatServer(client), args)

      #expect(answer.isError, "\(answer.text)")
      #expect(!answer.text.contains(secret), "\(answer.text)")
    }
  }

  /// The server may refuse these or ignore the key that names no project. Neither shows another record.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ["no_project": true], ["search": .string(secret)], ["group": "gbill"], ["ungrouped": true],
      ["no_project": true, "search": .string(secret)],
    ] as [JSON])
  func noArgumentShowsAProjectChatAnotherRecord(_ args: JSON) throws {
    try withHistory { client in
      let answer = try ToolAnswer(chatServer(client), args)

      if !answer.isError {
        let ids = try answer.ids()
        #expect(Set(ids).isSubset(of: ["own"]), "\(ids)")
      }
    }
  }

  // MARK: The Manager and the operators

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (["project": "Billing"] as JSON, ["billed"]), (["project": "gold"] as JSON, ["older"]),
      (["no_project": true] as JSON, ["loose"]), (["project": "Flags", "search": "CACHE"] as JSON, ["own"]),
      (["project": "Flags", "search": "nothing-here"] as JSON, []),
      (["project": "Flags", "since": "7d"] as JSON, []),
    ])
  func theManagerListsTheRecordsOfAnyProject(args: JSON, ids: [String]) throws {
    try withHistory { client in
      let answer = try ToolAnswer(MCPToolServer(client: client, caller: "smanager"), args)

      #expect(!answer.isError, "\(answer.text)")
      #expect(try answer.ids() == ids)
    }
  }

  /// sbd refuses this limit, so the refusal shows that the tool sent it.
  @Test(.timeLimit(.minutes(1)))
  func theLimitReachesSbd() throws {
    try withHistory { client in
      let answer = try ToolAnswer(
        MCPToolServer(client: client, caller: "smanager"), ["project": "Flags", "limit": 0])

      #expect(answer.isError, "\(answer.text)")
      #expect(answer.text.contains("limit is a positive whole number"), "\(answer.text)")
    }
  }

  /// This process runs in no pane, so sbd doesn't believe that it is the Flags chat.
  @Test(.timeLimit(.minutes(1)))
  func aProcessOutsideTheCallersPaneGetsNoDefaultProject() throws {
    try withHistory { client in
      let answer = try ToolAnswer(MCPToolServer(client: client, caller: "schat"), [:])

      #expect(answer.isError, "\(answer.text)")
      #expect(answer.text.contains("can't tell which project"), "\(answer.text)")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["smanager", "soperator", "sask", "schat"])
  func theToolIsListedForTheManagerTheOperatorsAndAProjectChat(caller: String) throws {
    try withHistory { client in
      let server =
        try caller == "schat"
        ? chatServer(client)
        : MCPToolServer(client: client, caller: caller)

      #expect(server.tools.map(\.name).contains("project_history"))
    }
  }
}
