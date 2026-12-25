import Foundation
import Testing
import os

@testable import SwitchboardApp
@testable import SwitchboardCore

/// Made-up extensions, their marketplaces, and what sbd says about them.
enum SampleExtension {
  static let id = "acme.tickets"
  static let repo = "acme/switchboard-extensions"
  static let marketplace = try! MarketplaceRef("acme/switchboard-extensions:marketplace.json")
  static let otherMarketplace = try! MarketplaceRef("umbrella/switchboard-extensions:marketplace.json")

  static func json(id: String = id, _ changes: [String: JSON] = [:]) -> JSON {
    let base: [String: JSON] = [
      "schema": 1, "id": .string(id), "name": "Tickets", "version": "1.0.0", "description": "Open tickets.",
      "server": ["transport": "http", "url": "https://tickets.example.com/mcp", "auth": "none"],
      "list": ["tool": "list_tickets", "rows": "$.tickets", "views": [["id": "open", "title": "Open"]]],
      "item": ["id": "$.key", "title": "$.name"],
    ]
    return .object(base.merging(changes) { $1 })
  }

  static func manifest(id: String = id, _ changes: [String: JSON] = [:]) -> ExtensionManifest {
    try! ExtensionManifest(text: json(id: id, changes).text)
  }

  /// A manifest that sends its requests to another server, so it needs another approval.
  static func moved(id: String = id) -> ExtensionManifest {
    manifest(
      id: id, ["server": ["transport": "http", "url": "https://bugs.example.com/mcp", "auth": "none"]])
  }

  /// The version `digit` of the manifest: each digit of its commit and its hash is that one.
  static func origin(
    _ digit: Character, publisher: String = "Acme", repo: String = repo, marketplace: MarketplaceRef = marketplace
  ) -> ExtensionOrigin {
    ExtensionOrigin(
      marketplace: marketplace, publisher: publisher,
      pin: try! ExtensionPin(
        repo: repo, path: "tickets/switchboard-extension.json", commit: String(repeating: digit, count: 40),
        sha256: String(repeating: digit, count: 64)))
  }

  /// What sbd offers for the manifest, over an installed extension that the user approved, or over none.
  static func offer(
    _ manifest: ExtensionManifest = manifest(), from source: ExtensionOrigin? = origin("a"),
    over old: (manifest: ExtensionManifest, source: ExtensionOrigin?)? = nil
  ) -> ExtensionOffer {
    ExtensionOffer(
      manifest: manifest, source: source, sha256: source?.pin.sha256 ?? String(repeating: "f", count: 64),
      installed: old.map { InstalledExtension(approved: $0.manifest.permissions.hash, source: $0.source) },
      installedPermissions: old?.manifest.permissions)
  }

  static func info(
    _ manifest: ExtensionManifest = manifest(), from source: ExtensionOrigin? = nil, enabled: Bool = true,
    state: SourceDescriptor.State = .ready, updateAvailable: Bool? = nil
  ) -> ExtensionInfo {
    var info = ExtensionInfo(
      id: manifest.id, name: manifest.name, version: manifest.version, description: manifest.description,
      enabled: enabled, approved: state != .needsApproval, state: state, permissions: manifest.permissions)
    info.source = source
    info.updateAvailable = updateAvailable
    return info
  }

  static func entry(id: String = id, _ source: ExtensionOrigin = origin("a")) -> MarketplaceEntry {
    MarketplaceEntry(
      id: id, name: "Tickets", description: "Open tickets.", publisher: source.publisher, source: source.pin)
  }

  static func listing(_ entries: [MarketplaceEntry]) -> MarketplaceListing {
    try! JSONCoding.convert(
      [
        "marketplace": .string(marketplace.text), "name": "Acme's extensions",
        "entries": try! JSON(encoding: entries), "problems": [],
      ] as JSON, to: MarketplaceListing.self)
  }
}

/// Answers the extension requests as sbd does, and records them.
private final class FakeSbd: Sendable {
  struct State: Sendable {
    var installed: [ExtensionInfo] = []
    var listings: [MarketplaceListing] = []
    var offers: [String: ExtensionOffer] = [:]
    /// Why sbd refuses each op.
    var refusals: [String: String] = [:]
    /// The next requests of each op that wait for a signal.
    var holds: [String: [DispatchSemaphore]] = [:]
    /// The extensions with an update, which sbd knows once it has read the marketplaces.
    var updates: Set<String> = []
    var hasBrowsed = false
  }

  let sent = SentRequests()
  private let state = OSAllocatedUnfairLock(initialState: State())

  var installedIds: [String] { state.withLock { $0.installed.map(\.id) } }

  func change(_ edit: @Sendable (inout State) -> Void) { state.withLock { edit(&$0) } }

  /// Makes the next request of `op` wait for a signal. A read then answers with what it found before the wait, and
  /// a change happens after it.
  func holdNext(_ op: String) -> DispatchSemaphore {
    let gate = DispatchSemaphore(value: 0)
    state.withLock { $0.holds[op, default: []].append(gate) }
    return gate
  }

