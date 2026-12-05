import SwiftUI
import SwitchboardCore

/// One link with its kind's icon, Open, Remove, and Approve on a row that waits for the user's approval.
struct LinkRowView: View {
  @EnvironmentObject var model: BoardModel
  let row: LinkRows.Row
  /// The row's click anchor. The Remove button's anchor adds `-remove`, and the Approve button's adds `-approve`.
  let anchor: String

  var body: some View {
    PanelRow(
      icon: PanelRow.Icon(symbol: row.link.kind.symbol, label: row.link.kind.label),
      title: row.title,
      open: URL(string: row.link.url).map {
        PanelRow.Open(
          url: $0, help: row.link.url, label: "Open link \(row.spokenTitle)", action: { model.openLink(row) })
      },
      caption: row.caption,
      titleLines: row.waitsForApproval ? nil : 2,
      titleHelp: row.link.url
    ) {
      if row.waitsForApproval {
        LinkApproveButton(title: row.spokenTitle, anchor: "\(anchor)-approve") { model.approveLink(row) }
      }
      Button("Remove") { model.removeLink(row) }
        .buttonStyle(.link).font(.caption)
        .help(row.removeHelp)
        .accessibilityLabel("Remove link \(row.spokenTitle)")
        .clickAnchor("\(anchor)-remove")
    }
    .clickAnchor(anchor)
  }
}

/// The Approve button of a group link that waits for the user's approval. `title` names the link for VoiceOver.
struct LinkApproveButton: View {
  let title: String
  let anchor: String
  let action: () -> Void

  var body: some View {
    Button("Approve", action: action)
      .buttonStyle(.link).font(.caption)
      .help("Let this project's sessions see this link")
      .accessibilityLabel("Approve link \(title)")
      .clickAnchor(anchor)
  }
}

/// The lane link that opens a group's links and its live sessions' links, with fields that add a link to the group.
/// A group without links shows it too, so the user can add the first.
struct GroupLinksLink: View {
  @EnvironmentObject var model: BoardModel
  let group: GroupSummary

  var body: some View {
    let links = LinkRows(group: group, liveSessions: model.sessionsByID)
    let (help, label) =
      links.rows.isEmpty
      ? ("Add a link, such as an RFC or a design doc", "Add a link to project \(group.name)")
      : ("Show the links of this project and its sessions", "\(links.linkTitle) in project \(group.name)")
    PopoverListButton(
      title: links.linkTitle, help: help, accessibilityLabel: label,
      identifier: "group-links-\(group.id)"
    ) {
      ForEach(links.rows) { row in
        LinkRowView(row: row, anchor: "group-link-\(row.owner.id)-\(row.link.id)")
      }
      if !links.rows.isEmpty { Divider() }
      GroupLinkForm(group: group.id)
    }
  }
}

/// The fields that add a link to a group.
struct GroupLinkForm: View {
  @EnvironmentObject var model: BoardModel
  let group: String
  @State private var url = ""
  @State private var title = ""

  var body: some View {
    TextField("Link URL", text: $url).onSubmit(add)
    HStack(spacing: 8) {
      TextField("Link title (optional)", text: $title).onSubmit(add)
      Button("Add", action: add).disabled(!hasURL)
    }
  }

  private var hasURL: Bool { !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

  private func add() {
    guard hasURL else { return }
    let sent = (url, title)
    model.addGroupLink(group, url: url, title: title) {
      // A failed request keeps the text. The user can then fix it and send it again.
      if (url, title) == sent { (url, title) = ("", "") }
    }
  }
}
