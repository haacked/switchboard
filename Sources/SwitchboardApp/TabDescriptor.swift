/// How the window names one main view: its segment in the view picker, its View menu item, its entry in the shortcuts
/// overlay, and its places in Recent Places.
struct TabDescriptor: Identifiable, Equatable {
  let view: MainView
  let title: String
  let symbol: String
  /// The menu shortcut that shows the view. `withShortcuts` sets it. It is nil for a view that has none.
  private(set) var shortcut: AppShortcut?

  var id: MainView { view }

  init(_ view: MainView, title: String, symbol: String) {
    self.view = view
    self.title = title
    self.symbol = symbol
  }

  /// The tab of `view`, with the view's own title and symbol.
  init(_ view: MainView) { self.init(view, title: view.title, symbol: view.symbol) }

  /// The title that the view picker shows, cut after `pickerLength` characters so that one long name can't fill the
  /// toolbar.
  var pickerTitle: String { title.count > Self.pickerLength ? title.prefix(Self.pickerLength) + "…" : title }

  private static let pickerLength = 18

  /// The title as a sentence names the view, such as "the Inbox".
  var phrase: String {
    switch view {
    case .inbox, .board: "the \(title)"
    case .issues, .loops, .selfDriving, .source: title
    }
  }

  /// The title of the View menu item that shows the view.
  var menuTitle: String { "Show \(title)" }

  /// `tabs` with their shortcuts, which go by position. A tab past the last number key has none.
  static func withShortcuts(_ tabs: [TabDescriptor]) -> [TabDescriptor] {
    tabs.enumerated().map { i, tab in
      var tab = tab
      tab.shortcut = AppShortcut.viewPositions.contains(i + 1) ? .showView(i + 1) : nil
      return tab
    }
  }
}
