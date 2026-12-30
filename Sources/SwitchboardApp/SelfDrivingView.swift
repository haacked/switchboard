import AppKit
import SwiftUI
import SwitchboardCore

/// PostHog's self-driving inbox reports for the configured teams, with the current report's summary and its actions
/// on the right.
struct SelfDrivingView: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    VStack(spacing: 0) {
      if let list = model.selfDrivingList {
        SelfDrivingBanner(list: list)
        if let line = Self.claimsToReleaseLine(list.claimsToRelease) {
          Label(line, systemImage: "exclamationmark.triangle")
            .secondaryCaption()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Design.listInset)
            .padding(.vertical, Spacing.xSmall)
            .help("sbd tries the release again until PostHog accepts it")
          Divider()
        }
      }
      content
    }
    .onAppear {
      model.refreshSelfDriving(olderThan: 60)
      model.loadHosts()
    }
  }

  /// The line above the list for the claims that sbd still has to release, or nil when none waits. It shows in every
  /// state of the view, because a refused key is one reason that a release waits.
  static func claimsToReleaseLine(_ count: Int?) -> String? {
    guard let count, count > 0 else { return nil }
    return count == 1 ? "1 claim waits to be released" : "\(count) claims wait to be released"
  }

  /// Who holds a report that Start did not claim. The line says how long they have held it when PostHog sent the time.
  static func holderLine(_ holder: ReportHolder, now: Int64) -> String {
    holderLine(name: holder.name, sinceMs: holder.sinceMs, now: now)
  }

  static func holderLine(
    name: String, isYou: Bool = false, of noun: String = "report", sinceMs: Int64?, now: Int64
  ) -> String {
    let who = isYou ? "You (\(name))" : name
    guard let sinceMs else { return "\(who) \(isYou ? "hold" : "holds") this \(noun)" }
    return "\(who) \(isYou ? "have" : "has") worked on this \(noun) since \(ago(sinceMs, now: now)) ago"
  }

  /// The Take Over confirmation's text: the holder, the time, and PostHog's notice to the holder.
  static func takeOverQuestion(_ holder: ReportHolder, now: Int64) -> String {
    "\(holderLine(holder, now: now)). PostHog notifies \(holder.name) when you take it over."
  }

  @ViewBuilder private var content: some View {
    if let list = model.selfDrivingList, list.polledAt != nil || list.error != nil {
      if let error = list.error, error.code != .other, list.reports.isEmpty {
        ScrollView {
          SelfDrivingKeySetup(list: list).frame(maxWidth: 520).padding(Spacing.xLarge)
        }
        .frame(maxWidth: .infinity)
      } else {
        let reports = model.shownReports
        ListDetailSplit(widthKey: "listWidth.selfDriving") {
          VStack(spacing: 0) {
            SelfDrivingListHeader(list: list, count: reports.count)
            Divider()
            if reports.isEmpty { NoReports(list: list) } else { ReportRows(reports: reports) }
          }
        } detail: {
          if let report = model.currentReport {
            ReportDetail(report: report).id(report.id)
          } else {
            Text("Pick a report").foregroundStyle(.secondary)
          }
        }
      }
    } else {
      ListSkeleton(title: "P1 A self-driving report's title", caption: "owner/name · 2d", label: "Loading reports")
    }
  }
}

/// The last read's error. The list below keeps the reports from the last good read.
private struct SelfDrivingBanner: View {
  @EnvironmentObject var model: BoardModel
  let list: SelfDrivingList

  var body: some View {
    if let error = list.error {
      if error.code == .other {
        WarningBanner(error.message) {
          Button("Retry") { model.refreshSelfDriving(olderThan: 0) }.disabled(list.reading)
        }
      } else if !list.reports.isEmpty {
        WarningBanner(error.message) { Button("Set Up Key…") { model.openSettings(.selfDriving) } }
      }
    }
  }
}

/// The title, the counts, the read's progress, the flags filter, refresh, and the link to PostHog's inbox.
private struct SelfDrivingListHeader: View {
  @EnvironmentObject var model: BoardModel
  let list: SelfDrivingList
  let count: Int

