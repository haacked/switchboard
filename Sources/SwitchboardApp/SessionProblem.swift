import SwiftUI
import SwitchboardCore

/// Something that keeps a session from finishing, which its header shows as a colored chip.
struct SessionProblem: Equatable, Identifiable {
  enum Kind: String { case checks, conflict, queue, wait, host }

  enum Tone {
    case failed, warning

    var colors: ProblemTone { self == .failed ? .failed : .warning }
    var icon: String { self == .failed ? "xmark" : "exclamationmark.triangle" }
  }

  var kind: Kind
  var tone: Tone
  /// The chip's few words.
  var title: String
  /// The popover's sentence.
  var detail: String
  /// What the popover lists under the sentence, such as the failed checks.
  var names: [String] = []
  var link: Link?
  /// The overdue waits, which the popover shows with their buttons.
  var waits: [String] = []

  struct Link: Equatable {
    var title: String
    var url: URL
  }

  var id: Kind { kind }
}

extension SessionInfo {
  /// The longest check or host name that a chip shows whole.
  static let chipNameMax = 32

  /// The session's problems, in the order that the header shows them.
  func problems(now: Int64) -> [SessionProblem] {
    pullRequestProblems + [overdueWait(now: now), disconnectedHost].compactMap { $0 }
  }

  /// A docket row shows the PR that docket reviews and ignores its own `pr`. A merged or closed PR keeps the state that
  /// it ended with.
  private var pullRequestProblems: [SessionProblem] {
    guard session.docket == nil, let pr = session.pr, pr.state == .open else { return [] }
    return [failedChecks(pr), conflict(pr), queue(pr)].compactMap { $0 }
  }

  private func failedChecks(_ pr: PRSummary) -> SessionProblem? {
    guard let failure = pr.checkFailure else { return nil }
    let link =
      pr.gitlabHost != nil
      ? openPR(pr)
      : pr.link.map { SessionProblem.Link(title: "Open Checks", url: $0.appendingPathComponent("checks")) }
    switch failure {
    case .cancelled:
      return SessionProblem(
        kind: .checks, tone: .warning, title: "Checks cancelled",
        detail: "Checks on #\(pr.number) were cancelled. It can't merge until they run again.", link: link)
    case .failed(let names):
      let title =
        switch names.count {
        case 0: "Checks failed"
        case 1: "\(Self.shortened(names[0])) failed"
        default: "\(names.count) checks failed"
        }
      return SessionProblem(
        kind: .checks, tone: .failed, title: title,
        detail: names.isEmpty ? "Checks failed on #\(pr.number)." : "Failed on #\(pr.number):", names: names,
        link: link)
    }
  }

  private func conflict(_ pr: PRSummary) -> SessionProblem? {
    guard pr.mergeable == .conflicting else { return nil }
    return SessionProblem(
      kind: .conflict, tone: .warning, title: "Conflict",
      detail: "#\(pr.number) conflicts with \(pr.base ?? "its base"). It can't merge until the conflicts are resolved.",
      link: openPR(pr))
  }

  private func queue(_ pr: PRSummary) -> SessionProblem? {
    guard let problem = pr.queueProblem else { return nil }
    let title: String
    let detail: String
    var names: [String] = []
    switch problem {
    case .removed:
      title = "Removed from the merge queue"
      let label = pr.queueLabel.map { " (\($0))" } ?? ""
      detail = "Trunk removed #\(pr.number) from its queue\(label)."
    case .failing:
      title = "Failing in the merge queue"
      detail = "#\(pr.number) failed its tests in Trunk's queue. It waits for the PRs ahead of it to finish theirs."
    case .held(let checks):
      title = "Merge queue blocked"
      detail = "Trunk holds #\(pr.number) until its required checks pass:"
      names = checks
    }
    return SessionProblem(
      kind: .queue, tone: .failed, title: title, detail: detail, names: names, link: openPR(pr))
  }

