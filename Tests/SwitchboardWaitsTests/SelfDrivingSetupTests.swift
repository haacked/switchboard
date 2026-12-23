import Foundation
import Testing

@testable import SwitchboardCore

/// The four scopes that self-driving needs, in the order that `PostHogScopes.required` lists them.
private let four = ["inbox:write", "task:write", "project:read", "organization_member:read"]

private let orgA = "0190f3a2-6b1c-7d4e-8f00-1a2b3c4d5e6f"
private let orgB = "0190f3a2-6b1c-7d4e-8f00-00000000000b"
private let orgC = "0190f3a2-6b1c-7d4e-8f00-00000000000c"

private let ada = "0193aaaa-0000-7000-8000-000000000001"
private let grace = "0193aaaa-0000-7000-8000-000000000002"
private let gone = "0193aaaa-0000-7000-8000-0000000000ff"

/// PostHog's REST 403 for a key that lacks a scope, as `posthog/permissions.py` words it.
private let scopeBody =
  #"{"type":"authentication_error","code":"permission_denied","detail":"API key missing required scope 'project:read'","attr":null}"#

private func member(_ uuid: String, _ name: String, _ email: String, owner: Bool = false) -> PostHogMember {
  PostHogMember(uuid: uuid, name: name, email: email, isKeyOwner: owner)
}

// MARK: - Risk 1: scope coverage

/// Risk 1: `missing` calls a required scope missing exactly when PostHog's `*` rule, its write-covers-read rule, and
/// `LEGACY_SCOPE_FALLBACKS` (a held `task:<a>` covers `inbox:<a>`) would all refuse it.
@Suite struct PostHogScopesTests {
  @Test func theRequiredScopesAreTheFourThatSelfDrivingCalls() {
    #expect(PostHogScopes.required == four)
  }

  @Test(
    arguments: [
      // (held, missing)
      (["*"], []),
      (four, []),
      (four.reversed(), []),
      (["*", "inbox:read"], []),
      ([], four),
      // inbox:read without inbox:write, and nothing that covers task:write.
      (["inbox:read", "project:read", "organization_member:read"], ["inbox:write", "task:write"]),
      // A held task:write covers inbox:write through the legacy fallback.
      (["task:write", "project:read", "organization_member:read"], []),
      // task:read covers only inbox:read, which isn't required.
      (["task:read", "project:read", "organization_member:read"], ["inbox:write", "task:write"]),
      (["inbox:read", "task:read", "project:read", "organization_member:read"], ["inbox:write", "task:write"]),
      // The fallback runs one way: inbox:write never covers task:write.
      (["inbox:write", "project:read", "organization_member:read"], ["task:write"]),
      (["inbox:write", "task:write", "project:write", "organization_member:read"], []),
      (["inbox:write", "task:write", "project:read", "organization_member:write"], []),
      // organization:write is another object, so it doesn't cover organization_member:read.
      (["inbox:write", "task:write", "project:read", "organization:write"], ["organization_member:read"]),
      (["inbox:write", "task:write", "project:read", "organization:read"], ["organization_member:read"]),
      // Unknown strings cover nothing.
      (["inbox", "write", "foo:bar", "inbox:admin", "inbox:*", "*:*", "project", ""], four),
      // Duplicates.
      (["inbox:write", "inbox:write", "task:write", "task:write", "project:read", "organization_member:read"], []),
      (["project:read", "project:read"], ["inbox:write", "task:write", "organization_member:read"]),
      // PostHog's scopes are lowercase and exact, so case and whitespace make a scope unknown.
      (["Inbox:Write", "TASK:WRITE", "Project:Read", "Organization_Member:Read"], four),
      ([" inbox:write", "task:write ", "project:read\n", "\torganization_member:read"], four),
      (["Inbox:write", "task:write", "project:read", "organization_member:read"], []),
      (["Inbox:write", "Task:write", "project:read", "organization_member:read"], ["inbox:write", "task:write"]),
      // A scope that only starts like a required one.
      (["inbox:writer", "task:write_all", "project:readonly", "organization_member:read:x"], four),
    ] as [([String], [String])])
  func missingNamesExactlyTheScopesPostHogWouldRefuse(_ held: [String], _ missing: [String]) {
    #expect(PostHogScopes.missing(held: held, required: PostHogScopes.required) == missing, "\(held)")
  }

