import SwiftUI

/// The part of the app that a shortcut works in. The shortcuts overlay shows one section per area.
enum ShortcutArea: CaseIterable, Identifiable {
  case navigation, sessions, inboxDecisions, board, messageField, terminal

  var id: Self { self }

  var title: String {
    switch self {
    case .navigation: "Navigation"
    case .sessions: "Sessions"
    case .inboxDecisions: "Inbox decisions"
    case .board: "Board"
    case .messageField: "Message field"
    case .terminal: "Terminal"
    }
  }
}

/// How the app binds a shortcut.
enum ShortcutKind: Equatable {
  /// A main-menu item binds it through `shortcut(_:)`.
  case menu
  /// An ⌥ alternate menu item inherits it from the item it replaces, so no `shortcut(_:)` call binds it.
  case menuAlternate
  /// A button in a view binds it through `shortcut(_:)`.
  case view
  /// An `onKeyPress` handler, a key monitor, or the terminal handles it. Nothing binds it.
  case handler
}

/// Every keyboard shortcut in the app. The menus and buttons bind their keys from here, and the shortcuts
/// overlay lists these entries, so the overlay can't drift from the real bindings.
///
/// Menu shortcuts carry ⌘, because a focused terminal keeps every other key. SwiftTerm offers a ⌘ key to the
/// menu bar before the terminal's program, as long as `shouldSendCommandKeyToTerminal` stays nil.
enum AppShortcut: Hashable, CaseIterable, Identifiable {
  // Navigation
  /// Shows the tab at this position in the view picker, counted from 1.
  case showView(Int)
  case filterSessions
  case back, forward, showRecentPlaces, nextNeedingYou, nextSession, previousSession, nextInboxItem, previousInboxItem
  case searchSessions, quickAsk, focusList, keyboardShortcuts
  case listNext, listPrevious, listOpen
  case searchResultMove, searchResultOpen, searchClose
  case showMorePermissions
  // Sessions
  case newSession, newSessionInGroup, newConversation, importSessions, openOperator, openManager
  case openFollowThroughTranscript
  case stopClaude, resumeClaude, markDone, acknowledge, explainReply, deleteSelection
  case startIssueSession, startFollowup, reloadImport
  // Inbox decisions
  case primaryAction, decisionNext, decisionPrevious, decisionReview, decisionOther, decisionSkip, decisionAsk
  case decisionPick
  // Board
  case newGroup, boardMove, boardOpen, boardExtend, boardToggle, boardClear
  // Message field
  case sendMessage, messageNewline, slashMove, slashAccept, messageEscape, pasteImage
  // Terminal
  case focusTerminal, sidebarToTerminal, terminalNewline

  /// The positions that have a number key.
  static let viewPositions = 1...9

  /// Every entry, in the order that the overlay lists them.
  static let allCases: [AppShortcut] =
    viewPositions.map(AppShortcut.showView) + [
      .filterSessions,
      .back, .forward, .showRecentPlaces, .nextNeedingYou, .nextSession, .previousSession, .nextInboxItem,
      .previousInboxItem,
      .searchSessions, .quickAsk, .focusList, .keyboardShortcuts,
      .listNext, .listPrevious, .listOpen,
      .searchResultMove, .searchResultOpen, .searchClose,
      .showMorePermissions,
      .newSession, .newSessionInGroup, .newConversation, .importSessions, .openOperator, .openManager,
      .openFollowThroughTranscript,
      .stopClaude, .resumeClaude, .markDone, .acknowledge, .explainReply, .deleteSelection,
      .startIssueSession, .startFollowup, .reloadImport,
      .primaryAction, .decisionNext, .decisionPrevious, .decisionReview, .decisionOther, .decisionSkip, .decisionAsk,
      .decisionPick,
      .newGroup, .boardMove, .boardOpen, .boardExtend, .boardToggle, .boardClear,
      .sendMessage, .messageNewline, .slashMove, .slashAccept, .messageEscape, .pasteImage,
      .focusTerminal, .sidebarToTerminal, .terminalNewline,
    ]

  var id: Self { self }

  var kind: ShortcutKind {
    switch self {
    case .openFollowThroughTranscript: .menuAlternate
    case .primaryAction, .sendMessage, .startIssueSession, .startFollowup, .reloadImport, .showMorePermissions: .view
    case .listNext, .listPrevious, .listOpen, .searchResultMove, .searchResultOpen, .searchClose, .deleteSelection,
      .decisionNext, .decisionPrevious, .decisionReview, .decisionOther, .decisionSkip, .decisionAsk, .decisionPick,
      .boardMove, .boardOpen, .boardExtend, .boardToggle, .boardClear, .messageNewline, .slashMove, .slashAccept,
      .messageEscape, .pasteImage, .sidebarToTerminal, .terminalNewline:
      .handler
    default: .menu
    }
  }

