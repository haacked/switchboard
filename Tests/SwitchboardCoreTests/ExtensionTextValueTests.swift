import Foundation
import Testing

@testable import SwitchboardCore

private func decode(_ json: JSON) throws -> ExtensionManifest { try ExtensionManifest(text: json.text) }

/// Checks that the manifest is refused with an error that holds the text.
private func expectRefused(_ json: JSON, naming text: String, sourceLocation: SourceLocation = #_sourceLocation) {
  let error = #expect(throws: APIError.self, sourceLocation: sourceLocation) { _ = try decode(json) }
  guard let message = error?.description else { return }
  #expect(message.contains(text), "\(message)", sourceLocation: sourceLocation)
}

private func item(
  _ manifest: ExtensionManifest, _ row: JSON, settings: [String: String] = [:]
) -> WorkItem? {
  manifest.item(from: row, settings: settings)
}

private func rows(_ manifest: ExtensionManifest, in answer: JSON) -> [JSON]? { manifest.rows(in: answer) }

/// The items as a list shows them: by rank, and in the manifest's own order within a rank.
private func shown(_ manifest: ExtensionManifest, _ items: [WorkItem]) -> [WorkItem] {
  WorkItems.ranked(manifest.sorted(items))
}

private let full = ManifestSamples.full
private let small = ManifestSamples.small

/// A place of the manifest that takes a text value.
struct TextPlace: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let path: [ManifestStep]

  private init(_ name: String, _ path: [ManifestStep]) {
    testDescription = name
    self.path = path
  }

  /// Each name is how an error spells the place.
  static let all: [TextPlace] = [
    TextPlace("item.title", ["item", "title"]), TextPlace("item.url", ["item", "url"]),
    TextPlace("item.repo", ["item", "repo"]), TextPlace("item.status", ["item", "status"]),
    TextPlace("item.createdAt", ["item", "createdAt"]), TextPlace("item.updatedAt", ["item", "updatedAt"]),
    TextPlace("item.caption[1]", ["item", "caption", 1]),
    TextPlace("item.badges[0].value", ["item", "badges", 0, "value"]),
    TextPlace("item.rank.value", ["item", "rank", "value"]),
    TextPlace("item.section.value", ["item", "section", "value"]), TextPlace("detail.body", ["detail", "body"]),
    TextPlace("detail.fields[1].value", ["detail", "fields", 1, "value"]),
    TextPlace("detail.holder.name", ["detail", "holder", "name"]),
    TextPlace("detail.holder.since", ["detail", "holder", "since"]),
  ]

  /// The plain path that the full manifest has here.
  func plainPath() throws -> String {
    var value = full
    for step in path {
      switch step {
      case .key(let key): value = try #require(value[key])
      case .index(let index): value = try #require(value.array)[index]
      }
    }
    return try #require(value.string)
  }
}

/// A form that gives what a plain path gives.
enum TextForm: String, CaseIterable, Sendable {
  case onlyAlternative, secondAlternative, beforeAText, text, textAfterAPath, join, joinInAlternatives

  func json(_ path: String, value: String) -> JSON {
    let path = JSON.string(path)
    let text: JSON = ["text": .string(value)]
    let join: JSON = ["join": ["$.ghost", path], "with": ", "]
    return switch self {
    case .onlyAlternative: [path]
    case .secondAlternative: ["$.ghost", path]
    case .beforeAText: [path, ["text": "2026-01-01"]]
    case .text: text
    case .textAfterAPath: ["$.ghost", text]
    case .join: join
    case .joinInAlternatives: [["join": ["$.ghost"], "with": ", "], join, ["text": "2026-01-01"]]
    }
  }
}

// MARK: - Text values

@Suite struct ExtensionTextValueTests {
  private let answer =
    ManifestSamples.ticket.replacing(["state"], with: "doing").replacing(["text"], with: "The door sticks.")
    .replacing(["votes"], with: 3).replacing(["owner"], with: "Bo").replacing(["ownedAt"], with: "2026-12-03T10:00:00Z")

  /// The two paths have to agree in every place, so one of them can't read a text value as a plain path.
  @Test(arguments: TextPlace.all, TextForm.allCases)
  func eachFormGivesWhatThePlainPathGives(_ place: TextPlace, _ form: TextForm) throws {
    let path = try place.plainPath()
    let value = try #require(try JSONPath(path).text(in: answer))
    let manifest = try decode(full.replacing(place.path, with: form.json(path, value: value)))
    let plain = try decode(full).detail(id: "T-12", answer: answer, cached: nil)

    #expect(try manifest.detail(id: "T-12", answer: answer, cached: nil) == plain)
    #expect(manifest.item(from: answer) == plain.item)
  }

  // MARK: What counts as a value

  /// The status that a manifest with this text value gives a row with `value`. "" stands for no status too.
  private func status(_ form: JSON, _ value: JSON?) throws -> String {
    let row = JSON.object(["key": "T-1", "summary": "x", "other": "other"]).replacing(["value"], with: value)
    let manifest = try decode(small.replacing(["item", "status"], with: form))
    return try #require(manifest.item(from: row)).status ?? ""
  }

