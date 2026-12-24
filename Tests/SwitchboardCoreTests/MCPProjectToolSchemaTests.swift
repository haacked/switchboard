import Foundation
import Testing

@testable import SwitchboardCore

/// The names and schemas that `sb mcp-server` lists. sbd's ops and the keys of its
/// answers keep the word group, so only what the model reads and sends changes.
@Suite struct MCPProjectToolSchemaTests {
  static let projectTools = [
    "send_to_project", "list_projects", "add_project", "remove_project", "move_to_project", "add_project_note",
    "add_project_artifact", "remove_project_artifact", "suggest_projects",
  ]
  static let groupTools = [
    "send_group", "list_groups", "add_group", "remove_group", "move_to_group", "add_group_note", "add_group_artifact",
    "remove_group_artifact", "suggest_groups",
  ]
  /// The tools whose schema takes a project.
  static let takesProject = [
    "send_to_project", "remove_project", "move_to_project", "add_project_note", "add_project_artifact",
    "remove_project_artifact", "pause", "resume", "project_history",
  ]
  static let names = MCPToolServer.allTools.map(\.name)

  func tool(_ name: String) throws -> JSON {
    try #require(MCPToolServer.allTools.first { $0.name == name }?.json, "no tool \(name)")
  }

  func properties(_ schema: JSON?) -> [String: JSON] { schema?["properties"]?.object ?? [:] }

  /// Every key of the schema, with the keys of an object property such as `add_schedule`'s `topup`.
  func keys(_ schema: JSON?) -> [String] {
    properties(schema).flatMap { [$0.key] + keys($0.value) }
  }

  func required(_ schema: JSON?) -> [String] { (schema?["required"]?.array ?? []).compactMap(\.string) }

  @Test(arguments: projectTools) func theToolsHoldEachProjectTool(_ name: String) {
    #expect(Self.names.contains(name))
  }

  @Test(arguments: groupTools) func theToolsHoldNoGroupTool(_ name: String) {
    #expect(!Self.names.contains(name))
  }

  /// A stale name in the set would let a scoped server list and run the renamed tool.
  @Test func theToolsThatSpanProjectsAreAddRemoveAndSuggestProjects() {
    #expect(MCPToolServer.unscopedOnly == ["add_project", "remove_project", "suggest_projects"])
  }

  @Test(arguments: names) func noSchemaTakesAGroupOrUngroupedKey(_ name: String) throws {
    let found = keys(try tool(name)["inputSchema"])

    #expect(!found.contains("group"), "\(found)")
    #expect(!found.contains("ungrouped"), "\(found)")
  }

  @Test(arguments: takesProject) func aToolThatNamesAProjectTakesProject(_ name: String) throws {
    #expect(properties(try tool(name)["inputSchema"])["project"] != nil)
  }

  @Test func moveToProjectTakesNoProjectAsABoolean() throws {
    let property = properties(try tool("move_to_project")["inputSchema"])["no_project"]

    #expect(property?["type"]?.string == "boolean", "\(property?.text ?? "nil")")
  }

  @Test func removeProjectRequiresProject() throws {
    #expect(required(try tool("remove_project")["inputSchema"]) == ["project"])
  }

  @Test func aTopupNamesAndRequiresItsProject() throws {
    let topup = properties(try tool("add_schedule")["inputSchema"])["topup"]

    #expect(properties(topup)["project"] != nil, "\(topup?.text ?? "nil")")
    #expect(required(topup).contains("project"), "\(topup?.text ?? "nil")")
    #expect(!required(topup).contains("group"), "\(topup?.text ?? "nil")")
  }

  /// A description that names an old tool sends the model to a tool that the list no longer holds.
  @Test(arguments: names) func noToolTextNamesAGroupTool(_ name: String) throws {
    let text = try tool(name).text

    for old in Self.groupTools {
      #expect(!text.contains(old), "\(name) names \(old)")
    }
  }

  /// Backticks mark the answer keys that still read group, such as `groups` in `list_projects`. Every other
  /// mention says project.
  @Test(arguments: names) func noToolTextSaysGroupOutsideAnAnswerKey(_ name: String) throws {
    let text = try tool(name).text.replacingOccurrences(of: "`[^`]*`", with: "", options: .regularExpression)

    let match = text.range(of: #"\b(groups?|ungrouped)\b"#, options: [.regularExpression, .caseInsensitive])

    #expect(match == nil, "\(name): \(match.map { String(text[$0.lowerBound...].prefix(80)) } ?? "")")
  }

  /// The answers keep their group keys, so the descriptions name them.
  @Test(
    arguments: [
      ("list_projects", "`groups`"), ("get_session", "`group`"), ("send_to_project", "`group`"),
      ("remove_project_artifact", "`groups`"),
    ])
  func aDescriptionNamesTheAnswerKeyThatStillSaysGroup(_ name: String, _ key: String) throws {
    let text = try tool(name).text

    #expect(text.contains(key), "\(name): \(text)")
  }

  @Test func sbdKeysNamesTheProjectArgumentsAsSbdDoes() {
    let request = MCPToolServer.sbdKeys(["sessions": ["s1"], "project": "Flags", "no_project": true])

    #expect(request == ["sessions": ["s1"], "group": "Flags", "ungrouped": true])
  }

  @Test func sbdKeysWithoutAProjectSendsNoGroup() {
    #expect(MCPToolServer.sbdKeys(["sessions": ["s1"]]) == ["sessions": ["s1"]])
  }

  @Test func sbdKeysPassesAnEmptyProjectOnForSbdToRefuse() {
    #expect(MCPToolServer.sbdKeys(["project": ""]) == ["group": ""])
  }

  /// No schema lists `group` or `ungrouped`, so an old argument must not reach sbd beside or instead of the new one.
  @Test func sbdKeysDropsTheOldArguments() {
    let both = MCPToolServer.sbdKeys(["project": "Flags", "group": "Billing", "ungrouped": true])
    let old = MCPToolServer.sbdKeys(["group": "Billing", "ungrouped": true])

    #expect(both == ["group": "Flags"])
    #expect(old == [:])
  }

  @Test func sbdKeysRenamesTheProjectOfATopupAndDropsItsOldGroup() {
    let request = MCPToolServer.sbdKeys([
      "every": "1h", "topup": ["project": "Flags", "group": "Billing", "repo": "acme/widgets"],
    ])

    #expect(request == ["every": "1h", "topup": ["group": "Flags", "repo": "acme/widgets"]])
  }

  /// sbd refuses a `topup` that is not an object. A rewrite into something else could turn it into a plain schedule.
  @Test(arguments: [JSON.string("Flags"), .array(["Flags"]), .number(1)])
  func sbdKeysPassesATopupThatIsNotAnObjectOnUnchanged(_ topup: JSON) {
    #expect(MCPToolServer.sbdKeys(["topup": topup]) == ["topup": topup])
  }

  @Test(arguments: [JSON.null, .string("Flags"), .array([["project": "Flags"]])])
  func sbdKeysPassesArgumentsThatAreNotAnObjectOnUnchanged(_ args: JSON) {
    #expect(MCPToolServer.sbdKeys(args) == args)
  }

  /// The model reads this rule in every `send_to_project` answer and calls the tool it names.
  @Test func theConfirmRuleNamesSendToProject() {
    #expect(MCPToolServer.confirmRule.contains("send_to_project"))
    #expect(!MCPToolServer.confirmRule.contains("send_group"))
  }
}