  private func openPR(_ pr: PRSummary) -> SessionProblem.Link? {
    pr.link.map { SessionProblem.Link(title: pr.gitlabHost == nil ? "Open PR" : "Open MR", url: $0) }
  }

  /// sbd resolves no wait of a session that is marked Done.
  private func overdueWait(now: Int64) -> SessionProblem? {
    let overdue = session.markedDone ? [] : session.waits.filter { $0.isOverdue(now: now) }
    guard let first = overdue.first else { return nil }
    // The header redraws once a minute, so a count of seconds would be out of date.
    return SessionProblem(
      kind: .wait, tone: .warning,
      title: overdue.count == 1
        ? "Wait overdue by \(ago(min(first.recheck ?? now, now - 60_000), now: now))"
        : "\(overdue.count) waits overdue",
      detail: overdue.map(\.overdueLine).joined(separator: "\n"), waits: overdue.map(\.id))
  }

  /// A link that connects, or a host that sbd prepares, becomes ready without the user. sbd closes the link of an idle
  /// host, and opens it again for the next message.
  private var disconnectedHost: SessionProblem? {
    guard !session.linkUp, session.link != .connecting, session.preparing != true, session.state != .done,
      session.link != .disconnected || session.live,
      let host = HostBadge.shown(session)
    else { return nil }
    let state = (session.link ?? .disconnected).rawValue
    return SessionProblem(
      kind: .host, tone: .failed, title: "\(Self.shortened(host.place)) \(state)", detail: host.help)
  }

  /// A long name keeps its start and its end, because the checks of one workflow share their start.
  private static func shortened(_ name: String) -> String {
    guard name.count > chipNameMax else { return name }
    let half = (chipNameMax - 1) / 2
    return "\(name.prefix(half))…\(name.suffix(half))"
  }
}

/// A problem in its color. A click opens a popover that explains it.
struct ProblemChip: View {
  let session: SessionSummary
  let problem: SessionProblem
  @State private var showing = false

  var body: some View {
    Button {
      showing = true
    } label: {
      HStack(spacing: Spacing.xSmall) {
        Image(systemName: problem.tone.icon).imageScale(.small).accessibilityHidden(true)
        Text(verbatim: problem.title).lineLimit(1)
      }
      .font(TypeScale.secondary.font.weight(.medium))
      .padding(.horizontal, Spacing.small)
      .frame(height: 20)
      .foregroundStyle(problem.tone.colors.text)
      .background(problem.tone.colors.background, in: RoundedRectangle(cornerRadius: Radius.small))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(([problem.detail] + problem.names).joined(separator: "\n"))
    .accessibilityLabel(problem.title)
    .accessibilityHint("Shows the problem")
    .clickAnchor("problem-\(problem.kind.rawValue)")
    .popover(isPresented: $showing, arrowEdge: .bottom) { ProblemPopover(session: session, problem: problem) }
  }
}

struct ProblemPopover: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let problem: SessionProblem

  var body: some View {
    VStack(alignment: .leading, spacing: Spacing.small) {
      if problem.waits.isEmpty {
        Text(verbatim: problem.detail).fixedSize(horizontal: false, vertical: true)
        if !problem.names.isEmpty {
          ScrollView {
            VStack(alignment: .leading, spacing: Spacing.xSmall) {
              ForEach(Array(problem.names.enumerated()), id: \.offset) { Text(verbatim: $1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxHeight: 200)
          .fixedSize(horizontal: false, vertical: true)
        }
        if let link = problem.link { Link(link.title, destination: link.url).linkText() }
      } else {
        WaitPanel(store: model.references, session: session, item: session.id, ids: problem.waits)
      }
    }
    .textSelection(.enabled)
    .padding(Spacing.medium)
    .frame(width: 340, alignment: .leading)
    // The popover would inherit the header's caption font and secondary style.
    .font(.body)
    .foregroundStyle(.primary)
  }
}
