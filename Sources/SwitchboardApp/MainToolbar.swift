import SwiftUI
import SwitchboardCore

extension View {
  /// The main window's toolbar. macOS 26 draws each group in its own capsule and puts the system's gap between groups.
  /// Earlier versions draw no capsules and get no spacers. Apply it to the split view's detail column. On the split
  /// view itself, SwiftUI puts every spacer in the sidebar's part of the toolbar. The result is as wide as the column,
  /// so apply it after `detailToolbarBackground`, which reads the content's own frame. Import Sessions shows only when
  /// `showsImport` is true.
  func mainToolbar(showsImport: Bool) -> some View { modifier(MainToolbar(showsImport: showsImport)) }
}

private struct MainToolbar: ViewModifier {
  let showsImport: Bool
  @State private var room = TabStripRoom()

  func body(content: Content) -> some View {
    VStack(spacing: 0) {
      // `content` can be narrower or wider than the column. This is as wide as the column.
      Color.clear.frame(height: 0)
        .onGeometryChange(for: ClosedRange<CGFloat>.self) {
          let frame = $0.frame(in: .global)
          return frame.minX...frame.maxX
        } action: {
          room.column = $0
        }
      toolbar(of: content)
    }
  }

  @ViewBuilder private func toolbar(of content: Content) -> some View {
    if #available(macOS 26, *) {
      content.toolbar {
        NavHistoryControls { room.navigationEnd = $0 }
        // A spacer with the navigation placement lands after the picker, so the picker takes the default placement.
        ToolbarSpacer(.fixed)
        ToolbarItem { ViewPicker(room: room) }
        ToolbarSpacer(.flexible)
        TrailingItems(showsImport: showsImport)
      }
    } else {
      content.toolbar {
        NavHistoryControls { room.navigationEnd = $0 }
        ToolbarItem(placement: .navigation) { ViewPicker(room: room) }
        ToolbarItem(placement: .navigation) { SessionFilterMenu() }
        AccountItems()
        if showsImport { ToolbarItem { ImportButton() } }
        ToolbarItem { NewSessionButton() }
      }
    }
  }
}

/// The filter, the Manager, account, and You group, Import, and New Session, with a gap between each group. They sit
/// in their own `ToolbarContent` because the macOS 26 SDK's toolbar builder takes at most 10 items in one block.
@available(macOS 26, *)
private struct TrailingItems: ToolbarContent {
  let showsImport: Bool

  var body: some ToolbarContent {
    ToolbarItem { SessionFilterMenu() }
    ToolbarSpacer(.fixed)
    AccountItems()
    ToolbarSpacer(.fixed)
    if showsImport {
      ToolbarItem { ImportButton() }
      ToolbarSpacer(.fixed)
    }
    ToolbarItem { NewSessionButton() }
  }
}

/// The Manager, account, and You buttons, which share one capsule.
private struct AccountItems: ToolbarContent {
  var body: some ToolbarContent {
    ToolbarItemGroup {
      ManagerButton()
      AccountMenu()
      YouButton()
    }
  }
}

struct ImportButton: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    Button {
      model.showingImport = true
    } label: {
      Label("Import Sessions", systemImage: "square.and.arrow.down")
    }
    .help(AppShortcut.importSessions.help("Import Claude sessions that run outside Switchboard"))
    .actionAnchor(.importSessions)
  }
}

struct NewSessionButton: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    Button {
      model.openNewSession()
    } label: {
      Label("New Session", systemImage: "plus")
    }
    .help(AppShortcut.newSession.help("Start a session"))
    .actionAnchor(.newSession)
  }
}
