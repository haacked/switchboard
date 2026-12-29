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
    /// The check's own text, which only the list of failed runs has.
    var title: String?
    var summary: String?

    init(_ name: String?, _ conclusion: String?, title: String? = nil, summary: String? = nil) {
      self.name = name
      self.conclusion = conclusion
      self.title = title
      self.summary = summary
    }

    /// A failed run that reports that it waits for `owner`.
    static func waiting(for owner: String, name: String = signOff) -> Run {
      Run(
        name, "FAILURE", title: "Needs approval from \(owner) (required in owners.yaml)",
        summary: ownerSummary([OwnerRow(owner)]))
    }
  }

  struct CheckSuite: Sendable {
    var id: Int?
    /// nil for a suite that no workflow run made.
    var workflow: Int?
    var app: Int?
    var event: String?
    var status: String
    /// nil by default also in a completed suite, so that only a test that sets it uses the suite's own result.
    var conclusion: String?
    var runs: [Run]
    /// Whether the response leaves out more runs of the suite.
    var isCut: Bool
    /// Runs that GitHub counts and the list of all runs leaves out. The list of failed runs still has the failed ones.
    var unread: [Run]
    /// Whether the suite's workflow run has no workflow id.
    var lacksWorkflowId = false

    init(
      _ id: Int?, workflow: Int? = 10, app: Int? = 100, event: String? = "pull_request",
      status: String = "COMPLETED", conclusion: String? = nil, _ runs: [Run], isCut: Bool = false, unread: [Run] = []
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

    var withoutWorkflowId: CheckSuite {
      var suite = self
      suite.lacksWorkflowId = true
      return suite
    }

    var node: JSON {
      let app: JSON = self.app == nil ? .null : ["databaseId": number(self.app)]
      let workflowRun: JSON =
        workflow == nil
        ? .null : ["event": text(event), "workflow": ["databaseId": lacksWorkflowId ? .null : number(workflow)]]
      let all = runs.map { run -> JSON in ["name": text(run.name), "conclusion": text(run.conclusion)] }
      let failed = (runs + unread).filter { GitHub.failingConclusions.contains($0.conclusion ?? "") }.map {
        run -> JSON in
        [
          "name": text(run.name), "conclusion": text(run.conclusion), "isRequired": true, "title": text(run.title),
          "summary": text(run.summary),
        ]
      }
      return [
        "databaseId": number(id), "app": app, "status": .string(status), "conclusion": text(conclusion),
        "workflowRun": workflowRun,
        "all": ["pageInfo": ["hasNextPage": .bool(isCut)], "nodes": .array(all)],
        "checkRuns": ["nodes": .array(failed)],
      ]
    }
  }

  /// The head commit of a failed checks response. The counts are those of its suites, runs, and statuses, unless
  /// `suiteCount`, `runCounts`, or `statusCounts` replaces some of them.
  struct Commit: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var rollup = "FAILURE"
    /// The first suites of the commit, which every response lists.
    var suites: [CheckSuite] = []
    /// The last suites of the commit, which only a response with `$bothEnds` lists.
    var last: [CheckSuite]?
    /// nil for a response without the number of suites.
    var suiteCount: Int??
    var statuses: [(context: String, state: String)] = []
    var runCounts: [String: Int] = [:]
    var statusCounts: [String: Int] = [:]
    var gap: ApprovalGap?

    /// The suites at both ends, each once. A suite without an id is in one list only.
    var distinct: [CheckSuite] {
      var seen: Set<Int> = []
      return (suites + (last ?? [])).filter { suite in suite.id.map { seen.insert($0).inserted } ?? true }
    }

    /// The PR node of the response.
    var node: JSON {
      let counted = distinct.flatMap { $0.runs + $0.unread }
      let contexts = statuses.map { status -> JSON in
        ["context": .string(status.context), "state": .string(status.state)]
      }
      var commit: [String: JSON] = [
        "oid": .string(samplePRHead), "status": statuses.isEmpty ? .null : ["contexts": .array(contexts)],
        "statusCheckRollup": [
          "state": .string(rollup),
          "contexts": [
            "checkRunCountsByState": counts(counted.map { $0.conclusion ?? "IN_PROGRESS" }, runCounts),
            "statusContextCountsByState": counts(statuses.map(\.state), statusCounts),
          ],
        ],
        "checkSuites": ["totalCount": number(suiteCount ?? distinct.count), "nodes": .array(suites.map(\.node))],
      ]
      if let last { commit["lastSuites"] = ["nodes": .array(last.map(\.node))] }
      return ["id": "PR_42", "commits": ["nodes": [["commit": .object(commit)]]]]
    }

    private func counts(_ states: [String], _ replaced: [String: Int]) -> JSON {
      let listed = Dictionary(states.map { ($0, 1) }, uniquingKeysWith: +)
      let sorted = listed.merging(replaced) { $1 }.sorted { $0.key < $1.key }
      return .array(sorted.map { ["state": .string($0.key), "count": number($0.value)] })
    }
  }

  static func read(_ commit: Commit, _ approvalChecks: [String]) throws -> FailedChecks {
    try #require(GitHub.parseFailedChecks(commit.node, approvalChecks: approvalChecks)).read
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
      testDescription: "more suites than the response lists", suites: [passingSuite, signOffSuite], suiteCount: 3),
    Commit(
      testDescription: "fewer suites than the response lists", suites: [passingSuite, signOffSuite], suiteCount: 1),
    Commit(testDescription: "no number of suites", suites: [passingSuite, signOffSuite], suiteCount: .some(nil)),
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
      testDescription: "a later suite of the same workflow, without an app",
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
  ]

  @Test(arguments: ApprovalGapTests.unsafeCutRuns)
  func aRunListThatCouldHideAChangeGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == nil)
  }

  // MARK: Commits with more than 100 suites

  /// Suites `ids` of as many workflows, each with one run that passed.
  static func passing(_ ids: ClosedRange<Int>) -> [CheckSuite] {
    ids.map { CheckSuite($0, workflow: 1000 + $0, [Run("Build", "SUCCESS")]) }
  }

  /// A commit with suites 1 to `count`, and `signOffSuite` in place of suite 90. The response lists the first 100,
  /// and the last 100 when `bothEnds`. `changed` replaces suites by their ids. The counts cover every suite.
  static func large(
    _ description: String, _ count: Int, bothEnds: Bool = true, changed: [CheckSuite] = [], gap: ApprovalGap? = nil
  ) -> Commit {
    let changed = Dictionary(([signOffSuite] + changed).map { ($0.id, $0) }) { $1 }
    let all = passing(1...count).map { changed[$0.id] ?? $0 }
    let conclusions = all.flatMap { $0.runs + $0.unread }.map { ($0.conclusion ?? "IN_PROGRESS", 1) }
    return Commit(
      testDescription: description, suites: Array(all.prefix(100)), last: bothEnds ? Array(all.suffix(100)) : nil,
      suiteCount: count, runCounts: Dictionary(conclusions, uniquingKeysWith: +), gap: gap)
  }

  static let signOffGap = ApprovalGap(checks: [signOff], others: "SUCCESS")
  static let bothEnds: [Commit] = [
    large("100 suites in one list", 100, bothEnds: false, gap: signOffGap),
    large("100 suites in both lists", 100, gap: signOffGap),
    large("101 suites, with the failed run in both lists", 101, gap: signOffGap),
    large("200 suites", 200, gap: signOffGap),
    large(
      "150 suites, with the failed run in the last 100 only", 150,
      changed: [passing(90...90)[0], CheckSuite(140, workflow: 90, [Run(signOff, "FAILURE")])], gap: signOffGap),
    large(
      "150 suites, with a cancelled run and the run that replaced it in different lists", 150,
      changed: [CheckSuite(20, [Run("Lint", "CANCELLED")]), CheckSuite(140, [Run("Lint", "SUCCESS")])],
      gap: signOffGap),
    large("101 suites in the first list only", 101, bothEnds: false),
    large("201 suites", 201),
    large("500 suites", 500),
    large(
      "150 suites, with the approval check's later pass in the last 100", 150,
      changed: [CheckSuite(140, workflow: 90, [Run(signOff, "SUCCESS")])]),
    large(
      "150 suites, with a later suite of the approval check in the last 100 whose run list is cut", 150,
      changed: [CheckSuite(140, workflow: 90, [Run("Build", "SUCCESS")], unread: [Run(signOff, "SUCCESS")])]),
    large(
      "150 suites, with another failed run in the last 100", 150, changed: [CheckSuite(140, [Run("Lint", "FAILURE")])]),
    large(
      "150 suites, with a cancelled run in the last 100 that nothing replaced", 150,
      changed: [CheckSuite(140, [Run("Lint", "CANCELLED")])]),
  ]

  /// The count of failed runs equals the listed ones only when a suite in both lists counts once.
  @Test(arguments: ApprovalGapTests.bothEnds)
  func theGapNeedsEverySuiteOnce(_ commit: Commit) throws {
    let read = try Self.read(commit, configured)

    #expect(read.approval == commit.gap)
    #expect(read.failed.filter { $0.name == signOff }.count == 1)
  }

  /// A first response, and whether the poller then asks for both ends.
  static let firstResponses: [(Commit, [String], Bool)] = [
    (large("101 suites", 101, bothEnds: false), configured, true),
    (large("200 suites", 200, bothEnds: false), configured, true),
    (
      large(
        "150 suites, with the failed run after the first 100", 150, bothEnds: false,
        changed: [passing(90...90)[0], CheckSuite(140, workflow: 90, [Run(signOff, "FAILURE")])]),
      configured, true
    ),
    (large("100 suites", 100, bothEnds: false), configured, false),
    (large("201 suites", 201, bothEnds: false), configured, false),
    (large("101 suites in a repo without approval checks", 101, bothEnds: false), [], false),
    (
      large("another failed run", 101, bothEnds: false, changed: [CheckSuite(20, [Run("Lint", "FAILURE")])]),
      configured, false
    ),
    (
      large(
        "an approval check that timed out", 101, bothEnds: false, changed: [CheckSuite(90, [Run(signOff, "TIMED_OUT")])]
      ),
      configured, false
    ),
    (
      large("only a cancelled run", 101, bothEnds: false, changed: [CheckSuite(90, [Run("Lint", "CANCELLED")])]),
      configured, false
    ),
    (
      large(
        "a workflow run without a workflow id", 101, bothEnds: false, changed: [CheckSuite(20, []).withoutWorkflowId]),
      configured, false
    ),
    (
      large(
        "a cancelled run in a suite without a source", 101, bothEnds: false,
        changed: [sourceless([Run("Scan", "CANCELLED")])]), configured, false
    ),
  ]

  @Test(arguments: ApprovalGapTests.firstResponses)
  func bothEndsAreReadOnlyWhileAGapIsPossible(_ commit: Commit, _ approvalChecks: [String], _ expected: Bool) {
    #expect(GitHub.needsBothEnds(commit.node, approvalChecks: approvalChecks) == expected)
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
      testDescription: "a run with another name",
      suites: [CheckSuite(1, [Run("Lint", "CANCELLED")]), CheckSuite(2, [Run("Unit tests", "SUCCESS")]), signOffSuite]),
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
      Commit(
        testDescription: "a later suite of the same app, both without a workflow",
        suites: [
          CheckSuite(1, workflow: nil, conclusion: "CANCELLED", [Run(templateJob, "CANCELLED")]),
          CheckSuite(2, workflow: nil, conclusion: "SUCCESS", [Run("Test (core)", "SUCCESS")]), signOffSuite,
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

  // MARK: The owners that the failed runs report

  static let platformRun = Run.waiting(for: "@acme/platform")
  static let dataRun = Run.waiting(for: "@acme/data")
  /// A failed run whose table is valid and whose title gives no owners.
  static let unreadableRun = Run(
    signOff, "FAILURE", title: "Cannot check the required approvals: the request timed out",
    summary: ownerSummary([OwnerRow("@acme/platform")]))

  /// Each commit has a gap, and `ownerLines` of the gap's owners.
  static let reported: [(Commit, [String]?)] = [
    (
      Commit(testDescription: "one failed run", suites: [passingSuite, CheckSuite(1, [platformRun])]),
      ["@acme/platform: waiting"]
    ),
    (
      Commit(
        testDescription: "two failed runs, of which the later one counts",
        suites: [CheckSuite(1, [platformRun]), CheckSuite(2, [dataRun])]),
      ["@acme/data: waiting"]
    ),
    (
      Commit(
        testDescription: "two failed runs, with the later one first in the response",
        suites: [CheckSuite(2, [dataRun]), CheckSuite(1, [platformRun])]),
      ["@acme/data: waiting"]
    ),
    (
      Commit(
        testDescription: "a run that failed again after a pass",
        suites: [CheckSuite(1, [platformRun]), CheckSuite(2, [Run(signOff, "SUCCESS")]), CheckSuite(3, [dataRun])]),
      ["@acme/data: waiting"]
    ),
    (
      Commit(
        testDescription: "a later run that has not ended",
        suites: [CheckSuite(1, [platformRun]), CheckSuite(2, [Run(signOff, nil)])]),
      ["@acme/platform: waiting"]
    ),
    (
      Commit(
        testDescription: "a failed run that only the list of failed runs names",
        suites: [CheckSuite(1, [Run("Build", "SUCCESS")], unread: [platformRun])]),
      ["@acme/platform: waiting"]
    ),
    (
      Commit(
        testDescription: "two approval checks",
        suites: [CheckSuite(1, [platformRun, .waiting(for: "@acme/data", name: securitySignOff)])]),
      ["@acme/data: waiting", "@acme/platform: waiting"]
    ),
    (
      Commit(
        testDescription: "two approval checks, of which one passed again",
        suites: [
          CheckSuite(1, [platformRun, .waiting(for: "@acme/data", name: securitySignOff)]),
          CheckSuite(2, [Run(signOff, "SUCCESS")]),
        ]),
      ["@acme/data: waiting"]
    ),
    (
      Commit(
        testDescription: "a later run that gives no owners, after one that does",
        suites: [CheckSuite(1, [platformRun]), CheckSuite(2, [unreadableRun])]), nil
    ),
    (
      Commit(
        testDescription: "two approval checks, of which one gives no owners",
        suites: [CheckSuite(1, [unreadableRun, .waiting(for: "@acme/data", name: securitySignOff)])]),
      ["@acme/data: waiting"]
    ),
    (
      Commit(
        testDescription: "a later suite whose run list is cut, beside a failed status",
        suites: [CheckSuite(1, [platformRun]), CheckSuite(2, [Run("Build", "SUCCESS")], isCut: true)],
        statuses: [(signOff, "FAILURE")]), nil
    ),
    (Commit(testDescription: "a run without a title or summary", suites: [signOffSuite]), nil),
    (Commit(testDescription: "a failed status", suites: [passingSuite], statuses: [(signOff, "FAILURE")]), nil),
    (
      Commit(
        testDescription: "a failed status whose check passed again",
        suites: [CheckSuite(1, [platformRun]), CheckSuite(2, [Run(signOff, "SUCCESS")])],
        statuses: [(signOff, "FAILURE")]), nil
    ),
  ]

  @Test(arguments: ApprovalGapTests.reported)
  func theGapHasTheOwnersOfTheChecksThatStillFail(_ commit: Commit, _ owners: [String]?) throws {
    let gap = try #require(try Self.read(commit, configured).approval)

    #expect(ownerLines(gap.owners) == owners)
  }

  // MARK: Suites that the response does not place

  /// A response without errors has these ids. sbd checks them once, so that no later rule compares a missing id.
  static let unplaced: [Commit] = [
    Commit(
      testDescription: "the failed suite has no id", suites: [CheckSuite(nil, workflow: 90, [Run(signOff, "FAILURE")])]),
    Commit(
      testDescription: "a suite that passed has no id",
      suites: [signOffSuite, CheckSuite(nil, workflow: 80, [Run("Lint", "SUCCESS")])]),
    // With an id, the pass in the failure's own suite leaves the check failed.
    Commit(
      testDescription: "a suite without an id fails and passes the approval check",
      suites: [CheckSuite(nil, [Run(signOff, "FAILURE"), Run(signOff, "SUCCESS")])]),
    Commit(
      testDescription: "a workflow run that passed has no workflow id",
      suites: [signOffSuite, passingSuite.withoutWorkflowId]),
    Commit(
      testDescription: "a run that passed has no name",
      suites: [signOffSuite, CheckSuite(80, workflow: 80, [Run(nil, "SUCCESS")])]),
    // Suites 1 and 2 can be of two workflows, so suite 2 does not show that the check passed again.
    Commit(
      testDescription: "the approval check's failed and passed workflow runs have no workflow id",
      suites: [
        CheckSuite(1, [Run(signOff, "FAILURE")]).withoutWorkflowId,
        CheckSuite(2, [Run(signOff, "SUCCESS")]).withoutWorkflowId,
        CheckSuite(3, workflow: 11, [Run(securitySignOff, "FAILURE")]),
      ]),
  ]

  /// Each commit has one suite with no workflow run and no app. No suite is later than it, and it is later than none.
  static func sourceless(_ runs: [Run], status: String = "COMPLETED", isCut: Bool = false) -> CheckSuite {
    CheckSuite(95, workflow: nil, app: nil, status: status, runs, isCut: isCut)
  }

  static let withoutASource: [Commit] = [
    Commit(
      testDescription: "runs that passed", suites: [signOffSuite, sourceless([Run("Scan", "SUCCESS")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "a run with the approval check's name that passed",
      suites: [signOffSuite, sourceless([Run(signOff, "SUCCESS")])],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "more runs than the response lists",
      suites: [signOffSuite, sourceless([Run("Scan", "SUCCESS")], isCut: true)],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(
      testDescription: "no run, and a status that never completes",
      suites: [signOffSuite, passingSuite, sourceless([], status: "QUEUED")],
      gap: ApprovalGap(checks: [signOff], others: "SUCCESS")),
    Commit(testDescription: "the approval check's failed run", suites: [sourceless([Run(signOff, "FAILURE")])]),
    Commit(
      testDescription: "a failed run that only the list of failed runs names",
      suites: [CheckSuite(95, workflow: nil, app: nil, [Run("Scan", "SUCCESS")], unread: [Run(signOff, "FAILURE")])]),
    Commit(
      testDescription: "a cancelled run, and a later suite without a source that ran it again",
      suites: [
        signOffSuite, sourceless([Run("Scan", "CANCELLED")]),
        CheckSuite(96, workflow: nil, app: nil, [Run("Scan", "SUCCESS")]),
      ]),
  ]

  @Test(arguments: ApprovalGapTests.unplaced + ApprovalGapTests.withoutASource)
  func aSuiteIsPlacedByItsIdsOrGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == commit.gap)
  }

  // MARK: The query

  /// The parser reads a missing field as nil or false, so no other test fails when the query stops asking for one.
  @Test func queryReadsTheFieldsThatTheGapNeeds() {
    let query = GitHub.failedChecksQuery.split(whereSeparator: \.isWhitespace).joined(separator: " ")

    for field in [
      "$bothEnds: Boolean = false", "checkSuites(first: 100) { totalCount @include(if: $approval) nodes {",
      "lastSuites: checkSuites(last: 100) @include(if: $bothEnds) { nodes {", "databaseId @include(if: $approval)",
      "app @include(if: $approval) { databaseId }",
      "status @include(if: $approval) conclusion @include(if: $approval)",
      "workflowRun @include(if: $approval) { event workflow { databaseId } }",
      "all: checkRuns(first: 100) @include(if: $approval) { pageInfo { hasNextPage } nodes { name conclusion } }",
      "title @include(if: $approval)", "summary @include(if: $approval)",
    ] {
      #expect(query.contains(field), "\(field)")
    }
  }

  // MARK: The rest of the read

  static let all: [Commit] = [
    classified, refused, cutRuns, unsafeCutRuns, bothEnds, unplaced, withoutASource, replaced, notReplaced,
    replacedBySuite, afterAReplacement, notReplacedBySuite, stillFailed, passedAgain,
    reported.map(\.0),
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

  @Test func aGapRecordedBeforeItsOwnersHasNone() throws {
    let gap = try JSONCoding.decode(ApprovalGap.self, from: #"{"checks": ["Team sign-off"], "others": "SUCCESS"}"#)

    #expect(gap == ApprovalGap(checks: [signOff], others: "SUCCESS"))
    #expect(gap.owners == nil)
  }

  @Test(arguments: ["SUCCESS", "PENDING", nil] as [String?])
  func aGapSurvivesARoundTrip(_ others: String?) throws {
    let read = FailedChecks(
      failed: [FailedCheck(name: signOff, conclusion: "FAILURE", required: true)], onlyCancelled: false,
      approval: ApprovalGap(
        checks: [signOff], others: others, owners: [CodeOwnerGroup(owners: ["@acme/platform"], approved: false)]))

    #expect(try JSONCoding.convert(read, to: FailedChecks.self) == read)
  }
}
