import Foundation
import Testing

@testable import SwitchboardCore

private let reads = "tools that read"
private let writes = "tools that write"
private let linkValues = "where the calls for a session get their values"
private let linkChecks = "what sbd checks before it takes an item or gives it back"
private let firstMessage = "first message of a session"
private let clientName = "client name"
private let headers = "headers of every request"
private let readHeaders = "headers of every read"
private let command = "command tool"
private let defaults = "values of settings that you leave empty"
private let hosts = "hosts"
private let startCondition = "what an item needs before it starts"
private let itemTexts = "what an item's link and repository are"
private let note = "note in the first message of every session"

private func action(_ title: String, _ tool: String, confirmed: Bool = false) -> ExtensionPermissions.Call {
  .init(use: .action(title: title, confirmed: confirmed), tool: tool, args: ["key": "{item.id}"])
}

private let permissions = ExtensionPermissions(
  server: "https://tickets.example.com/mcp",
  reads: [
    .init(use: .list(view: "open"), tool: "list_tickets", args: ["state": "open"]),
    .init(use: .list(view: "closed"), tool: "list_tickets", args: ["state": "closed"]),
  ],
  writes: [action("Close", "close_ticket", confirmed: true), action("Bump", "bump_ticket")],
  prompt: "Fix {title}.\n{body}")

/// The rows of a set, each after the title of its section. A section without rows in both sets has its `empty` text.
private func rows(of set: ExtensionPermissions, beside other: ExtensionPermissions) -> [String] {
  set.sections.flatMap { section in
    let isEmpty = section.rows.isEmpty && other.sections.first { $0.title == section.title }?.rows.isEmpty != false
    let texts = isEmpty ? [section.empty].compactMap { $0 } : section.rows.map(\.text)
    return texts.map { "\(section.title): \($0)" }
  }
}

/// The changed rows with one of the marks, each after the title of its section.
private func rows(_ changes: [ExtensionPermissions.Change], _ marks: ExtensionPermissions.Change.Mark...) -> [String] {
  changes.filter { marks.contains($0.mark) }.map { "\($0.section): \($0.text)" }
}

private func markedSections(_ changes: [ExtensionPermissions.Change]) -> Set<String> {
  Set(changes.filter { $0.mark != .same }.map(\.section))
}

/// Checks that the rows are exactly those of the two sets, in their order. A fallback row belongs to neither set, so it
/// fails this check, and so does a row that is left out.
private func expectOnlyRows(
  _ changes: [ExtensionPermissions.Change], of new: ExtensionPermissions, from old: ExtensionPermissions,
  sourceLocation: SourceLocation = #_sourceLocation
) {
  #expect(rows(changes, .same, .added) == rows(of: new, beside: old), sourceLocation: sourceLocation)
  #expect(rows(changes, .same, .removed) == rows(of: old, beside: new), sourceLocation: sourceLocation)
}

/// What an approval sheet marks when a new set replaces an approved one.
@Suite struct ExtensionPermissionChangesTests {
  @Test func equalSetsMarkNothing() {
    let changes = permissions.changes(from: permissions)

    #expect(markedSections(changes).isEmpty)
    expectOnlyRows(changes, of: permissions, from: permissions)
  }

  // MARK: Each change of a manifest

