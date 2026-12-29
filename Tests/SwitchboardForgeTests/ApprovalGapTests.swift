import Foundation
import Testing

@testable import SwitchboardCore

private let securitySignOff = "Security sign-off"
private let configured = [signOff, securitySignOff]

private func number(_ value: Int?) -> JSON { value.map { JSON.number(Double($0)) } ?? .null }
private func text(_ value: String?) -> JSON { value.map(JSON.string) ?? .null }

/// `GitHub.parseFailedChecks` finds an approval gap only when it can show that nothing but the repo's approval checks
/// fails the rollup.
@Suite struct ApprovalGapTests {
  struct Run: Sendable {
    var name: String?
    /// nil while the run hasn't ended.
    var conclusion: String?

    init(_ name: String?, _ conclusion: String?) {
      self.name = name
      self.conclusion = conclusion
    }
  }

  struct CheckSuite: Sendable {
    var id: Int?
    var workflow: Int?
    var app: Int?
    var event: String?
    var status: String?
    /// nil by default also in a completed suite, so that only a test that sets it uses the suite's own result.
    var conclusion: String?
    var runs: [Run]
    /// Whether the response leaves out more runs of the suite.
    var isCut: Bool
    /// Runs that GitHub counts and the list of all runs leaves out. The list of failed runs still has the failed ones.
    var unread: [Run]

    init(
      _ id: Int?, workflow: Int? = 10, app: Int? = 100, event: String? = "pull_request",
      status: String? = "COMPLETED", conclusion: String? = nil, _ runs: [Run], isCut: Bool = false, unread: [Run] = []
    ) {
      self.id = id
      self.workflow = workflow
      self.app = app
      self.event = event
      self.status = status
      self.conclusion = conclusion
      self.runs = runs
      self.isCut = isCut || !unread.isEmpty
      self.unread = unread
    }

    var node: JSON {
      let app: JSON = self.app == nil ? .null : ["databaseId": number(self.app)]
      let workflowRun: JSON =
        workflow == nil ? .null : ["event": text(event), "workflow": ["databaseId": number(workflow)]]
      let all = runs.map { run -> JSON in ["name": text(run.name), "conclusion": text(run.conclusion)] }
      let failed = (runs + unread).filter { GitHub.failingConclusions.contains($0.conclusion ?? "") }.map {
        run -> JSON in
        ["name": text(run.name), "conclusion": text(run.conclusion), "isRequired": true]
      }
      return [
        "databaseId": number(id), "app": app, "status": text(status), "conclusion": text(conclusion),
        "workflowRun": workflowRun,
        "all": ["pageInfo": ["hasNextPage": .bool(isCut)], "nodes": .array(all)],
        "checkRuns": ["nodes": .array(failed)],
      ]
    }
  }

  /// The head commit of a failed checks response. The counts are those of the runs and statuses on all of its pages,
  /// unless `runCounts` or `statusCounts` replaces some of them.
  struct Commit: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var rollup = "FAILURE"
    var suites: [CheckSuite] = []
    /// The suites on the second page, or nil when the poller read one page.
    var secondPage: [CheckSuite]?
    /// Whether the last page leaves out more suites.
    var isCut = false
    var statuses: [(context: String, state: String)] = []
    var runCounts: [String: Int] = [:]
    /// Replaces counts on the first of two pages only.
    var firstPageRunCounts: [String: Int] = [:]
    var statusCounts: [String: Int] = [:]
    /// Replaces the rollup state on the first of two pages only.
    var firstPageRollup: String?
    /// Replaces counts on the first of two pages only.
    var firstPageStatusCounts: [String: Int] = [:]
    /// Whether the first of two pages lists its counts in the opposite order.
    var firstPageCountsReversed = false
    /// Replaces the number of suites on the first of two pages only.
    var firstPageSuiteCount: Int?
    var gap: ApprovalGap?

    /// The PR node of each page's response.
    var pages: [JSON] {
      guard let secondPage else { return [page(suites, isCut: isCut)] }
      return [page(suites, isCut: true, isFirstOfTwo: true), page(secondPage, isCut: isCut)]
    }

    private func page(_ listed: [CheckSuite], isCut: Bool, isFirstOfTwo: Bool = false) -> JSON {
      let rollup = isFirstOfTwo ? firstPageRollup ?? rollup : rollup
      let runCounts = isFirstOfTwo ? runCounts.merging(firstPageRunCounts) { $1 } : runCounts
      let statusCounts = isFirstOfTwo ? statusCounts.merging(firstPageStatusCounts) { $1 } : statusCounts
      let isReversed = isFirstOfTwo && firstPageCountsReversed
      let suiteCount = (isFirstOfTwo ? firstPageSuiteCount : nil) ?? suites.count + (secondPage?.count ?? 0)
      let counted = (suites + (secondPage ?? [])).flatMap { $0.runs + $0.unread }
      let runs = counts(counted.map { $0.conclusion ?? "IN_PROGRESS" }, runCounts, isReversed: isReversed)
      let contexts = statuses.map { status -> JSON in
        ["context": .string(status.context), "state": .string(status.state)]
      }
      let status: JSON = statuses.isEmpty ? .null : ["contexts": .array(contexts)]
      let commit: JSON = [
        "oid": .string(samplePRHead), "status": status,
        "statusCheckRollup": [
          "state": .string(rollup),
          "contexts": [
            "checkRunCountsByState": runs,
            "statusContextCountsByState": counts(statuses.map(\.state), statusCounts, isReversed: isReversed),
          ],
        ],
        "checkSuites": [
          "totalCount": number(suiteCount), "pageInfo": ["hasNextPage": .bool(isCut), "endCursor": "cursor"],
          "nodes": .array(listed.map(\.node)),
        ],
      ]
      return ["id": "PR_42", "commits": ["nodes": [["commit": commit]]]]
    }