  static let nothing: [Named<JSON?>] = [
    Named("missing", nil), Named("null", .null), Named("empty", ""), Named("an object", ["a": "x"]),
    Named("an empty object", [:]), Named("a list", ["x"]), Named("an empty list", []),
    Named("a number that isn't exact", 9_007_199_254_740_992),
  ]

  static let scalars: [Named<(value: JSON, text: String)>] = [
    Named("a text", ("x", "x")), Named("the text null", ("null", "null")), Named("a number", (7, "7")),
    Named("zero", (0, "0")), Named("a fraction", (1.5, "1.5")), Named("true", (true, "true")),
    Named("false", (false, "false")), Named("a number as text", ("007", "007")),
  ]

  @Test(arguments: nothing)
  func anAlternativeWithoutATextLeavesTheNextOne(_ value: Named<JSON?>) throws {
    #expect(try status(["$.value", "$.other"], value.value) == "other")
    #expect(try status(["$.value", ["text": "none"]], value.value) == "none")
    #expect(try status(["$.value"], value.value) == "")
  }

  @Test(arguments: scalars)
  func theFirstAlternativeWithATextCounts(_ value: Named<(value: JSON, text: String)>) throws {
    #expect(try status(["$.value", "$.other"], value.value.value) == value.value.text)
    #expect(try status(["$.value"], value.value.value) == value.value.text)
  }

  static let joined: [Named<(value: JSON?, text: String)>] = [
    Named("missing", (nil, "")), Named("null", (.null, "")), Named("empty", ("", "")),
    Named("an object", (["a": "x"], "")), Named("a text", ("x", "x")), Named("a number", (7, "7")),
    Named("false", (false, "false")), Named("an empty list", ([], "")),
    Named("a list without a text", ([.null, "", [:], []], "")),
    Named("a list of each kind", (["a", "", .null, 2, true, ["x"], ["y": "z"], 1.5, "b"], "a, 2, true, 1.5, b")),
    Named("a list with a number that isn't exact", ([9_007_199_254_740_992, "a"], "a")),
  ]

  @Test(arguments: joined)
  func aJoinTakesEachScalarThatIsNotEmpty(_ value: Named<(value: JSON?, text: String)>) throws {
    let join: JSON = ["join": ["$.value"], "with": ", "]
    let text = value.value.text

    #expect(try status(join, value.value.value) == text)
    #expect(try status([join, "$.other"], value.value.value) == (text.isEmpty ? "other" : text))
  }

  @Test func aJoinKeepsTheOrderOfItsPathsAndPutsNoSeparatorForAGap() throws {
    let join: JSON = ["join": ["$.last", "$.ghost", "$.value", "$.empty", "$.key"], "with": " / "]
    let manifest = try decode(small.replacing(["item", "status"], with: join))
    let row: JSON = ["key": "T-1", "summary": "x", "last": "z", "empty": "", "value": ["b", "a"]]

    #expect(manifest.item(from: row)?.status == "z / b / a / T-1")
  }

  @Test(arguments: [(nil, "a b"), ("", "ab"), (" / ", "a / b")] as [(JSON?, String)])
  func aJoinHasOneSpaceBetweenItsTextsUnlessTheManifestSaysOtherwise(_ with: JSON?, _ text: String) throws {
    let join = JSON.object(["join": ["$.value"]]).replacing(["with"], with: with)

    #expect(try status(join, ["a", "b"]) == text)
  }

  @Test func aSeparatorLeftOutAndOneSpaceAreOneApproval() throws {
    func hash(_ status: JSON) throws -> String {
      try decode(ManifestSamples.linked.replacing(["item", "status"], with: status)).permissions.hash
    }

    #expect(try hash(["join": ["$.a"]]) == hash(["join": ["$.a"], "with": " "]))
  }

  @Test func aTitleWhoseAlternativesAreAllEmptyIsTheId() throws {
    let manifest = try decode(small.replacing(["item", "title"], with: ["$.summary", "$.name"]))

    #expect(manifest.item(from: ["key": "T-1", "summary": "", "name": .null])?.title == "T-1")
  }

  /// Each table looks up the text that counted, and not the first path's value.
  @Test func aToneARankAndASectionReadTheAlternativeThatCounts() throws {
    let priority: JSON = ["$.priority", ["text": "P?"]]
    let manifest = try decode(
      full.replacing(["item", "badges", 0], with: ["value": priority, "tones": ["P?": "warning"]])
        .replacing(["item", "rank"], with: ["value": priority, "order": ["high", "P?"]])
        .replacing(["item", "section"], with: ["value": priority, "titles": ["P?": "Not ranked"]]))

    let item = try #require(manifest.item(from: ["key": "T-1", "summary": "x", "priority": .null]))

    #expect(item.badges == [.init(text: "P?", tone: .warning)])
    #expect(item.rank == 1)
    #expect(item.section == "Not ranked")
  }

  // MARK: Templates

  private static let page: JSON = ["$.link", ["text": "{setting.app}/items/{item.id}"]]

  private func pageManifest() throws -> ExtensionManifest {
    try decode(
      small.replacing(["settings"], with: [["key": "app", "label": "App", "type": "string"]])
        .replacing(["item", "url"], with: Self.page))
  }

