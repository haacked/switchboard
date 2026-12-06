import Foundation
import SwitchboardCore
import Testing

/// A failing GitHub poll shows in `sb ls`, `sb triage`, and `sb poll --stats`, with the command that fixes it, until a
/// request succeeds.
@Suite(.blocking(timeLimit: .seconds(120))) struct GitHubFailureTests {
  static let failed = "sbd's GitHub requests have failed"

  /// A sbd whose gh is `gh`, with a session on DepotTests' branch, whose PR the fake GitHub holds.
  private func sbd(gh: String, _ github: FakeGitHub) throws -> (Instance, SessionSummary) {
    let sbd = try Instance(config: [
      "github": ["gh": .string(gh), "url": .string(github.url), "pollSeconds": .number(0)]
    ])
    return (sbd, try sbd.session(in: DepotTests.posthog, branch: DepotTests.branch))
  }

  private func warnings(_ sbd: Instance, _ args: String...) throws -> String { try warnings(sbd, args) }

  private func warnings(_ sbd: Instance, _ args: [String]) throws -> String {
    let r = try sbd.run(args)
    #expect(r.status == 0, "\(r.stderr)")
    return r.stderr
  }

  @Test func aSignedOutGhWarnsUntilAPollSucceeds() throws {
    let github = try FakeGitHub()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gh-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let signedOut = "\(dir)/signed-out"
    FileManager.default.createFile(atPath: signedOut, contents: nil)
    let gh = "\(dir)/gh"
    try writeScript(
      gh,
      """
      [ -e \(shellQuote(signedOut)) ] && { echo 'no oauth token found for github.com' >&2; exit 1; }
      exec \(shellQuote("\(FakeGitHub.fixtures)/gh-stub")) "$@"
      """)
    let (sbd, s) = try sbd(gh: gh, github)

    try sbd.poll(all: true)

    let failure = try #require(try sbd.pollHealth().github)
    #expect(failure.error.contains("no oauth token found for github.com"), "\(failure)")
    for args in [["ls"], ["ls", "--brief"], ["triage"]] {
      let stderr = try warnings(sbd, args)
      #expect(stderr.contains(Self.failed), "sb \(args): \(stderr)")
      #expect(stderr.contains("no oauth token found for github.com"), "sb \(args): \(stderr)")
      #expect(stderr.contains("gh auth login"), "sb \(args): \(stderr)")
    }
    #expect(try sbd.sb("poll", "--stats").contains(Self.failed))
    #expect(!(try warnings(sbd, "ls", "--json")).contains(Self.failed), "--json prints only sbd's answer")

    try FileManager.default.removeItem(atPath: signedOut)
    try sbd.poll(all: true)

    try sbd.waitFor(s.id, "the PR") { $0.pr?.number == DepotTests.number }
    #expect(try sbd.pollHealth().github == nil)
    #expect(!(try warnings(sbd, "ls")).contains(Self.failed))
    #expect(!(try warnings(sbd, "triage")).contains(Self.failed))
  }

  @Test func aMissingGhWarnsWithTheCommandThatInstallsIt() throws {
    let (sbd, _) = try sbd(gh: "/nonexistent/gh", try FakeGitHub())

    try sbd.poll(all: true)

    let stderr = try warnings(sbd, "ls")
    #expect(stderr.contains("can't find /nonexistent/gh"), "\(stderr)")
    #expect(stderr.contains("brew install gh"), "\(stderr)")
  }
}