  var area: ShortcutArea {
    switch self {
    case .showView, .filterSessions, .back, .forward,
      .showRecentPlaces, .nextNeedingYou, .nextSession, .previousSession, .nextInboxItem, .previousInboxItem,
      .searchSessions, .quickAsk, .focusList, .keyboardShortcuts,
      .listNext, .listPrevious, .listOpen, .searchResultMove, .searchResultOpen, .searchClose, .showMorePermissions:
      .navigation
    case .newSession, .newSessionInGroup, .newConversation, .importSessions, .openOperator, .openManager,
      .openFollowThroughTranscript,
      .stopClaude, .resumeClaude, .markDone, .acknowledge, .explainReply, .deleteSelection, .startIssueSession,
      .startFollowup,
      .reloadImport:
      .sessions
    case .primaryAction, .decisionNext, .decisionPrevious, .decisionReview, .decisionOther, .decisionSkip,
      .decisionAsk, .decisionPick:
      .inboxDecisions
    case .newGroup, .boardMove, .boardOpen, .boardExtend, .boardToggle, .boardClear: .board
    case .sendMessage, .messageNewline, .slashMove, .slashAccept, .messageEscape, .pasteImage:
      .messageField
    case .focusTerminal, .sidebarToTerminal, .terminalNewline: .terminal
    }
  }

  /// The tab that the entry shows, when `tabs` has one at its position.
  private func tab(in tabs: [TabDescriptor]) -> TabDescriptor? { tabs.first { $0.shortcut == self } }

  /// False for a tab position that `tabs` has no tab at. The View menu has no item for that position.
  private func isOffered(in tabs: [TabDescriptor]) -> Bool {
    if case .showView = self { return tab(in: tabs) != nil }
    return true
  }

  /// What the overlay says the shortcut does while the view picker offers `tabs`.
  func title(in tabs: [TabDescriptor]) -> String {
    switch self {
    case .showView(let position): "Show \(tab(in: tabs)?.phrase ?? "tab \(position)")"
    case .filterSessions: "Filter sessions by org or project"
    case .back: "Back"
    case .forward: "Forward"
    case .showRecentPlaces: "Show recent places"
    case .nextNeedingYou: "Next session that needs you"
    case .nextSession: "Next session"
    case .previousSession: "Previous session"
    case .nextInboxItem: "Next Inbox session"
    case .previousInboxItem: "Previous Inbox session"
    case .searchSessions: "Search sessions"
    case .quickAsk: "Ask Switchboard"
    case .focusList: "Move focus to the list"
    case .keyboardShortcuts: "Show keyboard shortcuts"
    case .listNext: "Next item in a list"
    case .listPrevious: "Previous item in a list"
    case .listOpen: "Open the selected item"
    case .searchResultMove: "Move through search results"
    case .searchResultOpen: "Open the search result"
    case .searchClose: "Close search"
    case .showMorePermissions: "Show more of an extension's permissions"
    case .newSession: "New session"
    case .newSessionInGroup: "New session in the selected project"
    case .newConversation: "New Manager conversation"
    case .importSessions: "Import sessions"
    case .openOperator: "Open the Operator"
    case .openManager: "Open the Manager"
    case .openFollowThroughTranscript: "Open the Follow-through transcript"
    case .stopClaude: "Stop Claude"
    case .resumeClaude: "Resume Claude"
    case .markDone: "Mark done or not done"
    case .acknowledge: "Acknowledge"
    case .explainReply: "Explain the session's last reply"
    case .deleteSelection: "Delete the selected sessions"
    case .startIssueSession: "Start a session on the issue or work item"
    case .startFollowup: "Start the follow-up"
    case .reloadImport: "Reload sessions to import"
    case .primaryAction: "Choose the highlighted answer, go to the next decision, or submit"
    case .decisionNext: "Next decision"
    case .decisionPrevious: "Previous decision"
    case .decisionReview: "Review every answer"
    case .decisionOther: "Write another answer"
    case .decisionSkip: "Skip the decision"
    case .decisionAsk: "Ask about the decision"
    case .decisionPick: "Pick an option"
    case .newGroup: "New project"
    case .boardMove: "Move between cards"
    case .boardOpen: "Open the card"
    case .boardExtend: "Extend the selection"
    case .boardToggle: "Select or deselect the card"
    case .boardClear: "Clear the selection"
    case .sendMessage: "Send the message"
    case .messageNewline: "Insert a new line"
    case .slashMove: "Move through slash commands"
    case .slashAccept: "Accept the slash command"
    case .messageEscape: "Close completions, or clear the field (twice)"
    case .pasteImage: "Paste an image"
    case .focusTerminal: "Move focus to the terminal"
    case .sidebarToTerminal: "Move focus from the sidebar to the terminal"
    case .terminalNewline: "Insert a new line in Claude's prompt"
    }
  }

