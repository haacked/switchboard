import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

@Suite struct ExtensionKeyOAuthTests {
  private static let id = "acme.tickets"
  private static let origin = "https:tickets.example.com:443"

  @Test func aStoredSignInIsNeverReadAsAnAPIKey() throws {
    let keychain = try KeychainStub()
    let record = MCPOAuth.Record(
      server: "https://tickets.example.com/mcp", manifestClientId: nil, resource: "https://tickets.example.com/mcp",
      issuer: "https://auth.example.com", clientId: "c-1", clientSecret: nil, clientAuth: .none,
      tokenEndpoint: "https://auth.example.com/token", refreshToken: "sbtest-refresh", accessToken: "sbtest-access",
      expiresAtMs: nil, renewAtMs: nil)
    let service = ExtensionKey.service(Self.id)
    let account = "oauth:\(Self.origin)"

    try Keychain.setGenericPassword(
      service: service, account: account, value: try record.encoded(), security: keychain.path)

    let stored = try ExtensionKey.stored(id: Self.id, account: account, security: keychain.path, what: "sign-in")
    #expect(stored.flatMap(MCPOAuth.Record.decode) == record)
    #expect(try ExtensionKey.read(id: Self.id, origin: Self.origin, security: keychain.path) == nil)
  }

  /// Without this, the test above also passes on a Keychain stub that finds nothing.
  @Test func anAPIKeyIsStillReadFromItsOwnAccount() throws {
    let keychain = try KeychainStub()

    try Keychain.setGenericPassword(
      service: ExtensionKey.service(Self.id), account: Self.origin,
      value: Data("sbtest-api-key".utf8).base64EncodedString(), security: keychain.path)

    #expect(try ExtensionKey.read(id: Self.id, origin: Self.origin, security: keychain.path) == "sbtest-api-key")
  }
}
