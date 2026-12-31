import Foundation

/// The session's last move to another account, from its `account-moved` event. Claude Code 2.1.345 stops a resume
/// of a moved conversation at a dialog that asks which account continues it.
public struct AccountMoveFact: Codable, Equatable, Sendable {
  /// The account folder that owns the conversation, and the folder that the session moved to. A second move
  /// keeps the first move's `from` while `prompted` is false.
  public var from: String
  public var to: String
  public var at: Int64
  /// Whether the conversation went to the account that the session moved to: claude took a main-session prompt
  /// since the move, or the dialog's Copy forked the conversation. Claude does neither while the dialog shows.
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
  /// The dialog's menu items, without the ❯ marker, or none when `ClaudeScreen.accountChoice` read no menu.
  public var items: [String]
  /// The account folders of the move that led to the dialog.
  public var from: String?
  public var to: String?
  /// The account folder whose usage limit stopped the session's last turn, and Claude's message about it.
  public var limitAccount: String?
  public var limitMessage: String?

  /// Whether the card holds a launch's prompt, which Exit puts back in the queue.
  public var keepsMessage = false

  /// Whether sbd can pick Copy or Exit: the menu is `ClaudeScreen.accountMenu`'s for the login that the dialog
  /// shows. sbd picks nothing in another menu, and the card then offers only the terminal.
  public var canPick: Bool { items == ClaudeScreen.accountMenu(loggedInAs) }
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
      limitMessage: input["limitMessage"]?.string, keepsMessage: input["prompt"]?.string?.isEmpty == false)
  }
}

extension SessionFacts {
  /// The open card for Claude Code's account dialog.
  public var accountCard: Card? { cards.first { $0.kind == .account } }

  /// The current launch and the move before it, when claude took no prompt after the move. Claude Code can show
  /// the account dialog in such a launch.
  private var launchAfterMove: (move: AccountMoveFact, launch: Int64)? {
    guard let move = accountMove?.value, !move.prompted, let launch = lastLaunch, launch >= move.at else { return nil }
    return (move, launch)
  }

  /// Whether the current launch follows a move that claude took no prompt after.
  public var launchFollowsMove: Bool { launchAfterMove != nil }

  /// Whether claude can show the account dialog in the current launch: after a move, or after a resume on a host, while
  /// claude has taken no prompt. An account card ends neither, because the dialog can still show after its answer.
  public func launchCanShowAccountDialog(onHost: Bool) -> Bool { launchFollowsMove || (onHost && resumeUnprompted) }

  /// Whether sbd reads the pane for the account dialog: the current launch follows a move that claude took no
  /// prompt after, claude reported SessionStart, and no account card opened for the launch. sbd moves no session on a
  /// host, and it can't tell which login the host's claude uses. So on a host, each resume counts. `passed` is the
  /// launch whose pane showed claude past the dialog, as `AccountDialogPassed` decides. sbd stops reading that
  /// launch's pane, except while a prompt is on its way, because Claude Code can draw the dialog when a message
  /// arrives.
  public func accountDialogDue(passed: Int64?, onHost: Bool) -> Bool {
    let followsMove = launchAfterMove.map { $0.move.dialogLaunch != $0.launch } ?? false
    guard followsMove || (onHost && resumeUnprompted && !accountCardSinceResume), startedSinceLaunch else {
      return false
    }
    return passed != lastLaunch || promptOnItsWaySince != nil
  }

  /// Whether a paste must wait for the account dialog. Claude Code draws the dialog after SessionStart, and a
  /// paste's Enter picks its highlighted item. An open account card holds the paste. A launch that follows a move
  /// holds it until the launch's pane showed claude past the dialog, as `passed` says, or the launch's card
  /// closed.
  public func accountDialogHoldsPaste(passed: Int64?) -> Bool {
    if accountCard != nil { return true }
    guard let (move, launch) = launchAfterMove else { return false }
    return move.dialogLaunch != launch && passed != launch
  }

