import AppKit
import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// Text that the user typed in a Reply or Pause option and did not send (#1179).
@MainActor
@Suite struct KeptOptionTextTests {
  /// Draws the options as the model lists them, or nothing once the item or the session is gone.
  private struct ListedOptions: View {
    @EnvironmentObject var model: BoardModel

    var body: some View {
      VStack {
        Text("Top")
        if let session = model.sessions.first, let item = session.triage {
          OptionList(session: session, item: item, indices: DecisionCard.actionOptionIndices(item))
        }
      }
    }
  }

  fileprivate nonisolated static let options = [
    TriageOption(label: "Something else", action: .reply), TriageOption(label: "Ask the team", action: .pause),
  ]

  fileprivate nonisolated static func offering(_ options: [TriageOption] = options, ref: String = "summary:1")
    -> SessionSummary
  {
    var s = needsItem("a")
    s.triage?.options = options
    s.triage?.ref = ref
    return s
  }

  private static func hosted(_ model: BoardModel) -> HostedView {
    HostedView(ListedOptions().environmentObject(model).frame(width: 700))
  }

  private static func fields(_ hosted: HostedView) -> [NSTextField] {
    func under(_ view: NSView) -> [NSTextField] {
      view.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? under($0) }
    }
    return hosted.window.contentView.map(under)?.filter(\.isEditable) ?? []
  }

  /// Types `text` in the field of the option at `index`, as the keyboard does.
  private static func type(_ text: String, in index: Int, of hosted: HostedView) throws {
    let field = try #require(fields(hosted).dropFirst(index).first)
    try #require(hosted.window.makeFirstResponder(field))
    try #require(field.currentEditor() as? NSTextView).insertText(
      text, replacementRange: NSRange(location: NSNotFound, length: 0))
  }

  @Test(arguments: [0, 1], [false, true])
  func textTypedInAnOptionOutlivesItsSession(_ index: Int, itemGoesFirst: Bool) throws {
    let model = appliedModel([Self.offering()])
    let hosted = Self.hosted(model)

    try Self.type("Use rg.", in: index, of: hosted)
    if itemGoesFirst { Self.apply([prompted(Self.offering())], to: model) }
    Self.apply([], to: model)
    Self.apply([], to: model)

    #expect(model.goneSessionDrafts.map(\.text) == ["Use rg."])
  }

  private nonisolated static let link = "https://example.slack.com/archives/C0EXAMPLE01/p1794965000000100"

  private static func draft(_ index: Int, of s: SessionSummary = offering(), in model: BoardModel) -> MessageField.Draft
  {
    model.optionDraft(session: s.id, item: s.triage!, index: index)
  }

  private static func apply(_ list: [SessionSummary], to model: BoardModel) {
    model.apply(.success(list), followups: nil)
  }

  /// Presses the option's button, as a click does.
  private static func press(_ name: String, of hosted: HostedView) async throws {
    func button() -> HostedElement? { hosted.currentElements().button(name) }
    await settle { button()?.isEnabled == true }
    try #require(try #require(button()).press())
  }

  @Test func aRefreshLeavesTheTextInItsField() throws {
    let model = appliedModel([Self.offering()])
    let hosted = Self.hosted(model)
    try Self.type("Use rg.", in: 0, of: hosted)

    Self.apply([Self.offering()], to: model)
    Self.apply([Self.offering()], to: model)

    #expect(model.keptDrafts.isEmpty)
    #expect(Self.draft(0, in: model).text == "Use rg.")
    #expect(Self.fields(Self.hosted(model)).map(\.stringValue) == ["Use rg.", ""])
  }

  @Test func theKeptTextNamesItsOptionAndItem() throws {
    let model = appliedModel([Self.offering()])
    Self.draft(0, in: model).text = "Use rg."
    Self.draft(1, in: model).text = Self.link

    Self.apply([prompted(Self.offering())], to: model)

    #expect(model.keptDrafts.map(\.kind) == [.optionReply, .pauseLink])
    #expect(model.keptDrafts.map(\.text) == ["Use rg.", Self.link])
    #expect(model.keptDrafts.map(\.label) == ["Something else", "Ask the team"])
    #expect(model.keptDrafts.map(\.question) == ["Pick one", "Pick one"])
    #expect(model.keptDrafts.map(\.session) == ["a", "a"])
  }

  /// A rule item's ref holds its title, which can hold a "/", and so can a label.
  @Test func aSlashInTheRefOrTheLabelKeepsTheKindAndTheSession() throws {
    let s = Self.offering(
      [
        TriageOption(label: "Now/pause", action: .reply), TriageOption(label: "Ask a/b", action: .pause),
      ], ref: "rule:Fix a/pause/b")
    let model = appliedModel([s])
    Self.draft(0, of: s, in: model).text = "Use rg."
    Self.draft(1, of: s, in: model).text = Self.link

    Self.apply([prompted(s)], to: model)

    #expect(Set(model.keptDrafts.map { "\($0.kind) \($0.session)" }) == ["optionReply a", "pauseLink a"])
  }

  /// Without the "/" and the "%" of a ref and a label, the two options of each row would have one key.
  @Test(arguments: [
    ("rule:Fix", "now/0/Reply", "rule:Fix/0/now", "Reply"),
    ("rule:Fix%2F0%2Fnow", "Reply", "rule:Fix/0/now", "Reply"),
    ("rule:Fix", "a%2Fb", "rule:Fix", "a/b"),
  ])
  func optionsWhoseRefsAndLabelsJoinAlikeKeepSeparateText(
    _ ref: String, _ label: String, _ laterRef: String, _ laterLabel: String
  ) throws {
    let first = Self.offering([TriageOption(label: label, action: .reply)], ref: ref)
    let later = Self.offering([TriageOption(label: laterLabel, action: .reply)], ref: laterRef)
    let model = appliedModel([first])
    Self.draft(0, of: first, in: model).text = "Use rg."

    Self.apply([later], to: model)

    #expect(Self.draft(0, of: later, in: model).text.isEmpty)
    #expect(model.keptDrafts.map(\.text) == ["Use rg."])
    #expect(model.keptDrafts.map(\.kind) == [.optionReply])
    #expect(model.keptDrafts.map(\.session) == ["a"])
  }

  /// The Inbox hides the item while the list still holds it.
  @Test(arguments: [HiddenItem.failedRemoval, .duePause])
  func textOfAHiddenItemIsKeptUntilTheItemShows(_ hidden: HiddenItem) throws {
    let model = appliedModel([Self.offering()])
    Self.draft(0, in: model).text = "Use rg."
    var s = hidden.session()
    s.triage = Self.offering().triage

    Self.apply([s], to: model)
    #expect(model.keptDrafts.map(\.text) == ["Use rg."])

    Self.apply([Self.offering()], to: model)
    #expect(model.keptDrafts.isEmpty)
    #expect(Self.draft(0, in: model).text == "Use rg.")
  }

  /// How another option takes the place of the one that holds the text.
  enum Replacement: CaseIterable, Sendable {
    case label, action, ref

    @MainActor var session: SessionSummary {
      switch self {
      case .label: KeptOptionTextTests.offering([TriageOption(label: "Name a flag", action: .reply)])
      case .action: KeptOptionTextTests.offering([TriageOption(label: "Something else", action: .pause)])
      case .ref: KeptOptionTextTests.offering(ref: "summary:2")
      }
    }
  }

  /// A Return in the wrong field would send the text as another answer.
  @Test(arguments: Replacement.allCases)
  func anotherOptionStartsEmpty(_ replacement: Replacement) async throws {
    let model = appliedModel([Self.offering()])
    let hosted = Self.hosted(model)
    try Self.type("Use rg.", in: 0, of: hosted)

    Self.apply([replacement.session], to: model)

    #expect(Self.draft(0, of: replacement.session, in: model).text.isEmpty)
    let empty = replacement.session.triage!.options.map { _ in "" }
    func shown() -> [String] {
      hosted.window.contentView?.layoutSubtreeIfNeeded()
      return Self.fields(hosted).map(\.stringValue)
    }
    await settle { shown() == empty }
    #expect(shown() == empty)
    #expect(model.keptDrafts.map(\.text) == ["Use rg."])
  }

  /// Rule items of two sessions can have the same ref.
  @Test func anotherSessionsOptionStartsEmpty() throws {
    var other = Self.offering()
    other.id = "b"
    let model = appliedModel([Self.offering(), other])

    Self.draft(0, in: model).text = "Use rg."

    #expect(Self.draft(0, of: other, in: model).text.isEmpty)
  }

  // MARK: Sends

  @Test(arguments: [(0, "Use rg.", "Send: Something else"), (1, link, "Pause: Ask the team")])
  func aTextThatSbdAcceptsAfterItsSessionWentIsNotKept(_ index: Int, _ text: String, _ button: String) async throws {
    let (model, release, requests) = heldModel([Self.offering()])
    let hosted = Self.hosted(model)
    try Self.type(text, in: index, of: hosted)
    try await Self.press(button, of: hosted)
    await settle { requests.value == 1 }
    Self.apply([], to: model)
    #expect(model.goneSessionDrafts.map(\.text) == [text])

    release.signal()
    await settle { model.choosing.isEmpty }

    #expect(model.keptDrafts.isEmpty)
  }

  @Test(arguments: [(0, "Use rg.", "Send: Something else"), (1, link, "Pause: Ask the team")])
  func aTextThatSbdRefusesOutlivesItsSession(_ index: Int, _ text: String, _ button: String) async throws {
    let (model, sent) = recordingModel([Self.offering()]) { op, _ in op == "choose" ? "a is being deleted" : nil }
    let hosted = Self.hosted(model)
    try Self.type(text, in: index, of: hosted)
    try await Self.press(button, of: hosted)
    await settle { model.actionError != nil && model.choosing.isEmpty }
    #expect(sent.ops.contains("choose"))
    #expect(model.keptDrafts.isEmpty)

    Self.apply([], to: model)

    #expect(model.goneSessionDrafts.map(\.text) == [text])
  }

  /// sbd can replace an option before the app's next refresh. It checks the label only of a choice that names one.
  @Test(arguments: [(0, "Use rg.", "Send: Something else"), (1, link, "Pause: Ask the team")])
  func aTextForAnOptionThatSbdReplacedStaysInItsField(_ index: Int, _ text: String, _ button: String) async throws {
    let (model, sent) = recordingModel([Self.offering()]) { op, args in
      guard op == "choose", let label = args["label"]?.string, label != "Name a flag" else { return nil }
      return "a has a new item since you looked. Look again"
    }
    let hosted = Self.hosted(model)
    try Self.type(text, in: index, of: hosted)

    try await Self.press(button, of: hosted)
    await sent.wait(for: "choose")
    await settle { model.actionError != nil && model.choosing.isEmpty }

    let args = try #require(sent.value.first { $0.op == "choose" }?.args)
    #expect(args["label"] == .string(Self.options[index].label))
    #expect(model.actionError?.contains("new item") == true)
    #expect(Self.draft(index, in: model).text == text)
  }

  // MARK: A relaunch

  @Test func theTextSurvivesARelaunchWithItsItemOpenOrGone() async throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    let first = launched(folder, Self.offering())
    Self.draft(1, in: first).text = "2h"
    await settle {
      (try? String(contentsOfFile: "\(folder)/drafts.json", encoding: .utf8))?.contains("2h") == true
    }

    let open = launched(folder, Self.offering())
    #expect(Self.draft(1, in: open).text == "2h")
    #expect(open.keptDrafts.isEmpty)

    let gone = launched(folder, needsItem("b"))
    #expect(gone.goneSessionDrafts.map(\.text) == ["2h"])
    #expect(gone.goneSessionDrafts.map(\.label) == ["Ask the team"])
  }

  // MARK: Views

  /// Two items can offer an option with the same label.
  @Test func eachButtonNamesTheItemOfItsText() throws {
    var second = Self.offering(ref: "summary:2")
    second.triage?.title = "Pick two"
    let model = appliedModel([Self.offering()])
    Self.draft(0, in: model).text = "Use rg."
    Self.apply([second], to: model)
    Self.draft(0, of: second, in: model).text = "Use fd."
    let gone = prompted(second)
    Self.apply([gone], to: model)

    let hosted = HostedView(KeptDraftsSection(session: gone).environmentObject(model).frame(width: 700))

    let labels = hosted.elements.map(\.label)
    #expect(labels.contains("Copy typed reply: Something else, Pick one"))
    #expect(labels.contains("Discard typed reply: Something else, Pick two"))
    #expect(hosted.staticTexts("Your typed reply. The Inbox item doesn't show this option now.").count == 2)
  }
}
