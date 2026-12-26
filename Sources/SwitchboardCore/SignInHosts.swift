import Foundation

/// The hosts that take part in a browser sign-in, by what each is for. Equal hosts in other roles are another sign-in,
/// so compare whole values.
public struct SignInHosts: Codable, Equatable, Sendable {
  /// The sign-in server, whose metadata names the other hosts.
  public var issuer: String
  /// The page where the user signs in.
  public var page: String
  /// Gets the code of the sign-in, and gives and renews the tokens.
  public var token: String
  /// nil when sbd registers no client.
  public var registration: String?

  public init(issuer: String, page: String, token: String, registration: String? = nil) {
    self.issuer = issuer
    self.page = page
    self.token = token
    self.registration = registration
  }

  /// The URL's host with its port. Two origins never share a text. Another port counts as another host, because
  /// another program can hold it. It throws for a port that isn't from 1 to 65535.
  public static func text(of url: URL) throws -> String {
    guard let match = url.absoluteString.wholeMatch(of: #/(https?)://([a-z0-9.\-]+)(?::([0-9]*))?(?:[/?].*)?/#) else {
      throw APIError("the sign-in URL \(OAuth.clean(url.absoluteString)) has no host name that sbd can read")
    }
    let isSecure = match.1 == "https"
    let digits = match.3 ?? ""
    let standard = isSecure ? 443 : 80
    guard let port = digits.isEmpty ? standard : Int(digits), (1...65535).contains(port) else {
      throw APIError("the sign-in URL \(OAuth.clean(url.absoluteString)) has a port that isn't from 1 to 65535")
    }
    if !isSecure { return "http://\(match.2):\(port)" }
    return port == standard ? String(match.2) : "\(match.2):\(port)"
  }

  public var isOneHost: Bool { [page, token, registration ?? issuer].allSatisfy { $0 == issuer } }

  // MARK: The question

  /// A line of the question: a host, or the server's URL, and what it is for.
  public struct Use: Equatable, Sendable {
    public let host: String
    public let purpose: String
  }

  public var uses: [Use] {
    [
      Use(host: issuer, purpose: "the sign-in server, which names the other hosts"),
      Use(host: page, purpose: "the page where you sign in"),
      Use(host: token, purpose: "gets the code of your sign-in, and gives and renews the access"),
    ] + (registration.map { [Use(host: $0, purpose: "registers Switchboard as an app")] } ?? [])
  }

  public static func title(for name: String) -> String { "The sign-in to \(name) uses different hosts" }

  public static let advice =
    "The host that gets the code can use your account at the page where you sign in. Continue only if you know that these hosts belong together."
}

extension MCPOAuth.ServerMetadata {
  /// `registers` says whether sbd registers a client, which it does when the manifest names none.
  public func signInHosts(registers: Bool) throws -> SignInHosts {
    try SignInHosts(
      issuer: SignInHosts.text(of: issuerURL), page: SignInHosts.text(of: authorizationEndpoint),
      token: SignInHosts.text(of: tokenEndpoint),
      registration: registers ? registrationEndpoint.map(SignInHosts.text(of:)) : nil)
  }

  /// Whether sbd accepts only a callback that names this issuer. The authorize URL keeps the endpoint's query. That query
  /// can change what the page sends back, so an endpoint with a query doesn't count.
  public var provesItsPage: Bool { promisesIssuer && !authorizationEndpoint.absoluteString.contains("?") }
}

/// The hosts of an extension's sign-in at one server URL. sbd asks with this value, and the user's yes is the same value.
/// sbd takes and remembers a yes only when it equals the value that sbd works out at that time.
public struct ApprovedSignIn: Codable, Equatable, Sendable {
  public var server: String
  public var hosts: SignInHosts

  public init(server: String, hosts: SignInHosts) {
    self.server = server
    self.hosts = hosts
  }

  // MARK: The question

  /// Every part of the value that a yes approves: the server's URL as the manifest gives it, then each host.
  public var uses: [SignInHosts.Use] {
    [SignInHosts.Use(host: server, purpose: "the extension's server, which the sign-in is for")] + hosts.uses
  }

  /// The whole question for a terminal or VoiceOver.
  public func text(for name: String) -> String {
    ([SignInHosts.title(for: name) + ":"] + uses.map { "  \($0.host): \($0.purpose)" } + [SignInHosts.advice])
      .joined(separator: "\n")
  }
}

/// What sbd answers to a sign-in: one that began, or what the user has to say yes to first. After a question nothing
/// waits in sbd.
public enum SignInAnswer: Codable, Equatable, Sendable {
  case started(SignInStart)
  case question(ApprovedSignIn)

  private enum CodingKeys: String, CodingKey { case question }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self =
      c.contains(.question)
      ? .question(try c.decode(ApprovedSignIn.self, forKey: .question)) : .started(try SignInStart(from: decoder))
  }

  public func encode(to encoder: Encoder) throws {
    switch self {
    case .started(let start): try start.encode(to: encoder)
    case .question(let asked):
      var c = encoder.container(keyedBy: CodingKeys.self)
      try c.encode(asked, forKey: .question)
    }
  }
}
