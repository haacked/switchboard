import SwiftUI
import SwitchboardCore

extension EnvironmentValues {
  /// The Operator, which holds the overdue waits that a `held:` item names.
  @Entry var waitHolder: SessionSummary? = nil
}

/// The icon of a session's worst problem, or nothing.
struct ProblemMark: View {
  @Environment(\.waitHolder) private var holder
  @Environment(\.backgroundProminence) private var prominence
  let session: SessionSummary
  /// The color on a selected row or card, where the problem colors are not readable.
  var onSelection = Ink.secondary

  var body: some View {
    // A wait can become overdue while the summary stays the same.
    TimelineView(.everyMinute) { _ in
      if let problem = SessionInfo(session: session).rowProblem(now: nowMs(), holder: holder) {
        Image(systemName: problem.tone.markIcon)
          .captionFont()
          .foregroundStyle(prominence == .increased ? onSelection : problem.tone.colors.text)
          .help(problem.help)
          .accessibilityLabel(problem.title)
      }
    }
    .fixedSize()
  }
}

/// A PR's number in gray. The state colors leave no color for a PR's review state, which the tooltip has.
struct PRNumber: View {
  let pr: PRSummary
  /// False where the number sits in a button's label, in which a link gets no click.
  var linked = true
  var color = Ink.secondary

  var body: some View {
    Group {
      if linked, let url = pr.link {
        PRLink(text: pr.numberLabel, url: url)
      } else {
        Text(verbatim: pr.numberLabel)
      }
    }
    .captionFont()
    .monospacedDigit()
    .fixedSize()
    .foregroundStyle(color)
    .help(pr.tooltip)
    .accessibilityValue(pr.status.rawValue)
  }
}

/// A session's worst problem and its PR number, which every list of sessions shows the same way.
struct PRMark: View {
  let session: SessionSummary
  var linked = true

  var body: some View {
    HStack(spacing: Spacing.xSmall) {
      ProblemMark(session: session)
      if let pr = session.pr { PRNumber(pr: pr, linked: linked) }
    }
  }
}
