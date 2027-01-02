import SwiftUI

/// A list on the left and the current item's detail on the right, as the window, Issues, and Loops show them. A drag on
/// the divider sets the list's width, which the app keeps under `widthKey` across view switches and relaunches.
///
/// It is not an `HSplitView`, because that split saves no divider position.
struct ListDetailSplit<ListContent: View, Detail: View>: View {
  static var listMinWidth: CGFloat { 200 }
  static var listIdealWidth: CGFloat { 280 }
  static var listMaxWidth: CGFloat { 420 }
  static var dividerWidth: CGFloat { 1 }
  /// The narrowest the detail pane gets.
  static var detailMinWidth: CGFloat { 340 }
  /// The step of VoiceOver's increment and decrement actions on the divider.
  static var accessibilityStep: CGFloat { 20 }

  /// The list's width for a stored width, or the ideal width when nothing is stored. It stays between the list's
  /// minimum and maximum. It leaves the detail its minimum in a split `available` points wide. An `available` of 0
  /// means that the split has not been measured yet. Only the list's own bounds apply then.
  static func listWidth(
    stored: CGFloat?, available: CGFloat, listMin: CGFloat = listMinWidth, listIdeal: CGFloat = listIdealWidth,
    detailMin: CGFloat = detailMinWidth
  ) -> CGFloat {
    var upper = listMaxWidth
    if available > 0 { upper = min(upper, available - dividerWidth - detailMin) }
    return max(listMin, min(stored ?? listIdeal, upper))
  }

  @AppStorage private var stored: Double?
  @State private var available: CGFloat = 0
  /// How far the current drag has moved the divider. The stored width changes only when the drag ends.
  @GestureState private var dragOffset: CGFloat = 0
  private let listMin: CGFloat
  private let listIdeal: CGFloat
  private let detailMin: CGFloat
  /// Whether the list has its own surface and a divider. Without them, it sits on the window's shell.
  private let separatesList: Bool
  private let list: () -> ListContent
  private let detail: () -> Detail

  init(
    widthKey: String, listMin: CGFloat = Self.listMinWidth, listIdeal: CGFloat = Self.listIdealWidth,
    detailMin: CGFloat = Self.detailMinWidth, separatesList: Bool = true,
    @ViewBuilder list: @escaping () -> ListContent, @ViewBuilder detail: @escaping () -> Detail
  ) {
    _stored = AppStorage(widthKey)
    self.listMin = listMin
    self.listIdeal = listIdeal
    self.detailMin = detailMin
    self.separatesList = separatesList
    self.list = list
    self.detail = detail
  }

  private func listWidth(_ stored: CGFloat?) -> CGFloat {
    Self.listWidth(stored: stored, available: available, listMin: listMin, listIdeal: listIdeal, detailMin: detailMin)
  }

  var body: some View {
    let base = listWidth(stored.map { CGFloat($0) })
    let width = listWidth(base + dragOffset)
    HStack(spacing: 0) {
      list().frame(width: width).appSurface(separatesList ? Surface.list : Surface.shell)
      // The detail comes later in the stack. Without the z-index, the detail covers the right part of the drag area.
      divider(base: base, width: width).zIndex(1)
      detail().frame(minWidth: detailMin, maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(minWidth: listMin + Self.dividerWidth + detailMin)
    // A split at least this wide gives the list its maximum. Wider widths need no new layout.
    .onGeometryChange(for: CGFloat.self) {
      min($0.size.width, Self.listMaxWidth + Self.dividerWidth + detailMin)
    } action: {
      available = $0
    }
  }

  private func divider(base: CGFloat, width: CGFloat) -> some View {
    Divider().surfaceLine()
      .opacity(separatesList ? 1 : 0)
      .frame(width: Self.dividerWidth)
      .overlay {
        Color.clear
          .frame(width: 7)
          .contentShape(Rectangle())
          .pointer(.columnResize)
          .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
              .updating($dragOffset) { drag, offset, _ in offset = drag.translation.width }
              .onEnded { drag in store(listWidth(base + drag.translation.width)) })
      }
      .accessibilityElement()
      .accessibilityLabel("List width")
      .accessibilityValue("\(Int(width)) points")
      .accessibilityAdjustableAction { direction in
        let step = direction == .increment ? Self.accessibilityStep : -Self.accessibilityStep
        store(listWidth(width + step))
      }
  }

  private func store(_ width: CGFloat) { stored = Double(width) }
}

/// Rows of placeholder text while a list's first read runs. Each row shows `title` over `caption`, redacted.
struct ListSkeleton: View {
  let title: String
  let caption: String
  /// What VoiceOver reads for the skeleton.
  let label: String

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.medium) {
      ForEach(0..<6, id: \.self) { _ in
        VStack(alignment: .leading, spacing: Spacing.xSmall) {
          Text(title).fontWeight(.medium)
          Text(caption).captionFont()
        }
      }
    }
    .redacted(reason: .placeholder)
    .padding(.horizontal, Design.listInset)
    .padding(.vertical, Spacing.large)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .accessibilityLabel(label)
  }
}