  /// The sections that hold the change, by the place in the manifest. It is nil for a place without an expectation.
  private static func sections(changedBy change: ManifestChange) -> Set<String>? {
    let keys = change.path.compactMap { if case .key(let key) = $0 { key } else { nil } }
    switch (keys.first, keys.dropFirst().first) {
    case ("server", "url"): return ["server"]
    case ("server", "clientName"): return [clientName]
    case ("server", "headers"): return [headers]
    case ("server", "readHeaders"): return [readHeaders]
    case ("server", "command"): return [command]
    case ("server", _): return ["sign-in"]
    case ("list", "rows"): return [linkValues]
    case ("list", _): return [reads]
    case ("detail", "holder"): return [linkChecks]
    case ("detail", _): return [reads]
    case ("actions", _): return [writes]
    case ("start", "prompt"): return [firstMessage]
    case ("start", "branch"): return [linkValues]
    case ("start", "when"): return [startCondition]
    case ("start", "note"): return [note]
    case ("item", "status"): return [linkChecks]
    case ("item", _) where change.base["link"] == nil: return [itemTexts]
    case ("item", _): return [linkValues]
    case ("sessionMcp", _): return ["sessions"]
    case ("settings", _): return [defaults]
    case ("hostsMayRead", _): return [hosts]
    case ("link", "startToken"): return ["{link.token}"]
    case ("link", nil): return [writes, "{link.token}", linkValues, linkChecks]
    default: return nil
    }
  }

  private func sets(_ change: ManifestChange) throws -> (old: ExtensionPermissions, new: ExtensionPermissions) {
    (
      try ExtensionManifest(text: change.base.text).permissions,
      try ExtensionManifest(text: change.manifest().text).permissions
    )
  }

  @Test(arguments: ExtensionPermissionsTests.permissionChanges + ExtensionPermissionsTests.sourceChanges)
  func aChangeMarksTheSectionThatHoldsItAndNoOther(_ change: ManifestChange) throws {
    let expected = try #require(Self.sections(changedBy: change), "add a section for \(change.testDescription)")
    let (old, new) = try sets(change)

    let changes = new.changes(from: old)

    #expect(markedSections(changes) == expected)
    expectOnlyRows(changes, of: new, from: old)
  }

  /// A call of a link can also change where the link's values come from and what sbd checks.
  @Test(arguments: ExtensionPermissionsTests.linkChanges)
  func aChangeOfALinksCallsMarksTheWrites(_ change: ManifestChange) throws {
    let (old, new) = try sets(change)

    let changes = new.changes(from: old)

    #expect(markedSections(changes).contains(writes))
    expectOnlyRows(changes, of: new, from: old)
  }

  // MARK: The lines for a person

