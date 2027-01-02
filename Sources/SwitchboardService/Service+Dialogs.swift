import Foundation
import SwitchboardCore

/// What sbd types into Claude Code's dialog for a card whose hook closed.
enum TypedAnswer {
  /// Picks Yes in a permission dialog.
  case yes
  /// Cancels the dialog. A denial's message or a question's answers then go
  /// to the session as a message.
  case escape(then: String?)
}

extension Service {
  /// The screen of the Claude pane of each session that `due` picks and whose claude runs, with the session's last
  /// launch. `seen` is when the read of the snapshot that shows claude running began. Claude can end after it. It picks
  /// on the state queue and captures the screens off it, so the caller must not hold the queue. With `rows`, a second
  /// capture reads the pane with one row per line. `rows` is nil when that capture fails, or when claude doesn't run
  /// after it. The pane's process is a login shell, which can outlive claude.
  func claudeScreens(
    rows: Bool = false, _ due: (Entry) -> Bool
  ) -> [(id: String, launch: Int64?, seen: Int64, screen: String, rows: String?)] {
    typealias Picked = (id: String, pane: String, pid: Int, launch: Int64?, seen: Int64, site: any SessionSite)
    let picked: [Picked] = queue.sync {
      entries.keys.sorted().compactMap { id in
        guard let e = entries[id], due(e), case .running(let pid) = claudeState(id), let seen = snapshotReadAt(id),
          let site = try? site(of: id)
        else { return nil }
        return (id, paneName(id, .claude), pid, e.facts.lastLaunch, seen, site)
      }
    }
    return picked.compactMap { s in
      guard let screen = try? s.site.screen(s.pane) else { return nil }
      guard rows, let pane = try? s.site.screenAndCursor(s.pane), !pane.dead,
        (try? s.site.alive([s.pid]))?.contains(s.pid) == true
      else { return (s.id, s.launch, s.seen, screen, nil) }
      return (s.id, s.launch, s.seen, screen, pane.text)
    }
  }

  /// Records `dialog_closed` for each card whose dialog left Claude Code's
  /// screen, as `DialogWatch` decides. Claude Code keeps the held request
  /// open after Yes or a pick, and closes it on No and Escape, so an open
  /// request marks the event `allowed`. It captures the screens off the state
  /// queue.
  func closeGoneDialogs() {
    let due: [(id: String, pane: String, site: any SessionSite)] = queue.sync {
      entries.keys.sorted().compactMap { id in
        guard let e = entries[id], e.facts.cards.contains(where: DialogWatch.watches),
          supports(.dialogTyping, e.session),
          case .running = claudeState(id)
        else { return nil }
        guard let site = try? site(of: id) else { return nil }
        return (id, paneName(id, .claude), site)
      }
    }
    guard !due.isEmpty else { return }
    let screens = due.map { ($0.id, try? $0.site.screen($0.pane)) }
    queue.sync {
      for case (let id, let screen?) in screens {
        closeGoneDialogs(of: id, screen: screen)
      }
    }
  }

  /// Checks the session's cards against one screen of its Claude pane. It runs on the state queue.
  func closeGoneDialogs(of id: String, screen: String) {
    let awaiting = cardsAwaitingHooks(of: id)
    guard let cards = entries[id]?.facts.cards,
      let left = entries[id]?.dialogs.check(cards, awaitingHooks: awaiting, screen: screen)
    else { return }
    for card in left {
      var data: [String: JSON] = ["card": .number(Double(card))]
      if let request = held[card], !request.hookGone() { data["allowed"] = true }
      record(id, "dialog_closed", .object(data))
    }
  }

  /// Types the answer into the card's dialog. It refuses when the screen
  /// doesn't show the card's dialog, because the keys would answer another.
  func type(_ answer: TypedAnswer, _ card: Card) throws {
    let (pane, dialog) = try shownDialog(card)
    switch answer {
    case .yes: try pick("Yes", card, pane, dialog, ClaudeScreen.isYes, key: "Up")
    case .escape: try site(of: card.session).terminals().press(pane, ["Escape"])
    }
  }

  /// Picks Trust or Exit in the trust card's dialog, then waits up to 3 s for
  /// that dialog to leave. The dialog lists No, exit first, and either item
  /// can have the highlight. Claude can show another startup dialog after
  /// Trust, so only the card's own dialog counts.
  func typeTrust(_ trust: Bool, _ card: Card) throws {
    if trust {
      try typeStartupChoice(card, "Trust", ClaudeScreen.isTrustYes, key: "Down")
    } else {
      try typeStartupChoice(card, "Exit", ClaudeScreen.isTrustNo, key: "Up")
    }
  }