  /// Applies the events that change `accountMove`, `resumeUnprompted`, and `accountCardSinceResume`. `accountMove` is
  /// a `Box`, which holds an immutable value, so each change to it boxes a new one.
  mutating func applyAccountMove(_ event: Event) {
    let d = event.data
    switch event.kind {
    case "account-moved":
      guard let from = d["from"]?.string, let to = d["to"]?.string else { return }
      let owner = accountMove.flatMap { $0.value.prompted ? nil : $0.value.from } ?? from
      accountMove = Box(AccountMoveFact(from: owner, to: to, at: event.t))
    case "started":
      resumeUnprompted = false
    case "resumed":
      resumeUnprompted = true
      accountCardSinceResume = false
    case "UserPromptSubmit" where !event.fromSubagent,
      "SessionStart" where !event.fromSubagent && d["source"]?.string == "fork":
      resumeUnprompted = false
      guard var move = accountMove?.value, !move.prompted else { return }
      move.prompted = true
      accountMove = Box(move)
    case "account_dialog":
      accountCardSinceResume = true
      guard var move = accountMove?.value else { return }
      move.dialogLaunch = d["launch"]?.int.map(Int64.init)
      accountMove = Box(move)
    default:
      break
    }
  }
}

/// Decides when a startup card's dialog has left the screen: at the second check in a row that shows claude past
/// it, as `ClaudeScreen.isPastAccountDialog` or `isPastStartupDialog` reads. The second check keeps the card through
/// a redraw, such as when a terminal attaches and resizes the pane. A check that shows any part of the dialog starts
/// the count again. The account dialog has also left after `lonePartChecks` checks that show a lone part, with no
/// check that shows more of the dialog between them. The counts belong to one card, so a count from an earlier card
/// never closes a later one.
public struct StartupDialogWatch: Equatable, Sendable {
  /// How many checks that show one part of the dialog under claude's prompt box, as
  /// `ClaudeScreen.showsLoneAccountDialogPart` reads, show that the part is not the dialog's. sbd checks about
  /// once a second.
  public static let lonePartChecks = 60

  private var card: Int64?
  private var misses = 0
  private var loneParts = 0

  public init() {}

  /// Takes one check of the open card's dialog and returns whether the dialog left. A check with `lonePart` is
  /// also `shown`.
  public mutating func check(card: Int64, shown: Bool, lonePart: Bool = false) -> Bool {
    if card != self.card {
      self.card = card
      misses = 0
      loneParts = 0
    }
    misses = shown ? 0 : misses + 1
    if lonePart { loneParts += 1 } else if shown { loneParts = 0 }
    return misses >= 2 || loneParts >= Self.lonePartChecks
  }
}

/// Decides when sbd stops reading a launch's pane for the account dialog: at the second check in a row that shows
/// claude's prompt box and no part of the dialog, or after `StartupDialogWatch.lonePartChecks` checks that show the
/// box and a lone part. One sighting is not enough, because claude can draw its prompt box before it draws the
/// dialog over it.
public struct AccountDialogPassed: Equatable, Sendable {
  private var launch: Int64?
  private var sightings = 0
  private var loneParts = 0

  public init() {}

  /// The launch whose pane showed claude past the dialog.
  public var passed: Int64? {
    sightings >= 2 || loneParts >= StartupDialogWatch.lonePartChecks ? launch : nil
  }

  /// Takes one check of the launch's pane. `promptBox` is what `ClaudeScreen.isPastAccountDialog` read, and
  /// `lonePart` is what `ClaudeScreen.showsLoneAccountDialogPart` read.
  public mutating func check(launch: Int64?, promptBox: Bool, lonePart: Bool = false) {
    if launch != self.launch {
      self.launch = launch
      sightings = 0
      loneParts = 0
    }
    sightings = promptBox ? sightings + 1 : 0
    if lonePart { loneParts += 1 } else if !promptBox { loneParts = 0 }
  }
}
