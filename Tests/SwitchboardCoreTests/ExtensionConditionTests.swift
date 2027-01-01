import Foundation
import Testing

@testable import SwitchboardCore

/// Manifests whose start and first action, `close`, need the state "open".
enum ConditionSamples {
  private static let when: JSON = ["path": "$.state", "equals": "open"]
  static let note = "Switchboard holds {item.id} at {item.url} for {setting.team}."

  static let full = ManifestSamples.full.replacing(["start", "when"], with: when)
    .replacing(["start", "note"], with: .string(note))
    .replacing(["actions", 0, "when"], with: when)
    .replacing(["actions", 0, "result"], with: ["url": "$.task_url", "problem": "$.run_error"])
}

private func decode(_ json: JSON) throws -> ExtensionManifest { try ExtensionManifest(text: json.text) }

private func detail(
  _ state: JSON?, _ json: JSON = ConditionSamples.full, cached: WorkItem? = nil
) throws -> WorkItemDetail {
  try decode(json).detail(
    id: "T-12", answer: ManifestSamples.ticket.replacing(["state"], with: state), cached: cached)
}

/// Why sbd refuses the action `close` in the detail, or nil when its condition holds.
private func closeRefusal(_ detail: WorkItemDetail) -> String? { detail.actionRefusals?["close"] }

// MARK: - The state of an item

@Suite struct ExtensionConditionTests {
  @Test func theStateThatTheManifestNamesRefusesNothing() throws {
    let detail = try detail("open")

    #expect(detail.startRefusal == nil)
    #expect(closeRefusal(detail) == nil)
  }

  @Test(
    arguments: [
      ("doing", "doing"), ("Open", "Open"), ("open ", "open"), ("opened", "opened"), (7, "7"), (true, "true"),
    ] as [(JSON, String)])
  func anotherStateIsRefusedByItsName(_ state: JSON, _ named: String) throws {
    let detail = try detail(state)

    for refusal in [detail.startRefusal, closeRefusal(detail)] {
      #expect(refusal?.contains(named) == true, "\(refusal ?? "no refusal")")
    }
  }

  /// sbd can't show that the condition holds, so it doesn't.
  @Test(arguments: [nil, .null, "", ["name": "open"], ["open"]] as [JSON?])
  func aStateThatSbdCannotReadIsRefused(_ state: JSON?) throws {
    let detail = try detail(state)

    for refusal in [detail.startRefusal, closeRefusal(detail)] {
      #expect(refusal?.contains("no known state") == true, "\(refusal ?? "no refusal")")
    }
  }

  /// The list can be minutes old, so only the detail's answer counts.
  @Test func theStateOfTheCachedRowDoesNotCount() throws {
    let row = try #require(try decode(ConditionSamples.full).item(from: ManifestSamples.ticket))
    try #require(row.status == "open")

    let detail = try detail(nil, cached: row)

    #expect(detail.startRefusal != nil)
    #expect(closeRefusal(detail) != nil)
  }

  @Test func theStartAndEachActionHaveConditionsOfTheirOwn() throws {
    let json = ConditionSamples.full.replacing(["start", "when", "equals"], with: "doing")

    let open = try detail("open", json)
    let doing = try detail("doing", json)

    #expect(open.startRefusal != nil && closeRefusal(open) == nil)
    #expect(doing.startRefusal == nil && closeRefusal(doing) != nil)
    #expect(open.actionRefusals?["bump"] == nil && doing.actionRefusals?["bump"] == nil, "bump has no condition")
  }

  @Test func aRefusedItemKeepsItsHolder() throws {
    let answer = ManifestSamples.ticket.replacing(["state"], with: "doing").replacing(["owner"], with: "Ana")

    let detail = try decode(ConditionSamples.full).detail(id: "T-12", answer: answer, cached: nil)

    #expect(detail.holder?.name == "Ana")
    #expect(detail.startRefusal != nil)
  }

  /// Anyone with access to the tracker can write the state.
  @Test func aRefusalSurvivesTheCleaningOnOneLine() throws {
    let detail = try #require(WorkItems.cleaned(try detail("shut\n\u{1B}[31mnow")))

    for refusal in [detail.startRefusal, closeRefusal(detail)] {
      let refusal = try #require(refusal)
      #expect(refusal.contains("shut"), "\(refusal)")
      #expect(!refusal.contains("\n") && !refusal.contains("\u{1B}"), "\(refusal)")
    }
  }

