import Foundation

/// Reads the text of Claude Code's screen, as the terminal host captures it.
/// The rules come from Claude Code 2.1.317's permission and question dialogs,
/// and match those of 2.1.355. The account dialog's rules come from 2.1.345.
/// That dialog has its own rule and footer.
public enum ClaudeScreen {
  /// The lines of the dialog at the bottom of the screen, or nil when none
  /// shows. Claude Code hides the prompt box while a dialog shows, and every
  /// dialog ends with a footer that offers Esc to cancel, which 2.1.351
  /// writes in lowercase. The dialog starts at the first full-width rule
  /// below the conversation. The conversation also shows the tool call, so
  /// its lines are not part of the dialog.
  public static func dialog(_ screen: String) -> [String]? {
    let lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    guard let footer = lines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
      lines[footer].lowercased().contains("esc to cancel")
    else { return nil }
    let below = lines[..<footer].lastIndex(where: isConversation).map { $0 + 1 } ?? 0
    let start = lines[below..<footer].firstIndex(where: isRule) ?? below
    return Array(lines[start...footer])
  }

  /// Whether the dialog is the card's. A Bash dialog shows its whole command
  /// between two dashed rules, and the command must equal the card's, so
  /// that Yes never approves a command that only starts the same. Claude Code
  /// wraps a long command, so the lines join with a space. Runs of white
  /// space count as one. A file tool's dialog must name the card's file and
  /// show its change, as `FileCall` describes. A question dialog is the
  /// card's when one of the card's marks appears in it. A question's dialog
  /// has no dashed rule. A permission dialog can show a question's mark in
  /// its rows, so a question card never claims a dialog with a dashed rule.
  /// A trust dialog must name the card's folder and the card's repository, so
  /// that Trust never covers a repository that the card doesn't name. It is
  /// the dialog of no other kind of card, even when it holds a question's
  /// mark. A question's dialog must start with its top rule, because any row
  /// of a dialog without its top can hold a mark. It never has a "No, exit"
  /// row, as an unknown trust dialog has.
  public static func shows(_ card: Card, _ dialog: [String]) -> Bool {
    if card.kind == .account { return accountChoice(dialog)?.loggedInAs == card.summary }
    if let trust = trustDialog(dialog) { return card.kind == .trust && asksAbout(trust, card) }
    if card.kind == .trust { return false }
    guard card.kind == .permission else {
      return dialog.first.map(isRule) == true && holdsMark(card, dialog)
    }
    if let call = FileCall(card) { return call.shows(dialog, cwd: card.cwd) }
    guard let (shown, command) = commandBlock(card, dialog) else { return false }
    return words(shown.joined(separator: " ")) == words(command)
  }

  /// Whether the dialog may be the card's. `DialogWatch` uses it to decide
  /// which open card a dialog belongs to. Claude Code breaks a token that is
  /// wider than the pane in the middle, so this ignores white space. `shows`
  /// decides what sbd may type. A file tool's `shows` already ignores white
  /// space. A question's dialog may be its card's when the top rule scrolled
  /// off, so that the card still leaves once the dialog does.
  public static func mayShow(_ card: Card, _ dialog: [String]) -> Bool {
    if card.kind == .question { return trustDialog(dialog) == nil && holdsMark(card, dialog) }
    guard card.kind == .permission, FileCall(card) == nil else { return shows(card, dialog) }
    guard let (shown, command) = commandBlock(card, dialog) else { return false }
    return squeezed(shown.joined()) == squeezed(command)
  }

  /// The card's dialog on the screen, which sbd may type into. It throws why
  /// sbd may not when `shows` rejects the screen's dialog or no dialog
  /// shows. A dialog starts with a full-width rule, so a dialog without one
  /// lost its top lines to the pane's height. A trust dialog that `shows`
  /// rejects gets the refusal that the terminal doesn't show the card's
  /// dialog.
  public static func typingDialog(_ card: Card, screen: String?) throws -> [String] {
    func notShown() -> APIError {
      APIError("the terminal doesn't show card \(card.id)'s dialog. Answer it in the terminal")
    }
    if card.kind == .account {
      guard let screen, let dialog = accountDialog(screen), shows(card, dialog) else { throw notShown() }
      return dialog
    }
    if card.kind == .projectServers {
      guard let screen, let shown = serversDialog(screen), card.serversDialog?.offersTheSame(as: shown) == true else {
        throw notShown()
      }
      return screen.split(separator: "\n").map(String.init)
    }
    guard let screen, let dialog = dialog(screen) else { throw notShown() }
    if shows(card, dialog) { return dialog }
    if card.kind == .trust { throw notShown() }
    guard let top = dialog.first, isRule(top) else {
      throw APIError(
        "the top of card \(card.id)'s dialog scrolled off the terminal, so sbd can't check which call it answers. "
          + "Make the terminal taller, or answer it there")
    }
    throw APIError(
      "the terminal shows a dialog that sbd can't match to card \(card.id), such as one whose path the pane cuts. "
        + "Widen the terminal, or answer it there")
  }

