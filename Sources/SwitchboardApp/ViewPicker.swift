import SwiftUI
import SwitchboardCore

/// Inbox, Board, Issues, Loops, Self-driving while it shows, and the work item sources. No segment is selected while a
/// session shows.
struct ViewPicker: View {
  @EnvironmentObject var model: BoardModel

  /// The picker's tooltip, which names each tab that it offers with its shortcut.
  static func help(_ tabs: [TabDescriptor]) -> String {
    let names = tabs.map { $0.shortcut?.help($0.phrase) ?? $0.phrase }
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
        ForEach(model.tabs) { tab in
          Text(ContentView.viewLabel(tab.title, model.viewCount(tab.view, now: now))).tag(MainView?.some(tab.view))
        }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .clickAnchor("view-picker")
      .help(Self.help(model.tabs))
    }
  }
}
