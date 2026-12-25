extension SessionSummary {
  /// Whether sbd can merge or enqueue the session's PR: it is Ready to merge, it isn't paused, and sbd knows how its
  /// repository merges.
  public var canMerge: Bool {
    guard state == .readyToMerge, pause == nil, let method = pr?.mergeMethod else { return false }
    return method != .unknown
  }

  /// Whether the user can acknowledge the session's item, or undo that.
  public var canAcknowledge: Bool { acknowledged == true || AttentionState.inbox.contains(state) }

  /// Whether the pause hides the session's own state: it is not marked done, its pause isn't due, and it hasn't woken.
  public var inPausedGroup: Bool {
    isPausedNotDone && pauseWake == nil && !AttentionState.inbox.contains(state)
  }

  /// Whether sbd accepts a highlight of the session: a work session that isn't Done.
  public var canHighlight: Bool { kind == .work && state != .done }

  public var isHighlighted: Bool { highlighted == true }

  /// False for a follow-up that hasn't started, a docket row, and a session whose worktree is gone, on its way out, set
  /// aside, or waiting for a resume.
  public var hasTerminals: Bool {
    runsClaude && cleanup?.state != .removed && !needsWorktreeResume && doneWorktree?.value.holdsFolder != true
      && worktreeSetAside == nil
  }

  /// Whether sbd starts nothing in the session's folder before a resume, because sbd removed the worktree when the
  /// session was marked Done.
  public var needsWorktreeResume: Bool { resumeUnfinished == true || doneWorktree?.state == .removed }

  /// Whether the session runs on this Mac, or sbd's link to its host is connected.
  public var linkUp: Bool { host == nil || link == .connected }
}
