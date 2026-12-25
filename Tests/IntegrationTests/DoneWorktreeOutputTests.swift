import Foundation
import SwitchboardCore
import Testing

/// The text that `sb get` and `sb done` print about the worktree of a session that was marked Done.
@Suite(.blocking(timeLimit: .seconds(120))) struct DoneWorktreeOutputTests {
  /// sbd leaves the record of a session without a repository as it is, so each command prints the stored one.
  @Test(arguments: [DoneWorktree.State.kept, .removed, .returned])
  func getAndDonePrintTheReason(_ state: DoneWorktree.State) throws {
    let sbd = try Instance.removingDoneWorktrees()
    let s = try decode(SessionSummary.self, sbd.sb("new", "--json", "--prompt", "first", sbd.work))
    try sbd.editStoredSession(s.id) {
      var record = DoneWorktree(marked: 1, notBefore: 1)
      record.state = state
      record.reason = "a reason to show"
      $0.doneWorktree = Box(record)
    }

    for command in ["get", "done"] {
      let printed = try sbd.sb(command, s.id)

      #expect(printed.contains("a reason to show"), "\(command): \(printed)")
    }
  }
}
