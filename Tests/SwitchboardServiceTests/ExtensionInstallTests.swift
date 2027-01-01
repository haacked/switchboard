import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private typealias Sample = SampleExtension

/// Another commit than `SampleExtension.commit`.
private let laterCommit = String(repeating: "abcdef0123", count: 4)

/// A change of a manifest that leaves its permission set as it is.
private let anotherTitle: [String: JSON] = ["item": ["id": "$.key", "title": "$.summary"]]

/// A change of a manifest that asks for one more tool.
private let anotherTool: [String: JSON] = [
  "actions": [["id": "close", "title": "Close", "tool": "close_ticket", "args": ["key": "{item.id}"]]]
]

private func hash(_ manifest: Data) throws -> String {
  try ExtensionManifest(text: String(decoding: manifest, as: UTF8.self), allowLoopback: false).permissions.hash
}

struct KeyState: Equatable, Sendable {
  var isSet: Bool
  var isUnknown: Bool
}

/// An sbd that never loads its sessions, with `FakeContents` as gh and a Keychain without items, unless a test gives
/// another `security`. No test makes a source read its server, so tickets.example.com gets no request.
private final class InstallBench {
  let home: Home
  let keychain: KeychainStub
  let github = FakeContents()
  private(set) var service: Service
  private var entries: [MarketplaceRef: [String: JSON]] = [:]

  init(
    marketplaces: [MarketplaceRef] = [Sample.marketplace], installed: [String: InstalledExtension] = [:],
    order: [String] = [], security: String? = nil
  ) throws {
    home = Home(path: try makeShortTempFolder())
    keychain = try KeychainStub()
    // Exit 44 is how `security` says that no item exists.
    try keychain.fail(status: 44)
    service = try makeService(
      home: home,
      config: [
        "github": ["gh": "/usr/bin/false", "pollSeconds": 0],
        "extensions": [
          "security": .string(security ?? keychain.path), "open": "/usr/bin/false",
          "marketplaces": .array(marketplaces.map { .string($0.text) }),
          "installed": try JSON(encoding: installed), "order": .array(order.map(JSON.string)),
        ],
      ])
    connect()
    for ref in [.builtIn] + marketplaces { serveFile(ref) }
  }

  deinit {
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
    for path in [home.path, keychain.dir] { try? FileManager.default.removeItem(atPath: path) }
  }

  private func connect() {
    let github = github
    service.marketplaces = Marketplaces(service.config.extensions.marketplaces) { try github.run($0) }
    service.extensions.load(service.config.extensions.installed)
  }

  /// Another sbd on the same home, as after a restart.
  func restart() throws {
    service = try Service(home: home, sbPath: "/usr/bin/true")
    connect()
  }

  // MARK: The marketplaces

  private func serveFile(_ ref: MarketplaceRef) {
    github.serve(ref.apiPath, Sample.file((entries[ref] ?? [:]).sorted { $0.key < $1.key }.map(\.value)))
  }

  /// Serves the manifest and lists it in the marketplace, in place of the entry with the same id.
  @discardableResult
  func publish(
    _ manifest: Data = Sample.bytes(), id: String = Sample.id, repo: String = Sample.repo, path: String = Sample.path,
    commit: String = Sample.commit, publisher: String = "Acme", in ref: MarketplaceRef = Sample.marketplace
  ) throws -> ExtensionOrigin {
    let pin = try Sample.pin(manifest, repo: repo, path: path, commit: commit)
    github.serve(pin, manifest)
    entries[ref, default: [:]][id] = Sample.entry(pin, id: id, publisher: publisher)
    serveFile(ref)
    return ExtensionOrigin(marketplace: ref, publisher: publisher, pin: pin)
  }

  func withdraw(_ id: String = Sample.id, from ref: MarketplaceRef = Sample.marketplace) {
    entries[ref]?[id] = nil
    serveFile(ref)
  }

  /// Makes sbd skip the entry of the extension, because it asks to run code.
  func skipEntry(_ id: String = Sample.id, in ref: MarketplaceRef = Sample.marketplace) throws {
    var entry = try #require(entries[ref]?[id]?.object)
    entry["runsCode"] = true
    entries[ref]?[id] = .object(entry)
    serveFile(ref)
  }

  // MARK: Requests

  /// It has a limit on its time, so a download under a lock that `extension-enable` also needs fails the test.
  @discardableResult
  func call(_ op: String, _ args: [String: JSON] = [:]) throws -> JSON {
    let service = service
    let answer = try bounded { service.handleOnLargeStack(Request(op: op, args: .object(args))) }
    guard answer.ok else { throw APIError(answer.error ?? "\(op) failed without an error") }
    return answer.result ?? .null
  }

