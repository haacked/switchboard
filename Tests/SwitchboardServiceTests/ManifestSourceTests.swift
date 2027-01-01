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

// MARK: - Settings with a default

/// What an approved source makes of its settings without a request to its server.
@Suite struct ManifestSourceDefaultTests {
  private static func setting(_ key: String, optional: Bool = false, default value: String? = nil) -> JSON {
    var setting: [String: JSON] = [
      "key": .string(key), "label": .string(key), "type": "string", "optional": .bool(optional),
    ]
    setting["default"] = value.map(JSON.string)
    return .object(setting)
  }

  private static func source(
    _ settings: [JSON], _ values: [String: String] = [:], _ changes: [String: JSON] = [:]
  ) throws -> ManifestSource {
    try approvedSource(changes.merging(["settings": .array(settings)]) { $1 }, values)
  }

  @Test func aRequiredSettingWithADefaultNeedsNoValue() throws {
    let with = try Self.source([Self.setting("team", default: "infra")])
    let without = try Self.source([Self.setting("team", default: "infra"), Self.setting("region")])

    #expect(with.descriptor.state == .ready)
    #expect(with.refusal == nil)
    #expect(without.descriptor.state == .needsSettings, "the other setting still has no value")
  }

  @Test(arguments: [(nil, ["all"]), ("north", ["all", "near"])] as [(String?, [String])])
  func aViewShowsWhenTheSettingThatItNeedsHasADefault(_ value: String?, _ views: [String]) throws {
    let list: JSON = [
      "tool": "list_tickets", "rows": "$.tickets",
      "views": [
        ["id": "all", "title": "All"],
        ["id": "near", "title": "Near", "args": ["region": "{setting.region}"], "needs": ["region"]],
      ],
    ]

    let source = try Self.source([Self.setting("region", optional: true, default: value)], [:], ["list": list])

    #expect(source.descriptor.views.map(\.id) == views)
  }

  /// `{item.id}` shows that sbd expands no value a second time.
  @Test(arguments: [([:], "{item.id}"), (["team": "ops"], "ops")] as [([String: String], String)])
  func aLinkStoresTheDefaultOrTheUsersValue(_ values: [String: String], _ team: String) throws {
    let link: JSON = ["endMerged": [["tool": "close_ticket", "args": ["team": "{setting.team}"]]]]
    let source = try Self.source([Self.setting("team", default: "{item.id}")], values, ["link": link])
    let item = WorkItem(source: source.id, id: "T-1", title: "Rotate the key")

    let made = try source.newLink(for: item, source.startPlan(item, branchPrefix: "robin/"), takeover: nil)

    #expect(try #require(made).values?["setting.team"] == team)
  }

  @Test(arguments: [([:], "infra"), (["team": "ops"], "ops")] as [([String: String], String)])
  func aPromptGetsTheDefaultOrTheUsersValue(_ values: [String: String], _ team: String) throws {
    let source = try Self.source(
      [Self.setting("team", default: "infra")], values, ["start": ["prompt": "Ask {setting.team}."]])
    let item = WorkItem(source: source.id, id: "T-1", title: "Rotate the key")

    let plan = source.startPlan(item, branchPrefix: "robin/")

    let preset = try #require(plan.preset)
    let prompt = WorkItems.prompt(WorkItemDetail(item: item), preset: preset, extra: plan.promptValues)
    #expect(prompt.contains("Ask \(team)."), "\(prompt)")
  }
}

// MARK: - The claim in a takeover's calls

@Suite struct ManifestSourceClaimTests {
  private func source() throws -> ManifestSource {
    try approvedSource([
      "detail": ["tool": "read_ticket", "holder": ["name": "$.owner", "claim": "$.claim.id"]],
      "link": [
        "start": [["tool": "take_ticket"]],
        "takeover": [["tool": "ask_owner"], ["tool": "take_over_ticket", "args": ["claim": "{holder.claim}"]]],
      ],
    ])
  }

  private func item(of source: ManifestSource) -> WorkItem {
    WorkItem(source: source.id, id: "T-1", title: "Rotate the key")
  }