    private func counts(_ states: [String], _ replaced: [String: Int], isReversed: Bool) -> JSON {
      let listed = Dictionary(states.map { ($0, 1) }, uniquingKeysWith: +)
      let sorted = listed.merging(replaced) { $1 }.sorted { ($0.key < $1.key) != isReversed }
      return .array(sorted.map { ["state": .string($0.key), "count": number($0.value)] })
    }
  }

  static func read(_ commit: Commit, _ approvalChecks: [String]) throws -> FailedChecks {
    try #require(GitHub.parseFailedChecks(commit.pages, approvalChecks: approvalChecks)).read
  }

  /// The suite whose one run is the approval check, which failed.
  static let signOffSuite = CheckSuite(90, workflow: 90, [Run(signOff, "FAILURE")])
  static let passingSuite = CheckSuite(80, workflow: 80, [Run("Lint", "SUCCESS"), Run("Unit tests", "SUCCESS")])

  // MARK: Classified

  static let classified: [Commit] = [
    Commit(
      testDescription: "a failed run", suites: [passingSuite, signOffSuite],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "a run that needs action", suites: [CheckSuite(1, [Run(signOff, "ACTION_REQUIRED")])],
      gap: ApprovalGap(checks: [signOff], others: nil)),
    Commit(
      testDescription: "a failed status beside a passed one", suites: [passingSuite],
      statuses: [(signOff, "FAILURE"), ("coverage", "SUCCESS")],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "a failed run and a failed status of another approval check", suites: [signOffSuite],
      statuses: [(securitySignOff, "FAILURE")],
      gap: ApprovalGap(checks: [securitySignOff, signOff], others: nil)),
    Commit(
      testDescription: "a failed run and a failed status with one name", suites: [signOffSuite],
      statuses: [(signOff, "FAILURE")], gap: ApprovalGap(checks: [signOff], others: nil)),
    Commit(
      testDescription: "two failed runs with one name",
      suites: [signOffSuite, CheckSuite(91, workflow: 90, [Run(signOff, "FAILURE")])],
      gap: ApprovalGap(checks: [signOff], others: nil)),
    Commit(
      testDescription: "both approval checks failed",
      suites: [passingSuite, CheckSuite(1, [Run(signOff, "FAILURE"), Run(securitySignOff, "FAILURE")])],
      gap: ApprovalGap(checks: [securitySignOff, signOff], others: "SUCCESS")),
    Commit(
      testDescription: "one approval check failed and the other passed",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE"), Run(securitySignOff, "SUCCESS")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "an unknown state with a count of 0", suites: [signOffSuite], runCounts: ["SOMETHING_NEW": 0],
      statusCounts: ["SOMETHING_NEW": 0], gap: ApprovalGap(checks: [signOff], others: nil)),
  ]

  @Test(arguments: ApprovalGapTests.classified)
  func approvalChecksThatAloneFailGiveAGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == commit.gap)
  }

  // MARK: The other checks

  @Test(arguments: ["QUEUED", "IN_PROGRESS", "WAITING", "PENDING"])
  func aRunThatHasNotEndedLeavesTheOthersPending(_ state: String) throws {
    let commit = Commit(testDescription: state, suites: [Self.passingSuite, Self.signOffSuite], runCounts: [state: 1])

    #expect(try Self.read(commit, configured).approval == ApprovalGap(checks: [signOff], others: "PENDING"))
  }

  @Test(arguments: ["PENDING", "EXPECTED"])
  func aStatusThatHasNotEndedLeavesTheOthersPending(_ state: String) throws {
    let commit = Commit(
      testDescription: state, suites: [Self.passingSuite, Self.signOffSuite], statuses: [("coverage", state)])

    #expect(try Self.read(commit, configured).approval == ApprovalGap(checks: [signOff], others: "PENDING"))
  }

  @Test(arguments: ["SUCCESS", "NEUTRAL", "SKIPPED"])
  func aRunThatPassedMakesTheOthersPass(_ conclusion: String) throws {
    let commit = Commit(
      testDescription: conclusion, suites: [CheckSuite(1, [Run("Lint", conclusion)]), Self.signOffSuite])

    #expect(try Self.read(commit, configured).approval == ApprovalGap(checks: [signOff], others: "SUCCESS"))
  }

  @Test func aStatusThatPassedMakesTheOthersPass() throws {
    let commit = Commit(testDescription: "status", suites: [Self.signOffSuite], statuses: [("coverage", "SUCCESS")])

    #expect(try Self.read(commit, configured).approval?.others == "SUCCESS")
  }

  // MARK: Refused

  static let refused: [Commit] = [
    Commit(testDescription: "a rollup that passed", rollup: "SUCCESS", suites: [signOffSuite]),
    Commit(testDescription: "a rollup that is pending", rollup: "PENDING", suites: [signOffSuite]),
    Commit(testDescription: "no failed check", suites: [passingSuite]),
    Commit(testDescription: "only cancelled runs", suites: [CheckSuite(1, [Run("Lint", "CANCELLED")])]),
    Commit(
      testDescription: "another failed run", suites: [signOffSuite, CheckSuite(1, [Run("Lint", "FAILURE")])]),
    Commit(
      testDescription: "an approval check that timed out",
      suites: [signOffSuite, CheckSuite(1, [Run(securitySignOff, "TIMED_OUT")])]),
    Commit(
      testDescription: "an approval check that went stale",
      suites: [signOffSuite, CheckSuite(1, [Run(securitySignOff, "STALE")])]),
    Commit(
      testDescription: "an approval check that did not start",
      suites: [signOffSuite, CheckSuite(1, [Run(securitySignOff, "STARTUP_FAILURE")])]),
    Commit(
      testDescription: "a failed run whose name differs in case",
      suites: [signOffSuite, CheckSuite(1, [Run("team sign-off", "FAILURE")])]),
    Commit(testDescription: "another failed status", suites: [signOffSuite], statuses: [("coverage", "FAILURE")]),
    Commit(
      testDescription: "an approval status in error", suites: [signOffSuite], statuses: [(securitySignOff, "ERROR")]),
    Commit(
      testDescription: "two failed runs counted and one listed", suites: [signOffSuite], runCounts: ["FAILURE": 2]),
    Commit(
      testDescription: "a run that timed out counted and not listed", suites: [signOffSuite],
      runCounts: ["TIMED_OUT": 1]),
    Commit(
      testDescription: "one failed run counted and two listed",
      suites: [signOffSuite, CheckSuite(91, workflow: 90, [Run(signOff, "FAILURE")])], runCounts: ["FAILURE": 1]),
    Commit(
      testDescription: "a failed run without a name", suites: [signOffSuite, CheckSuite(1, [Run(nil, "FAILURE")])]),
    Commit(
      testDescription: "a failed run without a name that the count leaves out",
      suites: [signOffSuite, CheckSuite(1, [Run(nil, "FAILURE")])], runCounts: ["FAILURE": 1]),
    Commit(
      testDescription: "a failed status counted and the statuses null", suites: [signOffSuite],
      statusCounts: ["FAILURE": 1]),
    Commit(
      testDescription: "a status in error counted and the statuses null", suites: [signOffSuite],
      statusCounts: ["ERROR": 1]),
    Commit(
      testDescription: "two failed statuses counted and one listed", statuses: [(signOff, "FAILURE")],
      statusCounts: ["FAILURE": 2]),
    Commit(
      testDescription: "a completed run without a conclusion", suites: [signOffSuite], runCounts: ["COMPLETED": 1]),
    Commit(testDescription: "an unknown run state", suites: [signOffSuite], runCounts: ["SOMETHING_NEW": 1]),
    Commit(testDescription: "an unknown status state", suites: [signOffSuite], statusCounts: ["SOMETHING_NEW": 1]),
    // A suite that the response leaves out could hold the run that passed.
    Commit(
      testDescription: "more suites than the response lists", suites: [passingSuite, signOffSuite], isCut: true),
  ]

  @Test(arguments: ApprovalGapTests.refused)
  func aReadThatCannotShowThatOnlyApprovalChecksFailGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == nil)
  }

  @Test(arguments: [[], [securitySignOff]] as [[String]])
  func aRepoThatDoesNotNameTheFailedCheckGetsNoGap(_ approvalChecks: [String]) throws {
    #expect(try Self.read(Self.classified[0], approvalChecks).approval == nil)
  }

  // MARK: Suites with more runs than the response lists

  static let cutRuns: [Commit] = [
    Commit(
      testDescription: "in a later suite of another app, without a workflow",
      suites: [signOffSuite, CheckSuite(91, workflow: nil, app: 101, [Run("Build", "SUCCESS")], isCut: true)],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "in a later suite of another workflow",
      suites: [signOffSuite, CheckSuite(91, workflow: 91, [Run("Build", "SUCCESS")], isCut: true)],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "in an earlier suite of the approval check's workflow",
      suites: [CheckSuite(89, workflow: 90, [Run("Build", "SUCCESS")], isCut: true), signOffSuite],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "in the failed run's own suite",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE"), Run("Build", "SUCCESS")], isCut: true)],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "beside a failed approval status",
      suites: [CheckSuite(1, [Run("Build", "SUCCESS")], isCut: true)], statuses: [(signOff, "FAILURE")],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    // The list of failed runs names the run, though the list of all runs leaves it out.
    Commit(
      testDescription: "with the failed approval check among the runs left out",
      suites: [CheckSuite(1, [Run("Build", "SUCCESS")], unread: [Run(signOff, "FAILURE")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "in a later suite that lists the approval check's pass, beside another failed approval check",
      suites: [
        signOffSuite, CheckSuite(91, workflow: 90, [Run(signOff, "SUCCESS")], isCut: true),
        CheckSuite(1, [Run(securitySignOff, "FAILURE")]),
      ],
      gap: ApprovalGap(checks: [securitySignOff], others: "SUCCESS")),
    // A pass among the runs left out could not clear the failure in suite 3.
    Commit(
      testDescription: "in a suite between two failures of the approval check",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(2, [Run("Build", "SUCCESS")], isCut: true),
        CheckSuite(3, [Run(signOff, "FAILURE")]),
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "in a suite between two failures of the approval check, of which the first has no id",
      suites: [
        CheckSuite(nil, [Run(signOff, "FAILURE")]), CheckSuite(2, [Run("Build", "SUCCESS")], isCut: true),
        CheckSuite(3, [Run(signOff, "FAILURE")]),
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "in a later suite of the approval check, whose status failed too",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(2, [Run("Build", "SUCCESS")], isCut: true),
      ],
      statuses: [(signOff, "FAILURE")], gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "in a suite between two failures of each approval check",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE"), Run(securitySignOff, "FAILURE")]),
        CheckSuite(2, [Run("Build", "SUCCESS")], isCut: true),
        CheckSuite(3, [Run(signOff, "FAILURE"), Run(securitySignOff, "FAILURE")]),
      ],
      gap: ApprovalGap(checks: [securitySignOff, signOff], others: "SUCCESS")),
  ]

  @Test(arguments: ApprovalGapTests.cutRuns)
  func aRunListThatCannotHoldALaterPassKeepsTheGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == commit.gap)
  }

  static let unsafeCutRuns: [Commit] = [
    Commit(
      testDescription: "a later suite of the same workflow that leaves out the approval check's pass",
      suites: [
        signOffSuite, CheckSuite(91, workflow: 90, [Run("Build", "SUCCESS")], unread: [Run(signOff, "SUCCESS")]),
      ]),
    Commit(
      testDescription: "a later suite of the same app, without a workflow",
      suites: [
        CheckSuite(1, workflow: nil, [Run(signOff, "FAILURE")]),
        CheckSuite(2, workflow: nil, [Run("Build", "SUCCESS")], isCut: true),
      ]),
    Commit(
      testDescription: "a later suite of one of two failed approval checks",
      suites: [
        signOffSuite, CheckSuite(1, [Run(securitySignOff, "FAILURE")]),
        CheckSuite(2, [Run("Build", "SUCCESS")], isCut: true),
      ]),
    Commit(
      testDescription: "a suite of the same workflow without an id",
      suites: [signOffSuite, CheckSuite(nil, workflow: 90, [Run("Build", "SUCCESS")], isCut: true)]),
    Commit(
      testDescription: "a suite of the same workflow as a failed run whose suite has no id",
      suites: [
        CheckSuite(nil, [Run(signOff, "FAILURE")]), CheckSuite(2, [Run("Build", "SUCCESS")], isCut: true),
      ]),
    Commit(
      testDescription: "a later suite, with the workflow and app of both suites unknown",
      suites: [
        CheckSuite(1, workflow: nil, app: nil, [Run(signOff, "FAILURE")]),
        CheckSuite(2, workflow: nil, app: nil, [Run("Build", "SUCCESS")], isCut: true),
      ]),
    Commit(
      testDescription: "a later suite of the same app whose workflow is unknown",
      suites: [signOffSuite, CheckSuite(91, workflow: nil, [Run("Build", "SUCCESS")], isCut: true)]),
    Commit(
      testDescription: "a later suite of the same workflow whose app is unknown",
      suites: [signOffSuite, CheckSuite(91, workflow: 90, app: nil, [Run("Build", "SUCCESS")], isCut: true)]),
    Commit(
      testDescription: "another app's suite that leaves out a cancelled run",
      suites: [
        signOffSuite,
        CheckSuite(91, workflow: nil, app: 101, [Run("Build", "SUCCESS")], unread: [Run("Lint", "CANCELLED")]),
      ]),
    Commit(
      testDescription: "another app's suite that leaves out another failed run",
      suites: [
        signOffSuite,
        CheckSuite(91, workflow: nil, app: 101, [Run("Build", "SUCCESS")], unread: [Run("Lint", "FAILURE")]),
      ]),
    Commit(
      testDescription: "another app's suite, with a failed run that only the count shows",
      suites: [signOffSuite, CheckSuite(91, workflow: nil, app: 101, [Run("Build", "SUCCESS")], isCut: true)],
      runCounts: ["FAILURE": 2]),
    // The other approval check failed only in suite 1, so the runs left out could hold its pass.
    Commit(
      testDescription: "a suite between two failures of one approval check, after the only failure of the other",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE"), Run(securitySignOff, "FAILURE")]),
        CheckSuite(2, [Run("Build", "SUCCESS")], isCut: true), CheckSuite(3, [Run(signOff, "FAILURE")]),
      ]),
    Commit(
      testDescription: "a suite after two failures of the approval check",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(2, [Run(signOff, "FAILURE")]),
        CheckSuite(3, [Run("Build", "SUCCESS")], isCut: true),
      ]),
    Commit(
      testDescription: "a suite between two failures, of which the later one has no id",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(2, [Run("Build", "SUCCESS")], isCut: true),
        CheckSuite(nil, [Run(signOff, "FAILURE")]),
      ]),
  ]

  @Test(arguments: ApprovalGapTests.unsafeCutRuns)
  func aRunListThatCouldHideAChangeGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == nil)
  }

  // MARK: Suites on a second page

  static let secondPages: [Commit] = [
    Commit(
      testDescription: "with other suites that passed", suites: [signOffSuite], secondPage: [passingSuite],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "with the failed approval check", suites: [passingSuite], secondPage: [signOffSuite],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "with the run that replaced a cancelled one",
      suites: [signOffSuite, CheckSuite(1, [Run("Lint", "CANCELLED")])],
      secondPage: [CheckSuite(2, [Run("Lint", "SUCCESS")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "with the later suite that replaced a cancelled run",
      suites: [signOffSuite, CheckSuite(1, [Run("Test (${{ matrix.package }})", "CANCELLED")])],
      secondPage: [CheckSuite(2, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "with the same counts in another order", suites: [signOffSuite], secondPage: [passingSuite],
      statuses: [("coverage", "SUCCESS"), (signOff, "FAILURE")], firstPageCountsReversed: true,
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "with a count of 0 that only the first page lists", suites: [signOffSuite],
      secondPage: [passingSuite], firstPageRunCounts: ["QUEUED": 0], firstPageStatusCounts: ["PENDING": 0],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
  ]

  @Test(arguments: ApprovalGapTests.secondPages)
  func aSecondPageCompletesTheGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == commit.gap)
  }

  static let refusedSecondPages: [Commit] = [
    Commit(
      testDescription: "the approval check's later pass", suites: [signOffSuite],
      secondPage: [CheckSuite(91, workflow: 90, [Run(signOff, "SUCCESS")])]),
    Commit(
      testDescription: "another failed run", suites: [signOffSuite],
      secondPage: [CheckSuite(1, [Run("Lint", "FAILURE")])]),
    Commit(
      testDescription: "a cancelled run without a replacement", suites: [signOffSuite],
      secondPage: [CheckSuite(1, [Run("Lint", "CANCELLED")])]),
    Commit(
      testDescription: "a later suite of the approval check's workflow whose run list is cut", suites: [signOffSuite],
      secondPage: [CheckSuite(91, workflow: 90, [Run("Build", "SUCCESS")], isCut: true)]),
    Commit(
      testDescription: "passed suites, and more suites after them", suites: [signOffSuite],
      secondPage: [passingSuite], isCut: true),
  ]

  @Test(arguments: ApprovalGapTests.refusedSecondPages)
  func aSecondPageThatBreaksTheProofGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == nil)
  }

  // MARK: Pages that show different checks

  /// A check changed between the two requests, so the runs of the first page can be out of date.
  static let changedBetweenPages: [Commit] = [
    Commit(
      testDescription: "the approval check's later run passed",
      suites: [signOffSuite, CheckSuite(91, workflow: 90, [Run(signOff, nil)])], secondPage: [passingSuite],
      runCounts: ["IN_PROGRESS": 0, "SUCCESS": 3], firstPageRunCounts: ["IN_PROGRESS": 1, "SUCCESS": 2]),
    Commit(
      testDescription: "a run ended", suites: [signOffSuite], secondPage: [passingSuite],
      firstPageRunCounts: ["IN_PROGRESS": 1]),
    Commit(
      testDescription: "another run failed", suites: [signOffSuite], secondPage: [passingSuite],
      runCounts: ["FAILURE": 2], firstPageRunCounts: ["FAILURE": 1]),
    Commit(
      testDescription: "a status passed", suites: [signOffSuite], secondPage: [passingSuite],
      statuses: [("coverage", "SUCCESS")], firstPageStatusCounts: ["SUCCESS": 0, "PENDING": 1]),
    Commit(
      testDescription: "the rollup state", suites: [signOffSuite], secondPage: [passingSuite],
      firstPageRollup: "PENDING"),
    Commit(
      testDescription: "a suite started", suites: [signOffSuite], secondPage: [passingSuite],
      firstPageSuiteCount: 1),
    // Suite 2 still ran at the first request. It failed before suite 4 started, and no count changed.
    Commit(
      testDescription: "a workflow run started after another one ended",
      suites: [
        CheckSuite(1, [Run("Lint", "CANCELLED")]),
        CheckSuite(2, status: "IN_PROGRESS", [Run(signOff, "FAILURE")]),
        CheckSuite(3, workflow: 11, [Run("Build", "CANCELLED")]),
      ],
      secondPage: [CheckSuite(4, workflow: 11, status: "QUEUED", [])], firstPageSuiteCount: 3),
  ]

  @Test(arguments: ApprovalGapTests.changedBetweenPages)
  func pagesThatShowDifferentChecksGiveNoRead(_ commit: Commit) {
    #expect(GitHub.parseFailedChecks(commit.pages, approvalChecks: configured) == nil)
  }

  static let lintFailedOnSecondPage = [CheckSuite(1, [Run("Lint", "FAILURE")])]
  static let changedBesideAnotherFailure: [Commit] = [
    Commit(
      testDescription: "a run ended", suites: [signOffSuite], secondPage: lintFailedOnSecondPage,
      firstPageRunCounts: ["IN_PROGRESS": 1]),
    // The read misses the run that failed, which the next read lists.
    Commit(
      testDescription: "a run of the first page failed",
      suites: [CheckSuite(90, workflow: 90, [Run(signOff, "FAILURE"), Run("Build", nil)])],
      secondPage: lintFailedOnSecondPage, runCounts: ["FAILURE": 3, "IN_PROGRESS": 0],
      firstPageRunCounts: ["FAILURE": 2, "IN_PROGRESS": 1]),
    Commit(
      testDescription: "a suite started", suites: [signOffSuite], secondPage: lintFailedOnSecondPage,
      firstPageSuiteCount: 1),
  ]

  /// The check that changed can't make the other failure pass.
  @Test(arguments: ApprovalGapTests.changedBesideAnotherFailure)
  func pagesThatShowDifferentChecksAndAnotherFailureGiveARead(_ commit: Commit) throws {
    let read = try Self.read(commit, configured)

    #expect(read.failed.map(\.name).sorted() == ["Lint", signOff])
    #expect(read.approval == nil)
  }

  // MARK: Pages that lack part of their suites

  /// A field of the commit that GitHub left out of a page, or answered as null, after a field error.
  struct Lost: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let path: [String]
    /// Whether the page has no such field. Otherwise the field is null.
    var isAbsent = false

    /// `json` without the field at `path`, whose items are keys and list indexes. An index after the end of a list adds
    /// a null item.
    func losing(_ json: JSON, _ path: ArraySlice<String>) -> JSON {
      guard let key = path.first else { return .null }
      if var list = json.array, let index = Int(key) {
        if list.indices.contains(index) {
          list[index] = losing(list[index], path.dropFirst())
        } else {
          list.append(.null)
        }
        return .array(list)
      }
      var object = json.object ?? [:]
      if path.count == 1, isAbsent {
        object[key] = nil
      } else {
        object[key] = losing(object[key] ?? .null, path.dropFirst())
      }
      return .object(object)
    }

    func page(_ page: JSON) -> JSON { losing(page, (["commits", "nodes", "0", "commit"] + path)[...]) }
  }

  static let firstSuite = ["checkSuites", "nodes", "0"]
  static let lost: [Lost] = [
    Lost(testDescription: "the suites", path: ["checkSuites"]),
    Lost(testDescription: "the list of suites", path: ["checkSuites", "nodes"], isAbsent: true),
    Lost(testDescription: "a suite", path: firstSuite),
    Lost(testDescription: "whether more suites follow", path: ["checkSuites", "pageInfo"], isAbsent: true),
    Lost(testDescription: "whether more suites follow, as null", path: ["checkSuites", "pageInfo", "hasNextPage"]),
    Lost(testDescription: "a suite's runs", path: firstSuite + ["all"]),
    Lost(testDescription: "a suite's list of runs", path: firstSuite + ["all", "nodes"], isAbsent: true),
    Lost(testDescription: "one of a suite's runs", path: firstSuite + ["all", "nodes", "0"]),
    Lost(testDescription: "whether more runs follow", path: firstSuite + ["all", "pageInfo"], isAbsent: true),
    Lost(testDescription: "whether more runs follow, as null", path: firstSuite + ["all", "pageInfo", "hasNextPage"]),
    Lost(testDescription: "a suite's failed runs", path: firstSuite + ["checkRuns"]),
    Lost(testDescription: "a suite's list of failed runs", path: firstSuite + ["checkRuns", "nodes"], isAbsent: true),
    Lost(testDescription: "one of a suite's failed runs", path: firstSuite + ["checkRuns", "nodes", "9"]),
  ]

  /// The approval check failed on the first page and passed on the second.
  static let passedOnSecondPage = Commit(
    testDescription: "passed again", suites: [signOffSuite],
    secondPage: [CheckSuite(91, workflow: 90, [Run(signOff, "SUCCESS")])])

  @Test(arguments: ApprovalGapTests.lost, [0, 1])
  func aPageThatLacksPartOfItsSuitesGivesNoRead(_ lost: Lost, _ index: Int) {
    var pages = Self.passedOnSecondPage.pages
    pages[index] = lost.page(pages[index])

    #expect(GitHub.parseFailedChecks(pages, approvalChecks: configured) == nil)
  }

  @Test(arguments: ApprovalGapTests.lost)
  func noPageIsReadAfterOneThatLacksPartOfItsSuites(_ lost: Lost) throws {
    let first = Self.passedOnSecondPage.pages[0]
    try #require(GitHub.nextSuites([first], approvalChecks: configured) == "cursor")

    #expect(GitHub.nextSuites([lost.page(first)], approvalChecks: configured) == nil)
  }

  @Test(arguments: ApprovalGapTests.lost)
  func anOnlyPageThatLacksPartOfItsSuitesGivesNoRead(_ lost: Lost) {
    let page = lost.page(Self.classified[0].pages[0])

    #expect(GitHub.parseFailedChecks([page], approvalChecks: configured) == nil)
  }

  /// A part that is missing can't make the other failure pass.
  @Test func aPageThatLacksPartOfItsSuitesAndListsAnotherFailureGivesARead() throws {
    let commit = Commit(
      testDescription: "another failure", suites: [Self.signOffSuite, CheckSuite(1, [Run("Lint", "FAILURE")])])
    let lost = Lost(testDescription: "a suite's failed runs", path: Self.firstSuite + ["checkRuns"])
    let page = lost.page(commit.pages[0])

    let read = try #require(GitHub.parseFailedChecks([page], approvalChecks: configured)).read

    #expect(read.failed.map(\.name) == ["Lint"])
    #expect(read.approval == nil)
  }

  /// Of those fields, the query asks for only the failed runs in a repo without approval checks.
  @Test(arguments: ApprovalGapTests.lost)
  func aRepoWithoutApprovalChecksReadsAPageWithoutThoseFields(_ lost: Lost) {
    let page = lost.page(Self.classified[0].pages[0])

    #expect(GitHub.parseFailedChecks([page], approvalChecks: []) != nil)
  }

  static let cursor = Lost(testDescription: "the cursor", path: ["checkSuites", "pageInfo", "endCursor"])

  @Test func aPageWithMoreSuitesAndNoCursorGivesNoRead() throws {
    let pages = Self.passedOnSecondPage.pages
    let first = Self.cursor.page(pages[0])
    try #require(GitHub.parseFailedChecks([pages[0]], approvalChecks: configured) != nil)

    #expect(GitHub.nextSuites([first], approvalChecks: configured) == nil)
    #expect(GitHub.parseFailedChecks([first], approvalChecks: configured) == nil)
    #expect(GitHub.parseFailedChecks([first, pages[1]], approvalChecks: configured) == nil)
  }

  /// GitHub gives no cursor for an empty list of suites.
  @Test func aLastPageWithoutACursorCompletesTheGap() throws {
    let commit = Self.secondPages[0]
    let pages = [commit.pages[0], Self.cursor.page(commit.pages[1])]

    let read = try #require(GitHub.parseFailedChecks(pages, approvalChecks: configured)).read

    #expect(read.approval == commit.gap)
  }

  // MARK: Cancelled runs

  /// Each cancelled run was replaced: a later suite of the same workflow, or of the same app when no workflow ran it,
  /// has a run of the same name that is not cancelled.
  static let replaced: [Commit] = [
    Commit(
      testDescription: "by a run that passed",
      suites: [CheckSuite(1, [Run("Lint", "CANCELLED")]), CheckSuite(2, [Run("Lint", "SUCCESS")]), signOffSuite],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "by a run that has not ended",
      suites: [CheckSuite(1, [Run("Lint", "CANCELLED")]), CheckSuite(2, [Run("Lint", nil)]), signOffSuite],
      gap: ApprovalGap(checks: [signOff], others: "PENDING")),
    Commit(
      testDescription: "by a later suite that the response lists first",
      suites: [signOffSuite, CheckSuite(2, [Run("Lint", "SUCCESS")]), CheckSuite(1, [Run("Lint", "CANCELLED")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "by a later suite of the same app, without a workflow",
      suites: [
        CheckSuite(1, workflow: nil, [Run("Lint", "CANCELLED")]),
        CheckSuite(2, workflow: nil, [Run("Lint", "SUCCESS")]), signOffSuite,
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "twice, by one later run",
      suites: [
        CheckSuite(1, [Run("Lint", "CANCELLED")]), CheckSuite(2, [Run("Lint", "CANCELLED")]),
        CheckSuite(3, [Run("Lint", "SUCCESS")]), signOffSuite,
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    // The cancelled run is no other check, so `others` stays nil.
    Commit(
      testDescription: "the approval check's own run, by one that failed",
      suites: [CheckSuite(1, [Run(signOff, "CANCELLED")]), CheckSuite(2, [Run(signOff, "FAILURE")])],
      gap: ApprovalGap(checks: [signOff], others: nil)),
    Commit(
      testDescription: "the approval check's own run, by a failed one that only the list of failed runs names",
      suites: [
        CheckSuite(1, [Run(signOff, "CANCELLED")]),
        CheckSuite(2, [Run("Build", "SUCCESS")], unread: [Run(signOff, "FAILURE")]),
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
  ]

  @Test(arguments: ApprovalGapTests.replaced)
  func aCancelledRunThatWasReplacedKeepsTheGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == commit.gap)
  }

  static let notReplaced: [Commit] = [
    Commit(testDescription: "no other run", suites: [CheckSuite(1, [Run("Lint", "CANCELLED")]), signOffSuite]),
    Commit(
      testDescription: "a run in the same suite",
      suites: [CheckSuite(1, [Run("Lint", "CANCELLED"), Run("Lint", "SUCCESS")]), signOffSuite]),
    Commit(
      testDescription: "a run in an earlier suite",
      suites: [CheckSuite(1, [Run("Lint", "SUCCESS")]), CheckSuite(2, [Run("Lint", "CANCELLED")]), signOffSuite]),
    Commit(
      testDescription: "a run of another workflow of the same app",
      suites: [
        CheckSuite(1, workflow: 10, [Run("Lint", "CANCELLED")]),
        CheckSuite(2, workflow: 11, [Run("Lint", "SUCCESS")]), signOffSuite,
      ]),
    Commit(
      testDescription: "a run of the same app without a workflow",
      suites: [
        CheckSuite(1, workflow: 10, [Run("Lint", "CANCELLED")]),
        CheckSuite(2, workflow: nil, [Run("Lint", "SUCCESS")]), signOffSuite,
      ]),
    Commit(
      testDescription: "a run of another app, without a workflow",
      suites: [
        CheckSuite(1, workflow: nil, app: 100, [Run("Lint", "CANCELLED")]),
        CheckSuite(2, workflow: nil, app: 101, [Run("Lint", "SUCCESS")]), signOffSuite,
      ]),
    Commit(
      testDescription: "a run in a suite whose workflow and app are both unknown",
      suites: [
        CheckSuite(1, workflow: nil, app: nil, [Run("Lint", "CANCELLED")]),
        CheckSuite(2, workflow: nil, app: nil, [Run("Lint", "SUCCESS")]), signOffSuite,
      ]),
    Commit(
      testDescription: "a run with another name",
      suites: [CheckSuite(1, [Run("Lint", "CANCELLED")]), CheckSuite(2, [Run("Unit tests", "SUCCESS")]), signOffSuite]),
    Commit(
      testDescription: "runs without a name",
      suites: [CheckSuite(1, [Run(nil, "CANCELLED")]), CheckSuite(2, [Run(nil, "SUCCESS")]), signOffSuite]),
    Commit(
      testDescription: "a later run that was cancelled too",
      suites: [CheckSuite(1, [Run("Lint", "CANCELLED")]), CheckSuite(2, [Run("Lint", "CANCELLED")]), signOffSuite]),
    Commit(
      testDescription: "one of two cancelled runs replaced",
      suites: [
        CheckSuite(1, [Run("Lint", "CANCELLED"), Run("Unit tests", "CANCELLED")]),
        CheckSuite(2, [Run("Lint", "SUCCESS")]), signOffSuite,
      ]),
    Commit(
      testDescription: "the approval check's newer run cancelled",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(2, [Run(signOff, "CANCELLED")])]),
    Commit(
      testDescription: "another workflow's failed run that only the list of failed runs names",
      suites: [
        CheckSuite(1, [Run(signOff, "CANCELLED")]),
        CheckSuite(2, workflow: 11, [Run("Build", "SUCCESS")], unread: [Run(signOff, "FAILURE")]),
      ]),
    Commit(
      testDescription: "an earlier failed run that only the list of failed runs names",
      suites: [
        CheckSuite(1, [Run("Build", "SUCCESS")], unread: [Run(signOff, "FAILURE")]),
        CheckSuite(2, [Run(signOff, "CANCELLED")]),
      ]),
    Commit(
      testDescription: "a cancelled run counted and not listed",
      suites: [CheckSuite(1, [Run("Lint", "CANCELLED")]), CheckSuite(2, [Run("Lint", "SUCCESS")]), signOffSuite],
      runCounts: ["CANCELLED": 2]),
    Commit(
      testDescription: "two cancelled runs listed and one counted",
      suites: [
        CheckSuite(1, [Run("Lint", "CANCELLED")]), CheckSuite(2, [Run("Lint", "CANCELLED")]),
        CheckSuite(3, [Run("Lint", "SUCCESS")]), signOffSuite,
      ],
      runCounts: ["CANCELLED": 1]),
    Commit(
      testDescription: "a cancelled run in a suite without an id",
      suites: [CheckSuite(nil, [Run("Lint", "CANCELLED")]), CheckSuite(2, [Run("Lint", "SUCCESS")]), signOffSuite]),
    Commit(
      testDescription: "a replacement in a suite without an id",
      suites: [CheckSuite(1, [Run("Lint", "CANCELLED")]), CheckSuite(nil, [Run("Lint", "SUCCESS")]), signOffSuite]),
  ]

  @Test(arguments: ApprovalGapTests.notReplaced)
  func aCancelledRunThatWasNotReplacedGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == nil)
  }

  // MARK: Cancelled runs that a later suite replaced under other names

  static let templateJob = "Test (${{ matrix.package }})"
  static let reusableJob = "caller / job"

  static let replacedBySuite: [Commit] = [
    Commit(
      testDescription: "a job with an unexpanded matrix name",
      suites: [
        CheckSuite(1, conclusion: "CANCELLED", [Run(templateJob, "CANCELLED")]),
        CheckSuite(2, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")]), signOffSuite,
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "a reusable workflow's job whose caller was skipped",
      suites: [
        CheckSuite(1, conclusion: "CANCELLED", [Run(reusableJob, "CANCELLED")]),
        CheckSuite(2, conclusion: "SUCCESS", [Run("caller", "SKIPPED")]), signOffSuite,
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "jobs of two cancelled suites",
      suites: [
        CheckSuite(1, conclusion: "CANCELLED", [Run(templateJob, "CANCELLED")]),
        CheckSuite(2, conclusion: "CANCELLED", [Run(reusableJob, "CANCELLED")]),
        CheckSuite(3, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")]), signOffSuite,
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "one job by its name and one by the suite",
      suites: [
        CheckSuite(1, conclusion: "CANCELLED", [Run("Lint", "CANCELLED"), Run(templateJob, "CANCELLED")]),
        CheckSuite(2, conclusion: "SUCCESS", [Run("Lint", "SUCCESS")]), signOffSuite,
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
  ]

  @Test(arguments: ApprovalGapTests.replacedBySuite)
  func aLaterSuiteThatPassedReplacesACancelledRun(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == commit.gap)
  }

  /// No count shows a running check, so only the suite's status can make the others pending.
  @Test(
    arguments: ["IN_PROGRESS", "QUEUED", "WAITING", "PENDING", "REQUESTED"],
    [[], [Run("Lint", "SUCCESS")]] as [[Run]])
  func aLaterSuiteThatHasNotCompletedLeavesTheOthersPending(_ status: String, _ runs: [Run]) throws {
    let commit = Commit(
      testDescription: status,
      suites: [
        CheckSuite(1, conclusion: "CANCELLED", [Run(Self.templateJob, "CANCELLED")]),
        CheckSuite(2, status: status, runs), Self.signOffSuite,
      ])

    #expect(try Self.read(commit, configured).approval == ApprovalGap(checks: [signOff], others: "PENDING"))
  }

  /// No count shows a running check. Suite 3 is a run of a workflow that has not completed, except in the last row.
  static let afterAReplacement: [Commit] = [
    Commit(
      testDescription: "a third run of the workflow, after a suite that passed replaced the cancelled run",
      suites: [
        CheckSuite(1, conclusion: "CANCELLED", [Run(templateJob, "CANCELLED")]),
        CheckSuite(2, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")]), CheckSuite(3, status: "IN_PROGRESS", []),
        signOffSuite,
      ],
      gap: ApprovalGap(checks: [signOff], others: "PENDING")),
    Commit(
      testDescription: "a third run of the workflow, after a run of the same name replaced the cancelled run",
      suites: [
        CheckSuite(1, [Run("Lint", "CANCELLED")]), CheckSuite(2, [Run("Lint", "SUCCESS")]),
        CheckSuite(3, status: "QUEUED", []), signOffSuite,
      ],
      gap: ApprovalGap(checks: [signOff], others: "PENDING")),
    Commit(
      testDescription: "a run that another event started, after a suite that passed replaced the cancelled run",
      suites: [
        CheckSuite(1, conclusion: "CANCELLED", [Run(templateJob, "CANCELLED")]),
        CheckSuite(2, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")]),
        CheckSuite(3, event: "workflow_dispatch", status: "IN_PROGRESS", []), signOffSuite,
      ],
      gap: ApprovalGap(checks: [signOff], others: "PENDING")),
    Commit(
      testDescription: "a run of another workflow, with no cancelled run",
      suites: [passingSuite, CheckSuite(3, workflow: 11, status: "IN_PROGRESS", []), signOffSuite],
      gap: ApprovalGap(checks: [signOff], others: "PENDING")),
    Commit(
      testDescription: "a run of a workflow, with no other check",
      suites: [CheckSuite(3, status: "WAITING", []), signOffSuite],
      gap: ApprovalGap(checks: [signOff], others: "PENDING")),
    // An app's suite without a workflow run can stay queued with no check run.
    Commit(
      testDescription: "an app's suite without a workflow, which is not a run of one",
      suites: [passingSuite, CheckSuite(3, workflow: nil, app: 101, status: "QUEUED", []), signOffSuite],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
  ]

  @Test(arguments: ApprovalGapTests.afterAReplacement)
  func aWorkflowRunThatHasNotCompletedLeavesTheOthersPending(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == commit.gap)
  }

  /// Suite 3 with `status`, whose response lacks the field at `path` of its workflow run. No count shows a running
  /// check.
  struct PartialWorkflowRun: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var workflow: Int? = 10
    var status: String? = "IN_PROGRESS"
    var path: [String] = []
    var others = "PENDING"
  }

  static let partialWorkflowRuns: [PartialWorkflowRun] = [
    PartialWorkflowRun(testDescription: "no workflow id", path: ["workflow", "databaseId"]),
    PartialWorkflowRun(testDescription: "no workflow", path: ["workflow"]),
    PartialWorkflowRun(testDescription: "no event", path: ["event"]),
    PartialWorkflowRun(testDescription: "no status", status: nil),
    PartialWorkflowRun(testDescription: "no status and no workflow id", status: nil, path: ["workflow", "databaseId"]),
    PartialWorkflowRun(
      testDescription: "no workflow id, completed", status: "COMPLETED", path: ["workflow", "databaseId"],
      others: "SUCCESS"),
    PartialWorkflowRun(testDescription: "no workflow run and no status", workflow: nil, status: nil, others: "SUCCESS"),
  ]

  @Test(arguments: ApprovalGapTests.partialWorkflowRuns)
  func aWorkflowRunThatLacksAFieldStillLeavesTheOthersPending(_ run: PartialWorkflowRun) throws {
    let commit = Commit(
      testDescription: run.testDescription,
      suites: [CheckSuite(3, workflow: run.workflow, status: run.status, []), Self.passingSuite, Self.signOffSuite])
    let lost = Lost(testDescription: run.testDescription, path: Self.firstSuite + ["workflowRun"] + run.path)
    let page = run.path.isEmpty ? commit.pages[0] : lost.page(commit.pages[0])

    let read = try #require(GitHub.parseFailedChecks([page], approvalChecks: configured)).read

    #expect(read.approval == ApprovalGap(checks: [signOff], others: run.others))
  }

  /// A cancelled run in suite 5, and `later`.
  static func cancelled(_ description: String, event: String? = "pull_request", _ later: CheckSuite) -> Commit {
    Commit(
      testDescription: description,
      suites: [
        CheckSuite(5, event: event, conclusion: "CANCELLED", [Run(templateJob, "CANCELLED")]), later, signOffSuite,
      ])
  }

  static let unsuccessful: [Commit] = (["CANCELLED", "FAILURE", "TIMED_OUT", "NEUTRAL", "SKIPPED", nil] as [String?])
    .map { conclusion in
      cancelled(
        "a later suite that completed with \(conclusion ?? "no conclusion")",
        CheckSuite(6, conclusion: conclusion, [Run("Test (core)", "SUCCESS")]))
    }

  static let notReplacedBySuite: [Commit] =
    unsuccessful + [
      cancelled("an earlier suite that passed", CheckSuite(4, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")])),
      cancelled("an earlier suite that has not completed", CheckSuite(4, status: "IN_PROGRESS", [])),
      cancelled("a suite without an id", CheckSuite(nil, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")])),
      cancelled(
        "a later suite of another event",
        CheckSuite(6, event: "workflow_dispatch", conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")])),
      cancelled(
        "a later suite of another event that has not completed",
        CheckSuite(6, event: "workflow_dispatch", status: "IN_PROGRESS", [])),
      cancelled(
        "a later suite, with both events unknown", event: nil,
        CheckSuite(6, event: nil, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")])),
      cancelled(
        "a later suite of another workflow",
        CheckSuite(6, workflow: 11, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")])),
      cancelled(
        "a later suite of another workflow that has not completed",
        CheckSuite(6, workflow: 11, status: "IN_PROGRESS", [])),
      cancelled(
        "a later suite without a status",
        CheckSuite(6, status: nil, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")])),
      Commit(
        testDescription: "a later suite of the same app, both without a workflow",
        suites: [
          CheckSuite(1, workflow: nil, conclusion: "CANCELLED", [Run(templateJob, "CANCELLED")]),
          CheckSuite(2, workflow: nil, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")]), signOffSuite,
        ]),
      Commit(
        testDescription: "a suite without an id that was cancelled",
        suites: [
          CheckSuite(nil, conclusion: "CANCELLED", [Run(templateJob, "CANCELLED")]),
          CheckSuite(2, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")]), signOffSuite,
        ]),
      Commit(
        testDescription: "a suite that passed before the last one was cancelled",
        suites: [
          CheckSuite(1, conclusion: "CANCELLED", [Run(templateJob, "CANCELLED")]),
          CheckSuite(2, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")]),
          CheckSuite(3, conclusion: "CANCELLED", [Run(templateJob, "CANCELLED")]), signOffSuite,
        ]),
    ]

  @Test(arguments: ApprovalGapTests.notReplacedBySuite)
  func aSuiteThatDoesNotReplaceACancelledRunGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == nil)
  }

  // MARK: Failed runs of an approval check that ran again

  /// The approval check's runs in suites 1, 2, and so on of one workflow, with `conclusions`.
  static func signOffRuns(_ conclusions: String?...) -> [CheckSuite] {
    conclusions.enumerated().map { CheckSuite($0.offset + 1, [Run(signOff, $0.element)]) }
  }

  static let stillFailed: [Commit] = [
    Commit(
      testDescription: "passed, then failed again", suites: signOffRuns("FAILURE", "SUCCESS", "FAILURE"),
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "a later run has not ended", suites: signOffRuns("FAILURE", nil),
      gap: ApprovalGap(checks: [signOff], others: "PENDING")),
    Commit(
      testDescription: "a later run was skipped", suites: signOffRuns("FAILURE", "SKIPPED"),
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "a later run was neutral", suites: signOffRuns("FAILURE", "NEUTRAL"),
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "another run in the same suite passed",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE"), Run(signOff, "SUCCESS")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "another workflow's later run passed",
      suites: [
        CheckSuite(1, workflow: 10, [Run(signOff, "FAILURE")]), CheckSuite(2, workflow: 11, [Run(signOff, "SUCCESS")]),
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "only the other approval check passed again",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE"), Run(securitySignOff, "FAILURE")]),
        CheckSuite(2, [Run(securitySignOff, "SUCCESS")]),
      ],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "the check passed again and its status failed", suites: signOffRuns("FAILURE", "SUCCESS"),
      statuses: [(signOff, "FAILURE")], gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "a run passed in a suite without an id, and the check's status failed",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(nil, [Run(signOff, "SUCCESS")])],
      statuses: [(signOff, "FAILURE")], gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "another workflow's run passed in a suite without an id",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(nil, workflow: 11, [Run(signOff, "SUCCESS")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "a run without a name passed in an earlier suite",
      suites: [CheckSuite(1, [Run(nil, "SUCCESS")]), CheckSuite(2, [Run(signOff, "FAILURE")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "a run without a name passed in a later suite of another workflow",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(2, workflow: 11, [Run(nil, "SUCCESS")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
  ]

  @Test(arguments: ApprovalGapTests.stillFailed)
  func anApprovalCheckThatHasNotPassedSinceItFailedKeepsTheGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == commit.gap)
  }

  static let passedAgain: [Commit] = [
    Commit(testDescription: "in a later suite", suites: signOffRuns("FAILURE", "SUCCESS")),
    Commit(testDescription: "after two failures", suites: signOffRuns("FAILURE", "FAILURE", "SUCCESS")),
    Commit(testDescription: "before a run that has not ended", suites: signOffRuns("FAILURE", "SUCCESS", nil)),
    Commit(
      testDescription: "in a later suite that the response lists first",
      suites: signOffRuns("FAILURE", "SUCCESS").reversed()),
    Commit(
      testDescription: "in a later suite of the same app, without a workflow",
      suites: [
        CheckSuite(1, workflow: nil, [Run(signOff, "FAILURE")]),
        CheckSuite(2, workflow: nil, [Run(signOff, "SUCCESS")]),
      ]),
    Commit(
      testDescription: "for a check that is no approval check, while the approval check fails",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE"), Run("Lint", "FAILURE")]), CheckSuite(2, [Run("Lint", "SUCCESS")]),
      ]),
  ]

  @Test(arguments: ApprovalGapTests.passedAgain)
  func aCheckThatPassedAgainGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == nil)
  }

  /// The response lists a pass of the approval check and lacks what would show that the pass came before the failure.
  static let unplacedPasses: [Commit] = [
    Commit(
      testDescription: "in a suite without an id",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(nil, [Run(signOff, "SUCCESS")])]),
    Commit(
      testDescription: "in a suite without an id, after a later failure that follows a cut suite",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(2, [Run("Build", "SUCCESS")], isCut: true),
        CheckSuite(3, [Run(signOff, "FAILURE")]), CheckSuite(nil, [Run(signOff, "SUCCESS")]),
      ]),
    Commit(
      testDescription: "after a failure in a suite without an id",
      suites: [CheckSuite(nil, [Run(signOff, "FAILURE")]), CheckSuite(2, [Run(signOff, "SUCCESS")])]),
    Commit(
      testDescription: "in a later suite without a workflow",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(2, workflow: nil, [Run(signOff, "SUCCESS")])]),
    Commit(
      testDescription: "in a later suite without an app",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(2, app: nil, [Run(signOff, "SUCCESS")])]),
    Commit(
      testDescription: "as a run without a name in a later suite",
      suites: [CheckSuite(1, [Run(signOff, "FAILURE")]), CheckSuite(2, [Run(nil, "SUCCESS")])]),
    Commit(
      testDescription: "for one of two failed approval checks",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE"), Run(securitySignOff, "FAILURE")]),
        CheckSuite(nil, [Run(signOff, "SUCCESS")]),
      ]),
  ]

  @Test(arguments: ApprovalGapTests.unplacedPasses)
  func aPassThatCouldFollowTheFailureGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == nil)
  }

  // MARK: The query

  /// The parser reads a missing field as nil or false, so no other test fails when the query stops asking for one.
  @Test func queryReadsTheFieldsThatTheGapNeeds() {
    let query = GitHub.failedChecksQuery.split(whereSeparator: \.isWhitespace).joined(separator: " ")

    for field in [
      "$after: String", "checkSuites(first: 100, after: $after)", "totalCount @include(if: $approval)",
      "pageInfo @include(if: $approval) { hasNextPage endCursor }", "databaseId @include(if: $approval)",
      "app @include(if: $approval) { databaseId }",
      "status @include(if: $approval) conclusion @include(if: $approval)",
      "workflowRun @include(if: $approval) { event workflow { databaseId } }",
      "all: checkRuns(first: 100) @include(if: $approval) { pageInfo { hasNextPage } nodes { name conclusion } }",
    ] {
      #expect(query.contains(field), "\(field)")
    }
  }

  // MARK: The rest of the read

  static let all: [Commit] = [
    classified, refused, cutRuns, unsafeCutRuns, secondPages, refusedSecondPages, replaced, notReplaced,
    replacedBySuite, afterAReplacement, notReplacedBySuite, stillFailed, passedAgain, unplacedPasses,
  ].flatMap { $0 }

  /// The Trunk rule reads `failed`, so a failed status in it would change repos without the setting.
  @Test func aFailedStatusStaysOutOfTheFailedRuns() throws {
    let commit = Commit(
      testDescription: "status", suites: [Self.passingSuite], statuses: [(signOff, "FAILURE")])

    let read = try Self.read(commit, configured)

    try #require(read.approval != nil)
    #expect(read.failed.isEmpty)
  }

  @Test(arguments: ApprovalGapTests.all)
  func theSettingChangesOnlyTheGap(_ commit: Commit) throws {
    var read = try Self.read(commit, configured)
    read.approval = nil

    #expect(try read == Self.read(commit, []))
  }

  // MARK: Wire format

  @Test func failedChecksRecordedBeforeTheGapHaveNone() throws {
    let read = try JSONCoding.decode(
      FailedChecks.self,
      from: #"{"failed": [{"name": "Lint", "conclusion": "FAILURE", "required": true}], "onlyCancelled": false}"#)

    #expect(read.approval == nil)
    #expect(read.failed.map(\.name) == ["Lint"])
  }

  @Test(arguments: ["SUCCESS", "PENDING", nil] as [String?])
  func aGapSurvivesARoundTrip(_ others: String?) throws {
    let read = FailedChecks(
      failed: [FailedCheck(name: signOff, conclusion: "FAILURE", required: true)], onlyCancelled: false,
      approval: ApprovalGap(checks: [signOff], others: others))

    #expect(try JSONCoding.convert(read, to: FailedChecks.self) == read)
  }
}
