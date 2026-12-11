import SwiftUI
import SwitchboardCore

extension View {
  /// The main window's toolbar. macOS 26 draws each group in its own capsule and puts the system's gap between groups.
  /// Earlier versions draw no capsules and get no spacers. Apply it to the split view's detail column. On the split
  /// view itself, SwiftUI puts every spacer in the sidebar's part of the toolbar. Import Sessions shows only when
  /// `showsImport` is true.
  @ViewBuilder func mainToolbar(showsImport: Bool) -> some View {
    if #available(macOS 26, *) {
      toolbar {
        NavHistoryControls()
        // A spacer with the navigation placement lands after the picker, so the picker takes the default placement.
        ToolbarSpacer(.fixed)
        ToolbarItem { ViewPicker() }
        ToolbarSpacer(.flexible)
        TrailingItems(showsImport: showsImport)
      }
    } else {
      toolbar {
        NavHistoryControls()
        ToolbarItem(placement: .navigation) { ViewPicker() }
        ToolbarItem(placement: .navigation) { SessionFilterMenu() }
        AccountItems()
        if showsImport { ToolbarItem { ImportButton() } }
        ToolbarItem { NewSessionButton() }
      }
    }
  }
}

/// The filter, the Manager, account, and You group, Import, and New Session, with a gap between each group. They sit in their own
/// `ToolbarContent` because the macOS 26 SDK's toolbar builder takes at most 10 items in one block.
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

/// Inbox, Board, Issues, Loops, and Self-driving while it shows. No segment is selected while a session shows.
private struct ViewPicker: View {
  @EnvironmentObject var model: BoardModel

  /// The picker's tooltip, which names each view that it offers with its shortcut.
  static func help(_ views: [MainView]) -> String {
    let names = views.map { view in
      let name =
        switch view {
        case .inbox: "the Inbox"
        case .board: "the Board"
        case .issues, .loops, .selfDriving: view.title
        }
      return "\(name) (\(view.shortcut.glyphs))"
    }
    guard let last = names.last else { return "" }
    let rest = names.dropLast()
    return "Show " + (rest.isEmpty ? last : rest.joined(separator: ", ") + ", or " + last)
  }

  var body: some View {
    // The Loops count changes with the time alone, while sbd's `ls` answer stays the same.
    TimelineView(.everyMinute) { _ in
      let now = nowMs()
      Picker(
        "View",
        selection: Binding(
          get: { model.selected == nil ? model.mainView : nil },
          set: { if let view = $0 { model.show(view) } })
      ) {
        ForEach(model.shownMainViews, id: \.self) { view in
          Text(ContentView.viewLabel(view.title, model.viewCount(view, now: now))).tag(MainView?.some(view))
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .clickAnchor("view-picker")
      .help(Self.help(model.shownMainViews))
    }
  }
}

private struct ImportButton: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    Button {
      model.showingImport = true
    } label: {
      Label("Import Sessions", systemImage: "square.and.arrow.down")
    }
    .help(AppShortcut.importSessions.help("Import Claude sessions that run outside Switchboard"))
  }
}

private struct NewSessionButton: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    Button {
      model.openNewSession()
    } label: {
      Label("New Session", systemImage: "plus")
    }
    .help(AppShortcut.newSession.help("Start a session"))
  }
}
