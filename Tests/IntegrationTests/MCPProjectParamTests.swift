import Foundation
import SwitchboardCore
import Testing

/// The `project` and `no_project` arguments reach sbd as its unchanged `group` and `ungrouped` keys. Each call here
/// must change sbd's state the way the old argument did. MCPProjectToolSchemaTests covers how the server renames the
/// keys, so each tool runs here once, with one way of naming the project. Flags holds `member`, Billing holds
/// `outside`, and `loose` is in no project.
@Suite(.blocking(timeLimit: .seconds(120))) struct MCPProjectParamTests: MCPToolServerSuite {
  /// A server for every session, or one scoped to Flags. A scoped server resolves `project` itself, and an unscoped
  /// one passes it to sbd.
  enum ServerKind: CaseIterable, Sendable { case unscoped, scoped }

  func server(_ sbd: Instance, _ s: Scope, _ kind: ServerKind, caller: String? = nil) throws -> MCPClient {
    let env = caller.map { inside($0) } ?? [:]
    switch kind {
    case .unscoped: return try MCPClient(sbd, env: env)
    case .scoped: return try MCPClient(sbd, group: s.group.id, env: env)
    }
  }

  func project(_ sbd: Instance, _ id: String) throws -> GroupSummary? {
    try groupList(sbd).groups.first { $0.id == id }
  }

  /// For `.idPrefix`, the shortest prefix of Flags' id that Billing's id does not start with. The prefix is always
  /// shorter than the id, because sbd matches a full id before it tries prefixes.
  func flags(_ s: Scope, _ how: Naming) throws -> JSON {
    let id = s.group.id
    guard how == .idPrefix else { return .string(name(id, s.group.name, how)) }
    let prefix = (1..<id.count).lazy.map { String(id.prefix($0)) }.first { !s.other.id.hasPrefix($0) }
    return .string(try #require(prefix, "\(id) and \(s.other.id) differ only in their last character"))
  }

  /// The session that runs the server's claude: the Manager for an unscoped server, the Flags chat for a scoped one.
  func pauser(_ sbd: Instance, _ kind: ServerKind) throws -> String {
    try kind == .unscoped ? managerID(sbd) : sbd.chatOf("Flags")
  }

  // MARK: Each tool with `project`

  @Test func sendToProjectOpensACardForTheNamedProjectsMembers() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try server(sbd, s, .unscoped, caller: s.loose.id)

    let pending = try mcp.call("send_to_project", ["project": flags(s, .id), "text": "Rebase on main."]).decode(
      GroupSend.self)

    #expect(pending.group == s.group.id)
    #expect(pending.targets.map(\.id) == [s.member.id])
    #expect(try sbd.cards().map(\.id) == [try #require(pending.pending)])
  }

  @Test func removeProjectRemovesOnlyTheNamedProject() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd)

    let result = try mcp.call("remove_project", ["project": flags(s, .idPrefix)])

    #expect(!result.isError, "\(result.text)")
    #expect(result.json?["removed"]?.string == s.group.id, "\(result.text)")
    #expect(try groupList(sbd).groups.map(\.id) == [s.other.id])
    #expect(try sbd.get(s.member.id).group == nil)
    #expect(try sbd.get(s.outside.id).group == s.other.id)
  }

  @Test func moveToProjectMovesTheSessionsIntoTheNamedProject() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd)

    let moved = try mcp.call(
      "move_to_project", ["sessions": [.string(s.loose.id)], "project": .string(s.other.name)]
    ).decode([SessionSummary].self)

    #expect(moved.map(\.group) == [s.other.id])
    #expect(try sbd.get(s.loose.id).group == s.other.id)
    #expect(try sbd.get(s.member.id).group == s.group.id)
  }

  @Test func moveToProjectWithNoProjectMovesTheSessionsOut() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd)

    let moved = try mcp.call("move_to_project", ["sessions": [.string(s.member.id)], "no_project": true]).decode(
      [SessionSummary].self)

    #expect(moved.map(\.group) == [nil])
    #expect(try sbd.get(s.member.id).group == nil)
    #expect(try project(sbd, s.group.id)?.sessions == [])
  }

  @Test(arguments: ServerKind.allCases) func addProjectNoteNotesTheNamedProject(_ kind: ServerKind) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try server(sbd, s, kind)

    let noted = try mcp.call("add_project_note", ["project": flags(s, .name), "text": "Ask Ana first."]).decode(
      GroupSummary.self)

    #expect(noted.id == s.group.id)
    #expect(try project(sbd, s.group.id)?.notes.map(\.text) == ["Ask Ana first."])
    #expect(try project(sbd, s.other.id)?.notes.isEmpty == true)
  }

  @Test func addProjectArtifactLinksTheNamedProject() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd)

    let result = try mcp.call(
      "add_project_artifact", ["project": flags(s, .idPrefix), "url": .string(artifactPageURL)])

    #expect(!result.isError, "\(result.text)")
    #expect(try sbd.groupLinks(s.group.id).map(\.url) == [artifactPageURL])
    #expect(try sbd.groupLinks(s.other.id).isEmpty)
  }

  @Test func removeProjectArtifactRemovesTheNamedProjectsLink() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let id = try sbd.addGroupLink(group: s.group.id, url: artifactPageURL, by: .claude)
    let mcp = try MCPClient(sbd)

    let result = try mcp.call("remove_project_artifact", ["project": flags(s, .id), "link": .string(id)])

    #expect(!result.isError, "\(result.text)")
    #expect(try sbd.groupLinks(s.group.id).isEmpty)
  }

  /// A scoped server also sends sbd its scope and its caller, so sbd checks the project in the same step as the pause.
  @Test(arguments: ServerKind.allCases) func pausePausesTheNamedProjectsMembers(_ kind: ServerKind) throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try server(sbd, s, kind, caller: try pauser(sbd, kind))

    let result = try mcp.call("pause", ["project": flags(s, .idPrefix)])

    #expect(!result.isError, "\(result.text)")
    #expect(sbd.results(result.json) == [s.member.id: "paused"], "\(result.text)")
    #expect(try sbd.pauseField(s.member.id) != nil)
    #expect(try sbd.pauseField(s.outside.id) == nil)
  }

  @Test func resumeResumesTheNamedProjectsMembers() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    try sbd.pauseJSON(s.member.id)
    try sbd.pauseJSON(s.outside.id)
    let mcp = try server(sbd, s, .unscoped, caller: try pauser(sbd, .unscoped))

    let result = try mcp.call("resume", ["project": flags(s, .name)])

    #expect(!result.isError, "\(result.text)")
    #expect(try sbd.pauseField(s.member.id) == nil)
    #expect(try sbd.pauseField(s.outside.id) != nil)
  }

  /// The `topup` argument of `add_schedule`, with `project` set to `ref`.
  func topup(_ ref: JSON) -> JSON {
    [
      "project": ref, "repo": "acme/widgets", "target": 2, "template": "Fix {url}: {title}",
      "rubric": "Bugs before features.",
    ]
  }

  @Test func addScheduleWithATopupGatesOnTheNamedProject() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let op = try OperatorTests().openOperator(sbd)

    let row = try MCPScheduleToolTests().addFromAConversation(
      sbd, ["session": .string(op.id), "every": "1h", "prompt": "tick", "topup": topup(flags(s, .idPrefix))]
    ).decode(ScheduleRow.self)

    #expect(row.schedule.gate?.group == s.group.id)
    #expect(try sbd.get(op.id).schedules?.map(\.gate?.group) == [s.group.id])
  }

  /// The server rewrites only an object `topup`. Any other value must reach sbd unchanged and fail, not turn the
  /// call into a plain schedule.
  @Test func aTopupThatIsNotAnObjectStoresNoSchedule() throws {
    let sbd = try Instance()
    _ = try scope(sbd)
    let op = try OperatorTests().openOperator(sbd)
    let mcp = try MCPClient(sbd)

    for topup in [JSON.string("Flags"), .array([]), .number(1)] {
      do {
        let result = try mcp.call(
          "add_schedule", ["session": .string(op.id), "every": "1h", "prompt": "tick", "topup": topup])
        #expect(result.isError, "\(topup.text): \(result.text)")
      } catch {
        Issue.record("\(topup.text): \(error)")
      }
    }

    #expect(try sbd.get(op.id).schedules == nil)
  }

  // MARK: The old argument names

  /// No MCP argument alias exists, so the old key names no project and the call changes nothing.
  @Test func anOldGroupArgumentAloneRemovesNothing() throws {
    let sbd = try Instance()
    _ = try scope(sbd)
    let before = try groupList(sbd)
    let mcp = try MCPClient(sbd, env: inside(try managerID(sbd)))

    let result = try mcp.call("remove_project", ["group": "Flags"])

    #expect(result.isError, "\(result.text)")
    #expect(try groupList(sbd) == before)
  }

  /// A scoped server must not let an old `group` key that names another project reach sbd.
  @Test func aScopedPauseWithAnOldGroupArgumentPausesNothing() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let mcp = try MCPClient(sbd, group: s.group.id, env: inside(try sbd.chatOf("Flags")))

    let result = try mcp.call("pause", ["group": .string(s.other.id)])

    #expect(result.isError, "\(result.text)")
    #expect(result.text.contains("name exactly one of session and project"), "\(result.text)")
    #expect(try sbd.pauseField(s.outside.id) == nil)
    #expect(try sbd.pauseField(s.member.id) == nil)
  }

  // MARK: An empty argument

  @Test func anEmptyProjectChangesNothing() throws {
    let sbd = try Instance()
    let s = try scope(sbd)
    let before = try groupList(sbd)
    let mcp = try MCPClient(sbd, env: inside(try managerID(sbd)))
    let calls: [(String, [String: JSON])] = [
      ("remove_project", ["project": ""]), ("pause", ["project": ""]),
      ("add_project_note", ["project": "", "text": "Ask Ana first."]),
    ]

    for (tool, args) in calls {
      do {
        let result = try mcp.call(tool, args)
        #expect(result.isError, "\(tool): \(result.text)")
      } catch {
        Issue.record("\(tool): \(error)")
      }
    }

    #expect(try groupList(sbd) == before)
    #expect(try sbd.pauseField(s.member.id) == nil)
    #expect(try sbd.pauseField(s.outside.id) == nil)
  }
}
