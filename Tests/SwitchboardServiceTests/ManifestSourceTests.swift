import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

@Suite struct ManifestSourceTests {
  /// A credential that says it works and has no header.
  private struct Empty: ExtensionCredential {
    var blocked: SourceDescriptor.State? { nil }
    var isSet: Bool { true }
    var signIn: SignInProgress? { nil }
    func load() {}
    func header() -> (name: String, value: String, secret: String)? { nil }
    func rejected(_ secret: String, afterRetry: Bool) -> Bool { true }
  }

  /// Port 1 refuses every connection, so a request that sbd sent would give another error.
  @Test(arguments: [true, false]) func aBrowserSignInWithoutAHeaderSendsNothing(_ hasCredential: Bool) throws {
    let json: JSON = [
      "schema": 1, "id": "acme.tickets", "name": "Tickets", "version": "1.0.0",
      "server": ["transport": "http", "url": "http://127.0.0.1:1/mcp", "auth": "oauth"],
      "list": ["tool": "list_tickets", "rows": "$.tickets", "views": [["id": "open", "title": "Open"]]],
      "item": ["id": "$.key", "title": "$.name"],
      "detail": ["tool": "read_ticket", "args": ["key": "{item.id}"], "body": "$.notes"],
      "actions": [["id": "close", "title": "Close", "tool": "close_ticket", "args": ["key": "{item.id}"]]],
    ]
    let manifest = try ExtensionManifest(text: json.text, allowLoopback: true)
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("source-\(UUID().uuidString)").path
    let source = ManifestSource(
      manifest, InstalledExtension(approved: manifest.permissions.hash), folder: folder,
      credential: hasCredential ? Empty() : nil)

    var errors = [
      #expect(throws: APIError.self) { try source.detail(id: "T-1") },
      #expect(throws: APIError.self) { try source.perform(action: "close", id: "T-1") },
    ].map { $0?.description }
    source.refresh(olderThan: 0)
    errors.append(source.list(view: "open").error)

    #expect(errors.allSatisfy { $0 == "Tickets needs you to sign in. Run sb ext signin acme.tickets" }, "\(errors)")
  }
}
