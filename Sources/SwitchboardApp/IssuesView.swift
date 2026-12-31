import SwiftUI
import SwitchboardCore

/// The open GitHub issues from the configured sources, in buckets, with the selected issue on the right.
struct IssuesView: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    VStack(spacing: 0) {
      if let list = model.issueList { IssueBanners(list: list) }
      content
    }
    .overlay(alignment: .bottom) { StartedIssueNotice() }
    .onAppear {
      model.refreshIssues()
      model.loadHosts()
      if model.knownRepos == nil { model.loadRepos() }
    }
  }

  @ViewBuilder private var content: some View {
    if let list = model.issueList {
      if list.sources.isEmpty {
        ContentUnavailableView {
          Label("Pick the repositories you work in", systemImage: MainView.issues.symbol)
        } description: {
          Text("Issues lists open issues from the orgs and repositories you choose.")
        } actions: {
          let hasOffer = !model.offeredIssueRepos.isEmpty
          VStack(spacing: 12) {
            if hasOffer {
              IssueRepoOffer(unchecked: $model.uncheckedIssueRepos).frame(width: 360)
            }
            Button(hasOffer ? "Other Sources…" : "Add Sources…") { model.openSettings(.issues) }
          }
        }
      } else {
        // Computing the sections filters, groups, and sorts every issue. Each render computes them once.
        let sections = model.issueSections
        ListDetailSplit(widthKey: "listWidth.issues") {
          VStack(spacing: 0) {
            IssueListHeader()
            Divider()
            if sections.isEmpty { IssuesNothingMatches(list: list) } else { IssueRows(sections: sections) }
          }
        } detail: {
          if let row = model.currentIssue {
            IssueDetail(row: row).id(row.id)
          } else {
            Text("Pick an issue").foregroundStyle(.secondary)
          }
        }
      }
    } else {
      ListSkeleton(title: "An open issue's title", caption: "owner/name#1234 · 2d", label: "Loading issues")
    }
  }
}

/// The error and rate limit banners. The list below keeps the issues from the last good poll.
private struct IssueBanners: View {
  @EnvironmentObject var model: BoardModel
  let list: IssueList

  var body: some View {
    if let text = list.rateLimitText {
      WarningBanner("\(text) Showing issues from \(list.polledAt.map(IssueList.clock) ?? "the last poll").")
    } else if let error = list.error {
      WarningBanner(error) { Button("Retry") { model.pollIssueSources() } }
    }
    if let text = list.sourceErrorText {
      WarningBanner(text) {
        Button("Edit Sources…") { model.openSettings(.issues) }
      }
    }
  }
}

/// Mine, Team, and All, the sort and grouping menu, and the button that opens Settings ▸ Issues.
private struct IssueListHeader: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    HStack(spacing: 6) {
      Picker("Show", selection: $model.issueScope) {
        ForEach(IssueScope.allCases, id: \.self) { Text($0.title).tag($0) }
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .help("Show issues assigned to you, your team's, or all of them")
      Menu {
        Picker("Sort", selection: $model.issueSort) {
          ForEach(IssueSort.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.inline)
        Toggle("Group by Repo", isOn: $model.issuesByRepo)
        if model.showsBacklogToggle { Toggle("Hide Backlog", isOn: $model.hidesBacklog) }
      } label: {
        Image(systemName: "arrow.up.arrow.down")
      }
      .menuIndicator(.hidden)
      .fixedSize()
      .help(
        model.showsBacklogToggle
          ? "Sort the issues, group them by repository, or hide the backlog"
          : "Sort the issues, or group them by repository"
      )
      .accessibilityLabel("Sort and group")
      Button {
        model.openSettings(.issues)
      } label: {
        Image(systemName: "gearshape")
      }
      .buttonStyle(.borderless)
      .help("Choose the sources, your team, and the start preset in Settings")
      .accessibilityLabel("Issue sources")
    }
    .padding(.horizontal, Design.listInset)
    .padding(.vertical, 8)
  }
}

/// The sections and their rows. j and k move around the ends, ↓ and ↑ stop at them, and Return starts the issue
/// with the last preset.
private struct IssueRows: View {
  @EnvironmentObject var model: BoardModel
  let sections: [IssueSection]

  var body: some View {
    let current = model.currentIssue?.id
    ListRows(list: .issues, jumps: model.issueJumps, current: { model.currentIssue?.id }) {
      model.moveIssue(by: $0, wrap: $1)
    } open: {
      if let row = model.currentIssue { model.startIssue(row) }
    } content: { focus in
      ForEach(sections) { section in
        let collapsed = model.collapsedIssueSections.contains(section.id)
        if section.id == IssueSection.backlogID { Divider().padding(.top, 6) }
        if let hidden = section.hiddenCount {
          header("Backlog hidden", count: hidden, collapsed: true) { model.showBacklog() }
            .help("Show the issues with a backlog label")
        } else {
          header(section.title, count: section.issues.count, collapsed: collapsed) {
            model.toggleIssueSection(section.id)
          }
        }
        if !collapsed {
          ForEach(section.issues) { row in
            IssueRow(row: row, current: row.id == current).id(row.id).rowTaps(focus)
          }
        }
      }
    }
  }