  @Test(arguments: [nil, .null, ""] as [JSON?])
  func aTextFillsInTheSettingsAndTheId(_ link: JSON?) throws {
    let row = ManifestSamples.ticket.replacing(["link"], with: link)

    let found = item(try pageManifest(), row, settings: ["app": "https://app.example.com"])

    #expect(found?.url == "https://app.example.com/items/T-12")
  }

  @Test func aPathWithAValueWinsOverTheText() throws {
    let found = item(try pageManifest(), ManifestSamples.ticket, settings: ["app": "https://app.example.com"])

    #expect(found?.url == "https://tickets.example.com/T-12")
  }

  @Test func aTextWithoutAValueForItsSettingLeavesTheNextOne() throws {
    let manifest = try decode(
      small.replacing(
        ["settings"], with: [["key": "app", "label": "App", "type": "string", "optional": true]]
      ).replacing(["item", "status"], with: [["text": "at {setting.app}"], "$.state"]))
    let row: JSON = ["key": "T-1", "summary": "x", "state": "open"]

    #expect(item(manifest, row)?.status == "open")
    #expect(item(manifest, row, settings: ["app": "home"])?.status == "at home")
  }

  /// A value is never expanded again.
  @Test func aSettingThatHoldsAPlaceholderStaysAsWritten() throws {
    let manifest = try decode(
      small.replacing(["settings"], with: [["key": "app", "label": "App", "type": "string"]])
        .replacing(["item", "status"], with: ["text": "{setting.app} {item.id}"]))

    let found = item(manifest, ["key": "{setting.app}", "summary": "x"], settings: ["app": "{item.id}"])

    #expect(found?.status == "{item.id} {setting.app}")
  }

  // MARK: The detail

  /// The answer doesn't say a text that the manifest makes up, so the row's own value is better.
  @Test func theCachedRowWinsOverATextThatTheAnswerDoesNotHold() throws {
    let manifest = try decode(
      full.replacing(["item", "badges", 0, "value"], with: ["$.priority", ["text": "P?"]])
        .replacing(["item", "url"], with: ["$.link", ["text": "https://tickets.example.com/list"]]))
    let cached = try #require(manifest.item(from: ManifestSamples.ticket))

    let detail = try manifest.detail(id: "T-12", answer: ["key": "T-12", "text": "It sticks."], cached: cached)

    #expect(detail.item.badges == cached.badges)
    #expect(detail.item.url == cached.url)
  }

  /// The row's one badge is the kind, so it doesn't stand for the priority that the answer lacks.
  @Test func aTemplateNeverShowsBesideACachedRow() throws {
    let manifest = try decode(
      full.replacing(["item", "badges"], with: [["value": ["$.priority", ["text": "P?"]]], ["value": "$.kind"]]))
    func badges(_ row: [String: JSON], _ answer: [String: JSON]) throws -> [String] {
      let base: [String: JSON] = ["key": "T-12", "summary": "x"]
      let cached = manifest.item(from: .object(base.merging(row) { $1 }))
      return try manifest.detail(id: "T-12", answer: .object(base.merging(answer) { $1 }), cached: cached)
        .item.badges.map(\.text)
    }

    #expect(try badges(["priority": "P1", "kind": "bug"], ["kind": "chore"]) == ["P1", "chore"])
    #expect(try badges(["priority": "P1", "kind": "bug"], ["priority": "P0"]) == ["P0", "bug"])
    #expect(try badges(["priority": "P1"], [:]) == ["P1"])
    #expect(try badges([:], ["priority": "P0"]) == ["P0"])
  }

  @Test func aTemplateFillsInTheDetailsFieldsAndItsBody() throws {
    let manifest = try decode(
      full.replacing(["detail", "body"], with: ["$.ghost", ["text": "In {setting.team}"]])
        .replacing(["detail", "fields", 0, "value"], with: ["text": "{item.id}"]))

    let detail = try manifest.detail(id: "T-12", answer: answer, cached: nil, settings: ["team": "infra"])

    #expect(detail.body == "In infra")
    #expect(detail.fields.first == .init(label: "Reporter", value: "T-12"))
  }

  // MARK: The mark

  private func mark(_ name: JSON, _ changes: [String: JSON]) throws -> String? {
    let manifest = try decode(
      full.replacing(["detail", "holder"], with: ["name": name]).replacing(["item", "status"], with: nil))
    return manifest.mark(id: "T-1", answer: .object(changes.merging(["key": "T-1"]) { $1 }))
  }

  @Test func theMarkReadsTheAlternativeThatCounts() throws {
    let name: JSON = ["$.owner.name", "$.owner.email", "$.owner"]
    let named = try #require(try mark(name, ["owner": ["name": "Bo", "email": "bo@example.com"]]))

    #expect(try mark(name, ["owner": ["name": "Bo", "email": "b@example.com"]]) == named)
    #expect(try mark(name, ["owner": ["name": "Ana", "email": "bo@example.com"]]) != named)
    #expect(try mark(name, ["owner": ["email": "bo@example.com"]]) != named)
    #expect(try mark(name, ["owner": "Bo"]) == named)
    #expect(try mark(name, ["owner": .null]) == nil)
  }