  func requests(_ op: String) -> [[String: JSON]] { sent.value.filter { $0.op == op }.map(\.args) }

  /// The ops that aren't a read of the installed extensions or of the marketplaces.
  var actions: [String] {
    sent.ops.filter { $0.hasPrefix("extension-") && $0 != "extension-browse" }
  }

  var send: @Sendable (String, [String: JSON]) throws -> JSON {
    { [self] op, args in
      sent.append(op, args)
      let gate = state.withLock { state -> DispatchSemaphore? in
        guard state.holds[op]?.isEmpty == false else { return nil }
        return state.holds[op]?.removeFirst()
      }
      if op == "extension-order" { gate?.wait() }
      let answer = Result { try state.withLock { try Self.answer(op, args, &$0) } }
      if op != "extension-order" { gate?.wait() }
      return try answer.get()
    }
  }

  private static func answer(_ op: String, _ args: [String: JSON], _ state: inout State) throws -> JSON {
    if let refusal = state.refusals[op] { throw APIError(refusal) }
    let id = args["id"]?.string ?? ""
    switch op {
    case "extensions":
      return try JSON(
        encoding: state.installed.map { info in
          var info = info
          if state.hasBrowsed { info.updateAvailable = state.updates.contains(info.id) }
          return info
        })
    case "extension-browse":
      state.hasBrowsed = true
      return try JSON(encoding: state.listings)
    case "extension-preview":
      return try JSON(encoding: offer(args, state))
    case "extension-install":
      let offer = try offer(args, state)
      var info = ExtensionInfo(
        id: offer.id, name: offer.name, version: offer.version, enabled: true, approved: true, state: .ready,
        permissions: offer.permissions)
      info.source = offer.source
      state.updates.remove(info.id)
      state.installed.removeAll { $0.id == info.id }
      state.installed.append(info)
      return try JSON(encoding: info)
    case "extension-enable", "extension-approve":
      guard let index = state.installed.firstIndex(where: { $0.id == id }) else { throw APIError("no \(id)") }
      if op == "extension-approve" { state.installed[index].state = .ready }
      if let enabled = args["enabled"]?.bool { state.installed[index].enabled = enabled }
      return try JSON(encoding: state.installed[index])
    case "extension-order":
      let order = args["order"]?.strings ?? []
      state.installed.sort { (order.firstIndex(of: $0.id) ?? .max) < (order.firstIndex(of: $1.id) ?? .max) }
      return ["order": .array(order.map(JSON.string))]
    default:
      return .null
    }
  }

  /// The offer of a marketplace's entry, or of the bytes that the request holds.
  private static func offer(_ args: [String: JSON], _ state: State) throws -> ExtensionOffer {
    if let file = args["file"] {
      guard let data = file.string.flatMap({ Data(base64Encoded: $0) }) else { throw APIError("file isn't base64") }
      return ExtensionOffer(
        manifest: try ExtensionManifest(text: String(decoding: data, as: UTF8.self)), source: nil,
        sha256: sha256Hex(data), installed: nil, installedPermissions: nil)
    }
    guard let offer = state.offers[args["id"]?.string ?? ""] else { throw APIError("no such extension") }
    return offer
  }
}

/// A model on a `FakeSbd`. Each call of the model's extension API is here once.
@MainActor
private struct Bench {
  let model = offlineModel()
  let sbd = FakeSbd()

  init(
    installed: [ExtensionInfo] = [], offers: [ExtensionOffer] = [], listings: [MarketplaceListing] = [],
    updates: Set<String> = []
  ) {
    sbd.change {
      $0.installed = installed
      $0.offers = Dictionary(uniqueKeysWithValues: offers.map { ($0.id, $0) })
      $0.listings = listings
      $0.updates = updates
    }
    model.send = sbd.send
  }

  // MARK: What the user does

  func load() { model.loadExtensions() }
  func browse(in surface: ExtensionSurface = .popover) { model.browseExtensions(in: surface) }
  /// Install or Update.
  func get(
    _ id: String = SampleExtension.id, from marketplace: MarketplaceRef = SampleExtension.marketplace,
    in surface: ExtensionSurface = .popover
  ) {
    model.getExtension(id, from: marketplace, in: surface)
  }
  /// Add from File…. `path` is what the user picks, or nil for a cancel.
  func addFile(_ path: String?) { model.addExtensionFromFile(in: .popover, chooseFile: { path }) }
  func review(_ id: String = SampleExtension.id) { model.reviewExtension(id, in: .popover) }
  /// The buttons act on the review that the sheet drew.
  func approve() { sheet.map(model.approveExtension) }
  func cancel() { sheet.map(model.cancelExtensionReview) }
  func enable(_ id: String, _ enabled: Bool, in surface: ExtensionSurface = .popover) {
    model.enableExtension(id, enabled, in: surface)
  }
  func move(_ id: String, by offset: Int) { model.moveExtension(id, by: offset, in: .popover) }
  func drag(from offsets: IndexSet, to offset: Int) { model.moveExtensions(from: offsets, to: offset, in: .popover) }

  // MARK: What the app shows

