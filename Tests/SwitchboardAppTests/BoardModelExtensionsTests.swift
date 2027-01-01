import AppKit
import Foundation
import Testing
import os

@testable import SwitchboardApp
@testable import SwitchboardCore

/// What sbd says about the made-up extensions and their marketplaces.
extension SampleExtension {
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
        repo: repo, path: path, commit: String(repeating: digit, count: 40),
        sha256: String(repeating: digit, count: 64)))
  }

  /// What sbd offers for the manifest, over an installed extension or over none.
  static func offer(
    _ manifest: ExtensionManifest = manifest(), from source: ExtensionOrigin? = origin("a"),
    over old: (manifest: ExtensionManifest, source: ExtensionOrigin?)? = nil, approved: Bool = true
  ) -> ExtensionOffer {
    ExtensionOffer(
      manifest: manifest, source: source, sha256: source?.pin.sha256 ?? String(repeating: "f", count: 64),
      installed: old.map {
        InstalledExtension(approved: approved ? $0.manifest.permissions.hash : nil, source: $0.source)
      },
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

  /// A secret without a value, a setting with one, and an optional setting without one.
  static let settings: [ExtensionInfo.Setting] = [
    .init(key: "key", label: "API key", secret: true, optional: false, value: nil, isSet: false),
    .init(key: "project", label: "Project", secret: false, optional: false, value: "atlas", isSet: true),
    .init(key: "team", label: "Team", secret: false, optional: true, value: nil, isSet: false),
  ]

  /// The settings with a saved key, which sbd reports without its value.
  static let settingsWithKey: [ExtensionInfo.Setting] = {
    var saved = settings
    saved[0].isSet = true
    return saved
  }()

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
    /// Why each op fails after a part of its change: a removal whose folder stays, and a save that reached the
    /// Keychain and not config.json.
    var lateFailures: [String: String] = [:]
    /// The next requests of each op that wait for a signal.
    var holds: [String: [DispatchSemaphore]] = [:]
    /// The extensions with an update, which sbd knows once it has read the marketplaces.
    var updates: Set<String> = []
    var hasBrowsed = false
    /// The hosts that a sign-in has to name before sbd begins it.
    var question: ApprovedSignIn?
    /// What sbd answers to a sign-in that it begins.
    var start: SignInStart?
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
    case "extension-signin":
      let started = try state.start.map { try JSON(encoding: $0) } ?? .null
      guard let asked = state.question else { return started }
      let yes = try JSON(encoding: asked)
      return args["answer"] == yes ? started : try JSON(encoding: SignInAnswer.question(asked))
    case "extension-rm":
      guard state.installed.contains(where: { $0.id == id }) else { throw APIError("no \(id)") }
      state.installed.removeAll { $0.id == id }
      if let failure = state.lateFailures[op] { throw APIError(failure) }
      return ["removed": .string(id), "links": 0]
    case "extension-settings":
      guard let index = state.installed.firstIndex(where: { $0.id == id }) else { throw APIError("no \(id)") }
      guard let values = args["values"]?.object, !values.isEmpty else { throw APIError("no values") }
      let failure = state.lateFailures[op]
      for i in state.installed[index].settings.indices {
        let setting = state.installed[index].settings[i]
        guard let value = values[setting.key], setting.secret || failure == nil else { continue }
        state.installed[index].settings[i].isSet = value != .null
        if !setting.secret { state.installed[index].settings[i].value = value.string }
      }
      if let failure { throw APIError(failure) }
      return try JSON(encoding: state.installed[index])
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

/// Each call of the API that opens the pane at an extension is here once.
extension BoardModel {
  /// The gear of the popover's row, and the button of the "needs settings" notice.
  func openPane(at id: String) { openExtensionSettings(id) }
  /// The extension whose place the pane shows.
  var paneExtension: String? { extensionInSettings }
}

/// A model on a `FakeSbd`, with the Settings window open. Each call of the model's extension API is here once.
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
    model.settingsShown = true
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
  func addFile(_ path: String?) { model.addExtensionFromFile(chooseFile: { path }) }
  func review(_ id: String = SampleExtension.id, in surface: ExtensionSurface = .popover) {
    model.reviewExtension(id, in: surface)
  }
  /// The buttons act on the review that the sheet drew.
  func approve() { sheet.map(model.approveExtension) }
  func cancel() { sheet.map(model.cancelExtensionReview) }
  func enable(_ id: String, _ enabled: Bool, in surface: ExtensionSurface = .popover) {
    model.enableExtension(id, enabled, in: surface)
  }
  func move(_ id: String, by offset: Int) { model.moveExtension(id, by: offset, in: .popover) }
  func drag(from offsets: IndexSet, to offset: Int) { model.moveExtensions(from: offsets, to: offset, in: .popover) }

  /// The red button of the Settings window.
  func closeSettings() { model.settingsShown = false }
  /// The toolbar leaves out the + button beside a session in a narrow window.
  func hideAddButton() { model.showsAddExtension = false }
  /// Remove… in the pane, and the buttons of its confirmation.
  func askToRemove(_ id: String = SampleExtension.id) { model.askToRemoveExtension(id) }
  func confirmRemoval() { removal.map(model.removeExtension) }
  func cancelRemoval() { model.extensions.removal = nil }
  func signIn(_ id: String = SampleExtension.id) { model.signIn(to: id) }
  func cancelSignIn(_ id: String = SampleExtension.id) { model.cancelSignIn(of: id) }
  func signOut(_ id: String = SampleExtension.id) { model.signOutExtension(id) }
  /// Save in the pane. `values` is what the form gives.
  func save(_ values: [String: JSON], of id: String = SampleExtension.id) {
    model.saveExtensionSettings(id, values)
  }
  /// Presses the button of the notice that the extension's tab shows.
  func pressNotice(_ title: String, _ content: WorkItemsContent) throws {
    let notice = try #require(WorkItemsNotice(content, source: "Tickets", id: SampleExtension.id))
    model.press(try #require(notice.buttons.first { $0.title == title }), of: SampleExtension.id)
  }

  // MARK: What the app shows

  /// The confirmation that asks before a removal.
  var removal: ExtensionRemoval? { model.extensions.removal }
  /// What the pane says went wrong, about the sign-in and about everything else.
  var paneError: String? {
    let signIn = installed.first.flatMap { model.signInProgress(of: $0)?.error }
    let errors = [error(in: .settings), signIn].compactMap { $0 }
    return errors.isEmpty ? nil : errors.joined(separator: "\n")
  }
  /// Whether any stored property of the model holds the text, at any depth.
  func modelHolds(_ text: String) -> Bool {
    var all = ""
    dump(model, to: &all)
    return all.contains(text)
  }

  /// What the pane asks before the sign-in.
  var question: SignInQuestion? { model.signInQuestion(of: SampleExtension.id) }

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
      await withCheckedContinuation { done in
        model.itemWork.async(flags: .barrier) { done.resume() }
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
  }
}

/// The settings form of the pane. Each call of its API is here once.
private struct SettingsForm {
  private var form: ExtensionSettingsForm

  init(_ settings: [ExtensionInfo.Setting]) { form = ExtensionSettingsForm(settings) }

  enum Edit: Sendable {
    case type(String, in: String)
    /// The button that removes a saved secret.
    case clear(String)
  }

  mutating func apply(_ edit: Edit) {
    switch edit {
    case .type(let text, let key): form.setText(text, of: key)
    case .clear(let key): form.clear(key)
    }
  }
  /// Takes a newer answer of sbd.
  mutating func load(_ settings: [ExtensionInfo.Setting]) { form.load(settings) }
  /// Save: gives the values to send, and empties the secret's field.
  mutating func save() -> [String: JSON] { form.save() }

  /// What Save would send now.
  var values: [String: JSON] { form.values }
  func text(_ key: String) -> String { form.text(of: key) }
  /// Whether the pane says that sbd has a value for the secret, and offers to remove it.
  func saysSaved(_ key: String) -> Bool { form.isSaved(key) }
}

/// The arguments of an install of a marketplace's offer.
private func installArguments(_ offer: ExtensionOffer) throws -> [String: JSON] {
  [
    "id": .string(offer.id), "source": try JSON(encoding: #require(offer.source)), "sha256": .string(offer.sha256),
    "permissions": .string(offer.permissions.hash),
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

  @Test func anOlderBrowseChangesNothing() async {
    let newer = SampleExtension.listing([SampleExtension.entry(SampleExtension.origin("b"))])
    let bench = Bench(listings: [SampleExtension.listing([SampleExtension.entry(SampleExtension.origin("a"))])])
    let gate = bench.sbd.holdNext("extension-browse")
    defer { gate.signal() }
    bench.browse()
    await bench.sbd.sent.wait(for: "extension-browse")
    bench.sbd.change { $0.listings = [newer] }
    bench.browse(in: .settings)
    await settle { bench.listings == [newer] }

    gate.signal()
    await bench.drain()

    #expect(bench.listings == [newer])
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

  /// What the app's own list says while the sheet opens: nothing yet, the extension from another publisher, or nothing
  /// because the read failed.
  enum AppList: CaseIterable, Sendable { case onItsWay, old, failed }

  @Test(arguments: AppList.allCases)
  func theAppsOwnListHidesNoOldPublisher(_ list: AppList) async throws {
    let before = SampleExtension.origin("a")
    let offer = SampleExtension.offer(
      from: SampleExtension.origin("b", publisher: "Umbrella"), over: (SampleExtension.manifest(), before))
    let bench = Bench(
      installed: [SampleExtension.info(from: SampleExtension.origin("0", publisher: "Initech"))], offers: [offer])
    if list == .failed { bench.sbd.change { $0.refusals = ["extensions": "sbd says no"] } }
    let gate = list == .onItsWay ? bench.sbd.holdNext("extensions") : nil
    defer { gate?.signal() }
    bench.load()
    await bench.sbd.sent.wait(for: "extensions")
    if list != .onItsWay { await bench.drain() }
    #expect(bench.installed.isEmpty == (list != .old))

    bench.get()
    let sheet = try await bench.waitForSheet()

    #expect(sheet.title == "Update This Extension?")
    #expect(sheet.rows.contains { $0.text == "Acme" && $0.mark == .removed })
    #expect(sheet.rows.contains { $0.text == "Umbrella" && $0.mark == .added })
    #expect(!sheet.rows.contains { $0.text == "Initech" })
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

  /// A newer sbd's set can have a part that this app drops when it decodes the offer. The app then sends the hash of
  /// what the sheet shows, and sbd refuses it.
  @Test func anOfferWithAPartThatTheAppCanNotShowIsApprovedOnlyAsShown() async throws {
    let offer = SampleExtension.offer()
    let bench = Bench()
    let send = bench.sbd.send
    bench.model.send = { op, args in
      guard op == "extension-preview" else { return try send(op, args) }
      var object = try #require(try JSON(encoding: offer).object)
      var permissions = try #require(object["permissions"]?.object)
      permissions["newPart"] = "a part of a newer sbd"
      object["permissions"] = .object(permissions)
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

  /// The user went to a session while the app read the file, and no + button is there to show the popover.
  @Test func aRefusedFileWaitsForTheAddButtonToComeBack() async throws {
    let bench = Bench()
    bench.sbd.change { $0.refusals = ["extension-preview": "not a manifest"] }
    let gate = bench.sbd.holdNext("extension-preview")
    defer { gate.signal() }
    try await withFile(Data(SampleExtension.json().text.utf8)) { file in
      bench.addFile(file.path)
      await bench.sbd.sent.wait(for: "extension-preview")
    }
    bench.hideAddButton()

    gate.signal()
    await settle { bench.error() != nil }

    #expect(bench.error()?.contains("not a manifest") == true)
    #expect(bench.model.extensions.hasUnseenProblem)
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

  // MARK: The Settings window's sheets

  @Test func closingSettingsLetsTheNextReviewOpen() async throws {
    let next = SampleExtension.offer(SampleExtension.manifest(id: "acme.next"))
    let bench = Bench(installed: [SampleExtension.info(state: .needsApproval)], offers: [next])
    await bench.loaded()
    bench.review(in: .settings)
    #expect(try await bench.waitForSheet().surface == .settings)
    bench.get(next.id)
    await settle { bench.error() != nil }

    bench.closeSettings()
    await settle { bench.sheet?.offer == next }

    #expect(bench.sheet?.offer == next)
    #expect(bench.sheet?.surface == .popover)
    #expect(bench.sbd.requests("extension-approve").isEmpty)
  }

  /// Where a review of the Settings window is when the window closes, beside on the screen.
  enum Hidden: CaseIterable, Sendable { case behindTheOtherSheet, onItsWay }

  @Test(arguments: Hidden.allCases)
  func aReviewOfAClosedSettingsWindowHoldsUpNoOther(_ hidden: Hidden) async throws {
    let ids = ["acme.first", "acme.settings", "acme.next"]
    let bench = Bench(offers: ids.map { SampleExtension.offer(SampleExtension.manifest(id: $0)) })
    switch hidden {
    case .behindTheOtherSheet:
      bench.get("acme.first")
      _ = try await bench.waitForSheet()
      bench.get("acme.settings", in: .settings)
      await settle { !bench.model.extensions.waitingReviews.isEmpty }
      bench.closeSettings()
      #expect(bench.sheet?.extensionID == "acme.first", "the main window's sheet stays")
    case .onItsWay:
      let gate = bench.sbd.holdNext("extension-preview")
      bench.get("acme.settings", in: .settings)
      await bench.sbd.sent.wait(for: "extension-preview")
      bench.closeSettings()
      gate.signal()
      await bench.drain()
      #expect(bench.sheet == nil)
    }

    bench.get("acme.next")
    await bench.drain()
    if hidden == .behindTheOtherSheet { bench.cancel() }
    await settle { bench.sheet?.extensionID == "acme.next" }

    #expect(bench.sheet?.extensionID == "acme.next")
    #expect(bench.model.extensions.waitingReviews.isEmpty)
  }

  // MARK: The buttons of the tab's notices

  /// The app reads the installed extensions only while the popover or the pane is open, so its list is missing or old.
  @Test(arguments: [false, true])
  func theApprovalNoticeOpensTheSheetForWhatSbdListsNow(_ hasOldList: Bool) async throws {
    let bench = Bench(installed: [SampleExtension.info()])
    if hasOldList { await bench.loaded() }
    let now = SampleExtension.info(SampleExtension.moved(), state: .needsApproval)
    bench.sbd.change { $0.installed = [now] }

    try bench.pressNotice("Review…", .needsApproval)
    let sheet = try await bench.waitForSheet()

    #expect(sheet.surface == .popover)
    #expect(sheet.permissions.hash == now.permissionsHash)
    #expect(bench.sbd.actions.isEmpty)
  }

  /// The app drops the notice's own read then, and reads again for it.
  @Test func theApprovalNoticeOpensTheSheetAlsoWhenALaterReadAnswersFirst() async throws {
    let now = SampleExtension.info(SampleExtension.moved(), state: .needsApproval)
    let bench = Bench(installed: [now])
    let gate = bench.sbd.holdNext("extensions")
    defer { gate.signal() }
    try bench.pressNotice("Review…", .needsApproval)
    await bench.sbd.sent.wait(for: "extensions")
    await bench.loaded()
    #expect(bench.sheet == nil)

    gate.signal()
    let sheet = try await bench.waitForSheet()

    #expect(sheet.permissions.hash == now.permissionsHash)
  }

  @Test func theApprovalNoticeSaysWhyNoSheetOpens() async throws {
    let bench = Bench()
    bench.sbd.change { $0.refusals = ["extensions": "sbd says no"] }

    try bench.pressNotice("Review…", .needsApproval)
    await bench.sbd.sent.wait(for: "extensions")
    await bench.drain()

    #expect(bench.sheet == nil)
    #expect(bench.model.actionError?.contains("sbd says no") == true)
  }

  /// The user clicked in the tab, where the dot on + doesn't say what happened.
  @Test func theApprovalNoticeOfARemovedExtensionSaysSoInTheMainWindow() async throws {
    let bench = Bench()

    try bench.pressNotice("Review…", .needsApproval)
    await bench.sbd.sent.wait(for: "extensions")
    await bench.drain()

    #expect(bench.sheet == nil)
    #expect(bench.model.actionError?.contains(SampleExtension.id) == true)
    #expect(!bench.model.extensions.hasUnseenProblem)
  }

  @Test func theSettingsNoticeOpensThePaneAtTheExtension() throws {
    let bench = Bench()
    let opened = Counter()
    bench.model.showSettings = { opened.increment() }

    try bench.pressNotice("Open Settings…", .needsSettings)

    #expect(opened.value == 1)
    #expect(bench.model.settingsTab == .extensions)
    #expect(bench.model.paneExtension == SampleExtension.id)
  }

  // MARK: The sign-in in the pane

  nonisolated private static let signedOut = SignInProgress(signedIn: false, waiting: false)
  nonisolated private static let waiting = SignInProgress(signedIn: false, waiting: true)
  nonisolated private static let signedIn = SignInProgress(signedIn: true, waiting: false)

  private func benchWithSignIn(_ signIn: SignInProgress) async -> Bench {
    var info = SampleExtension.info()
    info.signIn = signIn
    let bench = Bench(installed: [info])
    await bench.loaded()
    return bench
  }

  enum SignInAction: CaseIterable, Sendable {
    case signIn, cancel, signOut

    var op: String {
      switch self {
      case .signIn: "extension-signin"
      case .cancel: "extension-signin-cancel"
      case .signOut: "extension-signout"
      }
    }
    var before: SignInProgress {
      switch self {
      case .signIn: signedOut
      case .cancel: waiting
      case .signOut: signedIn
      }
    }
    @MainActor fileprivate func run(_ bench: Bench) {
      switch self {
      case .signIn: bench.signIn()
      case .cancel: bench.cancelSignIn()
      case .signOut: bench.signOut()
      }
    }
  }

  @Test(arguments: SignInAction.allCases)
  func aSignInButtonSendsItsRequest(_ action: SignInAction) async {
    let bench = await benchWithSignIn(action.before)

    action.run(bench)
    await bench.sbd.sent.wait(for: action.op)
    await bench.drain()

    #expect(bench.sbd.actions == [action.op])
    #expect(bench.sbd.requests(action.op) == [["id": .string(SampleExtension.id)]])
    #expect(bench.paneError == nil)
  }

  @Test(arguments: SignInAction.allCases)
  func aRefusedSignInButtonSaysSoInThePane(_ action: SignInAction) async {
    let bench = await benchWithSignIn(action.before)
    bench.sbd.change { $0.refusals = [action.op: "sbd says no"] }

    action.run(bench)
    await settle { bench.paneError != nil }

    #expect(bench.paneError?.contains("sbd says no") == true)
    #expect(bench.model.actionError == nil)
  }

  /// The button that the pane offers of the three, if any. sbd refuses a sign-in to an extension that is off or not
  /// approved.
  @Test(
    arguments: [
      (nil, true, .ready, nil), (signedOut, true, .needsSignIn, "Sign In"), (waiting, true, .needsSignIn, "Cancel"),
      (signedIn, true, .ready, "Sign Out"), (signedOut, false, .needsSignIn, nil),
      (signedOut, true, .needsApproval, nil),
    ] as [(SignInProgress?, Bool, SourceDescriptor.State, String?)])
  func thePaneOffersTheSignInButtonThatHelpsNow(
    _ signIn: SignInProgress?, _ isOn: Bool, _ state: SourceDescriptor.State, _ button: String?
  ) {
    var info = SampleExtension.info(enabled: isOn, state: state)
    info.signIn = signIn

    let titles = ExtensionRow(info).signInButtons.map(\.title)

    #expect(titles.filter(["Sign In", "Cancel", "Sign Out"].contains) == [button].compactMap { $0 })
  }

  /// A bench whose sign-in got a question, with the pane at the extension.
  private func askedBench(_ signIn: SignInProgress = signedOut) async throws -> Bench {
    let bench = await benchWithSignIn(signIn)
    bench.sbd.change { $0.question = .sample }
    bench.signIn()
    await settle { bench.question != nil }
    try #require(bench.question != nil)
    bench.model.extensionInSettings = SampleExtension.id
    return bench
  }

  private func hostedPane(_ bench: Bench) -> HostedView {
    HostedView(ExtensionSettingsView().environmentObject(bench.model))
  }

  @Test func thePaneShowsTheQuestionAndNoSignInButton() async throws {
    let bench = try await askedBench()

    let pane = hostedPane(bench)

    #expect(bench.question?.hosts == .sample)
    #expect(bench.paneError == nil)
    #expect(pane.currentElements().missingParts(of: .sample, name: "Tickets") == [])
    #expect(pane.currentElements().button("Continue") != nil)
    #expect(pane.currentElements().button("Cancel") != nil)
    #expect(pane.currentElements().button("Sign In") == nil)
    #expect(pane.currentElements().button("Remove…") != nil)
  }

  @Test(arguments: [.needsSignIn, .failed(String(repeating: "made up ", count: 62))] as [SourceDescriptor.State])
  func longHostsLeaveTheButtonsInViewInThePane(_ state: SourceDescriptor.State) async throws {
    let bench = try await askedBench()
    var info = SampleExtension.info(state: state)
    info.signIn = Self.signedOut
    let installed = [info]
    bench.sbd.change { $0.installed = installed }
    bench.load()
    await settle { bench.installed == installed }
    let hosts = ExtensionRowTests.DrawnSignInQuestion.longHosts()
    bench.model.work.signIns[SampleExtension.id]?.question = ApprovedSignIn(
      server: ApprovedSignIn.sample.server, hosts: hosts)

    let pane = hostedPane(bench)

    func scrolls(under view: NSView) -> [NSScrollView] {
      ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrolls(under:))
    }
    let content = try #require(pane.window.contentView)
    let around = scrolls(under: content).first { scroll in scrolls(under: scroll).count > 1 }
    let detail = try #require(around, "no part of the question scrolls")
    let room = pane.window.convertToScreen(detail.convert(detail.bounds, to: nil)).insetBy(dx: -1, dy: -1)
    for title in ["Continue", "Cancel"] {
      let button = try #require(pane.currentElements().button(title), "\(title)")
      let frame = try #require(button.frame)
      #expect(!frame.isEmpty && room.contains(frame), "\(title): \(frame) in \(room)")
    }
  }

  @Test func continueInThePaneSendsTheShownHosts() async throws {
    let bench = try await askedBench()
    let pane = hostedPane(bench)
    await settle {
      // The refresh after each request finds no sbd, and the pane is disabled while sbd is offline.
      if bench.model.unreachable != nil { bench.model.unreachable = nil }
      return pane.currentElements().button("Continue")?.isEnabled == true
    }

    try #require(pane.currentElements().button("Continue")).press()
    await settle { bench.sbd.requests("extension-signin").count == 2 }

    let answer = try JSON(encoding: ApprovedSignIn.sample)
    let id = JSON.string(SampleExtension.id)
    #expect(bench.sbd.requests("extension-signin") == [["id": id], ["id": id, "answer": answer]])
    #expect(bench.sbd.actions == ["extension-signin", "extension-signin"])
  }

  /// sbd refuses a sign-in to an extension that is off, not approved, or without a sign-in in the browser.
  @Test(
    arguments: [(true, .needsApproval, signedOut), (false, .needsSignIn, signedOut), (true, .ready, nil)]
      as [(Bool, SourceDescriptor.State, SignInProgress?)])
  func thePaneShowsNoQuestionForAnExtensionThatCannotSignIn(
    _ isOn: Bool, _ state: SourceDescriptor.State, _ signIn: SignInProgress?
  ) async throws {
    let bench = try await askedBench()
    var changed = SampleExtension.info(enabled: isOn, state: state)
    changed.signIn = signIn
    let installed = [changed]
    bench.sbd.change { $0.installed = installed }
    bench.load()
    await settle { bench.installed == installed }

    let pane = hostedPane(bench)

    #expect(pane.currentElements().button("Remove…") != nil)
    #expect(pane.currentElements().button("Continue") == nil)
  }

  /// sbd ended the sign-in that waited before it asked, and the tab doesn't list the extension's source here.
  @Test(arguments: [false, true]) func aCancelledQuestionLeavesNoWaitInThePane(_ wasSignedIn: Bool) async throws {
    let bench = try await askedBench(SignInProgress(signedIn: wasSignedIn, waiting: true))
    try #require(bench.model.itemSource(SampleExtension.id) == nil)

    bench.model.dropSignInQuestion(of: SampleExtension.id)

    let info = try #require(bench.installed.first)
    #expect(bench.model.signInProgress(of: info) == SignInProgress(signedIn: wasSignedIn, waiting: false))
    #expect(!ExtensionRow(info).signInButtons.map(\.title).contains("Open Again"))
  }

  /// A read of the extensions that began before the question can arrive after it.
  @Test(arguments: [(-1, false), (0, false), (1, true)] as [(Int64, Bool)])
  func onlyAReadFromAfterTheQuestionShowsAWait(_ offset: Int64, _ waits: Bool) async throws {
    let bench = try await askedBench()
    let asked = try #require(bench.model.work.signIns[SampleExtension.id]?.askedAboutHostsAt)
    bench.model.dropSignInQuestion(of: SampleExtension.id)

    let shown = bench.model.signIn(Self.waiting, of: SampleExtension.id, readAt: asked + offset)

    #expect(shown == SignInProgress(signedIn: false, waiting: waits))
    #expect(bench.model.signIn(Self.waiting, of: "another", readAt: asked + offset) == Self.waiting)
  }

  /// The read begins before the question and its reply arrives after it, so it counts as a read from before.
  @Test func aReadOfTheExtensionsThatTheQuestionOvertakesShowsNoWait() async throws {
    let bench = await benchWithSignIn(Self.signedOut)
    bench.sbd.change {
      $0.question = .sample
      $0.installed[0].signIn = SignInProgress(signedIn: true, waiting: true)
    }
    let reads = bench.sbd.requests("extensions").count
    let held = bench.sbd.holdNext("extensions")
    bench.load()
    await settle { bench.sbd.requests("extensions").count > reads }
    bench.signIn()
    await settle { bench.question != nil }
    try #require(bench.question != nil)
    // The reply to the read arrives in a later millisecond than the question.
    try await Task.sleep(for: .milliseconds(5))

    held.signal()
    await settle { bench.installed.first?.signIn?.signedIn == true }

    #expect(bench.installed.first?.signIn == Self.signedIn)
  }

  /// The tab's list doesn't hold the extension here, so the pane shows the sign-in of the Settings list.
  @Test(arguments: [nil, "no browser"] as [String?])
  func continueInThePaneShowsTheWaitThatItStarts(_ openError: String?) async throws {
    let bench = try await askedBench(Self.waiting)
    try #require(bench.model.itemSource(SampleExtension.id) == nil)
    let start = SignInStart(
      attempt: "a1", url: "https://auth.example.com/authorize", timeoutSeconds: 300, opened: openError == nil,
      openError: openError)
    bench.sbd.change { $0.start = start }

    bench.model.signIn(to: SampleExtension.id, answer: .sample)
    await settle { bench.model.work.signIns[SampleExtension.id]?.isSending == false }

    var shown = try #require(bench.installed.first)
    shown.signIn = bench.model.signInProgress(of: shown)
    #expect(shown.signIn?.waiting == true)
    #expect(ExtensionRow(shown).signInButtons.map(\.title) == ["Open Again", "Cancel"])
    #expect((bench.paneError?.contains("no browser") == true) == (openError != nil), "\(bench.paneError ?? "")")
  }

  // MARK: Remove

  @Test func aRemovalAsksFirst() async throws {
    let bench = Bench(installed: [SampleExtension.info()])
    await bench.loaded()

    bench.askToRemove()
    #expect(try #require(bench.removal).title.contains("Tickets"))
    await bench.drain()
    #expect(bench.sbd.actions.isEmpty)

    bench.cancelRemoval()
    await bench.drain()
    #expect(bench.sbd.actions.isEmpty)
    #expect(bench.ids == [SampleExtension.id])

    bench.askToRemove()
    bench.confirmRemoval()
    await settle { bench.ids.isEmpty }

    #expect(bench.sbd.actions == ["extension-rm"])
    #expect(bench.sbd.requests("extension-rm") == [["id": .string(SampleExtension.id)]])
    #expect(bench.ids.isEmpty)
    #expect(bench.removal == nil)
    #expect(bench.error(in: .settings) == nil)
  }

  /// `waiting` is nil for a source that updates no items. An extension that is off has no source, so the app doesn't
  /// know its count.
  @Test(
    arguments: [
      (true, 2, "2 items wait"), (true, 1, "1 item waits"), (true, 0, nil), (true, nil, nil),
      (false, nil, "may still wait"),
    ]
      as [(Bool, Int?, String?)])
  func theConfirmationSaysWhatHappensToTheItems(_ hasSource: Bool, _ waiting: Int?, _ count: String?) async throws {
    let bench = Bench(installed: [SampleExtension.info(enabled: hasSource)])
    await bench.loaded()
    if hasSource {
      bench.model.apply(itemSources: [
        SourceDescriptor(
          id: SampleExtension.id, title: "Tickets", symbol: "tray", kind: .extension,
          views: [.init(id: "open", title: "Open")], links: waiting.map { .init(takesOver: false, waiting: $0) })
      ])
    }

    bench.askToRemove()
    let message = try #require(bench.removal).message

    #expect(message.contains("stay as they are") && message.contains("tracker"), "\(message)")
    if let count {
      #expect(message.contains(count), "\(message)")
    } else {
      #expect(!message.contains("wait") && !message.contains(where: \.isNumber), "\(message)")
    }
  }

  /// The removal releases the claims of the links that sbd started as guarded, and drops every other record without a
  /// call, whatever the manifest says now. A source lists one count of the links that wait, for both kinds. The app
  /// reads nothing else about the stored links, so each sentence has to hold for every mix of them: none, guarded,
  /// not guarded and held with a token, and either kind waiting.
  @Test(arguments: [true, false], [nil, 0, 1, 3] as [Int?])
  func theConfirmationIsTrueForEveryMixOfStoredLinks(_ manifestGuards: Bool, _ waiting: Int?) async throws {
    let hasSource = waiting != nil
    var info = SampleExtension.info(enabled: hasSource)
    info.permissions?.guarded = manifestGuards ? true : nil
    let bench = Bench(installed: [info])
    await bench.loaded()
    if let waiting {
      bench.model.apply(itemSources: [
        SourceDescriptor(
          id: SampleExtension.id, title: "Tickets", symbol: "tray", kind: .extension,
          views: [.init(id: "open", title: "Open")], links: .init(takesOver: true, waiting: waiting))
      ])
    }

    bench.askToRemove()
    let message = try #require(bench.removal).message

    #expect(message.contains("If sbd holds guarded claims on its items, it first releases them"), "\(message)")
    #expect(message.contains("removes nothing while it can't release one"), "\(message)")
    #expect(
      message.contains("The other items stay as they are in the tracker, also the ones that a session took"),
      "\(message)")
    #expect(!message.contains("holds claims"), "\(message)")
    let drops = "The removal drops these updates, except the ones of guarded claims."
    #expect(message.contains(drops) == (waiting != 0), "\(message)")
    let count = ([nil: "Some items may still wait", 1: "1 item waits", 3: "3 items wait"] as [Int?: String])[waiting]
    if let count { #expect(message.contains("\(count) to be updated in the tracker. \(drops)"), "\(message)") }
  }

  /// sbd fails before it changes anything, or after the removal because the folder stays. The row follows what sbd
  /// lists, and the error shows in both cases.
  @Test(arguments: [false, true])
  func aFailedRemovalShowsWhyAndTheRowsThatSbdLists(_ isGone: Bool) async {
    let bench = Bench(installed: [SampleExtension.info()])
    await bench.loaded()
    let failure = ["extension-rm": "sbd says no"]
    bench.sbd.change { if isGone { $0.lateFailures = failure } else { $0.refusals = failure } }

    bench.askToRemove()
    bench.confirmRemoval()
    await settle { bench.error(in: .settings) != nil && bench.ids.isEmpty == isGone }
    await bench.drain()

    #expect(bench.error(in: .settings)?.contains("sbd says no") == true)
    #expect(bench.model.actionError == nil)
    #expect(bench.ids == (isGone ? [] : [SampleExtension.id]))
  }

  // MARK: The settings form

  nonisolated private static let key = "made-up-key-7f3a9c51"

  /// `isSet` says whether sbd has a key. An empty secret field is also what the user sees before they type, so only the
  /// clear button removes a key.
  @Test(
    arguments: [
      (true, [], [:]),
      (true, [.type("nova", in: "project"), .type("atlas", in: "project")], [:]),
      (true, [.type("nova", in: "project")], ["project": "nova"]),
      (true, [.type(" nova\n", in: "project")], ["project": "nova"]),
      (true, [.type(" atlas ", in: "project")], [:]),
      (true, [.type("", in: "project")], ["project": .null]),
      (true, [.type("blue", in: "team"), .type("", in: "team")], [:]),
      (false, [.type(key, in: "key")], ["key": .string(key)]),
      (false, [.type(" \(key)\n", in: "key")], ["key": .string(key)]),
      (true, [.type("  ", in: "key")], [:]),
      (true, [.type(key, in: "key"), .type("", in: "key")], [:]),
      (true, [.clear("key")], ["key": .null]),
      (true, [.clear("key"), .type(key, in: "key")], ["key": .string(key)]),
    ] as [(Bool, [SettingsForm.Edit], [String: JSON])])
  fileprivate func theFormSendsOnlyWhatTheUserChanged(
    _ isSet: Bool, _ edits: [SettingsForm.Edit], _ values: [String: JSON]
  ) {
    var form = SettingsForm(isSet ? SampleExtension.settingsWithKey : SampleExtension.settings)

    edits.forEach { form.apply($0) }

    #expect(form.values == values)
  }

  /// sbd never sends a key, so the field is empty either way and only the words differ.
  @Test func onlyASavedKeyIsShownAsSaved() {
    let (without, with) = (SettingsForm(SampleExtension.settings), SettingsForm(SampleExtension.settingsWithKey))

    #expect(!without.saysSaved("key") && with.saysSaved("key"))
    #expect(without.text("key") == "" && with.text("key") == "")
    #expect(with.text("project") == "atlas" && with.text("team") == "")
  }

  /// The open pane reads the extensions every few seconds.
  @Test func aNewerAnswerKeepsWhatTheUserTyped() {
    var form = SettingsForm(SampleExtension.settings)
    form.apply(.type(Self.key, in: "key"))
    form.apply(.type("nova", in: "project"))
    var newer = SampleExtension.settingsWithKey
    newer[1].value = "zeta"
    (newer[2].value, newer[2].isSet) = ("blue", true)

    form.load(newer)

    #expect(form.text("team") == "blue")
    #expect(form.text("project") == "nova")
    #expect(form.values == ["key": .string(Self.key), "project": "nova"])
  }

  /// sbd saves the key to the Keychain before it writes config.json, so a save that fails late has saved the key.
  enum Save: CaseIterable, Sendable { case works, refused, failsAfterTheKey }

  /// The errors quote the key, which the app must not pass on.
  @Test(arguments: Save.allCases)
  func noKeyStaysAfterASave(_ save: Save) async throws {
    var info = SampleExtension.info(state: .needsSettings)
    info.settings = SampleExtension.settings
    let bench = Bench(installed: [info])
    await bench.loaded()
    bench.model.settingsError = Self.key
    try #require(bench.modelHolds(Self.key), "the search finds a key in the model")
    bench.model.settingsError = nil
    let failure = ["extension-settings": "can't save \(Self.key) now"]
    bench.sbd.change {
      if save == .refused { $0.refusals = failure }
      if save == .failsAfterTheKey { $0.lateFailures = failure }
    }
    var form = SettingsForm(bench.installed[0].settings)
    form.apply(.type(Self.key, in: "key"))
    form.apply(.type("nova", in: "project"))
    let reads = bench.sbd.requests("extensions").count

    bench.save(form.save())
    #expect(form.text("key") == "")
    await settle { bench.sbd.requests("extensions").count > reads }
    await bench.drain()
    form.load(bench.installed[0].settings)

    #expect(
      bench.sbd.requests("extension-settings") == [
        ["id": .string(SampleExtension.id), "values": ["key": .string(Self.key), "project": "nova"]]
      ])
    #expect(
      !bench.sbd.sent.value.contains { $0.op != "extension-settings" && JSON.object($0.args).text.contains(Self.key) })
    #expect(!bench.modelHolds(Self.key))
    #expect(!bench.model.activity.buffer.contains { $0.data.text.contains(Self.key) })
    #expect((bench.error(in: .settings)?.contains("can't save") == true) == (save != .works))
    #expect(bench.model.actionError == nil && bench.model.settingsError == nil)
    #expect(form.text("key") == "")
    #expect(form.saysSaved("key") == (save != .refused))
    #expect(form.text("project") == "nova", "the user doesn't type it again")
    #expect(form.values == (save == .works ? [:] : ["project": "nova"]))
  }

  /// sbd refuses a request without values.
  @Test func aSaveWithoutAChangeSendsNothing() async {
    let bench = Bench(installed: [SampleExtension.info()])
    await bench.loaded()

    bench.save([:])
    await bench.drain()

    #expect(bench.sbd.actions.isEmpty)
    #expect(bench.error(in: .settings) == nil)
  }
}