  /// The error of a request that sbd must refuse.
  func refusal(
    _ op: String, _ args: [String: JSON], sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> String {
    do {
      try call(op, args)
    } catch let error as BenchFailure {
      throw error
    } catch {
      return "\(error)"
    }
    Issue.record("sbd took \(op)", sourceLocation: sourceLocation)
    return ""
  }

  func preview(_ args: [String: JSON] = ["id": .string(Sample.id)]) throws -> ExtensionOffer {
    try JSONCoding.convert(try call("extension-preview", args), to: ExtensionOffer.self)
  }

  @discardableResult
  func install(_ args: [String: JSON]) throws -> ExtensionInfo {
    try JSONCoding.convert(try call("extension-install", args), to: ExtensionInfo.self)
  }

  /// Installs what the marketplace offers now, as a user who approves the preview.
  @discardableResult
  func installOffer() throws -> ExtensionInfo { try install(Self.approval(of: try preview())) }

  /// The request that the approval of a marketplace's offer sends.
  static func approval(of offer: ExtensionOffer) throws -> [String: JSON] {
    [
      "id": .string(offer.id), "source": try JSON(encoding: try #require(offer.source)),
      "sha256": .string(offer.sha256), "permissions": .string(offer.permissions.hash),
    ]
  }

  /// The same request, made without a preview.
  static func approval(of manifest: Data, from source: ExtensionOrigin, id: String = Sample.id) throws -> [String: JSON]
  {
    [
      "id": .string(id), "source": try JSON(encoding: source), "sha256": .string(sha256Hex(manifest)),
      "permissions": .string(try hash(manifest)),
    ]
  }

  /// The request that the approval of a local file sends.
  static func approval(ofFile manifest: Data) throws -> [String: JSON] {
    [
      "file": .string(manifest.base64EncodedString()), "sha256": .string(sha256Hex(manifest)),
      "permissions": .string(try hash(manifest)),
    ]
  }

  /// What `sb ext add <file>` sends.
  @discardableResult
  func add(_ manifest: Data) throws -> ExtensionInfo {
    let path = "\(home.path)/local.json"
    try manifest.write(to: URL(fileURLWithPath: path))
    return try JSONCoding.convert(try call("extension-add", ["path": .string(path)]), to: ExtensionInfo.self)
  }

  // MARK: What sbd has

  func infos() throws -> [ExtensionInfo] {
    try JSONCoding.convert(try call("extensions"), to: [ExtensionInfo].self)
  }

  func info() throws -> ExtensionInfo { try #require(try infos().first { $0.id == Sample.id }) }

  /// The message of the state `failed`, or nil for any other state.
  func failure() throws -> String? {
    if case .failed(let why) = try info().state { why } else { nil }
  }

  /// What sbd says of the sample's one setting, the API key.
  func keyState() throws -> KeyState {
    let setting = try #require(try info().settings.first)
    return KeyState(isSet: setting.isSet, isUnknown: setting.isUnknown ?? false)
  }

  static func keyArguments(_ key: JSON) -> [String: JSON] { ["id": .string(Sample.id), "values": ["token": key]] }

  func setKey(_ key: JSON) throws { try call("extension-settings", Self.keyArguments(key)) }

  var itemsFile: URL { URL(fileURLWithPath: ManifestSource.cacheFile(folder)) }

  /// config.json's entry of the extension.
  func saved() -> InstalledExtension? { home.loadConfig().extensions.installed[Sample.id] }

  var savedOrder: [String] { home.loadConfig().extensions.order }

  var folder: String { "\(home.extensions)/\(Sample.id)" }

  private var manifestFile: URL { URL(fileURLWithPath: "\(folder)/manifest.json") }

  /// The bytes of the installed manifest, or nil without one.
  func cached() -> Data? { try? Data(contentsOf: manifestFile) }

  func overwriteCache(_ data: Data) throws { try data.write(to: manifestFile) }

  func config() throws -> Data { try Data(contentsOf: URL(fileURLWithPath: home.config)) }

  /// Runs `body` while sbd can't save an extension's entry in config.json.
  func withUnsavableConfig(_ body: () throws -> Void) throws {
    let good = try config()
    defer { try? good.write(to: URL(fileURLWithPath: home.config)) }
    var settings = try #require(JSON.parse(good)?.object)
    var section = try #require(settings["extensions"]?.object)
    section["installed"] = "broken"
    settings["extensions"] = .object(section)
    try JSON.object(settings).text.write(toFile: home.config, atomically: true, encoding: .utf8)
    try body()
  }
}

/// The four requests that preview, install, and order extensions, and the checks at each load. `FakeContents` stands
/// for gh, and the manifests need no sign-in.
@Suite struct ExtensionInstallTests {
  // MARK: Preview

  @Test func aPreviewOffersThePinnedManifestAndChangesNothing() throws {
    let b = try InstallBench()
    let source = try b.publish()
    let before = try b.config()

    let offer = try b.preview()

    #expect(offer.id == Sample.id)
    #expect(offer.version == "1.0.0")
    #expect(offer.source == source)
    #expect(offer.sha256 == source.pin.sha256)
    #expect(offer.permissions.hash == (try hash(Sample.bytes())))
    #expect(offer.approvedPermissions == nil)
    #expect(offer.needsReview)
    #expect(try b.infos().isEmpty)
    #expect(try b.config() == before)
    #expect(!FileManager.default.fileExists(atPath: b.folder))
  }

  @Test func aPreviewOfAFileOffersItsManifestWithoutASource() throws {
    let b = try InstallBench()
    let before = try b.config()

    let offer = try b.preview(["file": .string(Sample.bytes().base64EncodedString())])

    #expect(offer.id == Sample.id)
    #expect(offer.source == nil)
    #expect(offer.sha256 == sha256Hex(Sample.bytes()))
    #expect(offer.needsReview)
    #expect(b.github.calls.isEmpty)
    #expect(try b.config() == before)
    #expect(!FileManager.default.fileExists(atPath: b.folder))
  }

  /// The old version stays in place with its approval while the user looks at the new one.
  @Test func aPreviewOfAnUpdateKeepsTheOldVersion() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    try b.publish(Sample.bytes(anotherTool.merging(["version": "2.0.0"]) { $1 }), commit: laterCommit)

    let offer = try b.preview()

    #expect(offer.version == "2.0.0")
    #expect(offer.needsReview)
    #expect(offer.approvedPermissions?.hash == (try hash(Sample.bytes())))
    #expect(try b.info().version == "1.0.0")
    #expect(try b.info().approved)
    #expect(b.cached() == Sample.bytes())
  }

  @Test func anUpdateWithTheSamePermissionsNeedsNoReview() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    try b.publish(Sample.bytes(["version": "2.0.0"]), commit: laterCommit)

    #expect(try !b.preview().needsReview)
  }

  @Test func anIdThatNoMarketplaceHasIsRefused() throws {
    let b = try InstallBench()

    let error = try b.refusal("extension-preview", ["id": .string(Sample.id)])

    #expect(error.contains(Sample.id), "\(error)")
  }

  /// Without the reason, sbd says only that no marketplace has the extension.
  @Test func anEntryThatSbdCanNotTakeIsRefusedWithItsReason() throws {
    let b = try InstallBench()
    try b.publish()
    try b.skipEntry()
    let skipped = try b.refusal("extension-preview", ["id": .string(Sample.id)])
    b.github.answer(
      Sample.marketplace.apiPath, CommandResult(status: 4, stdout: "", stderr: "please run:  gh auth login\n"))
    let unread = try b.refusal("extension-preview", ["id": .string(Sample.id)])

    #expect(skipped.contains("runs code on this Mac"), "\(skipped)")
    #expect(unread.contains("gh auth login"), "\(unread)")
  }

  @Test func anIdInTwoMarketplacesNeedsTheMarketplacesName() throws {
    let b = try InstallBench(marketplaces: [Sample.marketplace, Sample.otherMarketplace])
    try b.publish()
    try b.publish(in: Sample.otherMarketplace)

    let error = try b.refusal("extension-preview", ["id": .string(Sample.id)])
    let offer = try b.preview(["id": .string(Sample.id), "marketplace": .string(Sample.otherMarketplace.text)])

    #expect(error.contains(Sample.marketplace.text) && error.contains(Sample.otherMarketplace.text), "\(error)")
    #expect(error.contains("--from \(Sample.marketplace.text)"), "\(error)")
    #expect(offer.source?.marketplace == Sample.otherMarketplace)
  }

  /// config.json names only the first marketplace. The other one serves a good entry.
  @Test func aMarketplaceThatConfigDoesNotNameIsNeverRead() throws {
    let b = try InstallBench()
    let manifest = Sample.bytes()
    let source = try b.publish(manifest, in: Sample.otherMarketplace)

    _ = try b.refusal(
      "extension-preview", ["id": .string(Sample.id), "marketplace": .string(Sample.otherMarketplace.text)])
    _ = try b.refusal("extension-install", try InstallBench.approval(of: manifest, from: source))

    #expect(!b.github.calls.contains(Sample.otherMarketplace.apiPath))
    #expect(!b.github.calls.contains(source.pin.apiPath))
    #expect(try b.infos().isEmpty)
  }

  /// The manifest's error names an unknown key as the file spells it.
  @Test func theErrorOfAFetchedManifestHoldsNoHiddenCharacter() throws {
    let b = try InstallBench()
    try b.publish(Sample.bytes(["sb\u{202E}\u{1B}test": 1]))

    let error = try b.refusal("extension-preview", ["id": .string(Sample.id)])

    #expect(error.contains("unknown key"), "\(error)")
    #expect(!error.unicodeScalars.contains("\u{202E}") && !error.unicodeScalars.contains("\u{1B}"))
  }

  // MARK: Install

  @Test func anInstallWritesThePinnedBytesAndSavesTheApprovalWithTheSource() throws {
    let b = try InstallBench()
    let source = try b.publish()

    let info = try b.installOffer()

    #expect(info.approved)
    #expect(info.source == source)
    #expect(info.state == .ready)
    #expect(b.cached() == Sample.bytes())
    #expect(b.saved() == InstalledExtension(approved: try hash(Sample.bytes()), source: source))
  }

  @Test func anInstallOfAFileWritesItsBytesWithoutASource() throws {
    let b = try InstallBench()

    let info = try b.install(try InstallBench.approval(ofFile: Sample.bytes()))

    #expect(info.approved)
    #expect(info.source == nil)
    #expect(b.cached() == Sample.bytes())
    #expect(b.saved() == InstalledExtension(approved: try hash(Sample.bytes())))
    #expect(b.github.calls.isEmpty)
  }

  @Test func anApprovedUpdateReplacesTheManifestTheApprovalAndTheSource() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    let update = Sample.bytes(anotherTool.merging(["version": "2.0.0"]) { $1 })
    let source = try b.publish(update, commit: laterCommit)

    let info = try b.installOffer()

    #expect(info.version == "2.0.0")
    #expect(info.approved)
    #expect(b.cached() == update)
    #expect(b.saved() == InstalledExtension(approved: try hash(update), source: source))
  }

  /// A request without one of its approvals says less than what the user saw, so sbd takes no part for granted.
  @Test(arguments: ["sha256", "permissions", "source"]) func anInstallWithoutAPartOfTheApprovalIsRefused(
    _ key: String
  ) throws {
    let b = try InstallBench()
    try b.publish()
    var args = try InstallBench.approval(of: try b.preview())
    args[key] = nil

    let error = try b.refusal("extension-install", args)

    #expect(error.contains(key), "\(error)")
    #expect(try b.infos().isEmpty)
    #expect(b.cached() == nil)
  }

  @Test(arguments: ["sha256", "permissions"]) func anInstallOfAFileWithoutAPartOfTheApprovalIsRefused(
    _ key: String
  ) throws {
    let b = try InstallBench()
    var args = try InstallBench.approval(ofFile: Sample.bytes())
    args[key] = nil

    let error = try b.refusal("extension-install", args)

    #expect(error.contains(key), "\(error)")
    #expect(try b.infos().isEmpty)
    #expect(b.cached() == nil)
  }