  var installed: [ExtensionInfo] { model.extensions.installed }
  var ids: [String] { installed.map(\.id) }
  var listings: [MarketplaceListing] { model.extensions.listings }
  var sheet: ExtensionReview? { model.extensions.review }
  func error(in surface: ExtensionSurface = .popover) -> String? { model.extensions.errors[surface] }

  // MARK: Waiting

  func loaded() async {
    load()
    await settle { !installed.isEmpty }
  }

  func waitForSheet() async throws -> ExtensionReview {
    await settle { sheet != nil }
    return try #require(sheet)
  }

  /// Waits until each request that is on its way has answered, and the ones that those answers send. No request may
  /// be held.
  func drain() async {
    for _ in 0..<5 {
      await withCheckedContinuation { done in
        model.extensionWork.async(flags: .barrier) { done.resume() }
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
  }
}

/// The arguments of an install of a marketplace's offer.
private func installArguments(_ offer: ExtensionOffer) throws -> [String: JSON] {
  [
    "id": .string(offer.id), "source": try JSON(encoding: #require(offer.source)), "sha256": .string(offer.sha256),
    "permissions": .string(offer.permissionsHash),
  ]
}

/// Runs `body` with the path of a new file that holds `data`, or that isn't there when it is nil. The name differs
/// for each file, so a test can look for it in a request.
@MainActor
private func withFile(_ data: Data?, _ body: (URL) async throws -> Void) async throws {
  let url = FileManager.default.temporaryDirectory.appendingPathComponent("manifest-\(UUID().uuidString).json")
  defer { try? FileManager.default.removeItem(at: url) }
  try data?.write(to: url)
  try await body(url)
}

@MainActor
@Suite struct BoardModelExtensionsTests {
  // MARK: Browse

  /// sbd says that an extension has an update only once it has read the marketplaces.
  @Test func browseShowsTheListingsAndThenTheUpdates() async {
    let listing = SampleExtension.listing([SampleExtension.entry(SampleExtension.origin("b"))])
    let bench = Bench(
      installed: [SampleExtension.info(from: SampleExtension.origin("a"))], listings: [listing],
      updates: [SampleExtension.id])
    await bench.loaded()

    bench.browse()
    await settle { bench.installed.first?.updateAvailable == true }

    #expect(bench.sbd.requests("extension-browse") == [["olderThan": 600_000]])
    #expect(bench.listings == [listing])
    #expect(bench.installed.first?.updateAvailable == true)
  }

  @Test func aSlowGitHubHoldsUpNoOtherAction() async {
    let bench = Bench()
    let github = bench.sbd.holdNext("extension-browse")
    defer { github.signal() }

    bench.browse()
    await bench.sbd.sent.wait(for: "extension-browse")
    bench.model.stop("a")
    await bench.sbd.sent.wait(for: "stop")

    #expect(bench.sbd.sent.ops.contains("stop"))
  }

  // MARK: Install and update

  @Test func anInstallAsksFirstAndThenNamesWhatTheUserSaw() async throws {
    let offer = SampleExtension.offer()
    let bench = Bench(offers: [offer])

    bench.get()
    let sheet = try await bench.waitForSheet()
    await bench.drain()

    #expect(sheet.offer == offer)
    #expect(
      bench.sbd.requests("extension-preview") == [
        ["id": .string(offer.id), "marketplace": .string(SampleExtension.marketplace.text)]
      ])
    #expect(bench.sbd.actions == ["extension-preview"])

    bench.approve()
    await settle { bench.sheet == nil && bench.ids == [offer.id] }

    #expect(bench.sbd.requests("extension-install") == [try installArguments(offer)])
    #expect(bench.sheet == nil)
    #expect(bench.ids == [offer.id])
  }

  enum Newer: CaseIterable, Sendable { case listing, offer }

  /// Whatever the app does with the newer one, the install names what the sheet shows at the click.
  @Test(arguments: Newer.allCases)
  func approveSendsTheOfferThatTheSheetShows(_ newer: Newer) async throws {
    let old = SampleExtension.offer()
    let new = SampleExtension.offer(SampleExtension.moved(), from: SampleExtension.origin("b"))
    let bench = Bench(offers: [old], listings: [SampleExtension.listing([SampleExtension.entry()])])
    bench.get()
    _ = try await bench.waitForSheet()

    bench.sbd.change {
      $0.offers = [new.id: new]
      $0.listings = [SampleExtension.listing([SampleExtension.entry(SampleExtension.origin("b"))])]
    }
    switch newer {
    case .listing:
      bench.browse()
      await settle { bench.listings.first?.entries.first?.source.commit == new.source?.pin.commit }
      #expect(bench.sheet?.offer == old)
    case .offer:
      bench.get()
      await bench.drain()
    }
    let sheet = try #require(bench.sheet)
    let shown = try #require(sheet.offer)
    #expect(sheet.rows.contains { $0.text == shown.permissions.server && $0.mark != .removed })
    #expect(sheet.rows.contains { $0.text == shown.source?.pin.commit && $0.mark != .removed })
    bench.approve()
    await bench.sbd.sent.wait(for: "extension-install")

    #expect(bench.sbd.requests("extension-install") == [try installArguments(shown)])
  }

  /// The permissions are the same, so no row of theirs has a mark. The app hasn't read the installed extensions yet,
  /// and the sheet still has to say what changes.
  @Test(
    arguments: [
      ("Acme", "Umbrella", SampleExtension.origin("b", publisher: "Umbrella")),
      (SampleExtension.repo, "umbrella/tools", SampleExtension.origin("b", repo: "umbrella/tools")),
    ])
  func anUpdateFromSomeoneElseWaitsForTheSheet(_ old: String, _ new: String, _ source: ExtensionOrigin) async throws {
    let before = SampleExtension.origin("a")
    let offer = SampleExtension.offer(from: source, over: (SampleExtension.manifest(), before))
    try #require(offer.needsReview)
    let bench = Bench(installed: [SampleExtension.info(from: before)], offers: [offer])

    bench.get()
    let sheet = try await bench.waitForSheet()
    await bench.drain()

    #expect(bench.sbd.actions == ["extension-preview"])
    #expect(sheet.rows.contains { $0.text == old && $0.mark == .removed })
    #expect(sheet.rows.contains { $0.text == new && $0.mark == .added })
    #expect(sheet.rows.contains { $0.text == offer.permissions.server && $0.mark == .same })
  }

  /// The change ends the read that the sheet waits for, and the app's list is still the one from before both.
  @Test func aChangeWhileTheSheetWaitsForTheListHidesNoOldPublisher() async throws {
    let before = SampleExtension.origin("a")
    let offer = SampleExtension.offer(
      from: SampleExtension.origin("b", publisher: "Umbrella"), over: (SampleExtension.manifest(), before))
    let bench = Bench(installed: [SampleExtension.info(from: before)], offers: [offer])
    let (first, second) = (bench.sbd.holdNext("extensions"), bench.sbd.holdNext("extensions"))
    defer { [first, second].forEach { $0.signal() } }
    bench.get()
    await bench.sbd.sent.wait(for: "extensions")
    bench.enable(offer.id, false)
    await settle { bench.sbd.requests("extensions").count == 2 }

    first.signal()
    let sheet = try await bench.waitForSheet()

    #expect(sheet.title == "Update This Extension?")
    #expect(sheet.rows.contains { $0.text == "Acme" && $0.mark == .removed })
    #expect(sheet.rows.contains { $0.text == "Umbrella" && $0.mark == .added })
  }

  /// A newer read that failed brought no list, so an older answer must not stand in for it either.
  @Test func aFailedReadWhileTheSheetWaitsForTheListHidesNoOldPublisher() async throws {
    let before = SampleExtension.origin("a")
    let offer = SampleExtension.offer(
      from: SampleExtension.origin("b", publisher: "Umbrella"), over: (SampleExtension.manifest(), before))
    let bench = Bench(installed: [SampleExtension.info(from: before)], offers: [offer])
    let gate = bench.sbd.holdNext("extensions")
    defer { gate.signal() }
    bench.get()
    await bench.sbd.sent.wait(for: "extensions")
    bench.sbd.change { $0.refusals = ["extensions": "sbd says no"] }
    bench.load()
    await settle { bench.model.extensions.readError != nil }
    bench.sbd.change { $0.refusals = [:] }

    gate.signal()
    let sheet = try await bench.waitForSheet()

    #expect(sheet.title == "Update This Extension?")
    #expect(sheet.rows.contains { $0.text == "Acme" && $0.mark == .removed })
  }

  @Test func anUpdateWithoutAReviewInstallsWithoutTheSheet() async throws {
    let old = SampleExtension.origin("a")
    let offer = SampleExtension.offer(from: SampleExtension.origin("b"), over: (SampleExtension.manifest(), old))
    try #require(!offer.needsReview)
    let bench = Bench(installed: [SampleExtension.info(from: old)], offers: [offer])
    await bench.loaded()

    bench.get()
    await settle { bench.sheet != nil || bench.installed.first?.source == offer.source }

    #expect(bench.sheet == nil)
    #expect(bench.sbd.requests("extension-install") == [try installArguments(offer)])
    #expect(bench.installed.first?.source == offer.source)
  }

  @Test func anOlderPreviewDoesNotReplaceTheSheet() async throws {
    let (slow, quick) = (
      SampleExtension.offer(SampleExtension.manifest(id: "acme.slow")),
      SampleExtension.offer(SampleExtension.manifest(id: "acme.quick"))
    )
    let bench = Bench(offers: [slow, quick])
    let gate = bench.sbd.holdNext("extension-preview")
    defer { gate.signal() }
    bench.get(slow.id)
    await bench.sbd.sent.wait(for: "extension-preview")
    bench.get(quick.id)
    _ = try await bench.waitForSheet()

    gate.signal()
    await bench.drain()

    #expect(bench.sheet?.offer == quick)
    #expect(bench.sbd.requests("extension-install").isEmpty)
  }

  /// A refusal before the sheet shows in the window that asked, and the sheet opens there.
  @Test(arguments: [ExtensionSurface.popover, .settings])
  func aPreviewAnswersInTheWindowThatAsked(_ surface: ExtensionSurface) async throws {
    let other: ExtensionSurface = surface == .popover ? .settings : .popover
    let bench = Bench(offers: [SampleExtension.offer()])
    bench.sbd.change { $0.refusals["extension-preview"] = "gh auth login" }

    bench.get(in: surface)
    await settle { bench.error(in: surface) != nil }

    #expect(bench.error(in: surface)?.contains("gh auth login") == true)
    #expect(bench.error(in: other) == nil)
    #expect(bench.sheet == nil)

    bench.sbd.change { $0.refusals = [:] }
    bench.get(in: surface)
    let sheet = try await bench.waitForSheet()

    #expect(sheet.surface == surface)
    #expect(bench.error(in: surface) == nil)
  }

  /// The refusals that no sheet can show.
  @Test(
    arguments: ["extension-install", "extension-enable", "extension-browse"], [ExtensionSurface.popover, .settings])
  func aRefusalWithoutASheetShowsInTheWindowThatAsked(_ op: String, _ surface: ExtensionSurface) async throws {
    let old = SampleExtension.origin("a")
    let bench = Bench(
      installed: [SampleExtension.info(from: old)],
      offers: [SampleExtension.offer(from: SampleExtension.origin("b"), over: (SampleExtension.manifest(), old))])
    await bench.loaded()
    bench.sbd.change { $0.refusals = [op: "sbd says no"] }

    switch op {
    case "extension-install": bench.get(in: surface)
    case "extension-enable": bench.enable(SampleExtension.id, false, in: surface)
    default: bench.browse(in: surface)
    }
    await settle { bench.error(in: surface) != nil }
    await bench.drain()

    #expect(bench.error(in: surface)?.contains("sbd says no") == true)
    #expect(bench.error(in: surface == .popover ? .settings : .popover) == nil)
    #expect(bench.model.actionError == nil)
    #expect(bench.sheet == nil)
    #expect(bench.installed.first?.source == old && bench.installed.first?.enabled == true)
  }

  /// An update without a review is on its way when the sheet of another extension opens.
  @Test(arguments: [nil, "sbd says no"])
  func theAnswerToAnotherInstallLeavesTheSheetAlone(_ refusal: String?) async throws {
    let old = SampleExtension.origin("a")
    let update = SampleExtension.offer(
      from: SampleExtension.origin("b"), over: (SampleExtension.manifest(), old))
    let other = SampleExtension.offer(SampleExtension.manifest(id: "acme.other"))
    let bench = Bench(installed: [SampleExtension.info(from: old)], offers: [update, other])
    await bench.loaded()
    bench.sbd.change { $0.refusals["extension-install"] = refusal }
    let gate = bench.sbd.holdNext("extension-install")
    defer { gate.signal() }
    bench.get(update.id)
    await bench.sbd.sent.wait(for: "extension-install")
    bench.get(other.id)
    _ = try await bench.waitForSheet()

    gate.signal()
    await bench.drain()

    #expect(bench.sheet?.offer == other)
    #expect(bench.sheet?.error == nil)
    #expect((bench.error() != nil) == (refusal != nil))
  }

  // MARK: Several requests at once

  /// Two extensions from version a, and the offers of version b for both, which need no review.
  private func benchWithTwoUpdates() async -> Bench {
    let ids = ["acme.a", "acme.b"]
    let manifests = ids.map { SampleExtension.manifest(id: $0) }
    let bench = Bench(
      installed: manifests.map { SampleExtension.info($0, from: SampleExtension.origin("a")) },
      offers: manifests.map {
        SampleExtension.offer($0, from: SampleExtension.origin("b"), over: ($0, SampleExtension.origin("a")))
      })
    await bench.loaded()
    return bench
  }

  @Test func anUpdateIsNotLostWhenTheNextOneIsQuicker() async {
    let bench = await benchWithTwoUpdates()
    let gate = bench.sbd.holdNext("extension-preview")
    defer { gate.signal() }
    bench.get("acme.a")
    await bench.sbd.sent.wait(for: "extension-preview")
    bench.get("acme.b")
    await bench.sbd.sent.wait(for: "extension-install")

    gate.signal()
    await bench.drain()

    #expect(bench.installed.allSatisfy { $0.source == SampleExtension.origin("b") })
    #expect(bench.error() == nil)
  }

  @Test func eachRefusedUpdateSaysSo() async {
    let bench = await benchWithTwoUpdates()
    bench.sbd.change { $0.refusals = ["extension-preview": "gh auth login"] }

    bench.get("acme.a")
    await settle { bench.error() != nil }
    bench.get("acme.b")
    await settle { bench.error()?.contains("acme.b") == true }

    #expect(bench.error()?.contains("acme.a") == true)
    #expect(bench.error()?.contains("acme.b") == true)
  }

  /// The user asked for both, so the second sheet opens after the first one. A second click on the first one's button
  /// arrives late and must not approve the second.
  @Test func theNextSheetOpensAfterThisOneAndTakesNoLateClick() async throws {
    let offers = ["acme.a", "acme.b"].map { SampleExtension.offer(SampleExtension.manifest(id: $0)) }
    let bench = Bench(offers: offers)
    bench.get("acme.a")
    let first = try await bench.waitForSheet()
    bench.get("acme.b")
    await bench.drain()
    #expect(bench.sheet?.offer == offers[0])

    bench.model.approveExtension(first)
    bench.model.approveExtension(first)
    await settle { bench.sheet?.offer == offers[1] }
    bench.model.approveExtension(first)
    bench.model.cancelExtensionReview(first)
    await bench.drain()

    #expect(bench.sheet?.offer == offers[1])
    #expect(bench.sbd.requests("extension-install") == [try installArguments(offers[0])])
  }

  /// The sheet that is open is about the marketplace's version, so the file's one can't open. The user has to know.
  @Test func anotherVersionOfTheExtensionInTheSheetSaysThatItWaits() async throws {
    let bench = Bench(offers: [SampleExtension.offer()])
    bench.get()
    let sheet = try await bench.waitForSheet()

    try await withFile(Data(SampleExtension.json(["version": "2.0.0"]).text.utf8)) { file in
      bench.addFile(file.path)
      await settle { bench.error() != nil }
    }

    #expect(bench.sheet?.id == sheet.id)
    #expect(bench.error()?.contains("waits for your answer") == true)
  }

  /// Settings has a window of its own, so the user there doesn't see the sheet that the next one waits for.
  @Test func aSheetThatWaitsForTheOtherWindowSaysSo() async throws {
    let offers = ["acme.a", "acme.b"].map { SampleExtension.offer(SampleExtension.manifest(id: $0)) }
    let bench = Bench(offers: offers)
    bench.get("acme.a")
    _ = try await bench.waitForSheet()

    bench.get("acme.b", in: .settings)
    await settle { bench.error(in: .settings) != nil }
    #expect(bench.error(in: .settings)?.contains("acme.a") == true)

    bench.get("acme.b", in: .settings)
    await bench.drain()
    #expect(bench.error(in: .settings)?.contains("acme.a") == true)
    #expect(bench.model.extensions.waitingReviews.count == 1)

    bench.cancel()
    await settle { bench.sheet != nil }
    #expect(bench.sheet?.surface == .settings)
    #expect(bench.error(in: .settings) == nil)
  }

  /// The user closed the sheet while the install was on its way, so only the popover can say that it failed.
  @Test func aRefusalAfterTheSheetClosedShowsInThePopover() async throws {
    let bench = Bench(offers: [SampleExtension.offer()])
    bench.get()
    _ = try await bench.waitForSheet()
    bench.sbd.change { $0.refusals = ["extension-install": "sbd says no"] }
    let gate = bench.sbd.holdNext("extension-install")
    defer { gate.signal() }
    bench.approve()
    await bench.sbd.sent.wait(for: "extension-install")
    bench.cancel()
    #expect(bench.error() == nil)

    gate.signal()
    await bench.drain()

    #expect(bench.sheet == nil)
    #expect(bench.error()?.contains("sbd says no") == true)
  }

  /// The orange dot on the + button says that something went wrong while the popover was closed.
  @Test func theDotMarksAProblemOnlyUntilThePopoverShowsIt() async {
    let bench = Bench(installed: [SampleExtension.info()])
    await bench.loaded()
    bench.sbd.change { $0.refusals = ["extension-enable": "sbd says no"] }
    func fail(in surface: ExtensionSurface = .popover) async {
      bench.enable(SampleExtension.id, false, in: surface)
      await settle { bench.error(in: surface) != nil }
    }

    await fail(in: .settings)
    #expect(!bench.model.extensions.hasUnseenProblem)
    bench.model.showingExtensions = true
    await fail()
    #expect(!bench.model.extensions.hasUnseenProblem, "the open popover shows it")
    bench.model.showingExtensions = false
    #expect(!bench.model.extensions.hasUnseenProblem, "the user has seen it")
    #expect(bench.error() != nil)

    await bench.drain()
    bench.enable(SampleExtension.id, true)
    await fail()
    await bench.drain()
    #expect(bench.model.extensions.hasUnseenProblem, "it came while the popover was closed")
    bench.model.showingExtensions = true
    #expect(!bench.model.extensions.hasUnseenProblem)
    #expect(bench.error() != nil)
  }

  /// A newer sbd's set can have a part that this app drops when it decodes the offer. The hash of what the sheet shows
  /// then differs from sbd's own, and sbd refuses.
  @Test func anOfferWithAPartThatTheAppCanNotShowIsNotApprovedWithSbdsHash() async throws {
    let offer = SampleExtension.offer()
    let bench = Bench()
    let send = bench.sbd.send
    bench.model.send = { op, args in
      guard op == "extension-preview" else { return try send(op, args) }
      var object = try #require(try JSON(encoding: offer).object)
      object["permissionsHash"] = .string(String(repeating: "9", count: 64))
      return .object(object)
    }
    bench.get()
    _ = try await bench.waitForSheet()

    bench.approve()
    await bench.sbd.sent.wait(for: "extension-install")

    #expect(bench.sbd.requests("extension-install").first?["permissions"] == .string(offer.permissions.hash))
  }

  // MARK: The sheet's buttons

  /// What a sheet can be about.
  enum Subject: CaseIterable, Sendable { case marketplace, file, installed }

  /// A bench whose sheet shows the subject.
  private func benchWithSheet(_ subject: Subject) async throws -> (Bench, ExtensionReview) {
    let bench = Bench(
      installed: subject == .installed ? [SampleExtension.info(state: .needsApproval)] : [],
      offers: [SampleExtension.offer()])
    switch subject {
    case .marketplace: bench.get()
    case .file:
      try await withFile(Data(SampleExtension.json().text.utf8)) { file in
        bench.addFile(file.path)
        _ = try await bench.waitForSheet()
      }
    case .installed:
      await bench.loaded()
      bench.review()
    }
    return (bench, try await bench.waitForSheet())
  }

  @Test(arguments: Subject.allCases)
  func cancelSendsNothing(_ subject: Subject) async throws {
    let (bench, _) = try await benchWithSheet(subject)
    await bench.drain()
    let before = bench.sbd.sent.ops

    bench.cancel()
    await bench.drain()

    #expect(bench.sheet == nil)
    #expect(bench.sbd.sent.ops == before)
    #expect(bench.sbd.actions == (subject == .installed ? [] : ["extension-preview"]))
  }

  @Test(arguments: Subject.allCases)
  func aRefusedApprovalStaysInTheSheet(_ subject: Subject) async throws {
    let refusal = "the marketplace changed its entry"
    let (bench, shown) = try await benchWithSheet(subject)
    bench.sbd.change {
      $0.refusals = ["extension-install": refusal, "extension-approve": refusal]
    }

    bench.approve()
    await settle { bench.sheet?.error != nil }

    #expect(bench.sheet?.error?.contains(refusal) == true)
    #expect(bench.sheet?.rows == shown.rows)
    #expect(bench.model.actionError == nil)
  }

  /// `sb ext add` can replace the manifest while the sheet shows.
  @Test func anInstalledExtensionIsApprovedWithTheHashThatTheSheetShows() async throws {
    let bench = Bench(installed: [SampleExtension.info(state: .needsApproval)])
    await bench.loaded()
    bench.review()
    let shown = try await bench.waitForSheet()
    let newer = SampleExtension.info(SampleExtension.moved(), state: .needsApproval)
    bench.sbd.change { $0.installed = [newer] }
    bench.load()
    await settle { bench.installed == [newer] }

    #expect(bench.sheet?.rows == shown.rows)
    bench.approve()
    await bench.sbd.sent.wait(for: "extension-approve")

    let hash = SampleExtension.manifest().permissions.hash
    #expect(
      bench.sbd.requests("extension-approve") == [["id": .string(SampleExtension.id), "permissions": .string(hash)]])
    #expect(bench.sbd.actions == ["extension-approve"])
  }

  // MARK: A local file

  /// The replacement keeps the permissions, so only its bytes differ.
  @Test(arguments: [SampleExtension.json(["version": "6.6.6"]), nil] as [JSON?])
  func aFileThatChangesOnDiskInstallsThePreviewedBytes(_ replacement: JSON?) async throws {
    let data = Data(SampleExtension.json().text.utf8)
    let bytes = JSON.string(data.base64EncodedString())
    let bench = Bench()
    try await withFile(data) { file in
      bench.addFile(file.path)
      _ = try await bench.waitForSheet()
      if let replacement {
        try Data(replacement.text.utf8).write(to: file)
      } else {
        try FileManager.default.removeItem(at: file)
      }
      bench.approve()
      await settle { bench.ids == [SampleExtension.id] }

      #expect(bench.sbd.requests("extension-preview") == [["file": bytes]])
      #expect(
        bench.sbd.requests("extension-install") == [
          [
            "file": bytes, "sha256": .string(sha256Hex(data)),
            "permissions": .string(SampleExtension.manifest().permissions.hash),
          ]
        ])
      #expect(bench.sbd.actions == ["extension-preview", "extension-install"])
      let name = file.lastPathComponent
      #expect(!bench.sbd.sent.value.contains { JSON.object($0.args).text.contains(name) })
    }
  }

