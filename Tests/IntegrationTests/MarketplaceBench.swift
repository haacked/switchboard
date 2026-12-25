import Foundation
import SwitchboardCore
import Testing

/// An `ExtensionBench` whose sbd reads made-up marketplaces through Fixtures/gh-api-stub. The built-in marketplace is
/// there and empty.
///
/// The stub drops the query of a path, so it can't tell two commits apart. A new version replaces the answer for the
/// old one, and `apiCalls` shows the commit that sbd asked for.
final class MarketplaceBench {
  static let acme = try! MarketplaceRef("acme/switchboard-extensions:marketplace.json")
  static let umbrella = try! MarketplaceRef("umbrella/switchboard-extensions:lists/marketplace.json")
  static let commit = String(repeating: "0123456789", count: 4)
  static let laterCommit = String(repeating: "abcdef0123", count: 4)

  let bench: ExtensionBench
  private var entries: [MarketplaceRef: [String: JSON]] = [:]

  init(_ marketplaces: [MarketplaceRef] = [MarketplaceBench.acme], besideApp: Bool = false) throws {
    bench = try ExtensionBench(besideApp: besideApp, marketplaces: marketplaces)
    for ref in [.builtIn] + marketplaces { try serveList(ref) }
  }

  var sbd: Instance { bench.sbd }

  // MARK: The marketplaces

  private func serve(_ apiPath: String, _ text: String) throws {
    try sbd.ghRoute(
      "GET", apiPath,
      json: ["type": "file", "encoding": "base64", "content": .string(FakeGitHub.wrappedBase64(text))])
  }

  private func serveList(_ ref: MarketplaceRef) throws {
    let entries = (entries[ref] ?? [:]).sorted { $0.key < $1.key }.map(\.value)
    let file: JSON = ["schema": 1, "name": "Example Marketplace", "extensions": .array(entries)]
    try serve(ref.apiPath, file.prettyText)
  }

  /// The file of `ExtensionBench.manifest` with these changes. It ends with a line break, so a manifest that sbd
  /// writes from parsed JSON has other bytes.
  func text(_ changes: [String: JSON] = [:], id: String = ExtensionBench.id) -> String {
    bench.manifest(changes.merging(["id": .string(id)]) { $1 }).prettyText + "\n"
  }

  /// Serves the manifest and lists it in the marketplace, in place of the entry with the same id. The entry names
  /// `sha256` when the test gives one, and the hash of the manifest otherwise.
  @discardableResult
  func publish(
    _ changes: [String: JSON] = [:], id: String = ExtensionBench.id, commit: String = MarketplaceBench.commit,
    sha256: String? = nil, publisher: String = "Acme", in ref: MarketplaceRef = MarketplaceBench.acme
  ) throws -> ExtensionPin {
    let text = text(changes, id: id)
    let pin = try ExtensionPin(
      repo: ref.repo, path: "\(id)/switchboard-extension.json", commit: commit,
      sha256: sha256 ?? sha256Hex(Data(text.utf8)))
    try serve(pin.apiPath, text)
    try sbd.ghRoute("GET", pin.comparePath, json: ["status": "behind"])
    entries[ref, default: [:]][id] = [
      "id": .string(id), "name": "Tickets", "description": "Open tickets.", "publisher": .string(publisher),
      "source": try JSON(encoding: pin),
    ]
    try serveList(ref)
    return pin
  }

  /// Makes sbd skip the entry of the extension, because it asks to run code.
  func skipEntry(_ id: String = ExtensionBench.id, in ref: MarketplaceRef = MarketplaceBench.acme) throws {
    var entry = try #require(entries[ref]?[id]?.object)
    entry["runsCode"] = true
    entries[ref]?[id] = .object(entry)
    try serveList(ref)
  }

  // MARK: What sbd did

  /// Each read of GitHub, oldest first, such as `api repos/acme/switchboard-extensions/contents/marketplace.json`.
  var apiCalls: [String] { sbd.ghCalls("api repos/") }

  func listCalls(_ ref: MarketplaceRef = MarketplaceBench.acme) -> [String] {
    apiCalls.filter { $0 == "api \(ref.apiPath)" }
  }

  func info(_ id: String = ExtensionBench.id) throws -> ExtensionInfo? { try bench.infos().first { $0.id == id } }

  var manifestFile: String { "\(bench.folder)/manifest.json" }
}
