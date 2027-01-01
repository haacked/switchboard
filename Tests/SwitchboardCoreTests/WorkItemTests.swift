import Foundation
import Testing

@testable import SwitchboardCore

private func workItem(
  id: String = "SEC-12", title: String = "Rotate the key", url: String? = "https://example.com/SEC-12",
  caption: [String] = [], badges: [WorkItem.Badge] = [], status: String? = nil, section: String? = nil,
  repo: String? = "acme/ledger"
) -> WorkItem {
  WorkItem(
    source: "fixture", id: id, title: title, url: url, caption: caption, badges: badges, status: status,
    section: section, rank: nil, repo: repo, createdAt: nil, updatedAt: nil, session: nil)
}

/// An item that sets every property.
private let fullItem = WorkItem(
  source: "fixture", id: "SEC-12", title: "Rotate the key", url: "https://example.com/SEC-12",
  caption: ["acme/ledger", "Infra"], badges: [WorkItem.Badge(text: "High", tone: .critical)], status: "open",
  section: "Open", rank: 1, repo: "acme/ledger", createdAt: "2026-12-01T10:00:00Z",
  updatedAt: "2026-12-02T10:00:00Z", session: "swb_abc12")

private let fullItemJSON: JSON = [
  "source": "fixture", "id": "SEC-12", "title": "Rotate the key", "url": "https://example.com/SEC-12",
  "caption": ["acme/ledger", "Infra"], "badges": [["text": "High", "tone": "critical"]], "status": "open",
  "section": "Open", "rank": 1, "repo": "acme/ledger", "createdAt": "2026-12-01T10:00:00Z",
  "updatedAt": "2026-12-02T10:00:00Z", "session": "swb_abc12",
]

/// A NUL, a terminal escape, a bell, a DEL, and the one-byte CSI, each of which is a control character.
private let controls = "\u{0}\u{1B}[31m\u{7}\u{7F}\u{9B}"