  @Test func aFileAtTheLimitIsPreviewed() async throws {
    var data = Data(SampleExtension.json().text.utf8)
    data.append(Data(repeating: 0x20, count: ExtensionManifest.maxBytes - data.count))
    let bench = Bench()
    try await withFile(data) { file in
      bench.addFile(file.path)
      let sheet = try await bench.waitForSheet()

      #expect(sheet.offer?.sha256 == sha256Hex(data))
    }
  }

  /// A file over the limit, and one that isn't there.
  @Test(arguments: [Data(repeating: 0x20, count: ExtensionManifest.maxBytes + 1), nil])
  func aFileThatTheAppCanNotReadSendsNothing(_ data: Data?) async throws {
    let bench = Bench()
    try await withFile(data) { file in
      bench.addFile(file.path)
      await settle { bench.error() != nil }
      await bench.drain()

      #expect(bench.error() != nil)
      #expect(bench.model.showingExtensions && !bench.model.extensions.hasUnseenProblem)
      #expect(bench.sheet == nil)
      #expect(bench.sbd.actions.isEmpty)
    }
  }

  @Test func aCancelledFilePanelDoesNothing() async {
    let bench = Bench()

    bench.addFile(nil)
    await bench.drain()

    #expect(bench.sbd.actions.isEmpty)
    #expect(bench.error() == nil)
  }