  /// Whether a row holds one of the question card's marks, in a dialog with
  /// no dashed rule and no "No, exit" row.
  private static func holdsMark(_ card: Card, _ dialog: [String]) -> Bool {
    !dialog.contains { isDashedRule($0) || isTrustNoRow($0) }
      && card.marks.contains { mark in dialog.contains { $0.contains(mark) } }
  }

  /// Whether the trust dialog names the card's folder and repository. A
  /// folder or a repository that sbd couldn't read matches no card. The paths
  /// must have the same bytes, because a Linux filesystem keeps two spellings
  /// of one character as two folders, and `==` calls those spellings equal.
  private static func asksAbout(_ trust: TrustDialog, _ card: Card) -> Bool {
    guard let folder = trust.folder, let cwd = card.cwd, sameBytes(folder, cwd) else { return false }
    switch (trust.repository, card.trustRepository) {
    case (.none, .none): return true
    case (.named(let shown), .named(let named)): return sameBytes(shown, named)
    default: return false
    }
  }

  /// Whether the texts have the same bytes. `==` calls two spellings of one character equal.
  static func sameBytes(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

  /// The lines between the Bash dialog's two dashed rules, and the card's
  /// command. Every tool's dialog has the dashed rules, so the title must
  /// be Bash's. Claude Code adds a suffix to the title for a command that
  /// runs outside the sandbox or on another machine.
  private static func commandBlock(_ card: Card, _ dialog: [String]) -> (ArraySlice<String>, String)? {
    guard card.findable, let command = card.input["command"]?.string, let block = dashedBlock(dialog),
      let title = block.head.first, title == "Bash command" || title.hasPrefix("Bash command (")
    else { return nil }
    return (block.rows, command)
  }

  /// The lines above a dialog's first dashed rule, and the lines between its
  /// first two dashed rules. The lines above come without the top rule and
  /// the blank lines around it, and without any later blank line. A later
  /// line of rule characters stays, because a file can have that name.
  static func dashedBlock(_ dialog: [String]) -> (head: [String], rows: ArraySlice<String>)? {
    guard let open = dialog.firstIndex(where: isDashedRule),
      let close = dialog[(open + 1)...].firstIndex(where: isDashedRule)
    else { return nil }
    let head = dialog[..<open].map { $0.trimmingCharacters(in: .whitespaces) }.drop { $0.isEmpty || isRule($0) }
    return (head.filter { !$0.isEmpty }, dialog[(open + 1)..<close])
  }

  /// The text without any white space.
  static func squeezed(_ text: String) -> String { text.filter { !$0.isWhitespace } }

  private static func words(_ text: String) -> [Substring] {
    text.split(whereSeparator: \.isWhitespace)
  }

  /// The dialog's highlighted menu item, without its ❯ marker.
  public static func highlighted(_ dialog: [String]) -> String? {
    guard let line = dialog.last(where: { $0.range(of: "^ *❯ ", options: .regularExpression) != nil }) else {
      return nil
    }
    return line.replacingOccurrences(of: "^ *❯ ", with: "", options: .regularExpression)
      .trimmingCharacters(in: .whitespaces)
  }

  /// What Claude Code's workspace trust dialog asks about, or nil when the
  /// dialog is another. The title follows the dialog's top rule, and the
  /// folder's rows follow the title. In a repository, 2.1.355 shows the
  /// repository there, then "Opened from" with the folder when that is a
  /// linked worktree. For a subfolder it shows only the repository, which is
  /// then also the folder. 2.1.351 names a linked worktree's repository in a
  /// later paragraph. Claude Code wraps a path that is wider than the pane.
  /// The rows of a wrapped path don't show whether a space ended a row, and
  /// a later row can start with the words that follow a path. So a path
  /// counts only when it is one whole row, and a dialog with any other
  /// folder has no folder. `path` reads each path row. The other rows can end
  /// in ASCII spaces.
  public static func trustDialog(_ dialog: [String]) -> TrustDialog? {
    let lines = dialog.map { $0.trimmingCharacters(in: asciiSpace) }
    guard lines.count > 2, isRule(lines[0]), let (title, below) = trustTitle(lines) else { return nil }
    // A wrapped path's later row can start with the same words as the text below the folder, so the last row that
    // starts with them ends the folder's rows.
    guard let phrase = trustTitles[title], let body = below.lastIndex(where: { $0.hasPrefix(phrase) }) else {
      return .unread
    }
    let rows = (below.startIndex..<body).filter { !lines[$0].isEmpty }.map { dialog[$0] }
    switch title {
    case "Trust this repository?":
      return repositoryDialog(rows)
    case "Trust this repository and your home folder?":
      // Yes covers more than a repository, so no card can name it.
      return TrustDialog(folder: repositoryDialog(rows).folder, repository: .unnamed)
    default:
      guard rows.count == 1, let folder = path(rows[0]) else { return .unread }
      return TrustDialog(folder: folder, repository: laterRepository(dialog[body...]))
    }
  }

  /// The lines of Claude Code's account dialog at the bottom of the screen, or nil when none shows. The dialog
  /// starts at the last full-width rule of ▔ and ends with the screen's last line with text, which
  /// `accountChoice` requires to be the dialog's footer.
  public static func accountDialog(_ screen: String) -> [String]? {
    let lines = plainLines(screen)
    guard let last = lines.lastIndex(where: { !trimmed($0).isEmpty }),
      let start = lines[..<last].lastIndex(where: { isUpperRule(trimmed($0)) })
    else { return nil }
    return Array(lines[start...last])
  }

  static let accountTitle = "This session belongs to another account"

  /// The account dialog's footer.
  static let accountFooter = "enter to confirm · esc to exit"

  /// The screen's lines without their SGR and OSC sequences.
  static func plainLines(_ screen: String) -> [String] { styledLines(screen).map { String($0.map(\.char)) } }

  private static func trimmed(_ line: String) -> String { line.trimmingCharacters(in: .whitespaces) }

  /// How many parts of the account dialog the screen shows: its title, its rule of ▔, its "Started as" row, its
  /// "Logged in as" row, and the start of either half of its footer. Claude Code draws the dialog under every
  /// prompt box that an earlier frame left, so only the lines from the last prompt box down count. The
  /// conversation above that box can quote the dialog. Without a prompt box, every line counts. The screen may
  /// hold colors. Other dialogs of Claude Code end with "Enter to confirm · Esc to cancel", which 2.1.351 writes in
  /// lowercase, so a line that offers Esc to cancel is no part.
  private static func accountDialogParts(_ screen: String) -> Int {
    let lines = plainLines(screen)
    return accountDialogParts(lines, from: promptBox(lines)?.lowerBound ?? 0)
  }

  /// The parts that the lines show from the line `start` down.
  private static func accountDialogParts(_ lines: [String], from start: Int) -> Int {
    let texts = lines[start...].map(trimmed)
    let parts: [(String) -> Bool] = [
      { $0 == accountTitle }, isUpperRule,
      { $0.range(of: "^Started as {2,}\\S", options: .regularExpression) != nil },
      { $0.range(of: "^Logged in as {2,}\\S", options: .regularExpression) != nil },
      { ($0.hasPrefix("enter to confirm") && !$0.contains("esc to cancel")) || $0.hasPrefix("esc to exit") },
    ]
    return parts.count { texts.contains(where: $0) }
  }

  /// Whether the screen shows any part of the account dialog, as `accountDialogParts` counts them. A pane that
  /// cuts or wraps the dialog still shows one.
  public static func showsAccountDialog(_ screen: String) -> Bool { accountDialogParts(screen) > 0 }

  /// Whether the screen shows that claude got past the account dialog: claude's prompt box shows, and no part of
  /// the dialog shows from the box down. A screen that shows neither, such as a blank one, tells nothing.
  public static func isPastAccountDialog(_ screen: String) -> Bool {
    promptBox(plainLines(screen)) != nil && !showsAccountDialog(screen)
  }

  /// Whether the screen shows claude's prompt box and exactly one part of the account dialog from the box down. A
  /// status line can read like one part. A dialog under a prompt box shows more, because every line between the
  /// box and the end of the dialog is on the screen. One frame of a redraw can still show one part of a real
  /// dialog, so only a screen that stays this way is past the dialog.
  public static func showsLoneAccountDialogPart(_ screen: String) -> Bool {
    promptBox(plainLines(screen)) != nil && accountDialogParts(screen) == 1
  }

  /// Whether a paste, which ends with Enter, may go to the screen that `capture-pane -e -J` captured: the prompt
  /// box holds no typed text. In a launch that follows a move to another account, the screen must also show at
  /// most one part of the account dialog, because Enter picks that dialog's highlighted item. sbd starts no paste
  /// in such a launch until its own checks found claude past the dialog, and those wait out one part.
  public static func takesPaste(_ coloredScreen: String, launchFollowsMove: Bool) -> Bool {
    promptIsEmpty(coloredScreen) && !(launchFollowsMove && accountDialogParts(coloredScreen) > 1)
  }

  /// What the account dialog shows: the account that started the session,
  /// the login that claude runs under, and the menu.
  public struct AccountChoice: Equatable, Sendable {
    public var startedAs: String
    public var loggedInAs: String
    /// The menu's items without the ❯ marker, or none when the menu is not `accountMenu`'s with one marker.
    public var items: [String]
    /// The item that the ❯ marker is on, or nil when `items` is empty.
    public var highlighted: String?
  }

  /// The account dialog's item that exits claude.
  public static let accountExitItem = "Exit Claude Code"

  /// The account dialog's item that copies the session to the login and continues it.
  public static func accountCopyItem(_ loggedInAs: String) -> String { "Copy to \(loggedInAs) and continue" }

  /// The menu of Claude Code 2.1.345's account dialog for the login, in the dialog's order.
  public static func accountMenu(_ loggedInAs: String) -> [String] {
    [accountExitItem, "Change login", accountCopyItem(loggedInAs)]
  }

  /// Reads the lines that `accountDialog` returns. The title follows the
  /// dialog's top rule, and one "Started as" row and one "Logged in as" row
  /// follow it. The "Logged in as" row follows the "Started as" row and a
  /// blank line follows it. The footer is the last line. It returns nil for
  /// any other shape, as when a narrow pane wraps a long account onto the
  /// next line. The menu is the lines with text between the "Logged in as"
  /// row and the footer. It reads only when those lines are exactly
  /// `accountMenu`'s three items and exactly one of them starts with ❯.
  /// A wrapped item, another item, a ❯ on a line of its own, or a second ❯
  /// that a redraw left gives no items, so sbd picks nothing in such a menu.
  public static func accountChoice(_ dialog: [String]) -> AccountChoice? {
    let lines = dialog.map(trimmed)
    guard lines.count > 3, isUpperRule(lines[0]), lines[1] == accountTitle,
      lines.last?.lowercased() == accountFooter
    else { return nil }
    func rows(_ label: String) -> [(index: Int, value: String)] {
      lines.indices.compactMap { i in
        guard let match = lines[i].range(of: "^\(label) {2,}\\S", options: .regularExpression) else { return nil }
        return (i, String(lines[i][lines[i].index(before: match.upperBound)...]))
      }
    }
    let started = rows("Started as")
    let loggedIn = rows("Logged in as")
    guard started.count == 1, loggedIn.count == 1, started[0].index + 1 == loggedIn[0].index,
      lines[loggedIn[0].index + 1].isEmpty
    else { return nil }
    let rows = lines[(loggedIn[0].index + 1)..<(lines.count - 1)].filter { !$0.isEmpty }
    let marked = rows.indices.filter { rows[$0].hasPrefix("❯") }
    let items = rows.map { $0.hasPrefix("❯ ") ? trimmed(String($0.dropFirst(2))) : $0 }
    let reads = marked.count == 1 && items == accountMenu(loggedIn[0].value)
    return AccountChoice(
      startedAs: started[0].value, loggedInAs: loggedIn[0].value, items: reads ? items : [],
      highlighted: reads ? items[marked[0]] : nil)
  }

  /// The account dialog's highlighted item, without its ❯ marker, or nil when `accountChoice` reads no menu.
  public static func accountHighlighted(_ dialog: [String]) -> String? { accountChoice(dialog)?.highlighted }

  /// The path that a captured row holds after its indent and `label`, or nil when it holds none. A path can end in a
  /// Unicode space, so only the indent's ASCII spaces come off. The spaces that end a captured row can be the path's
  /// own or padding, so a row that ends in an ASCII space holds no path. Claude Code cuts a long path with "…" in a
  /// short pane, so a row that holds one names no path either. A space or a slash can join a scalar next
  /// to it into one character, so this compares scalars.
  private static func path(_ row: String, after label: String = "") -> String? {
    let shown = row.unicodeScalars.drop { $0 == " " }
    let path = shown.dropFirst(label.unicodeScalars.count)
    return shown.starts(with: label.unicodeScalars) && path.first == "/" && path.last != " " && !path.contains("…")
      ? String(path) : nil
  }

  private static let asciiSpace = CharacterSet(charactersIn: " ")

  /// Each trust title, and the words that start the text below the folder. A
  /// short pane drops the blank rows, so only those words end the folder.
  private static let trustTitles = [
    "Accessing workspace:": "Quick safety check:",
    "Trust this folder?": "Files here can run code",
    "Trust this repository?": "Files here can run code",
    "Trust this repository and your home folder?": "Files here can run code",
  ]

  /// The trust dialog's title and the lines below it, or nil when the lines
  /// below the top rule spell no trust title. A narrow pane wraps the longest
  /// title.
  private static func trustTitle(_ lines: [String]) -> (title: String, below: ArraySlice<String>)? {
    var shown = ""
    for (index, line) in lines.enumerated().dropFirst() {
      shown += shown.isEmpty ? line : " \(line)"
      if trustTitles[shown] != nil { return (shown, lines[(index + 1)...]) }
      guard !line.isEmpty, trustTitles.keys.contains(where: { $0.hasPrefix(shown) }) else { return nil }
    }
    return nil
  }

  /// What the rows below a repository title name: the repository on one row,
  /// then "Opened from" and the folder on one row when the folder is a linked
  /// worktree. Without that row the repository is also the folder. Any other
  /// rows are unread. Claude Code starts each row of a wrapped path with a
  /// bar, so such a row is no path. The rows come as the capture holds them.
  private static func repositoryDialog(_ rows: [String]) -> TrustDialog {
    guard let repository = rows.first.flatMap({ path($0) }), rows.count <= 2 else { return .unread }
    let folder = rows.count == 2 ? path(rows[1], after: "Opened from ") : repository
    return TrustDialog(folder: folder, repository: .named(repository))
  }

  /// The repository that the lines below the trust dialog's folder name. When Yes trusts one, 2.1.351 draws a label, the
  /// repository's path on one row, and a sentence between the closing sentence and the menu. A short pane can draw
  /// another label, such as "Trust repo and home folder:". The folder's own settings choose some of the text above the
  /// closing sentence, so only the text below the first one counts. That text must be exactly what this reads. Any other
  /// text, or the word "repository" anywhere in a folder-only dialog, makes the repository `unnamed`. The rows come as
  /// the capture holds them.
  private static func laterRepository(_ rows: ArraySlice<String>) -> TrustDialog.Repository {
    let menu = "no,exityes,itrustthisfolder"
    let footer = "entertoconfirm·esctocancel"
    if belowClosing(rows) == menu + footer, !flattened(rows).contains("repository") { return .none }
    let consent = flattened([
      "Saying yes trusts that whole repository, including anything added there later, and its settings can run commands."
    ])
    let endings = ["", "anditsrepository"].map { consent + menu + $0 + footer }
    for row in rows.indices where belowClosing(rows[..<row]) == "thisfolderispartoftherepositoryat:" {
      if let path = path(rows[row]), endings.contains(flattened(rows[(row + 1)...])) { return .named(path) }
    }
    return .unnamed
  }

  /// The rows' text in lowercase, without white space, and without the highlight and the number of a menu item. Any
  /// other row keeps them, so a row that holds only a number still counts as text.
  private static func flattened(_ rows: ArraySlice<String>) -> String {
    let mark = "^ *(❯ )?(\\d+\\. )?(?=No, exit|Yes, I trust)"
    let texts = rows.map { $0.replacingOccurrences(of: mark, with: "", options: .regularExpression) }
    return squeezed(texts.joined()).lowercased()
  }

  /// The flattened text below the first closing sentence, or nil when the rows hold none.
  private static func belowClosing(_ rows: ArraySlice<String>) -> String? {
    let text = flattened(rows)
    return trustClosings.compactMap { text.range(of: flattened([$0])) }.min { $0.lowerBound < $1.lowerBound }
      .map { String(text[$0.upperBound...]) }
  }

  /// The sentence and the link that end the text above the menu, or above the repository's label, in 2.1.322, 2.1.351,
  /// and 2.1.355.
  private static let trustClosings = [
    "Claude Code'll be able to read, edit, and execute files here. Security guide",
    "Files here can run code and change settings without asking. Security guide",
    "Files here can run code without asking. Learn more",
  ]

  /// Whether a menu item is a trust dialog's Yes that a card can name. The item doesn't show what Yes trusts, because
  /// a narrow pane shortens it. `shows` checks that. No card names the Yes that also trusts the home folder, so it is
  /// no Yes here, and sbd never presses Enter on it.
  public static func isTrustYes(_ item: String) -> Bool {
    ["folder", "folder and its repository", "repository"].contains { isItem(item, "Yes, I trust this \($0)") }
  }

  /// Whether a menu item is the trust dialog's No, which exits claude.
  public static func isTrustNo(_ item: String) -> Bool { isItem(item, "No, exit") }

  /// Whether a dialog's row is the trust dialog's No item, with or without the highlight.
  private static func isTrustNoRow(_ row: String) -> Bool {
    isTrustNo(highlighted([row]) ?? row.trimmingCharacters(in: .whitespaces))
  }

  /// Whether a menu item is a permission dialog's plain Yes.
  public static func isYes(_ item: String) -> Bool { isItem(item, "Yes") }

  /// Whether a menu item, with or without its number, reads `label`.
  private static func isItem(_ item: String, _ label: String) -> Bool {
    item.range(of: "^(\\d+\\. )?\(NSRegularExpression.escapedPattern(for: label))$", options: .regularExpression) != nil
  }

  /// A line of the conversation: a reply or tool call (⏺), a tool's result
  /// (⎿), or a past prompt (❯). A menu item also starts with ❯, followed by
  /// its number.
  static func isConversation(_ line: String) -> Bool {
    line.range(of: "^(⏺|  ⎿|❯ (?![0-9]+\\. ))", options: .regularExpression) != nil
  }

  /// Whether Claude Code's prompt box holds no typed text, read from a
  /// screen that `capture-pane -e -J` captured with its colors. The box is
  /// the lines from a line that starts with ❯ and a no-break space down to
  /// the next full-width rule. The line above the box is its top rule, which
  /// can carry a label, as a branched session's "Branched session (Branch)"
  /// does. A past prompt and a menu item put a plain space after their ❯.
  /// Claude Code draws its placeholder and its prompt suggestion dim (SGR 2),
  /// so dim text does not count as typed. A draft can start on a later line
  /// of the box. Without a box, as while a dialog or a menu shows, the
  /// answer is false.
  public static func promptIsEmpty(_ coloredScreen: String) -> Bool { promptBoxState(coloredScreen) == .empty }

  /// What a screen shows of Claude Code's prompt box.
  public enum PromptBoxState: Equatable, Sendable {
    /// The box holds no typed text.
    case empty
    /// The box holds typed text, or it is in bash mode.
    case typed
    /// The screen shows no box, as while a dialog or a menu shows.
    case missing
  }

  /// Reads the prompt box as `promptIsEmpty` describes. Bash mode puts ! in place of the box's ❯, and only the
  /// user's typing starts it, so that box counts as typed text. An earlier frame can leave a box of either kind
  /// above the one that takes the keys, so this reads the lowest box on the screen, as `promptReading` does. When a
  /// box opens below that one and can't be read, the lower box can hold a draft, so the answer is `typed`.
  public static func promptBoxState(_ coloredScreen: String) -> PromptBoxState {
    let lines = styledLines(coloredScreen)
    let plain = lines.map { String($0.map(\.char)) }
    guard let box = lowestPromptBox(plain) else { return .missing }
    if box.bash || plain[(box.rows.lowerBound + 1)...].contains(where: opensPromptBox) { return .typed }
    return lines[box.rows].joined().dropFirst().allSatisfy { $0.dim || $0.char.isWhitespace } ? .empty : .typed
  }

  /// What a screen shows about claude's prompt.
  public enum PromptReading: Equatable, Sendable {
    /// The prompt box is empty and has keyboard focus.
    case empty
    /// The prompt box holds typed text and has keyboard focus.
    case holdsText
    /// The screen shows a dialog that sbd knows.
    case dialog
    /// The screen doesn't show which program or dialog reads the keys.
    case unknown
  }

  /// Whether typed text would land in claude's empty prompt box. The screen is one row per line with its colors, as
  /// `TerminalHost.screenAndCursor` captures it, and `cursorRow` is the row of the visible cursor, or nil when the
  /// program hides it. Claude Code 2.1.358 shows the cursor in the prompt box while the box has the focus. It hides
  /// the cursor in its trust dialog and in the menus of `/help`, `/status`, `/mcp`, and `/resume`. A dialog can show
  /// under an old empty box, so a mark of any dialog below the box also makes the screen unknown. The
  /// conversation above the box can quote a dialog.
  /// A typed `!` turns the box into the bash mode's, which counts as a box that holds text. The menus that `/` and
  /// `@` open draw above the box and leave the cursor in it. The conversation can also quote a box of either kind,
  /// so the lowest box on the screen is the one that this reads, and only the lines from it down count as parts of
  /// the account dialog.
  public static func promptReading(_ coloredScreen: String, cursorRow: Int?) -> PromptReading {
    let lines = plainLines(coloredScreen)
    let plain = lines.joined(separator: "\n")
    let box = lowestPromptBox(lines)?.rows
    let accountParts = accountDialogParts(lines, from: box?.lowerBound ?? 0)
    if dialog(plain) != nil || serversDialog(plain) != nil || accountDialog(coloredScreen).flatMap(accountChoice) != nil
      || accountParts > 1
    {
      return .dialog
    }
    guard let box, let cursorRow, box.contains(cursorRow), accountParts == 0,
      !lines[(box.upperBound + 1)...].contains(where: isDialogMark)
    else { return .unknown }
    return promptIsEmpty(coloredScreen) ? .empty : .holdsText
  }

  /// Whether the line is a menu's highlighted item, a full-width rule, or a footer that offers Enter or Esc.
  private static func isDialogMark(_ line: String) -> Bool {
    let text = trimmed(line)
    return text.hasPrefix("❯") || isRule(text) || isUpperRule(text) || isDashedRule(text)
      || text.lowercased().range(
        of: "\\b(enter|esc) to (confirm|cancel|select|exit|close)\\b", options: .regularExpression) != nil
  }

  /// The lowest prompt box on a screen without colors, and whether it is the bash mode's. The read that ends the
  /// wait for held text and the read that lets a message paste both use it, so they agree.
  private static func lowestPromptBox(_ plain: [String]) -> (rows: Range<Int>, bash: Bool)? {
    let ordinary = promptBox(plain).map { (rows: $0, bash: false) }
    let bash = promptBox(plain, marker: "!").map { (rows: $0, bash: true) }
    return [ordinary, bash].compactMap(\.self).max { $0.rows.lowerBound < $1.rows.lowerBound }
  }

  /// Whether the lowest prompt box on a screen without colors takes the keys: no dialog shows under it. A redraw can
  /// leave a box above a dialog. The box ends at the next row that ends in a full rule. A draft can hold shorter
  /// rules.
  static func promptBoxIsLowest(_ plain: [String]) -> Bool {
    guard let open = plain.indices.last(where: { promptBoxOpens(at: $0, in: plain) }) else { return false }
    let bottom = plain[open...].firstIndex {
      $0.range(of: "─{10,}\\s*$", options: .regularExpression) != nil
    }
    return !plain[((bottom ?? open) + 1)...].contains(where: isDialogMark)
  }

  /// Whether a prompt box of either kind starts at the row. A row that starts with the marker needs a labeled rule
  /// above it, as `promptBox` does. Rule characters after the marker are an option's or a draft's own text. On any
  /// other row that `opensPromptBox` finds, `capture-pane -J` joined the rule to the marker.
  private static func promptBoxOpens(at row: Int, in plain: [String]) -> Bool {
    let line = plain[row]
    guard opensPromptBox(line) else { return false }
    guard line.range(of: "^[❯!]\u{A0}", options: .regularExpression) != nil else { return true }
    return row > 0 && isLabeledRule(trimmed(plain[row - 1]))
  }

  /// Whether a prompt box of either kind starts on the line, also when `promptBox` can't read its rules.
  /// `capture-pane -J` keeps the spaces after a rule and can join the top rule to the box's first line. A marker
  /// after other text doesn't count, because the user's own status line can show one below the box.
  private static func opensPromptBox(_ line: String) -> Bool {
    line.range(of: "^(.*───.*)?[❯!]\u{A0}", options: .regularExpression) != nil
  }

  /// The lines of the prompt box on a screen without colors, from the line that starts with `marker` and a no-break
  /// space up to the box's bottom rule.
  private static func promptBox(_ plain: [String], marker: String = "❯") -> Range<Int>? {
    guard
      let top = plain.indices.dropLast().last(where: {
        plain[$0 + 1].hasPrefix("\(marker)\u{A0}") && isLabeledRule(plain[$0])
      }),
      let bottom = plain[(top + 1)...].firstIndex(where: isRule)
    else { return nil }
    return (top + 1)..<bottom
  }

  /// The screen's lines, each character with whether SGR 2 dims it. The
  /// attributes carry across lines, as tmux prints them.
  static func styledLines(_ screen: String) -> [[(char: Character, dim: Bool)]] {
    var lines: [[(char: Character, dim: Bool)]] = [[]]
    var dim = false
    var chars = screen.makeIterator()
    while let c = chars.next() {
      switch c {
      case "\n":
        lines.append([])
      case "\u{1B}":
        switch chars.next() {
        case "[":
          var body = ""
          while let p = chars.next() {
            if ("\u{40}"..."\u{7E}").contains(p) {
              if p == "m" { sgrDim(body, &dim) }
              break
            }
            body.append(p)
          }
        case "]":
          // An OSC sequence, such as a hyperlink, ends with BEL or ESC \.
          while let p = chars.next(), p != "\u{07}" {
            if p == "\u{1B}" {
              _ = chars.next()
              break
            }
          }
        default:
          break
        }
      default:
        lines[lines.count - 1].append((c, dim))
      }
    }
    return lines
  }

  /// Applies one SGR sequence's parameters to the dim state. The color
  /// parameters 38, 48, and 58 take operands, such as `5;N` or `2;R;G;B`,
  /// which are not attributes.
  private static func sgrDim(_ body: String, _ dim: inout Bool) {
    var params = body.split(separator: ";", omittingEmptySubsequences: false).makeIterator()
    while let p = params.next() {
      switch p {
      case "", "0", "22": dim = false
      case "2": dim = true
      case "38", "48", "58":
        let operands = params.next() == "5" ? 1 : 3
        for _ in 0..<operands { _ = params.next() }
      default: break
      }
    }
  }

  static func isRule(_ line: String) -> Bool { line.range(of: "^─{10,}$", options: .regularExpression) != nil }

  /// Whether the line is a full-width rule of ▔, which tops the account dialog.
  static func isUpperRule(_ line: String) -> Bool { line.range(of: "^▔{10,}$", options: .regularExpression) != nil }

  /// Whether the line starts or ends with a rule character, as a rule with a
  /// label of any length at any position does. The bottom rule of the prompt
  /// box uses `isRule` instead, because a draft line can end in rule
  /// characters too.
  static func isLabeledRule(_ line: String) -> Bool { line.first == "─" || line.last == "─" }

  static func isDashedRule(_ line: String) -> Bool { line.range(of: "^╌{10,}$", options: .regularExpression) != nil }
}

/// The folder and the repository that Claude Code's workspace trust dialog names.
public struct TrustDialog: Equatable, Sendable {
  /// The repository that Yes trusts as a whole.
  public enum Repository: Equatable, Sendable {
    /// Yes trusts only the folder.
    case none
    case named(String)
    /// sbd can't read what Yes trusts.
    case unnamed