  /// Picks the item that `wanted` matches in a startup dialog's card. With `waits`, it then waits up to 3 s for the
  /// card's dialog to leave. `highlighted` reads the dialog's highlighted item.
  func typeStartupChoice(
    _ card: Card, _ name: String, _ wanted: (String) -> Bool, key: String, waits: Bool = true,
    highlighted: ([String]) -> String? = ClaudeScreen.highlighted
  ) throws {
    let (pane, dialog) = try shownDialog(card)
    try pick(name, card, pane, dialog, wanted, key: key, highlighted: highlighted)
    if waits { try waitForDialogToLeave(card) }
  }

  /// Enables the servers that the card names, or rejects them with Escape, then waits up to 3 s for the dialog to
  /// leave. It never picks "Use this and all future MCP servers in this project".
  func typeServers(_ enable: Bool, _ card: Card) throws {
    guard let servers = card.serversDialog, servers.isComplete else {
      throw APIError("sbd can't read every server in card \(card.id)'s dialog. Answer it in the terminal")
    }
    if enable {
      let one = servers.count == 1
      let item = one ? ClaudeScreen.enableOneItem : ClaudeScreen.enableSelectedItem
      return try typeStartupChoice(card, item, { $0 == item }, key: one ? "Up" : "Down")
    }
    try type(.escape(then: nil), card)
    try waitForDialogToLeave(card)
  }

  private func waitForDialogToLeave(_ card: Card) throws {
    let pane = paneName(card.session, .claude)
    let deadline = Date() + 3
    while cardDialog(card, pane) != nil {
      if Date() >= deadline { throw APIError("card \(card.id)'s dialog still shows. Answer it in the terminal") }
      usleep(100_000)
    }
  }

  /// The card's pane and the lines of its dialog. It throws why when the
  /// screen doesn't show the card's dialog, because keys would answer another.
  func shownDialog(_ card: Card) throws -> (pane: String, dialog: [String]) {
    if let session = entries[card.session]?.session, !supports(.dialogTyping, session) {
      throw APIError("sbd can't type into the dialog of card \(card.id). Answer it in the terminal")
    }
    let pane = paneName(card.session, .claude)
    guard case .running = claudeState(card.session) else {
      return (pane, try ClaudeScreen.typingDialog(card, screen: nil))
    }
    return (pane, try typingDialog(card, pane))
  }

  /// What the terminal shows once sbd pressed Escape in a card's dialog.
  enum ScreenAfterEscape: Equatable {
    case noDialog
    case dialog([String])
    case unreadable
  }

  /// Waits up to 3 s for the card's session to show no dialog in two captures in a row, and returns what the last
  /// capture showed. A redraw can hide a dialog for one capture, as `DialogWatch` describes, so a single capture
  /// without a dialog never ends the wait. This runs on the state queue.
  func screenAfterEscape(_ card: Card) -> ScreenAfterEscape {
    let pane = paneName(card.session, .claude)
    guard let site = try? site(of: card.session) else { return .unreadable }
    let deadline = Date() + 3
    var misses = 0
    while true {
      let screen = try? site.screen(pane)
      let dialog = screen.flatMap(ClaudeScreen.dialog)
      misses = screen != nil && dialog == nil ? misses + 1 : 0
      if misses == 2 { return .noDialog }
      if misses == 0, Date() >= deadline { return dialog.map(ScreenAfterEscape.dialog) ?? .unreadable }
      usleep(100_000)
    }
  }

  /// Moves the highlight with `key` until it rests on the item that `wanted`
  /// matches, then presses Enter. This runs on the state queue, so it gives
  /// up when Claude Code hasn't moved the highlight within 1 s of a press, or
  /// after one press per line of the dialog, and presses no Enter.
  private func pick(
    _ name: String, _ card: Card, _ pane: String, _ dialog: [String], _ wanted: (String) -> Bool, key: String,
    highlighted: ([String]) -> String? = ClaudeScreen.highlighted
  ) throws {
    let terminals = try site(of: card.session).terminals()
    var presses = 0
    var deadline = Date() + 1
    var item = highlighted(dialog)
    while let current = item, !wanted(current), Date() < deadline, presses < dialog.count {
      try terminals.press(pane, [key])
      presses += 1
      deadline = Date() + 1
      repeat {
        usleep(50_000)
        item = cardDialog(card, pane).flatMap(highlighted)
      } while item == current && Date() < deadline
    }
    guard let item, wanted(item) else {
      throw APIError("can't pick \(name) in card \(card.id)'s dialog. Answer it in the terminal")
    }
    try terminals.press(pane, ["Enter"])
  }

  /// The lines of the card's dialog, or nil when the screen doesn't show it.
  private func cardDialog(_ card: Card, _ pane: String) -> [String]? { try? typingDialog(card, pane) }

  /// The lines of the card's dialog on the pane's screen. Its error says why
  /// sbd may not type into the dialog.
  private func typingDialog(_ card: Card, _ pane: String) throws -> [String] {
    try ClaudeScreen.typingDialog(card, screen: try? site(of: card.session).screen(pane))
  }
}
