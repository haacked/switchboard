import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let goal = "Expired coupons stop applying at checkout."
private let sessionGoal = "Find out why old coupons still work."
private let changed = "The PR changed since the brief."
private let diffNotRead = "The brief did not read the diff."
private let noBrief = "There is no brief of this PR yet."
private let noPR = "The risk is not assessed because there is no PR yet."

/// A brief as sbd sends it, with every field filled and `fields` merged over it. A nil value leaves the key out, as
/// sbd does for a nil field.
private func brief(_ fields: [String: JSON?] = [:]) throws -> Box<PRBriefSummary> {
  var object: [String: JSON] = [
    "goal": .string(goal), "touches": "The checkout total and the coupon table.",
    "breaks": [
      ["what": "A coupon that ends today stops at midnight UTC.", "source": "Sources/Shop/Coupon.swift"],
      ["what": "Saved carts lose their discount.", "source": "description"],
    ],
    "undo": "Revert the PR. No data changes.",
    "unchecked": ["Carts in other currencies.", "The email receipt."],
    "diffRead": true, "outOfDate": false,
  ]
  for (key, value) in fields { object[key] = value }
  return Box(try JSONCoding.convert(JSON.object(object), to: PRBriefSummary.self))
}

/// A brief with no field filled but those in `fields`.
private func partialBrief(_ fields: [String: JSON?]) throws -> Box<PRBriefSummary> {
  let empty: [String: JSON?] = ["goal": nil, "touches": nil, "breaks": [], "undo": nil, "unchecked": []]
  return try brief(empty.merging(fields) { $1 })
}

private func pull(_ state: PRState = .open, url: String = "https://github.com/acme/shop/pull/42") -> PRSummary {
  PRSummary(PullRequest(id: "PR_42", number: 42, url: url, repo: "acme/shop", state: state))
}

private func session(_ pr: PRSummary?, _ brief: Box<PRBriefSummary>? = nil, goal: String? = nil) -> SessionSummary {
  var s = needsItem("s1", state: .working)
  s.pr = pr
  s.prBrief = brief
  s.goal = goal
  return s
}

private func rows(_ s: SessionSummary) -> [PRBriefSection.Row] { SidePanel(s).brief.rows }
private func notes(_ s: SessionSummary) -> [String] { SidePanel(s).brief.notes }

private let goalRow = PRBriefSection.Row(heading: "Goal", items: [.init(text: goal)])

/// Each field of a brief alone, and the one row that the section shows for it.
struct PRBriefField: Sendable, CustomTestStringConvertible {
  var key: String
  var value: JSON
  var row: PRBriefSection.Row
  var testDescription: String { key }

  static let all = [
    PRBriefField(key: "goal", value: .string(goal), row: goalRow),
    PRBriefField(key: "touches", value: "The cart.", row: .init(heading: "Touches", items: [.init(text: "The cart.")])),
    PRBriefField(
      key: "breaks", value: [["what": "Carts empty.", "source": "description"]],
      row: .init(heading: "Could break", items: [.init(text: "Carts empty.", source: "description")])),
    PRBriefField(key: "undo", value: "Revert it.", row: .init(heading: "Undo", items: [.init(text: "Revert it.")])),
    PRBriefField(
      key: "unchecked", value: ["Refunds."], row: .init(heading: "Not checked", items: [.init(text: "Refunds.")])),
  ]
}

@Suite struct PRBriefSectionTests {
  // MARK: A current brief