/// The scrolling rows of the list that `list` names, with its keys. Each increment of `jumps` scrolls to the row that
/// `current` names. The content gives each row `.id`, and passes `focus` to its `rowTaps`, so a click on a
/// row focuses the list.
struct ListRows<Content: View>: View {
  @EnvironmentObject var model: BoardModel
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @FocusState private var focused: Bool
  let list: MainView
  let jumps: Int
  let current: () -> String?
  let move: (_ step: Int, _ wrap: Bool) -> Void
  let open: () -> Void
  @ViewBuilder let content: (_ focus: @escaping () -> Void) -> Content

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 2) { content { focused = true } }
          .padding(.vertical, 6)
      }
      .listKeys(list, $focused, model: model, move: move, open: open)
      .onChange(of: jumps) {
        if let id = current() { proxy.scrollTo(id, reduceMotion: reduceMotion) }
      }
    }
  }
}

/// A list header's button that reads the list again.
struct ListRefreshButton: View {
  let reading: Bool
  let help: String
  let action: () -> Void

  var body: some View {
    Button(action: action) { Image(systemName: "arrow.clockwise") }
      .buttonStyle(.borderless)
      .disabled(reading)
      .help(help)
      .accessibilityLabel("Refresh")
  }
}

/// A list section's title and its count, above the section's rows. A section that collapses shows a chevron. The
/// count sits at the trailing edge, as in the Sessions list's section headers, and a zero count does not show.
struct ListSectionHeader: View {
  let title: String
  let count: Int
  var collapsed: Bool?
  /// False for a header inside a container that already pads its content, such as the session side panel.
  var inset = true

  var body: some View {
    HStack(spacing: 4) {
      if let collapsed {
        Image(systemName: collapsed ? "chevron.right" : "chevron.down").captionFont().accessibilityHidden(true)
      }
      CountedTitle(title: title, count: count)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Self.spoken(title: title, count: count, collapsed: collapsed))
    .accessibilityAddTraits(.isHeader)
    .sectionLabel()
    .padding(
      inset ? EdgeInsets(top: 10, leading: Design.listInset, bottom: 4, trailing: Design.listInset) : EdgeInsets())
  }

  /// What VoiceOver reads for the header: the title, then the count when it is not zero, then whether a section that
  /// collapses is collapsed or expanded.
  static func spoken(title: String, count: Int, collapsed: Bool? = nil) -> String {
    var parts = [title]
    if count > 0 { parts.append("\(count)") }
    if let collapsed { parts.append(collapsed ? "collapsed" : "expanded") }
    return parts.joined(separator: ", ")
  }
}

/// A title with its count at the trailing edge. A zero count does not show.
struct CountedTitle: View {
  let title: String
  let count: Int

  var body: some View {
    HStack(spacing: 4) {
      Text(title)
      Spacer(minLength: 4)
      if count > 0 { Text("\(count)").monospacedDigit() }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(ListSectionHeader.spoken(title: title, count: count))
  }
}

extension View {
  /// Runs `focus` on a click, beside the row's own tap action.
  func rowTaps(_ focus: @escaping () -> Void) -> some View {
    simultaneousGesture(TapGesture().onEnded(focus))
  }

  /// A list row's padding, the background that marks the current row, and the ring of a highlighted session.
  /// The background sits halfway to `Design.listInset`, so the row's content starts at the list's inset.
  func listRowChrome(current: Bool, highlighted: Bool = false) -> some View {
    padding(.horizontal, Design.listInset / 2)
      .padding(.vertical, 6)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(RoundedRectangle(cornerRadius: 8).fill(current ? Surface.selection : Color.clear))
      .highlightRing(highlighted, cornerRadius: 8, outset: 0)
      .padding(.horizontal, Design.listInset / 2)
      .contentShape(Rectangle())
  }

  /// The keys of the list that `list` names, while it has focus. j and k call `move` with a step that goes around
  /// the ends. ↓ and ↑ call it with a step that stops at the ends. Return calls `open`.
  func listKeys(
    _ list: MainView, _ focused: FocusState<Bool>.Binding, model: BoardModel,
    move: @escaping (_ step: Int, _ wrap: Bool) -> Void, open: @escaping () -> Void
  ) -> some View {
    let next = String(AppShortcut.listNext.keys[0].key.character)
    let previous = String(AppShortcut.listPrevious.keys[0].key.character)
    return focusable()
      .focused(focused)
      .focusEffectDisabled()
      .onKeyPress(characters: CharacterSet(charactersIn: next + previous), phases: .down) { press in
        move(press.characters == next ? 1 : -1, true)
        return .handled
      }
      .onKeyPress(keys: [.upArrow, .downArrow, .return], phases: [.down, .repeat]) { press in
        switch NavKey.action(press.key, modifiers: press.modifiers) {
        case .move(.down): move(1, false)
        case .move(.up): move(-1, false)
        case .open: open()
        default: return .ignored
        }
        return .handled
      }
      .takesListFocus(list, focused, model: model)
      .onChange(of: model.shownView == list, initial: true) { _, shows in
        // An open sheet's field keeps the keyboard when a refresh brings the list up behind it.
        if shows, !model.presentingSheet { focused.take() }
      }
  }
}
