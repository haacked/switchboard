import SwitchboardCore

/// A place in the window that Back and Forward return to.
struct NavLocation: Hashable {
  enum Place: Hashable {
    /// The Inbox with its current item.
    case inbox(String?)
    /// The Sessions list with no session selected.
    case sessions
    case board
    /// The Chats list with no conversation selected.
    case chats
    case issues
    case loops
    case selfDriving
    case source(String)
    case session(String)

    /// The list view that the place shows, or nil for a session.
    var mainView: MainView? {
      switch self {
      case .inbox: .inbox
      case .sessions: .sessions
      case .board: .board
      case .chats: .chats
      case .issues: .issues
      case .loops: .loops
      case .selfDriving: .selfDriving
      case .source(let id): .source(id)
      case .session: nil
      }
    }
  }

  var place: Place
  /// Whether the Inbox shows the item's terminal instead of its overview. Only the Inbox has a Terminal toggle.
  /// The flag is false for every other place.
  var terminal: Bool
}

/// How `navigate` records the location after its change.
enum NavRecord {
  /// The user went somewhere new.
  case push
  /// The window changed without a navigation, or history is restoring an entry.
  case replace
}

extension BoardModel {
  /// What the window shows now.
  var location: NavLocation {
    if let selection {
      return NavLocation(place: .session(selection), terminal: false)
    }
    switch mainView {
    case .sessions: return NavLocation(place: .sessions, terminal: false)
    case .board: return NavLocation(place: .board, terminal: false)
    case .chats: return NavLocation(place: .chats, terminal: false)
    case .issues: return NavLocation(place: .issues, terminal: false)
    case .loops: return NavLocation(place: .loops, terminal: false)
    case .selfDriving: return NavLocation(place: .selfDriving, terminal: false)
    case .source(let id): return NavLocation(place: .source(id), terminal: false)
    case .inbox: return NavLocation(place: .inbox(currentInboxItem), terminal: showingTerminal)
    }
  }

  /// The session or follow-up `id`, whatever the org filter says.
  func summary(_ id: String?) -> SessionSummary? {
    guard let id else { return nil }
    return allSessions.first { $0.id == id } ?? allFollowups.first { $0.id == id }
  }

  /// Maps a location to the place it shows now, or nil when its session is removed or the filter hides
  /// it. A hidden session counts as unavailable, because selecting it would widen the filter. So is a main view that
  /// the rail doesn't offer.
  func resolver() -> (NavLocation) -> NavLocation? {
    let shown = Set(board.map(\.id))
    let pending = pendingSelection
    let inbox = Set(sessions.map(\.id))
    let first = firstInboxRow
    let views = Set(shownMainViews)
    return { location in
      if let view = location.place.mainView, !views.contains(view) { return nil }
      switch location.place {
      case .sessions, .board, .chats, .issues, .loops, .selfDriving, .source:
        return NavLocation(place: location.place, terminal: false)
      case .inbox(let item):
        let current = item.flatMap { inbox.contains($0) ? $0 : nil } ?? first
        return NavLocation(place: .inbox(current), terminal: location.terminal)
      case .session(let id):
        guard shown.contains(id) || id == pending else { return nil }
        return NavLocation(place: .session(id), terminal: false)
      }
    }
  }

  /// Runs `change` and records the location once when it ends. A nested call records nothing, so the
  /// outermost call's mode wins. Each property that `location` reads calls this, so a write outside a
  /// `navigate` call records a navigation. The outermost call first stores what the list that shows has selected.
  func navigate(_ mode: NavRecord = .push, _ change: () -> Void = {}) {
    guard !navigating else { return change() }
    keepShownSelection()
    navigating = true
    change()
    navigating = false
    record(mode)
  }

  /// Clears the selection when it is one of `ids`, because those sessions are gone. The user did not
  /// navigate, so the current history entry changes in place.
  func deselect(_ ids: some Sequence<String>) {
    guard let id = selection, ids.contains(id) else { return }
    navigate(.replace) { selection = nil }
  }

  /// `history` publishes only when it changes, because a refresh every second would otherwise redraw the
  /// window each time.
  private func record(_ mode: NavRecord) {
    var updated = history
    switch mode {
    case .push: updated.push(location, resolve: resolver())
    case .replace: updated.replace(location)
    }
    if updated != history { history = updated }
    if let opened = inboxOpenedFromBoard, location.place != .inbox(opened) { inboxOpenedFromBoard = nil }
    if let answered = inboxAnsweredLast, location.place != .inbox(answered) { inboxAnsweredLast = nil }
    noteLocationChange(mode)
  }

  var canGoBack: Bool { history.canGo(.back, resolve: resolver()) }
  var canGoForward: Bool { history.canGo(.forward, resolve: resolver()) }
  var hasRecentPlaces: Bool { !recentPlaces.isEmpty }

  func goBack() { go(.back) }
  func goForward() { go(.forward) }

  /// The menu, the title bar's buttons, the mouse buttons, and swipes all call this to go back or forward. `input` names
  /// the input when the caller holds the event, as the mouse and swipe handler does.
  func go(_ direction: NavDirection, input: String? = nil) {
    track(direction == .back ? .back : .forward, input: input) {
      let resolve = resolver()
      guard let i = history.target(direction, resolve: resolve), let place = resolve(history.entries[i]) else {
        return
      }
      history.move(to: i)
      navigate(.replace) { restore(place) }
    }
  }

  /// The places that Recent Places offers, newest first.
  var recentPlaces: [NavLocation] { history.recent(resolve: resolver()) }

  /// Goes to a place from Recent Places, as a new navigation.
  func go(to place: NavLocation) {
    showingRecentPlaces = false
    guard let place = resolver()(place) else { return }
    withNavVia("recent") { navigate { restore(place) } }
  }

  private func restore(_ location: NavLocation) {
    if let view = location.place.mainView { show(view) }
    switch location.place {
    case .session(let id):
      selection = id
    case .inbox(let item):
      inboxFocus = item
      showingTerminal = location.terminal
      inboxJumps += 1
    case .sessions, .board, .chats, .issues, .loops, .selfDriving, .source:
      break
    }
  }

  /// The Recent Places text for a place.
  func label(for location: NavLocation) -> String {
    let name: (String?) -> String? = { self.summary($0)?.name }
    let text: String
    switch location.place {
    case .inbox(let item):
      let title = tab(.inbox).title
      text = name(item).map { "\(title): \($0)" } ?? title
    case .session(let id): text = name(id) ?? id
    case .sessions, .board, .chats, .issues, .loops, .selfDriving, .source:
      text = location.place.mainView.map { tab($0).title } ?? ""
    }
    return location.terminal ? "\(text) (terminal)" : text
  }
}
