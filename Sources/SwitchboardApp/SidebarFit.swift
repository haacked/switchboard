import SwiftUI

/// Whether the window's sidebar shows. A list and detail view, such as the Inbox, in a window too narrow for the
/// sidebar, the list, and a comfortable detail hides the sidebar. The sidebar shows again when that stops holding.
///
/// The user's own toggles win:
/// - The rule hides the sidebar only when the narrow list case starts, and only if the sidebar shows at that moment.
/// - The rule shows the sidebar again only if the rule hid it.
/// - A toggle in the narrow list case stops the rule from hiding the sidebar until the window is at least
///   `collapseBelow` wide again. A view switch does not end it.
///
/// At launch, SwiftUI passes the sidebar state that AppKit restored to the setter before the first measurement. That state
/// can be older than the last run's last change, for example when the app was killed. The caller keeps `userHidden`
/// across launches with `save(to:)`, at launch and at each change. A run in which only the rule hides the sidebar never
/// changes `userHidden`. In that run, the launch write replaces a stale record from an earlier run. A restored hidden
/// sidebar stays hidden only when the user hid it as the last run ended. Any other restored hide is the rule's. The
/// sidebar then shows again when the narrow list case does not hold.
struct SidebarFit: Equatable {
  /// The defaults key under which `save(to:)` keeps `userHidden` across launches.
  static let userHiddenKey = "sidebarUserHidden"

  /// The width from which the Inbox detail's header shows the permission mode, the account, and the project beside the
  /// session's name, when the texts are short.
  static var detailComfortWidth: CGFloat { 620 }

  /// The window width under which a list and detail view hides the sidebar: the width that fits the sidebar, the list,
  /// and a detail `detailComfortWidth` wide.
  static var collapseBelow: CGFloat {
    typealias Split = ListDetailSplit<EmptyView, EmptyView>
    return ContentView.sidebarIdealWidth + Split.listIdealWidth + Split.dividerWidth + detailComfortWidth
  }

  private(set) var visibility: NavigationSplitViewVisibility = .automatic
  /// True while a list and detail view shows in a window narrower than `collapseBelow`.
  private var narrowList = false
  /// True while the sidebar is hidden because the rule hid it.
  private(set) var autoHidden = false
  /// True after the user toggled the sidebar in the narrow list case, until the window is wide again.
  private var userOverride = false
  /// True after the first `update` with a measured width.
  private var measured = false
  /// True when the user had hidden the sidebar as the last run ended.
  private let userHidLastRun: Bool

  init(userHidLastRun: Bool = false) {
    self.userHidLastRun = userHidLastRun
  }

  /// Reads the record that `save(to:)` wrote in the last run.
  init(restoringFrom defaults: UserDefaults) {
    self.init(userHidLastRun: defaults.bool(forKey: Self.userHiddenKey))
  }

  /// Records `userHidden` for the next launch.
  func save(to defaults: UserDefaults) {
    defaults.set(userHidden, forKey: Self.userHiddenKey)
  }

  /// `.all`, `.doubleColumn`, and `.automatic` all show a two-column split's sidebar.
  var showsSidebar: Bool { visibility != .detailOnly }

  /// True while the sidebar is hidden and the rule did not hide it.
  var userHidden: Bool { !showsSidebar && !autoHidden }

  /// Applies the rule to a window `windowWidth` points wide. A width of 0 means that the window has not been measured
  /// yet. It changes nothing.
  mutating func update(windowWidth: CGFloat, isListDetail: Bool) {
    guard windowWidth > 0 else { return }
    measured = true
    if windowWidth >= Self.collapseBelow { userOverride = false }
    let holds = isListDetail && windowWidth < Self.collapseBelow
    if holds && !narrowList && showsSidebar && !userOverride {
      visibility = .detailOnly
      autoHidden = true
    } else if !holds && narrowList && autoHidden {
      visibility = .all
      autoHidden = false
    }
    narrowList = holds
  }

  /// Applies a visibility that the split view sets. After the first measurement it is the user's toggle. Before it, it is
  /// the state that the window restored from the last run. A value that shows the sidebar when it already shows, or
  /// hides it when it is already hidden, is not a change.
  mutating func userSet(_ value: NavigationSplitViewVisibility) {
    guard (value != .detailOnly) != showsSidebar else { return }
    visibility = value
    guard measured else {
      // The first update then shows a sidebar that the rule hid once the narrow list case does not hold.
      autoHidden = value == .detailOnly && !userHidLastRun
      narrowList = autoHidden
      return
    }
    autoHidden = false
    if narrowList { userOverride = true }
  }
}