  @Test(arguments: [ManifestSamples.full, ManifestSamples.small])
  func withoutTheKeysNoStateIsRefused(_ json: JSON) throws {
    for state in ["doing", nil] as [JSON?] {
      let detail = try detail(state, json)

      #expect(detail.startRefusal == nil)
      #expect(detail.actionRefusals == nil)
    }
  }

  // MARK: Refused manifests

  private static let base = ConditionSamples.full
  private static let result: [ManifestStep] = ["actions", 0, "result"]

  static let refusedConditions: [ManifestChange] =
    refused(at: ["start", "when"], "start.when") + refused(at: ["actions", 0, "when"], "actions[0].when")

  private static func refused(at when: [ManifestStep], _ place: String) -> [ManifestChange] {
    let changes: [(name: String, path: [ManifestStep], value: JSON?, named: String)] = [
      ("without a path", ["path"], nil, "\(place).path"), ("without a value", ["equals"], nil, "\(place).equals"),
      ("with a number", ["equals"], 7, "\(place).equals"), ("with a wildcard", ["path"], "$.a[*]", "\(place).path"),
      ("with alternatives", ["path"], ["$.state", "$.phase"], "\(place).path"),
      ("with an unknown key", ["surprise"], 1, "surprise"), ("as a path", [], "$.state", place),
      ("as a list", [], [], place),
    ]
    return changes.map { ManifestChange("\(place) \($0.name)", when + $0.path, $0.value, names: [$0.named], in: base) }
  }

  static let refusedResults: [ManifestChange] = [
    .init("a result without a URL", result + ["url"], nil, names: ["result.url"], in: base),
    .init("a result with a bad URL path", result + ["url"], "task_url", names: ["result.url"], in: base),
    .init("a result with a URL as a text", result + ["url"], ["text": "x"], names: ["result.url"], in: base),
    .init("a result with a bad problem path", result + ["problem"], "$.a[*]", names: ["result.problem"], in: base),
    .init("a result with an unknown key", result + ["surprise"], 1, names: ["surprise"], in: base),
    .init("a result as a path", result, "$.task_url", names: ["result"], in: base),
  ]

  static let refusedNotes: [ManifestChange] = [
    .init("a note that is a number", ["start", "note"], 7, names: ["start.note"], in: base),
    .init("an empty note", ["start", "note"], "", names: ["start.note"], in: base),
    .init("a note of spaces", ["start", "note"], " \n ", names: ["start.note"], in: base),
    .init("a note with an invisible character", ["start", "note"], "a\u{202E}b", names: ["start.note"], in: base),
  ]

  /// Without a detail tool, sbd has no fresh read of the item to check.
  static let withoutADetail: [ManifestChange] = [
    .init(
      "a start's condition without a detail tool", ["detail"], nil, names: ["start.when", "detail"],
      in: base.replacing(["actions", 0, "when"], with: nil)),
    .init(
      "an action's condition without a detail tool", ["detail"], nil, names: ["actions[0].when", "detail"],
      in: base.replacing(["start", "when"], with: nil)),
  ]

  @Test(arguments: refusedConditions + refusedResults + refusedNotes + withoutADetail)
  func aManifestThatSbdCannotFollowIsRefused(_ change: ManifestChange) throws {
    let json = try change.manifest()

    let error = #expect(throws: APIError.self) { _ = try decode(json) }

    for name in change.named {
      #expect(error?.description.contains(name) == true, "\(error?.description ?? "accepted")")
    }
  }

  @Test(arguments: [
    ManifestChange("every key", ["version"], "2.0.0", in: base),
    ManifestChange("a result without a problem", result + ["problem"], nil, in: base),
    ManifestChange(
      "a result and a note without a detail tool", ["detail"], nil,
      in: base.replacing(["start", "when"], with: nil).replacing(["actions", 0, "when"], with: nil)),
  ])
  func aManifestWithTheKeysIsAccepted(_ change: ManifestChange) throws {
    #expect(try decode(change.manifest()).id == "acme.tickets")
  }

  /// `start.prompt` has no limit of its own, and neither does the note.
  @Test func aNoteCanHaveManyLinesAndBeLong() throws {
    let note = String(repeating: "Never close it.\n", count: 1_000)

    #expect(try decode(Self.base.replacing(["start", "note"], with: .string(note))).note == note)
  }

  // MARK: The approval