/// Whether the text has a control character other than a newline or a tab.
private func hasControls(_ text: String) -> Bool {
  text.unicodeScalars.contains { $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t" }
}

/// Every string in the value, at any depth. The keys are left out.
private func allStrings(_ value: JSON) -> [String] {
  switch value {
  case .string(let s): [s]
  case .array(let a): a.flatMap(allStrings)
  case .object(let o): o.values.flatMap(allStrings)
  case .null, .bool, .number: []
  }
}

/// The JSON of each type that `sb items --json` prints and that a host reads.
@Suite struct WorkItemTests {
  // MARK: JSON

  @Test func anItemEncodesUnderItsPropertyNames() throws {
    #expect(try JSON(encoding: fullItem) == fullItemJSON)
  }

  @Test func anItemDecodesFromItsJSON() throws {
    #expect(try JSONCoding.convert(fullItemJSON, to: WorkItem.self) == fullItem)
  }

  @Test(arguments: ["neutral", "info", "warning", "critical", "good"])
  func aBadgeReadsAndWritesItsTone(_ tone: String) throws {
    let json: JSON = ["text": "High", "tone": .string(tone)]

    let badge = try JSONCoding.convert(json, to: WorkItem.Badge.self)

    #expect(try JSON(encoding: badge) == json)
  }

  @Test func aDetailRoundTrips() throws {
    let detail = WorkItemDetail(
      item: fullItem, fields: [WorkItemDetail.Field(label: "Team", value: "Infra")], body: "The key leaked.",
      holder: WorkItemHolder(name: "Ana", since: "2026-12-01T10:00:00Z", isYou: false))
    let json: JSON = [
      "item": fullItemJSON, "fields": [["label": "Team", "value": "Infra"]], "body": "The key leaked.",
      "holder": ["name": "Ana", "since": "2026-12-01T10:00:00Z", "isYou": false],
    ]

    #expect(try JSON(encoding: detail) == json)
    #expect(try JSONCoding.convert(json, to: WorkItemDetail.self) == detail)
  }

  @Test func aListRoundTripsAndNamesItsCut() throws {
    let list = WorkItemList(
      source: "fixture", view: "open", items: [fullItem], polledAt: 1_800_000_000_000, error: "the read failed",
      total: 1_001, truncated: true)

    let json = try JSON(encoding: list)

    #expect(
      json == [
        "source": "fixture", "view": "open", "items": [fullItemJSON], "polledAt": 1_800_000_000_000,
        "error": "the read failed", "total": 1_001, "truncated": true,
      ])
    #expect(try JSONCoding.convert(json, to: WorkItemList.self) == list)
  }

  @Test func aDescriptorRoundTrips() throws {
    let descriptor = SourceDescriptor(
      id: "fixture", title: "Fixture", symbol: "tray", kind: .builtIn,
      views: [SourceDescriptor.View(id: "open", title: "Open")],
      actions: [SourceDescriptor.Action(id: "snooze", title: "Snooze", confirm: "Snooze this item?")], state: .ready,
      count: 3, runsCode: false)

    let json = try JSON(encoding: descriptor)

    #expect(json["views"] == [["id": "open", "title": "Open"]])
    #expect(json["actions"] == [["id": "snooze", "title": "Snooze", "confirm": "Snooze this item?"]])
    #expect(json["runsCode"] == false)
    #expect(try JSONCoding.convert(json, to: SourceDescriptor.self) == descriptor)
  }

  /// The app reads this JSON, so a changed key would show every source with no state.
  @Test func theReadyStateIsAnObjectWithItsKind() throws {
    #expect(try JSON(encoding: SourceDescriptor.State.ready) == ["kind": "ready"])
    #expect(try JSONCoding.convert(["kind": "ready"] as JSON, to: SourceDescriptor.State.self) == .ready)
  }

  @Test func theFailedStateHoldsItsMessage() throws {
    let json: JSON = ["kind": "failed", "message": "extensions.fixture isn't valid JSON"]

    #expect(try JSON(encoding: SourceDescriptor.State.failed("extensions.fixture isn't valid JSON")) == json)
    #expect(
      try JSONCoding.convert(json, to: SourceDescriptor.State.self) == .failed("extensions.fixture isn't valid JSON"))
  }

  @Test func aStartThatAHolderStoppedHasNoSession() throws {
    let start = ItemStart(started: nil, heldBy: WorkItemHolder(name: "Ana", since: nil, isYou: false))

    let read = try JSONCoding.convert(start, to: ItemStart.self)

    #expect(read.started == nil)
    #expect(read.heldBy == WorkItemHolder(name: "Ana", since: nil, isYou: false))
  }

  // MARK: Cleaning

  @Test func aCleanItemLosesOnlyItsSession() {
    var expected = fullItem
    expected.session = nil

    #expect(WorkItems.cleaned(fullItem) == expected)
  }

  @Test(arguments: [
    Named("empty", ""), Named("over 200 characters", String(repeating: "a", count: 201)),
    Named("a newline", "SEC\n12"), Named("a NUL", "SEC\u{0}12"), Named("an escape", "SEC\u{1B}[31m12"),
    Named("a DEL", "SEC-12\u{7F}"), Named("the one-byte CSI", "SEC\u{9B}12"),
    Named("a zero-width space", "SEC\u{200B}12"), Named("a right-to-left override", "SEC\u{202E}12"),
    Named("a line separator", "SEC\u{2028}12"), Named("a leading space", " SEC-12"),
    Named("a trailing space", "SEC-12 "), Named("a Kelvin sign, which composes to K", "\u{212A}-1"),
    Named("a letter and a combining accent", "e\u{301}-1"),
  ])
  func anIdThatCanNotNameAnItemIsRefused(_ id: Named<String>) {
    let item = workItem(id: id.value)

    #expect(WorkItems.cleaned(item) == nil)
    #expect(WorkItems.cleaned(WorkItemDetail(item: item, fields: [], body: nil, holder: nil)) == nil)
  }

  /// The id is the tracker's own text, so cleaning never changes one that it keeps.
  @Test(arguments: [
    "SEC-12", "123", "acme/ledger#7", "日本語", "\u{E9}-1", "--old", String(repeating: "a", count: 200),
  ])
  func anIdThatNamesAnItemStaysAsWritten(_ id: String) throws {
    #expect(try #require(WorkItems.cleaned(workItem(id: id))).id == id)
  }

  /// Swift compares strings by their composed forms, and the id decides which session works on an item. Two ids
  /// that sbd keeps are therefore equal only when their scalars are.
  @Test(arguments: [("K-1", "\u{212A}-1"), ("\u{E9}-1", "e\u{301}-1"), ("\u{C5}", "\u{212B}")])
  func ofTwoSpellingsThatSwiftComparesAsEqualOnlyTheComposedOneIsAnId(_ composed: String, _ other: String) {
    #expect(composed == other)
    #expect(WorkItems.validId(composed))
    #expect(!WorkItems.validId(other))
  }

  @Test(arguments: [
    "http://example.com/SEC-12", "javascript:alert(1)", "file:///etc/passwd", "data:text/html,x",
    "https://user@example.com/SEC-12", "https://user:pw@example.com/SEC-12", "https://example.com/\"onload=",
    "https://example.com/'x", "https://example.com/<b>", "https://example.com/a b", "https://example.com/{body}",
    "https://example.com/é", "https://exämple.com/", "https://", "https:///SEC-12", "example.com/SEC-12", "",
    "https://example.com/\u{1B}[31m", "https://example.com/\nSEC-12",
  ])
  func aURLThatIsNotPlainHTTPSIsDroppedAndTheItemStays(_ url: String) throws {
    let cleaned = try #require(WorkItems.cleaned(workItem(url: url)))

    #expect(cleaned.url == nil)
    #expect(cleaned.id == "SEC-12")
  }

  @Test(arguments: ["https://example.com/SEC-12", "https://example.com/items?id=12&view=open#top"])
  func aPlainHTTPSURLStays(_ url: String) throws {
    #expect(try #require(WorkItems.cleaned(workItem(url: url))).url == url)
  }

  /// A start adds the item's URL to its session's links, so the item keeps only a URL that `addLink` takes.
  @Test(arguments: [
    (20, true), (1_999, true), (2_000, true), (2_001, false), (2_048, false), (2_049, false),
  ])
  func aURLStaysOnlyWhenASessionTakesItAsALink(_ length: Int, _ stays: Bool) throws {
    let url = "https://example.com/" + String(repeating: "a", count: length - 20)
    var session = Session(id: "w1", name: "w1", cwd: "/srv/repo", claudeSessionId: "u-w1", created: 5)

    let kept = try #require(WorkItems.cleaned(workItem(url: url))).url

    #expect(kept == (stays ? url : nil))
    if let kept {
      _ = try session.addLink(url: kept, title: "Fixture", by: .you, found: [], now: 5)
      #expect(session.addedLinks?.map(\.url) == [url])
    }
  }

  /// sbd's JSON holds a number as a Double, so a rank beyond 2^53 would reach a client as another number, or as
  /// one that no Int holds.
  @Test(arguments: [
    (0, true), (1, true), (-7, true), (9_007_199_254_740_991, true), (-9_007_199_254_740_991, true),
    (9_007_199_254_740_992, false), (-9_007_199_254_740_992, false), (Int.max, false), (Int.min, false),
  ])
  func aRankStaysOnlyWhenJSONHoldsItExactly(_ rank: Int, _ stays: Bool) throws {
    var item = workItem()
    item.rank = rank

    let cleaned = try #require(WorkItems.cleaned(item))

    #expect(cleaned.rank == (stays ? rank : nil))
    let list = WorkItemList(source: "fixture", view: "open", items: [cleaned])
    #expect(try JSONCoding.convert(try JSON(encoding: list), to: WorkItemList.self) == list)
  }

  // MARK: Cleaning a descriptor

  private static let rawDescriptor = SourceDescriptor(
    id: "fixture", title: "Fix\u{0}ture", symbol: "tr\u{1B}[31may", kind: .extension,
    views: [
      .init(id: "x\u{0}y", title: "Hidden"), .init(id: "open", title: "O\u{1B}[31mpen\u{7}"),
      .init(id: "", title: "Empty"), .init(id: "\u{212A}", title: "Kelvin"),
    ],
    actions: [
      .init(id: "sn\u{0}ooze", title: "Hidden"), .init(id: "snooze", title: "Sn\u{0}ooze", confirm: "A\u{0}B\nC"),
      .init(id: "close", title: "Close"),
    ], state: .failed("no\u{1B}[31m file"), count: 2,
    signIn: SignInProgress(signedIn: false, waiting: true, error: "re\u{1B}[31mfu\u{0}sed\nby the server"))

  @Test func aCleanDescriptorKeepsOnlyTheViewsAndActionsWhoseIdCanNameThem() {
    let cleaned = WorkItems.cleaned(Self.rawDescriptor)

    #expect(cleaned.views == [.init(id: "open", title: "Open")])
    #expect(
      cleaned.actions == [.init(id: "snooze", title: "Snooze", confirm: "AB C"), .init(id: "close", title: "Close")])
    #expect(cleaned.title == "Fixture")
    #expect(cleaned.symbol == "tray")
    #expect(cleaned.state == .failed("no file"))
    #expect(cleaned.signIn == SignInProgress(signedIn: false, waiting: true, error: "refused by the server"))
    #expect(cleaned.id == "fixture" && cleaned.count == 2 && cleaned.kind == .extension)
  }

  @Test func controlCharactersLeaveEveryTextOfADescriptor() throws {
    let strings = allStrings(try JSON(encoding: WorkItems.cleaned(Self.rawDescriptor)))

    #expect(!strings.contains(where: hasControls), "\(strings)")
  }

  @Test func aLongSignInErrorIsCutAndNoSignInStaysNone() {
    var descriptor = SourceDescriptor(id: "fixture", title: "Fixture", symbol: "tray", kind: .extension, views: [])
    #expect(WorkItems.cleaned(descriptor).signIn == nil)

    descriptor.signIn = SignInProgress(signedIn: true, waiting: false, error: String(repeating: "a", count: 501))
    let signIn = WorkItems.cleaned(descriptor).signIn

    #expect(signIn?.error?.count == 500 && signIn?.error?.hasSuffix("…") == true)
    #expect(signIn?.signedIn == true && signIn?.waiting == false)
  }

  @Test func aCleanDescriptorStaysAsItIs() {
    let descriptor = SourceDescriptor(
      id: "fixture", title: "Fixture", symbol: "list.bullet", kind: .extension,
      views: [.init(id: "open", title: "Open"), .init(id: "mine", title: "Mine")],
      actions: [.init(id: "snooze", title: "Snooze", confirm: "Snooze this item?")], state: .ready, count: 3,
      signIn: SignInProgress(signedIn: false, waiting: false, error: "the user refused"), sessionMcp: true)

    #expect(WorkItems.cleaned(descriptor) == descriptor)
  }

  @Test(arguments: ["../x", "a/b/c", "acme", "", "acme/", "/ledger", "acme/led ger", "acme/ledger\n", "acme/{body}"])
  func aRepoThatIsNotOwnerAndNameIsDroppedAndTheItemStays(_ repo: String) throws {
    let cleaned = try #require(WorkItems.cleaned(workItem(repo: repo)))

    #expect(cleaned.repo == nil)
    #expect(cleaned.id == "SEC-12")
  }

  @Test func aLongTitleIsCutWithAnEllipsis() throws {
    let title = String(repeating: "a", count: 501)

    let cut = try #require(WorkItems.cleaned(workItem(title: title))).title

    #expect(cut.hasSuffix("…"))
    #expect(cut.count == 500)
    #expect(cut.dropLast().allSatisfy { $0 == "a" })
  }

  @Test func aTitleOf500CharactersStays() throws {
    let title = String(repeating: "a", count: 500)

    #expect(try #require(WorkItems.cleaned(workItem(title: title))).title == title)
  }

  @Test func aLongStatusIsCutTo200Characters() throws {
    let status = String(repeating: "a", count: 201)

    #expect(try #require(WorkItems.cleaned(workItem(status: status))).status?.unicodeScalars.count == 200)
  }

  /// One `Character` holds any number of combining marks.
  @Test func theLimitCountsUnicodeScalars() throws {
    let title = "a" + String(repeating: "\u{301}", count: 501)

    #expect(try #require(WorkItems.cleaned(workItem(title: title))).title.unicodeScalars.count == 500)
  }

  @Test func controlCharactersLeaveEveryTextOfAnItem() throws {
    let text = "Ro\(controls)tate"
    var item = workItem(
      title: text, caption: [text], badges: [WorkItem.Badge(text: text, tone: .info)], status: text, section: text)
    item.createdAt = text
    item.updatedAt = text

    let cleaned = try #require(WorkItems.cleaned(item))

    let texts = allStrings(try JSON(encoding: cleaned))
    #expect(texts.filter(hasControls) == [])
    let kepts: [String?] = [
      cleaned.title, cleaned.caption.first, cleaned.badges.first?.text, cleaned.status, cleaned.section,
      cleaned.createdAt, cleaned.updatedAt,
    ]
    for kept in kepts {
      #expect(kept?.hasPrefix("Ro") == true && kept?.hasSuffix("tate") == true, "\(String(describing: kept))")
    }
  }

  @Test func controlCharactersLeaveEveryTextOfADetail() throws {
    let text = "Ro\(controls)tate"
    let detail = WorkItemDetail(
      item: workItem(title: text), fields: [WorkItemDetail.Field(label: text, value: text)], body: text,
      holder: WorkItemHolder(name: text, since: text, isYou: false))

    let cleaned = try #require(WorkItems.cleaned(detail))

    #expect(allStrings(try JSON(encoding: cleaned)).filter(hasControls) == [])
    #expect(cleaned.fields.count == 1)
    #expect(cleaned.body?.hasPrefix("Ro") == true)
    #expect(cleaned.holder?.name.hasPrefix("Ro") == true)
  }

  @Test(arguments: ["0a1b2c3d-0000-4000-8000-abcdef012345", nil])
  func aCleanedHolderKeepsItsClaim(_ claim: String?) throws {
    let holder = WorkItemHolder(name: "Ana", since: "2026-12-01T10:00:00Z", isYou: true, claimId: claim)

    #expect(WorkItems.cleaned(WorkItemDetail(item: workItem(), holder: holder))?.holder == holder)
  }

  /// Without the field, a takeover would read the holder as another person.
  @Test func aCleanedHolderKeepsThatSbdCannotTellWhetherItIsYou() throws {
    let holder = WorkItemHolder(name: "Ana", youNeeds: "Your account")

    #expect(WorkItems.cleaned(WorkItemDetail(item: workItem(), holder: holder))?.holder == holder)
  }

  @Test(arguments: ["", " c-1", "c\n1", "c\u{200B}1", String(repeating: "c", count: 201)])
  func aCleanedHolderDropsAClaimThatIsNoValidId(_ claim: String) throws {
    let holder = WorkItemHolder(name: "Ana", claimId: claim)

    #expect(
      WorkItems.cleaned(WorkItemDetail(item: workItem(), holder: holder))?.holder
        == WorkItemHolder(name: "Ana", claimIsUnusable: claim.isEmpty ? nil : true))
  }

  @Test func aCleanedHolderKeepsThatItsClaimIsUnusable() throws {
    let holder = WorkItemHolder(name: "Ana", claimIsUnusable: true)

    #expect(WorkItems.cleaned(WorkItemDetail(item: workItem(), holder: holder))?.holder == holder)
  }

  @Test func theJSONOfAHolderSaysUnknownOnlyWhenSbdCannotTell() throws {
    #expect(try JSON(encoding: WorkItemHolder(name: "Ana")) == ["name": "Ana", "isYou": false])
    #expect(
      try JSON(encoding: WorkItemHolder(name: "Ana", youNeeds: "Your account"))
        == ["name": "Ana", "isYou": false, "youNeeds": "Your account"])
  }

  /// The body is Markdown, whose line breaks carry meaning.
  @Test func theBodyKeepsItsLineBreaks() throws {
    let detail = WorkItemDetail(item: workItem(), fields: [], body: "# Steps\n\n- one\n- two", holder: nil)

    #expect(try #require(WorkItems.cleaned(detail)).body == "# Steps\n\n- one\n- two")
  }

  @Test(arguments: ["\r\n", "\r", "\u{B}", "\u{85}", "\u{2028}"])
  func everyLineBreakInTheBodyBecomesANewline(_ lineBreak: String) throws {
    let body = ["Steps:", "", "1. Open", ""].joined(separator: lineBreak)
    let detail = WorkItemDetail(item: workItem(), fields: [], body: body, holder: nil)

    #expect(try #require(WorkItems.cleaned(detail)).body == "Steps:\n\n1. Open\n")
  }

  @Test func aDetailsItemIsCleanedToo() throws {
    let detail = WorkItemDetail(
      item: workItem(url: "javascript:alert(1)", repo: "../x"), fields: [], body: nil, holder: nil)

    let cleaned = try #require(WorkItems.cleaned(detail))

    #expect(cleaned.item.url == nil)
    #expect(cleaned.item.repo == nil)
  }

  @Test func aListHoldsAtMost1000Items() {
    #expect(WorkItems.maxItems == 1_000)
  }
}

