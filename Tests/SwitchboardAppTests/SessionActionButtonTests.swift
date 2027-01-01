import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A session's action buttons and its side panel button, hosted outside a toolbar.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SessionActionButtons {
  private func hosted(
    _ action: SessionAction, _ session: SessionSummary, _ model: BoardModel, requestRemoval: @escaping () -> Void = {}
  ) -> HostedView {
    HostedView(
      SessionActionButton(session: session, action: action, requestRemoval: requestRemoval).environmentObject(model))
  }

  private func button(_ view: HostedView, _ label: String) throws -> HostedElement {
    try #require(view.currentElements().button(label))
  }

  /// Nothing around the button observes the model, so the button itself must.
  @Test func startNowTurnsOffWhileTheStartRuns() async throws {
    let model = offlineModel()
    let view = hosted(.run(.startNow), needsItem("a"), model)
    #expect(try button(view, "Start Now").isEnabled)

    model.startingNow = ["a"]
    await settle { (try? button(view, "Start Now").isEnabled) == false }
    #expect(try !button(view, "Start Now").isEnabled)

    model.startingNow = []
    await settle { (try? button(view, "Start Now").isEnabled) == true }
    #expect(try button(view, "Start Now").isEnabled)
  }

  /// The Session menu's shortcut acts on the selected session, so only its button names the shortcut.
  @Test func stopNamesItsShortcutOnlyForTheSelectedSession() async throws {
    let model = offlineModel()
    let session = needsItem("a")
    let view = hosted(.run(.stop), session, model)
    #expect(try button(view, session.stopTitle).help == BoardModel.stopHelp)

    model.selection = "a"
    let withShortcut = AppShortcut.stopClaude.help(BoardModel.stopHelp)
    await settle { (try? button(view, session.stopTitle).help) == withShortcut }
    #expect(try button(view, session.stopTitle).help == withShortcut)
  }

  @Test func sidePanelNamesWhatItsNextPressDoes() async {
    let model = offlineModel()
    let view = HostedView(
      SidePanelToggle(session: "a", placement: .over, showsBeside: .constant(false)).environmentObject(model))
    func shows(_ label: String) -> Bool { view.currentElements().contains { $0.label == label } }
    #expect(shows("Show Brief, Waits, and Notes"))

    model.openSidePanel = "a"
    await settle { shows("Hide Brief, Waits, and Notes") }
    #expect(shows("Hide Brief, Waits, and Notes"))

    model.openSidePanel = nil
    await settle { shows("Show Brief, Waits, and Notes") }
    #expect(shows("Show Brief, Waits, and Notes"))
  }

  @Test func removeAsksItsParent() throws {
    var asked = 0
    let view = hosted(.delete, needsItem("a"), offlineModel()) { asked += 1 }

    try button(view, "Remove Session…").press()

    #expect(asked == 1)
  }
}