  /// The user approved another set than the one of the bytes, which have the right hash.
  @Test(arguments: [true, false]) func anInstallWithAnotherPermissionHashIsRefused(_ fromFile: Bool) throws {
    let b = try InstallBench()
    try b.publish()
    var args =
      fromFile ? try InstallBench.approval(ofFile: Sample.bytes()) : try InstallBench.approval(of: try b.preview())
    args["permissions"] = .string(try hash(Sample.bytes(anotherTool)))

    let error = try b.refusal("extension-install", args)

    #expect(error.contains("permissions"), "\(error)")
    #expect(try b.infos().isEmpty)
    #expect(b.cached() == nil)
  }

  /// A client that is older than sbd drops a part of the set that it doesn't know, so its user never saw that part.
  @Test func anApprovalOfASetThatLacksAPartIsRefused() throws {
    let b = try InstallBench()
    try b.publish(Sample.bytes(["sessionMcp": true]))
    var answer = try #require(try b.call("extension-preview", ["id": .string(Sample.id)]).object)
    var permissions = try #require(answer["permissions"]?.object)
    try #require(permissions.removeValue(forKey: "sessionServer") == true)
    answer["permissions"] = .object(permissions)
    let seen = try JSONCoding.convert(JSON.object(answer), to: ExtensionOffer.self)

    let error = try b.refusal("extension-install", try InstallBench.approval(of: seen))

    #expect(error.contains("asks for other permissions"), "\(error)")
    #expect(try b.infos().isEmpty)
    #expect(b.cached() == nil)
  }

  // MARK: What changes between the preview and the install

  enum SourceField: String, CaseIterable, CustomTestStringConvertible {
    case marketplace, repo, path, commit, publisher

    /// Lists the same bytes with only this field changed.
    fileprivate func change(_ b: InstallBench) throws {
      switch self {
      case .marketplace:
        b.withdraw()
        try b.publish(in: Sample.otherMarketplace)
      case .repo: try b.publish(repo: "acme/other-extensions")
      case .path: try b.publish(path: "other/switchboard-extension.json")
      case .commit: try b.publish(commit: laterCommit)
      case .publisher: try b.publish(publisher: "Umbrella")
      }
    }
  }

  /// The bytes and their hash stay, so only the comparison of the source refuses. The second install shows that the
  /// changed entry is a good one.
  @Test(arguments: SourceField.allCases) func aSourceThatChangedSinceThePreviewIsRefused(_ field: SourceField) throws {
    let b = try InstallBench(marketplaces: [Sample.marketplace, Sample.otherMarketplace])
    try b.publish()
    let seen = try b.preview()
    try field.change(b)

    _ = try b.refusal("extension-install", try InstallBench.approval(of: seen))

    #expect(try b.infos().isEmpty)
    #expect(b.cached() == nil)
    let now = try b.preview()
    #expect(now.sha256 == seen.sha256 && now.source != seen.source)
    #expect(try b.install(try InstallBench.approval(of: now)).approved)
  }

  /// An update by the same rule: the old version and its source stay.
  @Test func anUpdateWhosePublisherChangedSinceThePreviewKeepsTheOldVersion() throws {
    let b = try InstallBench()
    let old = try b.publish()
    try b.installOffer()
    let update = Sample.bytes(["version": "2.0.0"])
    try b.publish(update, commit: laterCommit)
    let seen = try b.preview()
    try b.publish(update, commit: laterCommit, publisher: "Umbrella")

    _ = try b.refusal("extension-install", try InstallBench.approval(of: seen))

    #expect(b.cached() == Sample.bytes())
    #expect(b.saved()?.source == old)
  }

  /// The new version asks for the same permissions, so the permission hash alone would let it through.
  @Test func aPinThatMovedSinceThePreviewIsRefused() throws {
    let b = try InstallBench()
    let moved = Sample.bytes(anotherTitle)
    try #require(try hash(moved) == hash(Sample.bytes()))
    try b.publish()
    let seen = try b.preview()
    let source = try b.publish(moved, commit: laterCommit)
    var newSource = try InstallBench.approval(of: seen)
    newSource["source"] = try JSON(encoding: source)

    _ = try b.refusal("extension-install", try InstallBench.approval(of: seen))
    // The source is right now, and only the hash of the bytes is the one that the user saw.
    _ = try b.refusal("extension-install", newSource)

    #expect(try b.infos().isEmpty)
    #expect(b.cached() == nil)
  }

  @Test func aFileThatChangedSinceThePreviewIsRefusedAlsoWithTheSamePermissions() throws {
    let b = try InstallBench()
    let changed = Sample.bytes(anotherTitle)
    try #require(try hash(changed) == hash(Sample.bytes()))
    var args = try InstallBench.approval(ofFile: Sample.bytes())
    args["file"] = .string(changed.base64EncodedString())

    _ = try b.refusal("extension-install", args)

    #expect(try b.infos().isEmpty)
    #expect(b.cached() == nil)
  }

  // MARK: Files that sbd can't take

  static let badFiles: [Named<String>] = {
    let good = SampleExtension.bytes()
    let over = good + Data(repeating: 0x20, count: ExtensionManifest.maxBytes + 1 - good.count)
    return [
      Named("text that isn't base64", "{not base64}"),
      Named("a path", "/tmp/tickets.json"),
      Named("nothing", ""),
      Named("bytes that aren't UTF-8", SampleExtension.notUTF8().base64EncodedString()),
      Named("one byte over the limit", over.base64EncodedString()),
      Named("no manifest", Data("[]".utf8).base64EncodedString()),
    ]
  }()

  /// The hashes in the request are right for the bytes, so only the check of the file itself refuses.
  @Test(arguments: badFiles) func aBadFileIsRefusedByThePreviewAndTheInstall(_ file: Named<String>) throws {
    let b = try InstallBench()
    let bytes = Data(base64Encoded: file.value) ?? Data()

    _ = try b.refusal("extension-preview", ["file": .string(file.value)])
    _ = try b.refusal(
      "extension-install",
      [
        "file": .string(file.value), "sha256": .string(sha256Hex(bytes)),
        "permissions": .string(try hash(Sample.bytes())),
      ])

    #expect(try b.infos().isEmpty)
    #expect(b.cached() == nil)
  }

  @Test func aFileAtTheLimitIsTaken() throws {
    let b = try InstallBench()
    let good = Sample.bytes()
    let full = good + Data(repeating: 0x20, count: ExtensionManifest.maxBytes - good.count)

    #expect(try b.install(try InstallBench.approval(ofFile: full)).approved)

    #expect(b.cached() == full)
  }

  /// A request can't approve one thing and install another.
  @Test(arguments: ["id", "source"]) func aRequestWithAFileAndAnEntryIsRefused(_ key: String) throws {
    let b = try InstallBench()
    let source = try b.publish()
    let entry = try InstallBench.approval(of: Sample.bytes(), from: source)
    for file in [JSON.string(Sample.bytes().base64EncodedString()), .null] {
      var args = try InstallBench.approval(ofFile: Sample.bytes())
      args["file"] = file
      args[key] = entry[key]

      _ = try b.refusal("extension-preview", args)
      _ = try b.refusal("extension-install", args)
    }

    #expect(b.github.calls.isEmpty)
    #expect(try b.infos().isEmpty)
  }

  /// The text with a replacement character is a good manifest.
  @Test func aFileThatIsNotUTF8IsRefusedByAddAndAtTheLoad() throws {
    let b = try InstallBench()
    let data = Sample.notUTF8()

    let error = #expect(throws: APIError.self) { try b.add(data) }
    #expect(error?.description.contains("UTF-8") == true, "\(error?.description ?? "no error")")
    #expect(try b.infos().isEmpty)

    try b.install(try InstallBench.approval(ofFile: Sample.bytes()))
    try b.overwriteCache(data)
    try b.restart()
    #expect(try b.failure()?.contains("UTF-8") == true)
  }

  // MARK: Whose extension it is

