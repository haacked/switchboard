import Foundation
import Testing

@testable import SwitchboardCore

@Suite struct SignInHostsTests {
  private static let issuer = "https://auth.example.com/tenant1"

  private static func metadata(_ fields: [String: JSON] = [:]) throws -> MCPOAuth.ServerMetadata {
    let base: [String: JSON] = [
      "issuer": .string(issuer), "authorization_endpoint": .string("\(issuer)/authorize"),
      "token_endpoint": .string("\(issuer)/token"), "registration_endpoint": .string("\(issuer)/register"),
      "code_challenge_methods_supported": ["S256"],
    ]
    return try MCPOAuth.serverMetadata(
      .object(base.merging(fields) { $1 }), issuer: issuer, allowLoopback: true)
  }

  private static func text(_ url: String) throws -> String {
    guard let url = URL(string: url) else { throw APIError("not a URL: \(url)") }
    return try SignInHosts.text(of: url)
  }

  // MARK: The text of a host

  @Test(arguments: [
    ("https://a.test/x", "a.test"), ("https://a.test:443/x", "a.test"), ("https://a.test:/x", "a.test"),
    ("https://a.test", "a.test"), ("https://a.test?q=https://b.test:9/", "a.test"),
    ("https://a.test:0443/x", "a.test"), ("https://a.test:8443/x", "a.test:8443"), ("https://a.test:80", "a.test:80"),
    ("https://a.test./x", "a.test."), ("https://xn--exmple-cua.test/", "xn--exmple-cua.test"),
    ("https://127.0.0.1:9000/x", "127.0.0.1:9000"), ("http://127.0.0.1:9000/x", "http://127.0.0.1:9000"),
    ("http://127.0.0.1/x", "http://127.0.0.1:80"), ("http://127.0.0.1:443/x", "http://127.0.0.1:443"),
  ])
  func aHostsTextHasThePortUnlessItIsTheUsualOne(_ url: String, _ text: String) throws {
    #expect(try Self.text(url) == text)
  }

  @Test(arguments: [
    "https://a.test:0/x", "https://a.test:70000/x", "https://a.test:99999999999999999999/x", "https:///x",
  ])
  func aPortOrAHostThatSbdCannotReadThrows(_ url: String) {
    #expect(throws: APIError.self) { try Self.text(url) }
  }

  // MARK: The hosts

  @Test func theUsualPortOnOneHostIsOneHost() throws {
    let hosts = try Self.metadata(["token_endpoint": "https://auth.example.com:443/token"]).signInHosts(registers: true)
    #expect(hosts.isOneHost)
  }

  @Test(arguments: [
    ("authorization_endpoint", \SignInHosts.page as KeyPath<SignInHosts, String> & Sendable),
    ("token_endpoint", \.token), ("registration_endpoint", \.registration!),
  ])
  func eachRoleAloneOnAnotherHostIsNotOneHost(_ key: String, _ role: KeyPath<SignInHosts, String> & Sendable) throws {
    for url in ["https://other.example.com/x", "https://auth.example.com:8443/x", "https://evil-auth.example.com/x"] {
      let hosts = try Self.metadata([key: .string(url)]).signInHosts(registers: true)
      #expect(!hosts.isOneHost)
      #expect(try hosts[keyPath: role] == Self.text(url))
    }
  }

  @Test func theSameHostsInOtherRolesDiffer() {
    let hosts = SignInHosts(issuer: "a.test", page: "b.test", token: "c.test")
    #expect(hosts != SignInHosts(issuer: "a.test", page: "c.test", token: "b.test"))
    #expect(hosts != SignInHosts(issuer: "a.test", page: "b.test", token: "c.test", registration: "a.test"))
  }

  @Test func aHostThatSbdRegistersNoClientAtIsLeftOut() throws {
    let metadata = try Self.metadata(["registration_endpoint": "https://other.example.com/register"])
    #expect(try metadata.signInHosts(registers: false).registration == nil)
    #expect(try metadata.signInHosts(registers: false).isOneHost)
    #expect(try Self.metadata(["registration_endpoint": .null]).signInHosts(registers: true).registration == nil)
  }

