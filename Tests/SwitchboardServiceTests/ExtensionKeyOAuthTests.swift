import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// A `security` that keeps each item by its service and its account. The shared security-stub ignores the account of
/// a read, which these tests are about.
private struct AccountKeychain {
  let path: String

  init() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kc-oauth-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    path = "\(dir)/security"
    let script = """
      #!/bin/sh
      if [ "$1" = -i ]; then
        read -r input
        set -f
        set -- $input
      fi
      command=$1
      shift
      service= account= password=
      while [ $# -gt 0 ]; do
        case "$1" in
        -s) service=$2; shift 2 ;;
        -a) account=$2; shift 2 ;;
        -w) password=${2:-}; shift; [ $# -eq 0 ] || shift ;;
        *) shift ;;
        esac
      done
      file="$(dirname "$0")/$service,$account"
      case "$command" in
      add-generic-password) printf '%s' "$password" > "$file" ;;
      find-generic-password) [ -f "$file" ] || exit 44; cat "$file"; echo ;;
      *) exit 2 ;;
      esac
      """
    try script.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
  }

  func remove() { try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent()) }

  func text(service: String, account: String) -> String? {
    let read = Keychain.genericPassword(service: service, account: account, security: path).read
    return if case .found(let text) = read { text } else { nil }
  }
}

@Suite struct ExtensionKeyOAuthTests {
  private static let id = "acme.tickets"
  private static let origin = "https:tickets.example.com:443"

  @Test func aStoredSignInIsNeverReadAsAnAPIKey() throws {
    let keychain = try AccountKeychain()
    defer { keychain.remove() }
    let record = MCPOAuth.Record(
      server: "https://tickets.example.com/mcp", manifestClientId: nil, resource: "https://tickets.example.com/mcp",
      issuer: "https://auth.example.com", clientId: "c-1", clientSecret: nil, clientAuth: .none,
      tokenEndpoint: "https://auth.example.com/token", refreshToken: "sbtest-refresh", accessToken: "sbtest-access",
      expiresAtMs: nil, renewAtMs: nil)
    let service = ExtensionKey.service(Self.id)
    let account = "oauth:\(Self.origin)"

    try Keychain.setGenericPassword(
      service: service, account: account, value: try record.encoded(), security: keychain.path)

    let stored = try #require(keychain.text(service: service, account: account))
    #expect(MCPOAuth.Record.decode(stored) == record)
    #expect(try ExtensionKey.read(id: Self.id, origin: Self.origin, security: keychain.path) == nil)
  }

  /// Without this, the test above also passes on a Keychain stub that finds nothing.
  @Test func anAPIKeyIsStillReadFromItsOwnAccount() throws {
    let keychain = try AccountKeychain()
    defer { keychain.remove() }

    try Keychain.setGenericPassword(
      service: ExtensionKey.service(Self.id), account: Self.origin,
      value: Data("sbtest-api-key".utf8).base64EncodedString(), security: keychain.path)

    #expect(try ExtensionKey.read(id: Self.id, origin: Self.origin, security: keychain.path) == "sbtest-api-key")
  }
}
