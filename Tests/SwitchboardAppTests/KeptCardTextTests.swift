import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// What takes card 1 of session `a` away before the user sends the text.
private enum ClosedCard: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case prompt, decision, newerPermission, newerQuestion, noCards

  func session() throws -> SessionSummary {
    switch self {
    case .prompt: return prompted(needsItem("a"))
    case .decision: return listed("a")
    case .newerPermission: return try carded(needsItem("a"), kind: .permission, card: 2)
    case .newerQuestion: return try asking(card: 2)
    case .noCards: return needsItem("a")
    }
  }

  var testDescription: String { rawValue }
}

/// Session `a` with a question card that asks "Question N?" under "Header N" for each of `count` questions.
private func asking(_ count: Int = 1, card id: Int64 = 1) throws -> SessionSummary {
  var s = try carded(needsItem("a"), kind: .question, card: id)
  let options: [Question.Option] = try JSONCoding.convert(
    [["label": "Yes"], ["label": "No"]], to: [Question.Option].self)
  s.cards[0].questions = (1...count).map {
    Question(question: "Question \($0)?", header: "Header \($0)", options: options, multiSelect: false)
  }
  return s
}

private func permission(card id: Int64 = 1) throws -> SessionSummary {
  var s = try carded(needsItem("a"), kind: .permission, card: id)
  s.cards[0].input = ["command": "touch x"]
  return s
}

/// Text that the user typed on a prompt card and did not send, after the card closes.
@MainActor
@Suite struct KeptCardTextTests {
  private let gone = prompted(needsItem("a"))

  private func apply(_ s: SessionSummary, to model: BoardModel) { model.apply(.success([s]), followups: nil) }

