import SwiftUI
import SwitchboardCore

/// The ⇧⌘K panel that asks one question about Switchboard. A claude turn with no tools answers it from a snapshot of
/// the state. Closing the panel discards the answer. Continue as Chat starts a Manager conversation that carries it.
struct QuickAskView: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    let state = model.quickAsk ?? AskState()
    AskPanel(
      title: "Ask Switchboard", state: state, submit: model.submitQuickAsk, close: model.closeQuickAsk
    ) {
      EmptyView()
    } buttons: {
      Button("Continue as Chat") { model.continueQuickAskAsChat() }
        .disabled(state.asked == nil)
    }
  }
}
