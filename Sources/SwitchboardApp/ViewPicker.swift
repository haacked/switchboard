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
      let tabs = model.tabs
      let labels = Dictionary(
        tabs.map { ($0.view, ContentView.viewLabel($0.pickerTitle, model.viewCount($0.view, now: now))) },
        uniquingKeysWith: { $1 })
      let label = { (tab: TabDescriptor) in labels[tab.view] ?? tab.pickerTitle }
      let strip = strip(of: tabs, label)
      let showsAdd = room.hasPlaceForAdd(besideSession: model.shownSession != nil)
      HStack {
        if !strip.shown.isEmpty {
          Picker("View", selection: Binding(get: { current }, set: { if let view = $0 { model.show(view) } })) {
            ForEach(strip.shown) { tab in Text(label(tab)).tag(MainView?.some(tab.view)) }
          }
          .pickerStyle(.segmented)
          .labelsHidden()
          .clickAnchor("view-picker")
          .help(Self.help(tabs))
        }
        if !strip.more.isEmpty { MoreTabsButton(tabs: strip.more, now: now) }
        if showsAdd { AddExtensionButton() }
      }
      .fixedSize()
      .onChange(of: showsAdd, initial: true) { model.showsAddExtension = showsAdd }
      .background {
        Color.clear.task(id: room.budget) {
          try? await Task.sleep(for: .milliseconds(300))
          if !Task.isCancelled { settled = room.budget }
        }
        ToolbarItemResizer(
          labels: strip.shown.map(label), showsMore: !strip.more.isEmpty, showsAdd: showsAdd)
      }
    }
  }

  @State private var settled: CGFloat?
  private var current: MainView? { model.selected == nil ? model.mainView : nil }

  private func strip(of tabs: [TabDescriptor], _ label: (TabDescriptor) -> String) -> TabStrip {
    let strip = TabStrip.split(tabs: tabs, current: current, budget: Self.mode == 4 ? min(room.budget, settled ?? room.budget) : room.budget) {
      TabStrip.width(ofSegments: $0.map(label))
    }
    #if DEBUG
      Self.last = (room, strip)
      Self.note(
        "split column \(Int(room.column.lowerBound))-\(Int(room.column.upperBound)) nav \(room.navigationEnd.map { Int($0) } ?? -1) budget \(Int(room.budget)) shown \(strip.shown.count) more \(strip.more.count)"
      )
    #endif
    return strip
  }

  #if DEBUG
    /// What the last split read and answered, for ShellSelfTest.
    static var last: (room: TabStripRoom, strip: TabStrip)?
    static var trace: [String] = []
    static var mode = 0
    static func note(_ text: String) {
      let entry = "\(nowMs() % 100_000) \(text)"
      if trace.last?.split(separator: " ", maxSplits: 1).last != entry.split(separator: " ", maxSplits: 1).last {
        trace.append(entry)
      }
    }
  #endif
}

/// Opens a popover, not a menu, for the same reason as Recent Places.
private struct MoreTabsButton: View {
  @EnvironmentObject var model: BoardModel
  let tabs: [TabDescriptor]
  let now: Int64
  @State private var showing = false

  var body: some View {
    ToolbarIconButton(title: "More Tabs", icon: "ellipsis", help: ViewPicker.help(tabs), id: "tab-more") {
      showing.toggle()
    }
    .popover(isPresented: $showing, arrowEdge: .bottom) {
      VStack(alignment: .leading, spacing: 0) {
        ForEach(tabs) { tab in
          PlaceRow(title: ContentView.viewLabel(tab.title, model.viewCount(tab.view, now: now))) {
            showing = false
            model.show(tab.view)
          } icon: {
            Image(systemName: tab.symbol).accessibilityHidden(true)
          }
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
      ViewPicker.note("resize \(labels.count): visible \(item.isVisible) frame \(Int(item.view?.frame.width ?? -1))")
      item.view?.invalidateIntrinsicContentSize()
      if ViewPicker.mode == 1 { item.visibilityPriority = .high }
    }
    guard ViewPicker.mode >= 2 else { return }
    drawn.resize?.cancel()
    drawn.resize = Task { @MainActor [weak view] in
      for delay in [150, 400, 1000] {
        try? await Task.sleep(for: .milliseconds(delay))
        guard !Task.isCancelled, let view, let item = Self.item(holding: view) else { return }
        ViewPicker.note("check +\(delay): visible \(item.isVisible)")
        if item.isVisible { return }
        if ViewPicker.mode == 3 {
          item.visibilityPriority = .high
          await Task.yield()
          item.visibilityPriority = .standard
        } else if #available(macOS 15, *) {
          item.isHidden = true
          await Task.yield()
          item.isHidden = false
        }
      }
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
    var resize: Task<Void, Never>?
  }
}
