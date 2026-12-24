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
}
