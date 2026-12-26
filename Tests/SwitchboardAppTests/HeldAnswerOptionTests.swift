import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// The options of a session's own card while sbd holds an answer to it (#1103).
@MainActor
@Suite struct HeldAnswerOptionTests {
  /// Draws the options as the model lists them, so the list keeps its ticks when the session changes.
  private struct ListedOptions: View {
    @EnvironmentObject var model: BoardModel

    var body: some View {
      VStack {
        Text("Top")
        if let session = model.sessions.first, let item = session.triage {
          OptionList(session: session, item: item, indices: Array(item.options.indices))
        }
      }
    }
  }

  private static let ruleOption: TriageOption = {
    var option = TriageOption(label: "Fix the checks", action: .send, message: "Repair CI.")
    option.byRule = true
    return option
  }()

  private static func card(_ options: [TriageOption], multiSelect: Bool = false, held: Bool) -> SessionSummary {
    var s = needsItem("a")
    var item = TriageItem(
      title: "Pick one", kind: .decision, summary: "", options: options, multiSelect: multiSelect, source: .session,
      ref: "summary:1")
    item.answerHeld = held
    s.triage = item
    return s
  }

  private static func hosted(_ model: BoardModel) -> HostedView {
    HostedView(ListedOptions().environmentObject(model).frame(width: 700))
  }

  private static func texts(_ hosted: HostedView) -> Set<String> {
    Set(
      hosted.elements.filter { $0.role == "AXStaticText" }
        .compactMap { $0.object.value(forKey: "accessibilityValue") as? String })
  }

  @Test(arguments: [false, true])
  func aHeldAnswerTurnsOffOnlyTheOptionsThatSendAnother(held: Bool) throws {
    let options = [
      TriageOption(label: "Use SQLite", action: .send, message: "Go with SQLite."),
      TriageOption(label: "Something else", action: .reply), TriageOption(label: "Mark it done", action: .done),
      Self.ruleOption,
    ]
    let hosted = Self.hosted(appliedModel([Self.card(options, held: held)]))

    let field = hosted.elements.first {
      ["AXTextField", "AXTextArea"].contains($0.role) && $0.label == "Something else"
    }
    #expect(try #require(hosted.buttons(naming: "Use SQLite").first).isEnabled == !held)
    #expect(try #require(field).isEnabled == !held)
    #expect(try #require(hosted.buttons(naming: "Mark it done").first).isEnabled)
    #expect(try #require(hosted.buttons(naming: "Fix the checks").first).isEnabled)
  }

  @Test func theListSaysWhyItsOptionsAreOff() {
    let options = [TriageOption(label: "Use SQLite", action: .send)]
    let on = Self.hosted(appliedModel([Self.card(options, held: false)]))
    let off = Self.hosted(appliedModel([Self.card(options, held: true)]))

    let why = "Your answer is waiting for Claude to take it. To add to it, send a message."
    #expect(Self.texts(off).subtracting(Self.texts(on)) == [why])
  }

  /// Submit is off without a tick, so the user ticks a box before sbd holds the answer.
  @Test func aHeldAnswerTurnsOffTheTickBoxesAndSubmit() async throws {
    let options = [
      TriageOption(label: "Rename the flag", action: .send, message: "Call it held."),
      TriageOption(label: "Add a test", action: .send, message: "Cover the retry."),
    ]
    let model = appliedModel([Self.card(options, multiSelect: true, held: false)])
    let hosted = Self.hosted(model)
    func enabled(_ name: String) -> Bool? {
      hosted.currentElements().first { $0.role == "AXButton" && $0.label.hasPrefix(name) }?.isEnabled
    }
    try #require(hosted.buttons(naming: "Rename the flag").first).press()
    await settle { enabled("Submit") == true }
    try #require(enabled("Submit") == true)
    try #require(enabled("Rename the flag") == true)

    model.apply(.success([Self.card(options, multiSelect: true, held: true)]), followups: nil)
    await settle { enabled("Submit") == false }

    #expect(enabled("Submit") == false)
    #expect(enabled("Rename the flag") == false)
    #expect(enabled("Add a test") == false)

    model.apply(.success([Self.card(options, multiSelect: true, held: false)]), followups: nil)
    await settle { enabled("Submit") == true }

    #expect(enabled("Submit") == true)
    #expect(enabled("Add a test") == true)
  }
}
