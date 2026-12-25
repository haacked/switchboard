import SwiftUI
import SwitchboardCore

/// Inbox, Board, Issues, Loops, Self-driving while it shows, and the work item sources, with a More button for the tabs
/// that don't fit in `room` and the + button of the extensions where `room` has a place for it. No segment is selected
/// while a session shows.
struct ViewPicker: View {
  @EnvironmentObject var model: BoardModel
  let room: TabStripRoom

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
      let strip = strip(now)
      let showsAdd = room.hasPlaceForAdd(besideSession: model.shownSession != nil)
      HStack {
        if !strip.shown.isEmpty {
          Picker("View", selection: Binding(get: { current }, set: { if let view = $0 { model.show(view) } })) {
            ForEach(strip.shown) { tab in Text(label(tab, now)).tag(MainView?.some(tab.view)) }
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .clickAnchor("view-picker")
          .help(Self.help(model.tabs))
        }
        if !strip.more.isEmpty { MoreTabsButton(tabs: strip.more, now: now) }
        if showsAdd { AddExtensionButton() }
      }
      .fixedSize()
      .onChange(of: showsAdd, initial: true) { model.showsAddExtension = showsAdd }
      .background {
        ToolbarItemResizer(
          labels: strip.shown.map { label($0, now) }, showsMore: !strip.more.isEmpty, showsAdd: showsAdd)
      }
    }
  }

  private var current: MainView? { model.selected == nil ? model.mainView : nil }

  private func label(_ tab: TabDescriptor, _ now: Int64) -> String {
    ContentView.viewLabel(tab.pickerTitle, model.viewCount(tab.view, now: now))
  }

  private func strip(_ now: Int64) -> TabStrip {
    let strip = TabStrip.split(tabs: model.tabs, current: current, budget: room.budget) { tabs in
      TabStrip.width(ofSegments: tabs.map { label($0, now) })
    }
    #if DEBUG
      Self.splits += 1
      Self.last = (room, strip)
    #endif
    return strip
  }

  #if DEBUG
    /// How often a picker split its tabs, and what the last split read and answered, for ShellSelfTest.
    static var splits = 0
    static var last: (room: TabStripRoom, strip: TabStrip)?
  #endif
}

/// Opens a popover, not a menu, for the same reason as Recent Places.
private struct MoreTabsButton: View {
  @EnvironmentObject var model: BoardModel
  let tabs: [TabDescriptor]
  let now: Int64
  @State private var showing = false

  var body: some View {
    Button {
      showing.toggle()
    } label: {
      Label("More Tabs", systemImage: "ellipsis")
    }
    .labelStyle(.iconOnly)
    .help(ViewPicker.help(tabs))
    .clickAnchor("tab-more")
    .popover(isPresented: $showing, arrowEdge: .bottom) {
      VStack(alignment: .leading, spacing: 0) {
        ForEach(tabs) { tab in
          Button {
            showing = false
            model.show(tab.view)
          } label: {
            HStack(spacing: 8) {
              Image(systemName: tab.symbol).frame(width: 16).accessibilityHidden(true)
              Text(verbatim: ContentView.viewLabel(tab.title, model.viewCount(tab.view, now: now)))
                .lineLimit(1)
              Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .help(tab.shortcut?.help(tab.phrase) ?? tab.phrase)
          .clickAnchor("tab-row-\(tab.view.title)")
        }
      }
      .padding(8)
      .frame(width: 280)
    }
  }
}

/// Resizes the toolbar item that it is in when the picker's labels change or a button comes or goes. AppKit lays
/// out the toolbar with the size that the item's view had before the change, and it doesn't look again when that view
/// changes its size later. A narrower strip would stay in the overflow menu, or keep the room of the wider one.
/// A change that arrives before the view is in an item resizes nothing.
private struct ToolbarItemResizer: NSViewRepresentable {
  let labels: [String]
  let showsMore: Bool
  let showsAdd: Bool

  func makeCoordinator() -> Coordinator { Coordinator() }
  func makeNSView(context: Context) -> NSView { NSView() }

  func updateNSView(_ view: NSView, context: Context) {
    let drawn = context.coordinator
    guard drawn.labels != labels || drawn.showsMore != showsMore || drawn.showsAdd != showsAdd else { return }
    (drawn.labels, drawn.showsMore, drawn.showsAdd) = (labels, showsMore, showsAdd)
    // SwiftUI doesn't have the new size yet during the update that calls this.
    DispatchQueue.main.async { [weak view] in
      guard let view, let item = Self.item(holding: view) else { return }
      item.view?.invalidateIntrinsicContentSize()
    }
  }

  /// Finds the item through the toolbar, because the view of an item in the overflow menu has no window.
  private static func item(holding view: NSView) -> NSToolbarItem? {
    NSApp.switchboardWindow?.toolbar?.items.first { $0.view.map(view.isDescendant(of:)) == true }
  }

  final class Coordinator {
    var labels: [String]?
    var showsMore = false
    var showsAdd = false
  }
}