    /// Reads the `repository` of a `trust_dialog` event. An empty path is
    /// `unnamed`.
    init(recorded path: String?) {
      switch path {
      case nil: self = .none
      case "": self = .unnamed
      case let path?: self = .named(path)
      }
    }

    /// The event's `repository`, which `init(recorded:)` reads.
    public var recorded: String? {
      switch self {
      case .none: nil
      case .named(let path): path
      case .unnamed: ""
      }
    }
  }

  /// nil when sbd can't read the folder from the dialog.
  public let folder: String?
  /// `unnamed` when `folder` is nil, so that sbd never answers a dialog whose folder it can't read.
  public let repository: Repository

  public init(folder: String?, repository: Repository) {
    self.folder = folder
    self.repository = folder == nil ? .unnamed : repository
  }

  static let unread = TrustDialog(folder: nil, repository: .unnamed)
}

/// Decides when a card's dialog has left the screen. A check is a miss for a
/// card when the screen shows no dialog, or when `mayShow` gives the dialog
/// to another watched card. A dialog that no watched card may show is not a
/// miss, because it may be the card's own dialog with its title scrolled off
/// or its path cut by a narrow pane. Such a dialog resets the run of misses,
/// so a later miss can't complete a run that began before it. It doesn't
/// count as a sighting either. A card's dialog has left after two misses in a
/// row, when an earlier check showed the dialog or the card's hook closed.
/// The second miss keeps a card through a redraw, such as when a terminal
/// attaches and resizes the pane. A card whose hook is open stays until a
/// check shows its dialog, because Claude Code may not have drawn it yet.
public struct DialogWatch: Equatable, Sendable {
  struct Sighting: Equatable, Sendable {
    var seen = false
    var misses = 0
  }

  private var sightings: [Int64: Sighting] = [:]

  public init() {}

  /// Whether a card can show a dialog that sbd finds on the screen.
  public static func watches(_ card: Card) -> Bool { !card.deferred && card.findable }

  /// Takes one screen and the cards that may show on it, and returns the ids
  /// of the cards whose dialog left. It forgets every other card.
  public mutating func check(_ open: [Card], screen: String) -> [Int64] {
    let dialog = ClaudeScreen.dialog(screen)
    let watched = open.filter(DialogWatch.watches)
    let claims = watched.map { card in dialog.map { ClaudeScreen.mayShow(card, $0) } ?? false }
    let claimed = claims.contains(true)
    var next: [Int64: Sighting] = [:]
    var left: [Int64] = []
    for (card, mayShow) in zip(watched, claims) {
      var s = sightings[card.id] ?? Sighting()
      if mayShow {
        s = Sighting(seen: true, misses: 0)
      } else if dialog != nil, !claimed {
        s.misses = 0
      } else {
        s.misses += 1
      }
      if s.misses >= 2 && (s.seen || card.hookClosed) {
        left.append(card.id)
      } else {
        next[card.id] = s
      }
    }
    sightings = next
    return left
  }
}
