import Foundation
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct ReplySubmit {

  private func submit(_ field: Field, to model: BoardModel) {
    TextOption.submit(
      field.binding, session: "a", ref: "summary:1", option: 2, TriageOption(label: "Which tool?", action: .reply),
      to: model)
  }

  /// sbd checks the label only of a choice that names one.
  @Test(arguments: [
    (TriageAction.reply, "Use SQLite."), (.pause, "https://example.slack.com/archives/C0EXAMPLE01/p1794965000000100"),
  ])
  func theChoiceNamesTheLabelOfItsOption(_ action: TriageAction, _ text: String) async throws {
    let (model, sent) = recordingModel()

    TextOption.submit(
      Field(text).binding, session: "a", ref: "summary:1", option: 2,
      TriageOption(label: "Which tool?", action: action),
      to: model)
    await sent.wait(for: "choose")

    let args = try #require(sent.value.first { $0.op == "choose" }?.args)
    #expect(args["label"] == "Which tool?")
    #expect(args["action"] == .string(action.rawValue))
  }

  @Test func failedChooseKeepsTheTypedText() async {
    let model = offlineModel()
    model.send = { _, _ in throw Boom() }
    let field = Field("Use SQLite.")

    submit(field, to: model)
    await settle { model.actionError != nil && model.choosing.isEmpty }

    #expect(model.actionError != nil)
    #expect(field.text == "Use SQLite.")
  }

  @Test func successfulChooseClearsTheTypedText() async {
    let model = offlineModel()
    model.send = { _, _ in .null }
    let field = Field("  Use SQLite.\n")

    submit(field, to: model)
    await settle { field.text.isEmpty }

    #expect(field.text.isEmpty)
  }

  @Test func successfulChooseSendsTheTrimmedText() async {
    let sent = await firstRequest { model in
      submit(Field("  Use SQLite.\n"), to: model)
    }

    #expect(sent.args["text"] == "Use SQLite.")
  }

  @Test func textEditedWhileTheChooseRunsSurvivesItsSuccess() async {
    let (model, release, _) = heldModel()
    let field = Field("Use SQLite.")

    submit(field, to: model)
    field.text = "Use SQLite, and Postgres later."
    release.signal()
    await settle { model.choosing.isEmpty }

    #expect(model.choosing.isEmpty)
    #expect(model.actionError == nil)
    #expect(field.text == "Use SQLite, and Postgres later.")
  }

  @Test(arguments: ["", "  \n\t"])
  func blankTextSendsNothing(_ text: String) async {
    let sent = await firstRequest { model in
      submit(Field(text), to: model)
      #expect(model.choosing.isEmpty)
      model.choose("a", ref: "summary:1", option: 1, action: .dismiss)
    }

    #expect(sent.count == 1)
    #expect(sent.args["option"] == "1")
  }
}

@MainActor
@Suite struct BoardModelChooseSent {

  @Test func doesNotReportAChooseThatTheDuplicateGuardDropped() async {
    let (model, release, requests) = heldModel()
    let first = Counter()
    let second = Counter()

    model.choose("a", ref: "summary:1", option: 2, action: .reply, text: "Yes") { first.increment() }
    model.choose("a", ref: "summary:1", option: 2, action: .reply, text: "Yes") { second.increment() }
    release.signal()
    await settle { model.choosing.isEmpty }

    #expect(requests.value == 1)
    #expect(first.value == 1)
    #expect(second.value == 0)
  }

  @Test func doesNotReportAChooseThatARunningMergeDropped() async {
    let (model, release, requests) = heldModel()
    let sent = Counter()

    model.merge("a")
    model.choose("a", ref: "summary:1", option: 2, action: .merge) { sent.increment() }
    release.signal()
    await settle { model.merging.isEmpty }

    #expect(requests.value == 1)
    #expect(sent.value == 0)
  }
}

/// The field of a pause option that has no link. The app checks the text before it sends `choose`, because sbd would
/// otherwise be the first to refuse a text such as `2h`.
@MainActor
@Suite struct PauseOptionSubmit {
  private let root = "https://example.slack.com/archives/C0EXAMPLE01/p1794965000000100"

  /// Submits the field and returns the refusal that shows under it.
  private func submit(_ field: Field, to model: BoardModel) -> String? {
    TextOption.submit(
      field.binding, session: "a", ref: "summary:1", option: 2, TriageOption(label: "Ask the team", action: .pause),
      to: model)
  }

  @Test func theFieldSendsChooseWithTheCleanedLink() async throws {
    let (model, sent) = recordingModel()

    let refusal = submit(Field("  \(root)\n"), to: model)
    await sent.wait(for: "choose")

    let args = try #require(sent.value.first { $0.op == "choose" }?.args)
    #expect(refusal == nil)
    #expect(args["action"] == "pause")
    #expect(args["option"] == "2")
    #expect(args["text"] == .string(root))
  }

  @Test func anAcceptedPauseClearsTheField() async {
    let (model, _) = recordingModel()
    let field = Field("  \(root)\n")

    _ = submit(field, to: model)
    await settle { field.text.isEmpty }

    #expect(field.text.isEmpty)
  }

  @Test(arguments: [
    "2h", "#12", "https://github.com/acme/widgets/pull/12", "https://example.slack.com/archives/C0EXAMPLE01",
  ])
  func aTextThatIsNotASlackThreadLinkSendsNothingAndStays(_ text: String) {
    let (model, sent) = recordingModel()
    let field = Field(text)

    let refusal = submit(field, to: model)

    #expect(refusal?.contains("Copy link") == true, "\(String(describing: refusal))")
    #expect(model.choosing.isEmpty)
    model.slowWork.sync(flags: .barrier) {}
    #expect(!sent.ops.contains("choose"))
    #expect(field.text == text)
  }

  @Test func sbdsRefusalKeepsTheText() async {
    let (model, _) = recordingModel(refuse: { _, _ in "can't read the Slack thread" })
    let field = Field(root)

    _ = submit(field, to: model)
    await settle { model.actionError != nil && model.choosing.isEmpty }

    #expect(model.actionError?.contains("can't read the Slack thread") == true)
    #expect(field.text == root)
  }

  /// A later card can offer another option with the same number while the first choice still runs.
  @Test func aRunningChoiceShowsProgressOnlyOnTheClickedItem() async {
    let model = offlineModel()
    let release = DispatchSemaphore(value: 0)
    model.send = { op, _ in
      if op == "choose" { release.wait() }
      return .null
    }

    model.choose("a", ref: "summary:1", option: 2, action: .pause)

    #expect(model.isChoosing("a", option: 2))
    #expect(model.isChoosing("a", option: 2, on: "summary:1"))
    #expect(!model.isChoosing("a", option: 2, on: "summary:2"))
    release.signal()
    await settle { model.choosing.isEmpty }
    #expect(!model.isChoosing("a", option: 2, on: "summary:1"))
  }

  /// Both actions can read a Slack thread for minutes.
  @Test(arguments: [TriageAction.pause, .wait])
  func anotherActionCompletesWhileTheChoiceRuns(_ action: TriageAction) async {
    let model = offlineModel()
    let sent = SentRequests()
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }
    model.send = { op, args in
      sent.append(op, args)
      if op == "choose" { release.wait() }
      return .null
    }
    model.choose("a", ref: "summary:1", option: 2, action: action)
    await sent.wait(for: "choose")

    model.stop("b")
    await sent.wait(for: "stop")

    #expect(sent.ops.contains("stop"))
    #expect(model.choosing.contains("a/2"))
  }
}