  /// A manifest without a link has no takeover, so its line promises no exception.
  @Test func theLineOfAStartsConditionNamesATakeoverOnlyWhenThereIsOne() throws {
    let when: JSON = ["path": "$.state", "equals": "open"]
    for (json, takesOver) in [(ManifestSamples.full, false), (ManifestSamples.linked, true)] {
      let manifest = try decode(json.replacing(["start", "when"], with: when))
      let line = try #require(manifest.permissions.lines.first { $0.contains("what an item needs") })

      #expect(manifest.takesOver == takesOver)
      #expect(line.contains("take the item over") == takesOver, "\(line)")
    }
  }

  @Test func theLinesShowEachConditionTheResultAndTheNote() throws {
    let lines = try decode(Self.base.replacing(["start", "when", "path"], with: "$.phase")).permissions.lines

    for texts in [["$.phase", "open"], ["$.state", "open"], ["$.task_url"], ["$.run_error"], [ConditionSamples.note]] {
      #expect(lines.contains { line in texts.allSatisfy { line.contains($0) } }, "\(texts): \(lines)")
    }
  }

  @Test func theLinesShowTheNoteOfALinkToo() throws {
    let json = ManifestSamples.linked.replacing(["start", "note"], with: .string(ConditionSamples.note))

    #expect(try decode(json).permissions.lines.contains { $0.contains(ConditionSamples.note) })
  }
}

// MARK: - The answer of an action

@Suite struct ExtensionActionResultTests {
  private static let task = "https://tickets.example.com/tasks/1"

  private func result(_ answer: JSON) throws -> WorkItemActionResult? {
    try decode(ConditionSamples.full).actionResult(of: "close", in: answer)
  }

  @Test(
    arguments: [
      (["task_url": .string(task)], nil), (["task_url": .string(task), "run_error": .null], nil),
      (["task_url": .string(task), "run_error": ""], nil),
      (["task_url": .string(task), "run_error": "No agent is free"], "No agent is free"),
    ] as [(JSON, String?)])
  func anAnswerGivesTheURLAndTheProblem(_ answer: JSON, _ problem: String?) throws {
    #expect(try result(answer) == WorkItemActionResult(url: Self.task, problem: problem))
  }

  /// The tool answered, so the action can have run.
  @Test(
    arguments: [
      [:], ["task_url": .null], ["task_url": ""], ["task_url": 7], ["task_url": ["https://tickets.example.com"]],
      ["task_url": "http://tickets.example.com/tasks/1"], ["task_url": "javascript:alert(1)"],
      ["task_url": "file:///etc/passwd"], ["task_url": "https://robin@tickets.example.com/tasks/1"],
      ["task_url": "https://robin:pw@tickets.example.com/tasks/1"], ["task_url": "/tasks/1"], ["task_url": "https://"],
      ["task_url": "https://tickets.example.com/\u{202E}1"],
      ["task_url": .string("https://tickets.example.com/" + String(repeating: "a", count: 10_000))],
      ["run_error": "No agent is free"], "Started.", .null,
    ] as [JSON])
  func anAnswerWithoutAPlainURLSaysThatTheActionMayHaveRun(_ answer: JSON) throws {
    let error = #expect(throws: APIError.self) { _ = try result(answer) }

    #expect(error?.description.contains("may have run") == true, "\(error?.description ?? "accepted")")
  }

  @Test func anAnswerWithoutAURLNamesTheProblemOnOneLine() throws {
    let error = #expect(throws: APIError.self) { _ = try result(["run_error": "No agent\n\u{1B}[31mis free"]) }

    let text = try #require(error?.description)
    #expect(text.contains("may have run") && text.contains("No agent is free"), "\(text)")
    #expect(!text.contains("\n") && !text.contains("\u{1B}"), "\(text)")
  }

  @Test func theProblemIsOneLineWithoutTerminalCodes() throws {
    let answer: JSON = ["task_url": .string(Self.task), "run_error": "No agent\n\u{1B}[31mis free"]

    let problem = try #require(try result(answer)?.problem)

    #expect(problem.contains("No agent") && problem.contains("is free"), "\(problem)")
    #expect(!problem.contains("\n") && !problem.contains("\u{1B}"), "\(problem)")
  }

  @Test func anActionWithoutAResultHasNone() throws {
    let answer: JSON = ["task_url": .string(Self.task), "url": .string(Self.task)]

    #expect(try decode(ConditionSamples.full).actionResult(of: "bump", in: answer) == nil)
    #expect(try decode(ManifestSamples.full).actionResult(of: "close", in: answer) == nil)
  }
}
