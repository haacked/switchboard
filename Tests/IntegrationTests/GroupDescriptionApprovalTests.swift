import Foundation
import SwitchboardCore
import Testing

/// A description from the app is approved. A description from any other client is Claude's: sbd stores it with
/// `by: claude` and `descriptionApproved: false`, whatever the request says, and it waits for the user's approval in
/// the app. The app's Approve makes the text the user's and approved. A user's description that waits exists only in
/// a store that an older sbd wrote, and `sb` marks it. A clear is allowed from anywhere, because it removes text.
extension GroupDescriptionAuthorTests {
  /// Part of the mark that `sb project ls` and `sb project show` put on a user's description or link that waits for
  /// approval.
  static let waitsMark = "waits for approval"

  /// A project with a user's description that waits for approval, as an older sbd stored a terminal's description.
  /// No client can store one in this sbd, so the app adds the project and the store then marks its description. It
  /// needs an instance made with `besideApp: true`. It restarts sbd, so a test calls it before it starts a session.
  func waitingUserDescription(_ sbd: Instance, _ name: String, _ text: String) throws -> GroupSummary {
    let g = try sbd.appAddGroup(name, description: text)
    try sbd.rewriteProject(g.id, json: "json_set(json, '$.descriptionApproved', json('false'))")
    try #require(try sbd.descriptionApproved(g.id) == false)
    try #require(try listed(sbd, g.id).descriptionBy == .you)
    return g
  }

  // MARK: Writes from outside the app are Claude's and wait

  @Test func describeFromATerminalIsClaudesAndWaitsForApproval() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags")

    _ = try describe(sbd, "Flags", "Ship the cache.")

