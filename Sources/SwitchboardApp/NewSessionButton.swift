import SwiftUI
import SwitchboardCore

/// Starts a session. Its menu also makes a project and imports sessions.
struct NewSessionButton: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    HStack(spacing: 0) {
      TitleBarButton(
        title: "New Session", icon: "plus", help: AppShortcut.newSession.help("Start a session"), id: .newSession
      ) {
        model.openNewSession()
      }
      Menu {
        Button("New Session…") { model.openNewSession() }
        Button("New Project") { model.startNewGroup() }
        Button("Import Sessions…") { model.showingImport = true }
      } label: {
        Label("New", systemImage: "chevron.down").imageScale(.small)
      }
      .menuStyle(.button)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("Start a session, make a project, or import sessions")
      .accessibilityIdentifier("new-menu")
    }
  }
}
