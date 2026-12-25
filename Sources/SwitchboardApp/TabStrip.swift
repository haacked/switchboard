import AppKit

/// The tabs that the toolbar's view picker shows, and the ones that its More button lists.
struct TabStrip: Equatable {
  let shown: [TabDescriptor]
  let more: [TabDescriptor]

  /// Fills `budget` points with `tabs` in order. `width` measures a set of segments. The current tab always shows. Past
  /// the cut, it is the last segment. No other tab shows after the first one that doesn't fit. Without a work item
  /// source among them, every tab shows at any budget.
  static func split(
    tabs: [TabDescriptor], current: MainView?, budget: CGFloat, width: ([TabDescriptor]) -> CGFloat
  ) -> TabStrip {
    guard canOverflow(tabs), width(tabs) > budget else { return TabStrip(shown: tabs, more: []) }
    let place = tabs.firstIndex { $0.view == current }
    func segments(cutAt cut: Int) -> [TabDescriptor] {
      tabs[..<cut] + (place.map { $0 >= cut ? [tabs[$0]] : [] } ?? [])
    }
    var cut = 0
    while cut < tabs.count - 1, width(segments(cutAt: cut + 1)) <= budget { cut += 1 }
    let shown = segments(cutAt: cut)
    return TabStrip(shown: shown, more: tabs.filter { !shown.contains($0) })
  }

  /// Whether a work item source is among `tabs`. The built-in tabs alone never go into More.
  static func canOverflow(_ tabs: [TabDescriptor]) -> Bool { tabs.contains { !MainView.allCases.contains($0.view) } }

  /// The room for segments in a detail column `column` points wide. `leading` is the room that the toolbar items
  /// before the picker take in the column, or nil while it isn't known.
  static func budget(column: CGFloat, leading: CGFloat?) -> CGFloat {
    column - (leading ?? unknownLeading) - 2 * buttonWidth - margin
  }

  /// More than the window's buttons, the sidebar button, and the navigation buttons take beside a hidden sidebar in any
  /// toolbar design.
  private static let unknownLeading: CGFloat = 320
  /// The room for the More button, and the same again for the + button beside it.
  private static let buttonWidth: CGFloat = 44
  /// The gap before the picker, and the gaps and the button of the toolbar's overflow menu. AppKit reports none of them.
  private static let margin: CGFloat = 80

  /// The width of a segmented control with these labels. The control has the largest size that a toolbar gives one and
  /// SwiftUI's equal segments, so it is never narrower than the view picker.
  @MainActor static func width(ofSegments labels: [String]) -> CGFloat {
    guard !labels.isEmpty else { return 0 }
    if let width = widths[labels] { return width }
    let control = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: nil, action: nil)
    control.segmentDistribution = .fillEqually
    if #available(macOS 26, *) { control.controlSize = .extraLarge } else { control.controlSize = .large }
    if widths.count >= 64 { widths.removeAll() }
    let width = control.fittingSize.width
    widths[labels] = width
    return width
  }

  /// The measured widths by labels. AppKit takes 1 to 3 ms for each, and the split of tabs that don't fit needs several.
  @MainActor private static var widths: [[String]: CGFloat] = [:]
}

/// The room that the toolbar has for the view picker. The detail column and the toolbar item before the picker set it.
/// Neither moves when the tabs that the picker shows change.
struct TabStripRoom: Equatable {
  /// The horizontal extent of the detail column, without the part under a floating sidebar.
  var column: ClosedRange<CGFloat> = 0...0
  /// The trailing edge of the Recent Places button.
  var navigationEnd: CGFloat?

  /// Nil until the toolbar has followed a sidebar that just opened. The button's last place is left of the column then.
  var leading: CGFloat? {
    navigationEnd.flatMap { $0 >= column.lowerBound ? $0 - column.lowerBound : nil }
  }

  /// Whether the toolbar takes the + button without moving a session's own buttons into its overflow menu. A window
  /// 1024 pt wide has no room for both beside the sidebar, and each tab still shows the + button.
  func hasPlaceForAdd(besideSession: Bool) -> Bool {
    !besideSession || column.upperBound - column.lowerBound >= Self.columnWithSessionAndAdd
  }

  private static let columnWithSessionAndAdd: CGFloat = 780

  var budget: CGFloat { TabStrip.budget(column: column.upperBound - column.lowerBound, leading: leading) }
}