    let after = try listed(sbd, g.id)
    #expect(after.description == "Ship the cache.")
    #expect(after.descriptionBy == .claude)
    #expect(try sbd.descriptionApproved(g.id) == false)
  }

  @Test func addWithADescriptionFromATerminalIsClaudesAndWaitsForApproval() throws {
    let sbd = try Instance(besideApp: true)

    let g = try add(sbd, "Flags", description: "Ship the cache.")

    #expect(try listed(sbd, g.id).descriptionBy == .claude)
    #expect(try sbd.descriptionApproved(g.id) == false)
  }

  /// sbd decides from the client, not from `by`. A raw `by: you` from a client that is not the app is Claude's too.
  @Test(arguments: ["group-add", "group-describe"])
  func aRawWriteByYouFromAClientThatIsNotTheAppIsClaudesAndWaits(op: String) throws {
    let sbd = try Instance(besideApp: true)
    if op == "group-describe" { _ = try add(sbd, "Flags") }
    let args: [String: JSON] =
      op == "group-add"
      ? ["name": "Flags", "description": "Ship the cache.", "by": "you"]
      : ["group": "Flags", "text": "Ship the cache.", "by": "you"]

    let g = try sbd.client.call(op, args, as: GroupSummary.self)

    #expect(try listed(sbd, g.id).descriptionBy == .claude)
    #expect(try sbd.descriptionApproved(g.id) == false)
  }

  /// sbd never reads an approval from the request, so keys that name one change nothing.
  @Test(arguments: ["group-add", "group-describe"])
  func aRawWriteThatClaimsAnApprovalStillWaits(op: String) throws {
    let sbd = try Instance(besideApp: true)
    if op == "group-describe" { _ = try add(sbd, "Flags") }
    let claims: [String: JSON] = ["descriptionApproved": true, "approved": true, "fromApp": true, "by": "you"]
    var args: [String: JSON] =
      op == "group-add"
      ? ["name": "Flags", "description": "Ship the cache."] : ["group": "Flags", "text": "Ship the cache."]
    args.merge(claims) { $1 }

    let g = try sbd.client.call(op, args, as: GroupSummary.self)

    #expect(try sbd.descriptionApproved(g.id) == false)
  }

  /// An app older than the Approve button sends `group-describe` without `by`. From any client that is not the app,
  /// that waits.
  @Test func aRawDescribeWithoutByFromAClientThatIsNotTheAppWaitsForApproval() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags")

    _ = try sbd.client.call("group-describe", ["group": "Flags", "text": "Ship the cache."])

    #expect(try sbd.descriptionApproved(g.id) == false)
  }

  /// The approval belongs to the text that the user saw. Any write from outside the app makes it wait again, even
  /// one of the same text.
  @Test(arguments: ["New text.", "The user's text."])
  func aTerminalDescribeAfterAnApprovalWaitsAgain(text: String) throws {
    let sbd = try Instance(besideApp: true)
    let g = try sbd.appAddGroup("Flags", description: "The user's text.")
    try #require(try sbd.descriptionApproved(g.id) == true)

    _ = try describe(sbd, "Flags", text)

    #expect(try sbd.descriptionApproved(g.id) == false)
  }

  @Test func aClaudeDescribeAfterAnApprovalIsClaudesAndUntrusted() throws {
    let sbd = try Instance(besideApp: true)
    let g = try sbd.appAddGroup("Flags", description: "The user's text.")

    _ = try describe(sbd, "Flags", "Claude's text.", env: try claude(sbd))

    let after = try listed(sbd, g.id)
    #expect(after.descriptionBy == .claude)
    #expect(try sbd.descriptionApproved(g.id) != true)
  }

  // MARK: Writes from the app are approved

  @Test func anAddWithADescriptionFromTheAppIsApproved() throws {
    let sbd = try Instance(besideApp: true)

    let g = try sbd.appAddGroup("Flags", description: "Ship the cache.")

    #expect(try sbd.descriptionApproved(g.id) == true)
    #expect(try listed(sbd, g.id).descriptionBy == .you)
  }

  @Test func aDescribeFromTheAppIsApproved() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags")

    try sbd.appDescribe(g.id, "Ship the cache.")

    #expect(try sbd.descriptionApproved(g.id) == true)
  }

  /// The app's Approve sends the text that it shows, and sbd makes that text the user's and approved. A terminal's
  /// write and a session's write are both Claude's.
  @Test(arguments: [false, true])
  func theAppsApproveOfAWaitingDescriptionApprovesIt(fromSession: Bool) throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags", description: "Ship the cache.", env: fromSession ? try claude(sbd) : [:])
    try #require(try sbd.descriptionApproved(g.id) != true)

    try sbd.appApproveDescription(g.id, "Ship the cache.")

    let after = try listed(sbd, g.id)
    #expect(after.description == "Ship the cache.")
    #expect(after.descriptionBy == .you)
    #expect(try sbd.descriptionApproved(g.id) == true)
  }

  /// A store that an older sbd wrote can hold a user's description that waits. The app's Approve approves it.
  @Test func theAppsApproveOfAUsersWaitingDescriptionApprovesIt() throws {
    let sbd = try Instance(besideApp: true)
    let g = try waitingUserDescription(sbd, "Flags", "Ship the cache.")

    try sbd.appApproveDescription(g.id, "Ship the cache.")

    #expect(try listed(sbd, g.id).descriptionBy == .you)
    #expect(try sbd.descriptionApproved(g.id) == true)
  }

  /// A client that is not the app can't approve, whoever wrote the description. The description keeps its author and
  /// still waits. `AppCallerTests` covers an app that runs inside a session.
  @Test(arguments: [false, true])
  func anApproveFromAClientThatIsNotTheAppIsRefused(fromSession: Bool) throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags", description: "Ship the cache.", env: fromSession ? try claude(sbd) : [:])
    let before = try listed(sbd, g.id).descriptionBy

    let message = failure(sbd, "group-describe-approve", ["group": .string(g.id), "text": "Ship the cache."])

    #expect(message.contains(Instance.appOnlyRefusal), "\(message)")
    #expect(try listed(sbd, g.id).descriptionBy == before)
    #expect(try sbd.descriptionApproved(g.id) != true)
  }

  /// A write from elsewhere can replace the description after the app showed it. The approve names the old text, so
  /// sbd refuses it and keeps the newer text waiting.
  @Test func anApproveOfTextThatChangedSinceTheAppShowedItIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags", description: "Ship Friday.")
    _ = try describe(sbd, "Flags", "Ship Monday.")

    let message = try sbd.appFailure("group-describe-approve", ["group": .string(g.id), "text": "Ship Friday."])

    #expect(message != "no error")
    #expect(!message.contains(Instance.appOnlyRefusal), "\(message)")
    #expect(try listed(sbd, g.id).description == "Ship Monday.")
    #expect(try sbd.descriptionApproved(g.id) == false)
  }

  /// An approve names the project by the id that the app showed. A name could find another project.
  @Test func anApproveThatNamesTheProjectByNameIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags", description: "Ship the cache.")

    let message = try sbd.appFailure("group-describe-approve", ["group": "Flags", "text": "Ship the cache."])

    #expect(message != "no error")
    #expect(try sbd.descriptionApproved(g.id) == false)
  }

  /// Swift's `==` finds the two spellings of "café" equal, but a URL built from each names a different page. The
  /// user saw one spelling, so an approve of the other is refused. Foundation's `Process` decomposes the arguments
  /// of a command, so the composed text goes over the socket and the approve sends the decomposed one.
  @Test func anApproveOfTextThatDiffersOnlyInItsBytesIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags")
    _ = try sbd.client.call("group-describe", ["group": .string(g.id), "text": "Read https://docs.example/caf\u{E9}"])

    let message = try sbd.appFailure(
      "group-describe-approve", ["group": .string(g.id), "text": "Read https://docs.example/cafe\u{301}"])

    #expect(message != "no error")
    #expect(try sbd.descriptionApproved(g.id) == false)
  }

  @Test func anApproveWithoutADescriptionIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags")

    let message = try sbd.appFailure("group-describe-approve", ["group": .string(g.id), "text": "Ship the cache."])

    #expect(message != "no error")
    #expect(try listed(sbd, g.id).description == nil)
  }

  // MARK: Clears

  /// A clear removes the text and its approval state, from the app, a terminal, or inside Claude.
  enum Clearer: String, CaseIterable, CustomTestStringConvertible {
    case app, terminal, claude
    var testDescription: String { rawValue }
  }

  @Test(arguments: Clearer.allCases)
  func aClearIsAllowedFromAnywhereAndLeavesNoApprovalState(_ clearer: Clearer) throws {
    let sbd = try Instance(besideApp: true)
    let g = try sbd.appAddGroup("Flags", description: "The user's text.")

    switch clearer {
    case .app: try sbd.appCall("group-describe", ["group": .string(g.id), "clear": true])
    case .terminal: _ = try clear(sbd, "Flags")
    case .claude: _ = try clear(sbd, "Flags", env: try claude(sbd))
    }

    let after = try #require(try sbd.groupEntry(g.id))
    #expect(after["description"] == nil, "\(after)")
    #expect(after["descriptionApproved"] == nil, "\(after)")
  }

  // MARK: What sb says

  /// A terminal's description is Claude's, so `sb` marks it as Claude's and not as the user's text that waits.
  @Test func describeFromATerminalMarksTheDescriptionAsClaudes() throws {
    let sbd = try Instance(besideApp: true)
    _ = try add(sbd, "Flags")

    let text = try sbd.sb("group", "describe", "Flags", "Ship the cache.")

    #expect(text.contains(Self.claudeMarker), "\(text)")
    #expect(!text.contains(Self.waitsMark), "\(text)")
  }

  @Test func addWithADescriptionFromATerminalMarksTheDescriptionAsClaudes() throws {
    let sbd = try Instance(besideApp: true)

    let text = try sbd.sb("group", "add", "Flags", "--description", "Ship the cache.")

    #expect(text.contains(Self.claudeMarker), "\(text)")
    #expect(!text.contains(Self.waitsMark), "\(text)")
  }

  @Test func lsMarksAUsersDescriptionThatWaitsForApproval() throws {
    let sbd = try Instance(besideApp: true)
    _ = try waitingUserDescription(sbd, "Flags", "Ship the cache.")

    let text = try sbd.sb("group", "ls")

    let line = try #require(text.split(separator: "\n").first { $0.contains("Ship the cache.") })
    #expect(line.contains(Self.waitsMark), "\(text)")
  }

  @Test func showMarksAUsersDescriptionThatWaitsForApproval() throws {
    let sbd = try Instance(besideApp: true)
    _ = try waitingUserDescription(sbd, "Flags", "Ship the cache.")

    let text = try sbd.sb("group", "show", "Flags")

    let line = try #require(text.split(separator: "\n").first { $0.contains("Ship the cache.") })
    #expect(line.contains(Self.waitsMark), "\(text)")
  }

  @Test func lsDoesNotMarkAnApprovedDescription() throws {
    let sbd = try Instance(besideApp: true)
    try sbd.appAddGroup("Flags", description: "Ship the cache.")

    let text = try sbd.sb("group", "ls")

    #expect(text.contains("Ship the cache."), "\(text)")
    #expect(!text.contains(Self.waitsMark), "\(text)")
  }

  /// `GroupSummary` carries the state, so `sb project show --json` and the MCP tool `list_projects` show it.
  @Test func showJSONAndListProjectsCarryAWaitingDescription() throws {
    let sbd = try Instance(besideApp: true)
    let g = try add(sbd, "Flags", description: "Ship the cache.")
    let mcp = try MCPClient(sbd)

    let shown = try #require(JSON.parse(try sbd.sb("group", "show", "--json", "Flags")))
    let listed = try mcp.call("list_projects").json?["groups"]?.array?.first { $0["id"]?.string == g.id }

    #expect(shown["descriptionApproved"]?.bool == false, "\(shown)")
    #expect(listed?["descriptionApproved"]?.bool == false, "\(String(describing: listed))")
  }

  // MARK: Restart and stored data

  @Test func theApprovalStateSurvivesARestartOfSbd() throws {
    let sbd = try Instance(besideApp: true)
    let waiting = try add(sbd, "Flags", description: "Ship the cache.")
    let approved = try sbd.appAddGroup("Billing", description: "Retry payments.")

    sbd.stopSbd()
    try sbd.startSbd()

    #expect(try sbd.descriptionApproved(waiting.id) == false)
    #expect(try sbd.descriptionApproved(approved.id) == true)
  }

  /// Decision 4: a description that an older sbd stored has no `descriptionApproved` and keeps its trust, so it
  /// still reaches a work session's prompt.
  @Test func aDescriptionStoredBeforeApprovalsReachesAWorkSessionsPrompt() throws {
    let sbd = try Instance()
    let g = try add(sbd, "Flags", description: "Ship the flag cache.")
    try sbd.rewriteProject(
      g.id, json: "json_remove(json_set(json, '$.descriptionBy', 'you'), '$.descriptionApproved')")
    try #require(try sbd.descriptionApproved(g.id) == nil)

    let s = try member(sbd, g)

    let text = try GroupContextPromptTests().appended(sbd, s.id)
    #expect(text.contains("> Ship the flag cache."), "\(text)")
  }

  // MARK: Merges

  /// The survivor has no description, so it takes the absorbed one, and its approval state with it.
  @Test(arguments: [false, true])
  func aMergeThatTakesTheAbsorbedDescriptionKeepsItsApprovalState(approved: Bool) throws {
    let l = try shared.linkedGroups(besideApp: true)
    if approved {
      try l.sbd.appDescribe(l.docs.id, "Write the docs.")
    } else {
      _ = try describe(l.sbd, "Docs", "Write the docs.")
    }

    _ = try shared.accept(l.sbd, shared.mergeId(l.flags, l.docs))

    let survivor = try listed(l.sbd, l.flags.id)
    #expect(survivor.description == "Write the docs.")
    #expect(try l.sbd.descriptionApproved(l.flags.id) == approved)
  }

  @Test(arguments: [false, true])
  func aMergeKeepsTheSurvivorsApprovalState(approved: Bool) throws {
    let l = try shared.linkedGroups(besideApp: true)
    if approved {
      try l.sbd.appDescribe(l.flags.id, "Ship the cache.")
      _ = try describe(l.sbd, "Docs", "Write the docs.")
    } else {
      _ = try describe(l.sbd, "Flags", "Ship the cache.")
      try l.sbd.appDescribe(l.docs.id, "Write the docs.")
    }

    _ = try shared.accept(l.sbd, shared.mergeId(l.flags, l.docs))

    #expect(try listed(l.sbd, l.flags.id).description == "Ship the cache.")
    #expect(try l.sbd.descriptionApproved(l.flags.id) == approved)
  }
}
