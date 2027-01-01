import SwiftUI
import SwitchboardCore

extension Wait {
  /// The wait's kind, who set it, how long ago, and what happens when it resolves.
  /// `age` is how long ago the wait was set, such as `5m`.
  func caption(age: String) -> String {
    [kind.rawValue, by.rawValue, "\(age) ago", then.outcome].joined(separator: " · ")
  }
}

extension Wait.Then {
  /// What sbd does when the wait resolves, such as "resumes claude".
  var outcome: String {
    switch self {
    case .resume: "resumes claude"
    case .notify: "moves to Needs you"
    case .caller: "ends sb wait --block"
    }
  }
}

/// What the session view's side panel shows: the brief of the session's PR, the session's open waits, its schedules,
/// its notes, its artifacts, and its links. A section without anything to list does not show.
struct SidePanel: SideColumn {
  static let width: CGFloat = 240
  /// Each section, with its header's title.
  enum Section: String, CaseIterable {
    case brief = "Brief"
    case waits = "Waits"
    case schedules = "Schedules"
    case notes = "Notes"
    case artifacts = "Artifacts"
    case links = "Links"
  }

  static let empty = "No brief, waits, schedules, notes, artifacts, or links."

  /// The sections that list something, in the order that the panel shows them.
  let sections: [Section]
  let brief: PRBriefSection
  let waitsCount: Int
  let schedulesCount: Int
  let notesCount: Int
  /// sbd resolves no wait and runs no schedule while the session is marked Done.
  /// Nil unless such a session has an open wait or a schedule.
  let doneCaption: String?
  /// The title counts only the artifacts that no delete removed.
  let artifactsCount: Int
  /// Every artifact that the session lists, a removed one included.
  let artifacts: [SessionArtifact]
  let links: [LinkRows.Row]

  init(_ s: SessionSummary, now: Int64 = nowMs()) {
    let schedules = s.allSchedules
    brief = PRBriefSection(s)
    waitsCount = s.waits.count
    schedulesCount = schedules.count
    notesCount = s.notes.count
    doneCaption =
      s.markedDone && !(s.waits.isEmpty && schedules.isEmpty)
      ? "Waits and schedules don't run on their own while the session is marked Done." : nil
    artifacts = (s.artifacts ?? []).newestFirst
    artifactsCount = artifacts.count(where: { $0.removed == nil })
    links = LinkRows(session: s, now: now).rows
    let shown: [(Section, Bool)] = [
      (.brief, !brief.isEmpty), (.waits, !s.waits.isEmpty), (.schedules, !schedules.isEmpty),
      (.notes, !s.notes.isEmpty), (.artifacts, !artifacts.isEmpty), (.links, !links.isEmpty),
    ]
    sections = shown.filter(\.1).map(\.0)
  }
}

/// A column of fixed width that a session's view shows beside its terminals only while it fits, so it never makes a
/// terminal narrower than its minimum.
protocol SideColumn {
  static var width: CGFloat { get }
}

extension SideColumn {
  /// True when `width` holds the column beside content that needs `beside` points.
  static func fits(width: CGFloat, beside: CGFloat) -> Bool { width >= beside + Self.width }
}

struct SidePanelView: View {
  @Environment(\.sessionNames) private var names
  let session: SessionSummary
  /// Set while the panel is over the content.
  var keys: SidePanelKeysView?

  var body: some View {
    let panel = SidePanel(session)
    ScrollView {
      VStack(alignment: .leading, spacing: 10) {
        if panel.sections.isEmpty {
          Text(SidePanel.empty).secondaryText().fixedSize(horizontal: false, vertical: true)
        }
        ForEach(panel.sections, id: \.self) { section in
          if section != panel.sections.first { Divider().surfaceLine() }
          view(section, of: panel)
        }
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(keys)
      // The goal is the panel's largest text.
      .environment(\.markdownLargestHeading, 3)
    }
    .frame(maxHeight: .infinity, alignment: .top)
    .appSurface(Surface.detail)
    .accessibilityIdentifier("session-side-panel")
    .clickAnchor("session-side-panel")
  }

  @ViewBuilder private func view(_ section: SidePanel.Section, of panel: SidePanel) -> some View {
    switch section {
    case .brief:
      header(section.rawValue)
      PRBriefSectionView(brief: panel.brief).textSelection(.enabled)
    case .waits:
      header(section.rawValue, panel.waitsCount)
      ForEach(session.waits, id: \.id) { wait in
        VStack(alignment: .leading, spacing: 2) {
          InlineText(wait.lineText(names: names)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
          Text(wait.caption(age: ago(wait.created))).secondaryCaption().fixedSize(horizontal: false, vertical: true)
        }
      }
      if !panel.sections.contains(.schedules) { doneCaption(panel) }
    case .schedules:
      header(section.rawValue, panel.schedulesCount)
      ScheduleList(session: session)
      doneCaption(panel)
    case .notes:
      header(section.rawValue, panel.notesCount)
      NotesList(session: session)
    case .artifacts:
      header(section.rawValue, panel.artifactsCount)
      ForEach(panel.artifacts, id: \.url) { artifact in
        PanelRow(
          title: artifact.title,
          open: artifact.removed == nil
            ? URL(string: artifact.url).map {
              PanelRow.Open(url: $0, help: artifact.url, label: "Open artifact \(artifact.title)")
            } : nil,
          caption: artifact.caption())
      }
    case .links:
      header(section.rawValue, panel.links.count)
      ForEach(panel.links) { row in
        LinkRowView(row: row, anchor: "panel-link-\(row.link.id)")
      }
    }
  }

  private func header(_ title: String, _ count: Int = 0) -> some View {
    ListSectionHeader(title: title, count: count, inset: false)
  }

  @ViewBuilder private func doneCaption(_ panel: SidePanel) -> some View {
    if let caption = panel.doneCaption {
      Text(caption).secondaryCaption().fixedSize(horizontal: false, vertical: true)
    }
  }
}
