import SwiftUI
import SwitchboardCore

/// What the side panel shows of a session's PR brief.
struct PRBriefSection: Equatable {
  struct Row: Equatable {
    struct Item: Equatable {
      var text: String
      /// `PRBrief.descriptionSource`, or the path of a file that the PR changes.
      var source: String?
    }
    var heading: String
    var items: [Item]
  }

  static let noBrief = "There is no brief of this PR yet."
  static let noPR = "The risk is not assessed because there is no PR yet."

  var goal: Row?
  var details: [Row] = []
  /// What the user should know about the brief before they trust it.
  var notes: [String] = []

  var rows: [Row] { (goal.map { [$0] } ?? []) + details }
  var isEmpty: Bool { rows.isEmpty && notes.isEmpty }
}

extension PRBriefSection {
  /// Empty for a session that isn't work.
  init(_ s: SessionSummary) {
    guard s.kind == .work else { return }
    let brief = s.pr == nil ? nil : s.prBrief?.value
    func row(_ heading: String, _ items: [Row.Item]) -> Row? {
      let filled = items.filter { !$0.text.isEmpty }
      return filled.isEmpty ? nil : Row(heading: heading, items: filled)
    }
    func row(_ heading: String, _ text: String?) -> Row? { row(heading, text.map { [Row.Item(text: $0)] } ?? []) }

    goal = row("Goal", brief?.goal ?? s.goal)
    if let brief {
      details = [
        row("Could break", brief.breaks.map { Row.Item(text: $0.what, source: $0.source) }),
        row("Undo", brief.undo),
        row("Touches", brief.touches),
        row("Not checked", brief.unchecked.map { Row.Item(text: $0) }),
      ].compactMap { $0 }
      notes = brief.notes
    } else if let pr = s.pr {
      if pr.takesBrief { notes.append(Self.noBrief) }
    } else {
      notes.append(Self.noPR)
    }
  }

  static func shown(source: String) -> String { source == PRBrief.descriptionSource ? "PR description" : source }
  static func spoken(source: String) -> String { "Source: \(shown(source: source))" }
}

/// The goal, then the notes, then the rest of the brief. A model wrote the text from a PR that anyone can have
/// written, so it draws as plain text without links.
struct PRBriefSectionView: View {
  let brief: PRBriefSection

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let goal = brief.goal { row(goal, font: TypeScale.goal.font) }
      ForEach(brief.notes, id: \.self, content: note)
      ForEach(brief.details, id: \.heading) { row($0) }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func row(_ row: PRBriefSection.Row, font: Font = TypeScale.body.font) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(row.heading).secondaryCaption().accessibilityAddTraits(.isHeader)
      VStack(alignment: .leading, spacing: 6) {
        ForEach(Array(row.items.enumerated()), id: \.offset) { _, item in
          VStack(alignment: .leading, spacing: 2) {
            text(item.text).font(font)
            if let source = item.source {
              text(PRBriefSection.shown(source: source)).secondaryCaption()
                .accessibilityLabel(PRBriefSection.spoken(source: source))
            }
          }
        }
      }
    }
  }

  private func text(_ text: String) -> some View {
    Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
  }

  private func note(_ note: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
      text(note)
    }
    .font(.callout)
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: Radius.small).fill(Surface.chip))
  }
}
