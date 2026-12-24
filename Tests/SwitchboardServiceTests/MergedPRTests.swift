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

  /// A Supacode-locked delete keeps a branch that may be a base branch. `origin/HEAD` names this repo's default
  /// branch. The PR can be one of another repo, so it never says that a branch is no base branch.
  @Test(
    arguments: [
      ("main", nil, "main", "refs/remotes/origin/develop", true),
      ("main", "main", "develop", "refs/remotes/origin/develop", true),
      ("topic", nil, "main", "refs/remotes/origin/main", false),
      ("develop", nil, "main", "refs/remotes/origin/develop", true),
      ("topic", nil, "main", nil, true),
      ("develop", "other", "main", "refs/remotes/origin/develop", true),
      ("develop", "develop", "main", "refs/remotes/origin/develop", true),
      ("topic", "topic", "main", "refs/remotes/origin/main", false),
      ("topic", "other", "main", "refs/remotes/origin/main", false),
      ("release", "other", "release", "refs/remotes/origin/main", true),
      ("develop", "other", "develop", "refs/remotes/origin/main", true),
      ("topic", "topic", "main", nil, true),
      ("topic", "other", "main", nil, true),
      ("topic", "topic", "topic", nil, true),
      ("topic", "topic", nil, nil, true),
      ("topic", "topic", nil, "refs/remotes/origin/main", false),
      ("release", "other", nil, "refs/remotes/origin/main", true),
      ("caf\u{E9}", "cafe\u{301}", "main", nil, true),
    ] as [(String, String?, String?, String?, Bool)])
  func keepsABranchThatMayBeABaseBranch(
    branch: String, prHead: String?, prDefault: String?, originHead: String?, kept: Bool
  ) {
    let pr = prHead.map {
      PullRequest(
        id: "PR_1", number: 1, url: "https://github.com/a/b/pull/1", repo: "a/b", head: $0, base: "release",
        defaultBranch: prDefault)
    }
    #expect(Service.mayBeBase(branch, pr: pr, originHead: originHead) == kept)
  }
}
