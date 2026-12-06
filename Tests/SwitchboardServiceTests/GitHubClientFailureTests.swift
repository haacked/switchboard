import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The failure of GitHub's requests that the client keeps for the app's banner, `sb ls`, and `sb triage`.
@Suite struct GitHubClientFailureTests {
  /// A client whose gh runs `gh` as a bash script, or a gh that doesn't exist when `gh` is nil.
  private func client(gh: String?) throws -> GitHubClient {
    var settings = GitHubSettings()
    settings.url = "https://github.invalid"
    settings.gh = "/nonexistent/gh"
    if let gh {
      settings.gh = "\(try makeShortTempFolder())/gh"
      try "#!/bin/bash\n\(gh)\n".write(toFile: settings.gh, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: settings.gh)
    }
    return GitHubClient(settings: settings)
  }

  private func signedIn(
    headers: [String: String] = [:], message: String = "answer", answering status: @escaping () -> Int
  ) throws -> GitHubClient {
    let c = try client(gh: "echo token")
    c.transport = { _ in (status(), headers, Data(#"{"message":"\#(message)"}"#.utf8)) }
    return c
  }

  private func send(_ c: GitHubClient) {
    var stats = GitHubPoller.Stats()
    _ = try? c.send(try c.apiRequest("repos/acme/widgets"), stats: &stats)
  }

  @Test func aMissingGhFailsWithTheCommandThatInstallsIt() throws {
    let c = try client(gh: nil)

    send(c)

    #expect(c.failure?.error == "can't find /nonexistent/gh")
    #expect(c.failure?.fix?.contains("brew install gh") == true, "\(String(describing: c.failure))")
  }

  @Test func aSignedOutGhFailsWithTheCommandThatSignsIn() throws {
    let c = try client(gh: "echo 'no oauth token found for github.com' >&2; exit 1")

    send(c)

    #expect(c.failure?.error == "gh auth token failed: no oauth token found for github.com")
    #expect(c.failure?.fix == c.signIn)
  }

  /// A revoked token gets a 401, and so does the token that gh gives on the retry.
  @Test func aRefusedTokenFailsWithTheCommandThatSignsIn() throws {
    let c = try signedIn { 401 }

    send(c)

    #expect(c.failure?.error == "GitHub answered 401 answer")
    #expect(c.failure?.fix == c.signIn)
  }

  @Test func aRateLimitIsAFailure() throws {
    let c = try signedIn(headers: ["retry-after": "60"], message: "slow down") { 429 }

    send(c)
    let limited = try #require(c.failure)
    send(c)

    #expect(limited.error.hasPrefix("GitHub rate limit"), "\(limited)")
    #expect(
      c.failure?.error.hasPrefix("paused after a GitHub core rate limit") == true, "\(String(describing: c.failure))")
    #expect(c.failure?.since == limited.since)
  }

  /// Each failure keeps the start of the failures, so the banner says how long GitHub has failed.
  @Test func aFailureKeepsTheStartUntilGitHubAnswers() throws {
    var status = 502
    let c = try signedIn { status }

    send(c)
    let first = try #require(c.failure)
    Thread.sleep(forTimeInterval: 0.01)
    status = 503
    send(c)

    #expect(c.failure?.error == "GitHub answered 503 answer")
    #expect(c.failure?.since == first.since)
    status = 200
    send(c)
    #expect(c.failure == nil)
  }

  /// The Mac is offline, DNS fails, or the request times out.
  @Test func aRequestThatDoesNotReachGitHubFailsUntilOneDoes() throws {
    let c = try signedIn { 200 }
    // URLSession's errors carry their sentence in the user info. A bare URLError has none.
    let offline = "The Internet connection appears to be offline."
    c.transport = { _ in throw URLError(.notConnectedToInternet, userInfo: [NSLocalizedDescriptionKey: offline]) }

    send(c)

    let failure = try #require(c.failure)
    #expect(failure.error == offline)
    #expect(failure.fix == nil)
    c.transport = { _ in (200, [:], Data("{}".utf8)) }
    send(c)
    #expect(c.failure == nil)
  }

  /// The fix names the gh that sbd runs, which can be off PATH.
  @Test func theSignInCommandNamesTheConfiguredGh() throws {
    let c = try client(gh: "exit 1")

    send(c)

    #expect(c.signIn == "Run `\(c.settings.gh) auth login`.")
    #expect(c.failure?.fix == c.signIn)
  }

  /// The retry of a GraphQL query with gh's new token also gets a 401.
  @Test func aGraphQL401KeepsTheSignInCommand() throws {
    let c = try signedIn { 401 }
    var stats = GitHubPoller.Stats()

    _ = try? c.request("query { viewer { login } }", [:], stats: &stats)

    #expect(c.failure?.error == "GitHub answered 401 answer")
    #expect(c.failure?.fix == c.signIn)
  }

  @Test func theSignInCommandQuotesAGhPathWithASpace() {
    var settings = GitHubSettings()
    settings.gh = "/Applications/GitHub Tools/gh"

    #expect(GitHubClient(settings: settings).signIn == "Run `'/Applications/GitHub Tools/gh' auth login`.")
  }

  /// A REST read of a file named graphql is not a GraphQL query, so its answer clears the failure.
  @Test func aRESTPathThatEndsInGraphQLClearsTheFailure() throws {
    var answer = 502
    let c = try signedIn { answer }
    var stats = GitHubPoller.Stats()
    send(c)
    try #require(c.failure != nil)

    answer = 200
    _ = try? c.send(try c.apiRequest("repos/acme/widgets/contents/docs/graphql"), stats: &stats)

    #expect(c.failure == nil)
  }

  /// GitHub can answer a 429 without a retry time or a message that names the rate limit.
  @Test func aBare429IsAFailure() throws {
    let c = try signedIn { 429 }

    send(c)

    #expect(c.failure?.error == "GitHub answered 429 answer")
  }

  /// A GraphQL answer with no data reads no PR, so it doesn't clear the failure that a 502 set.
  @Test func aGraphQLAnswerWithoutDataIsAFailure() throws {
    var status = 502
    let c = try client(gh: "echo token")
    c.transport = { _ in
      (status, [:], Data(#"{"data":null,"errors":[{"type":"INTERNAL","message":"Internal error"}]}"#.utf8))
    }
    var stats = GitHubPoller.Stats()
    _ = try? c.request("query { viewer { login } }", [:], stats: &stats)
    let first = try #require(c.failure)
    Thread.sleep(forTimeInterval: 0.01)

    status = 200
    _ = try? c.request("query { viewer { login } }", [:], stats: &stats)

    #expect(c.failure?.error.hasPrefix("GitHub answered 200") == true, "\(String(describing: c.failure))")
    #expect(c.failure?.since == first.since)
    c.transport = { _ in (200, [:], Data(#"{"data":{"viewer":{"login":"a"}}}"#.utf8)) }
    _ = try? c.request("query { viewer { login } }", [:], stats: &stats)
    #expect(c.failure == nil)
  }

  @Test func anAPIURLThatDoesNotParseIsAFailure() throws {
    var settings = GitHubSettings()
    settings.url = "https://[invalid"
    let c = GitHubClient(settings: settings)
    var stats = GitHubPoller.Stats()

    _ = try? c.request("query { viewer { login } }", [:], stats: &stats)

    #expect(c.failure?.error == "bad github url https://[invalid")
  }

  /// GitHub refuses a repo that the token can't read, while it answers the others.
  @Test(arguments: [403, 404]) func aRefusalOfOneRepoClearsTheFailure(status: Int) throws {
    var answer = 502
    let c = try signedIn { answer }
    send(c)
    try #require(c.failure != nil)

    answer = status
    send(c)

    #expect(c.failure == nil)
  }
}
