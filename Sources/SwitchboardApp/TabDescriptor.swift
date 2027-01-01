/// How the window names one main view: its item in the rail, its View menu item, its entry in the shortcuts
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

  /// The title as a sentence names the view, such as "the Inbox".
  var phrase: String {
    switch view {
    case .inbox, .board: "the \(title)"
    case .sessions, .chats, .issues, .loops, .selfDriving, .source: title
    }
  }

  /// The title of the View menu item that shows the view.
  var menuTitle: String { "Show \(title)" }

  /// `tabs` with their shortcuts, which go by position. Sessions and Chats have none and take no position,
  /// so each other view keeps its number. A tab past the last number key has none either.
  static func withShortcuts(_ tabs: [TabDescriptor]) -> [TabDescriptor] {
    var position = 0
    return tabs.map { tab in
      guard SessionList(tab.view) == nil else { return tab }
      position += 1
      var tab = tab
      tab.shortcut = AppShortcut.viewPositions.contains(position) ? .showView(position) : nil
      return tab
    }
  }
}
