extension SessionSummary {
  /// The reason line, marked when the user acknowledged it, and with the note of a pause that woke.
  public var reasonLine: String { marking(reason) }

  /// `text` with the marks that `reasonLine` adds to the reason.
  public func marking(_ text: String) -> String {
    let line = acknowledged == true ? "\(text) (acknowledged)" : text
    return line + wakeSuffix
  }

  /// The line that the Inbox, the menu bar, and a notification show for the
  /// session's item: its title, or the reason without an item, and the note
  /// of a pause that woke.
  public var inboxTitle: String {
    (triage?.title ?? reason) + wakeSuffix
  }

  /// The note of a pause that woke, in parentheses after a space, or an empty string.
  private var wakeSuffix: String { pauseWake.map { " (\(Pause.wakeNote($0)))" } ?? "" }
}
