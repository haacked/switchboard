import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

@Suite struct ManifestSourceTests {
  /// A credential that says it works and gives no header.
  private struct Broken: ExtensionCredential {
    var blocked: SourceDescriptor.State? { nil }
    var isSet: Bool { true }
    var isUnknown: Bool { false }
    var signIn: SignInProgress? { nil }
    func load() {}
    func header() throws -> (name: String, value: String, secret: String) { throw APIError("sbtest no header") }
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
      credential: hasCredential ? Broken() : nil)

    var errors = [
      #expect(throws: APIError.self) { try source.detail(id: "T-1") },
      #expect(throws: APIError.self) { try source.perform(action: "close", id: "T-1") },
    ].map { $0?.description }
    source.refresh(olderThan: 0)
    errors.append(source.list(view: "open").error)

    let why = hasCredential ? "sbtest no header" : "Tickets needs you to sign in. Run sb ext signin acme.tickets"
    #expect(errors.allSatisfy { $0 == why }, "\(errors)")
  }

  /// The error names the manifest's unknown key as the file spells it.
  @Test func theErrorOfABadManifestIsCleaned() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("extensions-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    try FileManager.default.createDirectory(atPath: "\(root)/acme.tickets", withIntermediateDirectories: true)
    let manifest: JSON = [
      "schema": 1, "id": "acme.tickets", "name": "Tickets", "version": "1.0.0",
      "server": ["transport": "http", "url": "https://tickets.example.com/mcp", "auth": "none"],
      "list": ["tool": "list_tickets", "rows": "$.tickets", "views": [["id": "open", "title": "Open"]]],
      "item": ["id": "$.key", "title": "$.name"], "sb\n\u{1B}[31mtest": 1,
    ]
    try manifest.text.write(toFile: "\(root)/acme.tickets/manifest.json", atomically: true, encoding: .utf8)
    let library = ExtensionLibrary(root: root, settings: ExtensionSettings())

    library.load(["acme.tickets": InstalledExtension()])

    #expect(library.infos().map(\.state) == [.failed("unknown key sb test")])
  }
}
