import AppKit
import SwiftTerm
import SwiftUI
import SwitchboardCore

#if DEBUG
  /// A scripted check of the shell pane, run by `bin/test-gui`. SB_SHELL_TEST=<folder> makes the app run each
  /// command that a script writes to <folder>/cmd, one at a time. When the command is done, the app appends
  /// "shelltest: <command> -> <result>" to standard error and then deletes the file. The commands are:
  /// `click close` clicks the × on the Shell pane's label with mouse events at the button's place in the
  /// window. `click open` clicks Open Shell on the Claude pane's label the same way. SwiftUI builds no
  /// accessibility elements without an assistive app, so the test can't press a button by its label.
  /// `menu <menu> <item>` runs a menu item. `titles <menu>` reports the menu's item titles, each between bars, as in
  /// `|Back|Forward|`. `menu-states <menu>` reports the same titles, with `(disabled)` after each item that is off.
  /// `show-terminal` shows the terminals of an Inbox item, as its Terminal
  /// toggle does. `select <session>` selects a session. `type <text>` types the text and
  /// Return into the shell pane. `ctrl-d` types Ctrl-D there. `panes` reports how many terminals the window
  /// shows. `cmd-w` sends ⌘W to the menu bar and reports the menu item that owns ⌘W. `nav-keys` sends each of
  /// `navKeys` to the menu bar as a US keyboard types it, and reports the title of the menu item that ran.
  /// `mouse <3|4>` posts a press of mouse button 4 or 5 (button numbers 3 and 4) over the window to the app's
  /// event queue, so it passes through the app's event monitors as a real press does. `where` reports the place
  /// that the window shows. `snapshot <path>` draws the window as SB_SNAPSHOT does, and `snapshot-settings <path>` draws
  /// the Settings window the same way. `click-row <session>` clicks the
  /// session's row in the list with mouse events at the row's place in the window. `extend-row <session>` adds the
  /// session's row to the table's selection, as a ⌘-click does. `detail` reports
  /// "N sessions selected" while the detail pane shows the multi-selection, else the place that the window shows.
  /// `click-delete-selected` clicks Delete N Sessions… in the detail pane the same way. `sheet` reports the removal
  /// sheet's step: `none`, `checking`, or `confirming <number of sessions it deletes>`. `board-click <session>
  /// [count] [cmd|shift]` clicks the session's Board card `count` times, as a double click does for 2, with ⌘ or ⇧
  /// held. `board-click-empty <session>` clicks the empty space just below the card. `board-drag <session>
  /// <session> [cmd] [card]` drags from the empty space beside the first card, on the side that faces the second, to
  /// the middle of the second. With `card`, the drag starts at the middle of the first card. The three report
  /// `posted on` the hit view's type and send their events over the next half second. `board-selection` reports the
  /// selected ids, sorted and joined by commas, or `none`. `drag-control` adds a draggable text view outside the
  /// Board to the window, drags it the same way, and also reports `posted on`. `drags` reports how many drag
  /// sessions have started since launch from the view each drag pressed or one of its superviews. `settings-key`
  /// sends ⌘, to the menu bar and reports the menu item that ran, as `nav-keys` does. `settings` reports `shown
  /// <tab>` while the Settings window is on screen, else `hidden`. `open-settings <tab>` opens Settings at the tab,
  /// as the Issues view's gear button does. `close-settings` closes that window as its red button does, which does
  /// nothing while a sheet is open on it, and `close-settings force` closes it anyway. `pr-updates` reports the title and detail of Settings ▸ General's GitHub row,
  /// joined by " | ". `width <points>[x<height>]` sets the window's content width, and keeps its height without one.
  /// `min` stands for the least width or height that the app allows. It
  /// stops AppKit from saving the window's frame until `width restore` puts the frame from before the first `width`
  /// back. It reports `width <content width>`, and `width restore` reports `restored`. The window takes the height
  /// that the app allows only after the command, so `width reached` then reports `reached` and the window's size, or
  /// only the size when that is not the size that the last `width` asked for. A height that is not a finite number reports
  /// `no height`. `anchors <prefix>
  /// [<container>]` scrolls each click anchor whose name starts with the prefix into view, in every visible window, and
  /// reports `none` or the sorted names joined by commas, each followed by `:in` when the anchor lies inside its
  /// window's content and inside the container anchor's frame, else `:out`. `click-anchor <name>` clicks the view
  /// with that click anchor, as `click-delete-selected` does. It looks in the main window first, then in the app's other
  /// visible windows, such as a popover's. `press-anchor <name>` clicks the same way through the anchor's window, and
  /// makes the hit view's class take a first click. `fill <placeholder>|<text>` types the text into the field with that
  /// placeholder, in the main window or another visible window. The log line hides the text for a password or missing field. `submit <placeholder>|<text>` types the text the same way
  /// and then presses Return in the field. `menu-shortcuts` checks every menu item that has a key against `AppShortcut`
  /// and reports `none`, or each mismatch joined by "; ": `unlisted <title> <keys>` for an item that no entry names,
  /// `wrong <title> <keys> want <keys>`, or `missing <entry>` for a menu entry that no item carries. `question [sheet]`
  /// posts a ? press to the main window, or to its sheet, through the app's event queue, so the press passes through the
  /// app's key monitors as a typed ? does. `page-down` posts Page Down the same way, to the sheet when one is open.
  /// `escape` posts a press of Escape to the main window the same way. `focus` reports `terminal` while a terminal has
  /// the keyboard focus, else the type of the view that has it. `side-panel [open]` opens the side panel over the
  /// session that shows, and reports `open` or `closed`.
  /// `overlay` reports `hidden`, or `shown` and the overlay's areas joined by
  /// commas. `actions` reports the actions of the app's windows by their `ActionAnchor` names, from the top down and from
  /// left to right in a row, each followed by `:in`, or by `:out` when the window or a scroll view cuts it off, joined by
  /// commas, or `none`.
  /// `action-press <name>` clicks the middle of that action's control and reports `pressed <name>`. `list-cut <prefix>
  /// <container>` reports, without a scroll, how many of the anchors whose names start with the prefix the container
  /// shows, how many its lower edge cuts, and how many are below it, as `7 shown, 0 cut, 2 below`. `frame <anchor>` reports the width and height of the
  /// view with that click anchor in the main window, as `<width>x<height>`, or `none`. `stack` reports `none` when the
  /// selected session's PR has no stack, else the stack chip's text and the popover's PR numbers, top first, as in
  /// `2 of 4 | 104,103,102,101`. `context-menu <anchor>|<item>[|<item>…]` runs the item at that path in the context
  /// menu of the view with that click anchor, and reports `ran`, `disabled`, or what it could not find. `sheet-text`
  /// reports the texts of the sheet on the main window, else on the Settings window, and then its button titles, each
  /// between bars, or `no sheet`. `sheet-window` reports `main` or `settings` for the window with that sheet, or `none`.
  /// `press-sheet-button <title>` clicks that button in the sheet and reports `pressed`. `banner` reports the error that
  /// the window's banner shows, on one line, or `none`. `window-drag` reports what the last press
  /// on an empty part of the title bar did: `drag`, `double click`, or `none`. `title-click <anchor> [count]` presses
  /// the title bar 4 pt above the bottom of the view with that click anchor, at its middle. `zoomed` reports whether the
  /// window is zoomed. `full-screen [toggle]` reports `on` or `off`. `list-scroll [y]` scrolls the list that the window
  /// shows and reports how far it is from its top. `key <character>` posts a key press to the main window. `rail` reports
  /// the title of the rail item that the window shows as selected.
  @MainActor
  enum ShellSelfTest {
    /// The shortcuts that `nav-keys` sends, in order. Search Sessions is last, because it opens a sheet. New
    /// Conversation and Ask Switchboard stay out, because each one starts a conversation or opens a sheet that
    /// `bin/test-gui shell` does not expect.
    nonisolated static let navKeys: [AppShortcut] = [
      .nextSession, .previousSession, .focusList, .focusTerminal, .back, .forward, .showRecentPlaces, .searchSessions,
    ]

    static let folder = ProcessInfo.processInfo.environment["SB_SHELL_TEST"]
    /// `board-drag` hides this view so that it can't take a card drag.
    private static var dragControl: NSView?
    /// The window's frame and autosave name from before the first `width`.
    private static var savedFrame: (frame: NSRect, name: NSWindow.FrameAutosaveName)?
    /// The content size that the last `width` asked for. The height is nil when it kept the window's height.
    private static var asked: (width: Double, height: Double?)?

    static func start(_ model: BoardModel) {
      guard let folder else { return }
      let path = "\(folder)/cmd"
      Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
        MainActor.assumeIsolated {
          guard let command = try? String(contentsOfFile: path, encoding: .utf8) else { return }
          let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
          log("\(logged(line)) -> \(run(line, model))")
          // The script reads the result once the file is gone, so the file goes only after the log line.
          try? FileManager.default.removeItem(atPath: path)
        }
      }
    }

    /// The command without the text that it types, unless the field is there and isn't a password field.
    private static func logged(_ line: String) -> String {
      guard let bar = line.firstIndex(of: "|"), let space = line.firstIndex(of: " "), space < bar,
        ["fill", "submit"].contains(line[..<space])
      else { return line }
      let field = field(String(line[line.index(after: space)..<bar]))
      return field == nil || field is NSSecureTextField ? "\(line[...bar])(hidden)" : line
    }

    private static func run(_ line: String, _ model: BoardModel) -> String {
      let words = line.split(separator: " ", maxSplits: 1).map(String.init)
      let rest = words.count > 1 ? words[1] : ""
      switch words.first {
      case "click":
        let (target, offset): (TerminalView?, CGFloat) = rest == "close" ? (shellPane(), 6) : (panes().first, 25)
        guard let window, let pane = target else { return "no pane" }
        guard let point = labelPoint(of: pane, offset: offset) else { return "no label" }
        guard TerminalSelfTest.click(at: point, in: window) else { return "no event" }
        return "clicked at \(Int(point.x)),\(Int(point.y))"
      case "show-terminal":
        model.showingTerminal = true
        return "shown"
      case "menu":
        let names = rest.split(separator: " ", maxSplits: 1).map(String.init)
        guard names.count == 2, let menu = refreshedMenu(names[0]) else { return "no menu" }
        return run(names[1], in: menu)
      case "titles":
        guard let menu = refreshedMenu(rest) else { return "no menu" }
        return titles(of: menu)
      case "menu-states":
        guard let menu = refreshedMenu(rest) else { return "no menu" }
        return states(of: menu)
      case "select":
        model.selection = rest
        return "selected"
      case "type":
        guard let pane = shellPane() else { return "no shell pane" }
        for char in rest.map(String.init) {
          TerminalSelfTest.key(pane, char, code: TerminalSelfTest.code(for: char))
        }
        TerminalSelfTest.key(pane, "\r", code: 36)
        return "typed"
      case "ctrl-d":
        guard let pane = shellPane() else { return "no shell pane" }
        TerminalSelfTest.key(pane, "\u{04}", "d", code: TerminalSelfTest.code(for: "d"), mods: .control)
        return "typed"
      case "panes":
        return "\(panes().count)"
      case "cmd-w":
        guard let window, let event = keyDown("w", flags: .command, in: window) else { return "no window" }
        let handled = NSApp.mainMenu?.performKeyEquivalent(with: event) == true
        let owner = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first {
          $0.keyEquivalent == "w" && $0.keyEquivalentModifierMask == .command
        }
        return "handled \(handled) by \(owner?.title ?? "no item")"
      case "nav-keys":
        guard let window else { return "no window" }
        return navKeys.map { menuItem(running: $0.binding, in: window) }.joined(separator: "; ")
      case "menu-shortcuts":
        let found = menuShortcutMismatches(model)
        return found.isEmpty ? "none" : found.joined(separator: "; ")
      case "question":
        let target = rest == "sheet" ? window?.attachedSheet : window
        guard let target else { return "no window" }
        return post(keyDown("?", ignoringModifiers: "/", in: target))
      case "page-down":
        guard let target = sheet ?? window else { return "no window" }
        let key = String(UnicodeScalar(NSPageDownFunctionKey)!)
        return post(NSEvent.key(.keyDown, key, code: 121, flags: .function, in: target))
      case "escape":
        guard let window else { return "no window" }
        return post(NSEvent.key(.keyDown, "\u{1B}", code: TerminalWake.escapeCode, in: window))
      case "focus":
        guard let responder = window?.firstResponder else { return "none" }
        return responder is TerminalView ? "terminal" : "\(type(of: responder))"
      case "side-panel":
        guard let id = model.selection ?? model.currentInboxItem else { return "no session" }
        if rest == "open" {
          model.replyPanel = nil
          model.openSidePanel = id
        }
        if model.replyPanel == id { return "reply" }
        return model.openSidePanel == id ? "open" : "closed"
      case "overlay":
        guard let request = model.shortcutsOverlay else { return "hidden" }
        return "shown " + request.areas.map { "\($0)" }.joined(separator: ",")
      case "settings-key":
        guard let window else { return "no window" }
        return menuItem(running: KeyboardShortcut(","), in: window)
      case "settings":
        return model.settingsShown ? "shown \(model.settingsTab.rawValue)" : "hidden"
      case "close-settings":
        guard let settings = settingsWindow else { return "no window" }
        // `performClose` does nothing while a sheet is open, as the window's red button then does.
        if rest == "force" { settings.close() } else { settings.performClose(nil) }
        return "closed"
      case "pr-updates":
        let text = PRUpdatesRow.text(model.prSources, now: nowMs())
        return [text.title, text.detail].compactMap { $0 }.joined(separator: " | ")
      case "open-settings":
        guard let tab = SettingsTab(rawValue: rest) else { return "no tab \(rest)" }
        model.openSettings(tab)
        return "opened"
      case "mouse":
        guard let window else { return "no window" }
        return post(Int(rest).flatMap { otherMouseDown($0, in: window) })
      case "where":
        return "\(model.location.place)"
      case "click-row":
        return click(anchor: rest, throughWindow: true)
      case "extend-row":
        return selectRow(rest, extending: true)
      case "select-row":
        return selectRow(rest, extending: false)
      case "detail":
        return model.showsMultiSelectionPane
          ? DoneRemovalText.selected(model.multiSelected.count) : "\(model.location.place)"
      case "click-delete-selected":
        return click(anchor: "delete-selected", throughWindow: false)
      case "sheet":
        switch model.doneRemoval {
        case nil: return "none"
        case .checking: return "checking"
        case .confirming(let plan, _): return "confirming \(plan.remove.count)"
        }
      case "snapshot":
        Snapshot.write(to: rest)
        return "wrote"
      case "snapshot-settings":
        return Snapshot.write(to: rest, window: settingsWindow) ? "wrote" : "no window"
      case "board-click":
        let args = rest.split(separator: " ").map(String.init)
        guard let id = args.first, let card = boardCard(id) else { return "no card" }
        let flags: NSEvent.ModifierFlags = args.contains("cmd") ? .command : args.contains("shift") ? .shift : []
        let point = NSPoint(x: card.minX + clickInset, y: card.maxY - clickInset)
        let count = args.dropFirst().compactMap { Int($0) }.first ?? 1
        return press(at: point, count: count, flags: flags)
      case "board-click-empty":
        guard let card = boardCard(rest) else { return "no card" }
        return press(at: NSPoint(x: card.midX, y: card.minY - 4))
      case "board-drag":
        dragControl?.isHidden = true
        let args = rest.split(separator: " ").map(String.init)
        // Scrolling the second card into view can move the first, so both frames are read after both scrolls.
        guard args.count >= 2, boardCard(args[1]) != nil, let from = boardCard(args[0]),
          let to = boardCard(args[1], scroll: false)
        else { return "no card" }
        // Without `card`, the drag starts in the gap on the side of the first card that faces the second, so it
        // crosses both.
        let gap = to.midY < from.midY ? from.maxY + 4 : from.minY - 4
        let start = NSPoint(x: from.midX, y: args.contains("card") ? from.midY : gap)
        return drag(from: start, to: NSPoint(x: to.midX, y: to.midY), flags: args.contains("cmd") ? .command : [])
      case "drag-control":
        // The control goes in the window's frame view, above every other view, so the drag hits it.
        guard let frameView = window?.contentView?.superview else { return "no window" }
        let control = NSHostingView(rootView: Text(verbatim: "drag control").padding(20).draggable("drag control"))
        control.frame = NSRect(x: frameView.bounds.midX - 80, y: frameView.bounds.midY - 30, width: 160, height: 60)
        frameView.addSubview(control, positioned: .above, relativeTo: nil)
        dragControl = control
        frameView.layoutSubtreeIfNeeded()
        let start = control.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), to: nil)
        return drag(from: start, to: NSPoint(x: start.x + 100, y: start.y + 100), flags: [])
      case "drags":
        return "\(DragWatch.sessions)"
      case "width":
        return setWidth(rest)
      case "anchors", "anchors-shown":
        let args = rest.split(separator: " ").map(String.init)
        guard let prefix = args.first else { return "no prefix" }
        return anchors(prefix: prefix, container: args.count > 1 ? args[1] : nil, scrolls: words[0] == "anchors")
      case "click-anchor":
        return click(anchor: rest, throughWindow: false)
      case "press-anchor":
        return click(anchor: rest, throughWindow: true, firstMouse: true)
      case "action-press":
        return pressAction(rest)
      case "fill", "submit":
        let parts = rest.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return "\(words[0]) needs <placeholder>|<text>" }
        return fill(placeholder: parts[0], with: parts[1], submit: words[0] == "submit")
      case "board-selection":
        let ids = model.multiSelection.sorted()
        return ids.isEmpty ? "none" : ids.joined(separator: ",")
      case "actions":
        return actionReport(shownActions().map { ($0.action, $0.isVisible) })
      case "stack":
        guard let id = model.selection, let stack = model.summary(id)?.stack else { return "none" }
        return StackChip.text(for: stack) + " | "
          + stack.entries.reversed().map { "\($0.number)" }.joined(separator: ",")
      case "frame":
        return frame(of: rest)
      case "rect":
        guard let anchor = windowAnchor(rest) else { return "none" }
        let rect = anchor.convert(anchor.bounds, to: nil)
        return [rect.minX, rect.minY, rect.maxX, rect.maxY].map { "\(Int($0.rounded()))" }.joined(separator: " ")
      case "list-cut":
        let args = rest.split(separator: " ").map(String.init)
        guard args.count == 2 else { return "list-cut needs <prefix> <container>" }
        guard let list = roots.lazy.compactMap({ ClickAnchorView.find(args[1], in: $0) }).first,
          let content = list.window?.contentView
        else { return "no \(args[1])" }
        let rects = ([list] + ClickAnchorView.all(prefix: args[0], in: content)).map { $0.convert($0.bounds, to: nil) }
        return listCut(Array(rects.dropFirst()), by: rects[0])
      case "window-drag":
        return WindowDragView.lastPress ?? "none"
      case "title-click":
        let args = rest.split(separator: " ").map(String.init)
        guard let name = args.first, let anchor = windowAnchor(name) else { return "no anchor" }
        let rect = anchor.convert(anchor.bounds, to: nil)
        WindowDragView.lastPress = nil
        // macOS acts on a press in the top 32 points of the window itself and sends the view nothing.
        return press(at: NSPoint(x: rect.midX, y: rect.minY + 4), count: args.dropFirst().first.flatMap(Int.init) ?? 1)
      case "zoomed":
        return "\(window?.isZoomed ?? false)"
      case "full-screen":
        if rest == "toggle" { window?.toggleFullScreen(nil) }
        return window?.styleMask.contains(.fullScreen) == true ? "on" : "off"
      case "key":
        guard let window else { return "no window" }
        return post(keyDown(rest, in: window))
      case "rail":
        let shown = anchorNames(prefix: "rail-shown-").map { String($0.dropFirst("rail-shown-".count)) }
        return shown.isEmpty ? "none" : shown.joined(separator: ",")
      case "list-scroll":
        return listScroll(rest)
      case "context-menu":
        let path = rest.split(separator: "|").map(String.init)
        guard path.count >= 2 else { return "context-menu needs <anchor>|<item>[|<item>…]" }
        return runContextMenuItem(anchor: path[0], path: Array(path.dropFirst()))
      case "sheet-text":
        guard let sheet = sheet?.contentView else { return "no sheet" }
        // The script reads one log line per command. A password field's text stays out of it.
        let texts = sheet.descendants(NSTextField.self).filter { !($0 is NSSecureTextField) }.map {
          $0.stringValue.replacingOccurrences(of: "\n", with: " ")
        }
        .filter { !$0.isEmpty }
        return titleList(texts + sheet.descendants(NSButton.self).map(\.title))
      case "sheet-window":
        guard let sheet else { return "none" }
        return sheet.sheetParent === window ? "main" : sheet.sheetParent === settingsWindow ? "settings" : "other"
      case "press-sheet-button":
        return pressSheetButton(rest)
      case "banner":
        return model.actionError.map { $0.replacingOccurrences(of: "\n", with: " ") } ?? "none"
      default:
        return "unknown command"
      }
    }

    /// The actions of the items that macOS adds to the Edit menu. Their keys use the Globe key, which a
    /// `KeyboardShortcut` can't name.
    private static let systemActions: Set<Selector> = [
      Selector(("startDictation:")), #selector(NSApplication.orderFrontCharacterPalette(_:)),
    ]

    private static let modifierPairs: [(NSEvent.ModifierFlags, EventModifiers)] = [
      (.command, .command), (.option, .option), (.shift, .shift), (.control, .control),
    ]

    private static func menuShortcutMismatches(_ model: BoardModel) -> [String] {
      let menus = (NSApp.mainMenu?.items ?? []).compactMap { $0.submenu.map { refreshedMenu($0.title) ?? $0 } }
      let items = menus.flatMap(\.items).compactMap { item -> MenuKey? in
        guard let key = item.keyEquivalent.first, !(item.action.map(systemActions.contains) ?? false) else {
          return nil
        }
        let mask = item.keyEquivalentModifierMask
        let modifiers = EventModifiers(Self.modifierPairs.filter { mask.contains($0.0) }.map(\.1))
        return MenuKey(title: item.title, press: AppShortcut.Press(key, modifiers))
      }
      return menuShortcutMismatches(items, in: model.tabs)
    }

    /// A menu item that has a key.
    struct MenuKey {
      var title: String
      var press: AppShortcut.Press
    }

    /// How the keys of the menu `items` differ from the shortcuts of the app that offers `tabs`.
    static func menuShortcutMismatches(_ items: [MenuKey], in tabs: [TabDescriptor]) -> [String] {
      let entries = AppShortcut.available(in: tabs).filter { $0.kind == .menu || $0.kind == .menuAlternate }
      var found: [String] = []
      var carried: Set<AppShortcut> = []
      for item in items {
        let press = item.press
        let keys = AppShortcut.glyphs(KeyboardShortcut(KeyEquivalent(press.key), modifiers: press.modifiers))
        let named = AppShortcut.entries(menuTitle: item.title, in: tabs)
        if let entry = named.first(where: { AppShortcut.Press($0.keys[0]) == press }) {
          carried.insert(entry)
        } else if AppShortcut.systemPresses.contains(press) {
          // macOS adds the item. An entry of the same title still needs an item with its own key.
          continue
        } else if let entry = named.first {
          carried.insert(entry)
          found.append("wrong \(item.title) \(keys) want \(AppShortcut.glyphs(entry.keys[0]))")
        } else {
          found.append("unlisted \(item.title) \(keys)")
        }
      }
      return found + entries.filter { !carried.contains($0) }.map { "missing \($0)" }
    }

    /// The menu bar's menu with `title`. SwiftUI sets the items' titles when the menu opens. This function asks for
    /// them first.
    private static func refreshedMenu(_ title: String) -> NSMenu? {
      NSApp.mainMenu?.item(withTitle: title)?.submenu.map(refreshed)
    }

    @discardableResult private static func refreshed(_ menu: NSMenu) -> NSMenu {
      menu.delegate?.menuNeedsUpdate?(menu)
      menu.update()
      return menu
    }

    /// Runs the item at `path` in the context menu of the view whose `clickAnchor` is `name`. Each title but the
    /// last names a submenu. The menu comes from `menu(for:)` of the view that a right-click there hits, or of its
    /// nearest ancestor that has one. A right-click itself would start menu tracking, which blocks the timer that
    /// reads the commands.
    private static func runContextMenuItem(anchor name: String, path: [String]) -> String {
      let (window, point, hit): (NSWindow, NSPoint, NSView)
      do { (window, point, hit) = try target(anchor: name, tableHit: true) } catch { return error.reason }
      guard let event = NSEvent.mouse(.rightMouseDown, at: point, in: window) else { return "no event" }
      guard var menu = sequence(first: hit, next: \.superview).lazy.compactMap({ $0.menu(for: event) }).first
      else { return "no context menu on \(type(of: hit))" }
      for title in path.dropLast() {
        refreshed(menu)
        guard let item = menu.item(withTitle: title) else { return "no \(title) in \(states(of: menu))" }
        guard let submenu = item.submenu else { return "\(title) has no submenu" }
        menu = submenu
      }
      // The item can move the rows. AppKit on macOS 26 crashes when it draws a highlight whose row moved. A table can add
      // the highlight after this call, so the removal runs again.
      let frameView = window.contentView.map { $0.superview ?? $0 }
      frameView.map(removeMenuHighlights)
      defer { DispatchQueue.main.async { frameView.map(removeMenuHighlights) } }
      return run(path[path.count - 1], in: refreshed(menu))
    }

    /// Runs the item titled `title` in `menu` when the item is enabled.
    private static func run(_ title: String, in menu: NSMenu) -> String {
      let index = menu.indexOfItem(withTitle: title)
      guard index >= 0 else { return "no \(title) in \(states(of: menu))" }
      guard menu.items[index].isEnabled else { return "disabled" }
      menu.performActionForItem(at: index)
      return "ran"
    }

    /// The titles of the menu's items without its separators, such as `|Open|Close|`.
    private static func titles(of menu: NSMenu) -> String {
      titleList(menu.items.filter { !$0.isSeparatorItem }.map(\.title))
    }

    /// The menu's titles, with `(disabled)` after each item that the user can't choose. `titles` answers the
    /// plain titles, for a check of which items a menu holds.
    private static func states(of menu: NSMenu) -> String {
      titleList(menu.items.filter { !$0.isSeparatorItem }.map { $0.isEnabled ? $0.title : "\($0.title) (disabled)" })
    }

    private static func titleList(_ titles: [String]) -> String { "|" + titles.joined(separator: "|") + "|" }

    /// Clicks the button titled `title` in the open sheet, such as a confirmation dialog.
    private static func pressSheetButton(_ title: String) -> String {
      guard let sheet = sheet?.contentView else { return "no sheet" }
      let buttons = sheet.descendants(NSButton.self)
      guard let button = buttons.first(where: { $0.title == title }) else {
        return "no \(title) in \(titleList(buttons.map(\.title)))"
      }
      button.performClick(nil)
      return "pressed"
    }

    /// The frame of the session's Board card in window coordinates, after the Board scrolls the card and 24 pt
    /// around it into view. The commands click and drag in the space just outside the card.
    private static func boardCard(_ id: String, scroll: Bool = true) -> NSRect? {
      guard let root = window?.contentView, let anchor = ClickAnchorView.find("board-card-\(id)", in: root) else {
        return nil
      }
      if scroll { anchor.scrollToVisible(anchor.bounds.insetBy(dx: 0, dy: -24)) }
      root.layoutSubtreeIfNeeded()
      return anchor.convert(anchor.bounds, to: nil)
    }

    /// The view that the window hits at `point`.
    private static func hitView(at point: NSPoint, in window: NSWindow? = nil) -> NSView? {
      guard let root = (window ?? self.window)?.contentView else { return nil }
      return (root.superview ?? root).hitTest(point)
    }

    /// Makes the views of `view`'s class take a first click, for the rest of the process. A hidden launch never
    /// makes its window key, and a window that is not key drops a first click on a view that does not take one.
    /// SwiftUI takes a first click on a Button but not on a gesture, such as the one on empty Board space.
    private static func acceptFirstMouse(_ view: NSView) {
      let block: @convention(block) (NSView, NSEvent?) -> Bool = { _, _ in true }
      class_replaceMethod(
        type(of: view), #selector(NSView.acceptsFirstMouse(for:)), imp_implementationWithBlock(block), "c@:@")
    }

    /// Clicks `count` times at `point` through the window. `TerminalSelfTest.click` queues each mouse-up and sends
    /// the mouse-down at once. Each later click therefore waits, for up to half a second, until the queue holds no
    /// mouse-up. If the half second runs out, it writes a line to standard error and sends no more clicks. Without the
    /// wait, the app can see both mouse-downs before the first mouse-up. A double click then acts as a single click.
    /// The run loop handles an event in the same pass that takes it from the queue. A mouse-up that has left the
    /// queue has therefore been handled.
    private static func press(
      at point: NSPoint, in other: NSWindow? = nil, count: Int = 1, flags: NSEvent.ModifierFlags = []
    ) -> String {
      guard let window = other ?? window, let view = hitView(at: point, in: window) else {
        return "nothing at \(Int(point.x)),\(Int(point.y))"
      }
      acceptFirstMouse(view)
      Task { @MainActor in
        for n in 1...max(count, 1) {
          if n > 1 {
            let deadline = ContinuousClock.now + .milliseconds(500)
            while NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: false) != nil
            {
              guard ContinuousClock.now < deadline else {
                FileHandle.standardError.write(
                  Data("press: a mouse-up was still queued, so click \(n) was not sent\n".utf8))
                return
              }
              try? await Task.sleep(for: .milliseconds(10))
            }
          }
          TerminalSelfTest.click(at: point, in: window, count: n, flags: flags)
        }
      }
      return "posted on \(type(of: view))"
    }

    /// Presses at `start`, drags to `end` in ten steps, and lets go, through the window.
    private static func drag(from start: NSPoint, to end: NSPoint, flags: NSEvent.ModifierFlags) -> String {
      guard let view = hitView(at: start) else { return "nothing at \(Int(start.x)),\(Int(start.y))" }
      acceptFirstMouse(view)
      DragWatch.watch(view)
      Task { @MainActor in
        guard let window, let down = NSEvent.mouse(.leftMouseDown, at: start, flags: flags, in: window) else { return }
        window.sendEvent(down)
        for step in 1...10 {
          try? await Task.sleep(for: .milliseconds(30))
          let t = CGFloat(step) / 10
          let point = NSPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
          if let moved = NSEvent.mouse(.leftMouseDragged, at: point, flags: flags, in: window) {
            window.sendEvent(moved)
          }
        }
        try? await Task.sleep(for: .milliseconds(30))
        if let up = NSEvent.mouse(.leftMouseUp, at: end, flags: flags, in: window) { window.sendEvent(up) }
      }
      return "posted on \(type(of: view))"
    }

    /// How far into its leading edge `click(anchor:)` clicks a view: past a row's padding, onto a button's icon.
    private static let clickInset: CGFloat = 12

    private struct Miss: Error { let reason: String }

    /// The point `clickInset` pt into the leading edge of the view whose `clickAnchor` is `name`, at its vertical
    /// middle, with its window and the view that the window hits there. It throws when no view takes a click there.
    /// With `tableHit`, a hit on the table that holds the anchor's row counts, because the table answers a right-click
    /// with the row's context menu.
    private static func target(anchor name: String, tableHit: Bool = false) throws(Miss) -> (NSWindow, NSPoint, NSView)
    {
      guard let main = window?.contentView else { throw Miss(reason: "no window") }
      guard
        let anchor = roots.lazy.compactMap({ ClickAnchorView.find(name, in: $0) }).first
          ?? scrollIntoView(name, in: main),
        let window = anchor.window, let root = window.contentView
      else { throw Miss(reason: "no \(name)") }
      // A row near the edge of the list can be built but partly hidden under another view.
      anchor.scrollToVisible(anchor.bounds)
      root.layoutSubtreeIfNeeded()
      let frame = anchor.convert(anchor.bounds, to: nil)
      let point = NSPoint(x: frame.minX + clickInset, y: frame.midY)
      let frameView = root.superview ?? root
      removeMenuHighlights(in: frameView)
      guard let hit = frameView.hitTest(point) else {
        throw Miss(
          reason:
            "nothing at \(name) (\(Int(point.x)),\(Int(point.y)) in a window of \(size(frameView.frame)), content "
            + "\(size(root.frame)) at \(Int(root.frame.minX)),\(Int(root.frame.minY)))")
      }
      if let row = anchor.ancestor(NSTableRowView.self), !hit.isDescendant(of: row),
        !(tableHit && hit === anchor.ancestor(NSTableView.self))
      {
        throw Miss(reason: "\(type(of: hit)) covers \(name)")
      }
      return (window, point, hit)
    }

    /// Removes the highlight views that a table adds over the row of a context menu. The `context-menu` command takes
    /// the menu from `menu(for:)` and never shows it, so AppKit never runs the close that removes the highlight. On
    /// macOS 26 the highlight stays in the table. Once the rows change, it can lie over another row, and the window's hit
    /// test returns the highlight instead of that row. The removal runs before each hit test, so it also removes a
    /// highlight that the table adds after the command returns.
    private static func removeMenuHighlights(in view: NSView) {
      while let highlight = view.firstDescendant(NSView.self, where: { "\(type(of: $0))" == "NSMenuHighlightView" }) {
        highlight.removeFromSuperview()
      }
    }

    /// Clicks `clickInset` pt into the leading edge of the view whose `clickAnchor` is `name`, at its vertical
    /// middle, and reports the type of the view that the window hits there. Without `throughWindow`, the mouse-down
    /// goes to that view. A window that is not key drops a first click on a button, and a hidden launch never makes
    /// its window key. A row of a list needs the window, because the window's handling of the mouse-down selects the row.
    /// With `firstMouse`, the hit view's class takes a first click. On macOS 26 a bordered Button in a scroll view or a
    /// sheet is not an AppKit button, so a mouse-down sent to the hit view does nothing. The click needs the window.
    static func click(anchor name: String, throughWindow: Bool, firstMouse: Bool = false) -> String {
      let (window, point, hit): (NSWindow, NSPoint, NSView)
      do { (window, point, hit) = try target(anchor: name) } catch { return error.reason }
      if firstMouse { acceptFirstMouse(hit) }
      guard TerminalSelfTest.click(at: point, in: window, on: throughWindow ? nil : hit) else {
        return "no event"
      }
      return "clicked at \(Int(point.x)),\(Int(point.y)) on \(type(of: hit))"
    }

    /// Types `text` into the text field whose placeholder is `placeholder`, in any of the app's windows, as an input
    /// method inserts it. With `submit`, it then presses Return in the field.
    static func fill(placeholder: String, with text: String, submit: Bool) -> String {
      guard let field = field(placeholder) else { return "no field \(placeholder)" }
      guard field.window?.makeFirstResponder(field) == true, let editor = field.currentEditor() as? NSTextView else {
        return "no focus"
      }
      editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
      guard submit else { return "filled" }
      // The field editor ends editing on a new line, and the field then runs its SwiftUI onSubmit.
      editor.insertNewline(nil)
      return "submitted"
    }

    private static func field(_ placeholder: String) -> NSTextField? {
      roots.lazy.compactMap { TerminalSelfTest.textField(placeholder: placeholder, in: $0) }.first
    }

    /// Chooses `title` in the pop-up button that offers it, in any of the app's windows, as a click on its menu item
    /// does.
    static func pick(_ title: String) -> String {
      let offers = { (popup: NSPopUpButton) in refreshed(popup.menu ?? NSMenu()).indexOfItem(withTitle: title) >= 0 }
      guard let menu = roots.lazy.compactMap({ $0.firstDescendant(NSPopUpButton.self, where: offers)?.menu }).first
      else { return "no pop-up button offers \(title)" }
      return run(title, in: menu)
    }

    /// Scrolls the list that the window shows to `arg` points from its top, or only reads the place when `arg` is empty.
    private static func listScroll(_ arg: String) -> String {
      guard let root = window?.contentView, let anchor = ClickAnchorView.find("shown-list", in: root) else {
        return "no list"
      }
      let box = anchor.convert(anchor.bounds, to: nil)
      // The hidden lists lie in the same place. Their anchors have no names.
      let list = root.descendants(NSScrollView.self).first {
        box.contains(middle(of: $0)) && $0.firstDescendant(ClickAnchorView.self) { !$0.name.isEmpty } != nil
      }
      guard let list else { return "no scroll view" }
      if let y = Double(arg) {
        let clip = list.contentView
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: NSPoint(x: 0, y: y), size: clip.bounds.size)).origin)
        list.reflectScrolledClipView(list.contentView)
      }
      return "\(Int(list.contentView.bounds.minY.rounded()))"
    }

    static func setWidth(_ arg: String) -> String {
      guard let window else { return "no window" }
      if arg == "restore" {
        guard let saved = savedFrame else { return "restored" }
        // Setting the name saves the frame at once. The frame has to go back first.
        window.setFrame(saved.frame, display: true)
        window.setFrameAutosaveName(saved.name)
        savedFrame = nil
        return "restored"
      }
      if arg == "reached" {
        let size = window.contentView?.frame.size ?? .zero
        guard let asked, Int(size.width) != Int(asked.width) || Int(size.height) != Int(asked.height ?? size.height)
        else { return "reached \(Int(size.width))x\(Int(size.height))" }
        let height = asked.height.map { "\(Int($0))" } ?? "its height"
        return "\(Int(size.width))x\(Int(size.height)) where it asked for \(Int(asked.width))x\(height)"
      }
      let size = arg.split(separator: "x", omittingEmptySubsequences: false).map(String.init)
      guard let first = size.first, let width = first == "min" ? Double(ContentView.windowMinWidth) : Double(first),
        width > 0
      else { return "no width" }
      if savedFrame == nil {
        savedFrame = (window.frame, window.frameAutosaveName)
        // AppKit saves the main window's frame on every change. A killed app would keep the test's width.
        window.setFrameAutosaveName("")
      }
      let current = window.contentView?.frame.height ?? window.frame.height
      let height: Double?
      switch size.dropFirst().first {
      // The content view lies under the title bar, and the app's lowest height counts from the title bar down.
      case "min":
        height = Double(ContentView.windowMinHeight + current - window.contentLayoutRect.height)
      case let text?:
        guard let points = Double(text), points.isFinite else { return "no height" }
        height = points
      case nil: height = nil
      }
      Self.asked = (width, height)
      window.setContentSize(NSSize(width: width, height: height ?? current))
      window.contentView?.layoutSubtreeIfNeeded()
      return "width \(Int(window.contentView?.frame.width ?? 0))"
    }

    /// The anchors whose names start with `prefix`, each with whether it lies inside the window and `container`. They
    /// go by name, or with `drawnOrder` from the top of the window down. Each anchor scrolls into view before it is
    /// read. Without `scrolls`, nothing scrolls, and an anchor that a scroll view cuts is out, so the answer is one
    /// scroll position's. An anchor under another view, such as the side panel over the content, still counts as in.
    static func anchors(prefix: String, container: String?, drawnOrder: Bool = false, scrolls: Bool = true) -> String {
      var found: [(text: String, anchor: ClickAnchorView)] = []
      for root in roots {
        // The frame view is the window's whole area. A content view can be larger than it, and a click outside it
        // hits nothing.
        let frameView = root.superview ?? root
        let bounds = root.convert(root.bounds, to: nil).intersection(frameView.convert(frameView.bounds, to: nil))
        let box = container.flatMap { ClickAnchorView.find($0, in: root) }
        for anchor in ClickAnchorView.all(prefix: prefix, in: root) {
          if scrolls {
            anchor.scrollToVisible(anchor.bounds)
            root.layoutSubtreeIfNeeded()
          }
          let frame = anchor.convert(anchor.bounds, to: nil)
          // A container that the window doesn't hold puts every anchor out.
          let inside =
            (container == nil || box != nil)
            && (scrolls || anchor.visibleRect.insetBy(dx: -1, dy: -1).contains(anchor.bounds))
            && anchorIsInside(frame, window: bounds, container: box.map { $0.convert($0.bounds, to: nil) })
          found.append(("\(anchor.name):\(inside ? "in" : "out")", anchor))
        }
      }
      // The loop scrolls, so each anchor's place is read after it.
      let top = { (anchor: ClickAnchorView) in anchor.convert(anchor.bounds, to: nil).maxY }
      let ordered = drawnOrder ? found.sorted { top($0.anchor) > top($1.anchor) } : found.sorted { $0.text < $1.text }
      return found.isEmpty ? "none" : ordered.map(\.text).joined(separator: ",")
    }

    static func anchorNames(prefix: String) -> [String] {
      roots.flatMap { ClickAnchorView.all(prefix: prefix, in: $0) }.map(\.name)
    }

    /// The width and height of the anchor.
    static func frame(of anchor: String) -> String { windowAnchor(anchor).map { size($0.bounds) } ?? "none" }

    typealias ShownAction = (action: ActionAnchor, anchor: ClickAnchorView, isVisible: Bool)

    private static func shownActions() -> [ShownAction] { roots.flatMap { actions(in: $0) } }

    /// The actions under `root` from the top down, and from left to right in a row. An action that a hidden view holds is
    /// not listed. An action is not visible while a scroll view or the window cuts it off.
    static func actions(in root: NSView) -> [ShownAction] {
      let frames = ClickAnchorView.all(prefix: "", in: root).filter { !$0.isHiddenOrHasHiddenAncestor }
        .compactMap { anchor in
          ActionAnchor(rawValue: anchor.name).map { (action: $0, anchor: anchor, frame: frame(of: anchor, in: root)) }
        }
      // Two controls of one row can differ in height.
      let ordered = frames.sorted {
        abs($0.frame.midY - $1.frame.midY) > 8 ? $0.frame.midY > $1.frame.midY : $0.frame.minX < $1.frame.minX
      }
      return ordered.map { found in
        let shown = found.anchor.visibleRect.insetBy(dx: -1, dy: -1).contains(found.anchor.bounds)
        return (found.action, found.anchor, shown && anchorIsInside(found.frame, window: root.bounds, container: nil))
      }
    }

    /// The anchor's frame in `root`, with y up.
    private static func frame(of anchor: NSView, in root: NSView) -> NSRect {
      Snapshot.unflipped(anchor.convert(anchor.bounds, to: root), in: root)
    }

    static func actionReport(_ actions: [(action: ActionAnchor, isVisible: Bool)]) -> String {
      guard !actions.isEmpty else { return "none" }
      return actions.map { "\($0.action.rawValue):\($0.isVisible ? "in" : "out")" }.joined(separator: ",")
    }

    /// Clicks the middle of the action's control through its window.
    static func pressAction(_ name: String) -> String {
      guard let action = ActionAnchor(rawValue: name) else { return "no action has the name \(name)" }
      let copies = shownActions().filter { $0.action == action }
      guard !copies.isEmpty else { return "no \(name)" }
      guard let shown = copies.first(where: \.isVisible) else { return "\(name) is cut off" }
      guard let window = shown.anchor.window else { return "the view of \(name) is not in a window" }
      let result = press(at: middle(of: shown.anchor), in: window)
      return result.hasPrefix("posted on ") ? "pressed \(name)" : result
    }

    /// How many rows the list shows, how many its lower edge cuts, and how many are below it, give or take 1 pt for
    /// rounding. The rects are in a window's coordinates, whose y grows upward.
    static func listCut(_ rows: [NSRect], by list: NSRect) -> String {
      let below = rows.count { $0.maxY <= list.minY + 1 }
      let cut = rows.count { $0.minY < list.minY - 1 } - below
      let shown = rows.count { $0.minY < list.maxY - 1 } - below - cut
      return "\(shown) shown, \(cut) cut, \(below) below"
    }

    /// The view's middle in the window's coordinates.
    static func middle(of view: NSView) -> NSPoint {
      view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }

    private static func windowAnchor(_ name: String) -> ClickAnchorView? {
      guard let root = window?.contentView else { return nil }
      return ClickAnchorView.find(name, in: root.superview ?? root)
    }

    private static func size(_ rect: NSRect) -> String { "\(Int(rect.width))x\(Int(rect.height))" }

    /// Whether `frame` lies inside the window's content and inside the container, give or take 1 pt for rounding.
    static func anchorIsInside(_ frame: NSRect, window: NSRect, container: NSRect?) -> Bool {
      [window, container].compactMap { $0 }.allSatisfy { $0.insetBy(dx: -1, dy: -1).contains(frame) }
    }

    /// Selects the table row that holds the anchor named `name`, or with `extending` adds it to that table's
    /// selection. A posted ⌘-click replaces a List's selection on macOS 26 instead of extending it, and a posted click
    /// in the hidden test window does not change the selection, so the step uses the table's own selection call. The
    /// table reports the change to SwiftUI the way it reports a click.
    private static func selectRow(_ name: String, extending: Bool) -> String {
      guard
        let anchor = roots.lazy.compactMap({ ClickAnchorView.find(name, in: $0) ?? scrollIntoView(name, in: $0) }).first
      else {
        return "no \(name)"
      }
      guard let table = anchor.ancestor(NSTableView.self) else { return "\(name) is not in a table" }
      let row = table.row(for: anchor)
      guard row >= 0 else { return "\(name) has no row" }
      table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: extending)
      return "selected row \(row)"
    }

    /// The anchor named `name` in a row of a table under `view`, after that table scrolls the row into view. A
    /// SwiftUI List builds views only for the rows near its visible area.
    private static func scrollIntoView(_ name: String, in view: NSView) -> ClickAnchorView? {
      for table in view.descendants(NSTableView.self) {
        for row in 0..<table.numberOfRows {
          table.scrollRowToVisible(row)
          table.layoutSubtreeIfNeeded()
          if let rowView = table.rowView(atRow: row, makeIfNecessary: true),
            let anchor = ClickAnchorView.find(name, in: rowView)
          {
            return anchor
          }
        }
      }
      return nil
    }

    private static func post(_ event: NSEvent?) -> String {
      guard let event else { return "no event" }
      NSApp.postEvent(event, atStart: false)
      return "posted"
    }

    /// A key press of `char` in `window`, with ⇧ added when a US keyboard types `char` with ⇧.
    private static func keyDown(
      _ char: String, ignoringModifiers: String? = nil, flags: NSEvent.ModifierFlags = [], in window: NSWindow
    ) -> NSEvent? {
      let (code, shift) = TerminalSelfTest.keystroke(for: char)
      return NSEvent.key(
        .keyDown, char, ignoringModifiers: ignoringModifiers, code: code, flags: shift ? flags.union(.shift) : flags,
        in: window)
    }

    /// Reports the menu item that `shortcut` runs. When none runs, it reports the item that owns the key and
    /// whether that item is enabled. The event has ⇧ when the character is a shifted one, such as "}", because
    /// a keyboard sends ⇧⌘] that way.
    private static func menuItem(running shortcut: KeyboardShortcut, in window: NSWindow) -> String {
      let char = String(shortcut.key.character)
      guard let event = keyDown(char, flags: .command, in: window) else { return "\(char) no event" }
      var ran: String?
      let observer = NotificationCenter.default.addObserver(
        forName: NSMenu.didSendActionNotification, object: nil, queue: nil
      ) {
        ran = ($0.userInfo?["MenuItem"] as? NSMenuItem)?.title
      }
      defer { NotificationCenter.default.removeObserver(observer) }
      _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
      if let ran { return "\(char) ran \(ran)" }
      let owner = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items).first { $0.keyEquivalent == char }
      return "\(char) ran none" + (owner.map { " (\($0.title) is \($0.isEnabled ? "enabled" : "disabled"))" } ?? "")
    }

    /// A press of the mouse button with number `button` at the window's center, or with no window when `window`
    /// is nil. AppKit's mouse event API sets no button number, so the number goes into the event's Core Graphics copy.
    static func otherMouseDown(_ button: Int, in window: NSWindow? = nil) -> NSEvent? {
      let center = window.map { NSPoint(x: $0.frame.width / 2, y: $0.frame.height / 2) } ?? .zero
      guard
        let event = NSEvent.mouseEvent(
          with: .otherMouseDown, location: center, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
        let cg = event.cgEvent
      else { return nil }
      cg.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
      return NSEvent(cgEvent: cg)
    }

    /// The point `offset` pt into the button on the pane's label. The label is a bar about 18 pt tall above the
    /// pane. Its button follows the label's text. The label starts at the padded view's edge, which is left of
    /// the inset terminal. A terminal outside a padded view gives nil, because its own frame would put the click
    /// beside the button.
    static func labelPoint(of pane: TerminalView, offset: CGFloat) -> NSPoint? {
      guard let column = PaddedTerminalView.containing(pane) else { return nil }
      let frame = column.convert(column.bounds, to: nil)
      let buttonX = frame.minX + SessionView.labelPadding + SessionView.labelWidth + SessionView.labelSpacing
      return NSPoint(x: buttonX + offset, y: frame.maxY + 9)
    }

    static var window: NSWindow? { TerminalSelfTest.window }

    private static var settingsWindow: NSWindow? {
      NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue.contains("Settings") == true }
    }

    /// The sheet on the main window, else the one on the Settings window.
    private static var sheet: NSWindow? { window?.attachedSheet ?? settingsWindow?.attachedSheet }

    /// The content views of the main window and the app's other visible windows, the main window's first. A popover
    /// draws in a window of its own. A closed popover's window stays in `NSApp.windows` with its content, ordered out.
    private static var roots: [NSView] {
      let main = window?.contentView
      let others = NSApp.windows.filter(\.isVisible).compactMap(\.contentView).filter { $0 !== main }
      return [main].compactMap { $0 } + others
    }

    private static func panes() -> [TerminalView] { TerminalSelfTest.panes() }

    /// The right terminal, when the window shows two.
    private static func shellPane() -> TerminalView? {
      let panes = panes()
      return panes.count == 2 ? panes.last : nil
    }

    private static func log(_ text: String) { FileHandle.standardError.write(Data("shelltest: \(text)\n".utf8)) }
  }