  // MARK: The installed extensions

  @Test func anOlderReadChangesNothing() async {
    let bench = Bench(installed: [SampleExtension.info(SampleExtension.manifest(id: "acme.old"))])
    let gate = bench.sbd.holdNext("extensions")
    defer { gate.signal() }
    bench.load()
    await bench.sbd.sent.wait(for: "extensions")
    bench.sbd.change { $0.installed = [SampleExtension.info(SampleExtension.manifest(id: "acme.new"))] }
    bench.load()
    await settle { bench.ids == ["acme.new"] }

    gate.signal()
    await bench.drain()

    #expect(bench.ids == ["acme.new"])
  }

  /// sbd's answer to the switch leaves `updateAvailable` out, so it can't stand in for a read.
  @Test func theSwitchKeepsTheUpdate() async {
    let bench = Bench(
      installed: [SampleExtension.info(from: SampleExtension.origin("a"))], updates: [SampleExtension.id])
    await bench.loaded()
    bench.browse()
    await settle { bench.installed.first?.updateAvailable == true }

    bench.enable(SampleExtension.id, false)
    await settle { bench.installed.first?.enabled == false }
    await bench.drain()

    #expect(bench.sbd.requests("extension-enable") == [["id": .string(SampleExtension.id), "enabled": false]])
    #expect(bench.installed.first?.enabled == false)
    #expect(bench.installed.first?.updateAvailable == true)
  }

