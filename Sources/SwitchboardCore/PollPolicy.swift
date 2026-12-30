import Foundation

/// How long a PR waits between two reads.
public struct PollRates: Equatable, Sendable {
  /// The wait while the PR's checks or review are pending, or while a wait or Trunk's queue needs the PR read at
  /// the pending rate, unless `reviewMs` applies.
  public var pendingMs: Int64
  /// The wait while the PR only awaits a review and `GitHub.reviewSettlesMs` has passed since its newest wait, turn
  /// end, or expired acknowledgment, as `GitHub.pollsAtReviewRate` decides.
  public var reviewMs: Int64
  /// The wait otherwise.
  public var idleMs: Int64
}

extension PollRates {
  /// The rates of a PR, given its last read or nil before its first one, the changes that its open waits and queue
  /// need, and the changes that a source of PR changes reports for it. Every PR polls at `base`, because no source
  /// of PR changes exists yet.
  public static func of(_ pr: PullRequest?, needs: ChangeSignals, signals: ChangeSignals?, base: PollRates)
    -> PollRates
  {
    base
  }
}

/// The rates at which each PR polls. The arguments are the PR's last read, or nil before its first one, and the
/// changes that its open waits and queue need.
public struct PollPolicy: Sendable {
  public var rates: @Sendable (PullRequest?, ChangeSignals) -> PollRates

  /// The same rates for every PR.
  public static func uniform(_ rates: PollRates) -> PollPolicy {
    PollPolicy { _, _ in rates }
  }
}

extension GitHubSettings {
  /// The rates from `pendingMs`, `reviewMs`, and `idleMs`, given the signals of the source of PR changes that
  /// covers each PR, by node id.
  public func pollPolicy(covered: [String: ChangeSignals] = [:]) -> PollPolicy {
    let base = PollRates(pendingMs: pendingMs, reviewMs: reviewMs, idleMs: idleMs)
    return PollPolicy { pr, needs in .of(pr, needs: needs, signals: pr.flatMap { covered[$0.id] }, base: base) }
  }
}

/// A PR that a poll may read, with what `GitHub.readTrigger` needs to know about it.
public struct ReadCandidate: Sendable {
  /// The PR's last read, or nil before its first one.
  public var pr: PullRequest?
  public var lastPolled: Int64?
  /// The newest wait, finished turn, or expired acknowledgment that needs a read after it.
  public var waitedAt: Int64?
  /// Why the PR's read was requested, when a request reads it whether or not it is due.
  public var requested: ReadTrigger?
  /// The changes that the PR's open waits and queue need the poller to see. A PR with any need polls at the
  /// pending or review rate whatever its state.
  public var needs: ChangeSignals
  /// When a turn of one of the PR's sessions last ended. It keeps the pending rate for `GitHub.reviewSettlesMs`, and
  /// it does not make the PR due.
  public var turnEndedAt: Int64?
  /// Whether GitHub reported an error for the PR in its last read. A field that the error left null reads as empty,
  /// so that read does not show whether a check runs.
  public var partial: Bool

  public init(
    pr: PullRequest?, lastPolled: Int64?, waitedAt: Int64?, requested: ReadTrigger? = nil, needs: ChangeSignals,
    turnEndedAt: Int64? = nil, partial: Bool = false
  ) {
    self.pr = pr
    self.lastPolled = lastPolled
    self.waitedAt = waitedAt
    self.requested = requested
    self.needs = needs
    self.turnEndedAt = turnEndedAt
    self.partial = partial
  }

  /// The newest of `waitedAt` and `turnEndedAt`.
  var changedAt: Int64? { [waitedAt, turnEndedAt].compactMap { $0 }.max() }

  /// Whether the PR's last read shows all of `GitHub.onlyAwaitsReview`.
  public var onlyAwaitsReview: Bool { !partial && GitHub.onlyAwaitsReview(pr, needs: needs) }
}

extension GitHub {
  /// Whether an open PR polls faster than the idle rate only because it awaits a review: no check runs, GitHub knows
  /// whether it merges, the changes that its waits need are reviews and state at most, and it awaits a review or a
  /// wait needs it. GitHub reports a failed rollup while other checks still run, so a PR with one does more than
  /// await a review. A rollup that only approval checks fail is not failed in `ciChecks`. False before the PR's
  /// first read.
  public static func onlyAwaitsReview(_ pr: PullRequest?, needs: ChangeSignals) -> Bool {
    guard let pr, pr.state == .open, !pr.isPending, ChecksRollup(pr.ciChecks) != .failed,
      needs.isSubset(of: [.reviews, .state])
    else { return false }
    return pr.awaitsReview || !needs.isEmpty
  }

  /// How long a PR keeps the pending rate after a new wait, a finished turn, or an expired acknowledgment, in ms. Bots
  /// mostly answer a review request in that time.
  static let reviewSettlesMs: Int64 = 15 * 60_000

  /// Whether the PR polls at the review rate at `now`: it only awaits a review, and `reviewSettlesMs` has passed
  /// since its newest wait, turn end, or expired acknowledgment. A wait for the merge of a PR that passed review
  /// keeps the pending rate, because the merge can come at any moment.
  static func pollsAtReviewRate(_ c: ReadCandidate, now: Int64) -> Bool {
    c.onlyAwaitsReview && (!c.needs.contains(.state) || c.pr?.awaitsReview == true)
      && now - (c.changedAt ?? 0) >= reviewSettlesMs
  }

  /// Why a poll at `now` reads each due PR, by id. A PR that isn't due is left out. Each PR's intervals come from
  /// `policy`.
  public static func dueReads(_ candidates: [String: ReadCandidate], all: Bool, now: Int64, policy: PollPolicy)
    -> [String: ReadTrigger]
  {
    candidates.compactMapValues { c in
      let rates = policy.rates(c.pr, c.needs)
      let review = pollsAtReviewRate(c, now: now)
      let trigger = readTrigger(
        c.pr, lastPolled: c.lastPolled, waitedAt: c.waitedAt, requested: c.requested, all: all,
        pendingRate: !c.needs.isEmpty, now: now, pendingMs: review ? rates.reviewMs : rates.pendingMs,
        idleMs: rates.idleMs)
      return review && c.requested == nil && trigger == .pending ? .review : trigger
    }
  }
}