  @Test(arguments: [
    (true, "https://login.example.net/authorize", true), (false, "https://login.example.net/authorize", false),
    (true, "https://login.example.net/authorize?tenant=1", false),
    (true, "https://login.example.net/authorize?", false),
  ])
  func onlyAPromisedIssuerOnAPageWithoutAQueryProvesThePage(_ promise: Bool, _ page: String, _ proves: Bool) throws {
    let metadata = try Self.metadata([
      "authorization_endpoint": .string(page), "authorization_response_iss_parameter_supported": .bool(promise),
    ])
    #expect(metadata.provesItsPage == proves)
  }

  // MARK: The question

  @Test func theQuestionNamesTheServerAndEachHostOnALineOfItsOwn() {
    let hosts = SignInHosts(issuer: "a.test", page: "b.test", token: "c.test:8443", registration: "d.test")
    let asked = ApprovedSignIn(server: "https://tickets.test/mcp", hosts: hosts)
    let lines = asked.text(for: "Tickets").split(separator: "\n").map(String.init)

    #expect(lines.first?.contains("Tickets") == true)
    #expect(lines.count == 7)
    for (line, words) in zip(
      lines.dropFirst(),
      [
        ("https://tickets.test/mcp", "extension's server"), ("a.test", "sign-in server"), ("b.test", "you sign in"),
        ("c.test:8443", "code"), ("d.test", "registers"),
      ])
    {
      #expect(line.hasPrefix("  \(words.0): ") && line.contains(words.1), "\(line)")
    }
    #expect(lines.last == SignInHosts.advice)
  }

  /// The servers that a second question can name in place of `https://tickets.test/staging/mcp`.
  static let otherServers = [
    "https://tickets.test/production/mcp", "https://tickets.test/staging/mcp?team=b",
    "https://tickets.test:8443/staging/mcp", "https://tickets.test/" + String(repeating: "long/", count: 80) + "mcp",
  ]

  /// A yes approves the server and the hosts, so the question shows both whole.
  @Test(arguments: otherServers, [false, true])
  func questionsThatApproveDifferentValuesReadDifferently(_ server: String, _ changesHosts: Bool) {
    let hosts = SignInHosts(issuer: "a.test", page: "b.test", token: "c.test")
    let first = ApprovedSignIn(server: "https://tickets.test/staging/mcp", hosts: hosts)
    let moved = SignInHosts(issuer: "a.test", page: "b.test", token: "c.test:8443")
    let second = ApprovedSignIn(server: server, hosts: changesHosts ? moved : hosts)

    #expect(first.text(for: "Tickets") != second.text(for: "Tickets"))
    #expect(second.text(for: "Tickets").contains("  \(server): "))
    #expect(second.uses.map(\.host) == [server] + second.hosts.uses.map(\.host))
  }

  @Test func theSameServerWithOtherHostsReadsDifferently() {
    let hosts = SignInHosts(issuer: "a.test", page: "b.test", token: "c.test")
    let moved = SignInHosts(issuer: "a.test", page: "b.test", token: "c.test:8443")
    let server = "https://tickets.test/mcp"

    #expect(
      ApprovedSignIn(server: server, hosts: hosts).text(for: "Tickets")
        != ApprovedSignIn(server: server, hosts: moved).text(for: "Tickets"))
  }

  @Test func bothAnswersRoundTripAndADamagedQuestionThrows() throws {
    let start = SignInStart(attempt: "a", url: "https://a.test/x", timeoutSeconds: 5, opened: true)
    let hosts = SignInHosts(issuer: "a.test", page: "b.test", token: "a.test")
    let asked = ApprovedSignIn(server: "https://tickets.example.com/mcp", hosts: hosts)
    for answer in [SignInAnswer.started(start), .question(asked)] {
      #expect(try JSONCoding.convert(answer, to: SignInAnswer.self) == answer)
    }
    let flat = try JSON(encoding: SignInAnswer.started(start))
    #expect(flat["attempt"] == "a")

    let whole = try JSON(encoding: asked)
    #expect(try JSON(encoding: SignInAnswer.question(asked)) == ["question": whole])
    let parts: [JSON] = [
      .null, "a.test", try JSON(encoding: hosts), ["server": .string(asked.server)], ["hosts": whole["hosts"] ?? .null],
    ]
    for question in parts + [["server": .string(asked.server), "hosts": ["issuer": "a.test", "page": "b.test"]]] {
      let damaged = JSON.object((flat.object ?? [:]).merging(["question": question]) { $1 })
      #expect(throws: (any Error).self) { try JSONCoding.convert(damaged, to: SignInAnswer.self) }
    }
  }
}
