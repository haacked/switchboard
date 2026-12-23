import CryptoKit
import Foundation

/// What every OAuth login of sbd shares.
public enum OAuth {
  public static func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  /// Compares in time that doesn't depend on where the strings first differ.
  static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
    let x = Array(a.utf8)
    let y = Array(b.utf8)
    guard x.count == y.count else { return false }
    return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }

  /// The form body of a token request.
  public static func form(_ fields: [(String, String)]) -> Data { Data(formText(fields).utf8) }

  static func formText(_ fields: [(String, String)]) -> String {
    fields.map { "\($0.0)=\(formValue($0.1))" }.joined(separator: "&")
  }

  static func formValue(_ value: String) -> String {
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
  }

  /// A positive count of seconds in milliseconds, or nil when it is missing, not positive, or past Int64's range.
  static func milliseconds(_ seconds: Double?) -> Int64? {
    guard let seconds, seconds > 0 else { return nil }
    return Int64(exactly: (seconds * 1000).rounded(.down))
  }

  /// Why a request to `server` failed: the status and the OAuth `error` and `error_description`, never the rest of the
  /// body.
  static func failure(of server: String, status: Int, body: Data) -> String {
    let json = JSON.parse(body)
    var text = "\(server) answered \(status)"
    if let error = json?["error"]?.string { text += ": \(OAuthCallback.clean(error))" }
    if let detail = json?["error_description"]?.string { text += " (\(OAuthCallback.clean(detail)))" }
    return text
  }
}

/// The values of one authorization code login with PKCE (RFC 7636).
public struct OAuthPKCE: Equatable, Sendable {
  public let verifier: String
  public let challenge: String
  public let state: String

  /// `random(n)` answers n random bytes.
  public static func make(random: (Int) -> Data) -> OAuthPKCE {
    let verifier = OAuth.base64URL(random(32))
    return OAuthPKCE(verifier: verifier, challenge: challenge(for: verifier), state: OAuth.base64URL(random(16)))
  }

  public static func challenge(for verifier: String) -> String {
    OAuth.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  public init(verifier: String, challenge: String, state: String) {
    self.verifier = verifier
    self.challenge = challenge
    self.state = state
  }
}

/// What the browser's request to the login's callback says.
public enum OAuthCallback: Equatable, Sendable {
  /// The authorization code, from a callback whose state matches.
  case code(String)
  /// The IdP refused, or the callback with the right state breaks the issuer rule or carries no code. The text holds no
  /// secret.
  case idpError(String)
  /// The callback's state is missing or isn't the login's.
  case stateMismatch
  /// The request is for another path.
  case notCallback

  public static let path = "/callback"

  /// What the callback's `iss` must be (RFC 9207).
  public struct IssuerRule: Equatable, Sendable {
    public let issuer: String
    /// Whether a callback without `iss` fails.
    public let required: Bool

    public init(issuer: String, required: Bool) {
      self.issuer = issuer
      self.required = required
    }
  }

  /// Reads a request target such as `/callback?code=…&state=…`. It checks the state before the issuer, so a page that
  /// doesn't know the state gets `stateMismatch` whatever its `iss` is.
  public static func parse(
    target: String, expectedState: String, path: String = path, issuer rule: IssuerRule? = nil
  ) -> OAuthCallback {
    guard let components = URLComponents(string: "http://127.0.0.1" + target),
      components.path == path
    else { return .notCallback }
    let items = components.queryItems ?? []
    // A parameter without a value counts, so `?state&state=<good>` has two states and fails.
    func values(_ name: String) -> [String] { items.filter { $0.name == name }.map { $0.value ?? "" } }
    let states = values("state")
    guard states.count == 1, !expectedState.isEmpty, OAuth.constantTimeEqual(states[0], expectedState) else {
      return .stateMismatch
    }
    if let rule {
      let issuers = values("iss")
      let isRight =
        issuers.isEmpty
        ? !rule.required : issuers.count == 1 && OAuth.constantTimeEqual(issuers[0], rule.issuer)
      // Another server can have written the rest of the callback, so the text repeats none of it.
      guard isRight else { return .idpError("the login's callback doesn't name the issuer that sbd asked") }
    }
    func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
    if let error = value("error") {
      let detail = value("error_description").map { ": \(clean($0))" } ?? ""
      return .idpError("the IdP refused the login: \(clean(error))\(detail)")
    }
    guard let code = value("code"), !code.isEmpty else { return .idpError("the IdP's answer has no code") }
    return .code(code)
  }

  /// The text on one line without terminal codes, cut to 200 characters.
  static func clean(_ text: String) -> String { oneLine(stripTerminalCodes(text), max: 200) }
}
