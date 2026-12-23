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
    var runs: [Run]
    /// Whether the response leaves out more runs of the suite.
    var isCut = false

    init(_ id: Int?, workflow: Int? = 10, app: Int? = 100, _ runs: [Run]) {
      self.id = id
      self.workflow = workflow
      self.app = app
      self.runs = runs
    }

    var node: JSON {
      let app: JSON = self.app == nil ? .null : ["databaseId": number(self.app)]
      let workflowRun: JSON = workflow == nil ? .null : ["workflow": ["databaseId": number(workflow)]]
      let all = runs.map { run -> JSON in ["name": text(run.name), "conclusion": text(run.conclusion)] }
      let failed = runs.filter { GitHub.failingConclusions.contains($0.conclusion ?? "") }.map { run -> JSON in
        ["name": text(run.name), "conclusion": text(run.conclusion), "isRequired": true]
      }
      return [
        "databaseId": number(id), "app": app, "workflowRun": workflowRun,
        "all": ["pageInfo": ["hasNextPage": .bool(isCut)], "nodes": .array(all)],
        "checkRuns": ["nodes": .array(failed)],
      ]
    }
  }

  /// The head commit of a failed checks response. The counts are those of the runs and statuses that it lists, unless
  /// `runCounts` or `statusCounts` replaces some of them.
  struct Commit: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var rollup = "FAILURE"
    var suites: [CheckSuite] = []
    /// Whether the response leaves out more suites.
    var isCut = false
    var statuses: [(context: String, state: String)] = []
    var runCounts: [String: Int] = [:]
    var statusCounts: [String: Int] = [:]
    var gap: ApprovalGap?

    var node: JSON {
      let runs = counts(suites.flatMap(\.runs).map { $0.conclusion ?? "IN_PROGRESS" }, runCounts)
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
            "statusContextCountsByState": counts(statuses.map(\.state), statusCounts),
          ],
        ],
        "checkSuites": ["pageInfo": ["hasNextPage": .bool(isCut)], "nodes": .array(suites.map(\.node))],
      ]
      return ["id": "PR_42", "commits": ["nodes": [["commit": commit]]]]
    }

    private func counts(_ states: [String], _ replaced: [String: Int]) -> JSON {
      let listed = Dictionary(states.map { ($0, 1) }, uniquingKeysWith: +)
      return .array(
        listed.merging(replaced) { $1 }.sorted { $0.key < $1.key }.map {
          ["state": .string($0.key), "count": number($0.value)]
        })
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
  ]

  @Test(arguments: ApprovalGapTests.refused)
  func aReadThatCannotShowThatOnlyApprovalChecksFailGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == nil)
  }

  @Test(arguments: [[], [securitySignOff]] as [[String]])
  func aRepoThatDoesNotNameTheFailedCheckGetsNoGap(_ approvalChecks: [String]) throws {
    #expect(try Self.read(Self.classified[0], approvalChecks).approval == nil)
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

  // MARK: Failed runs of an approval check that ran again

  /// The approval check's runs in suites 1, 2, and so on of one workflow, with `conclusions`.
  static func signOffRuns(_ conclusions: String?...) -> [CheckSuite] {
    conclusions.enumerated().map { CheckSuite($0.offset + 1, [Run(signOff, $0.element)]) }
  }

  /// A suite whose response leaves out some of its runs.
  static let cutSuite: CheckSuite = {
    var suite = CheckSuite(2, [Run("Lint", "SUCCESS")])
    suite.isCut = true
    return suite
  }()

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

  /// A suite or run that the response leaves out could hold the run that passed.
  static let cut: [Commit] = [
    Commit(testDescription: "more suites", suites: [passingSuite, signOffSuite], isCut: true),
    Commit(testDescription: "more runs in a suite", suites: [signOffSuite, cutSuite]),
  ]

  @Test(arguments: ApprovalGapTests.cut)
  func aResponseThatLeavesOutRunsGivesNoGap(_ commit: Commit) throws {
    #expect(try Self.read(commit, configured).approval == nil)
  }

  // MARK: The rest of the read

  static let all: [Commit] = classified + refused + replaced + notReplaced + stillFailed + passedAgain + cut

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
