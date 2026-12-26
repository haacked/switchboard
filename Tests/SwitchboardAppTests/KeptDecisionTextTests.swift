import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// How a session stops showing the decisions of `summary:1`, which no answer has opened as a list.
enum LostDecisions: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case prompt, newRef, permissionCard, questionCard, rule, duePause, operatorQuestion, sent

  func session() throws -> SessionSummary {
    var s = listed("a")
    switch self {
    case .prompt: return prompted(s)
    case .newRef: return listed("a", ref: "summary:2")
    case .permissionCard: return try carded(s, kind: .permission)
    case .questionCard: return try carded(s, kind: .question)
    case .rule:
      s.triage = failedCIItem
    case .duePause: return pausedItem("a", state: .needsYou, due: .reminder)
    case .operatorQuestion: s.triage = operatorQuestionItem
    case .sent: s.decisionsSent = true
    }
    return s
  }

  var testDescription: String { rawValue }
}

/// The session once the first answer opened the list of `summary:1`.
private func opened(_ s: SessionSummary = listed("a")) -> SessionSummary {
  var s = s
  s.decisions = DecisionList(decisions: [1, 2, 3].map(yesNoDecision), ref: "summary:1")
  return s
}

@MainActor private func answer(_ model: BoardModel, ref: String = "summary:1") -> MessageField.Draft {
  model.otherAnswerDraft(session: "a", ref: ref, decision: 2, about: yesNoDecision(2))
}

@MainActor private func question(_ model: BoardModel, ref: String = "summary:1") -> MessageField.Draft {
  model.askDraft(session: "a", ref: ref, decision: 2, about: yesNoDecision(2))
}

/// Text that the user typed on a decision and did not send, after the Inbox item stops showing the decision.
@MainActor
@Suite struct KeptDecisionTextTests {
  private let answerKey = MessageDrafts.otherAnswerKey(session: "a", ref: "summary:1", decision: 2)
  private let askKey = MessageDrafts.askKey(session: "a", ref: "summary:1", decision: 2)

  /// A model whose session `a` shows `s`, with both fields of decision 2 filled in.
  private func typedModel(_ s: SessionSummary = listed("a")) -> BoardModel {
    let model = appliedModel([s])
    answer(model).text = "Call it task"
    question(model).text = "why not B?"
    return model
  }

  private func apply(_ s: SessionSummary, to model: BoardModel) { model.apply(.success([s]), followups: nil) }

