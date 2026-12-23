import Foundation
import Testing

@testable import SwitchboardCore

private func config(_ text: String) throws -> Config { try JSONCoding.decode(Config.self, from: text) }

/// The PostHog replies under Fixtures/selfdriving. They follow posthog's products/signals/mcp/tools.yaml and the
/// report serializers in products/signals/backend/serializers.py.
enum SelfDrivingFixtures {
  static let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(
    "Fixtures/selfdriving")

  static func text(_ name: String) throws -> String {
    try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
  }

  static func json(_ name: String) throws -> JSON { try #require(JSON.parse(try text(name))) }

  static let appURL = "https://us.posthog.com"
  static let projectId = 2

  static func reports(_ value: JSON) throws -> [InboxReport] {
    try InboxReport.list(from: value, appURL: appURL, projectId: projectId)
  }

  static func detail(_ value: JSON) throws -> InboxReportDetail {
    try InboxReportDetail.parse(value, appURL: appURL, projectId: projectId)
  }
}

/// A list row with only the fields that the sort reads.
private func row(_ id: String, priority: String? = nil, createdAt: String = "2026-11-01T00:00:00Z") -> JSON {
  var fields: [String: JSON] = ["id": .string(id), "title": "t", "created_at": .string(createdAt)]
  if let priority { fields["priority"] = .string(priority) }
  return .object(fields)
}

private func sortedIds(_ rows: [JSON]) throws -> [String] {
  SelfDriving.sorted(try SelfDrivingFixtures.reports(.array(rows))).map(\.id)
}

// MARK: - Config

@Suite struct SelfDrivingConfigTests {
  @Test(arguments: ["{}", #"{"selfDriving": null}"#, #"{"selfDriving": {}}"#])
  func aConfigWithoutTheSectionKeepsTheDefaults(_ text: String) throws {
    let s = try config(text).selfDriving

    #expect(s.enabled == false)
    #expect(s.projectId == 2)
    #expect(s.reviewers.isEmpty)
    #expect(s.tags == ["feature-flags", "cohorts", "realtime-cohorts"])
    #expect(s.url == "https://mcp.posthog.com/mcp")
    #expect(s.appURL == "https://us.posthog.com")
    #expect(s.pollSeconds == 600)
    #expect(s.security == "/usr/bin/security")
  }

  @Test func theDefaultsMatchAFreshConfig() throws {
    #expect(try config("{}").selfDriving == Config().selfDriving)
  }

  @Test func aFullSectionSetsEveryField() throws {
    let text = #"""
      {"selfDriving": {
        "enabled": true, "projectId": 7, "reviewers": ["01991b99-37a2-0000-f5df-b09b03210908"],
        "tags": ["web-analytics"], "url": "http://127.0.0.1:9/mcp", "appURL": "https://eu.posthog.com",
        "pollSeconds": 0, "security": "/tmp/security-stub"
      }}
      """#

    let s = try config(text).selfDriving

    #expect(s.enabled == true)
    #expect(s.projectId == 7)
    #expect(s.reviewers == ["01991b99-37a2-0000-f5df-b09b03210908"])
    #expect(s.tags == ["web-analytics"])
    #expect(s.url == "http://127.0.0.1:9/mcp")
    #expect(s.appURL == "https://eu.posthog.com")
    #expect(s.pollSeconds == 0)
    #expect(s.security == "/tmp/security-stub")
  }

  @Test func aPartialSectionKeepsTheDefaultsOfTheFieldsItLeavesOut() throws {
    let s = try config(#"{"selfDriving": {"enabled": true}}"#).selfDriving

    #expect(s.enabled == true)
    #expect(s.projectId == 2)
    #expect(s.url == "https://mcp.posthog.com/mcp")
    #expect(s.security == "/usr/bin/security")
  }

  @Test(arguments: [
    "5", #""on""#, "[]", #"{"projectId": "two"}"#, #"{"reviewers": "01991b99-37a2-0000-f5df-b09b03210908"}"#,
    #"{"enabled": "yes"}"#, #"{"tags": [1, 2]}"#, #"{"pollSeconds": "fast"}"#,
  ])
  func aBadSectionKeepsTheDefaults(_ section: String) throws {
    let c = try config(#"{"selfDriving": \#(section)}"#)

    #expect(c.selfDriving == SelfDrivingSettings())
  }

  @Test func aBadSectionKeepsTheRestOfTheConfig() throws {
    let c = try config(
      #"{"selfDriving": {"projectId": "two"}, "branchPrefix": "haacked/", "model": "haiku", "issues": {"team": {"labels": ["team/flags"]}}}"#
    )

    #expect(c.branchPrefix == "haacked/")
    #expect(c.model == "haiku")
    #expect(c.issues.team.labels == ["team/flags"])
  }

  @Test func theSectionRoundTripsThroughConfig() throws {
    var c = Config()
    c.selfDriving.enabled = true
    c.selfDriving.projectId = 9
    c.selfDriving.reviewers = ["01921fb4-cb6c-0000-1302-79a5a572c3b0"]
    c.selfDriving.tags = ["x"]
    c.selfDriving.url = "http://127.0.0.1:9/mcp"
    c.selfDriving.security = "/tmp/security-stub"

    let decoded = try JSONCoding.decode(Config.self, from: try JSON(encoding: c).text)

    #expect(decoded.selfDriving == c.selfDriving)
  }
}

// MARK: - Shown rule

@Suite struct SelfDrivingShownTests {
  @Test func anEnabledSectionWithAProjectAndAReviewerIsShown() throws {
    let s = try config(
      #"{"selfDriving": {"enabled": true, "projectId": 2, "reviewers": ["01991b99-37a2-0000-f5df-b09b03210908"]}}"#
    ).selfDriving

    #expect(s.shown)
  }

  @Test(arguments: [
    #"{"enabled": false, "projectId": 2, "reviewers": ["01991b99-37a2-0000-f5df-b09b03210908"]}"#,
    #"{"enabled": true, "projectId": 0, "reviewers": ["01991b99-37a2-0000-f5df-b09b03210908"]}"#,
    #"{"enabled": true, "projectId": -3, "reviewers": ["01991b99-37a2-0000-f5df-b09b03210908"]}"#,
    #"{"enabled": true, "projectId": 2, "reviewers": []}"#,
    #"{"enabled": true, "projectId": 2}"#,
  ])
  func aSectionMissingAnyConditionIsHidden(_ section: String) throws {
    #expect(try !config(#"{"selfDriving": \#(section)}"#).selfDriving.shown)
  }

  @Test func theDefaultsAreHidden() {
    #expect(!Config().selfDriving.shown)
  }
}

// MARK: - Sort

@Suite struct SelfDrivingSortTests {
  /// The report without a priority is newer than the P9 report, so the order holds whether an unknown priority sorts
  /// with the missing ones or after them.
  @Test func priorityOrderIsP0ThenP1ThenP4ThenMissingThenUnknown() throws {
    let rows = [
      row("p9", priority: "P9", createdAt: "2026-11-01T00:00:00Z"),
      row("none", createdAt: "2026-11-02T00:00:00Z"),
      row("p4", priority: "P4"),
      row("p1", priority: "P1"),
      row("p0", priority: "P0"),
    ]

    #expect(try sortedIds(rows) == ["p0", "p1", "p4", "none", "p9"])
  }

  @Test func everyKnownPriorityComesBeforeANewerReportWithoutOne() throws {
    let rows = [
      row("none", createdAt: "2026-12-01T00:00:00Z"), row("p3", priority: "P3"), row("p2", priority: "P2"),
    ]

    #expect(try sortedIds(rows) == ["p2", "p3", "none"])
  }

  @Test func newestFirstWithinAPriority() throws {
    let rows = [
      row("old", priority: "P1", createdAt: "2026-11-01T00:00:00Z"),
      row("new", priority: "P1", createdAt: "2026-11-30T00:00:00Z"),
      row("mid", priority: "P1", createdAt: "2026-11-15T00:00:00Z"),
    ]

    #expect(try sortedIds(rows) == ["new", "mid", "old"])
  }

  @Test func theIdBreaksATieOfPriorityAndAge() throws {
    let rows = [row("c", priority: "P2"), row("a", priority: "P2"), row("b", priority: "P2")]

    #expect(try sortedIds(rows) == ["a", "b", "c"])
  }

  @Test func theOrderDoesNotDependOnTheInputOrder() throws {
    let rows = [
      row("c", priority: "P2"), row("a", priority: "P2"), row("z", priority: "P0"), row("none"),
      row("b", priority: "P2", createdAt: "2026-11-20T00:00:00Z"),
    ]

    #expect(try sortedIds(rows) == sortedIds(rows.reversed()))
  }

  @Test func theFixtureListSortsByPriorityThenAge() throws {
    let reports = try SelfDrivingFixtures.reports(try SelfDrivingFixtures.json("list-results.json"))

    #expect(
      SelfDriving.sorted(reports).map(\.id) == [
        "0a1b2c3d-0000-4000-8000-000000000002", "0a1b2c3d-0000-4000-8000-000000000003",
        "0a1b2c3d-0000-4000-8000-000000000001", "0a1b2c3d-0000-4000-8000-000000000006",
        "0a1b2c3d-0000-4000-8000-000000000004", "0a1b2c3d-0000-4000-8000-000000000005",
      ])
  }
}

// MARK: - Tag match

@Suite struct SelfDrivingTagMatchTests {
  static let configured = ["feature-flags", "cohorts", "realtime-cohorts"]

  @Test(arguments: [["feature-flags"], ["cohorts"], ["web-analytics", "realtime-cohorts"]])
  func aReportWithAnyConfiguredTagMatches(_ tags: [String]) {
    #expect(SelfDriving.matches(tags, tags: Self.configured))
  }

  @Test(arguments: [["Feature-Flags"], ["FEATURE-FLAGS"], ["CoHorts"]])
  func theMatchIgnoresCase(_ tags: [String]) {
    #expect(SelfDriving.matches(tags, tags: Self.configured))
  }

  @Test func aConfiguredTagInCapitalsMatchesALowercaseReportTag() {
    #expect(SelfDriving.matches(["cohorts"], tags: ["Cohorts"]))
  }

  @Test func aReportWithNoConfiguredTagDoesNotMatch() {
    #expect(!SelfDriving.matches(["web-analytics", "replay"], tags: Self.configured))
  }

  @Test func aReportWithNoTagsDoesNotMatch() {
    #expect(!SelfDriving.matches([], tags: Self.configured))
  }

  @Test func noConfiguredTagsMatchNothing() {
    #expect(!SelfDriving.matches(["feature-flags"], tags: []))
  }

  /// The match is on the whole tag. A tag that starts with, ends with, or holds a configured tag does not match it.
  @Test(arguments: ["feature-flags-old", "flags", "feature", "old-feature-flags", "feature_flags", "featureflags"])
  func aTagThatOnlyResemblesAConfiguredTagDoesNotMatch(_ tag: String) {
    #expect(!SelfDriving.matches([tag], tags: ["feature-flags"]))
  }
}

// MARK: - Title prefix

@Suite struct SelfDrivingTitleTests {
  @Test(arguments: [
    ("feat: Cache flags", "Cache flags"),
    ("fix(flags)!: Stop the crash", "Stop the crash"),
    ("refactor!: Split the poller", "Split the poller"),
    ("Feat(Flags): Mixed case type", "Mixed case type"),
    ("chore(deps):   Extra spaces", "Extra spaces"),
    ("feat:No space", "No space"),
  ])
  func aConventionalCommitPrefixIsDropped(_ title: String, _ plain: String) {
    #expect(SelfDriving.plainTitle(title) == plain)
  }

  /// A prefix is one word of letters with an optional scope in parentheses, so text before a colon that has a space
  /// or a digit stays.
  @Test(arguments: [
    "Flag cache: stale reads", "Realtime cohort lag: membership updates arrive late", "No prefix here",
    "feat (flags): space before the scope", "2fa: codes expire early", "",
  ])
  func aTitleWithoutAPrefixIsKept(_ title: String) {
    #expect(SelfDriving.plainTitle(title) == title)
  }

  @Test(arguments: ["feat: ", "fix(flags):", "feat!:", "chore:   "])
  func aTitleThatIsOnlyAPrefixFallsBackToTheFullTitle(_ title: String) {
    #expect(SelfDriving.plainTitle(title) == title)
  }
}

// MARK: - URLs

@Suite struct SelfDrivingURLTests {
  @Test func theInboxLinkNamesTheProject() {
    #expect(
      SelfDriving.inboxURL(appURL: "https://us.posthog.com", projectId: 2) == "https://us.posthog.com/project/2/inbox")
  }

  @Test func theReportLinkNamesTheProjectAndTheReport() {
    #expect(
      SelfDriving.reportURL(appURL: "https://eu.posthog.com", projectId: 7, id: "abc-123")
        == "https://eu.posthog.com/project/7/inbox/reports/abc-123")
  }

  /// The app links the key steps to the key page of the app that the settings name, such as PostHog's EU app.
  @Test(arguments: ["https://us.posthog.com", "https://eu.posthog.com", "http://127.0.0.1:8010"])
  func theListCarriesTheSettingsAppToTheApp(_ appURL: String) throws {
    var settings = SelfDrivingSettings()
    settings.appURL = appURL
    settings.projectId = 42
    let list = SelfDrivingList(settings: settings, reports: [], polledAt: nil, reading: false, error: nil)

    let decoded = try JSONCoding.decode(SelfDrivingList.self, from: try JSONCoding.encode(list))

    #expect(decoded.appURL == appURL)
  }
}

// MARK: - List parsing

@Suite struct SelfDrivingListParsingTests {
  @Test func aResultsObjectListsEveryRow() throws {
    let reports = try SelfDrivingFixtures.reports(try SelfDrivingFixtures.json("list-results.json"))

    #expect(reports.count == 6)
  }

  @Test func aRowReadsEveryField() throws {
    let reports = try SelfDrivingFixtures.reports(try SelfDrivingFixtures.json("list-results.json"))
    let r = try #require(reports.first { $0.id == "0a1b2c3d-0000-4000-8000-000000000001" })

    #expect(r.title == "feat(flags): Cache flag definitions per team")
    #expect(r.summaryLead == "Flag definitions load on every request, which adds 40 ms to each decide call.")
    #expect(r.priority == "P1")
    #expect(r.tags == ["feature-flags", "performance"])
    #expect(r.repoSlug == "PostHog/posthog")
    #expect(r.isSuggestedReviewer == true)
    #expect(r.posthogURL == "https://us.posthog.com/project/2/inbox/reports/0a1b2c3d-0000-4000-8000-000000000001")
  }

  @Test func escapedCharactersInATitleSurviveParsing() throws {
    let reports = try SelfDrivingFixtures.reports(try SelfDrivingFixtures.json("list-results.json"))
    let r = try #require(reports.first { $0.id == "0a1b2c3d-0000-4000-8000-000000000002" })

    #expect(r.title == #"fix(cohorts)!: Static cohort import drops rows with a "quoted" id"#)
  }

  @Test func aBareArrayListsEveryRow() throws {
    let reports = try SelfDrivingFixtures.reports(try SelfDrivingFixtures.json("list-bare.json"))

    #expect(reports.map(\.id) == ["0a1b2c3d-0000-4000-8000-0000000000b1", "0a1b2c3d-0000-4000-8000-0000000000b2"])
  }

  @Test func aResultsObjectAndABareArrayOfTheSameRowsParseAlike() throws {
    let rows = try #require(try SelfDrivingFixtures.json("list-results.json")["results"])

    let fromObject = try SelfDrivingFixtures.reports(.object(["results": rows]))
    let fromArray = try SelfDrivingFixtures.reports(rows)

    #expect(fromObject == fromArray)
  }

  @Test func aMissingPostHogURLFallsBackToTheReportLink() throws {
    let reports = try SelfDrivingFixtures.reports(try SelfDrivingFixtures.json("list-results.json"))
    let r = try #require(reports.first { $0.id == "0a1b2c3d-0000-4000-8000-000000000004" })

    #expect(r.posthogURL == "https://us.posthog.com/project/2/inbox/reports/0a1b2c3d-0000-4000-8000-000000000004")
  }

  @Test(arguments: [JSON.null, .string("")])
  func anEmptyPostHogURLFallsBackToTheReportLink(_ value: JSON) throws {
    let reports = try SelfDrivingFixtures.reports(
      .array([.object(["id": "abc", "title": "t", "created_at": "2026-11-01T00:00:00Z", "_posthogUrl": value])]))

    #expect(reports.first?.posthogURL == "https://us.posthog.com/project/2/inbox/reports/abc")
  }

  @Test func aMissingPriorityIsNil() throws {
    let reports = try SelfDrivingFixtures.reports(try SelfDrivingFixtures.json("list-results.json"))
    let r = try #require(reports.first { $0.id == "0a1b2c3d-0000-4000-8000-000000000004" })

    #expect(r.priority == nil)
  }

  @Test func aRowWithOnlyAnIdATitleAndAnAgeHasNoTagsAndNoSuggestedReview() throws {
    let reports = try SelfDrivingFixtures.reports(try SelfDrivingFixtures.json("list-bare.json"))
    let r = try #require(reports.first { $0.id == "0a1b2c3d-0000-4000-8000-0000000000b2" })

    #expect(r.tags == [])
    #expect(r.isSuggestedReviewer == false)
    #expect(r.summaryLead == nil)
    #expect(r.repoSlug == nil)
  }

  @Test(arguments: [JSON.string("not a list"), .number(3), .object(["detail": "Not found."])])
  func aReplyThatIsNeitherAListNorAResultsObjectIsRefused(_ value: JSON) {
    #expect(throws: (any Error).self) { try SelfDrivingFixtures.reports(value) }
  }
}

// MARK: - Detail parsing

@Suite struct SelfDrivingDetailParsingTests {
  @Test func anUnclaimedReportReadsItsSummaryAndState() throws {
    let d = try SelfDrivingFixtures.detail(try SelfDrivingFixtures.json("report-unclaimed.json"))

    #expect(d.report.id == "0a1b2c3d-0000-4000-8000-000000000001")
    #expect(
      d.summary
        == "## What happens\n\nFlag definitions load on every request.\n\n- 40 ms per `decide` call\n- \"quoted\" text and a \\\\ backslash"
    )
    #expect(d.signalCount == 7)
    #expect(d.workState == "unclaimed")
    #expect(d.implementationPRURL == nil)
  }

  @Test func aNullAssigneeIsNil() throws {
    let d = try SelfDrivingFixtures.detail(try SelfDrivingFixtures.json("report-unclaimed.json"))

    #expect(d.assignee == nil)
  }

  /// PostHog's serializer sends the assignee as a claim object whose `user` holds the person.
  @Test func anAssigneeObjectNamesThePerson() throws {
    let d = try SelfDrivingFixtures.detail(try SelfDrivingFixtures.json("report-claimed.json"))

    let assignee = try #require(d.assignee)
    #expect(assignee == "Ada Lovelace", "\(assignee)")
  }

  @Test func anAssigneeObjectWithOnlyAnEmailNamesTheEmail() throws {
    var value = try #require(try SelfDrivingFixtures.json("report-claimed.json").object)
    value["assignee"] = ["kind": "user", "user": ["email": "grace@example.com"]]

    let d = try SelfDrivingFixtures.detail(.object(value))

    #expect(d.assignee == "grace@example.com")
  }

  @Test func anAssigneeStringIsKept() throws {
    let d = try SelfDrivingFixtures.detail(try SelfDrivingFixtures.json("report-assignee-string.json"))

    #expect(d.assignee == "ada@example.com")
  }

  @Test func aClaimedReportReadsItsPullRequest() throws {
    let d = try SelfDrivingFixtures.detail(try SelfDrivingFixtures.json("report-claimed.json"))

    #expect(d.workState == "in_review")
    #expect(d.implementationPRURL == "https://github.com/PostHog/posthog/pull/41234")
  }

  @Test func aMissingWorkStateIsNil() throws {
    var value = try #require(try SelfDrivingFixtures.json("report-unclaimed.json").object)
    value["work_state"] = nil

    #expect(try SelfDrivingFixtures.detail(.object(value)).workState == nil)
  }
}

// MARK: - Wire types

@Suite struct SelfDrivingWireTests {
  @Test func aRunRoundTripsItsTaskLinkAndRunError() throws {
    let ok = SelfDrivingRun(taskURL: "https://us.posthog.com/project/2/tasks/t1", runError: nil)
    let failed = SelfDrivingRun(taskURL: "https://us.posthog.com/project/2/tasks/t2", runError: "no capacity")

    let decodedOk = try JSONCoding.decode(SelfDrivingRun.self, from: try JSON(encoding: ok).text)
    let decodedFailed = try JSONCoding.decode(SelfDrivingRun.self, from: try JSON(encoding: failed).text)

    #expect(decodedOk.taskURL == ok.taskURL)
    #expect(decodedOk.runError == nil)
    #expect(decodedFailed.runError == "no capacity")
  }

  @Test(arguments: [SelfDrivingError.Code.noKey, .refused, .scope, .other])
  func anErrorRoundTripsWithItsCodeAndScopes(_ code: SelfDrivingError.Code) throws {
    let error = SelfDrivingError(code: code, message: "m", scopes: ["inbox:write"])

    let decoded = try JSONCoding.decode(SelfDrivingError.self, from: try JSON(encoding: error).text)

    #expect(decoded == error)
  }
}