  @Test func thePreviewOfAnInstalledExtensionReadsOnlyItsOwnMarketplace() throws {
    let b = try InstallBench(marketplaces: [Sample.marketplace, Sample.otherMarketplace])
    let source = try b.publish()
    try b.installOffer()
    try b.publish(in: Sample.otherMarketplace)
    let calls = b.github.calls.count

    #expect(try b.preview().source == source)
    #expect(
      b.github.calls.dropFirst(calls) == [Sample.marketplace.apiPath, source.pin.apiPath, source.pin.comparePath])
    let error = try b.refusal(
      "extension-preview", ["id": .string(Sample.id), "marketplace": .string(Sample.otherMarketplace.text)])
    #expect(error.contains("sb ext rm \(Sample.id)"), "\(error)")
  }

  /// The user saw the preview while the commit was on the default branch.
  @Test func anInstallRefusesACommitThatLeftTheDefaultBranch() throws {
    let b = try InstallBench()
    let source = try b.publish()
    let offer = try b.preview()
    b.github.serve(source.pin, Sample.bytes(), status: "diverged")

    let error = try b.refusal("extension-install", try InstallBench.approval(of: offer))

    #expect(error.contains("isn't on the default branch"), "\(error)")
    #expect(b.cached() == nil)
  }

  @Test func aManifestWithAnotherIdThanItsEntryIsRefused() throws {
    let b = try InstallBench()
    let manifest = Sample.bytes(["id": "acme.other"])
    let source = try b.publish(manifest)

    let previewed = try b.refusal("extension-preview", ["id": .string(Sample.id)])
    let installed = try b.refusal("extension-install", try InstallBench.approval(of: manifest, from: source))

    #expect(previewed.contains("acme.other"), "\(previewed)")
    #expect(installed.contains("acme.other"), "\(installed)")
    #expect(try b.infos().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: "\(b.home.extensions)/acme.other"))
  }

  /// The other marketplace offers the same id, repository, and publisher.
  @Test func anotherMarketplaceCanNotReplaceAnInstalledExtension() throws {
    let b = try InstallBench(marketplaces: [Sample.marketplace, Sample.otherMarketplace])
    let old = try b.publish()
    try b.installOffer()
    b.withdraw()
    let update = Sample.bytes(["version": "2.0.0"])
    let source = try b.publish(update, commit: laterCommit, in: Sample.otherMarketplace)

    _ = try b.refusal("extension-install", try InstallBench.approval(of: update, from: source))

    #expect(b.cached() == Sample.bytes())
    #expect(b.saved() == InstalledExtension(approved: try hash(Sample.bytes()), source: old))
    #expect(try b.info().state == .ready)
  }

  @Test func aMarketplaceCanNotReplaceALocalExtension() throws {
    let b = try InstallBench()
    try b.install(try InstallBench.approval(ofFile: Sample.bytes()))
    let update = Sample.bytes(["version": "2.0.0"])
    let source = try b.publish(update)

    _ = try b.refusal("extension-install", try InstallBench.approval(of: update, from: source))

    #expect(b.cached() == Sample.bytes())
    #expect(b.saved() == InstalledExtension(approved: try hash(Sample.bytes())))
  }

  /// An entry that kept its source would fail the hash check at the next load, and an update would replace the file.
  @Test(arguments: ["extension-install", "extension-add"]) func aFileOverAMarketplaceInstallClearsItsSource(
    _ op: String
  ) throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    let file = Sample.bytes(anotherTitle)

    let info = op == "extension-add" ? try b.add(file) : try b.install(try InstallBench.approval(ofFile: file))

    #expect(info.source == nil)
    #expect(info.approved, "the permissions are the ones that the user approved")
    #expect(b.saved() == InstalledExtension(approved: try hash(file)))
    try b.restart()
    #expect(try b.info().state == .ready)
  }

  @Test func aLocalFileOverALocalInstallReplacesIt() throws {
    let b = try InstallBench()
    try b.install(try InstallBench.approval(ofFile: Sample.bytes()))
    let file = Sample.bytes(anotherTool)

    #expect(try b.install(try InstallBench.approval(ofFile: file)).approved)

    #expect(b.cached() == file)
    #expect(b.saved() == InstalledExtension(approved: try hash(file)))
  }

  // MARK: Changes during the download

  /// Each change runs while gh reads the new manifest. It also shows that sbd holds neither the lock of the changes
  /// nor the state queue meanwhile, because the change itself needs both.
  @Test func anExtensionTurnedOffDuringTheDownloadStaysAsItIs() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    let source = try b.publish(Sample.bytes(["version": "2.0.0"]), commit: laterCommit)
    let args = try InstallBench.approval(of: try b.preview())
    b.github.beforeNext(source.pin.apiPath) {
      try b.call("extension-enable", ["id": .string(Sample.id), "enabled": false])
    }

    _ = try b.refusal("extension-install", args)

    #expect(try b.info().version == "1.0.0")
    #expect(try !b.info().enabled)
    #expect(b.saved()?.enabled == false)
    #expect(b.cached() == Sample.bytes())
  }

  @Test func anExtensionRemovedDuringTheDownloadStaysRemoved() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    let source = try b.publish(Sample.bytes(["version": "2.0.0"]), commit: laterCommit)
    let args = try InstallBench.approval(of: try b.preview())
    b.github.beforeNext(source.pin.apiPath) { try b.call("extension-rm", ["id": .string(Sample.id)]) }

    _ = try b.refusal("extension-install", args)

    #expect(try b.infos().isEmpty)
    #expect(b.saved() == nil)
    #expect(!FileManager.default.fileExists(atPath: b.folder))
  }

  @Test func aLocalInstallDuringTheDownloadStays() throws {
    let b = try InstallBench()
    let source = try b.publish()
    let args = try InstallBench.approval(of: try b.preview())
    let local = Sample.bytes(["version": "0.1.0"])
    b.github.beforeNext(source.pin.apiPath) { try b.add(local) }

    _ = try b.refusal("extension-install", args)

    #expect(try b.info().version == "0.1.0")
    #expect(try !b.info().approved)
    #expect(b.saved() == InstalledExtension())
  }

  @Test func aSettingChangedDuringTheDownloadStays() throws {
    let b = try InstallBench()
    let settings: [String: JSON] = [
      "settings": [["key": "team", "label": "Team", "type": "string", "optional": true]]
    ]
    let old = try b.publish(Sample.bytes(settings))
    try b.installOffer()
    let source = try b.publish(Sample.bytes(settings.merging(["version": "2.0.0"]) { $1 }), commit: laterCommit)
    let args = try InstallBench.approval(of: try b.preview())
    b.github.beforeNext(source.pin.apiPath) {
      try b.call("extension-settings", ["id": .string(Sample.id), "values": ["team": "infra"]])
    }

    let error = try b.refusal("extension-install", args)

    #expect(error.contains("changed during the download"), "\(error)")
    #expect(try b.info().version == "1.0.0")
    #expect(try b.info().settings.map(\.value) == ["infra"])
    #expect(b.cached() == Sample.bytes(settings))
    #expect(
      b.saved()
        == InstalledExtension(
          approved: try hash(Sample.bytes(settings)), settings: ["team": "infra"], source: old))
  }

  // MARK: Settings that aren't secret

  private static func teamSetting(default value: JSON? = nil) -> [String: JSON] {
    var setting: [String: JSON] = ["key": "team", "label": "Team", "type": "string"]
    setting["default"] = value
    return ["settings": [.object(setting)]]
  }

  private static func team(_ value: JSON) -> [String: JSON] {
    ["id": .string(Sample.id), "values": ["team": value]]
  }

  /// A list of reviewers holds many UUIDs. An item's id keeps its limit of 200.
  @Test func aSettingTakes2000CharactersAndNoMore() throws {
    let b = try InstallBench()
    try b.add(Sample.bytes(Self.teamSetting()))
    let longest = String(repeating: "x", count: 2_000)

    try b.call("extension-settings", Self.team(.string(longest)))
    let error = try b.refusal("extension-settings", Self.team(.string(longest + "x")))

    #expect(error.contains("2,000") && !error.contains("xxx"), "\(error)")
    #expect(try b.info().settings.map(\.value) == [longest])
    #expect(!WorkItems.validId(longest))
  }

  @Test(arguments: ["", "a\nb", " a", "a ", "a\u{200B}"])
  func aSettingIsStillOneLineWithoutASpaceAtEitherEnd(_ value: String) throws {
    let b = try InstallBench()
    try b.add(Sample.bytes(Self.teamSetting()))

    let error = try b.refusal("extension-settings", Self.team(.string(value)))

    #expect(error.contains("team"), "\(error)")
    #expect(b.saved()?.settings == [:])
  }

  /// config.json holds only what the user set, so an update can bring another default.
  @Test func aDefaultIsTheValueWhileTheUserSetsNone() throws {
    let b = try InstallBench()
    try b.add(Sample.bytes(Self.teamSetting(default: "infra")))
    func setting() throws -> ExtensionInfo.Setting { try #require(try b.info().settings.first) }

    #expect(try setting().value == "infra")
    #expect(try setting().isDefault == true)
    #expect(b.saved()?.settings == [:])

    try b.call("extension-settings", Self.team("ops"))
    #expect(try setting().value == "ops")
    #expect(try setting().isDefault != true)

    try b.call("extension-settings", Self.team(.null))
    #expect(try setting().value == "infra")
    #expect(try setting().isDefault == true)

    try b.add(Sample.bytes(Self.teamSetting(default: "web")))
    #expect(try setting().value == "web")
  }

  /// The second install begins and ends while gh still reads the manifest of the first.
  @Test func anInstallThatAnotherOneOvertookIsRefused() throws {
    let b = try InstallBench()
    let first = try b.publish()
    let args = try InstallBench.approval(of: try b.preview())
    let newer = Sample.bytes(anotherTool.merging(["version": "2.0.0"]) { $1 })
    var second: ExtensionOrigin?
    b.github.beforeNext(first.pin.apiPath) {
      second = try b.publish(newer, commit: laterCommit)
      try b.installOffer()
    }

    let error = try b.refusal("extension-install", args)

    #expect(error.contains("changed during the download"), "\(error)")
    #expect(b.cached() == newer)
    #expect(b.saved() == InstalledExtension(approved: try hash(newer), source: second))
    #expect(try b.info().state == .ready)
  }

  /// A request, and which of its reads of GitHub the change runs in.
  enum Download: String, CaseIterable, CustomTestStringConvertible {
    case browseList, previewList, previewManifest, installList, installManifest
  }

  /// A change of another extension needs the lock of the changes and the state queue. If sbd held one of them while gh
  /// ran, the two requests would wait for each other until the limit of `call`.
  @Test(arguments: Download.allCases) func anotherExtensionCanChangeDuringEachDownload(_ download: Download) throws {
    let b = try InstallBench()
    let other = "acme.other"
    try b.install(try InstallBench.approval(ofFile: Sample.bytes(["id": .string(other)])))
    let source = try b.publish()
    let isManifest = download == .previewManifest || download == .installManifest
    b.github.beforeNext(isManifest ? source.pin.apiPath : Sample.marketplace.apiPath) {
      try b.call("extension-enable", ["id": .string(other), "enabled": false])
    }

    switch download {
    case .browseList: try b.call("extension-browse")
    case .previewList, .previewManifest: _ = try b.preview()
    case .installList, .installManifest:
      try b.install(try InstallBench.approval(of: Sample.bytes(), from: source))
    }

    #expect(try b.infos().first { $0.id == other }?.enabled == false)
  }

  // MARK: A save that fails

  @Test(arguments: [true, false]) func anUpdateThatCanNotBeSavedKeepsTheOldVersion(_ fromFile: Bool) throws {
    let b = try InstallBench()
    let old = try b.publish()
    try b.installOffer()
    let update = Sample.bytes(anotherTool.merging(["version": "2.0.0"]) { $1 })
    try b.publish(update, commit: laterCommit)
    let args = fromFile ? try InstallBench.approval(ofFile: update) : try InstallBench.approval(of: try b.preview())

    try b.withUnsavableConfig { _ = try b.refusal("extension-install", args) }

    for _ in 0..<2 {
      let info = try b.info()
      #expect(info.version == "1.0.0" && info.approved)
      #expect(info.state == .ready)
      #expect(info.source == old)
      #expect(b.cached() == Sample.bytes())
      try b.restart()
    }
  }

  @Test func aFirstInstallThatCanNotBeSavedInstallsNothing() throws {
    let b = try InstallBench()
    try b.publish()
    let args = try InstallBench.approval(of: try b.preview())

    try b.withUnsavableConfig { _ = try b.refusal("extension-install", args) }

    #expect(try b.infos().isEmpty)
    #expect(b.saved() == nil)
    #expect(b.cached() == nil)
    #expect(try b.installOffer().approved)
  }

  // MARK: The hash at each load

  /// Bytes in the cached manifest that the entry's pin doesn't name. Each is a manifest that sbd could load, and only
  /// the last one asks for other permissions.
  static let changedCaches: [Named<Data>] = [
    Named("one more line break", SampleExtension.bytes() + Data("\n".utf8)),
    Named("another path for the title", SampleExtension.bytes(anotherTitle)),
    // sbd stopped after it wrote the manifest of an update and before it saved the entry.
    Named("the next version", SampleExtension.bytes(anotherTool.merging(["version": "2.0.0"]) { $1 })),
  ]

  @Test(arguments: changedCaches) func aChangedCachedManifestLoadsAsFailed(_ changed: Named<Data>) throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    try #require(b.service.extensions.sources[Sample.id] != nil)
    try b.overwriteCache(changed.value)

    try b.restart()

    let why = try #require(try b.failure())
    #expect(why.contains("sb ext update \(Sample.id)"), "\(why)")
    #expect(b.service.extensions.sources[Sample.id] == nil)
    #expect(try !b.info().approved)
  }

  @Test func aMissingCachedManifestSaysHowToRepairIt() throws {
    let b = try InstallBench()
    let source = try b.publish()
    try b.installOffer()
    try FileManager.default.removeItem(atPath: "\(b.folder)/manifest.json")
    try b.restart()

    #expect(try b.failure()?.contains("sb ext update \(Sample.id)") == true)
    #expect(try b.info().source == source)
    try b.installOffer()
    #expect(try b.info().state == .ready)
  }

  /// The error is the one of the hash, and not that the manifest has no sign-in.
  @Test func aChangedCachedManifestRefusesASignIn() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    try b.overwriteCache(Sample.bytes(anotherTitle))
    try b.restart()

    let error = try b.refusal("extension-signin", ["id": .string(Sample.id)])

    #expect(error.contains("sb ext update \(Sample.id)"), "\(error)")
  }

  private static let hosts: JSON = ["issuer": "a.test", "page": "b.test", "token": "a.test"]

  @Test(
    arguments: [
      JSON.null, "a.test", hosts, ["server": "https://a.test/mcp"], ["hosts": hosts],
      ["server": "https://a.test/mcp", "hosts": ["issuer": "a.test", "page": "b.test"]],
    ])
  func aSignInWithAnAnswerThatCannotBeReadIsRefused(_ answer: JSON) throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()

    let error = try b.refusal("extension-signin", ["id": .string(Sample.id), "answer": answer])

    #expect(error.contains("needs the answer"), "\(error)")
  }

  /// The user could otherwise approve the permissions of bytes that no marketplace pins.
  @Test func aChangedCachedManifestCanNotBeApproved() throws {
    let b = try InstallBench()
    let source = try b.publish()
    try b.installOffer()
    let changed = Sample.bytes(anotherTool)
    try b.overwriteCache(changed)
    try b.restart()

    for manifest in [changed, Sample.bytes()] {
      let error = try b.refusal(
        "extension-approve", ["id": .string(Sample.id), "permissions": .string(try hash(manifest))])
      #expect(error.contains("sb ext update \(Sample.id)"), "\(error)")
    }

    #expect(b.saved() == InstalledExtension(approved: try hash(Sample.bytes()), source: source))
    #expect(b.service.extensions.sources[Sample.id] == nil)
  }

  private static func withSignIn(
    _ url: String = FakeSignInServer.mcp, clientId: String? = nil, callbackPort: Int? = nil,
    changes: [String: JSON] = [:]
  ) -> Data {
    var server: [String: JSON] = ["transport": "http", "url": .string(url), "auth": "oauth"]
    if let clientId {
      var client: [String: JSON] = ["clientId": .string(clientId)]
      if let callbackPort { client["callbackPort"] = .number(Double(callbackPort)) }
      server["oauth"] = .object(client)
    }
    return Sample.bytes(changes.merging(["server": .object(server)]) { $1 })
  }

  private static let withKey: [String: JSON] = [
    "server": [
      "transport": "http", "url": .string(FakeSignInServer.mcp), "auth": "apiKey",
      "apiKey": ["header": "X-Key", "setting": "token"],
    ],
    "settings": [["key": "token", "label": "API key", "type": "secret"]],
  ]

  /// An installed extension with a sign-in in the Keychain, after a restart with a damaged cached manifest.
  /// `clientId` is the one that the manifest names.
  private func damagedWithSignIn(
    _ keychain: SignInKeychain, _ manifest: Data = withSignIn(), clientId: String? = nil
  ) throws -> InstallBench {
    let b = try InstallBench(security: keychain.path)
    try b.publish(manifest)
    try b.installOffer()
    try keychain.seed(
      MCPOAuth.Record(
        server: FakeSignInServer.mcp, manifestClientId: clientId, resource: FakeSignInServer.mcp,
        issuer: FakeSignInServer.issuer, clientId: clientId ?? "client-0000", clientSecret: nil, clientAuth: .none,
        tokenEndpoint: FakeSignInServer.token, refreshToken: "sbtest-refresh", accessToken: "sbtest-access"))
    try b.overwriteCache(Sample.bytes(anotherTitle))
    try b.restart()
    try #require(try b.failure() != nil)
    try #require(keychain.items.contains(SignInKeychain.item()))
    return b
  }

  private static let otherSignIns = [
    Named("another server", withSignIn("https://bugs.example.com/mcp")),
    Named("another path on the same server", withSignIn("https://tickets.example.com/v2/mcp")),
    Named("another client", withSignIn(clientId: "switchboard-desktop")),
    Named("no sign-in", Sample.bytes()),
    Named("an API key", Sample.bytes(withKey)),
  ]

  /// After the restart sbd can't read which server the old manifest had, and the Keychain still holds its sign-in.
  @Test(arguments: otherSignIns) func aRepairThatMovesToAnotherServerDeletesTheOldSignIn(_ moved: Named<Data>) throws {
    let keychain = try SignInKeychain()
    defer { keychain.remove() }
    let b = try damagedWithSignIn(keychain)
    try b.publish(moved.value, commit: laterCommit)

    try b.installOffer()

    #expect(b.cached() == moved.value)
    #expect(keychain.items.isEmpty)
  }

  /// The same version, and an update that asks for one more tool of the same server.
  @Test(arguments: [[:], anotherTool]) func aRepairOnTheSameServerKeepsTheSignIn(_ changes: [String: JSON]) throws {
    let keychain = try SignInKeychain()
    defer { keychain.remove() }
    let b = try damagedWithSignIn(keychain)
    let record = keychain.record()
    let manifest = Self.withSignIn(changes: changes)
    try b.publish(manifest, commit: laterCommit)

    let info = try b.installOffer()

    #expect(b.cached() == manifest)
    #expect(record != nil && keychain.record() == record)
    #expect(info.signIn?.signedIn == true)
  }

  /// The saved sign-in doesn't hold the port, and the tokens still go to the same server.
  @Test func aRepairWithAnotherCallbackPortKeepsTheSignIn() throws {
    let keychain = try SignInKeychain()
    defer { keychain.remove() }
    let client = "switchboard-desktop"
    let b = try damagedWithSignIn(
      keychain, Self.withSignIn(clientId: client, callbackPort: 8_765), clientId: client)
    let record = keychain.record()
    let manifest = Self.withSignIn(clientId: client, callbackPort: 8_766)
    try b.publish(manifest, commit: laterCommit)

    let info = try b.installOffer()

    #expect(b.cached() == manifest)
    #expect(record != nil && keychain.record() == record)
    #expect(info.signIn?.signedIn == true)
  }

  /// A sign-in that sbd can't read could belong to any server.
  @Test func aRepairWithAnUnreadableSignInDeletesIt() throws {
    let keychain = try SignInKeychain()
    defer { keychain.remove() }
    let b = try damagedWithSignIn(keychain)
    try keychain.fail(.find)
    try b.publish(Self.withSignIn(changes: anotherTool), commit: laterCommit)

    try b.installOffer()

    #expect(keychain.items.isEmpty)
  }

  @Test func aRepairThatCanNotDeleteTheOldSignInInstallsNothing() throws {
    let keychain = try SignInKeychain()
    defer { keychain.remove() }
    let b = try damagedWithSignIn(keychain)
    let (cached, saved) = (b.cached(), b.saved())
    try keychain.fail(.delete)
    try b.publish(Self.withSignIn("https://bugs.example.com/mcp"), commit: laterCommit)

    let offer = try b.preview()
    _ = try b.refusal("extension-install", InstallBench.approval(of: offer))

    #expect(b.cached() == cached)
    #expect(b.saved() == saved)
  }

  /// What a repair on the same server keeps.
  enum KeptItem: String, CaseIterable, CustomTestStringConvertible {
    case key, signIn

    var testDescription: String { rawValue }
    var item: String {
      self == .key ? "switchboard-ext-\(Sample.id),https:tickets.example.com:443" : SignInKeychain.item()
    }
    func manifest(_ changes: [String: JSON] = [:]) -> Data {
      self == .key
        ? Sample.bytes(ExtensionInstallTests.withKey.merging(changes) { $1 })
        : ExtensionInstallTests.withSignIn(changes: changes)
    }
  }

  /// The other item is one that an earlier version left there.
  @Test(arguments: KeptItem.allCases) func aRepairThatKeepsAnItemWritesNothingToTheKeychain(_ kept: KeptItem) throws {
    let keychain = try SignInKeychain()
    defer { keychain.remove() }
    let b = try damagedWithSignIn(keychain, kept.manifest())
    func write(_ text: String, _ item: String) throws {
      try text.write(toFile: "\(keychain.dir)/items/\(item)", atomically: true, encoding: .utf8)
    }
    let key = Data("sbtest-key-0000".utf8).base64EncodedString()
    if kept == .key {
      try write(key, kept.item)
    } else {
      try write(key, "switchboard-ext-\(Sample.id),https:bugs.example.com:443")
    }
    let items = keychain.items
    try #require(items.count == 2)
    let before = try items.map { try String(contentsOfFile: "\(keychain.dir)/items/\($0)", encoding: .utf8) }
    try b.publish(kept.manifest(anotherTool), commit: laterCommit)

    let info = try b.installOffer()

    #expect(b.cached() == kept.manifest(anotherTool))
    #expect(keychain.items == items)
    #expect(try items.map { try String(contentsOfFile: "\(keychain.dir)/items/\($0)", encoding: .utf8) } == before)
    #expect(keychain.calls.allSatisfy { $0.hasPrefix("find-generic-password") }, "\(keychain.calls)")
    #expect(kept == .key ? info.settings.map(\.isSet) == [true] : info.signIn?.signedIn == true)

    try b.call("extension-rm", ["id": .string(Sample.id)])

    #expect(keychain.items.isEmpty)
  }

  // MARK: The API key and a Keychain that fails

  private static let oldKey = "sbtest-key-0000"
  private static let newKey = "sbtest-key-1111"

  /// An installed extension with `oldKey` in the Keychain and with a cache of its items.
  private func benchWithKey(_ keychain: SignInKeychain) throws -> InstallBench {
    let b = try InstallBench(security: keychain.path)
    try b.publish(Sample.bytes(Self.withKey))
    try b.installOffer()
    try b.setKey(.string(Self.oldKey))
    try #require(try b.keyState() == .init(isSet: true, isUnknown: false))
    try #require(savedKey(keychain) == Self.oldKey)
    try Data("{}".utf8).write(to: b.itemsFile)
    return b
  }

  /// The key that the stub of the Keychain holds.
  private func savedKey(_ keychain: SignInKeychain) -> String? {
    (try? String(contentsOfFile: "\(keychain.dir)/items/\(KeptItem.key.item)", encoding: .utf8))
      .flatMap { Data(base64Encoded: $0) }.map { String(decoding: $0, as: UTF8.self) }
  }

  /// A change of the key that fails: the command that fails, the value sent, the key that the Keychain then holds, and
  /// what sbd says of it.
  struct FailedChange: CustomTestStringConvertible, Sendable {
    let testDescription: String
    let command: SignInKeychain.Command
    let sent: JSON
    let left: String?
    let state: KeyState
    /// Whether the cached items stay, which only the old key's do.
    let keepsItems: Bool
  }

  private static let failedChanges = [
    // sbd deletes the old key before it adds the new one.
    FailedChange(
      testDescription: "the add of a new key fails", command: .add, sent: .string(newKey), left: nil,
      state: .init(isSet: false, isUnknown: false), keepsItems: false),
    FailedChange(
      testDescription: "the deletion for a new key fails", command: .delete, sent: .string(newKey), left: oldKey,
      state: .init(isSet: true, isUnknown: false), keepsItems: true),
    FailedChange(
      testDescription: "the deletion for no key fails", command: .delete, sent: .null, left: oldKey,
      state: .init(isSet: true, isUnknown: false), keepsItems: true),
    FailedChange(
      testDescription: "the deletion fails after it deleted the key", command: .afterDelete, sent: .string(newKey),
      left: nil, state: .init(isSet: false, isUnknown: false), keepsItems: true),
    // The Keychain has the new key, and sbd can't check it.
    FailedChange(
      testDescription: "the read of the new key fails", command: .find, sent: .string(newKey), left: newKey,
      state: .init(isSet: false, isUnknown: true), keepsItems: false),
  ]

  @Test(arguments: failedChanges) func afterAFailedChangeOfTheKeySbdSaysWhatTheKeychainHolds(_ failed: FailedChange)
    throws
  {
    let keychain = try SignInKeychain()
    defer { keychain.remove() }
    let b = try benchWithKey(keychain)
    try keychain.fail(failed.command)

    let error = try b.refusal("extension-settings", InstallBench.keyArguments(failed.sent))

    #expect(savedKey(keychain) == failed.left)
    #expect(try b.keyState() == failed.state)
    #expect(FileManager.default.fileExists(atPath: b.itemsFile.path) == failed.keepsItems)
    for text in [error, try b.call("extensions").text] {
      #expect(!text.contains(Self.oldKey) && !text.contains(Self.newKey), "\(text)")
    }

    try keychain.fail(failed.command, false)
    try b.setKey(.string(Self.newKey))

    #expect(savedKey(keychain) == Self.newKey)
    #expect(try b.keyState() == .init(isSet: true, isUnknown: false))
  }

  /// An extension that is off never reads its key by itself, so its answer stays "unknown" until the next change.
  @Test(arguments: [true, false]) func aKeyThatSbdCanNotReadAtTheStartIsUnknown(_ isOn: Bool) throws {
    let keychain = try SignInKeychain()
    defer { keychain.remove() }
    let b = try benchWithKey(keychain)
    if !isOn { try b.call("extension-enable", ["id": .string(Sample.id), "enabled": false]) }
    try keychain.fail(.find)
    let calls = keychain.calls.count

    try b.restart()

    #expect(try b.keyState() == .init(isSet: false, isUnknown: true))
    #expect(waitUntil(seconds: 10) { keychain.calls.count > calls })
    if isOn { #expect(waitUntil(seconds: 10) { (try? b.failure()) != nil }) }
    #expect(try b.keyState() == .init(isSet: false, isUnknown: true))
    #expect(savedKey(keychain) == Self.oldKey)

    try keychain.fail(.find, false)
    try b.call("extension-enable", ["id": .string(Sample.id), "enabled": .bool(isOn)])

    #expect(try b.keyState() == .init(isSet: true, isUnknown: false))
  }

  @Test(arguments: [true, false]) func aKeyOfAnUnknownStateCanBeRemoved(_ isReadable: Bool) throws {
    let keychain = try SignInKeychain()
    defer { keychain.remove() }
    let b = try benchWithKey(keychain)
    try keychain.fail(.find)
    try b.call("extension-enable", ["id": .string(Sample.id), "enabled": false])
    try #require(try b.keyState() == .init(isSet: false, isUnknown: true))
    if isReadable { try keychain.fail(.find, false) }

    try b.setKey(.null)

    #expect(savedKey(keychain) == nil)
    #expect(try b.keyState() == .init(isSet: false, isUnknown: !isReadable))
  }

  /// `security` can delete the key before it fails, and config.json can refuse the change after the deletion.
  @Test(arguments: [true, false]) func aRemovalThatFailsAfterTheKeySaysThatTheKeyIsGone(_ keychainFails: Bool) throws {
    let keychain = try SignInKeychain()
    defer { keychain.remove() }
    let b = try benchWithKey(keychain)
    let remove = { _ = try b.refusal("extension-rm", ["id": .string(Sample.id)]) }

    if keychainFails {
      try keychain.fail(.afterDelete)
      try remove()
    } else {
      try b.withUnsavableConfig(remove)
    }

    #expect(savedKey(keychain) == nil)
    #expect(try b.keyState() == .init(isSet: false, isUnknown: false))
    #expect(FileManager.default.fileExists(atPath: b.itemsFile.path), "a failed removal deletes nothing else")
  }

  /// The file changes while sbd runs, and the next change of the extension loads it again.
  @Test func aCachedManifestThatChangedWhileSbdRunsFailsAtTheNextLoad() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    try b.overwriteCache(Sample.bytes(anotherTitle))

    try b.call("extension-enable", ["id": .string(Sample.id), "enabled": true])

    #expect(try b.failure() != nil)
    #expect(b.service.extensions.sources[Sample.id] == nil)
  }

  @Test func anUnchangedMarketplaceInstallLoadsAfterARestartWithoutGh() throws {
    let b = try InstallBench()
    let source = try b.publish()
    try b.installOffer()
    let calls = b.github.calls.count

    try b.restart()

    let info = try b.info()
    #expect(info.approved && info.state == .ready)
    #expect(info.source == source)
    #expect(b.github.calls.count == calls)
  }

  @Test(arguments: changedCaches) func anInstallAtTheSamePinRepairsTheCacheAndKeepsTheRest(_ changed: Named<Data>)
    throws
  {
    let b = try InstallBench()
    let manifest = Sample.bytes([
      "settings": [["key": "team", "label": "Team", "type": "string", "optional": true]]
    ])
    let source = try b.publish(manifest)
    try b.installOffer()
    try b.call("extension-settings", ["id": .string(Sample.id), "values": ["team": "infra"]])
    try b.call("extension-enable", ["id": .string(Sample.id), "enabled": false])
    try b.overwriteCache(changed.value)
    try b.restart()
    try #require(try b.failure() != nil)

    let info = try b.installOffer()

    #expect(info.approved)
    #expect(!info.enabled)
    #expect(info.settings.map(\.value) == ["infra"])
    #expect(b.cached() == manifest)
    #expect(
      b.saved()
        == InstalledExtension(
          approved: try hash(manifest), enabled: false, settings: ["team": "infra"], source: source))
  }

  // MARK: Updates

  @Test func anUpdateShowsOnceAListingHasAnotherPin() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    try b.restart()
    #expect(try b.info().updateAvailable == nil, "nothing has asked a marketplace yet")

    try b.call("extension-browse")
    #expect(try b.info().updateAvailable == false)

    try b.publish(Sample.bytes(["version": "2.0.0"]), commit: laterCommit)
    #expect(try b.info().updateAvailable == false, "sbd reads GitHub only when a request asks for it")
    try b.call("extension-browse")
    let calls = b.github.calls.count
    #expect(try b.info().updateAvailable == true)
    #expect(b.github.calls.count == calls)

    try b.installOffer()
    try b.call("extension-browse")
    #expect(try b.info().updateAvailable == false)
  }

  @Test func anotherMarketplacesEntryIsNoUpdate() throws {
    let b = try InstallBench(marketplaces: [Sample.marketplace, Sample.otherMarketplace])
    try b.publish()
    try b.installOffer()
    try b.publish(Sample.bytes(["version": "2.0.0"]), commit: laterCommit, in: Sample.otherMarketplace)

    try b.call("extension-browse")

    #expect(try b.info().updateAvailable == false)
  }

  /// An Update button could only fail for an extension that its marketplace no longer lists.
  @Test func anExtensionThatLeftItsMarketplaceHasNoUpdate() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    b.withdraw()

    try b.call("extension-browse")

    #expect(try b.info().updateAvailable == false)
  }

  @Test func sbdCanNotTellWhetherASkippedEntryIsAnUpdate() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    try b.publish(Sample.bytes(["version": "2.0.0"]), commit: laterCommit)
    try b.skipEntry()

    try b.call("extension-browse")

    #expect(try b.info().updateAvailable == nil)
  }

  @Test func aLocalExtensionHasNoUpdate() throws {
    let b = try InstallBench()
    try b.install(try InstallBench.approval(ofFile: Sample.bytes()))
    try b.publish(Sample.bytes(["version": "2.0.0"]))

    try b.call("extension-browse")

    #expect(try b.info().updateAvailable != true)
  }

  /// `olderThan` is the greatest age in ms of a listing that the caller takes.
  @Test func aBrowseTakesAListingOfTheAgeThatItNames() throws {
    let b = try InstallBench()
    try b.call("extension-browse")
    let calls = b.github.calls.count

    try b.call("extension-browse", ["olderThan": 600_000])
    #expect(b.github.calls.count == calls)

    let listings = try JSONCoding.convert(try b.call("extension-browse"), to: [MarketplaceListing].self)
    #expect(b.github.calls.count == 2 * calls)
    #expect(listings.map(\.marketplace) == [.builtIn, Sample.marketplace])
  }

  // MARK: The order

  /// A bench with acme.a, acme.b, and acme.c.
  private func threeExtensions(order: [String] = []) throws -> InstallBench {
    let b = try InstallBench(order: order)
    for id in ["acme.b", "acme.c", "acme.a"] {
      try b.install(try InstallBench.approval(ofFile: Sample.bytes(["id": .string(id)])))
    }
    return b
  }

  /// The extensions in the order of `items-sources`.
  private func sources(_ b: InstallBench) throws -> [String] {
    try JSONCoding.convert(try b.call("items-sources"), to: [SourceDescriptor].self)
      .filter { $0.kind == .extension }.map(\.id)
  }

  @Test func withoutAnOrderTheExtensionsGoById() throws {
    let b = try threeExtensions()

    #expect(try b.infos().map(\.id) == ["acme.a", "acme.b", "acme.c"])
    #expect(try sources(b) == ["acme.a", "acme.b", "acme.c"])
  }

  @Test func theOrderComesFirstAndTheOthersFollowById() throws {
    let b = try threeExtensions()

    try b.call("extension-order", ["order": ["acme.c"]])

    for _ in 0..<2 {
      #expect(try b.infos().map(\.id) == ["acme.c", "acme.a", "acme.b"])
      #expect(try sources(b) == ["acme.c", "acme.a", "acme.b"])
      try b.restart()
    }
    #expect(b.savedOrder == ["acme.c"])
  }

  /// `issues` and `acme.gone` aren't installed. A request can't name them, and it doesn't lose them either.
  @Test func anOrderKeepsTheOldIdsThatItDoesNotName() throws {
    let b = try threeExtensions(order: ["issues", "acme.b", "acme.gone", "acme.a"])
    #expect(try b.infos().map(\.id) == ["acme.b", "acme.a", "acme.c"])

    try b.call("extension-order", ["order": ["acme.c", "acme.a"]])

    #expect(b.savedOrder == ["acme.c", "acme.a", "issues", "acme.b", "acme.gone"])
    #expect(try b.infos().map(\.id) == ["acme.c", "acme.a", "acme.b"])
  }

  static let badOrders: [Named<JSON>] = [
    Named("an id that isn't installed", ["acme.c", "acme.gone"]),
    Named("a built-in view", ["issues", "acme.c"]),
    Named("one id twice", ["acme.c", "acme.a", "acme.c"]),
    Named("a value that isn't text", ["acme.c", 7]),
    Named("no list", "acme.c"),
    Named("null", .null),
  ]

  @Test(arguments: badOrders) func aBadOrderChangesNothing(_ order: Named<JSON>) throws {
    let b = try threeExtensions(order: ["acme.b"])

    _ = try b.refusal("extension-order", ["order": order.value])

    #expect(b.savedOrder == ["acme.b"])
    #expect(try b.infos().map(\.id) == ["acme.b", "acme.a", "acme.c"])
  }

  @Test func anOrderThatCanNotBeSavedChangesNothing() throws {
    let b = try threeExtensions(order: ["acme.b"])
    let good = try b.config()
    try "[]".write(toFile: b.home.config, atomically: true, encoding: .utf8)

    _ = try b.refusal("extension-order", ["order": ["acme.c"]])

    try good.write(to: URL(fileURLWithPath: b.home.config))
    #expect(try b.infos().map(\.id) == ["acme.b", "acme.a", "acme.c"])
  }

  @Test func aRemovalTakesTheIdOutOfTheOrder() throws {
    let b = try threeExtensions(order: ["acme.c", "acme.b", "issues"])

    try b.call("extension-rm", ["id": "acme.b"])

    #expect(b.savedOrder == ["acme.c", "issues"])
    // Installed again, it has lost its place.
    try b.install(try InstallBench.approval(ofFile: Sample.bytes(["id": "acme.b"])))
    #expect(try b.infos().map(\.id) == ["acme.c", "acme.a", "acme.b"])
  }

  // MARK: Removal

  /// No command finds a key that stays after its extension is gone, so sbd deletes nothing else before the key.
  @Test func aKeychainThatRefusesStopsTheRemoval() throws {
    let b = try InstallBench(order: [Sample.id])
    let source = try b.publish()
    try b.installOffer()
    try b.keychain.fail(status: 51, stderr: "security: the keychain is locked")
    var saves = 0
    var drops = 0

    #expect(throws: (any Error).self) {
      try b.service.extensions.remove(
        Sample.id, save: { _, _ in saves += 1 },
        dropLinks: {
          drops += 1
          return 0
        })
    }
    _ = try b.refusal("extension-rm", ["id": .string(Sample.id)])

    #expect(saves == 0 && drops == 0)
    #expect(try b.info().source == source)
    #expect(b.cached() == Sample.bytes())
    #expect(b.saved()?.source == source)
    #expect(b.savedOrder == [Sample.id])
  }

  /// sbd finishes the rest of the removal, and the error says which folder can still hold private text.
  @Test func aFolderThatStaysIsAnErrorAfterTheRestOfTheRemoval() throws {
    let b = try InstallBench()
    try b.publish()
    try b.installOffer()
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: b.folder)
    var saved: [String] = []
    var drops = 0

    let error = #expect(throws: APIError.self) {
      try b.service.extensions.remove(
        Sample.id, save: { id, entry in if entry == nil { saved.append(id) } },
        dropLinks: {
          drops += 1
          return 0
        })
    }

    #expect(error?.description.contains(b.folder) == true, "\(error?.description ?? "no error")")
    #expect(saved == [Sample.id])
    #expect(drops == 1)
    #expect(try b.infos().isEmpty)
  }

  // MARK: Senders

  static let ops = ["extension-browse", "extension-preview", "extension-install", "extension-order"]

  /// Each request would work for the user.
  private func goodArgs(_ op: String, _ b: InstallBench) throws -> [String: JSON] {
    switch op {
    case "extension-preview": ["id": .string(Sample.id)]
    case "extension-install": try InstallBench.approval(of: Sample.bytes(), from: try b.publish())
    case "extension-order": ["order": []]
    default: [:]
    }
  }

  @Test(arguments: ops) func aSessionAndThePhonePageAreRefused(_ op: String) throws {
    let b = try InstallBench()
    let args = JSON.object(try goodArgs(op, b))

    for sender in [Sender.session("s1"), .web("phone-1")] {
      let error = #expect(throws: APIError.self) {
        try b.service.marketplaceRequest(op, args, sender: sender)
      }
      #expect(error?.description == Service.extensionsRefusal)
    }

    #expect(b.github.calls.isEmpty)
    #expect(try b.infos().isEmpty)
  }

  @Test(arguments: ops) func theAppAndATerminalMaySendEachRequest(_ op: String) throws {
    let b = try InstallBench()
    let args = JSON.object(try goodArgs(op, b))
    try b.publish()

    for sender in [Sender.app, .unverified] {
      #expect(throws: Never.self) { try b.service.marketplaceRequest(op, args, sender: sender) }
    }
  }

  /// An unplaced request counts as unverified without a look at its sender, so a session's would pass.
  @Test func sbdLooksForTheSenderOfEachRequest() {
    #expect(Service.unplacedOps.isDisjoint(with: Self.ops))
  }
}