  /// Two holders that sbd can't read would otherwise give one mark.
  @Test func alternativesThatSbdCannotReadGiveNoMark() throws {
    let manifest = try decode(full.replacing(["detail", "holder"], with: ["name": ["$.owner.name", "$.owner"]]))

    #expect(manifest.mark(id: "T-1", answer: ["key": "T-1", "state": "open", "owner": ["name": ["Bo"]]]) == nil)
  }

  /// An answer in which the entry that counts isn't the first one, so the holder can change where sbd can't see it.
  @Test func anUnreadableEntryBeforeTheOneThatCountsGivesNoMark() throws {
    let name: JSON = ["$.owner.name", "$.owner.email", ["text": "Someone"]]

    #expect(try mark(name, ["owner": ["name": ["Bo"], "email": "b@example.com"]]) == nil)
    #expect(try mark(name, ["owner": "Bo"]) == nil, "the template says nothing about Bo")
    #expect(try mark(name, ["owner": ["email": "b@example.com", "name": .null]]) != nil)
    #expect(try mark(["$.owner.name", "$.id2"], ["owner": "Bo", "id2": "x"]) == nil)
    #expect(try mark(["$.owner.email", "$.owner.name"], ["owner": ["email": "b@example.com", "name": ["x"]]]) != nil)
  }

  @Test(arguments: [(["Bo", ["x": "y"]], false), (["Bo", .null, ""], true), (["x": "y"], false)] as [(JSON, Bool)])
  func aJoinThatLeavesSomethingOutGivesNoMark(_ owners: JSON, _ hasMark: Bool) throws {
    let join: JSON = ["join": ["$.lead", "$.owners"], "with": ", "]

    #expect(try (mark(join, ["lead": "Ana", "owners": owners]) != nil) == hasMark)
  }

  /// Two owners without a name would give one mark, and sbd would give back an item that the second one took.
  @Test func aTemplateGivesNoMark() throws {
    let someone: JSON = ["$.owner", ["text": "Someone"]]
    let manifest = try decode(
      full.replacing(["detail", "holder"], with: ["name": someone])
        .replacing(["item", "status"], with: ["$.state", ["text": "none"]]))

    #expect(manifest.mark(id: "T-1", answer: ["key": "T-1"]) == nil)
    #expect(manifest.mark(id: "T-1", answer: ["key": "T-1", "state": "open"]) == nil)
    #expect(manifest.mark(id: "T-1", answer: ["key": "T-1", "owner": "Bo"]) != nil)
    let unheld = try decode(
      full.replacing(["detail", "holder", "name"], with: someone)
        .replacing(["item", "status"], with: ["$.state", ["text": "none"]]))
    #expect(unheld.mark(id: "T-1", answer: ["key": "T-1", "state": "open"]) != nil, "the status alone counts")
    #expect(unheld.mark(id: "T-1", answer: ["key": "T-1", "state": "doing"]) == nil)
    #expect(unheld.mark(id: "T-1", answer: ["key": "T-1"]) == nil)
  }

  // MARK: Refused forms

  static let badForms: [Named<JSON>] = [
    Named("no alternatives", []), Named("an empty object", [:]), Named("a number", 7), Named("true", true),
    Named("null", .null), Named("a text that is no path", "summary"), Named("a wildcard", "$.parts[*].name"),
    Named("a bad path among alternatives", ["$.a", "b"]), Named("a wildcard among alternatives", ["$.a", "$.b[*]"]),
    Named("alternatives in alternatives", [["$.a", "$.b"]]), Named("a number among alternatives", ["$.a", 7]),
    Named("null among alternatives", ["$.a", .null]), Named("a join of nothing", ["join": [], "with": " "]),
    Named("a join of one path as text", ["join": "$.a", "with": " "]),
    Named("a join of a bad path", ["join": ["$.a", "$.b[*]"], "with": " "]),
    Named("a join of a text", ["join": ["$.a", ["text": "x"]], "with": " "]),
    Named("a join of alternatives", ["join": [["$.a", "$.b"]], "with": " "]),
    Named("a join with a number", ["join": ["$.a"], "with": 7]), Named("only a separator", ["with": " "]),
    Named("a join with an unknown key", ["join": ["$.a"], "with": " ", "surprise": 1]),
    Named("an empty text", ["text": ""]), Named("a text that is a number", ["text": 7]),
    Named("a text with an unknown key", ["text": "x", "surprise": 1]),
    Named("a text with a separator", ["text": "x", "with": " "]),
    Named("a text and a join", ["text": "x", "join": ["$.a"], "with": " "]),
    Named("a text with an invisible character", ["text": "x\u{200B}"]),
    Named("a bad text among alternatives", ["$.a", ["text": "{surprise}"]]),
  ]

  @Test(arguments: TextPlace.all, badForms)
  func aBadFormIsRefusedInEveryPlace(_ place: TextPlace, _ form: Named<JSON>) {
    expectRefused(full.replacing(place.path, with: form.value), naming: place.testDescription)
  }

