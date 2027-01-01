extension SessionSummary {
  /// The reason line, marked when the user acknowledged it, and with the note of a pause that woke.
  public var reasonLine: String { marking(reason) }

  /// `text` with the marks that `reasonLine` adds to the reason.
  public func marking(_ text: String) -> String {
    let line = acknowledged == true ? "\(text) (acknowledged)" : text
    return line + wakeSuffix
  }

  /// The line that the Inbox's card, the menu bar, and a notification show for
  /// the session's item: its title, or the reason without an item, and the note
  /// of a pause that woke.
  public var inboxTitle: String {
    (triage?.title ?? reason) + wakeSuffix
  }

  /// The session's line in the Sessions list and the Inbox's list: its `inboxTitle`, except that a request to run a shell
  /// command shows Claude's description of it. The description is Claude's own claim, so the card, the menu bar, and a
  /// notification show the command.
  public var rowTitle: String {
    guard let item = triage, item.source == .card,
      let card = cards.first(where: { $0.ref == item.ref }), card.kind == .permission,
      let asked = RunningCommand(tool: card.tool, input: card.input), let command = card.input["command"]?.string
    else { return inboxTitle }
    // `asked.command` is already cut. A command that starts with that much whitespace would show as an ellipsis.
    return "Allow a command: " + (asked.description ?? startOnOneLine(command, max: RunningCommand.descriptionMax))
      + wakeSuffix
  }

  /// The note of a pause that woke, in parentheses after a space, or an empty string.
  private var wakeSuffix: String { pauseWake.map { " (\(Pause.wakeNote($0)))" } ?? "" }
}
