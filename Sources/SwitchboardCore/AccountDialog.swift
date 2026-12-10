import Foundation

/// The session's last move to another account, from its `account-moved` event. Claude Code 2.1.345 stops a resume
/// of a moved conversation at a dialog that asks which account continues it.
public struct AccountMoveFact: Codable, Equatable, Sendable {
  /// The account folders that the session moved from and to.
  public var from: String
  public var to: String
  public var at: Int64
  /// Whether claude took a main-session prompt since the move. Claude takes none while the dialog shows.
  public var prompted = false
  /// The launch whose account dialog opened a card. sbd opens one card per launch.
  public var dialogLaunch: Int64?

  public init(from: String, to: String, at: Int64) {
    self.from = from
    self.to = to
    self.at = at
  }
}

/// What a `.account` card's input holds, as the `account_dialog` event recorded it.
public struct AccountDialogCard: Equatable, Sendable {
  /// The account that the dialog says started the session. Claude Code shows "another account" when it can't
  /// name it.
  public var startedAs: String
  /// The login that the dialog says claude runs under now.
  public var loggedInAs: String
  /// The dialog's menu items, without the ❯ marker.
  public var items: [String]
  /// The account folders of the move that led to the dialog.
  public var from: String?
  public var to: String?
  /// The account folder whose usage limit stopped the session's last turn, and Claude's message about it.
  public var limitAccount: String?
  public var limitMessage: String?

  /// The dialog's Copy item, or nil when the dialog lists none for the login it shows. sbd picks no other item
  /// that continues the session.
  public var copyItem: String? {
    let item = ClaudeScreen.accountCopyItem(loggedInAs)
    return items.contains(item) ? item : nil
  }
}

extension Card {
  /// The card for Claude Code's account dialog, from an `account_dialog` event. Its summary is the login that the
  /// dialog shows. Its input holds the event's data without the launch, which Exit uses to keep the launch's prompt.
  init(accountDialog event: Event) {
    self.init(decision: event, kind: .account, tool: "account", summary: event.data["loggedInAs"]?.string ?? "")
    var input = event.data.object ?? [:]
    input["launch"] = nil
    self.input = .object(input)
  }

  /// The account dialog that a `.account` card answers.
  public var accountDialog: AccountDialogCard? {
    guard kind == .account else { return nil }
    return AccountDialogCard(
      startedAs: input["startedAs"]?.string ?? "", loggedInAs: summary,
      items: input["items"]?.array?.compactMap(\.string) ?? [], from: input["from"]?.string,
      to: input["to"]?.string, limitAccount: input["limitAccount"]?.string,
      limitMessage: input["limitMessage"]?.string)
  }
}

extension SessionFacts {
  /// The open card for Claude Code's account dialog.
  public var accountCard: Card? { cards.first { $0.kind == .account } }

  /// How long after claude's SessionStart sbd reads the pane for the account dialog. Claude Code draws the dialog
  /// right after SessionStart. A claude that shows no dialog takes no prompt until a message arrives.
  public static let accountDialogWindowMs: Int64 = 60_000

  /// Whether sbd reads the pane for the account dialog at `now`: the current launch follows a move that claude took
  /// no prompt after, claude reported SessionStart less than `accountDialogWindowMs` ago, and no account card opened
  /// for the launch.
  public func accountDialogDue(at now: Int64) -> Bool {
    guard let move = accountMove?.value, !move.prompted, let launch = lastLaunch, launch >= move.at,
      startedSinceLaunch, let start = lastStart, now - start < Self.accountDialogWindowMs
    else { return false }
    return move.dialogLaunch != launch
  }

  /// Whether claude exited or stopped at the account dialog since its last launch. sbd then starts it again only
  /// for a new message, because the next start shows the dialog again.
  public var exitedAtAccountDialog: Bool { accountDialogExit != nil && accountDialogExit == lastLaunch }

  /// Applies the events that change `accountMove` and `accountDialogExit`. `Box` holds an immutable value, so each
  /// change boxes a new one.
  mutating func applyAccountMove(_ event: Event) {
    let d = event.data
    switch event.kind {
    case "account-moved":
      guard let from = d["from"]?.string, let to = d["to"]?.string else { return }
      accountMove = Box(AccountMoveFact(from: from, to: to, at: event.t))
    case "UserPromptSubmit" where !event.fromSubagent:
      guard var move = accountMove?.value, !move.prompted else { return }
      move.prompted = true
      accountMove = Box(move)
    case "account_dialog":
      guard var move = accountMove?.value else { return }
      move.dialogLaunch = d["launch"]?.int.map(Int64.init)
      accountMove = Box(move)
    case "account_closed" where d["left"]?.bool != true:
      accountDialogExit = lastLaunch
    default:
      break
    }
  }
}

/// Decides when an account card's dialog has left the screen: at the second check in a row that doesn't show it. The
/// second check keeps the card through a redraw, such as when a terminal attaches and resizes the pane. The count
/// belongs to one card, so a count from an earlier card never closes a later one.
public struct AccountDialogWatch: Equatable, Sendable {
  private var card: Int64?
  private var misses = 0

  public init() {}

  /// Takes one check of the open card's dialog and returns whether the dialog left.
  public mutating func check(card: Int64, shown: Bool) -> Bool {
    if card != self.card {
      self.card = card
      misses = 0
    }
    misses = shown ? 0 : misses + 1
    return misses >= 2
  }
}
