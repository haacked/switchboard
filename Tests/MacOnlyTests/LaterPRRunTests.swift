import Foundation
import SwitchboardCore
import Testing

/// Runs bin/lib/later-pr-run for run 100 of PR 7 with `gh` as a stub on PATH.
private func laterPRRun(gh: String) throws -> CommandResult {
  let repos = try Repos()
  let stubs = "\(repos.root)/stubs"
  try writeScript("\(stubs)/gh", gh)
  var env = ProcessInfo.processInfo.environment
  env["PATH"] = "\(stubs):\(env["PATH"] ?? "/usr/bin:/bin")"
  let script = Instance.root.appendingPathComponent("bin/lib/later-pr-run").path
  return try withExtendedLifetime(repos) {
    try runCommand("/bin/bash", [script, "o/r", "7", "abc123", "100"], env: env, timeout: 30)
  }
}

/// The stub applies the script's own --jq filter to the runs. It fails for any request but the runs of test.yml at the
/// commit.
private func laterPRRun(_ runs: [String]) throws -> CommandResult {
  try laterPRRun(
    gh: """
      [ "$1 $2 $3" = "api repos/o/r/actions/workflows/test.yml/runs?head_sha=abc123 --jq" ] || exit 64
      jq -r "$4" <<<'{"workflow_runs": [\(runs.joined(separator: ", "))]}'
      """)
}

private func run(_ id: Int, event: String = "pull_request", conclusion: String? = nil, pr: Int? = 7) -> String {
  let conclusion = conclusion.map { "\"\($0)\"" } ?? "null"
  let prs = pr.map { "{\"number\": \($0)}" } ?? ""
  return "{\"id\": \(id), \"event\": \"\(event)\", \"conclusion\": \(conclusion), \"pull_requests\": [\(prs)]}"
}

@Suite(.blocking(timeLimit: .seconds(60))) struct LaterPRRunTests {
  @Test(arguments: [nil, "success", "failure"] as [String?])
  func aLaterRunOfThePRCounts(_ conclusion: String?) throws {
    let result = try laterPRRun([run(100), run(101, conclusion: conclusion)])

    #expect(result.status == 0, "\(result.stderr)")
  }

  /// GitHub can handle a push after the ready event that followed it. The push's run then cancels the ready run, and
  /// must run the jobs itself.
  @Test func aCancelledLaterRunDoesNotCount() throws {
    let result = try laterPRRun([run(100), run(101, conclusion: "cancelled")])

    #expect(result.status == 1, "\(result.stderr)")
    #expect(result.stderr.isEmpty, "\(result.stderr)")
  }

  @Test(arguments: [
    run(99), run(101, event: "workflow_dispatch"), run(101, pr: 8), run(101, pr: nil),
  ])
  func aRunThatDoesNotTestThePRLaterDoesNotCount(_ other: String) throws {
    let result = try laterPRRun([run(100), other])

    #expect(result.status == 1, "\(result.stderr)")
    #expect(result.stderr.isEmpty, "\(result.stderr)")
  }

  @Test(arguments: ["exit 1", "echo 3; exit 1"])
  func aFailedLookupDoesNotCount(_ gh: String) throws {
    let result = try laterPRRun(gh: gh)

    #expect(result.status == 1, "\(result.stderr)")
  }
}