  /// `token` is the secret setting of the full manifest.
  @Test(
    arguments: TextPlace.all,
    [
      "setting.token", "setting.ghost", "item.title", "item.slug", "item.url", "title", "session.name", "link.token",
      "surprise",
    ])
  func aTextTakesOnlySettingsAndTheId(_ place: TextPlace, _ name: String) {
    let text: JSON = ["text": .string("x {\(name)}")]

    expectRefused(full.replacing(place.path, with: text), naming: name)
    expectRefused(full.replacing(place.path, with: ["$.a", text]), naming: name)
  }

  static let pathOnly: [ManifestChange] = {
    let places: [(String, [ManifestStep])] = [
      ("item.id", ["item", "id"]), ("list.total", ["list", "total"]),
      ("detail.holder.when.path", ["detail", "holder", "when", "path"]), ("link.startToken", ["link", "startToken"]),
    ]
    let forms: [(String, JSON)] = [
      ("alternatives", ["$.a", "$.b"]), ("a join", ["join": ["$.a"], "with": " "]), ("a text", ["text": "x"]),
    ]
    return places.flatMap { place in
      forms.map { form in
        ManifestChange("\(place.0) as \(form.0)", place.1, form.1, names: [place.0], in: ManifestSamples.linked)
      }
    }
  }()

  /// Two ids for one row, or a made-up one, would let two sessions start on one item.
  @Test(arguments: pathOnly)
  func aPlaceThatTakesOnlyAPathRefusesTheOtherForms(_ change: ManifestChange) throws {
    expectRefused(try change.manifest(), naming: change.named[0])
  }

  // MARK: The permissions

  static let forms: [JSON] = [
    ["$.a"], ["$.a", "$.b[0].c"], ["with": " / ", "join": ["$.a", "$.b"]], ["text": "{item.id} \"x\""],
    ["$.a", ["with": " ", "join": ["$.b"]], ["text": "none"]],
  ]

  /// The places that a link reads, each with its key in `linkSources`. The first ones are in `values`.
  private static let valuePlaces = ["item.title", "item.url", "item.repo"]
  private static let checkPlaces = ["item.status", "detail.holder.name", "detail.holder.since"]

  private func sources(_ place: String, _ form: JSON?) throws -> ExtensionPermissions.LinkSources {
    let text = try #require(TextPlace.all.first { $0.testDescription == place })
    let args: JSON = ["key": "{item.id}", "all": "{item.url} {item.repo} {item.slug}"]
    var json = ManifestSamples.linked.replacing(["link", "start", 0, "args"], with: args)
    if let form { json = json.replacing(text.path, with: form) }
    return try #require(try decode(json).permissions.linkSources)
  }

  @Test(arguments: valuePlaces + checkPlaces, forms)
  func thePermissionsHoldTheCanonicalJSONOfAnotherForm(_ place: String, _ form: JSON) throws {
    let sources = try sources(place, form)

    let found = Self.valuePlaces.contains(place) ? sources.values[place] : sources.checks?[place]
    #expect(found == form.text)
  }

  @Test(arguments: valuePlaces + checkPlaces)
  func thePermissionsHoldAPlainPathAsItIs(_ place: String) throws {
    let plain = try #require(TextPlace.all.first { $0.testDescription == place }).plainPath()

    let sources = try sources(place, nil)

    let found = Self.valuePlaces.contains(place) ? sources.values[place] : sources.checks?[place]
    #expect(found == plain)
  }

  @Test func thePermissionsHoldTheAlternativesOfTheRows() throws {
    let json = ManifestSamples.linked.replacing(["list", "rows"], with: ["$.tickets", "$"])
    let permissions = try decode(json).permissions

    #expect(permissions.linkSources?.values["list.rows"] == #"["$.tickets","$"]"#)
    #expect(permissions.lines.contains(#"  list.rows: ["$.tickets","$"]"#), "\(permissions.lines)")
  }
}

// MARK: - The rows of a list

@Suite struct ExtensionListRowsTests {
  @Test(
    arguments: [
      (["results": [1, 2]], [1, 2]), ([1, 2], [1, 2]), (["results": []], []), ([], []), (["results": .null], nil),
      (["results": "x"], nil), (["results": ["a": 1]], nil), (["rows": [1]], nil), (.null, nil), ("x", nil),
    ] as [(JSON, [JSON]?)])
  func theRowsAreTheListOrTheBareArray(_ answer: JSON, _ expected: [JSON]?) throws {
    let manifest = try decode(small.replacing(["list", "rows"], with: ["$.results", "$"]))

    #expect(rows(manifest, in: answer) == expected)
  }

  @Test(
    arguments: [
      (["tickets": [1]], [1]), (["tickets": []], []), ([1], nil), (["tickets": ["a": 1]], nil), ([:], nil),
    ] as [(JSON, [JSON]?)])
  func aPlainPathTakesOnlyItsOwnList(_ answer: JSON, _ expected: [JSON]?) throws {
    #expect(rows(try decode(small), in: answer) == expected)
  }

