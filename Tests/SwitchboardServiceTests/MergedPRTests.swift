import SwitchboardCore
import Testing

@testable import SwitchboardService

/// The branch checks before a delete ask whether the merged PR's head is the branch.
@Suite struct MergedPRTests {
  @Test(
    arguments: [
      ("caf\u{E9}", "caf\u{E9}", .merged, true),
      ("cafe\u{301}", "caf\u{E9}", .merged, false),
      ("caf\u{E9}", "cafe\u{301}", .merged, false),
      ("caf\u{E9}", "other", .merged, false),
      ("caf\u{E9}", "caf\u{E9}", .open, false),
      ("caf\u{E9}", "caf\u{E9}", .closed, false),
    ] as [(String, String, PRState, Bool)])
  func comparesTheHeadByItsBytes(head: String, branch: String, state: PRState, merged: Bool) {
    let pr = PullRequest(
      id: "PR_1", number: 1, url: "https://github.com/a/b/pull/1", repo: "a/b", state: state, head: head)
    #expect((Service.mergedPR(pr, of: branch) != nil) == merged)
  }
}
