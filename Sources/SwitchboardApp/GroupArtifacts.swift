import SwiftUI
import SwitchboardCore

/// What a group's artifact list shows: one row per artifact in sbd's order, and the lane link's title.
struct GroupArtifactRows {
  enum Action: Equatable {
    case useAsPlan
    /// One of the group's artifact plans names the artifact.
    case plan
    case removed
  }

  struct Row: Equatable, Identifiable {
    var artifact: GroupArtifact
    var sessionLabel: String
    var caption: String
    var action: Action
    /// The group link that gives the row, when it waits for the user's approval. The row then offers Approve.
    var pendingLink: ExternalLink? = nil

    var id: String { artifact.url }
    /// A row with a waiting link shows the link's own title, because Approve sends that title to sbd. A merged row's
    /// artifact title comes from the session and can differ from it.
    var title: String { pendingLink?.title ?? artifact.title }
  }

  let rows: [Row]
  /// The link's title, such as `Artifacts 2`, which counts the artifacts that no delete removed. The title leaves out a
  /// count of zero. It is nil when the group has no artifacts.
  let linkTitle: String?

  /// `liveNames` maps each live session's id to its current name. A removed session's row keeps its own name.
  init(group: GroupSummary, liveNames: [String: String], now: Int64 = nowMs()) {
    let artifacts = group.artifacts ?? []
    let planLinks = (group.plans ?? []).compactMap { $0.source.kind == .artifact ? $0.source.url : nil }
    rows = artifacts.map { artifact in
      // A plan stays attached after a delete removes its artifact, so "Plan" wins over "Removed".
      let action: Action =
        planLinks.contains(where: artifact.names) ? .plan : artifact.removed == nil ? .useAsPlan : .removed
      let link = artifact.link.flatMap { id in group.links?.first { $0.id == id } }
      let pending = link?.waitsForApproval == true ? link : nil
      return Row(
        artifact: artifact, sessionLabel: Self.sessionLabel(artifact, group: group, liveNames: liveNames),
        caption: LinkRows.caption(artifact.caption(now: now), waiting: pending != nil), action: action,
        pendingLink: pending)
    }
    linkTitle = Self.linkTitle(group)
  }

  /// `by <session>` for a row that a session published, else who added the group link that names it.
  private static func sessionLabel(_ artifact: GroupArtifact, group: GroupSummary, liveNames: [String: String])
    -> String
  {
    if let session = artifact.session { return "by \(liveNames[session] ?? artifact.sessionName ?? session)" }
    return (group.links?.first(where: { $0.id == artifact.link })?.by ?? .you).phrase
  }

  static func linkTitle(_ group: GroupSummary) -> String? {
    guard let artifacts = group.artifacts, !artifacts.isEmpty else { return nil }
    let live = artifacts.count(where: { $0.removed == nil })
    return live > 0 ? "Artifacts \(live)" : "Artifacts"
  }
}

/// The lane link that opens a group's artifact list. It draws nothing when the group has no artifacts.
struct GroupArtifactsLink: View {
  let group: GroupSummary

  var body: some View {
    if let title = GroupArtifactRows.linkTitle(group) {
      PopoverListButton(
        title: title, help: "Show the artifacts that this project's sessions published or its links point to",
        accessibilityLabel: "\(title) in project \(group.name)", identifier: "group-artifacts-\(group.id)"
      ) { GroupArtifactList(group: group) }
    }
  }
}

/// The rows of a group's artifact popover, each with Use as plan, Plan, or Removed. A row that a group link gives
/// also has Remove, and Approve while the link waits for the user's approval.
struct GroupArtifactList: View {
  @EnvironmentObject var model: BoardModel
  let group: GroupSummary

  var body: some View {
    ForEach(GroupArtifactRows(group: group, liveNames: model.sessionsByID.mapValues(\.name)).rows) { row in
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        VStack(alignment: .leading, spacing: 2) {
          // The title is untrusted text from the tool result, so it never renders as Markdown.
          if row.artifact.removed == nil, let url = URL(string: row.artifact.url) {
            Button {
              NSWorkspace.shared.open(url)
            } label: {
              Text(verbatim: row.title)
            }
            .buttonStyle(.link)
            .help(row.artifact.url)
          } else {
            Text(verbatim: row.title)
          }
          Text(verbatim: "\(row.sessionLabel) · \(row.caption)").font(.caption).foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        action(row)
        // A row that a group link gives lists only here, not under Links, so its Approve and Remove are here too.
        if let pending = row.pendingLink {
          LinkApproveButton(title: row.title, anchor: "group-artifact-\(pending.id)-approve") {
            model.approveLink(pending, of: group.id)
          }
        }
        if let link = row.artifact.link {
          Button("Remove") { model.removeLink(link, of: .group(group.id)) }
            .buttonStyle(.link).font(.caption)
            .help("Remove this link from the project")
            .accessibilityLabel("Remove link \(row.artifact.title)")
            .clickAnchor("group-artifact-\(link)-remove")
        }
      }
    }
  }

  @ViewBuilder private func action(_ row: GroupArtifactRows.Row) -> some View {
    switch row.action {
    case .useAsPlan:
      Button("Use as plan") { model.useArtifactAsPlan(url: row.artifact.url, group: group.id) }
        .controlSize(.small)
        .disabled(model.isUsingAsPlan(url: row.artifact.url, group: group.id))
        .help("Attach the artifact as this project's plan. The project's chat reads it, which may start the chat.")
        .accessibilityLabel("Use \(row.artifact.title) as plan")
    case .plan:
      Text("Plan").secondaryCaption()
    case .removed:
      Text("Removed").secondaryCaption()
    }
  }
}