#endif

extension View {
  /// Puts a `ClickAnchorView` named `name` behind this view while SB_SHELL_TEST runs, so ShellSelfTest can click
  /// this view at its place in the window. SwiftUI builds no accessibility elements without an assistive app. A
  /// release build has no ShellSelfTest, so it adds nothing.
  @ViewBuilder func clickAnchor(_ name: String) -> some View {
    #if DEBUG
      if ShellSelfTest.folder != nil { background(ClickAnchor(name: name)) } else { self }
    #else
      self
    #endif
  }
}

#if DEBUG
  private struct ClickAnchor: NSViewRepresentable {
    @Environment(\.isShownInWindow) private var isShown
    let name: String

    func makeNSView(context: Context) -> ClickAnchorView { ClickAnchorView() }

    func updateNSView(_ view: ClickAnchorView, context: Context) { view.name = isShown ? name : "" }
  }

  /// An empty view with the frame of the view that it is the background of.
  final class ClickAnchorView: NSView {
    /// Empty while the window hides the list that holds the view.
    var name = ""

    /// The anchored view gets every click.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func all(prefix: String, in view: NSView) -> [ClickAnchorView] {
      let mine = (view as? ClickAnchorView).flatMap { $0.name.hasPrefix(prefix) ? [$0] : nil } ?? []
      return mine + view.subviews.flatMap { all(prefix: prefix, in: $0) }
    }

    static func find(_ name: String, in view: NSView) -> ClickAnchorView? {
      view.firstDescendant(ClickAnchorView.self) { $0.name == name }
    }
  }

  /// Counts the drag sessions that views start. It hooks `beginDraggingSession(with:event:source:)` on the class of a
  /// view and of each of its superviews, because SwiftUI starts the session on a hosting view, which overrides
  /// the method.
  @MainActor
  private enum DragWatch {
    static var sessions = 0
    private static var hooked: Set<ObjectIdentifier> = []

    static func watch(_ view: NSView?) {
      var next = view
      while let view = next {
        hook(type(of: view))
        next = view.superview
      }
    }

    private static func hook(_ cls: AnyClass) {
      guard hooked.insert(ObjectIdentifier(cls)).inserted else { return }
      let selector = #selector(NSView.beginDraggingSession(with:event:source:))
      guard let method = class_getInstanceMethod(cls, selector) else { return }
      typealias Begin =
        @convention(c) (NSView, Selector, [NSDraggingItem], NSEvent, NSDraggingSource) -> NSDraggingSession
      let original = unsafeBitCast(method_getImplementation(method), to: Begin.self)
      let block: @convention(block) (NSView, [NSDraggingItem], NSEvent, NSDraggingSource) -> NSDraggingSession = {
        view, items, event, source in
        MainActor.assumeIsolated { sessions += 1 }
        return original(view, selector, items, event, source)
      }
      class_replaceMethod(cls, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method))
    }
  }
#endif
