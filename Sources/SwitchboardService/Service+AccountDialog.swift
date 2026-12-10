import Foundation
import SwitchboardCore

/// Claude Code's dialog that asks which account continues a session that started under another. Claude Code
/// 2.1.345 shows it as it resumes a session that sbd moved to another account, after its SessionStart.
extension Service {
  /// Reads the Claude pane of each session whose launch may show the account dialog, as
  /// `SessionFacts.accountDialogDue` decides, and of each live session with an open account card. A dialog opens a card
  /// with `account_dialog`. An open card whose dialog two checks in a row don't find closes with `account_closed`,
  /// as an answer in the terminal leaves it.
  func noteAccountDialogs() {
    let now = nowMs()
    let screens = claudeScreens { e in
      (e.facts.accountCard == nil ? e.facts.accountDialogDue(at: now) : e.facts.live)
        && supports(.dialogTyping, e.session)
    }
    guard !screens.isEmpty else { return }
    queue.sync {
      for s in screens {
        guard let f = entries[s.id]?.facts, f.lastLaunch == s.launch else { continue }
        let dialog = ClaudeScreen.accountDialog(s.screen)
        if let card = f.accountCard {
          // Exit runs the SessionEnd hook before claude ends. The card stays for the stop, which puts the launch's
          // prompt back, and a miss after SessionEnd would close it without the prompt.
          guard f.live else { continue }
          let shown = dialog.map { ClaudeScreen.shows(card, $0) } ?? false
          if entries[s.id]?.accountDialogs.check(card: card.id, shown: shown) == true {
            record(s.id, "account_closed", ["card": .number(Double(card.id)), "left": true])
          }
        } else if f.accountDialogDue(at: now), let choice = dialog.flatMap(ClaudeScreen.accountChoice) {
          record(s.id, "account_dialog", .object(accountDialogData(s.id, f, choice)))
        }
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
  /// in the terminal. It does not wait for the dialog to leave: claude runs its SessionEnd hook before it leaves the
  /// dialog, and that hook waits for the state queue, which the answer holds.
  func typeAccount(_ copy: Bool, _ card: Card) throws {
    if copy {
      guard let item = card.accountDialog?.copyItem else {
        throw APIError("card \(card.id)'s dialog offers no Copy. Answer it in the terminal")
      }
      try typeStartupChoice(card, "Copy and continue", { $0 == item }, key: "Down", waits: false)
    } else {
      try typeStartupChoice(card, "Exit", ClaudeScreen.isAccountExit, key: "Up", waits: false)
    }
  }
}