  private func header(_ title: String, count: Int, collapsed: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      ListSectionHeader(title: title, count: count, collapsed: collapsed).contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(ListSectionHeader.spoken(title: title, count: count, collapsed: collapsed))
  }
}

private struct IssueRow: View {
  @EnvironmentObject var model: BoardModel
  let row: ListedIssue
  let current: Bool

  var body: some View {
    let issue = row.issue
    let worked = row.bucket == .workedOn
    HStack(alignment: .top, spacing: 8) {
      VStack(alignment: .leading, spacing: 2) {
        Text(issue.title).fontWeight(.medium).lineLimit(2)
        Text([issue.ref, ago(Transcript.milliseconds(issue.updatedAt) ?? 0)].joined(separator: " · "))
          .secondaryCaption()
          .lineLimit(1)
        if !issue.labels.isEmpty {
          Text(issue.labels.joined(separator: " · ")).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
      }
      Spacer(minLength: 0)
      if let assignee = issue.assignees.first {
        Text(initials(assignee))
          .font(.caption2.bold())
          .frame(width: 22, height: 22)
          .background(Circle().fill(.quaternary))
          .help(issue.assignees.joined(separator: ", "))
      }
    }
    .opacity(worked || row.backlog ? 0.55 : 1)
    .listRowChrome(current: current)
    .onTapGesture {
      model.issueFocus = row.id
      if worked, let session = row.session { model.selection = session }
    }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(current ? .isSelected : [])
  }

  private func initials(_ login: String) -> String {
    let parts = login.split(whereSeparator: { $0 == "-" || $0 == "_" })
    return String(parts.prefix(2).compactMap(\.first)).uppercased()
  }
}

/// The selected issue: its title, labels, assignees, body, and Start.
private struct IssueDetail: View {
  @EnvironmentObject var model: BoardModel
  let row: ListedIssue

  var body: some View {
    let issue = row.issue
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        Text(issue.title).font(.title3.bold()).textSelection(.enabled)
        HStack(spacing: 8) {
          if let url = URL(string: issue.url) {
            Link(destination: url) { Text(verbatim: issue.ref) }
          }
          Text(verbatim: ages(opened: issue.createdAt, updated: issue.updatedAt).joined(separator: " · "))
            .foregroundStyle(.secondary)
        }
        .font(.caption)
        if !issue.labels.isEmpty || !issue.assignees.isEmpty {
          Text(
            (issue.labels + issue.assignees.map { "@\($0)" }).joined(separator: " · ")
          )
          .secondaryCaption()
        }
        if row.bucket == .workedOn, let session = row.session {
          Button("Open Session") { model.selection = session }
        } else {
          IssueStart(row: row)
        }
        // A failed start can leave a session, so the error also shows on an issue that is worked on.
        if let error = model.issueErrors[row.id] {
          StartRefusal(error: error, repo: row.bucket == .workedOn ? nil : issue.repo) {
            model.cloneAndStart(row)
          } start: {
            model.startIssue(row, on: .mac(folder: $0))
          }
        }
      }
      .padding(12)
      .announcesRefusal(model.issueErrors[row.id])
      Divider()
      ScrollView {
        if issue.body.isEmpty {
          Text("No description").foregroundStyle(.secondary).padding(12)
        } else {
          MarkdownView(text: issue.body).padding(12)
            // A bare #N in a GitLab issue names a GitLab issue, which InlineText can't link yet.
            .environment(\.referenceRepo, issue.host == nil ? issue.repo : nil)
            .outsideTextLinks()
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }
}

/// The Start split button, its menu, and the group popup.
struct IssueStart: View {
  @EnvironmentObject var model: BoardModel
  let row: ListedIssue

  var body: some View {
    let starting = model.startingIssues.contains(row.id)
    let devboxes = model.devboxes(for: row)
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 8) {
        PresetStartButton(noun: "issue", alsoOffers: devboxes.isEmpty ? nil : "your devbox") {
          model.startIssue(row, preset: $0)
        } more: { current in
          StartDevboxItems(devboxes: devboxes) { model.startIssue(row, on: $0) }
          Divider()
          Button("Edit the Prompt First…") {
            if let current { model.editIssuePrompt(row, preset: current) }
          }
          Button("Make a Follow-up Instead") { model.followUpIssue(row) }
          Button("Not Mine") { model.dismissIssue(row) }
        }
        .disabled(starting || model.issuePreset == nil)
        ProjectPicker(
          selection: Binding(get: { model.issueGroup(row) }, set: { model.issueGroupPicks[row.id] = $0 })
        )
        .fixedSize()
        if starting { ProgressView().controlSize(.small) }
      }
      if !model.trustsIssue(row) {
        Text(
          "Starts in manual mode, because \(row.issue.author.map { "@\($0)" } ?? "an unknown author") isn't you or on your team."
        )
        .secondaryCaption()
      }
    }
  }
}

