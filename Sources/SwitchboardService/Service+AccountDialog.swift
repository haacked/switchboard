import Foundation
import SwitchboardCore

/// Claude Code's dialog that asks which account continues a session that started under another. Claude Code
/// 2.1.345 shows it as it resumes a session that sbd moved to another account, after its SessionStart. It can also
/// show on a host, where sbd moves no session and doesn't know the login, so sbd looks for it after each resume there.
extension Service {
  /// Reads the Claude pane of each session whose launch may show the account dialog, as
  /// `SessionFacts.accountDialogDue` decides, and of each live session with an open account card. A dialog opens a card
  /// with `account_dialog`. An open card closes with `account_closed` at the second check in a row that shows
  /// claude's prompt box and no part of the dialog, as an answer in the terminal leaves it. A screen that shows a
  /// part of the dialog starts that count again, and a screen that shows neither is no check. A prompt box with a
  /// lone part under it closes the card after `StartupDialogWatch.lonePartChecks` checks. An open card whose
  /// dialog shows another menu, as after a resize, gets the menu with a second `account_dialog`.
  func noteAccountDialogs() {
    let screens = claudeScreens { e in
      (e.facts.accountCard == nil ? accountDialogDue(e) : e.facts.live)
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
    let shows = ClaudeScreen.showsAccountDialog(screen)
    let past = ClaudeScreen.isPastAccountDialog(screen)
    let lonePart = ClaudeScreen.showsLoneAccountDialogPart(screen)
    let choice = ClaudeScreen.accountDialog(screen).flatMap(ClaudeScreen.accountChoice)
    if let card = f.accountCard {
      // Exit runs the SessionEnd hook before claude ends. The card stays for the stop, which puts the launch's
      // prompt back, and a miss after SessionEnd would close it without the prompt.
      guard f.live, shows || past else { return }
      if entries[id]?.startupDialogs.check(card: card.id, shown: shows, lonePart: lonePart) == true {
        record(id, "account_closed", ["card": .number(Double(card.id)), "left": true])
        // The open card held each paste that was due, and such a paste schedules no other.
        deliverPending(id, after: 0)
      } else if let choice, choice.loggedInAs == card.summary, choice.items != card.accountDialog?.items {
        record(id, "account_dialog", .object(accountDialogData(id, f, choice)))
      }
    } else if accountDialogDue(e) {
      if let choice {
        record(id, "account_dialog", .object(accountDialogData(id, f, choice)))
      } else {
        entries[id]?.accountDialogPassed.check(launch: launch, promptBox: past, lonePart: lonePart)
        // `accountDialogHoldsPaste` held each paste that was due until now, and such a paste schedules no other.
        if e.accountDialogPassed.passed != launch, entries[id]?.accountDialogPassed.passed == launch {
          deliverPending(id, after: 0)
        }
      }
    }
  }

  /// Whether sbd reads the session's pane for the account dialog, as `SessionFacts.accountDialogDue` decides.
  private func accountDialogDue(_ e: Entry) -> Bool {
    e.facts.accountDialogDue(passed: e.accountDialogPassed.passed, onHost: e.session.host != nil)
  }

  /// Whether a paste to the session must wait for the account dialog, as `SessionFacts.accountDialogHoldsPaste`
  /// decides. sbd reads the pane only of a session whose agent supports dialog typing, so no other session's
  /// launch would ever show as past the dialog.
  func accountDialogHoldsPaste(_ e: Entry) -> Bool {
    supports(.dialogTyping, e.session) && e.facts.accountDialogHoldsPaste(passed: e.accountDialogPassed.passed)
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

  /// Picks Copy and continue for allow, or Exit Claude Code for deny, in the account card's dialog. It refuses a
  /// card whose menu did not read as `ClaudeScreen.accountMenu`, and it never picks Change login, which starts a
  /// login in the terminal. It presses Enter only when `ClaudeScreen.accountHighlighted` reads the wanted item
  /// in that menu. It does not wait for the dialog to leave: claude runs its SessionEnd hook before it leaves the
  /// dialog, and that hook waits for the state queue, which the answer holds.
  func typeAccount(_ copy: Bool, _ card: Card) throws {
    guard let dialog = card.accountDialog, dialog.canPick else {
      throw APIError(
        "card \(card.id)'s dialog offers no \(copy ? "Copy" : "Exit") that sbd can pick. Answer it in the terminal")
    }
    let item = copy ? ClaudeScreen.accountCopyItem(dialog.loggedInAs) : ClaudeScreen.accountExitItem
    try typeStartupChoice(
      card, copy ? "Copy and continue" : "Exit", { $0 == item }, key: copy ? "Down" : "Up", waits: false,
      highlighted: ClaudeScreen.accountHighlighted)
  }
}
