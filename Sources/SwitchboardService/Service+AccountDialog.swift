import Foundation
import SwitchboardCore

/// Claude Code's dialog that asks which account continues a session that started under another. Claude Code
/// 2.1.345 shows it as it resumes a session that sbd moved to another account, after its SessionStart.
extension Service {
  /// Reads the Claude pane of each session whose launch may show the account dialog, as
  /// `SessionFacts.accountDialogDue` decides, and of each live session with an open account card. A dialog opens a card
  /// with `account_dialog`. An open card whose dialog two checks in a row don't find closes with `account_closed`,
  /// as an answer in the terminal leaves it. A screen that `ClaudeScreen.accountDialogShows` can't read is no check.
  /// An open card whose dialog shows another menu, as after a resize, gets the menu with a second `account_dialog`.
  func noteAccountDialogs() {
    let screens = claudeScreens { e in
      (e.facts.accountCard == nil ? e.facts.accountDialogDue(passed: e.accountDialogPassed.passed) : e.facts.live)
        && supports(.dialogTyping, e.session)
    }
    guard !screens.isEmpty else { return }
    queue.sync {
      for s in screens { noteAccountDialog(s.id, launch: s.launch, screen: s.screen) }
    }
  }

  /// Takes one capture of the session's Claude pane, which `launch` showed. It runs on the state queue.
  func noteAccountDialog(_ id: String, launch: Int64?, screen: String) {
    guard let e = entries[id], e.facts.lastLaunch == launch else { return }
    let f = e.facts
    let choice = ClaudeScreen.accountDialog(screen).flatMap(ClaudeScreen.accountChoice)
    if let card = f.accountCard {
      // Exit runs the SessionEnd hook before claude ends. The card stays for the stop, which puts the launch's
      // prompt back, and a miss after SessionEnd would close it without the prompt.
      guard f.live, let shown = ClaudeScreen.accountDialogShows(card, screen) else { return }
      if entries[id]?.accountDialogs.check(card: card.id, shown: shown) == true {
        record(id, "account_closed", ["card": .number(Double(card.id)), "left": true])
        // The open card held each paste that was due, and such a paste schedules no other.
        deliverPending(id, after: 0)
      } else if shown, let choice, choice.items != card.accountDialog?.items {
        record(id, "account_dialog", .object(accountDialogData(id, f, choice)))
      }
    } else if f.accountDialogDue(passed: e.accountDialogPassed.passed) {
      if let choice {
        record(id, "account_dialog", .object(accountDialogData(id, f, choice)))
      } else {
        entries[id]?.accountDialogPassed.check(launch: launch, promptBox: ClaudeScreen.isPastAccountDialog(screen))
      }
    }
  }

  /// The data of an `account_dialog` event: what the dialog shows, the move that led to it, the launch's prompt,
  /// and the usage limit that stopped the session's last turn under another account.
  private func accountDialogData(_ id: String, _ f: SessionFacts, _ choice: ClaudeScreen.AccountChoice) -> [String:
    JSON]
  {
    var data = launchPromptData(id, f)
    data["startedAs"] = .string(choice.startedAs)
    data["loggedInAs"] = .string(choice.loggedInAs)
    data["items"] = .array(choice.items.map(JSON.string))
    if let move = f.accountMove?.value {
      data["from"] = .string(move.from)
      data["to"] = .string(move.to)
    }
    if f.usageLimitBeforeMove != nil, let failure = f.turnFailure?.value, let account = failure.account {
      data["limitAccount"] = .string(account)
      data["limitMessage"] = failure.message.map(JSON.string)
    }
    return data
  }

  /// Picks Copy and continue for allow, or Exit Claude Code for deny, in the account card's dialog. sbd picks Copy
  /// only when the dialog lists it for the login that the card shows, and never Change login, which starts a login
  /// in the terminal. It presses Enter only on an item that `ClaudeScreen.accountHighlighted` reads whole, and it
  /// moves the highlight off an item that reads otherwise. It does not wait for the dialog to leave: claude runs
  /// its SessionEnd hook before it leaves the dialog, and that hook waits for the state queue, which the answer
  /// holds.
  func typeAccount(_ copy: Bool, _ card: Card) throws {
    if copy {
      guard let item = card.accountDialog?.copyItem else {
        throw APIError("card \(card.id)'s dialog offers no Copy. Answer it in the terminal")
      }
      try typeStartupChoice(
        card, "Copy and continue", { $0 == item }, key: "Down", waits: false,
        highlighted: ClaudeScreen.accountHighlighted)
    } else {
      try typeStartupChoice(
        card, "Exit", ClaudeScreen.isAccountExit, key: "Up", waits: false,
        highlighted: ClaudeScreen.accountHighlighted)
    }
  }
}