  @Test(arguments: LostDecisions.allCases)
  func typedTextStaysHoweverItsDecisionsGo(_ loss: LostDecisions) throws {
    let model = typedModel()
    let (answerField, questionField) = (answer(model), question(model))
    try #require(model.keptDrafts.isEmpty)

    apply(try loss.session(), to: model)

    #expect(answer(model) === answerField)
    #expect(question(model) === questionField)
    let label = "Decision 2: Header 2"
    #expect(
      model.keptDrafts == [
        KeptDraft(
          key: askKey, kind: .question, session: "a", text: "why not B?", label: label, question: "Question 2?"),
        KeptDraft(
          key: answerKey, kind: .answer, session: "a", text: "Call it task", label: label, question: "Question 2?"),
      ])
  }

  /// A later list's decision 2 asks something else.
  @Test func aNewerListsFieldsStartEmpty() {
    let model = typedModel()

    apply(listed("a", ref: "summary:2"), to: model)

    #expect(answer(model, ref: "summary:2").text.isEmpty)
    #expect(question(model, ref: "summary:2").text.isEmpty)
  }

  /// sbd leaves the open list out while an Operator question or a due pause leads the item.
  @Test(arguments: [LostDecisions.operatorQuestion, .duePause])
  func anOpenListThatComesBackShowsTheTextInItsFieldsAgain(_ loss: LostDecisions) throws {
    let model = typedModel(opened())
    let field = answer(model)
    apply(try loss.session(), to: model)
    try #require(model.keptDrafts.count == 2)

    apply(opened(), to: model)

    #expect(model.keptDrafts.isEmpty)
    #expect(answer(model) === field)
    #expect(field.text == "Call it task")
    #expect(question(model).text == "why not B?")
  }

  /// How the Inbox stops drawing the steps of a list that an answer opened. sbd still lists the open list.
  enum HiddenSteps: String, CaseIterable, CustomTestStringConvertible, Sendable {
    case runningTurn, permissionCard, questionCard, failedRemoval, duePause, waiting, readyForReview, done, stale

    func session() throws -> SessionSummary {
      var s = opened()
      func moved(to state: AttentionState) -> SessionSummary {
        s.state = state
        s.triage = nil
        return s
      }
      switch self {
      case .runningTurn: return prompted(s)
      case .permissionCard: return try carded(s, kind: .permission)
      case .questionCard: return try carded(s, kind: .question)
      case .failedRemoval: s.removal = removalSession("a", .failed).removal
      case .duePause: s.pauseDue = .reminder
      case .waiting: return moved(to: .waiting)
      case .readyForReview: return moved(to: .readyForReview)
      case .done: return moved(to: .done)
      case .stale: return moved(to: .stale)
      }
      return s
    }

    var testDescription: String { rawValue }
  }

  /// The text shows in its field while the Inbox draws the steps, and under Unsent text otherwise.
  @Test(arguments: HiddenSteps.allCases)
  func anOpenListWhoseStepsAreHiddenShowsItsTextUntilTheyComeBack(_ hidden: HiddenSteps) throws {
    let model = typedModel(opened())
    let field = answer(model)
    try #require(model.keptDrafts.isEmpty)

    apply(try hidden.session(), to: model)
    #expect(model.keptDrafts.map(\.text) == ["why not B?", "Call it task"])

    apply(opened(), to: model)
    #expect(model.keptDrafts.isEmpty)
    #expect(answer(model) === field)
    #expect(field.text == "Call it task")
  }

  // MARK: Text that sbd already has

  struct Recorded: CustomTestStringConvertible, Sendable {
    var name: String
    var answers: [DecisionAnswer] = []
    var exchanges: [DecisionExchange] = []
    var marked: [KeptDraft.Kind]
    var testDescription: String { name }
  }

  /// The app can miss sbd's reply to a request that sbd recorded, and the field then keeps the text.
  @Test(arguments: [
    Recorded(name: "nothing", marked: []),
    Recorded(name: "the answer", answers: [DecisionAnswer(number: 2, text: "Call it task")], marked: [.answer]),
    Recorded(
      name: "another text", answers: [DecisionAnswer(number: 2, text: "Call it")], marked: []),
    Recorded(
      name: "an option", answers: [DecisionAnswer(number: 2, labels: ["Yes"])], marked: []),
    Recorded(
      name: "another decision's answer", answers: [DecisionAnswer(number: 1, text: "Call it task")],
      marked: []),
    Recorded(
      name: "a pending question", exchanges: [decisionExchange("q-1", about: 2, pending: true)], marked: [.question]),
    Recorded(
      name: "another decision's question", exchanges: [decisionExchange("q-1", about: 1, pending: true)], marked: []),
    Recorded(
      name: "an answered question",
      exchanges: [
        decisionExchange("q-1", about: 2, reply: "Because.", pending: false),
        decisionExchange("q-2", about: 2, text: "and C?", reply: "No.", pending: false),
      ], marked: [.question]),
    Recorded(
      name: "a question whose turn failed",
      exchanges: [decisionExchange("q-1", about: 2, error: "The turn ended without an answer.", pending: false)],
      marked: [.question]),
  ])
  func theTextStaysAndSaysWhetherSbdMayHaveIt(_ recorded: Recorded) {
    var s = opened()
    s.decisions?.answers = recorded.answers
    s.decisions?.exchanges = recorded.exchanges
    let model = typedModel(s)
    apply(s, to: model)

    apply(prompted(listed("a")), to: model)

    #expect(model.keptDrafts.map(\.text) == ["why not B?", "Call it task"])
    #expect(model.keptDrafts.filter(\.mayBePosted).map(\.kind) == recorded.marked)
    #expect(model.keptDrafts.allSatisfy { $0.caption.contains("not sent") != $0.mayBePosted })
  }

  /// Discard answers drops sbd's copy too, so the field holds the only one.
  @Test func aTextWhoseRecordedAnswerWasDiscardedStaysAndLosesItsMark() {
    var s = opened()
    s.decisions?.answers = [DecisionAnswer(number: 2, text: "Call it task")]
    let model = typedModel(s)
    apply(s, to: model)
    apply(listed("a"), to: model)

    apply(prompted(listed("a")), to: model)

    #expect(model.keptDrafts.map(\.text) == ["why not B?", "Call it task"])
    #expect(model.keptDrafts.map(\.mayBePosted) == [false, false])
  }

  /// "Answer the new ones…" discards the open list, and the newer item takes its place at once.
  @Test func aTextWhoseListANewerOneReplacedStays() {
    var s = opened()
    s.decisions?.answers = [DecisionAnswer(number: 2, text: "Call it task")]
    let model = typedModel(s)
    apply(s, to: model)

    apply(listed("a", ref: "summary:2"), to: model)

    #expect(model.keptDrafts.map(\.text) == ["why not B?", "Call it task"])
  }

  @Test func blankTextIsNotKept() {
    let model = appliedModel([listed("a")])
    answer(model).text = " \n"

    apply(prompted(listed("a")), to: model)

    #expect(model.keptDrafts.isEmpty)
    #expect(answer(model).text.isEmpty)
  }

  @Test func aSessionThatLeavesDropsItsText() {
    let model = typedModel()
    apply(prompted(listed("a")), to: model)

    model.apply(.success([listed("b")]), followups: nil)

    #expect(model.keptDrafts.isEmpty)
    #expect(answer(model).text.isEmpty)
  }

  @Test func aDiscardDropsOnlyItsOwnText() {
    let model = typedModel()
    apply(prompted(listed("a")), to: model)

    model.discardKeptDraft(answerKey)

    #expect(model.keptDrafts.map(\.key) == [askKey])
    #expect(answer(model).text.isEmpty)
  }

  /// The kept text goes at once, and not on the next refresh.
  @Test func anAnswerThatSbdTakesAfterItsItemWentClearsTheKeptText() async {
    let (model, release, requests) = heldModel([listed("a")])
    let field = answer(model)
    field.text = "Call it task"
    model.answerDecision("a", ref: "summary:1", number: 2, .text("Call it task")) { field.text = "" }
    await settle { requests.value == 1 }
    apply(prompted(listed("a")), to: model)
    let held = model.keptDrafts.map(\.text)

    release.signal()
    await settle { model.deciding.isEmpty }

    #expect(held == ["Call it task"])
    #expect(model.keptDrafts.isEmpty)
  }

  // MARK: Submit and Discard answers

  /// Neither one sends the text, so only the user drops it.
  @Test(arguments: ["decision-submit", "decision-discard"])
  func textLeftInAFieldStaysAfterItsListCloses(_ op: String) async {
    var s = opened()
    s.decisions?.answers = [1, 2, 3].map { DecisionAnswer(number: $0, labels: ["Yes"]) }
    #expect(s.decisions?.message != nil)
    let (model, sent) = recordingModel([s])
    answer(model).text = "Call it task"

    if op == "decision-submit" { model.submitDecisions("a") } else { model.discardDecisions("a") }
    await settle { model.deciding.isEmpty }
    #expect(sent.ops == [op])
    apply(prompted(listed("a")), to: model)

    #expect(model.keptDrafts.map(\.text) == ["Call it task"])
  }

  // MARK: A relaunch

  /// A model on the drafts of `folder` that has applied `s`, as the app after a launch.
  private func launched(_ folder: String, _ s: SessionSummary) -> BoardModel {
    _ = NSApplication.shared
    let model = BoardModel(client: offlineClient(), draftsFolder: folder)
    apply(s, to: model)
    return model
  }

  /// An older app saved no header and no question.
  @Test func textThatAnOlderAppSavedNamesItsDecisionByNumber() throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    try #"{"\#(answerKey)":{"text":"Call it task","images":[]}}"#
      .write(toFile: "\(folder)/drafts.json", atomically: true, encoding: .utf8)

    let model = launched(folder, prompted(listed("a")))

    #expect(
      model.keptDrafts == [
        KeptDraft(key: answerKey, kind: .answer, session: "a", text: "Call it task", label: "Decision 2")
      ])
  }

  /// The drafts that users already have on disk hold their source under this key.
  @Test func theSavedSourceIsReadFromTheReplyKey() throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let source = #"{"label":"Decision 2: Header 2","question":"Question 2?"}"#
    try #"{"\#(answerKey)":{"text":"Call it task","images":[],"reply":\#(source)}}"#
      .write(toFile: "\(folder)/drafts.json", atomically: true, encoding: .utf8)

    let model = launched(folder, prompted(listed("a")))

    #expect(model.keptDrafts.map(\.label) == ["Decision 2: Header 2"])
    #expect(model.keptDrafts.map(\.question) == ["Question 2?"])
  }

  @Test func theDecisionsHeaderAndQuestionSurviveARelaunch() async throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let first = launched(folder, listed("a"))
    question(first).text = "why not B?"
    await settle {
      (try? String(contentsOfFile: "\(folder)/drafts.json", encoding: .utf8))?.contains("why not B?") == true
    }

    let model = launched(folder, prompted(listed("a")))

    #expect(model.keptDrafts.map(\.label) == ["Decision 2: Header 2"])
    #expect(model.keptDrafts.map(\.question) == ["Question 2?"])
    #expect(model.keptDrafts.map(\.text) == ["why not B?"])
  }

  // MARK: What the user sees

  private func section(_ model: BoardModel) -> HostedView {
    HostedView(
      KeptDraftsSection(session: prompted(listed("a"))).environmentObject(model).frame(width: 700))
  }

  @Test func theInboxShowsEachTextWithItsQuestionAndButtons() {
    let model = typedModel()
    apply(prompted(listed("a")), to: model)

    let hosted = section(model)
    let labels = hosted.elements.map(\.label)

    #expect(hosted.staticTexts("Question 2?").count == 2)
    #expect(
      hosted.staticTexts("Your typed answer, not sent. The Inbox item doesn't show this decision now.").count == 1)
    #expect(
      hosted.staticTexts("Your question to the session, not sent. The Inbox item doesn't show this decision now.").count
        == 1)
    #expect(labels.contains("Copy unsent answer: Decision 2: Header 2"))
    #expect(labels.contains("Copy unsent question: Decision 2: Header 2"))
    #expect(labels.contains("Discard unsent answer: Decision 2: Header 2"))
    #expect(labels.contains("Discard unsent question: Decision 2: Header 2"))
    #expect(!labels.contains { $0.contains("edited repl") })
  }

  /// The decision fields are plain text fields, so Markdown would change what the user typed.
  @Test(arguments: ["Put it in __init__.py", "See [cache](switchboard://session/seb4ec)"])
  func typedTextShowsAsWritten(_ text: String) {
    let model = appliedModel([listed("a")])
    answer(model).text = text
    apply(prompted(listed("a")), to: model)

    let hosted = section(model)

    #expect(hosted.staticTexts(text).count == 1)
  }

  /// The step view, and not a test, tells the draft which decision it is about.
  @Test func theStepViewNamesTheDecisionOfItsFields() {
    let s = listed("a")
    let model = appliedModel([s])
    _ = HostedView(
      DecisionStepView(session: s, list: s.shownDecisions!, step: .constant(.decision(2)))
        .environmentObject(model).frame(width: 700))
    model.otherAnswerDraft(session: "a", ref: "summary:1", decision: 2).text = "Call it task"
    model.askDraft(session: "a", ref: "summary:1", decision: 2).text = "why not B?"

    apply(prompted(s), to: model)

    #expect(model.keptDrafts.map(\.label) == ["Decision 2: Header 2", "Decision 2: Header 2"])
  }

  private static func kept(_ kinds: [KeptDraft.Kind]) -> [KeptDraft] {
    kinds.map { KeptDraft(key: "\($0)", kind: $0, session: "a", text: "text") }
  }

  @Test(
    arguments: [
      ([.reply], "1 edited reply kept", "Edited replies"),
      ([.reply, .reply], "2 edited replies kept", "Edited replies"),
      ([.answer], "1 unsent answer kept", "Unsent text"),
      ([.question], "1 unsent question kept", "Unsent text"),
      ([.answer, .reply], "2 unsent texts kept", "Unsent text"),
    ] as [([KeptDraft.Kind], String, String)])
  func theStripAndTheTitleNameWhatTheyHold(_ kinds: [KeptDraft.Kind], _ summary: String, _ title: String) {
    #expect(KeptDraft.summary(Self.kept(kinds)) == summary)
    #expect(KeptDraft.title(Self.kept(kinds)) == title)
  }
}