  @Test func theLinesMarkEachRow() {
    var new = permissions
    new.server = "https://bugs.example.com/mcp"
    new.writes[1].tool = "raise_ticket"

    #expect(
      new.lines(from: permissions) == [
        "server:",
        "  - https://tickets.example.com/mcp",
        "  + https://bugs.example.com/mcp",
        "sign-in:",
        "    none",
        "tools that read:",
        #"    list_tickets {"state":"open"}, when sbd lists open"#,
        #"    list_tickets {"state":"closed"}, when sbd lists closed"#,
        "tools that write:",
        #"    close_ticket {"key":"{item.id}"}, when you choose "Close" and confirm it"#,
        #"  - bump_ticket {"key":"{item.id}"}, when you choose "Bump""#,
        #"  + raise_ticket {"key":"{item.id}"}, when you choose "Bump""#,
        "first message of a session:",
        "    Fix {title}.",
        "    {body}",
      ])
  }

  @Test func theLinesOfASetWithoutWritesSaySo() {
    var old = permissions
    old.writes = []
    var new = old
    new.reads.removeLast()

    #expect(new.lines(from: old).contains("tools that write: none"))
    #expect(rows(new.changes(from: old), .same).contains("tools that write: none"))
  }

  /// A row of one of the sets already says what the section holds, so "none" would be a second answer.
  @Test func writesInOneOfTheSetsGiveNoRowThatSaysNone() {
    var without = permissions
    without.writes = []

    for changes in [without.changes(from: permissions), permissions.changes(from: without)] {
      #expect(!changes.contains { $0.section == writes && $0.text == "none" })
    }
  }

  /// A prompt whose lines look like marks, a section, and the question, and a blank line that the old one lacks.
  @Test func eachLineOfAPromptHasTheMarkOfItsRow() throws {
    var new = permissions
    new.prompt = "Fix {title}.\n\n- server: gone\ntools that write: none\n{body}"

    let lines = new.lines(from: permissions)

    let title = try #require(lines.firstIndex(of: "first message of a session:"))
    #expect(
      lines[(title + 1)...] == [
        "  - Fix {title}.", "  - {body}",
        "  + Fix {title}.", "  + ", "  + - server: gone", "  + tools that write: none", "  + {body}",
      ])
  }

  @Test func aNewArgumentMarksOneRowRemovedAndOneAdded() {
    var new = permissions
    new.writes[1].args = ["key": "{item.id}", "by": 2]

    let changes = new.changes(from: permissions)

    #expect(rows(changes, .removed) == [#"tools that write: bump_ticket {"key":"{item.id}"}, when you choose "Bump""#])
    #expect(
      rows(changes, .added) == [#"tools that write: bump_ticket {"by":2,"key":"{item.id}"}, when you choose "Bump""#])
  }

  // MARK: The order and the number of calls

  @Test func twoWritesInAnotherOrderAreMarked() {
    var new = permissions
    new.writes.swapAt(0, 1)

    let changes = new.changes(from: permissions)

    #expect(markedSections(changes) == [writes])
    expectOnlyRows(changes, of: new, from: permissions)
  }

  @Test func twoReadsInAnotherOrderAreMarked() {
    var new = permissions
    new.reads.swapAt(0, 1)

    let changes = new.changes(from: permissions)

    #expect(markedSections(changes) == [reads])
    expectOnlyRows(changes, of: new, from: permissions)
  }

  @Test func theSameCallOnceMoreIsAdded() {
    var new = permissions
    new.writes.append(permissions.writes[1])

    let changes = new.changes(from: permissions)

    #expect(rows(changes, .added).count == 1 && rows(changes, .removed).isEmpty)
    expectOnlyRows(changes, of: new, from: permissions)
  }

  @Test func oneOfTwoEqualCallsLessIsRemoved() {
    var old = permissions
    old.writes.append(permissions.writes[1])

    let changes = permissions.changes(from: old)

    #expect(rows(changes, .removed).count == 1 && rows(changes, .added).isEmpty)
    expectOnlyRows(changes, of: permissions, from: old)
  }

  // MARK: Whole sections

  @Test func aSectionThatOnlyTheOldSetHasIsRemoved() {
    var new = permissions
    new.prompt = nil

    let changes = new.changes(from: permissions)

    #expect(rows(changes, .removed) == ["\(firstMessage): Fix {title}.\n{body}"])
    #expect(rows(changes, .added).isEmpty)
  }

  @Test func aSectionThatOnlyTheNewSetHasIsAdded() {
    var old = permissions
    old.prompt = nil

    let changes = permissions.changes(from: old)

    #expect(rows(changes, .added) == ["\(firstMessage): Fix {title}.\n{body}"])
    #expect(rows(changes, .removed).isEmpty)
  }

  @Test func theFirstWriteOfASetIsAdded() {
    var old = permissions
    old.writes = []

    let changes = permissions.changes(from: old)

    #expect(markedSections(changes) == [writes])
    #expect(rows(changes, .added).count == permissions.writes.count)
  }

  // MARK: Differences that the text hides

  /// `lines` leaves the blank lines of the prompt out.
  @Test func aBlankLineInThePromptIsMarked() {
    var new = permissions
    new.prompt = "Fix {title}.\n\n{body}"

    let changes = new.changes(from: permissions)

    #expect(new.lines == permissions.lines)
    #expect(markedSections(changes) == [firstMessage])
    expectOnlyRows(changes, of: new, from: permissions)
  }

  /// An action's title can read like the words that sbd adds for one that asks first.
  @Test(arguments: ["Close and confirm it", #"Close" and confirm it"#])
  func anActionThatOnlySaysThatItAsksFirstIsMarked(_ title: String) {
    var new = permissions
    new.writes[0] = action(title, "close_ticket")

    let changes = new.changes(from: permissions)

    #expect(new.lines != permissions.lines)
    #expect(!new.lines.contains { $0.contains(#""Close" and confirm it"#) })
    #expect(markedSections(changes) == [writes])
    expectOnlyRows(changes, of: new, from: permissions)
  }

  /// Swift's `==` calls each pair equal, and the hash doesn't.
  static let equalValues: [Named<[JSON]>] = [
    Named("an accent of its own", ["caf\u{E9}", "cafe\u{301}"]), Named("a negative zero", [0, .number(-0.0)]),
  ]

  @Test(arguments: equalValues)
  func anArgumentThatOnlyTheHashTellsApartIsMarked(_ values: Named<[JSON]>) {
    var (old, new) = (permissions, permissions)
    old.writes[1].args = ["key": values.value[0]]
    new.writes[1].args = ["key": values.value[1]]

    let changes = new.changes(from: old)

    #expect(new == old && new.hash != old.hash)
    #expect(markedSections(changes) == [writes])
    #expect(rows(changes, .removed).count == 1 && rows(changes, .added).count == 1)
  }

  @Test func aPromptThatOnlyTheHashTellsApartIsMarked() {
    var (old, new) = (permissions, permissions)
    old.prompt = "Fix the caf\u{E9}."
    new.prompt = "Fix the cafe\u{301}."

    let changes = new.changes(from: old)

    #expect(new == old && new.hash != old.hash)
    #expect(markedSections(changes) == [firstMessage])
  }

  /// A person reads the sheet by section, so no title comes twice.
  @Test func theRowsOfASectionStayTogether() {
    var new = permissions
    new.server = "https://other.example.com/mcp"
    new.writes.append(action("Drop", "drop_ticket"))
    new.startToken = "$.token"
    new.prompt = "Close {title}."

    let titles = new.changes(from: permissions).map(\.section)

    let runs = titles.indices.filter { $0 == 0 || titles[$0] != titles[$0 - 1] }.map { titles[$0] }
    #expect(runs == ["server", "sign-in", reads, writes, "{link.token}", firstMessage])
  }

  /// No manifest gives false, so `sections` has no row for it. It stands for a field that a later change forgets here.
  @Test func aDifferenceThatNoRowShowsGivesOneFallbackRow() {
    var new = permissions
    new.sessionServer = false

    let changes = new.changes(from: permissions)

    #expect(new.hash != permissions.hash && new.sections == permissions.sections)
    #expect(rows(changes, .same) == rows(of: permissions, beside: permissions))
    let marked = changes.filter { $0.mark != .same }
    #expect(marked.count == 1)
    #expect(marked.first?.text.isEmpty == false)
  }

  @Test func aDifferenceThatARowShowsGivesNoFallbackRow() {
    var new = permissions
    new.sessionServer = false
    new.server = "https://other.example.com/mcp"

    let changes = new.changes(from: permissions)

    #expect(markedSections(changes) == ["server"])
    expectOnlyRows(changes, of: new, from: permissions)
  }

  // MARK: Offers

  private static let sha256 = String(repeating: "0123abcd", count: 8)

  private func manifest(tool: String = "list_tickets") throws -> ExtensionManifest {
    let json = SampleExtension.json([
      "version": "1.2.0",
      "list": ["tool": .string(tool), "rows": "$.tickets", "views": [["id": "open", "title": "Open"]]],
    ])
    return try ExtensionManifest(text: json.text)
  }

  private func origin(
    repo: String = SampleExtension.repo, path: String = "tickets.json", commit: Character = "a",
    sha256: String = sha256, publisher: String = "Acme"
  ) throws -> ExtensionOrigin {
    ExtensionOrigin(
      marketplace: SampleExtension.marketplace, publisher: publisher,
      pin: try ExtensionPin(repo: repo, path: path, commit: String(repeating: commit, count: 40), sha256: sha256))
  }

  /// The offer of `manifest()` from `source`, over an installed extension with the set of `installed`, the approval
  /// `approved`, and the origin `installedFrom`.
  private func offer(
    from source: ExtensionOrigin?, over installed: ExtensionPermissions?, approved: String?,
    installedFrom: ExtensionOrigin?
  ) throws -> ExtensionOffer {
    ExtensionOffer(
      manifest: try manifest(), source: source, sha256: Self.sha256,
      installed: installed.map { _ in InstalledExtension(approved: approved, source: installedFrom) },
      installedPermissions: installed)
  }

  /// An offer over an installed extension whose set is approved.
  private func update(
    from source: ExtensionOrigin?, over installed: ExtensionPermissions, installedFrom: ExtensionOrigin?
  ) throws -> ExtensionOffer {
    try offer(from: source, over: installed, approved: installed.hash, installedFrom: installedFrom)
  }

  @Test func anOfferSaysWhatItInstalls() throws {
    let manifest = try manifest()
    let source = try origin()

    let offer = try offer(from: source, over: nil, approved: nil, installedFrom: nil)

    #expect(offer.id == "acme.tickets")
    #expect(offer.name == "Tickets")
    #expect(offer.version == "1.2.0")
    #expect(offer.description == "Open tickets.")
    #expect(offer.source == source)
    #expect(offer.sha256 == Self.sha256)
    #expect(offer.permissions == manifest.permissions)
    #expect(offer.replaces == nil)
    #expect(offer.approvedPermissions == nil)
  }

  @Test func anExtensionThatIsNotInstalledNeedsAReview() throws {
    #expect(try offer(from: origin(), over: nil, approved: nil, installedFrom: nil).needsReview)
  }

  @Test func theSameApprovedSetFromTheSameSourceNeedsNoReview() throws {
    let set = try manifest().permissions

    let offer = try update(from: origin(), over: set, installedFrom: origin())

    #expect(!offer.needsReview)
    #expect(offer.approvedPermissions == set)
  }

  @Test func aNewVersionWithTheSameSetNeedsNoReview() throws {
    let old = try origin(path: "old/tickets.json", commit: "b", sha256: String(repeating: "b", count: 64))

    #expect(try !update(from: origin(), over: manifest().permissions, installedFrom: old).needsReview)
  }

  @Test func anotherSetNeedsAReviewAndShowsTheApprovedOne() throws {
    let old = try manifest(tool: "find_tickets").permissions

    let offer = try update(from: origin(), over: old, installedFrom: origin())

    #expect(offer.needsReview)
    #expect(offer.approvedPermissions == old)
  }

  @Test func aSetThatOnlyTheHashTellsApartNeedsAReview() throws {
    let old = try manifest(tool: "caf\u{E9}").permissions
    let new = try manifest(tool: "cafe\u{301}")
    try #require(old == new.permissions)

    let offer = ExtensionOffer(
      manifest: new, source: try origin(), sha256: Self.sha256,
      installed: InstalledExtension(approved: old.hash, source: try origin()), installedPermissions: old)

    #expect(offer.needsReview)
  }

  @Test func anotherRepositoryNeedsAReview() throws {
    let old = try origin(repo: "example/switchboard-extensions")

    #expect(try update(from: origin(), over: manifest().permissions, installedFrom: old).needsReview)
  }

  @Test func anotherPublisherNeedsAReview() throws {
    let old = try origin(publisher: "Example")

    #expect(try update(from: origin(), over: manifest().permissions, installedFrom: old).needsReview)
  }

  /// A nil approval and one of another set both leave the installed set without the user's approval.
  @Test(arguments: [nil, String(repeating: "0", count: 64)])
  func aSetThatTheUserDidNotApproveNeedsAReviewAndIsNotShownAsApproved(_ approved: String?) throws {
    let offer = try offer(
      from: origin(), over: manifest().permissions, approved: approved, installedFrom: origin())

    #expect(offer.needsReview)
    #expect(offer.approvedPermissions == nil)
  }

  @Test func aMarketplaceOverALocalFileNeedsAReview() throws {
    #expect(try update(from: origin(), over: manifest().permissions, installedFrom: nil).needsReview)
  }

  @Test(arguments: [true, false])
  func aLocalFileAlwaysNeedsAReview(_ installedFromAMarketplace: Bool) throws {
    let old = installedFromAMarketplace ? try origin() : nil

    let offer = try update(from: nil, over: manifest().permissions, installedFrom: old)

    #expect(offer.needsReview)
    #expect(offer.source == nil)
  }

  /// A client reads the offer from JSON. What it replaces must not turn from a local file into nothing.
  @Test func anOfferStaysTheSameThroughJSON() throws {
    let set = try manifest().permissions
    let offers = [
      try offer(from: origin(), over: nil, approved: nil, installedFrom: nil),
      try update(from: nil, over: set, installedFrom: origin()),
      try update(from: origin(), over: set, installedFrom: nil),
    ]

    for offer in offers { #expect(try JSONCoding.convert(offer, to: ExtensionOffer.self) == offer) }
    #expect(offers.map { $0.replaces != nil } == [false, true, true])
    #expect(offers.map { $0.replaces?.source != nil } == [false, true, false])
  }

  /// The clients send the hash of the set that they decoded. sbd would refuse each install of a set whose hash changes on
  /// the way.
  @Test func theHashOfASetStaysTheSameThroughJSON() throws {
    let values: JSON = [
      "zero": .number(-0.0), "third": .number(1.0 / 3), "large": .number(1e300), "limit": 9_007_199_254_740_992,
      "composed": "caf\u{E9}", "decomposed": "cafe\u{301}", "quoted": "a/b \\ \"c\"",
    ]
    let json = SampleExtension.json([
      "actions": [["id": "close", "title": "Close", "tool": "close_ticket", "args": ["values": values]]]
    ])
    let data = Data(json.text.utf8)

    let offer = ExtensionOffer(
      manifest: try ExtensionManifest(text: json.text), source: nil, sha256: sha256Hex(data), installed: nil,
      installedPermissions: nil)
    let decoded = try JSONCoding.convert(offer, to: ExtensionOffer.self)

    #expect(decoded.permissions.hash == offer.permissions.hash)
  }

  // MARK: The origin

  private func originRows(to new: ExtensionOrigin?, from old: ExtensionOffer.Replaced?) -> [String] {
    ExtensionOrigin.changes(to: new, from: old).map { "\($0.mark.sign) \($0.section): \($0.text)" }
  }

  @Test func anOriginMarksOnlyWhatChanges() throws {
    let new = try origin(commit: "b", publisher: "Umbrella")

    let first = try originRows(to: origin(), from: nil)
    let update = try originRows(to: new, from: .init(source: origin()))

    let a = String(repeating: "a", count: 40)
    #expect(
      first == [
        "  publisher: Acme", "  marketplace: \(SampleExtension.marketplace.text)",
        "  repository: \(SampleExtension.repo)", "  path: tickets.json", "  commit: \(a)",
      ])
    #expect(
      update == ["- publisher: Acme", "+ publisher: Umbrella"] + first[1...3]
        + ["- commit: \(a)", "+ commit: \(new.pin.commit)"])
  }

  @Test func aLocalFileIsARowOfItsOwn() throws {
    let toLocal = try originRows(to: nil, from: .init(source: origin()))
    let fromLocal = try originRows(to: origin(), from: .init(source: nil))

    #expect(originRows(to: nil, from: nil) == ["  comes from: Local file"])
    #expect(originRows(to: nil, from: .init(source: nil)) == ["  comes from: Local file"])
    #expect(toLocal.first == "+ comes from: Local file" && toLocal.dropFirst().allSatisfy { $0.hasPrefix("- ") })
    #expect(fromLocal.last == "- comes from: Local file" && fromLocal.dropLast().allSatisfy { $0.hasPrefix("+ ") })
    #expect(toLocal.count == 6 && fromLocal.count == 6)
  }
}
