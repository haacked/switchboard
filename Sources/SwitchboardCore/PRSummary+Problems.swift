import Foundation

extension PRSummary {
  /// Why the head commit's checks did not pass.
  public enum CheckFailure: Equatable, Sendable {
    /// The names of the failed checks and Depot jobs, or none when sbd did not read them.
    case failed([String])
    /// Check runs were cancelled and nothing else failed.
    case cancelled
  }

  /// Nil unless the PR is open and its checks failed. An approval check that waits on a review is no failure.
  public var checkFailure: CheckFailure? {
    guard state == .open else { return nil }
    let run = depot.flatMap { $0.blocksMerge(of: state, checks: checks, queue: queue) ? $0 : nil }
    let rollupFailed = ChecksRollup.failed(checks, failedChecks)
    guard rollupFailed || run != nil else { return ChecksRollup(checks) == .failed ? .cancelled : nil }
    var names = rollupFailed ? failedChecks?.failed.map(\.name) ?? [] : []
    if let run {
      // A run whose workflow did not start has no jobs.
      let jobs = run.failed.isEmpty ? ["Depot CI"] : run.failed.map(\.name)
      names += jobs.filter { !names.contains($0) }
    }
    return .failed(names)
  }

  /// Nil for a draft, because Trunk drops it from its queue.
  public var queueProblem: QueueProblem? {
    guard state == .open, status != .draft else { return nil }
    return QueueProblem(queue, cancelledByUser: queueCancelledByUser, checks: checks, failedChecks: failedChecks)
  }
}

/// How Trunk's queue keeps a PR from merging.
public enum QueueProblem: Equatable, Sendable {
  /// Trunk took the PR out of its queue, for a reason other than the user's own cancellation.
  case removed
  /// The PR failed its tests in the queue.
  case failing
  /// Trunk holds the submitted PR until these required checks pass.
  case held([String])

  init?(_ queue: TrunkQueueState?, cancelledByUser: Bool?, checks: String?, failedChecks: FailedChecks?) {
    switch queue {
    case .removed:
      guard cancelledByUser != true else { return nil }
      self = .removed
    case .failing: self = .failing
    case .submitted:
      let required = failedChecks?.required.map(\.name) ?? []
      guard ChecksRollup.failed(checks, failedChecks), !required.isEmpty else { return nil }
      self = .held(required)
    case .pending, .testing, .passed, .queued, .merged, .unknown, nil: return nil
    }
  }
}

extension PullRequest {
  var queueProblem: QueueProblem? {
    QueueProblem(queue, cancelledByUser: queueCancelledByUser, checks: ciChecks, failedChecks: failedChecks?.value)
  }
}
