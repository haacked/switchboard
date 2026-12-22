import Foundation

/// Reads the text of Claude Code's screen, as the terminal host captures it.
/// The rules come from Claude Code 2.1.317's permission and question dialogs,
/// and match those of 2.1.355.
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
  /// that Trust never covers a repository that the card doesn't name.
  public static func shows(_ card: Card, _ dialog: [String]) -> Bool {
    if card.kind == .trust {
      guard let trust = trustDialog(dialog), trust.repository != .unnamed else { return false }
      return trust.folder == card.cwd && trust.repository == card.trustRepository
    }
    guard card.kind == .permission else {
      if dialog.contains(where: isDashedRule) { return false }
      return card.marks.contains { mark in dialog.contains { $0.contains(mark) } }
    }
    if let call = FileCall(card) { return call.shows(dialog, cwd: card.cwd) }
    guard let (shown, command) = commandBlock(card, dialog) else { return false }
    return words(shown.joined(separator: " ")) == words(command)
  }

  /// Whether the dialog may be the card's. `DialogWatch` uses it to decide
  /// which open card a dialog belongs to. Claude Code breaks a token that is
  /// wider than the pane in the middle, so this ignores white space. `shows`
  /// decides what sbd may type. A file tool's `shows` already ignores white
  /// space.
  public static func mayShow(_ card: Card, _ dialog: [String]) -> Bool {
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

  /// The lines above a dialog's first dashed rule, without its leading rule
  /// and any blank line, and the lines between its first two dashed rules.
  static func dashedBlock(_ dialog: [String]) -> (head: [String], rows: ArraySlice<String>)? {
    guard let open = dialog.firstIndex(where: isDashedRule),
      let close = dialog[(open + 1)...].firstIndex(where: isDashedRule)
    else { return nil }
    let head = dialog[..<open].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !isRule($0) }
    return (head, dialog[(open + 1)..<close])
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
  /// folder's paragraph follows the title. In a repository, 2.1.355 shows the
  /// repository there, then "Opened from" with the folder when that is a
  /// linked worktree. For a subfolder it shows only the repository, which is
  /// then also the folder. 2.1.351 names a linked worktree's repository in a
  /// later paragraph.
  public static func trustDialog(_ dialog: [String]) -> TrustDialog? {
    let lines = dialog.map { $0.trimmingCharacters(in: .whitespaces) }
    guard lines.count > 2, isRule(lines[0]) else { return nil }
    let width = lines[0].count
    // A narrow pane wraps the longest title.
    let title = lines[1...].prefix { !$0.isEmpty && !withoutBar($0).hasPrefix("/") }
    let block = lines[title.endIndex...].drop { $0.isEmpty }.prefix { !$0.isEmpty && !isTrustBody($0) }
    let rest = lines[block.endIndex...].drop { $0.isEmpty }
    // Other text can mean that the block took in the text that names the repository.
    let readable = rest.first.map(isTrustBody) == true
    switch title.joined(separator: " ") {
    case "Accessing workspace:", "Trust this folder?":
      guard let folder = path(block, width) else { return nil }
      return TrustDialog(folder: folder, repository: readable ? laterRepository(rest, width) : .unnamed)
    case "Trust this repository?":
      return repositoryDialog(block, width, readable: readable)
    case "Trust this repository and your home folder?":
      // Yes covers more than a repository, so no card can name it.
      return repositoryDialog(block, width, readable: false)
    default:
      return nil
    }
  }

  /// Whether the line starts the text below the trust dialog's folder. A
  /// short pane drops the blank rows, so no blank row ends the folder there.
  private static func isTrustBody(_ line: String) -> Bool {
    ["Quick safety check:", "Files here can run code"].contains { line.hasPrefix($0) }
  }

  /// The dialog whose rows show the repository, then "Opened from" with the
  /// folder. A narrow pane puts that label on its own row. The repository is
  /// `unnamed` unless `readable` is true and both paths are absolute.
  private static func repositoryDialog(_ rows: ArraySlice<String>, _ width: Int, readable: Bool) -> TrustDialog? {
    let opened = "Opened from"
    let split = rows.firstIndex { withoutBar($0) == opened || withoutBar($0).hasPrefix("\(opened) ") } ?? rows.endIndex
    let repository = path(rows[..<split], width)
    let folder = split == rows.endIndex ? repository : path(rows[split...], width, after: opened)
    guard let shown = folder ?? repository else { return nil }
    guard readable, folder != nil, let repository else { return TrustDialog(folder: shown, repository: .unnamed) }
    return TrustDialog(folder: shown, repository: .named(repository))
  }

  /// The repository that the lines below the trust dialog's folder name. A
  /// narrow pane wraps the label above the path, and shortens the Yes item to
  /// one that doesn't mention the repository. Text that mentions a repository
  /// in any other form makes it `unnamed`.
  private static func laterRepository(_ lines: ArraySlice<String>, _ width: Int) -> TrustDialog.Repository {
    for paragraph in lines.split(whereSeparator: \.isEmpty) {
      guard let start = paragraph.firstIndex(where: { withoutBar($0).hasPrefix("/") }),
        squeezed(paragraph[..<start].joined()) == "Thisfolderispartoftherepositoryat:"
      else { continue }
      let wrapped = paragraph[start...].prefix { $0.hasPrefix(bar) }
      let shown = wrapped.isEmpty ? paragraph[start...start] : wrapped
      guard paragraph[shown.endIndex...].first?.hasPrefix("Saying yes") == true,
        let repository = path(shown, width)
      else { continue }
      return .named(repository)
    }
    return lines.contains { $0.lowercased().contains("repository") } ? .unnamed : .none
  }

  /// Claude Code draws this before each line of a path that it wraps.
  private static let bar = "│ "

  private static func withoutBar(_ line: String) -> String {
    String(line.trimmingPrefix(bar))
  }

  /// The absolute path that follows `label` on the rows, or nil when they
  /// hold none. Claude Code breaks a path that is wider than the pane at a
  /// space, or in the middle of a word that fills the row. It leaves one
  /// column free on each side, and `width` is the pane's width. A row that
  /// doesn't fill the pane broke at a space, which the capture leaves out. A
  /// character outside ASCII can take two columns, so a row that holds one
  /// gets no space.
  private static func path(_ rows: ArraySlice<String>, _ width: Int, after label: String = "") -> String? {
    let text = rows.map { row in
      let shown = withoutBar(row)
      return shown.allSatisfy(\.isASCII) && row.count < width - 2 ? "\(shown) " : shown
    }.joined()
    let path = text.trimmingPrefix(label).trimmingCharacters(in: .whitespaces)
    return path.hasPrefix("/") ? path : nil
  }

  /// Whether a menu item is the trust dialog's Yes. The item doesn't show
  /// what Yes trusts, because a narrow pane shortens it. `shows` checks that.
  public static func isTrustYes(_ item: String) -> Bool {
    ["folder", "folder and its repository", "repository"].contains { isItem(item, "Yes, I trust this \($0)") }
  }

  /// Whether a menu item is the trust dialog's No, which exits claude.
  public static func isTrustNo(_ item: String) -> Bool { isItem(item, "No, exit") }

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
  public static func promptIsEmpty(_ coloredScreen: String) -> Bool {
    let lines = styledLines(coloredScreen)
    let plain = lines.map { String($0.map(\.char)) }
    guard
      let top = plain.indices.dropLast().last(where: {
        plain[$0 + 1].hasPrefix("❯\u{A0}") && isLabeledRule(plain[$0])
      }),
      let bottom = plain[(top + 1)...].firstIndex(where: isRule)
    else { return false }
    let box = lines[(top + 1)..<bottom].joined().dropFirst()
    return box.allSatisfy { $0.dim || $0.char.isWhitespace }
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
    /// The dialog mentions a repository, and sbd can't read which one.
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

  public var folder: String
  public var repository: Repository

  public init(folder: String, repository: Repository) {
    self.folder = folder
    self.repository = repository
  }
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