  /// The write-covers-read rule and the fallback, each alone, against one required scope.
  @Test(
    arguments: [
      (["task:read"], "inbox:read", true),
      (["task:write"], "inbox:read", true),
      (["inbox:write"], "inbox:read", true),
      (["task:read"], "inbox:write", false),
      (["inbox:read"], "inbox:write", false),
      (["project:read"], "project:write", false),
      (["inbox:read"], "task:read", false),
      (["*"], "project:write", true),
    ] as [([String], String, Bool)])
  func oneRuleCoversOneScope(_ held: [String], _ required: String, _ covered: Bool) {
    #expect(PostHogScopes.missing(held: held, required: [required]).isEmpty == covered, "\(held) \(required)")
  }

  @Test func missingScopesComeInTheRequiredOrderWhateverTheHeldOrder() {
    let required = ["organization_member:read", "project:read", "inbox:write"]

    #expect(PostHogScopes.missing(held: ["task:read"], required: required) == required)
  }

  @Test func eachRequiredScopeHasTheLabelThatPostHogsKeyPageShows() {
    #expect(
      PostHogScopes.required.map(PostHogScopes.label) == [
        "Inbox: Write", "Task: Write", "Project: Read", "Organization member: Read",
      ])
  }

  /// The hint that `sb` and the pane show derives from the one list, so it can't name a scope that sbd doesn't check.
  @Test func keyScopesNamesEveryRequiredScopesLabel() {
    for scope in PostHogScopes.required {
      #expect(SelfDriving.keyScopes.contains(PostHogScopes.label(scope)), "\(scope)")
    }
  }
}

// MARK: - The REST classifier

@Suite struct PostHogRESTClassifyTests {
  @Test func aRealScope403IsAScopeErrorWithThatScope() {
    let error = PostHogREST.classify(status: 403, body: scopeBody, host: "us.posthog.com")

    #expect(error.code == .scope)
    #expect(error.scopes == ["project:read"])
  }

  @Test(arguments: PostHogScopes.required)
  func aScope403NamesWhicheverScopeItQuotes(_ scope: String) {
    let body = #"{"detail":"API key missing required scope '\#(scope)'"}"#

    #expect(PostHogREST.classify(status: 403, body: body, host: "us.posthog.com").scopes == [scope])
  }