  @Test(
    arguments: [
      Named("no paths", []), Named("a text", ["text": "x"]), Named("a join", ["join": ["$.a"], "with": " "]),
      Named("a text among paths", ["$.a", ["text": "x"]]), Named("a list among paths", [["$.a"]]),
      Named("a wildcard among paths", ["$.a", "$.b[*]"]), Named("a number", 7), Named("null", .null),
    ] as [Named<JSON>])
  func rowsThatAreNotPathsAreRefused(_ rows: Named<JSON>) {
    expectRefused(small.replacing(["list", "rows"], with: rows.value), naming: "list.rows")
  }
}

// MARK: - Defaults

@Suite struct ExtensionSettingDefaultTests {
  private func manifest(_ value: JSON, type: JSON = "string") -> JSON {
    small.replacing(["settings"], with: [["key": "team", "label": "Team", "type": type, "default": value]])
  }

  @Test(
    arguments: ["infra", "https://us.example.com", "{item.id}", .string(String(repeating: "x", count: 2_000))] as [JSON]
  )
  func aDefaultOfOneLineDecodes(_ value: JSON) throws {
    #expect(try decode(manifest(value)).id == "acme.tickets")
  }

  @Test(
    arguments: [
      Named("empty", ""), Named("a number", 7), Named("true", true), Named("null", .null), Named("a list", ["infra"]),
      Named("two lines", "a\nb"), Named("an invisible character", "a\u{200B}"),
      Named("2,001 characters", .string(String(repeating: "x", count: 2_001))),
    ] as [Named<JSON>])
  func aDefaultThatNoSettingCanHoldIsRefused(_ value: Named<JSON>) {
    expectRefused(manifest(value.value), naming: "settings[0].default")
  }

  @Test(arguments: [" infra", "infra ", "e\u{301}"])
  func aDefaultFollowsTheRulesOfAUsersValue(_ value: String) {
    #expect(!ExtensionManifest.Setting.takes(value))
    expectRefused(manifest(.string(value)), naming: "settings[0].default")
  }

  /// The setting always has a value, so its use needs no `needs`.
  @Test func anOptionalSettingWithADefaultGoesWhereARequiredOneGoes() throws {
    func json(_ value: JSON?) -> JSON {
      small.replacing(
        ["settings"], with: [["key": "team", "label": "Team", "type": "string", "optional": true]]
      ).replacing(["settings", 0, "default"], with: value)
        .replacing(["list", "args"], with: ["team": "{setting.team}"])
        .replacing(["detail"], with: ["tool": "get_ticket", "args": ["team": "{setting.team}"]])
    }

    #expect(try decode(json("infra")).filled([:]) == ["team": "infra"])
    #expect(try decode(json("infra")).filled(["team": "ops"]) == ["team": "ops"])
    expectRefused(json(nil), naming: "setting.team")
  }

  /// The start of a link sent no such header, and an update then gave the optional setting a default.
  @Test func aLinksHeaderWithoutAValueStaysOutAfterTheSettingGetsADefault() throws {
    let json = full.replacing(["server", "headers"], with: ["X-Region": "{setting.region}"])
      .replacing(["settings", 1, "default"], with: "north")

    #expect(try decode(json).headers(isRead: false, ["setting.team": "infra"]) == [:])
  }

  @Test func aSecretSettingCanNotHaveADefault() {
    expectRefused(full.replacing(["settings", 2, "default"], with: "tok_FAKE"), naming: "settings[2].default")
  }
}

// MARK: - The item's identity

@Suite struct ExtensionItemIdentityTests {
  private static let hexId = "0a1b2c3d-0000-4000-8000-ABCDEF012345"

  private func manifest(_ keys: [String: JSON], in base: JSON = full) throws -> ExtensionManifest {
    try decode(keys.reduce(base) { $0.replacing(["item", .key($1.key)], with: $1.value) })
  }

  private static let newestFirst = full.replacing(["item", "newestFirst"], with: true)

  static let badKeys: [ManifestChange] = [
    .init("a pattern that Switchboard doesn't have", ["item", "idPattern"], "uuid", names: ["item.idPattern"]),
    .init("a pattern in capitals", ["item", "idPattern"], "HEX", names: ["item.idPattern"]),
    .init("a regex", ["item", "idPattern"], "[0-9]+", names: ["item.idPattern"]),
    .init("a pattern that is true", ["item", "idPattern"], true, names: ["item.idPattern"]),
    .init("a case rule that is text", ["item", "idIgnoresCase"], "true", names: ["item.idIgnoresCase"]),
    .init("a plain title that is text", ["item", "plainTitle"], "true", names: ["item.plainTitle"]),
    .init("an order that is text", ["item", "newestFirst"], "true", names: ["item.newestFirst"]),
    .init("an order without a time", ["item", "createdAt"], nil, names: ["item.newestFirst"], in: newestFirst),
    .init("hosts that are text", ["hostsMayRead"], "false", names: ["hostsMayRead"]),
    .init("hosts that are null", ["hostsMayRead"], .null, names: ["hostsMayRead"]),
  ]

  @Test(arguments: badKeys)
  func aKeyWithAnotherValueIsRefused(_ change: ManifestChange) throws {
    expectRefused(try change.manifest(), naming: change.named[0])
  }

  // MARK: Case