/// The item on a stored session, a summary, and a `new` request.
@Suite struct WorkItemRefStorageTests {
  private let ref = WorkItemRef(
    source: "fixture", id: "SEC-12", title: "Rotate the key", url: "https://example.com/SEC-12")
  private let refJSON: JSON = [
    "source": "fixture", "id": "SEC-12", "title": "Rotate the key", "url": "https://example.com/SEC-12",
  ]

  private func stored() -> Session {
    Session(id: "s1", name: "one", cwd: "/tmp", claudeSessionId: "c1", created: 5)
  }

  private func summary() -> SessionSummary {
    SessionSummary(
      id: "s1", name: "one", cwd: "/tmp", repo: nil, branch: nil, claudeSessionId: "c1", state: .needsYou,
      reason: "", since: 0, lastActivity: 0, live: false, claudePid: nil, attached: false, lastReply: nil, waits: [],
      notes: [])
  }

  /// An older sbd stored its sessions without the key.
  @Test func aSessionStoredWithoutAnItemDecodesToNil() throws {
    let json = try JSON(encoding: stored())
    try #require(json["item"] == nil)

    #expect(try JSONCoding.convert(json, to: Session.self).item == nil)
  }

  @Test func aSummaryWithoutAnItemDecodesToNil() throws {
    let json = try JSON(encoding: summary())
    try #require(json["item"] == nil)

    #expect(try JSONCoding.convert(json, to: SessionSummary.self).item == nil)
  }

  @Test func aSessionStoresItsItemAsAPlainObject() throws {
    var session = stored()
    session.item = Box(ref)

    let json = try JSON(encoding: session)

    #expect(json["item"] == refJSON)
    #expect(try JSONCoding.convert(json, to: Session.self).item?.value == ref)
  }

  @Test func aSummaryCarriesItsItemAsAPlainObject() throws {
    var s = summary()
    s.item = Box(ref)

    let json = try JSON(encoding: s)

    #expect(json["item"] == refJSON)
    #expect(try JSONCoding.convert(json, to: SessionSummary.self).item?.value == ref)
  }

  @Test func anItemWithoutAURLRoundTrips() throws {
    var session = stored()
    session.item = Box(WorkItemRef(source: "fixture", id: "SEC-12", title: "Rotate the key", url: nil))

    let read = try JSONCoding.convert(session, to: Session.self)

    #expect(read.item == session.item)
    #expect(read.item?.value.url == nil)
  }

  @Test func aNewSessionWithoutAnItemHasNone() throws {
    #expect(try JSONCoding.convert(["path": "/tmp"] as JSON, to: NewSession.self).item == nil)
  }
}