  @Test(arguments: ClosedCard.allCases)
  private func aMessageStaysHoweverItsCardCloses(_ closed: ClosedCard) throws {
    let s = try permission()
    let model = appliedModel([s])
    model.draft(for: s.cards[0]).message = "Use the staging key"
    apply(s, to: model)
    try #require(model.keptDrafts.isEmpty)

    let next = try closed.session()
    apply(next, to: model)

    #expect(
      model.keptDrafts == [
        KeptDraft(
          key: MessageDrafts.cardMessageKey(s.cards[0]), kind: .cardMessage, session: "a",
          text: "Use the staging key", label: "Claude wanted to use Bash", question: "touch x")
      ])
    if let card = next.cards.first {
      #expect(model.draft(for: card).message.isEmpty)
      #expect(model.draft(for: card).typed.allSatisfy { $0.isEmpty })
    }
  }

  @Test(arguments: ClosedCard.allCases)
  private func eachTypedAnswerStaysHoweverItsCardCloses(_ closed: ClosedCard) throws {
    let s = try asking(3)
    let model = appliedModel([s])
    model.draft(for: s.cards[0]).typed[0].text = "First"
    model.draft(for: s.cards[0]).typed[1].text = " \n"
    model.draft(for: s.cards[0]).typed[2].text = "Third"
    apply(s, to: model)
    try #require(model.keptDrafts.isEmpty)

    apply(try closed.session(), to: model)

    #expect(model.keptDrafts.map(\.kind) == [.cardAnswer, .cardAnswer])
    #expect(model.keptDrafts.map(\.text) == ["First", "Third"])
    #expect(model.keptDrafts.map(\.label) == ["Header 1", "Header 3"])
    #expect(model.keptDrafts.map(\.question) == ["Question 1?", "Question 3?"])
  }

  /// A decision's label falls back to its number. A card's id is no such number.
  @Test func aQuestionWithoutAHeaderHasNoLabel() throws {
    var s = try asking()
    s.cards[0].questions[0].header = nil
    let model = appliedModel([s])
    model.draft(for: s.cards[0]).typed[0].text = "Neither"

    apply(gone, to: model)

    #expect(model.keptDrafts.map(\.label) == [nil])
    #expect(model.keptDrafts.map(\.question) == ["Question 1?"])
  }

  @Test func aCardThatComesBackShowsItsTextInItsFieldAgain() throws {
    let s = try permission()
    let model = appliedModel([s])
    model.draft(for: s.cards[0]).message = "Use the staging key"
    apply(gone, to: model)
    try #require(model.keptDrafts.count == 1)

    apply(s, to: model)

    #expect(model.keptDrafts.isEmpty)
    #expect(model.draft(for: s.cards[0]).message == "Use the staging key")
  }

  @Test func aSessionThatLeavesDropsItsText() throws {
    let s = try permission()
    let model = appliedModel([s])
    model.draft(for: s.cards[0]).message = "Use the staging key"
    apply(gone, to: model)

    model.apply(.success([listed("b")]), followups: nil)
    apply(gone, to: model)

    #expect(model.keptDrafts.isEmpty)
  }

  @Test(
    arguments: [
      ("Bash", ["command": "make a\nmake b"], "make a make b"),
      ("Bash", ["command": " \n"], "``"),
      (
        "Edit", ["file_path": "/r/a.swift", "new_string": "b"],
        #"Edit a.swift: { "file_path" : "/r/a.swift", "new_string" : "b" }"#
      ),
      (
        "Write", ["file_path": "/r/a.swift", "content": .string(String(repeating: "x", count: 5_000))],
        #"Write a.swift: { "content" : "\#(String(repeating: "x", count: 184))…"#
      ),
      ("Write", ["file_path": "/r/plan.md", "content": "# Move the cache"], "Write plan.md: # Move the cache"),
      (
        "ExitPlanMode", ["plan": "# Move the cache\n\nFirst, copy it."],
        "ExitPlanMode: # Move the cache First, copy it."
      ),
      ("ExitPlanMode", ["plan": "\n\n"], "ExitPlanMode"),
      ("mcp__github__create_issue", ["title": "Bug"], #"github create issue: { "title" : "Bug" }"#),
    ] as [(String, JSON, String)])
  func aKeptMessageNamesWhatItsCardAsked(_ tool: String, _ input: JSON, _ asked: String) throws {
    var s = try permission()
    s.cards[0].tool = tool
    s.cards[0].input = input
    s.cards[0].permissionMode = "plan"
    s.cards[0].summary = Attention.toolSummary(tool, input)
    let model = appliedModel([s])
    model.draft(for: s.cards[0]).message = "Wait"

    apply(gone, to: model)

    #expect(model.keptDrafts.map(\.question) == [asked])
  }

  @Test func aKeptMessageShowsOnlyTheStartOfALongCall() throws {
    var s = try permission()
    s.cards[0].input = ["command": .string(String(repeating: "x", count: 5_000))]
    let model = appliedModel([s])
    model.draft(for: s.cards[0]).message = "Wait"

    apply(gone, to: model)

    #expect(model.keptDrafts.first?.question?.count == 200)
  }

  // MARK: Answers

  @Test(arguments: [false, true])
  func aTextThatAnAnswerSentIsNotKept(_ closesFirst: Bool) async throws {
    for s in [try permission(), try asking(3)] {
      let (model, release, requests) = heldModel([s])
      let card = s.cards[0]
      let draft = model.draft(for: card)
      if card.kind == .permission {
        draft.message = " Use the staging key\n"
        model.answer(card, behavior: "deny", message: "Use the staging key")
      } else {
        draft.typed[0].text = " First\n"
        draft.typed[2].text = " Third\n"
        model.answer(card, answers: ["First", "Yes", "Third"])
      }
      await settle { requests.value == 1 }
      if closesFirst { apply(gone, to: model) }

      release.signal()
      await settle { model.answering.isEmpty }
      apply(gone, to: model)

      #expect(model.keptDrafts.isEmpty)
    }
  }

  @Test func aTextThatTheUserChangedAfterTheAnswerIsKept() async throws {
    let s = try permission()
    let (model, release, requests) = heldModel([s])
    let draft = model.draft(for: s.cards[0])
    draft.message = "Use the staging key"
    model.answer(s.cards[0], behavior: "deny", message: "Use the staging key")
    await settle { requests.value == 1 }
    draft.message = "Use the staging key, not prod"

    release.signal()
    await settle { model.answering.isEmpty }

    #expect(model.keptDrafts.map(\.text) == ["Use the staging key, not prod"])
  }

  @Test func aRefusedAnswerKeepsTheText() async throws {
    let s = try permission()
    let (model, _) = recordingModel([s]) { _, _ in "the card closed" }
    model.draft(for: s.cards[0]).message = "Use the staging key"
    model.answer(s.cards[0], behavior: "deny", message: "Use the staging key")
    await settle { model.answering.isEmpty && model.cardErrors[1] != nil }
    #expect(model.draft(for: s.cards[0]).message == "Use the staging key")

    apply(gone, to: model)

    #expect(model.keptDrafts.map(\.text) == ["Use the staging key"])
  }

  /// Neither answer sends the text, so only the user drops it.
  @Test func anAnswerThatLeavesTheTextOutKeepsIt() async throws {
    let allowed = try permission()
    let (model, _) = recordingModel([allowed])
    model.draft(for: allowed.cards[0]).message = "Use the staging key"
    model.answer(allowed.cards[0], behavior: "allow")
    await settle { model.answering.isEmpty }
    #expect(model.keptDrafts.map(\.text) == ["Use the staging key"])

    let asked = try asking()
    let (other, _) = recordingModel([asked])
    other.draft(for: asked.cards[0]).typed[0].text = "Neither"
    other.answer(asked.cards[0], answers: ["Yes"])
    await settle { other.answering.isEmpty }
    #expect(other.keptDrafts.map(\.text) == ["Neither"])
  }

  // MARK: A relaunch

  @Test func theTextSurvivesARelaunchWithItsCardOpenOrClosed() async throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let s = try asking()
    let first = launched(folder, s)
    first.draft(for: s.cards[0]).typed[0].text = "Neither"
    await settle {
      (try? String(contentsOfFile: "\(folder)/drafts.json", encoding: .utf8))?.contains("Neither") == true
    }

    let open = launched(folder, s)
    #expect(open.draft(for: s.cards[0]).typed[0].text == "Neither")
    #expect(open.keptDrafts.isEmpty)

    let closed = launched(folder, gone)
    #expect(closed.keptDrafts.map(\.text) == ["Neither"])
    #expect(closed.keptDrafts.map(\.label) == ["Header 1"])
    #expect(closed.keptDrafts.map(\.question) == ["Question 1?"])
  }

  // MARK: What the user sees

  /// The text is in an object of its own, whose changes must still redraw the card.
  @Test func typingAnAnswerTurnsOnSend() async throws {
    let s = try asking()
    let model = appliedModel([s])
    let hosted = HostedView(CardList(cards: s.cards).environmentObject(model).frame(width: 700))
    func sends() -> Bool? {
      hosted.currentElements().button("Send")?.isEnabled
    }
    try #require(sends() == false)

    model.draft(for: s.cards[0]).typed[0].text = "Neither"
    await settle { sends() == true }

    #expect(sends() == true)
  }

  /// Typed text wins over a pick, so text that stayed would be sent instead of the option.
  @Test func aPickClearsOnlyItsOwnQuestionsText() async throws {
    let s = try asking(2)
    let model = appliedModel([s])
    let draft = model.draft(for: s.cards[0])
    draft.typed[0].text = "First"
    draft.typed[1].text = "Second"
    let hosted = HostedView(CardList(cards: s.cards).environmentObject(model).frame(width: 700))

    // Each question has a "No", and the first question's comes first.
    #expect(try #require(hosted.elements.button("No")).press())
    await settle { draft.picks[0] == ["No"] }

    #expect(draft.picks == [0: ["No"]])
    #expect(draft.typed.map(\.text) == ["", "Second"])
  }

  @Test func theInboxShowsEachTextWithCopyAndDiscard() async throws {
    let model = appliedModel([try permission()])
    model.draft(for: try permission().cards[0]).message = "Put it in __init__.py"
    apply(try asking(card: 2), to: model)
    model.draft(for: try asking(card: 2).cards[0]).typed[0].text = "Neither"
    apply(gone, to: model)

    let hosted = HostedView(KeptDraftsSection(session: gone).environmentObject(model).frame(width: 700))
    let labels = hosted.elements.map(\.label)

    #expect(hosted.staticTexts("Put it in __init__.py").count == 1)
    #expect(hosted.staticTexts("Your typed message for Claude. This permission prompt is closed.").count == 1)
    #expect(hosted.staticTexts("Your typed answer. This question is closed.").count == 1)
    #expect(labels.contains("Copy typed message: Claude wanted to use Bash, touch x"))
    #expect(labels.contains("Copy typed answer: Header 1, Question 1?"))

    let discard = hosted.elements.button("Discard typed message: Claude wanted to use Bash, touch x")
    #expect(try #require(discard).press())
    #expect(model.keptDrafts.map(\.text) == ["Neither"])
  }

  /// The header can be missing, and questions can share one.
  @Test(arguments: [nil, "Deployment"])
  func eachButtonNamesTheTextThatItActsOn(_ header: String?) throws {
    var s = try asking(2)
    s.cards[0].questions[0].header = header
    s.cards[0].questions[1].header = header
    s.cards += try [2, 3].map { try cardFixture($0, session: "a", kind: .permission) }
    s.cards[1].input = ["command": "make a"]
    s.cards[2].input = ["command": "make b"]
    let model = appliedModel([s])
    for field in model.draft(for: s.cards[0]).typed { field.text = "Neither" }
    for card in s.cards.dropFirst() { model.draft(for: card).message = "Use the staging key" }
    apply(gone, to: model)

    let hosted = HostedView(KeptDraftsSection(session: gone).environmentObject(model).frame(width: 700))
    let prefix = header.map { "\($0), " } ?? ""
    let discards = hosted.elements.map(\.label).filter { $0.hasPrefix("Discard") }

    #expect(
      Set(discards) == [
        "Discard typed answer: \(prefix)Question 1?", "Discard typed answer: \(prefix)Question 2?",
        "Discard typed message: Claude wanted to use Bash, make a",
        "Discard typed message: Claude wanted to use Bash, make b",
      ])
  }
}