/// The split button that starts a session with the last preset, and its menu of the other presets and `more`. The
/// presets and the last one used are the same for every list.
struct PresetStartButton<More: View>: View {
  @EnvironmentObject var model: BoardModel
  /// Read only so the button's title follows a Start from the list.
  @AppStorage(BoardModel.lastIssuePresetKey) private var lastPreset = ""
  /// What the session works on, for the help.
  let noun: String
  /// Whether the button starts with a prompt that is no preset. The menu then offers every preset.
  var ownPrompt = false
  /// What `more` adds to the menu, for the help, or nil.
  var alsoOffers: String?
  /// Starts with the preset that the menu names, or with the button's own for nil.
  let start: (IssuePreset?) -> Void
  @ViewBuilder let more: (_ current: IssuePreset?) -> More

  var body: some View {
    let presets = model.issueList?.presets ?? []
    let current =
      ownPrompt ? nil : IssuePreset.choose(presets, last: lastPreset, default: model.issueList?.defaultPreset)
    Menu {
      ForEach(presets.filter { $0.name != current?.name }, id: \.name) { preset in
        Button("Start: \(preset.name)") { start(preset) }
      }
      more(current)
    } label: {
      Label(current.map { "Start: \($0.name)" } ?? "Start", systemImage: "play.fill")
    } primaryAction: {
      start(nil)
    }
    .fixedSize()
    .shortcut(.startIssueSession)
    .help(
      (ownPrompt
        ? "Start a session on the \(noun) (\(AppShortcut.startIssueSession.glyphs)). The arrow offers your presets"
        : "Start a session on the \(noun) with this preset (\(AppShortcut.startIssueSession.glyphs)). The arrow offers the others")
        + (alsoOffers.map { " and \($0)" } ?? "")
    )
  }
}

/// sbd's refusal of a Start, with the Clone and Choose Folder buttons when it found no checkout of `repo`.
struct StartRefusal: View {
  let error: String
  let repo: String?
  let clone: () -> Void
  /// Starts in the chosen folder.
  let start: (String) -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(error).foregroundStyle(.red).font(.caption).textSelection(.enabled)
      if let repo, error.contains(Followup.missingCheckout) {
        MissingCheckoutActions(repo: repo, clone: clone, start: start)
      }
    }
  }
}

/// The popup that picks a new session's project, with no project first.
struct ProjectPicker: View {
  @EnvironmentObject var model: BoardModel
  let selection: Binding<String?>

  var body: some View {
    Picker("Project", selection: selection) {
      Text(BoardRows.ungroupedTitle).tag(String?.none)
      ForEach(model.groups) { Text($0.name).tag(Optional($0.id)) }
    }
  }
}

/// The buttons after a Start that found no checkout of `repo`: clone it, or choose its folder and start there.
struct MissingCheckoutActions: View {
  let repo: String
  let clone: () -> Void
  /// Starts in the chosen folder.
  let start: (String) -> Void

  var body: some View {
    HStack(spacing: Spacing.small) {
      Button("Clone \(repo)", action: clone)
      Button("Choose Folder…") {
        if let path = chooseFolder(message: "Choose the checkout of \(repo)") { start(path) }
      }
    }
  }
}

/// After a Start, offers to open the new session for 8 seconds.
private struct StartedIssueNotice: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    if let started = model.startedIssue {
      HStack(spacing: 12) {
        Text("Started \(started.name)")
        Button("Open Session") {
          model.startedIssue = nil
          model.selection = started.session
        }
        Button {
          model.startedIssue = nil
        } label: {
          Image(systemName: "xmark")
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Dismiss")
      }
      .padding(10)
      .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
      .shadow(radius: 4)
      .padding(16)
      .task(id: started) {
        AccessibilityNotification.Announcement("Started \(started.name)").post()
        try? await Task.sleep(for: .seconds(8))
        if model.startedIssue == started { model.startedIssue = nil }
      }
    }
  }
}

/// The empty state when no issue matches the scope.
private struct IssuesNothingMatches: View {
  @EnvironmentObject var model: BoardModel
  let list: IssueList

  var body: some View {
    let teamUnassigned = model.issues.filter { $0.bucket == .teamUnassigned && !$0.backlog }.count
    let checked =
      list.polledAt.map { "\(list.sources.count) sources checked \(ago($0)) ago." }
      ?? "Checking \(list.sources.count) sources."
    VStack(spacing: 8) {
      Text(model.issueScope == .mine ? "Nothing assigned to you." : "No open issues.").font(.headline)
      Text(checked).foregroundStyle(.secondary)
      if model.issueScope == .mine, teamUnassigned > 0 {
        Text("Team has \(teamUnassigned) unassigned.").foregroundStyle(.secondary)
        Button("Show Team") { model.issueScope = .team }
      }
    }
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}