  @Test(arguments: ["us.posthog.com", "eu.posthog.com", "127.0.0.1"])
  func a401IsRefusedAndNamesTheHost(_ host: String) {
    let error = PostHogREST.classify(
      status: 401, body: #"{"type":"authentication_error","detail":"Invalid personal API key."}"#, host: host)

    #expect(error.code == .refused)
    #expect(error.message.contains(host))
  }

  @Test func a401WithAScopeDetailIsStillRefused() {
    #expect(PostHogREST.classify(status: 401, body: scopeBody, host: "us.posthog.com").code == .refused)
  }

  @Test(arguments: [
    #"{"detail":"This action requires 2FA."}"#,
    #"{"detail":"IP address not allowed."}"#,
    #"{"detail":"You do not have permission to perform this action."}"#,
  ])
  func a403WithAnotherDetailIsRefusedWithThatDetail(_ body: String) throws {
    let detail = try #require(JSON.parse(body)?["detail"]?.string)

    let error = PostHogREST.classify(status: 403, body: body, host: "us.posthog.com")

    #expect(error.code == .refused)
    #expect(error.message.contains(detail))
    #expect(error.scopes.isEmpty)
  }

  /// A body that only looks like PostHog's scope text names no scope.
  @Test(arguments: [
    "<html>Forbidden</html>", "", #"{"detail":null}"#, #"{"detail":"missing required scope"}"#,
    #"{"detail":"API key missing required scope ''"}"#,
  ])
  func a403WithoutTheScopeTextIsRefused(_ body: String) {
    let error = PostHogREST.classify(status: 403, body: body, host: "us.posthog.com")

    #expect(error.code == .refused)
    #expect(error.scopes.isEmpty)
  }

  /// The MCP server's scope text is not the REST text. `PostHogMCP.classify` reads that one.
  @Test func theMCPScopeTextIsNotReadAsAScopeList() {
    let body = #"{"detail":"this MCP connection is missing the required scope(s): inbox:read, task:write."}"#

    #expect(PostHogREST.classify(status: 403, body: body, host: "us.posthog.com").code == .refused)
  }

  @Test(arguments: [500, 502, 404, 400, 429, 302])
  func anyOtherStatusIsOtherWithTheStatus(_ status: Int) {
    let error = PostHogREST.classify(status: status, body: "Internal Server Error", host: "us.posthog.com")

    #expect(error.code == .other)
    #expect(error.message.contains("\(status)"))
  }

  @Test func anOtherErrorKeepsOnlyAnExcerptOfALongBody() {
    let error = PostHogREST.classify(
      status: 500, body: String(repeating: "x", count: 5000), host: "us.posthog.com")

    #expect(error.message.count < 600)
  }
}

// MARK: - Parsers

@Suite struct PostHogRESTParseTests {
  static let current: JSON = [
    "id": "0193bbbb-0000-7000-8000-000000000001", "label": "Switchboard \"laptop\" ✓", "mask_value": "phx_...abcd",
    "scopes": ["inbox:write", "task:write", "project:read", "organization_member:read"],
    "scoped_teams": [2, 7], "scoped_organizations": .array([.string(orgA)]), "user_distinct_id": "ada-distinct",
    "current_organization_id": .string(orgA), "current_team_id": 2, "created_at": "2026-12-01T10:00:00Z",
    "last_used_at": .null,
  ]

  @Test func theCurrentKeyReadsEveryFieldThatSetupUses() {
    let key = PostHogKeyFacts(posthog: Self.current)

    #expect(key.label == "Switchboard \"laptop\" ✓")
    #expect(key.scopes == four)
    #expect(key.scopedTeams == [2, 7])
    #expect(key.scopedOrganizations == [orgA])
    #expect(key.userDistinctId == "ada-distinct")
    #expect(key.currentOrganizationId == orgA)
  }

  /// PostHog's model allows null for the scoped lists and the current organization.
  @Test func nullScopedListsAndANullOrganizationAreEmptyAndNil() throws {
    var fields = try #require(Self.current.object)
    fields["scoped_teams"] = .null
    fields["scoped_organizations"] = .null
    fields["current_organization_id"] = .null
    fields["label"] = .null

    let key = PostHogKeyFacts(posthog: .object(fields))

    #expect(key.scopedTeams.isEmpty)
    #expect(key.scopedOrganizations.isEmpty)
    #expect(key.currentOrganizationId == nil)
    #expect(key.label == nil)
  }

  /// An answer that isn't an object reads as a key with no scopes, so setup names all four as missing.
  @Test(arguments: [JSON.string("nope"), .array([]), .number(1), .null])
  func aCurrentKeyAnswerThatIsNotAnObjectHoldsNoScope(_ value: JSON) {
    #expect(PostHogScopes.missing(held: PostHogKeyFacts(posthog: value).scopes) == four)
  }

  static let projectRows: JSON = [
    ["id": 2, "name": "Default project", "organization": .string(orgA)],
    ["id": 7, "name": "Flags \"beta\" \\ ✓", "organization": .string(orgA)],
  ]

  static func projects(_ value: JSON) throws -> (rows: [PostHogProject], more: Bool) {
    let page = try PostHogREST.page(value)
    return (page.rows.compactMap(PostHogREST.project), page.more)
  }

  static func members(_ value: JSON, owner: String?) throws -> (rows: [PostHogMember], more: Bool) {
    let page = try PostHogREST.page(value)
    return (page.rows.compactMap { PostHogREST.member($0, owner: owner) }, page.more)
  }

  @Test func aBareArrayOfProjectsListsEveryRowAndHasNoMore() throws {
    let page = try Self.projects(Self.projectRows)

    #expect(page.rows.map(\.id) == [2, 7])
    #expect(page.rows.map(\.name) == ["Default project", "Flags \"beta\" \\ ✓"])
    #expect(!page.more)
  }