  /// Every title the entry's menu item can show while the view picker offers `tabs`. An entry that ends in "…"
  /// matches a title that starts with the rest, for the item whose title names the selected group. Empty for entries
  /// that no menu item carries.
  func menuTitles(in tabs: [TabDescriptor]) -> [String] {
    switch self {
    case .showView(let position): [tab(in: tabs)?.menuTitle ?? "Show Tab \(position)"]
    case .filterSessions: ["Filter Sessions…"]
    case .back: ["Back"]
    case .forward: ["Forward"]
    case .showRecentPlaces: ["Show Recent Places"]
    case .nextNeedingYou: ["Next Needing You"]
    case .nextSession: ["Next Session"]
    case .previousSession: ["Previous Session"]
    case .nextInboxItem: ["Next Inbox Item"]
    case .previousInboxItem: ["Previous Inbox Item"]
    case .searchSessions: ["Search Sessions…"]
    case .quickAsk: ["Ask Switchboard…"]
    case .focusList: ["Move Focus to List"]
    case .keyboardShortcuts: ["Keyboard Shortcuts"]
    case .newSession: ["New Session…"]
    case .newSessionInGroup: ["New Session in …"]
    case .newConversation: ["New Conversation"]
    case .importSessions: ["Import Sessions…"]
    case .openOperator: ["Open Operator"]
    case .openManager: ["Open Manager"]
    case .openFollowThroughTranscript: ["Open Follow-through Transcript"]
    case .stopClaude: ["Stop Claude"]
    case .resumeClaude: ["Resume Claude"]
    case .markDone: ["Mark Done", "Mark Not Done"]
    case .acknowledge: ["Acknowledge", "Undo Acknowledge"]
    case .explainReply: ["Explain Last Reply…"]
    case .newGroup: ["New Project"]
    case .focusTerminal: ["Move Focus to Terminal"]
    default: []
    }
  }