  @Test func theLastOfTwoQuickSwitchesWins() async {
    let bench = Bench(installed: [SampleExtension.info()])
    await bench.loaded()
    bench.enable(SampleExtension.id, false)
    bench.enable(SampleExtension.id, true)
    #expect(bench.installed.first?.enabled == true)
    await bench.drain()

    #expect(bench.sbd.requests("extension-enable").map { $0["enabled"] } == [false, true])
    #expect(bench.installed.first?.enabled == true)
  }

  // MARK: The order

  private static let abc = ["acme.a", "acme.b", "acme.c"]

  private func orderBench() async -> Bench {
    let bench = Bench(installed: Self.abc.map { SampleExtension.info(SampleExtension.manifest(id: $0)) })
    await bench.loaded()
    return bench
  }

  enum Move: Sendable {
    case by(String, Int)
    case drag(IndexSet, Int)
  }

  /// A drag names the place before the row leaves its own, as SwiftUI's `onMove` does.
  @Test(
    arguments: [
      (.by("acme.a", 1), ["acme.b", "acme.a", "acme.c"]), (.by("acme.c", -1), ["acme.a", "acme.c", "acme.b"]),
      (.drag([0], 3), ["acme.b", "acme.c", "acme.a"]), (.by("acme.a", -1), nil), (.by("acme.c", 1), nil),
    ] as [(Move, [String]?)])
  func aMoveSendsTheWholeOrder(_ move: Move, _ order: [String]?) async {
    let bench = await orderBench()

    switch move {
    case .by(let id, let offset): bench.move(id, by: offset)
    case .drag(let offsets, let offset): bench.drag(from: offsets, to: offset)
    }
    await bench.drain()

    #expect(bench.sbd.requests("extension-order") == (order.map { [["order": .array($0.map(JSON.string))]] } ?? []))
    #expect(bench.ids == order ?? Self.abc)
  }

  @Test func aRefusedMoveGoesBackToSbdsOrder() async {
    let bench = await orderBench()
    // `sb` changed the order after the app read it.
    let order = ["acme.c", "acme.b", "acme.a"]
    bench.sbd.change {
      $0.installed.reverse()
      $0.refusals["extension-order"] = "can't write config.json"
    }

    bench.move("acme.a", by: 1)
    await settle { bench.error() != nil && bench.ids == order }

    #expect(bench.error()?.contains("can't write config.json") == true)
    #expect(bench.ids == order)
  }

  /// The app's requests run side by side, so a slow first move could otherwise overwrite the second one.
  @Test func theLastOfTwoQuickMovesWins() async {
    let bench = await orderBench()
    let gate = bench.sbd.holdNext("extension-order")
    defer { gate.signal() }
    bench.move("acme.a", by: 1)
    await bench.sbd.sent.wait(for: "extension-order")
    bench.move("acme.a", by: 1)
    try? await Task.sleep(for: .milliseconds(100))

    gate.signal()
    await bench.drain()

    #expect(bench.sbd.installedIds == ["acme.b", "acme.c", "acme.a"])
    #expect(bench.ids == ["acme.b", "acme.c", "acme.a"])
  }
}