  @Test func aPaginatedObjectAndABareArrayOfTheSameRowsParseAlike() throws {
    let paged: JSON = ["count": 2, "next": .null, "previous": .null, "results": Self.projectRows]

    #expect(try Self.projects(paged).rows == Self.projects(Self.projectRows).rows)
  }

  @Test func aSetNextMeansMore() throws {
    let paged: JSON = ["next": "https://us.posthog.com/api/x/?limit=200&offset=200", "results": Self.projectRows]

    #expect(try Self.projects(paged).more)
  }

  @Test(arguments: [JSON.string("not a list"), .number(3), .object(["detail": "Not found."]), .null])
  func aProjectsAnswerThatIsNeitherFormThrows(_ value: JSON) {
    #expect(throws: (any Error).self) { _ = try Self.projects(value) }
  }

  static func memberRow(_ uuid: String, first: String, last: String, email: String, distinct: String) -> JSON {
    [
      "id": "0193cccc-0000-7000-8000-000000000001", "level": 1, "joined_at": "2026-01-01T00:00:00Z",
      "user": [
        "uuid": .string(uuid), "distinct_id": .string(distinct), "first_name": .string(first),
        "last_name": .string(last), "email": .string(email),
      ],
    ]
  }

  @Test func aMemberReadsItsUserAndMarksTheKeyOwner() throws {
    let rows: JSON = [
      Self.memberRow(ada, first: "Ada", last: "Lovelace", email: "ada@example.com", distinct: "ada-distinct"),
      Self.memberRow(grace, first: "Grace", last: "Hopper", email: "grace@example.com", distinct: "grace-distinct"),
    ]

    let page = try Self.members(["next": .null, "results": rows], owner: "ada-distinct")

    let byUUID = Dictionary(uniqueKeysWithValues: page.rows.map { ($0.uuid, $0) })
    #expect(byUUID[ada]?.name == "Ada Lovelace")
    #expect(byUUID[ada]?.email == "ada@example.com")
    #expect(byUUID[ada]?.isKeyOwner == true)
    #expect(byUUID[grace]?.isKeyOwner == false)
    #expect(!page.more)
  }

  @Test func noMemberIsTheKeyOwnerWhenTheKeyNamesNoDistinctId() throws {
    let rows: JSON = [Self.memberRow(ada, first: "Ada", last: "", email: "ada@example.com", distinct: "ada-distinct")]

    let page = try Self.members(["results": rows], owner: nil)

    #expect(page.rows.allSatisfy { !$0.isKeyOwner })
  }

  @Test func aMemberWithOnlyAFirstNameHasNoTrailingSpace() throws {
    let rows: JSON = [Self.memberRow(ada, first: "Ada", last: "", email: "ada@example.com", distinct: "d")]

    #expect(try Self.members(["results": rows], owner: nil).rows.first?.name == "Ada")
  }
}

// MARK: - The organization rule

/// The organization is the key's only scoped organization, else the current one when the key reaches it, else none.
@Suite struct PostHogOrganizationRuleTests {
  @Test(
    arguments: [
      ([orgA], orgA as String?, orgA as String?),
      ([orgA], orgB, orgA),
      ([orgA], nil, orgA),
      ([], orgA, orgA),
      ([], nil, nil),
      ([orgA, orgB], orgA, orgA),
      ([orgA, orgB], orgB, orgB),
      ([orgA, orgB], orgC, nil),
      ([orgA, orgB], nil, nil),
    ] as [([String], String?, String?)])
  func theOrganizationFollowsTheScopedListThenTheCurrentOne(
    _ scoped: [String], _ current: String?, _ expected: String?
  ) {
    let facts = PostHogKeyFacts(scopes: [], scopedOrganizations: scoped, currentOrganizationId: current)

    #expect(facts.organization == expected)
  }
}

// MARK: - Key format

/// A pasted key must be 8 to 200 characters from [A-Za-z0-9_-] after its trim, before any request or write.
@Suite struct PostHogKeyFormatTests {
  @Test(arguments: [
    "phx_abcd", String(repeating: "a", count: 200), "phx_" + String(repeating: "Z9", count: 20), "phx-abc_DEF-123",
  ])
  func aKeyOfAllowedCharactersAndLengthIsWellFormed(_ key: String) {
    #expect(SelfDriving.isKeyShaped(key))
  }

