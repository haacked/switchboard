import SwiftUI
import SwitchboardCore

/// What the side panel and the PR link's popover show of a session's PR brief.
struct PRBriefSection: Equatable {
  struct Row: Equatable {
    struct Item: Equatable {
      var text: String
      /// "description", or the path of a file that the PR changes.
      var source: String?
    }
    var heading: String
    var items: [Item]
  }

  static let goalHeading = "Goal"
  static let risksHeading = "Could break"
  static let changed = "The PR changed since the brief."
  static let diffNotRead = "The brief did not read the diff."
  static let noBrief = "There is no brief of this PR yet."
  static let noPR = "The risk is not assessed because there is no PR yet."

  var rows: [Row] = []
  /// What the user should know about the brief before they trust it.
  var notes: [String] = []

  var isEmpty: Bool { rows.isEmpty && notes.isEmpty }
  var goal: Row? { rows.first { $0.heading == Self.goalHeading } }
  var details: [Row] { rows.filter { $0.heading != Self.goalHeading } }
}

extension PRBriefSection {
  /// Empty for a session that isn't work.
  init(_ s: SessionSummary) {
    guard s.kind == .work else { return }
    let brief = s.pr == nil ? nil : s.prBrief?.value
    func add(_ heading: String, _ items: [Row.Item]) {
      let filled = items.filter { !$0.text.isEmpty }
      if !filled.isEmpty { rows.append(Row(heading: heading, items: filled)) }
    }
    func add(_ heading: String, _ text: String?) { add(heading, text.map { [Row.Item(text: $0)] } ?? []) }

    add(Self.goalHeading, brief?.goal ?? s.goal)
    add("Touches", brief?.touches)
    add(Self.risksHeading, brief?.breaks.map { Row.Item(text: $0.what, source: $0.source) } ?? [])
    add("Undo", brief?.undo)
    add("Not checked", brief?.unchecked.map { Row.Item(text: $0) } ?? [])

    if let brief {
      if brief.outOfDate { notes.append(Self.changed) }
      if brief.diffRead == false { notes.append(Self.diffNotRead) }
    } else if let pr = s.pr {
      // sbd writes no brief of a finished PR or of a GitLab merge request.
      if pr.state == .open, pr.gitlabHost == nil { notes.append(Self.noBrief) }
    } else {
      notes.append(Self.noPR)
    }
  }

  /// The section in the order that it shows, for VoiceOver.
  var spoken: String {
    let lines = { (row: Row) in
      row.items.map { item in
        "\(row.heading): \(item.text)" + (item.source.map { " \(Self.spoken(source: $0))." } ?? "")
      }
    }
    return ((goal.map(lines) ?? []) + notes + details.flatMap(lines)).joined(separator: "\n")
  }

  static func shown(source: String) -> String { source == "description" ? "PR description" : source }
  static func spoken(source: String) -> String { "Source: \(shown(source: source))" }
}

/// The goal, then the notes, then the rest of the brief. A model wrote the text from a PR that anyone can have
/// written, so it draws as plain text without links.
struct PRBriefSectionView: View {
  /// The most lines of each text, or nil for all of them.
  struct Lines: Hashable {
    /// The goal, the notes and the risks.
    var main: Int?
    /// What the PR touches, how to undo it and what nobody checked.
    var rest: Int?
  }

  let brief: PRBriefSection
  var lines = Lines()

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let goal = brief.goal { row(goal) }
      ForEach(brief.notes, id: \.self, content: note)
      ForEach(brief.details, id: \.heading, content: row)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func row(_ row: PRBriefSection.Row) -> some View {
    let isMain = [PRBriefSection.goalHeading, PRBriefSection.risksHeading].contains(row.heading)
    let limit = isMain ? lines.main : lines.rest
    return VStack(alignment: .leading, spacing: 2) {
      Text(row.heading).secondaryCaption().accessibilityAddTraits(.isHeader)
      VStack(alignment: .leading, spacing: 6) {
        ForEach(Array(row.items.enumerated()), id: \.offset) { _, item in
          VStack(alignment: .leading, spacing: 2) {
            text(item.text, limit)
            if let source = item.source {
              text(PRBriefSection.shown(source: source), limit).secondaryCaption()
                .accessibilityLabel(PRBriefSection.spoken(source: source))
            }
          }
        }
      }
    }
  }

  private func text(_ text: String, _ limit: Int?) -> some View {
    Text(verbatim: text).lineLimit(limit).fixedSize(horizontal: false, vertical: true)
  }

  private func note(_ note: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
      text(note, lines.main)
    }
    .font(.callout)
    .padding(.horizontal, 8)
    .padding(.vertical, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: Radius.small).fill(.quaternary))
  }
}

/// The brief that opens while the pointer rests on the PR link of a session's header. It is a hover card rather than
/// a SwiftUI popover, because the first click after a popover opens only closes it and would not open the PR.
struct PRBriefPopover: View {
  /// Wider than other hover cards, so that a whole brief fits below the link.
  static let width: CGFloat = 520
  /// The line limits to try, from the whole brief down. The card uses the first that fits its room. The goal and the
  /// risks lose lines last.
  private static let lineLimits: [PRBriefSectionView.Lines] =
    [.init(), .init(rest: 2), .init(rest: 1)] + (1...8).reversed().map { .init(main: $0, rest: 1) }

  let brief: PRBriefSection
  private let session: SessionSummary

  /// nil when there is nothing to show. A docket row links to the PR that docket reviews, and the brief is about
  /// another PR.
  init?(_ session: SessionSummary) {
    brief = PRBriefSection(session)
    self.session = session
    if session.docket != nil || session.pr == nil || brief.isEmpty { return nil }
  }

  /// A scroll closes a hover card, so a brief that is too tall for the screen is cut instead of scrolled.
  var body: some View {
    ViewThatFits(in: .vertical) {
      ForEach(Self.lineLimits, id: \.self, content: card)
    }
  }

  private func card(lines: PRBriefSectionView.Lines) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      PRBriefSectionView(brief: brief, lines: lines)
      // The card takes the place of the link's tooltip, so it shows the tooltip's text.
      if let help = SessionHeaderLine.links(for: session).first(where: { $0.kind == .pr })?.help {
        Divider()
        Text(verbatim: help).secondaryCaption().lineLimit(lines.rest)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .hoverCardFrame(width: Self.width)
  }
}

/// The popover of a session as the model lists it now, or nothing once it has none.
struct PRBriefCardView: View {
  @ObservedObject var model: BoardModel
  let id: String

  var body: some View { model.summary(id).flatMap(PRBriefPopover.init) }
}

extension View {
  /// Opens the brief of the session's PR while the pointer rests on this link. Without a brief to show, the link has
  /// the tooltip `help`.
  func prBriefPopover(_ session: SessionSummary, help: String) -> some View {
    modifier(PRBriefHover(session: session, help: help))
  }
}

private struct PRBriefHover: ViewModifier {
  @EnvironmentObject private var model: BoardModel
  let session: SessionSummary
  let help: String

  func body(content: Content) -> some View {
    let popover = PRBriefPopover(session)
    let card = model.briefCard
    content
      .help(popover == nil ? help : "")
      .accessibilityHint(popover.map { "\(help)\n\($0.brief.spoken)" } ?? help)
      .background(
        HoverCardAnchor(
          id: session.id, card: popover == nil ? nil : card, pinned: Snapshot.hoverBrief == session.id)
      )
      .onChange(of: popover == nil ? nil : session.id) { old, _ in
        if let old { card?.targetGone(old) }
      }
      .onDisappear { card?.targetGone(session.id) }
  }
}