  /// sbd makes the record before it sends the first call, and only the second call names the claim.
  @Test func aTakeoverFromAHolderWithoutAClaimGetsNoLink() throws {
    let source = try source()
    let item = item(of: source)
    let plan = source.startPlan(item, branchPrefix: "robin/")

    let error = #expect(throws: APIError.self) {
      _ = try source.newLink(for: item, plan, takeover: WorkItemHolder(name: "Ana Reed"))
    }

    #expect(error?.description.contains("{holder.claim}") == true, "\(error?.description ?? "a link")")
    #expect(try source.newLink(for: item, plan, takeover: WorkItemHolder(name: "Ana", claimId: "C-1")) != nil)
  }

  /// An item that no one holds has no claim, and a start of it doesn't run the calls that name one.
  @Test func anItemWithoutAClaimStillGetsALink() throws {
    let source = try source()
    let item = item(of: source)

    #expect(try source.newLink(for: item, source.startPlan(item, branchPrefix: "robin/"), takeover: nil) != nil)
  }
}

// MARK: - A guarded link

@Suite struct ManifestSourceGuardedTests {
  /// The keys of a manifest whose link is guarded, isn't, or says nothing about it.
  private static func tickets(guarded: Bool?) -> [String: JSON] {
    var link: [String: JSON] = [
      "start": [["tool": "take_ticket"]], "startToken": "$.claim.id",
      "endWithoutPullRequest": [["tool": "drop_ticket", "args": ["claim": "{link.token}"]]],
      "endWithPullRequest": [["tool": "drop_ticket", "args": ["claim": "{link.token}"]]],
    ]
    link["guarded"] = guarded.map(JSON.bool)
    let holder: JSON = [
      "name": "$.owner", "claim": "$.claim.id", "you": ["value": "$.claim.person", "equals": "{setting.me}"],
      "ours": [["path": "$.claim.agent", "equals": "Switchboard"]],
    ]
    return [
      "detail": ["tool": "read_ticket", "holder": holder], "link": .object(link),
      "settings": [["key": "me", "label": "Me", "type": "string", "optional": true]],
    ]
  }

  private static let item = WorkItem(source: SampleExtension.id, id: "T-1", title: "Rotate the key")

  /// An update of the manifest can change `guarded` after the start, so the record holds it.
  @Test(arguments: [(nil, nil), (false, nil), (true, true)] as [(Bool?, JSON?)])
  func aLinkStoresWhetherTheManifestGuardsIt(_ guarded: Bool?, _ stored: JSON?) throws {
    let source = try approvedSource(Self.tickets(guarded: guarded))

    let made = try #require(
      try source.newLink(for: Self.item, source.startPlan(Self.item, branchPrefix: "robin/"), takeover: nil))

    #expect(try JSON(encoding: made)["guarded"] == stored)
  }

  /// The manifest that a start's first call meets, by what its link says about `guarded`.
  enum Now: String, CaseIterable, Sendable {
    case guarded, notGuarded, withoutALink

    var changes: [String: JSON] {
      switch self {
      case .guarded: ManifestSourceGuardedTests.tickets(guarded: true)
      case .notGuarded: ManifestSourceGuardedTests.tickets(guarded: false)
      case .withoutALink: [:]
      }
    }
  }

  /// A start can wait for a host after it made the link, and an update can land meanwhile. sbd ends the link as its
  /// record says, so the first call has to come from a manifest that guards it the same way. Port 1 refuses the call of
  /// a start that goes on.
  @Test(arguments: [true, false], Now.allCases)
  func theFirstCallOfAStartNeedsAManifestThatGuardsAsTheRecordSays(_ isGuarded: Bool, _ now: Now) throws {
    let made = try approvedSource(Self.tickets(guarded: isGuarded))
    let link = try #require(
      try made.newLink(for: Self.item, made.startPlan(Self.item, branchPrefix: "robin/"), takeover: nil))
    try #require(link.isGuarded == isGuarded)
    let source = try approvedSource(now.changes)

    let result = Result { try source.linkStep(.start(takeover: nil), link, LinkPass()) }

    let isRefused: Bool
    switch result {
    case .success: isRefused = false
    case .failure(let error): isRefused = error is LinkRefused && "\(error)".contains("changed during the start")
    }
    #expect(isRefused == (isGuarded != (now == .guarded)), "\(result)")
  }
}

// MARK: - The headers of a link