  /// The rows are compared whole, so a risk rating or any other extra row fails the test.
  @Test func aCurrentBriefShowsItsFieldsInOrderWithTheSourceOfEachRisk() throws {
    let shown = rows(session(pull(), try brief()))

    #expect(
      shown == [
        goalRow,
        .init(heading: "Touches", items: [.init(text: "The checkout total and the coupon table.")]),
        .init(
          heading: "Could break",
          items: [
            .init(text: "A coupon that ends today stops at midnight UTC.", source: "Sources/Shop/Coupon.swift"),
            .init(text: "Saved carts lose their discount.", source: "description"),
          ]),
        .init(heading: "Undo", items: [.init(text: "Revert the PR. No data changes.")]),
        .init(
          heading: "Not checked", items: [.init(text: "Carts in other currencies."), .init(text: "The email receipt.")]),
      ])
  }

  @Test(arguments: [("description", "PR description"), ("Sources/Shop/Coupon.swift", "Sources/Shop/Coupon.swift")])
  func aRisksSourceIsShownAndSpoken(_ source: String, _ shown: String) {
    #expect(PRBriefSection.shown(source: source) == shown)
    #expect(PRBriefSection.spoken(source: source) == "Source: \(shown)")
  }

  @Test func aCurrentBriefThatReadTheDiffShowsNoNote() throws {
    #expect(notes(session(pull(), try brief())).isEmpty)
  }

  // MARK: Notes about the brief

  @Test func anOutOfDateBriefKeepsItsTextAndSaysThatThePRChanged() throws {
    let current = session(pull(), try brief())
    let old = session(pull(), try brief(["outOfDate": true]))

    #expect(rows(old) == rows(current))
    #expect(notes(old) == [changed])
  }

  @Test func aBriefThatDidNotReadTheDiffKeepsItsTextAndSaysSo() throws {
    let current = session(pull(), try brief())
    let withoutDiff = session(pull(), try brief(["diffRead": false]))

    #expect(rows(withoutDiff) == rows(current))
    #expect(notes(withoutDiff) == [diffNotRead])
  }

  /// An older sbd didn't record whether the model read the diff.
  @Test func aBriefThatDoesNotSayWhetherItReadTheDiffShowsNoNote() throws {
    #expect(notes(session(pull(), try brief(["diffRead": nil]))).isEmpty)
  }

  @Test func anOutOfDateBriefWithoutTheDiffSaysBoth() throws {
    let shown = notes(session(pull(), try brief(["outOfDate": true, "diffRead": false])))

    #expect(Set(shown) == [changed, diffNotRead])
    #expect(shown.count == 2)
  }

  // MARK: A brief with empty fields

  @Test(arguments: PRBriefField.all)
  func aBriefWithOneFieldShowsOnlyThatHeading(_ field: PRBriefField) throws {
    #expect(rows(session(pull(), try partialBrief([field.key: field.value]))) == [field.row])
  }

  @Test(arguments: PRBriefField.all)
  func aFullBriefWithoutOneFieldLeavesOutOnlyThatHeading(_ field: PRBriefField) throws {
    let isList = field.value.array != nil
    let without = rows(session(pull(), try brief([field.key: isList ? [] : nil])))
    let all = rows(session(pull(), try brief()))

    #expect(without == all.filter { $0.heading != field.row.heading })
    #expect(without.count == all.count - 1)
  }

  // MARK: The session's goal and the brief's goal

  @Test func theBriefsGoalShowsOnceInPlaceOfTheSessionsGoal() throws {
    let shown = rows(session(pull(), try brief(), goal: sessionGoal))

    #expect(shown.filter { $0.heading == "Goal" } == [goalRow])
    #expect(!shown.flatMap(\.items).contains { $0.text == sessionGoal })
  }

  /// `sb get` also shows the session's goal when the brief has none.
  @Test func theSessionsGoalShowsWhenTheBriefHasNone() throws {
    let shown = rows(session(pull(), try partialBrief(["undo": "Revert it."]), goal: sessionGoal))

    #expect(
      shown == [
        .init(heading: "Goal", items: [.init(text: sessionGoal)]),
        .init(heading: "Undo", items: [.init(text: "Revert it.")]),
      ])
  }

  // MARK: No PR

  @Test func aSessionWithoutAPRShowsItsGoalAndThatTheRiskIsNotAssessed() {
    let s = session(nil, goal: sessionGoal)

    #expect(rows(s) == [.init(heading: "Goal", items: [.init(text: sessionGoal)])])
    #expect(notes(s) == [noPR])
  }

  @Test(arguments: [nil, ""] as [String?])
  func aSessionWithoutAPRAndWithoutAGoalShowsOnlyTheLineAboutTheRisk(_ goal: String?) {
    let s = session(nil, goal: goal)

    #expect(rows(s).isEmpty)
    #expect(notes(s) == [noPR])
  }

  // MARK: Finished PRs and PRs without a brief

  @Test(arguments: [PRState.merged, .closed])
  func aFinishedPRKeepsItsLastBrief(_ state: PRState) throws {
    let finished = session(pull(state), try brief())

    #expect(rows(finished) == rows(session(pull(), try brief())))
    #expect(notes(finished).isEmpty)
  }

  /// sbd writes no brief of a finished PR, so only an open one says that its brief is missing.
  @Test(arguments: [(PRState.open, [noBrief]), (.merged, []), (.closed, [])])
  func aPRWithoutABriefShowsTheSessionsGoalAndSaysSoWhileItIsOpen(_ state: PRState, _ expected: [String]) {
    let s = session(pull(state), goal: sessionGoal)

    #expect(rows(s) == [.init(heading: "Goal", items: [.init(text: sessionGoal)])])
    #expect(notes(s) == expected)
  }

  /// sbd briefs no merge request, so nothing says that a brief is missing.
  @Test func aGitLabMergeRequestWithoutAGoalShowsNoSection() throws {
    let request = pull(url: "https://gitlab.com/acme/shop/-/merge_requests/42")
    try #require(request.gitlabHost == "gitlab.com")

    #expect(SidePanel(session(request)).brief.isEmpty)
  }

  @Test func aGitLabMergeRequestWithAGoalShowsOnlyTheGoal() throws {
    let s = session(pull(url: "https://gitlab.com/acme/shop/-/merge_requests/42"), goal: sessionGoal)
    try #require(s.pr?.gitlabHost == "gitlab.com")

    #expect(rows(s) == [.init(heading: "Goal", items: [.init(text: sessionGoal)])])
    #expect(notes(s).isEmpty)
  }

  // MARK: Sessions that aren't work

  @Test(arguments: SessionKind.allCases.filter { $0 != .work })
  func aSessionThatIsNotWorkShowsNoSection(_ kind: SessionKind) throws {
    var withPR = session(pull(), try brief(), goal: sessionGoal)
    withPR.kind = kind
    var without = session(nil, goal: sessionGoal)
    without.kind = kind

    #expect(SidePanel(withPR).brief.isEmpty)
    #expect(SidePanel(without).brief.isEmpty)
  }
}