  var body: some View {
    let urgent = model.urgentReportCount
    HStack(spacing: 6) {
      Text("Self-driving").font(.headline)
      if count > 0 { Text("\(count)").monospacedDigit().foregroundStyle(.secondary) }
      if urgent > 0 {
        Text("\(urgent)").monospacedDigit().pill(.red, filled: true)
          .help("\(urgent) of the shown reports are P0 or P1")
          .accessibilityLabel("\(urgent) P0 or P1")
      }
      Spacer(minLength: Spacing.xSmall)
      if list.reading { ProgressView().controlSize(.small).accessibilityLabel("Reading the reports") }
      Toggle("flags", isOn: $model.selfDrivingFlagsOnly)
        .toggleStyle(.button)
        .controlSize(.small)
        .help("Show only the reports tagged \(list.tags.joined(separator: ", "))")
      ListRefreshButton(reading: list.reading, help: "Read the reports from PostHog again") {
        model.refreshSelfDriving(olderThan: 0)
      }
      if let url = URL(string: list.inboxURL) {
        Link(destination: url) { Image(systemName: "arrow.up.right.square") }
          .help("Open the inbox in PostHog")
          .accessibilityLabel("Open the inbox in PostHog")
      }
    }
    .padding(.horizontal, Design.listInset)
    .padding(.vertical, Spacing.small)
  }
}

/// The rows. j and k move around the ends, and ↓ and ↑ stop at them. Return does nothing, because a Run makes a
/// cloud task. A Run takes a click on Run in PostHog.
private struct ReportRows: View {
  @EnvironmentObject var model: BoardModel
  let reports: [InboxReport]

  var body: some View {
    let current = model.currentReport?.id
    ListRows(list: .selfDriving, jumps: model.reportJumps, current: { model.currentReport?.id }) {
      model.moveReport(by: $0, wrap: $1)
    } open: {
    } content: { focus in
      ForEach(reports) { report in
        ReportRow(report: report, current: report.id == current).id(report.id).rowTaps(focus)
      }
    }
  }
}

private struct ReportRow: View {
  @EnvironmentObject var model: BoardModel
  let report: InboxReport
  let current: Bool

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
      PriorityBadge(priority: report.priority)
      VStack(alignment: .leading, spacing: 2) {
        Text(report.title)
          .fontWeight(.medium)
          .foregroundStyle(report.isSuggestedReviewer ? .primary : .secondary)
          .lineLimit(2)
        Text(report.repoAndAge.joined(separator: " · "))
          .secondaryCaption()
          .lineLimit(1)
      }
      Spacer(minLength: 0)
    }
    .listRowChrome(current: current)
    .onTapGesture { model.reportFocus = report.id }
    .help(
      [report.summaryLead, report.tags.isEmpty ? nil : report.tags.joined(separator: ", ")].compactMap { $0 }
        .joined(separator: "\n\n")
    )
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(current ? .isSelected : [])
  }
}

/// A report's priority on a tint of its color: P0 and P1 red, P2 yellow, P3 blue, and P4 or none gray. The text stays
/// primary, because yellow text is hard to read on a light background.
private struct PriorityBadge: View {
  let priority: String?

  var body: some View {
    Text(priority ?? "P?")
      .monospacedDigit()
      .pill(Self.color(priority), plainText: true)
      .accessibilityLabel(priority.map { "Priority \($0)" } ?? "No priority")
  }

  static func color(_ priority: String?) -> Color {
    switch priority {
    case "P0", "P1": .red
    case "P2": .yellow
    case "P3": .blue
    default: .secondary
    }
  }
}

/// The current report: its header, its summary as Markdown, who claimed it, and the footer with its actions.
struct ReportDetail: View {
  @EnvironmentObject var model: BoardModel
  let report: InboxReport

  var body: some View {
    let detail = model.reportDetails[report.id]
    let loaded = try? detail?.get()
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
          PriorityBadge(priority: report.priority)
          Text(SelfDriving.plainTitle(report.title)).font(.title3.bold()).textSelection(.enabled)
        }
        Text(verbatim: facts(loaded).joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
        if !report.tags.isEmpty {
          Text(verbatim: report.tags.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
        }
        if let loaded, let claim = Self.claim(loaded) {
          HStack(spacing: Spacing.small) {
            Text(claim)
            if let pr = loaded.implementationPRURL, let url = URL(string: pr) {
              Link("Pull Request", destination: url)
            }
          }
          .font(.caption)
        }
      }
      .padding(Spacing.medium)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: Spacing.small) {
          if case .failure(let error) = detail {
            Text(error.description).font(.caption).foregroundStyle(.red).textSelection(.enabled)
          }
          if let loaded, !loaded.summary.isEmpty {
            MarkdownView(text: loaded.summary)
          } else if let lead = report.summaryLead, !lead.isEmpty {
            Text(lead).textSelection(.enabled)
          }
          if detail == nil { ProgressView().controlSize(.small).accessibilityLabel("Loading the report") }
        }
        .padding(Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      Divider()
      ReportFooter(report: report).padding(Spacing.medium)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .task(id: report.id) { model.loadReport(report.id) }
    // This covers the summary and the header's Pull Request link.
    .outsideTextLinks()
  }

