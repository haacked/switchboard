import SwitchboardCore
import Testing

@testable import SwitchboardApp

private let skips = [
  RemovalPlan.Skip(id: "swb_a", name: "fix-login", reason: "the worktree has uncommitted files"),
  RemovalPlan.Skip(id: "swb_b", name: "add-docs", reason: "the branch has unpushed commits"),
  RemovalPlan.Skip(id: "swb_c", name: "spike", reason: "no merged PR"),
]

/// sbd's auto-remove setting, with a last sweep that skipped `skipped`, or with no sweep when `skipped` is nil.
private func status(days: Int, skipped: [RemovalPlan.Skip]?) -> AutoRemoveStatus {
  AutoRemoveStatus(days: days, lastRun: skipped.map { AutoRemoveRun(at: 1_000, queued: ["swb_q"], skipped: $0) })
}

/// The Settings button that lists the sessions that the last Done-session sweep skipped.
@Suite struct SkippedRemovalsTests {
  // MARK: When the button shows

  @Test func noStatusFromSbdShowsNoSkips() {
    #expect(SkippedRemovals.shown(nil).isEmpty)
  }

  /// A sweep from before the user turned removal off still has skips. The button hides anyway.
  @Test(arguments: [0, -1])
  func removalTurnedOffShowsNoSkips(_ days: Int) {
    #expect(SkippedRemovals.shown(status(days: days, skipped: skips)).isEmpty)
  }

  @Test func removalOnWithNoSweepYetShowsNoSkips() {
    #expect(SkippedRemovals.shown(status(days: 7, skipped: nil)).isEmpty)
  }

  @Test func aSweepThatSkippedNothingShowsNoSkips() {
    #expect(SkippedRemovals.shown(status(days: 7, skipped: [])).isEmpty)
  }

  /// The list keeps sbd's order and its reason strings as they are.
  @Test(arguments: [1, 3, 30])
  func aSweepThatSkippedSessionsShowsThemInOrder(_ days: Int) {
    #expect(SkippedRemovals.shown(status(days: days, skipped: skips)) == skips)
  }

  // MARK: The title

  /// The ellipsis is one character, not three dots.
  @Test(arguments: zip([1, 2, 12], ["Skipped (1)\u{2026}", "Skipped (2)\u{2026}", "Skipped (12)\u{2026}"]))
  func theTitleCountsTheSkippedSessions(_ count: Int, _ title: String) {
    #expect(SkippedRemovals.title(count) == title)
  }
}