  @Test(arguments: [(true, "ab-12"), (false, "AB-12")])
  func aRowsIdIsInLowerCaseOnlyWhenTheCaseDoesNotCount(_ ignoresCase: Bool, _ id: String) throws {
    let manifest = try manifest(["idIgnoresCase": .bool(ignoresCase), "status": ["text": "{item.id}"]])

    let item = manifest.item(from: ["key": "AB-12", "summary": "x"])

    #expect(item?.id == id)
    #expect(item?.status == id, "a text gets the id as sbd keeps it")
  }

  @Test(arguments: [("ab-12", "AB-12"), ("AB-12", "ab-12"), ("aB-12", "Ab-12"), ("ab-12", "ab-12")])
  func anAnswerInAnotherCaseIsTheItemThatWasAskedFor(_ asked: String, _ answered: String) throws {
    let manifest = try manifest(["idIgnoresCase": true])
    let answer: JSON = ["key": .string(answered), "summary": "x", "state": "open"]

    #expect(try manifest.detail(id: asked, answer: answer, cached: nil).item.id == "ab-12")
    #expect(manifest.mark(id: asked, answer: answer) != nil)
  }

  @Test(arguments: [(true, "AB-13"), (false, "ab-12"), (true, "AB-1")])
  func anAnswerWithAnotherIdIsRefused(_ ignoresCase: Bool, _ answered: String) throws {
    let manifest = try manifest(["idIgnoresCase": .bool(ignoresCase)])
    let answer: JSON = ["key": .string(answered), "summary": "x", "state": "open"]

    let error = #expect(throws: APIError.self) { try manifest.detail(id: "AB-12", answer: answer, cached: nil) }

    #expect(error?.description.contains("another item") == true)
    #expect(manifest.mark(id: "AB-12", answer: answer) == nil)
  }

  // MARK: The pattern

  static let goodIds: [String] = [hexId, "a", "0", "-", "ABCDEF", String(repeating: "a", count: 64)]
  static let badIds: [String] = [
    String(repeating: "a", count: 65), "", "g", "0x1f", "ab cd", "ab/cd", "../ab", "ab\n", " ab", "ab\u{301}",
    "\u{FF11}", "\u{663}", "ab_cd", "ab.cd", "ab?x=1",
  ]

  /// The built-in tab checks a report's id with `isReportId`.
  @Test(arguments: goodIds.map { ($0, true) } + badIds.map { ($0, false) })
  func aRowStaysOnlyWithAnIdThatTheBuiltInTabTakes(_ id: String, _ stays: Bool) throws {
    let hex = try manifest(["idPattern": "hex"])
    let both = try manifest(["idPattern": "hex", "idIgnoresCase": true])
    let row: JSON = ["key": .string(id), "summary": "x"]

    #expect(SelfDriving.isReportId(id) == stays)
    #expect((hex.item(from: row) != nil) == stays)
    #expect((both.item(from: row) != nil) == stays)
  }

  @Test func withoutAPatternAnyValidIdNamesARow() throws {
    #expect(try manifest([:]).item(from: ["key": "T-12 z", "summary": "x"])?.id == "T-12 z")
  }

  // MARK: The short id

  @Test(arguments: [
    (hexId, "abcdef012345"), ("T-12", "t12"), ("a", "a"), ("acme/ledger#1234567890", "er1234567890"),
    ("\u{E9}\u{4E2D}-7", "7"), ("ABCDEFGHIJKLMN", "cdefghijklmn"),
  ])
  func theShortIdIsTheLast12LettersAndDigits(_ id: String, _ short: String) {
    #expect(ExtensionManifest.values(id: id, item: nil, settings: [:])["item.shortId"] == short)
  }

  // MARK: The plain title

  @Test(arguments: [
    ("fix(doors)!: Oil the hinge", "Oil the hinge"), ("Oil the hinge", "Oil the hinge"), ("fix:", "fix:"),
  ])
  func theHeadingIsThePlainTitleAndTheItemKeepsTheWholeOne(_ title: String, _ heading: String) throws {
    let answer: JSON = ["key": "T-1", "summary": .string(title)]
    let whole = try manifest([:]).detail(id: "T-1", answer: answer, cached: nil)
    let plain = try manifest(["plainTitle": true]).detail(id: "T-1", answer: answer, cached: nil)

    #expect(plain.item == whole.item)
    #expect((plain.heading ?? plain.item.title) == heading)
    #expect((whole.heading ?? whole.item.title) == title)
    #expect(WorkItems.cleaned(plain)?.heading == plain.heading)
  }

  @Test(arguments: [(.null, "T-1"), ("", ""), ("T-1", "T-1")] as [(JSON, String)])
  func anItemWithoutATitleGivesNeitherAHeadingNorASlug(_ title: JSON, _ shown: String) throws {
    let manifest = try ExtensionManifest(
      text: full.replacing(["item", "plainTitle"], with: true).replacing(
        ["start", "branch"], with: "t-{item.shortId}-{item.slug}"
      )
      .text)
    let item = try #require(manifest.item(from: ["key": "T-1", "summary": title]))

    #expect(item.title == shown)
    #expect(manifest.detail(of: item).heading == nil)
    #expect(manifest.branch(for: item, prefix: "") == "t-t1")
    #expect(manifest.sessionName(for: item, branch: "t-t1") == "t-t1")
  }