  /// The keys the overlay shows, in order. For a `.menu`, `.menuAlternate`, or `.view` entry, the first is
  /// the binding.
  var keys: [KeyboardShortcut] {
    switch self {
    case .showView(let position): [Self.command(Character(String(position)))]
    case .filterSessions: [Self.command("o", .shift)]
    // An unshifted ⌘[ sends "[", so it can't match Previous Session's "{".
    case .back: [Self.command("[")]
    case .forward: [Self.command("]")]
    case .showRecentPlaces: [Self.command("y")]
    case .nextNeedingYou: [Self.command("j")]
    // A US keyboard sends ⇧⌘] as "}" with ⌘ and ⇧. A menu item that stores "]" with ⇧⌘ does not match that
    // event, so these store the shifted characters, as Safari's Show Next Tab does.
    case .nextSession: [Self.command("}")]
    case .previousSession: [Self.command("{")]
    case .nextInboxItem: [Self.command("]", .option)]
    case .previousInboxItem: [Self.command("[", .option)]
    case .searchSessions: [Self.command("k")]
    case .quickAsk: [Self.command("k", .shift)]
    case .focusList: [Self.command("l")]
    // A bare "?" on a menu item would take the character from every text field, and ⇧⌘/ is the system's
    // Help search.
    case .keyboardShortcuts: [Self.command("/"), KeyboardShortcut("?", modifiers: [])]
    case .listNext: [KeyboardShortcut("j", modifiers: []), KeyboardShortcut(.downArrow, modifiers: [])]
    case .listPrevious: [KeyboardShortcut("k", modifiers: []), KeyboardShortcut(.upArrow, modifiers: [])]
    case .listOpen, .boardOpen, .searchResultOpen: [KeyboardShortcut(.return, modifiers: [])]
    case .searchResultMove, .slashMove:
      [KeyboardShortcut(.downArrow, modifiers: []), KeyboardShortcut(.upArrow, modifiers: [])]
    case .searchClose, .boardClear, .messageEscape: [KeyboardShortcut(.escape, modifiers: [])]
    case .showMorePermissions: [KeyboardShortcut(.pageDown, modifiers: [])]
    case .newSession: [Self.command("n")]
    case .newSessionInGroup: [Self.command("n", .shift)]
    // ⌘T is Move Focus to Terminal, so a new conversation takes ⌥⌘N.
    case .newConversation: [Self.command("n", .option)]
    case .importSessions: [Self.command("i", .shift)]
    case .openOperator: [Self.command("o", .option)]
    case .openManager: [Self.command("m", .shift)]
    case .openFollowThroughTranscript: [Self.command("m", [.shift, .option])]
    case .stopClaude: [Self.command(".")]
    case .resumeClaude: [Self.command("r", .shift)]
    case .markDone: [Self.command("d", .shift)]
    case .acknowledge: [Self.command("a", .shift)]
    case .explainReply: [Self.command("e", .shift)]
    case .deleteSelection: [KeyboardShortcut(.delete, modifiers: .command)]
    case .startIssueSession, .startFollowup: [KeyboardShortcut(.return, modifiers: .command)]
    case .sendMessage: [KeyboardShortcut(.return, modifiers: .command), KeyboardShortcut(.return, modifiers: [])]
    case .reloadImport: [Self.command("r")]
    case .primaryAction: [KeyboardShortcut(.return, modifiers: [.command, .shift])]
    case .decisionNext: [KeyboardShortcut("]", modifiers: []), KeyboardShortcut(.rightArrow, modifiers: [])]
    case .decisionPrevious: [KeyboardShortcut("[", modifiers: []), KeyboardShortcut(.leftArrow, modifiers: [])]
    case .decisionReview: [KeyboardShortcut("r", modifiers: [])]
    case .decisionOther: [KeyboardShortcut("o", modifiers: [])]
    case .decisionSkip: [KeyboardShortcut("s", modifiers: [])]
    case .decisionAsk: [KeyboardShortcut("a", modifiers: []), KeyboardShortcut("/", modifiers: [])]
    case .decisionPick: (1...9).map { KeyboardShortcut(KeyEquivalent(Character(String($0))), modifiers: []) }
    case .newGroup: [Self.command("g", .shift)]
    case .boardMove: [.upArrow, .downArrow, .leftArrow, .rightArrow].map { KeyboardShortcut($0, modifiers: []) }
    case .boardExtend: [.upArrow, .downArrow, .leftArrow, .rightArrow].map { KeyboardShortcut($0, modifiers: .shift) }
    case .boardToggle: [KeyboardShortcut(.space, modifiers: [])]
    case .messageNewline: [KeyboardShortcut(.return, modifiers: .shift), KeyboardShortcut(.return, modifiers: .option)]
    case .slashAccept: [KeyboardShortcut(.tab, modifiers: [])]
    case .pasteImage: [Self.command("v")]
    case .focusTerminal: [Self.command("t")]
    case .sidebarToTerminal: [KeyboardShortcut(.return, modifiers: [])]
    case .terminalNewline: [KeyboardShortcut(.return, modifiers: .shift)]
    }
  }

  /// What the overlay shows in place of the keys, for a run of keys that reads better as a range.
  var label: String? {
    switch self {
    case .decisionPick: "1 to 9"
    case .boardMove: "← → ↑ ↓"
    case .boardExtend: "⇧ ← → ↑ ↓"
    default: nil
    }
  }

  /// Whether the app binds the entry on a Mac whose macOS major version is `macOSMajor`. macOS 14 has no
  /// alternate menu items, so Open Follow-through Transcript has no key there.
  func isAvailable(macOSMajor: Int) -> Bool { self != .openFollowThroughTranscript || macOSMajor >= 15 }

  /// The entries that the app binds on this Mac while the view picker offers `tabs`, in list order. The View
  /// menu has no item for a position without a tab, so that position's entry has no key.
  static func available(in tabs: [TabDescriptor]) -> [AppShortcut] {
    let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    return allCases.filter { $0.isOffered(in: tabs) && $0.isAvailable(macOSMajor: major) }
  }

  /// The key that a `.menu` or `.view` entry binds.
  var binding: KeyboardShortcut {
    precondition(kind == .menu || kind == .view, "\(self) is not bound by a menu item or a view")
    return keys[0]
  }

