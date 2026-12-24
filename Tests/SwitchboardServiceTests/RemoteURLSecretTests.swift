import SwitchboardCore
import Testing

@testable import SwitchboardService

/// A remote's URL can hold a token, so neither an error nor an event quotes one.
@Suite struct RemoteURLSecretTests {
  @Test(arguments: [
    (
      "fatal: unable to access 'https://git.example.com/a/b.git?access_token=s3cr3t/': denied",
      "fatal: unable to access '<url>': denied"
    ),
    ("fatal: https://user:s3cr3t@github.com/a/b.git and ssh://git@h/x", "fatal: <url> and <url>"),
    ("fatal: Could not read from remote repository.", "fatal: Could not read from remote repository."),
  ])
  func replacesEachURLInGitsMessage(message: String, expected: String) {
    #expect(Service.withoutURLs(message) == expected)
  }

  @Test(
    arguments: [
      ("origin", .string("origin")), ("team/mirror", .string("team/mirror")), (".", .string(".")),
      ("https://user:s3cr3t@github.com/a/b.git", .null), ("git@github.com:a/b.git", .null), (nil, .null),
    ] as [(String?, JSON)])
  func recordsOnlyARemotesName(remote: String?, recorded: JSON) {
    #expect(Service.remoteRecord(remote) == recorded)
  }

  /// The event names the branch that the worktree had checked out and the remote that this branch tracked. It holds
  /// null for each one that sbd couldn't read, and for a remote that sbd read for another branch.
  @Test(
    arguments: [
      ("topic", "topic", "upstream", .string("topic"), .string("upstream")),
      ("topic", "topic", "origin", .string("topic"), .string("origin")),
      ("topic", "topic", nil, .string("topic"), .null),
      ("topic", "topic", "https://user:s3cr3t@github.com/a/b.git", .string("topic"), .null),
      ("topic", "starter", "upstream", .string("topic"), .null),
      ("topic", nil, nil, .string("topic"), .null),
      (nil, "topic", "upstream", .null, .null),
      (nil, nil, nil, .null, .null),
    ] as [(String?, String?, String?, JSON, JSON)])
  func recordsTheBranchAndItsRemoteOfARemovedWorktree(
    branch: String?, trackedBranch: String?, remote: String?, recordedBranch: JSON, recordedRemote: JSON
  ) {
    let tracked = trackedBranch.map { (repo: "/repo", remote: remote, branch: $0) }
    let record = Service.removalRecord(worktree: "/repo-wt", branch: branch, tracked: tracked)
    #expect(record == ["worktree": "/repo-wt", "branch": recordedBranch, "remote": recordedRemote])
  }
}
