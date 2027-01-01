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
  /// The time that `session` is from, for a list that keeps its summaries while the model refreshes. At a later time, a
  /// wait that was resolved since then would count as overdue. Nil for a summary that the model keeps current.
  var asOf: Int64? = nil

  var body: some View {
    Group {
      if let asOf {
        mark(now: asOf)
      } else {
        // A wait can become overdue while the summary stays the same.
        TimelineView(.everyMinute) { _ in mark(now: nowMs()) }
      }
    }
    .fixedSize()
  }

  @ViewBuilder private func mark(now: Int64) -> some View {
    if let problem = SessionInfo(session: session).rowProblem(now: now, holder: holder) {
      Image(systemName: problem.tone.markIcon)
        .captionFont()
        .foregroundStyle(prominence == .increased ? onSelection : problem.tone.colors.text)
        .help(problem.help)
        .accessibilityLabel(problem.title)
    }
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
  var asOf: Int64? = nil

  var body: some View {
    HStack(spacing: Spacing.xSmall) {
      ProblemMark(session: session, asOf: asOf)
      if let pr = session.pr { PRNumber(pr: pr, linked: linked) }
    }
  }
}