/// The headers can name where the tracker keeps the item, such as a project. A call that an update sends elsewhere can
/// end a claim in the wrong place, so every call of a link sends what its start sent.
@Suite struct ManifestSourceLinkHeaderTests {
  private static let settings: JSON = [
    ["key": "team", "label": "Team", "type": "string"], ["key": "other", "label": "Other", "type": "string"],
  ]
  private static let values = ["team": "infra", "other": "ops"]
  private static let item = WorkItem(source: SampleExtension.id, id: "T-1", title: "Rotate the key")
  private static let link: JSON = ["endMerged": [["tool": "close_ticket", "args": ["key": "{item.id}"]]]]

  /// The headers of a manifest, and what they fill in to with `values` for a write and for a read.
  struct Headers: Sendable {
    var all: [String: String] = [:]
    var reads: [String: String] = [:]
    var write: [String: String] = [:]
    var read: [String: String] = [:]
  }

  static let atStart = Headers(
    all: ["X-Team": "{setting.team}", "X-Mode": "cli"], reads: ["X-Read": "yes"],
    write: ["X-Team": "infra", "X-Mode": "cli"], read: ["X-Team": "infra", "X-Mode": "cli", "X-Read": "yes"])

  static let updates: [Named<Headers>] = [
    .init("the same headers", atStart),
    .init(
      "another setting",
      Headers(
        all: ["X-Team": "{setting.other}", "X-Mode": "cli"], reads: ["X-Read": "yes"],
        write: ["X-Team": "ops", "X-Mode": "cli"], read: ["X-Team": "ops", "X-Mode": "cli", "X-Read": "yes"])),
    .init(
      "a constant changed",
      Headers(
        all: ["X-Team": "{setting.team}", "X-Mode": "app"], reads: ["X-Read": "yes"],
        write: ["X-Team": "infra", "X-Mode": "app"], read: ["X-Team": "infra", "X-Mode": "app", "X-Read": "yes"])),
    .init(
      "a header added",
      Headers(
        all: ["X-Team": "{setting.team}", "X-Mode": "cli", "X-New": "1"], reads: ["X-Read": "yes"],
        write: ["X-Team": "infra", "X-Mode": "cli", "X-New": "1"],
        read: ["X-Team": "infra", "X-Mode": "cli", "X-New": "1", "X-Read": "yes"])),
    .init(
      "a header of reads added",
      Headers(
        all: ["X-Team": "{setting.team}", "X-Mode": "cli"], reads: ["X-Read": "yes", "X-New": "1"],
        write: ["X-Team": "infra", "X-Mode": "cli"],
        read: ["X-Team": "infra", "X-Mode": "cli", "X-Read": "yes", "X-New": "1"])),
    .init(
      "a header dropped",
      Headers(
        all: ["X-Team": "{setting.team}"], reads: ["X-Read": "yes"], write: ["X-Team": "infra"],
        read: ["X-Team": "infra", "X-Read": "yes"])),
    .init(
      "a header moved to readHeaders",
      Headers(
        all: ["X-Team": "{setting.team}"], reads: ["X-Read": "yes", "X-Mode": "cli"], write: ["X-Team": "infra"],
        read: ["X-Team": "infra", "X-Mode": "cli", "X-Read": "yes"])),
    .init(
      "a header moved to headers",
      Headers(
        all: ["X-Team": "{setting.team}", "X-Mode": "cli", "X-Read": "yes"],
        write: ["X-Team": "infra", "X-Mode": "cli", "X-Read": "yes"],
        read: ["X-Team": "infra", "X-Mode": "cli", "X-Read": "yes"])),
    .init("no headers", Headers()),
  ]

  /// A call of a link. Only a read sends `server.readHeaders`.
  enum Call: String, CaseIterable, Sendable {
    case read, pullRequest, end
  }

  /// The calls, each for a record with the headers of its start and for one from before sbd saved them.
  static let calls: [(Call, Bool)] = Call.allCases.flatMap { call in [true, false].map { (call, $0) } }

  private static func source(
    _ headers: Headers, settings: JSON = settings, _ values: [String: String] = values
  ) throws -> ManifestSource {
    let server: JSON = [
      "transport": "http", "url": "http://127.0.0.1:1/mcp", "auth": "none",
      "headers": .object(headers.all.mapValues(JSON.string)),
      "readHeaders": .object(headers.reads.mapValues(JSON.string)),
    ]
    return try approvedSource(["server": server, "settings": settings, "link": link], values)
  }