  private func facts(_ detail: InboxReportDetail?) -> [String] {
    var parts = report.repoAndAge
    if let n = detail?.signalCount { parts.append(n == 1 ? "1 signal" : "\(n) signals") }
    return parts
  }

  /// The line that says who works on a claimed report, or nil for an unclaimed one.
  static func claim(_ detail: InboxReportDetail) -> String? {
    guard let state = detail.workState, state != "unclaimed" else { return nil }
    let who = detail.assignee.map { "Claimed by \($0)" } ?? "Claimed"
    return "\(who) · \(state.replacingOccurrences(of: "_", with: " "))"
  }
}

/// Open in PostHog, then the report's actions: Start Session with its project and its devbox menu, Run in PostHog,
/// their progress, Open Session or Open Run once one went through, the holder with Take Over… when someone holds the
/// report, and sbd's refusal with Clone and Choose Folder for a missing checkout.
struct ReportFooter: View {
  @EnvironmentObject var model: BoardModel
  let report: InboxReport

  var body: some View {
    let action = model.reportActions[report.id]
    let showsStart = model.showsStart(for: report.id)
    let session = model.openSession(for: report.id)
    VStack(alignment: .leading, spacing: 6) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: Spacing.small) {
          openInPostHog
          Spacer(minLength: Spacing.small)
          actions(action, session: session, showsStart: showsStart)
        }
        VStack(alignment: .trailing, spacing: 6) {
          HStack {
            openInPostHog
            Spacer(minLength: 0)
          }
          HStack(spacing: Spacing.small) { actions(action, session: session, showsStart: showsStart) }
        }
      }
      if showsStart {
        Text("Starts in manual mode, because PostHog wrote this report from collected signals.").secondaryCaption()
      }
      if let line = model.reportHolderLine(for: report.id, now: nowMs()) {
        HStack(spacing: Spacing.small) {
          Text(line).font(.caption).textSelection(.enabled)
          if let holder = model.takeoverHolder(for: report.id) {
            Button("Take Over…") { model.confirmingTakeover = report }
              .help("Ask before taking the report over. PostHog notifies \(holder.name)")
          }
        }
      }
      if let message = action?.message {
        Text(message)
          .font(.caption)
          .foregroundStyle(.red)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
        if model.offersCheckout(for: report.id), let slug = report.repoSlug {
          let takeover = model.failedTakeover(of: report.id)
          MissingCheckoutActions(repo: slug) {
            model.cloneAndStartReport(report, takeoverClaimId: takeover)
          } start: {
            model.startReportSession(report, on: .mac(folder: $0), takeoverClaimId: takeover)
          }
        }
      }
    }
    // The holder line names the time since the claim, so the announcement follows the action and not the text.
    .onChange(of: action) {
      if let text = action?.announcement(now: nowMs()) { AccessibilityNotification.Announcement(text).post() }
    }
    .confirmationDialog(
      "Take over this report?",
      isPresented: Binding(
        get: { model.confirmingTakeover?.id == report.id }, set: { if !$0 { model.confirmingTakeover = nil } }),
      titleVisibility: .visible
    ) {
      Button("Take Over") {
        model.confirmTakeover(of: report) { chooseCheckout() }
      }
      Button("Cancel", role: .cancel) { model.cancelTakeover() }
    } message: {
      if let holder = model.takeoverHolder(for: report.id) {
        Text(SelfDrivingView.takeOverQuestion(holder, now: nowMs()))
      }
    }
  }

  @ViewBuilder private var openInPostHog: some View {
    if let url = URL(string: report.posthogURL) {
      Button("Open in PostHog") { NSWorkspace.shared.open(url) }
    }
  }

  @ViewBuilder private func actions(_ action: ReportAction?, session: String?, showsStart: Bool) -> some View {
    if let session {
      Button("Open Session") { model.selection = session }
        .buttonStyle(.borderedProminent)
        .help("Show the session that works on the report")
    } else {
      switch action {
      case .ran(let started):
        if let url = URL(string: started.taskURL) {
          Button("Open Run") { NSWorkspace.shared.open(url) }
            .buttonStyle(.borderedProminent)
            .help("Open the cloud task that the run started")
        }
      case .starting:
        ProgressView().controlSize(.small)
        Button("Starting…") {}.disabled(true)
      case .sessionStarted, .held, .failed, nil:
        if showsStart {
          ProjectPicker(
            selection: Binding(get: { model.reportGroup(report) }, set: { model.reportGroupPicks[report.id] = $0 })
          )
          .labelsHidden()
          .frame(maxWidth: 160)
          .help("The project of the new session")
          startButton
          Button("Run in PostHog") { model.runReport(report) }
            .help("Start PostHog's cloud agent on the report. Each run makes a new cloud task")
        }
      }
    }
  }

  /// Starts the session on this Mac. With a devbox in config.json, its arrow opens the devbox menu.
  @ViewBuilder private var startButton: some View {
    let title = model.reportNeedsFolder(report) ? "Start Session in…" : "Start Session"
    let help =
      model.reportNeedsFolder(report)
      ? "The report names no repository. Choose the checkout to work in"
      : "Claim the report in PostHog and start a session on it in a new worktree"
    let devboxes = ReportDevbox.choices(for: report, hosts: model.hosts)
    if devboxes.isEmpty {
      Button(title) { startOnMac() }
        .buttonStyle(.borderedProminent)
        .help(help)
    } else {
      Menu(title) {
        ForEach(devboxes, id: \.host) { devbox in
          Button(devbox.title) { model.startReportSession(report, on: .devbox(host: devbox.host)) }
            .disabled(devbox.refusal != nil)
          if let refusal = devbox.refusal { Text(refusal) }
        }
      } primaryAction: {
        startOnMac()
      }
      .fixedSize()
      .help("\(help). The arrow offers your devbox")
    }
  }

  private func startOnMac() {
    guard model.reportNeedsFolder(report) else { return model.startReportSession(report) }
    if let path = chooseCheckout() { model.startReportSession(report, on: .mac(folder: path)) }
  }
}