// MARK: - The claims that a removal ends

/// `extensions` counts the guarded links that sbd holds, because a removal ends their claims whatever the manifest says
/// now.
@Suite struct ExtensionClaimCountTests {
  struct Row: Sendable, CustomTestStringConvertible {
    let testDescription: String
    /// Whether each stored link of the extension is guarded.
    let links: [Bool]
    /// Whether another source has a guarded link.
    var hasOther = false
    let claims: Int?
  }

  static let rows: [Row] = [
    .init(testDescription: "no link", links: [], claims: nil),
    .init(testDescription: "a link that isn't guarded", links: [false], claims: nil),
    .init(testDescription: "a guarded link", links: [true], claims: 1),
    .init(testDescription: "two guarded links and another one", links: [true, false, true], claims: 2),
    .init(testDescription: "a guarded link of another source", links: [], hasOther: true, claims: nil),
  ]

  @Test(arguments: rows) func theListCountsTheGuardedLinksOfEachExtension(_ row: Row) throws {
    let b = try InstallBench()
    try b.add(Sample.bytes())
    func save(_ source: String, _ item: String, guarded: Bool) throws {
      var link = ItemLink(
        source: source, itemId: item, server: "https://mcp.example.com/mcp", state: .held, createdMs: 1)
      if guarded { link.guarded = true }
      try b.service.queue.sync { try b.service.store.save(link: link) }
    }
    for (i, guarded) in row.links.enumerated() { try save(Sample.id, "T-\(i)", guarded: guarded) }
    if row.hasOther { try save("acme.other", "T-9", guarded: true) }

    #expect(try b.info().claims == row.claims)
  }
}