  /// A length counts after the trim. A character outside the set would let a pasted line add a second command to
  /// `security -i`.
  @Test(arguments: [
    "", "   ", "\n", "phx_abc", String(repeating: "a", count: 201), "  " + String(repeating: "a", count: 7) + "  ",
    "phx_abc def", "phx_abc\"def", "phx_abc'def", "phx_abc\ndef", "phx_abc\rdef", "phx_abc\tdef", "phx_abc;def",
    "phx_abc$def", "phx_abc\\def", "phx_abc/def", "phx_abc.def", "phx_abc\u{0}def",
    "phx_abcdefgh\ndelete-generic-password -s switchboard-posthog", "phx_abcdefgh -w other",
    "phx_écrire12", "ｐｈｘ＿ａｂｃｄｅ", "phx_١٢٣٤٥٦٧٨", "phx_abcdefg\u{200B}",
  ])
  func anythingElseIsRefused(_ text: String) {
    #expect(!SelfDriving.isKeyShaped(text), "\(text.debugDescription)")
  }
}

// MARK: - Risk 5: the reviewer merge

/// Risk 5: the rows hold every stored reviewer, whatever PostHog lists, and every member.
@Suite struct SelfDrivingReviewerRowsTests {
  let members = [
    member(ada, "Ada Lovelace", "ada@example.com", owner: true), member(grace, "Grace Hopper", "g@example.com"),
  ]

  @Test func aStoredReviewerThatIsAMemberIsOneKnownRow() {
    let rows = SelfDrivingSetup.reviewerRows(stored: [grace], members: members)

    #expect(rows.filter { $0.uuid == grace }.count == 1)
    #expect(rows.first { $0.uuid == grace }?.unknown == false)
    #expect(rows.first { $0.uuid == grace }?.name == "Grace Hopper")
  }

  @Test func aStoredReviewerMissingFromTheMembersIsAnUnknownRow() {
    let rows = SelfDrivingSetup.reviewerRows(stored: [gone, grace], members: members)

    #expect(rows.first { $0.uuid == gone }?.unknown == true)
    #expect(Set(rows.map(\.uuid)) == [gone, ada, grace])
  }

  @Test func everyMemberIsARowAndNoneIsUnknown() {
    let rows = SelfDrivingSetup.reviewerRows(stored: [], members: members)

    #expect(Set(rows.map(\.uuid)) == [ada, grace])
    #expect(rows.allSatisfy { !$0.unknown })
  }

  /// `membersLimited`, `membersError`, and an empty list all reach the merge as few or no members.
  @Test(arguments: [[PostHogMember](), [member(ada, "Ada Lovelace", "ada@example.com", owner: true)]])
  func withFewOrNoMembersEveryStoredReviewerStaysARow(_ members: [PostHogMember]) {
    let stored = [grace, gone]

    let rows = SelfDrivingSetup.reviewerRows(stored: stored, members: members)

    for uuid in stored {
      #expect(rows.filter { $0.uuid == uuid }.count == 1, "\(uuid)")
      #expect(rows.first { $0.uuid == uuid }?.unknown == true)
    }
  }

  /// PostHog sends lowercase UUIDs. A reviewer stored in capitals matches its member and keeps its stored spelling.
  @Test func aStoredReviewerInOtherCaseMatchesItsMemberAndKeepsItsSpelling() {
    let stored = grace.uppercased()

    let rows = SelfDrivingSetup.reviewerRows(stored: [stored], members: members)

    #expect(rows.filter { $0.uuid.lowercased() == grace }.count == 1)
    #expect(rows.contains { $0.uuid == stored && !$0.unknown })
  }

