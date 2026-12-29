import Foundation

/// What a response shows about every check of a PR's head commit without naming the check runs. Two equal marks of one
/// commit mean that the same checks fail. A rerun or a new suite changes a suite. An app can add a completed check run
/// without moving its suite's `updatedAt`, and the counts then change. Two such runs that cancel out between two reads
/// leave the marks equal, so a reader must also read the checks again after a while.
public struct CheckMark: Equatable, Sendable {
  private var runs: [String: Int]
  private var statuses: [String: Int]
  private var contexts: [String: String]
  private var suites: [Int: Suite]

  private struct Suite: Equatable {
    var status: String
    var conclusion: String?
    var updatedAt: String
  }

  /// The mark of `commit`, a head commit of a status or failed checks response. nil when a needed field is missing or
  /// the response lists fewer suites than the commit has. Also nil while a check run or a suite is in progress. One
  /// check can then fail while another starts again, which leaves the counts equal.
  public init?(commit: JSON) {
    let rollup = commit["statusCheckRollup"]?["contexts"]
    guard let runs = GitHub.checkCounts(rollup?["checkRunCountsByState"]),
      let statuses = GitHub.checkCounts(rollup?["statusContextCountsByState"]),
      runs.keys.allSatisfy(Self.completed.contains),
      let status = commit["status"], let total = commit["checkSuites"]?["totalCount"]?.int,
      let nodes = commit["checkSuites"]?["nodes"]?.array, nodes.count == total
    else { return nil }
    var contexts: [String: String] = [:]
    if status == .null {
      guard statuses.isEmpty else { return nil }
    } else {
      guard let list = status["contexts"]?.array else { return nil }
      for item in list {
        guard let name = item["context"]?.string, let state = item["state"]?.string else { return nil }
        contexts[name] = state
      }
    }
    var suites: [Int: Suite] = [:]
    for node in nodes {
      guard let id = node["databaseId"]?.int, let status = node["status"]?.string, status != "IN_PROGRESS",
        let updatedAt = node["updatedAt"]?.string, let conclusion = node["conclusion"]
      else { return nil }
      suites[id] = Suite(status: status, conclusion: conclusion.string, updatedAt: updatedAt)
    }
    guard suites.count == total else { return nil }
    (self.runs, self.statuses, self.contexts, self.suites) = (runs, statuses, contexts, suites)
  }

  /// The states of a check run that has ended.
  private static let completed = Set(GitHub.failingConclusions + GitHub.passingConclusions + ["CANCELLED"])
}