  /// The link of a start under `headers`. Without `isSaved`, it is as an sbd from before the fields stored it.
  private static func started(_ headers: Headers, isSaved: Bool) throws -> ItemLink {
    let source = try source(headers)
    var link = try #require(
      try source.newLink(for: item, source.startPlan(item, branchPrefix: "robin/"), takeover: nil))
    if !isSaved { (link.headers, link.readHeaders) = (nil, nil) }
    return link
  }

  @Test(arguments: updates, calls)
  func aCallOfALinkSendsTheHeadersOfItsStart(_ update: Named<Headers>, _ call: (Call, Bool)) throws {
    let link = try Self.started(Self.atStart, isSaved: call.1)
    let now = try Self.source(update.value)
    let isRead = call.0 == .read

    let sent = try now.headers(of: link, isRead: isRead)

    let start = isRead ? Self.atStart.read : Self.atStart.write
    let manifest = isRead ? update.value.read : update.value.write
    #expect(sent == (call.1 ? start : manifest))
  }

  /// A record with no headers isn't one without the fields, so an update adds no header to the calls of the claim.
  @Test(arguments: calls)
  func aStartWithoutHeadersSendsNoneLater(_ call: Call, _ isSaved: Bool) throws {
    let link = try Self.started(Headers(), isSaved: isSaved)
    try #require(link.headers == (isSaved ? [:] : nil) && link.readHeaders == (isSaved ? [:] : nil))
    let now = try Self.source(Self.atStart)
    let isRead = call == .read

    let sent = try now.headers(of: link, isRead: isRead)

    #expect(sent == (isSaved ? [:] : isRead ? Self.atStart.read : Self.atStart.write))
  }

  /// The start had no value for the setting, so the item can be in a place that no call of the link names. The link
  /// waits, with and without saved headers, also for a write when only a header of reads names the setting.
  @Test(arguments: ["headers", "readHeaders"], calls)
  func aLinkWaitsWhenAHeaderNamesARequiredSettingThatItsStartLacks(
    _ set: String, _ call: (Call, Bool)
  ) throws {
    let link = try Self.started(Self.atStart, isSaved: call.1)
    var update = Self.atStart
    if set == "headers" {
      update.all["X-Place"] = "{setting.place}"
    } else {
      update.reads["X-Place"] = "{setting.place}"
    }
    let settings = JSON.array((Self.settings.array ?? []) + [["key": "place", "label": "Place", "type": "string"]])
    let now = try Self.source(update, settings: settings, Self.values.merging(["place": "north"]) { $1 })

    let error = #expect(throws: LinkBlocked.self) { try now.headers(of: link, isRead: call.0 == .read) }

    #expect(error?.why.contains("X-Place") == true)
  }

  /// A record from an earlier sbd has neither field, and sbd writes such a record back as it was.
  @Test func theRecordHoldsTheHeadersOnlyOnceAStartSavedThem() throws {
    let saved = try Self.started(Self.atStart, isSaved: true)
    let old = try Self.started(Self.atStart, isSaved: false)

    let stored = try JSON(encoding: saved)
    #expect(stored["headers"] == ["X-Team": "infra", "X-Mode": "cli"])
    #expect(stored["readHeaders"] == ["X-Read": "yes"])
    var before = try #require(stored.object)
    before["headers"] = nil
    before["readHeaders"] = nil
    let without = JSON.object(before)
    #expect(try JSON(encoding: old) == without)
    let read = try JSONCoding.convert(without, to: ItemLink.self)
    #expect(read.headers == nil && read.readHeaders == nil)
    #expect(try JSON(encoding: read) == without)
    let none = try Self.started(Headers(), isSaved: true)
    #expect(try JSON(encoding: none)["headers"] == JSON.object([:]))
  }

  /// An update can move the key to the name of a header that the start sent, in another case too.
  @Test(
    arguments: [
      (["X-Key": "old", "X-Mode": "cli"], "X-Key", ["X-Key": "secret", "X-Mode": "cli"]),
      (["x-key": "old", "X-Mode": "cli"], "X-Key", ["X-Key": "secret", "X-Mode": "cli"]),
      (["X-KEY": "old"], "x-key", ["x-key": "secret"]),
      (["X-Mode": "cli"], "Authorization", ["Authorization": "secret", "X-Mode": "cli"]),
      (["X-Mode": "cli"], nil, ["X-Mode": "cli"]),
    ] as [([String: String], String?, [String: String])])
  func theCredentialsHeaderReplacesASavedOneOfTheSameName(
    _ saved: [String: String], _ name: String?, _ sent: [String: String]
  ) {
    #expect(ManifestSource.sent(saved, credential: name.map { ($0, "secret") }) == sent)
  }
}