  @Test func theKeyOwnerStaysMarked() {
    let rows = SelfDrivingSetup.reviewerRows(stored: [], members: members)

    #expect(rows.first { $0.uuid == ada }?.isKeyOwner == true)
  }
}

// MARK: - Wire shapes

@Suite struct SelfDrivingSetupWireTests {
  static let json: JSON = [
    "keyError": ["code": "scope", "message": "The key lacks Project: Read", "scopes": ["project:read"]],
    "keyLabel": "Switchboard", "organizationId": .string(orgA),
    "projects": [["id": 2, "name": "Default project"], ["id": 7, "name": "Flags \"beta\""]],
    "projectsError": "PostHog said no",
    "members": [["uuid": .string(ada), "name": "Ada", "email": "a@example.com", "isKeyOwner": true]],
    "membersError": .null, "membersLimited": true,
  ]

  @Test func aSetupDecodesFromItsFieldNamesAndRoundTrips() throws {
    let setup = try JSONCoding.convert(Self.json, to: SelfDrivingSetup.self)
    let again = try JSONCoding.decode(SelfDrivingSetup.self, from: try JSONCoding.encode(setup))

    #expect(setup.keyError?.code == .scope)
    #expect(setup.missingScopes == ["project:read"])
    #expect(setup.keyLabel == "Switchboard")
    #expect(setup.organizationId == orgA)
    #expect(setup.projects.map(\.id) == [2, 7])
    #expect(setup.projectsError == "PostHog said no")
    #expect(setup.members.map(\.isKeyOwner) == [true])
    #expect(setup.membersLimited)
    #expect(again == setup)
  }

  @Test(arguments: [SelfDrivingError.Code.noKey, .refused, .scope, .other])
  func everyKeyErrorCodeRoundTrips(_ code: SelfDrivingError.Code) throws {
    let setup = SelfDrivingSetup(keyError: SelfDrivingError(code: code, message: "no"))

    #expect(try JSONCoding.decode(SelfDrivingSetup.self, from: try JSONCoding.encode(setup)).keyError?.code == code)
  }

  /// Only a `scope` error names missing scopes.
  @Test func onlyAScopeErrorHasMissingScopes() {
    let refused = SelfDrivingSetup(keyError: SelfDrivingError(code: .refused, message: "no", scopes: ["project:read"]))

    #expect(refused.missingScopes.isEmpty)
    #expect(SelfDrivingSetup().missingScopes.isEmpty)
  }

  @Test(arguments: [true, false])
  func aKeyResultCarriesSavedAndTheSetup(_ saved: Bool) throws {
    let json: JSON = ["saved": .bool(saved), "setup": Self.json]

    let result = try JSONCoding.convert(json, to: SelfDrivingKeyResult.self)

    #expect(result.saved == saved)
    #expect(result.setup.keyError?.code == .scope)
  }

  /// The encoded setup names only these fields, so no field can carry the key.
  @Test func theSetupEncodesOnlyItsFields() throws {
    let setup = try JSONCoding.convert(Self.json, to: SelfDrivingSetup.self)

    let json = try #require(JSON.parse(try JSONCoding.encode(setup))?.object)

    #expect(
      Set(json.keys).isSubset(of: [
        "keyError", "keyLabel", "organizationId", "projects", "projectsError", "members", "membersError",
        "membersLimited",
      ]))
    let keyError = try #require(json["keyError"]?.object)
    #expect(Set(keyError.keys).isSubset(of: ["code", "message", "scopes"]))
  }
}

// MARK: - Links and hints

@Suite struct SelfDrivingSetupHintTests {
  @Test(arguments: ["https://us.posthog.com", "https://eu.posthog.com", "http://127.0.0.1:8010"])
  func theKeyLinkOpensTheKeyPageWithTheAgentCLIPreset(_ appURL: String) {
    #expect(SelfDriving.keyURL(appURL: appURL) == "\(appURL)/settings/user-api-keys?preset=agent_cli")
  }

  @Test func theOffHintPointsAtSettingsAndAtSetupAndNamesAUserUUID() {
    #expect(SelfDriving.offHint.contains("Settings ▸ Self-driving"))
    #expect(SelfDriving.offHint.contains("sb self-driving setup"))
    #expect(SelfDriving.offHint.contains("<user UUID>"))
    #expect(!SelfDriving.offHint.contains("team"))
  }
}