  /// The keys as the overlay and help tags show them, such as "⇧⌘]" or "⌘/ or ?".
  var glyphs: String { label ?? keys.map(Self.glyphs).joined(separator: " or ") }

  /// A help tag that ends with the shortcut, such as "Back (⌘[)".
  func help(_ text: String) -> String { "\(text) (\(glyphs))" }

  private static func command(_ key: Character, _ more: EventModifiers = []) -> KeyboardShortcut {
    KeyboardShortcut(KeyEquivalent(key), modifiers: more.union(.command))
  }

  /// A shortcut as the key a US keyboard types: AppKit can store ⇧⌘] as ⌘}, and both name one key press.
  struct Press: Hashable {
    var key: Character
    var modifiers: EventModifiers

    init(_ key: Character, _ modifiers: EventModifiers = .command) {
      self.modifiers = NavKey.modifiers(modifiers)
      switch key {
      case "}":
        self.key = "]"
        self.modifiers.insert(.shift)
      case "{":
        self.key = "["
        self.modifiers.insert(.shift)
      default:
        self.key = Character(key.lowercased())
      }
    }

    init(_ shortcut: KeyboardShortcut) { self.init(shortcut.key.character, shortcut.modifiers) }

    static func == (a: Press, b: Press) -> Bool { a.key == b.key && a.modifiers.rawValue == b.modifiers.rawValue }
    func hash(into hasher: inout Hasher) {
      hasher.combine(key)
      hasher.combine(modifiers.rawValue)
    }
  }

  /// The keys that AppKit and SwiftUI put in every Mac app's menus, such as Quit, Close, and the Edit menu, and
  /// ⌘P, which SwiftUI may add to the File menu. No entry may take one.
  static let systemPresses: Set<Press> = [
    Press("q"), Press("h"), Press("h", [.command, .option]), Press(","), Press("w"), Press("w", [.command, .option]),
    Press("m"), Press("m", [.command, .option]), Press("f", [.command, .control]), Press("z"),
    Press("z", [.command, .shift]), Press("x"), Press("c"), Press("v"), Press("v", [.command, .option, .shift]),
    Press("a"), Press("p"), Press("e"), Press("e", [.command, .control]), Press(" ", [.command, .control]),
    Press("/", [.command, .shift]),
  ]

  /// The entries that name a menu item titled `title` while the view picker offers `tabs`: the ones with that exact
  /// title, else the one with the longest title that ends in "…" and starts the item's title, so "New Session in
  /// Work…" finds the project item and "New Session…" finds New Session. A tab's entry matches only its exact title.
  /// A work item source picks its tab's title, so several entries can have one title.
  static func entries(menuTitle title: String, in tabs: [TabDescriptor]) -> [AppShortcut] {
    let entries = allCases.filter { $0.isOffered(in: tabs) }
    let exact = entries.filter { $0.menuTitles(in: tabs).contains(title) }
    guard exact.isEmpty else { return exact }
    let longest = entries.filter { $0.tab(in: tabs) == nil }
      .flatMap { entry in entry.menuTitles(in: tabs).map { (entry, $0) } }
      .filter { $0.1.hasSuffix("…") && title.hasPrefix(String($0.1.dropLast())) }
      .max { $0.1.count < $1.1.count }?.0
    return longest.map { [$0] } ?? []
  }

  static func glyphs(_ shortcut: KeyboardShortcut) -> String {
    let press = Press(shortcut)
    let order: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
    return order.filter { press.modifiers.contains($0.0) }.map(\.1).joined() + keyName(press.key)
  }

  private static func keyName(_ key: Character) -> String {
    switch key {
    case KeyEquivalent.return.character: "↩"
    case KeyEquivalent.escape.character: "⎋"
    case KeyEquivalent.delete.character: "⌫"
    case KeyEquivalent.tab.character: "⇥"
    case KeyEquivalent.space.character: "Space"
    case KeyEquivalent.upArrow.character: "↑"
    case KeyEquivalent.downArrow.character: "↓"
    case KeyEquivalent.leftArrow.character: "←"
    case KeyEquivalent.rightArrow.character: "→"
    case KeyEquivalent.pageDown.character: "Page Down"
    default: key.uppercased()
    }
  }
}

extension View {
  /// Binds the key of a `.menu` or `.view` entry. It has its own name so the source scan in `AppShortcutTests`
  /// can tell a listed binding from a raw `keyboardShortcut` call.
  /// A nil `entry` binds no key.
  func shortcut(_ entry: AppShortcut?) -> some View { keyboardShortcut(entry?.binding) }
}