// MARK: - Conditions, results, and the note

@Suite struct ManifestSourceConditionTests {
  private static let when: JSON = ["path": "$.phase", "equals": "OPEN"]
  private static let run: JSON = [
    "id": "run", "title": "Run", "tool": "run_ticket", "when": when, "result": ["url": "$.task_url"],
  ]
  private static let close: JSON = ["id": "close", "title": "Close", "tool": "close_ticket"]
  private static let detail: JSON = ["tool": "read_ticket", "args": ["key": "{item.id}"]]

  @Test func theDescriptorSaysWhatNeedsTheDetailAndWhatHasAResult() throws {
    let source = try approvedSource([
      "detail": Self.detail, "start": ["when": Self.when], "actions": [Self.run, Self.close],
    ])

    let descriptor = source.descriptor

    #expect(descriptor.startNeedsDetail == true)
    #expect(
      descriptor.actions == [
        .init(id: "run", title: "Run", needsDetail: true, hasResult: true), .init(id: "close", title: "Close"),
      ])
  }

  /// An older app reads the same JSON as before.
  @Test func withoutTheKeysTheDescriptorHasNoneOfTheFields() throws {
    let json = try JSON(encoding: approvedSource(["detail": Self.detail, "actions": [Self.close]]).descriptor)

    #expect(json["startNeedsDetail"] == nil)
    #expect(json["actions"] == [["id": "close", "title": "Close"]])
  }

  @Test(arguments: [nil, "Hold {item.id}."] as [String?])
  func theStartPlanHasTheNoteAsTheManifestWritesIt(_ note: String?) throws {
    let source = try approvedSource(note.map { ["start": ["note": .string($0)]] } ?? [:])

    let plan = source.startPlan(WorkItem(source: source.id, id: "T-1", title: "Rotate the key"), branchPrefix: "")

    #expect(plan.note == note)
  }
}

/// The source of the sample manifest with `changes`, approved and with these settings. Port 1 refuses every connection.
func approvedSource(
  _ changes: [String: JSON], _ settings: [String: String] = [:], credential: ExtensionCredential? = nil
) throws -> ManifestSource {
  let json = SampleExtension.json(
    ["server": ["transport": "http", "url": "http://127.0.0.1:1/mcp", "auth": "none"]].merging(changes) { $1 })
  let manifest = try ExtensionManifest(text: json.text, allowLoopback: true)
  return ManifestSource(
    manifest, InstalledExtension(approved: manifest.permissions.hash, settings: settings),
    folder: "/nonexistent/\(SampleExtension.id)", credential: credential)
}

// MARK: - The branch and the name

/// The names that an extension gives a session, beside the ones of the built-in Self-driving tab.
@Suite struct ManifestSourceNameTests {
  private static let start: JSON = ["branch": "report-{item.shortId}-{item.slug}"]

  private static func reports(_ changes: [String: JSON] = [:], plainTitle: Bool = true) throws -> ManifestSource {
    let item: JSON = ["id": "$.id", "title": "$.title", "plainTitle": .bool(plainTitle)]
    return try approvedSource(["item": item, "start": start].merging(changes) { $1 })
  }

  static let titles: [String] = [
    "Rotate the key", "fix(flags): Rotate the key", "feat!: Add cohorts", "Feat(API)!:   Add cohorts",
    "fix: 3 flags break", "note: see: this", "fix:\tAdd a tab", "fix: Oil / the \"hinge\"",
    // Only a prefix.
    "fix:", "fix: ", "feat(flags)!: ",
    // No ASCII letters or digits in the title, or in what follows its prefix.
    "\u{4E2D}\u{6587}", "fix: \u{4E2D}\u{6587}", "\u{1F6AA}\u{1F6AA}", "fix: !!!", "...",
    // More than 30 characters.
    "fix(flags): Stop the evaluation cache from dropping every flag of a team",
    "Stop the evaluation cache from dropping every flag of a team",
    "fix: " + String(repeating: "a", count: 40), "fix: " + String(repeating: "ab ", count: 10) + "c",
    String(repeating: "a", count: 30),
  ]

