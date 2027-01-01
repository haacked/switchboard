import SwiftUI
import SwitchboardCore

extension SessionSummary {
  /// An issue's number, with its repo when that is not the repo of this session's PR or folder.
  func issueLabel(_ issue: SessionIssue) -> String {
    issue.label(from: InlineText.referenceRepo(for: self), prHost: pr?.gitlabHost)
  }
}

/// The first issue that a session works on, as `#174`, and how many more.
struct IssueBadge: View {
  let session: SessionSummary
  /// False on a Board card, whose whole label is a button.
  var linked = true

  static func label(for session: SessionSummary) -> String {
    let issues = session.issues ?? []
    guard let label = issues.first.map(session.issueLabel) else { return "" }
    return issues.count > 1 ? "\(label) +\(issues.count - 1)" : label
  }

  static func tooltip(for session: SessionSummary) -> String {
    (session.issues ?? []).map { "Issue \(session.issueLabel($0)) (\($0.via.title))" }.joined(separator: "\n")
  }

  static func link(for issues: [SessionIssue]) -> URL? { issues.first?.link }

  var body: some View {
    let issues = session.issues ?? []
    if !issues.isEmpty {
      let label = Self.label(for: session)
      let spoken = "Issue \(label)"
      Group {
        if linked, let url = Self.link(for: issues) {
          // On macOS 26 a row that combines its children for VoiceOver leaves out the label of a SwiftUI `Link`.
          PRLink(text: label, url: url, spoken: spoken)
        } else {
          Text(verbatim: label).accessibilityLabel(spoken)
        }
      }
      .secondaryCaption()
      .lineLimit(1)
      .truncationMode(.middle)
      .help(Self.tooltip(for: session))
    }
  }
}
