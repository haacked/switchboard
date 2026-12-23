import Testing

@testable import SwitchboardCore

/// The Depot API responses that Tests/IntegrationTests/Fixtures recorded for
/// PostHog/posthog#127964 on 2026-11-03.
public enum DepotFixtures {
  public static func response(_ file: String) -> JSON {
    JSON.parse((try? String(contentsOfFile: "\(GitHubFixtures.folder)/\(file)", encoding: .utf8)) ?? "") ?? .null
  }

  /// A ListRuns response, newest first.
  public static let runs = response("depot-runs.json")
  /// GetRunStatus for run jtrfd10d8p, whose three jobs failed.
  public static let failed = response("depot-status-failed.json")
  /// GetRunStatus for run bts9lt0vbr, which runs.
  public static let running = response("depot-status-running.json")

  /// The head commit of run jtrfd10d8p.
  public static let failedHead = "4c4295abbbc12c11be1407d5e10705cb74cf28fd"
  /// The head commit of the newest run, 8m4xsl1qqh, which finished.
  public static let newestHead = "ced7697e0b4f1bba012e5cf1186cb8d169659879"

  public static let aggregate = "Django Tests Pass on Depot"
  public static let legacy =
    "Django tests – Core (persons-on-events on, events schema legacy), Py 3.14.7, clickhouse/clickhouse-server:26.6.2 (6/10)"
  public static let jsonTargets =
    "Django tests – Core json-targets (persons-on-events on, events schema json), Py 3.14.7, clickhouse/clickhouse-server:26.6.2 (7/9)"
  /// The failed jobs of run jtrfd10d8p, in the response's order.
  public static let failedJobs = [aggregate, legacy, jsonTargets]

  /// The response with `edit` applied to each job of each workflow.
  public static func editingJobs(_ response: JSON, _ edit: (inout [String: JSON]) -> Void) -> JSON {
    editingWorkflows(response) { workflow in
      workflow["jobs"] = .array(
        (workflow["jobs"]?.array ?? []).map { job in
          var o = job.object ?? [:]
          edit(&o)
          return .object(o)
        })
    }
  }

  public static func editingWorkflows(_ response: JSON, _ edit: (inout [String: JSON]) -> Void) -> JSON {
    var o = response.object ?? [:]
    o["workflows"] = .array(
      (o["workflows"]?.array ?? []).map { workflow in
        var w = workflow.object ?? [:]
        edit(&w)
        return .object(w)
      })
    return .object(o)
  }

  /// A ListRuns response with these runs, each given as (runId, headSha, createdAt).
  public static func listing(_ runs: [(String, String, String)]) -> JSON {
    [
      "runs": .array(
        runs.map { run in
          ["runId": .string(run.0), "status": "finished", "headSha": .string(run.1), "createdAt": .string(run.2)]
        })
    ]
  }
}

/// A Depot run of `samplePR`'s head commit unless `headSha` says otherwise.
public func sampleDepot(
  _ failed: [String] = [], status: String = "failed", headSha: String = samplePRHead, id: String = "r1",
  errors: [String] = []
) -> DepotRun {
  DepotRun(
    id: id, headSha: headSha, status: status, jobs: 90,
    failed: failed.map { DepotRun.Job(name: $0) }, errors: errors)
}

public func withDepot(_ pr: PullRequest, _ run: DepotRun?) -> PullRequest {
  var pr = pr
  pr.depot = run
  return pr
}

/// The run that `Depot.run` parses from a GetRunStatus response, for `samplePR`'s head commit.
public func parsedRun(_ response: JSON = DepotFixtures.failed, headSha: String = samplePRHead) throws -> DepotRun {
  try #require(Depot.run(response, headSha: headSha))
}