/// The empty list: no report to work on, or none with the filter's tags.
private struct NoReports: View {
  @EnvironmentObject var model: BoardModel
  let list: SelfDrivingList

  var body: some View {
    let hidden = list.reports.count
    VStack(spacing: Spacing.small) {
      Text("No reports to work on.").font(.headline)
      if let polled = list.polledAt { Text("Read \(ago(polled)) ago.").foregroundStyle(.secondary) }
      if model.selfDrivingFlagsOnly, hidden > 0 {
        Text(
          hidden == 1 ? "1 report has none of the filter's tags." : "\(hidden) reports have none of the filter's tags."
        )
        .foregroundStyle(.secondary)
        Button("Show All") { model.selfDrivingFlagsOnly = false }
      }
    }
    .multilineTextAlignment(.center)
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }
}

/// The list's empty state while the key fails: what the last read says, and the way to Settings ▸ Self-driving.
struct SelfDrivingKeySetup: View {
  @EnvironmentObject var model: BoardModel
  let list: SelfDrivingList?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(Self.status(list)).font(.headline)
      if let error = list?.error, error.code != .noKey {
        Text(error.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
      }
      Text(
        "Paste a PostHog personal API key in Settings ▸ Self-driving. It checks the key and saves it to your login Keychain."
      )
      HStack(spacing: Spacing.small) {
        Button("Open Settings…") { model.openSettings(.selfDriving) }
        Button("Try Again") { model.refreshSelfDriving(olderThan: 0) }
          .disabled(list?.reading ?? true)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  /// What the last read says about the key.
  static func status(_ list: SelfDrivingList?) -> String {
    guard let list else { return "sbd hasn't answered yet." }
    switch list.error?.code {
    case .noKey: return "The login Keychain has no PostHog key."
    case .refused: return "PostHog refused the key."
    case .scope: return "The PostHog key is missing a scope."
    case .other, .claimConflict, .claimGone: return "The last read of PostHog failed."
    case nil: return list.polledAt == nil ? "sbd hasn't read PostHog yet." : "The key works."
    }
  }
}

extension InboxReport {
  /// The repo and the age, which the row's subtitle and the detail's facts start with.
  fileprivate var repoAndAge: [String] { [repoSlug, createdMs.map { ago($0) }].compactMap { $0 } }
}