  @Test func anAlternativeForTheURLCountsOnlyWhenItIsAPlainHTTPSURL() throws {
    let fallback = "https://tickets.example.com/T-1"
    let manifest = try ExtensionManifest(
      text: full.replacing(["item", "url"], with: ["$.link", ["text": "https://tickets.example.com/{item.id}"]]).text)
    for (link, url) in [
      ("https://a.example.com/1", "https://a.example.com/1"), ("http://a.example.com/1", fallback),
      ("javascript:alert(1)", fallback), ("https://robin:pw@a.example.com/1", fallback), ("T-1", fallback),
      ("", fallback), (.null, fallback),
    ] as [(JSON, String)] {
      let row: JSON = ["key": "T-1", "summary": "x", "link": link]
      #expect(manifest.item(from: row)?.url == url, "\(link)")
    }
  }

  /// The answer has no title, so the heading comes from the row.
  @Test func theHeadingIsTheRowsWhenTheAnswerHasNoTitle() throws {
    let manifest = try manifest(["plainTitle": true])
    let row = try #require(manifest.item(from: ["key": "T-1", "summary": "fix: see: Oil"]))

    #expect(manifest.detail(of: row).heading == "see: Oil")
    #expect(try manifest.detail(id: "T-1", answer: ["key": "T-1"], cached: row).heading == "see: Oil")
  }

  @Test func theHeadingIsCleanedAsATitleIs() throws {
    let title = "fix: Oil\u{1B}[31m the\nhinge " + String(repeating: "x", count: 600)
    let detail = try manifest(["plainTitle": true]).detail(
      id: "T-1", answer: ["key": "T-1", "summary": .string(title)], cached: nil)

    let heading = try #require(WorkItems.cleaned(detail)?.heading)

    #expect(heading.hasPrefix("Oil the hinge x"), "\(heading)")
    #expect(heading.unicodeScalars.count <= 500)
  }

  // MARK: The order

  /// Ids and times of rows in one rank. The two at 10:00 are one time in two zones.
  private static let times: [(id: String, createdAt: JSON?)] = [
    ("c", "2026-11-01T10:00:00Z"), ("none-b", nil), ("a", "2026-11-01T12:00:00+02:00"), ("bad", "yesterday"),
    ("newest", "2026-11-30T00:00:00Z"), ("none-a", .null), ("ms", "2026-11-01T10:00:00.250Z"), ("empty", ""),
    ("oldest", "2025-01-01T00:00:00Z"), ("number", 1_793_527_200),
  ]

  private func rows(_ priority: JSON, _ prefix: String = "") -> [JSON] {
    Self.times.map {
      JSON.object(["key": .string(prefix + $0.id), "summary": "x", "priority": priority])
        .replacing(["created"], with: $0.createdAt)
    }
  }

  @Test func withinARankTheNewestComesFirstThenTheId() throws {
    let manifest = try manifest(["newestFirst": true])
    let items = rows("low").compactMap { manifest.item(from: $0) }
    let expected = ["newest", "ms", "a", "c", "oldest", "bad", "empty", "none-a", "none-b", "number"]

    #expect(shown(manifest, items).map(\.id) == expected)
    #expect(shown(manifest, items.reversed()).map(\.id) == expected)
  }

  @Test func theRankComesBeforeTheAge() throws {
    let manifest = try manifest(["newestFirst": true])
    let old: JSON = ["key": "old-high", "summary": "x", "priority": "high", "created": "2020-01-01T00:00:00Z"]
    let new: JSON = ["key": "new-none", "summary": "x", "created": "2026-12-30T00:00:00Z"]
    let items = ([new] + rows("low") + [old]).compactMap { manifest.item(from: $0) }

    let ids = shown(manifest, items).map(\.id)

    #expect(ids.first == "old-high" && ids.last == "new-none", "\(ids)")
  }

  @Test func theOrderIsTheBuiltInTabs() throws {
    let priorities = ["P0", "P1", "P2", "P3", "P4"]
    let manifest = try decode(
      small.replacing(["item", "newestFirst"], with: true).replacing(["item", "createdAt"], with: "$.created")
        .replacing(
          ["item", "rank"], with: ["value": "$.priority", "order": .array(priorities.map(JSON.string))]))
    let answers = [JSON.null, "P9", "P2", "P0", "P4"].flatMap { rows($0, ($0.string ?? "none") + "-") }

    let items = answers.compactMap { manifest.item(from: $0) }
    let reports = answers.map {
      InboxReport(
        id: $0["key"]?.string ?? "", title: "x", priority: $0["priority"]?.string,
        createdAt: $0["created"]?.string, posthogURL: "")
    }

    #expect(items.count == reports.count)
    #expect(shown(manifest, items).map(\.id) == SelfDriving.sorted(reports).map(\.id))
  }

  @Test func withoutNewestFirstTheServersOrderStays() throws {
    let manifest = try manifest([:])
    let items = rows("low").compactMap { manifest.item(from: $0) }

    #expect(shown(manifest, items) == items)
  }
}