  static let ids = ["0a1b2c3d-0000-4000-8000-abcdef012345", "0A1B2C3D-0000-4000-8000-ABCDEF012345", "7", "ab-1"]

  @Test(arguments: titles, ids)
  func theBranchAndTheNameAreTheBuiltInTabs(_ title: String, _ id: String) throws {
    let report = InboxReport(id: id, title: title, posthogURL: "https://us.example.com/reports/1")
    let source = try Self.reports()

    let plan = source.startPlan(WorkItem(source: source.id, id: id, title: title), branchPrefix: "robin/")

    #expect(plan.branch == SelfDriving.branch(for: report, prefix: "robin/"))
    #expect(plan.name == SelfDriving.sessionName(for: report))
  }

  /// The manifest has no `start.branch`, so sbd makes the branch.
  @Test(arguments: [
    ("fix: Rotate the key", "acme.tickets-ab-1-rotate-the-key", "rotate-the-key"),
    ("fix: \u{4E2D}", "acme.tickets-ab-1", "acme.tickets-ab-1"),
  ])
  func sbdsOwnBranchHasThePlainTitle(_ title: String, _ branch: String, _ name: String) throws {
    let source = try Self.reports(["start": [:]])

    let plan = source.startPlan(WorkItem(source: source.id, id: "ab-1", title: title), branchPrefix: "robin/")

    #expect(plan.branch == "robin/\(branch)")
    #expect(plan.name == name)
  }

  /// "see: this" would lose a second prefix.
  @Test func onlyOnePrefixGoes() throws {
    let source = try Self.reports()

    let plan = source.startPlan(
      WorkItem(source: source.id, id: "ab-1", title: "note: see: this"), branchPrefix: "robin/")

    #expect(plan.branch == "robin/report-ab1-see-this")
    #expect(plan.promptValues["item.slug"] == "see-this")
  }

  @Test func withoutPlainTitleTheNamesKeepThePrefix() throws {
    let source = try Self.reports(plainTitle: false)
    let item = WorkItem(source: source.id, id: "ab-1", title: "fix(flags): Rotate the key")

    let plan = source.startPlan(item, branchPrefix: "robin/")

    #expect(plan.branch == "robin/report-ab1-fix-flags-rotate-the-key")
    #expect(plan.name == "fix-flags-rotate-the-key")
  }

  @Test func aLinksCallsGetThePlainSlugAndTheShortId() throws {
    let args: JSON = ["slug": "{item.slug}", "id": "{item.shortId}", "name": "{session.name}"]
    let source = try Self.reports(["link": ["endMerged": [["tool": "close_ticket", "args": args]]]])
    let item = WorkItem(source: source.id, id: "0a1b-abcdef012345", title: "fix(flags): Rotate the key")

    let link = try #require(
      try source.newLink(for: item, source.startPlan(item, branchPrefix: "robin/"), takeover: nil))

    #expect(link.values?["item.slug"] == "rotate-the-key")
    #expect(link.values?["item.shortId"] == "abcdef012345")
    #expect(link.values?["session.name"] == "rotate-the-key")
  }

  /// `WorkItems.prompt` makes `{item.slug}` itself, from the whole title.
  @Test func thePromptGetsThePlainSlugAndTheWholeTitle() throws {
    let start: JSON = ["prompt": "Work on {item.slug} in {item.shortId}.\n{title}"]
    let source = try Self.reports(["start": start])
    let item = WorkItem(source: source.id, id: "0a1b-abcdef012345", title: "fix(flags): Rotate the key")
    let plan = source.startPlan(item, branchPrefix: "robin/")

    let prompt = WorkItems.prompt(
      WorkItemDetail(item: item), preset: try #require(plan.preset), extra: plan.promptValues)

    #expect(prompt.contains("Work on rotate-the-key in abcdef012345."), "\(prompt)")
    #expect(prompt.contains("<item-title>fix(flags): Rotate the key</item-title>"), "\(prompt)")
  }
}
