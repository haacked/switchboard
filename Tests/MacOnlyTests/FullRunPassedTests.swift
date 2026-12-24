import Foundation
import SwitchboardCore
import Testing

/// Runs bin/lib/full-run-passed with a `gh` that answers with runs of the given events. The stub applies the script's
/// own --jq filter to the answer. It fails for any request but the passing runs of test.yml at the commit.
private func fullRunPassed(events: [String]) throws -> CommandResult {
  let runs = events.map { "{\"event\": \"\($0)\"}" }.joined(separator: ", ")
  return try fullRunPassed(
    gh: """
      [ "$1 $2 $3" = "api repos/o/r/actions/workflows/test.yml/runs?head_sha=abc123&status=success --jq" ] || exit 64
      jq -r "$4" <<<'{"workflow_runs": [\(runs)]}'
      """)
}

private func fullRunPassed(gh: String) throws -> CommandResult {
  let repos = try Repos()
  let stubs = "\(repos.root)/stubs"
  try writeScript("\(stubs)/gh", gh)
  var env = ProcessInfo.processInfo.environment
  env["PATH"] = "\(stubs):\(env["PATH"] ?? "/usr/bin:/bin")"
  let script = Instance.root.appendingPathComponent("bin/lib/full-run-passed").path
  return try withExtendedLifetime(repos) {
    try runCommand("/bin/bash", [script, "o/r", "abc123"], env: env, timeout: 30)
  }
}

@Suite(.blocking(timeLimit: .seconds(60))) struct FullRunPassedTests {
  @Test(arguments: [["schedule"], ["workflow_dispatch"], ["pull_request", "schedule"]])
  func aPassingScheduledOrManualRunCounts(_ events: [String]) throws {
    let result = try fullRunPassed(events: events)

    #expect(result.status == 0, "\(result.stderr)")
  }

  /// A PR run can pass without running a macOS job.
  @Test(arguments: [[], ["pull_request"]] as [[String]])
  func noRunOrOnlyAPRRunDoesNotCount(_ events: [String]) throws {
    let result = try fullRunPassed(events: events)

    #expect(result.status == 1, "\(result.stderr)")
    #expect(result.stderr.isEmpty, "\(result.stderr)")
  }

  @Test(arguments: ["exit 1", "echo 3; exit 1"])
  func aFailedLookupDoesNotCount(_ gh: String) throws {
    let result = try fullRunPassed(gh: gh)

    #expect(result.status == 1, "\(result.stderr)")
  }
}
