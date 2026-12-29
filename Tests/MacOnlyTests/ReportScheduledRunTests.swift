import Foundation
import SwitchboardCore
import Testing

private let passing = ["changes": "success", "swift-test": "success", "gui-test": "success"]
private let skipped = ["changes": "success", "swift-test": "skipped", "gui-test": "skipped"]

/// Runs bin/lib/report-scheduled-run for run 100 of o/r at abc123, whose jobs have the given results, and returns the
/// `gh` commands other than its lookups. The stub `gh` applies the script's own --jq filters to the open issues and
/// the runs. It fails for any other lookup.
private func report(
  _ results: [String: String], issues: String = "[]", runs: [Int] = [100], passedAtCommit: [String] = [],
  failing: String = "none"
) throws -> (result: CommandResult, calls: [String]) {
  let needs = results.map { "\"\($0)\": {\"result\": \"\($1)\", \"outputs\": {}}" }.joined(separator: ", ")
  let runs = runs.map { "{\"id\": \($0)}" }.joined(separator: ", ")
  let passed = passedAtCommit.map { "{\"event\": \"\($0)\"}" }.joined(separator: ", ")
  let result = try runWithGh(
    "bin/lib/report-scheduled-run", ["o/r", "100", "abc123"],
    gh: """
      [ "$1" = api ] || { echo "call: $*"; exit; }
      case "$2" in
      \(failing)) exit 1 ;;
      "repos/o/r/issues?state=open&creator=github-actions%5Bbot%5D&per_page=100") body='\(issues)' ;;
      "repos/o/r/actions/workflows/test.yml/runs?event=schedule") body='{"workflow_runs": [\(runs)]}' ;;
      "repos/o/r/actions/workflows/test.yml/runs?head_sha=abc123&status=success") body='{"workflow_runs": [\(passed)]}' ;;
      *) exit 64 ;;
      esac
      jq -r "$4" <<<"$body"
      """, input: Data("{\(needs)}".utf8))
  let calls = result.stdout.split(separator: "\n").filter { $0.hasPrefix("call: ") }.map { String($0.dropFirst(6)) }
  return (result, calls)
}

private let openIssue = """
  [{"number": 6, "title": "Another issue"}, {"number": 7, "title": "The scheduled test run fails on main"}]
  """
private let link = "[The scheduled run](https://github.com/o/r/actions/runs/100)"

@Suite(.blocking(timeLimit: .seconds(60))) struct ReportScheduledRunTests {
  @Test func aRunWhoseJobsAllPassedClosesTheOpenIssue() throws {
    let (result, calls) = try report(passing, issues: openIssue, runs: [100, 99])

    #expect(result.status == 0, "\(result.stderr)")
    #expect(calls == ["issue close 7 --repo o/r --comment \(link) passed at abc123."])
  }

  @Test func aPassingRunWithNoOpenIssueChangesNothing() throws {
    let (result, calls) = try report(passing, issues: "[{\"number\": 6, \"title\": \"Another issue\"}]")

    #expect(result.status == 0, "\(result.stderr)")
    #expect(calls.isEmpty)
  }

  /// A rerun of an old run can pass after a later run failed.
  @Test func aPassingRunWithALaterScheduledRunLeavesTheIssueOpen() throws {
    let (result, calls) = try report(passing, issues: openIssue, runs: [101, 100])

    #expect(result.status == 0, "\(result.stderr)")
    #expect(calls.isEmpty)
  }

  /// A PR run can pass without running a macOS job.
  @Test(arguments: [skipped, passing.merging(["gui-test": "skipped"]) { $1 }], [[], ["pull_request"]])
  func aRunThatSkippedAJobLeavesTheIssueOpen(_ results: [String: String], _ passed: [String]) throws {
    let (result, calls) = try report(results, issues: openIssue, passedAtCommit: passed)

    #expect(result.status == 0, "\(result.stderr)")
    #expect(calls.isEmpty)
  }

  /// A manual run reports nothing. The next scheduled run at its commit skips the jobs.
  @Test func aRunThatSkippedItsJobsAfterAFullRunPassedClosesTheIssue() throws {
    let (result, calls) = try report(skipped, issues: openIssue, passedAtCommit: ["workflow_dispatch"])

    #expect(result.status == 0, "\(result.stderr)")
    #expect(
      calls == [
        "issue close 7 --repo o/r --comment \(link) skipped its jobs, because a full run already passed at abc123."
      ])
  }

  @Test(arguments: ["failure", "cancelled"])
  func aFailedRunCommentsOnTheOpenIssue(_ outcome: String) throws {
    let results = passing.merging(["swift-test": outcome]) { $1 }
    let (result, calls) = try report(results, issues: openIssue)

    #expect(result.status == 0, "\(result.stderr)")
    #expect(calls == ["issue comment 7 --repo o/r --body \(link) failed at abc123: swift-test (\(outcome))."])
  }

  @Test func aFailedRunWithNoOpenIssueOpensOne() throws {
    let (result, calls) = try report(["changes": "failure", "swift-test": "skipped", "gui-test": "skipped"])

    #expect(result.status == 0, "\(result.stderr)")
    #expect(
      calls == [
        "issue create --repo o/r --title The scheduled test run fails on main --assignee o"
          + " --body \(link) failed at abc123: changes (failure). The next scheduled run that passes closes this issue."
      ])
  }

  @Test func aFailedLookupOfTheFullRunLeavesTheIssueOpen() throws {
    let (result, calls) = try report(
      skipped, issues: openIssue, passedAtCommit: ["schedule"], failing: "*head_sha*")

    #expect(result.status == 0, "\(result.stderr)")
    #expect(calls.isEmpty)
  }

  @Test(arguments: ["*/issues*", "*/runs*"])
  func aFailedLookupClosesNothing(_ lookup: String) throws {
    let (result, calls) = try report(passing, issues: openIssue, failing: lookup)

    #expect(result.status != 0)
    #expect(calls.isEmpty)
  }
}
