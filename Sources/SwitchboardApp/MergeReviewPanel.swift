import SwiftUI
import SwitchboardCore

/// The "Before you merge" section of a Ready to merge card: one line per
/// review row with a green or amber icon, and a disclosure where the row has
/// more to show. Rows start closed, except that the threads row starts open
/// when a thread holds one of the session's drafts or calls, or when Address
/// can fix a thread. The threads row opens again when a thread takes a new
/// draft from the Drafts section, so that the draft stays in view. It also
/// opens when a thread becomes covered, so that the Evaluate and Address buttons
/// stay in view. Anyone who can comment on the PR wrote the bodies and
/// excerpts. They draw as plain text. Their links open only over https.
struct MergeReviewPanel: View {
  let session: SessionSummary
  let item: TriageItem
  let review: MergeReview
  /// The numbers of the drafts that the shown threads hold.
  let held: Set<Int>
  @State private var open: Set<MergeReview.Row>
  /// SwiftUI can drop the state of a closed row's content, so the panel holds the picks.
  @State private var picks = ThreadPicks()

  init(session: SessionSummary, item: TriageItem, review: MergeReview, held: Set<Int>) {
    self.session = session
    self.item = item
    self.review = review
    self.held = held
    _open = State(initialValue: Self.startsOpen(review, held: held) ? [.threads] : [])
  }

  /// Whether the threads row starts open: a shown thread holds a draft or the session's call, or the flow covers
  /// a thread. The Action section leaves the Evaluate and Address options to this row, so they must be in view.
  static func startsOpen(_ review: MergeReview, held: Set<Int>) -> Bool {
    !held.isEmpty || !review.covered.isEmpty || review.threads?.shown.contains { $0.call != nil } == true
  }

  /// Whether a change to the drafts the threads hold, or to the covered threads, opens the threads row. A rule
  /// item keeps its ref when a poll adds a thread, so the panel isn't rebuilt and `startsOpen` doesn't run again.
  /// Only an added id opens the row, so a row the user closed stays closed when ids leave.
  static func opensThreads<ID: Hashable>(_ old: Set<ID>, _ new: Set<ID>) -> Bool {
    !new.isSubset(of: old)
  }

  /// A green checkmark, or the warning callout's icon and color.
  static func icon(amber: Bool) -> (name: String, color: Color) {
    guard amber else { return ("checkmark.circle.fill", .green) }
    let style = CalloutView.style(.warning)
    return (style.icon, style.color)
  }

  /// The URL to open, or nil unless it is https.
  static func link(_ url: String?) -> URL? { url.flatMap(URL.init(httpsOnly:)) }

  /// The drafts that `thread` holds, in the item's order.
  static func drafts(_ thread: MergeReview.Thread, in item: TriageItem) -> [InboxDraft] {
    item.drafts.filter { thread.drafts.contains($0.number) }
  }

  /// VoiceOver can't see the icon's color, so the label says whether the row needs a look.
  static func accessibilityLabel(_ line: MergeReview.Line) -> String {
    "\(line.amber ? "Needs a look" : "OK"): \(line.title)"
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      SectionTitle(text: "Before you merge")
      ForEach(review.lines, id: \.row) { row($0) }
    }
    .onChange(of: held) { old, new in
      if Self.opensThreads(old, new) { open.insert(.threads) }
    }
    .onChange(of: review.coveredIDs) { old, new in
      if Self.opensThreads(old, new) { open.insert(.threads) }
    }
  }

  @ViewBuilder
  private func row(_ line: MergeReview.Line) -> some View {
    if line.details.isEmpty {
      header(line)
    } else {
      DisclosureGroup(isExpanded: $open.contains(line.row)) {
        content(line).padding(.top, 6)
      } label: {
        header(line)
      }
    }
  }

  private func header(_ line: MergeReview.Line) -> some View {
    let icon = Self.icon(amber: line.amber)
    return HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: icon.name).foregroundStyle(icon.color)
      Text(verbatim: line.title).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Self.accessibilityLabel(line))
  }

  private func content(_ line: MergeReview.Line) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      switch line.row {
      case .approval:
        if let text = review.approvalNote { Self.note(text) }
        ForEach(Array(review.approvals.enumerated()), id: \.offset) { ApprovalRow(approval: $1) }
      case .threads:
        ThreadsSection(session: session, item: item, review: review, picks: $picks)
      case .reviewers, .testPlan:
        ForEach(Array(line.details.enumerated()), id: \.offset) { Self.note($1) }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  static func note(_ text: String) -> some View {
    InlineText(plain: text, links: false).font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .textSelection(.enabled)
  }
}

/// The review threads that the user checked for Address to fix, by root id.
/// The panel is rebuilt for each new ref, so the picks start at the legit
/// threads. When a poll changes the covered threads, each thread that stays
/// covered keeps the user's choice, and a newly covered thread starts checked
/// when its call is legit.
struct ThreadPicks: Equatable {
  private var covered: Set<Int64> = []
  private(set) var ids: Set<Int64> = []

  init() {}

  func on(_ item: TriageItem) -> ThreadPicks {
    let covered = item.review?.coveredIDs ?? []
    var picks = ThreadPicks()
    picks.covered = covered
    picks.ids = ids.intersection(covered).union((item.review?.defaultPicks ?? []).subtracting(self.covered))
    return picks
  }

  /// Checks or unchecks a covered thread. sbd refuses an id that is not covered, so other ids change nothing.
  mutating func toggle(_ id: Int64) {
    guard covered.contains(id) else { return }
    if ids.remove(id) == nil { ids.insert(id) }
  }

  /// What Address does with these picks, such as "Fixes 2, drafts a decline for 1".
  func preview(in review: MergeReview) -> String {
    let covered = review.coveredIDs
    let fix = covered.intersection(ids).count
    let decline = covered.count - fix
    switch (fix, decline) {
    case (0, 0): return ""
    case (_, 0): return "Fixes \(fix)"
    case (0, _): return "Drafts a decline for \(decline)"
    default: return "Fixes \(fix), drafts a decline for \(decline)"
    }
  }
}

/// The threads row's content: the note on threads that GitHub has and the
/// panel doesn't show, one row per shown thread, then the Evaluate and
/// Address buttons. Each covered thread has a checkbox while the item offers
/// Address.
struct ThreadsSection: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let item: TriageItem
  let review: MergeReview
  @Binding var picks: ThreadPicks

  /// The index of the item's option that the button for `action` runs.
  static func optionIndex(_ action: TriageAction, in item: TriageItem) -> Int? {
    item.options.firstIndex { $0.action == action }
  }

  /// What a button passes to `BoardModel.choose`.
  struct Choice: Equatable {
    var number: Int
    var action: TriageAction
    var label: String
    var threads: Set<Int64>?
    var seen: Set<Int64>?
  }

  /// The choice that the button for the option at `index` makes. Address sends the checked threads and the covered
  /// threads that the panel shows. Evaluate sends neither.
  static func choice(_ index: Int, in item: TriageItem, review: MergeReview, picks: ThreadPicks) -> Choice {
    let option = item.options[index]
    let address = option.action == .addressThreads
    return Choice(
      number: index + 1, action: option.action, label: option.label, threads: address ? picks.ids : nil,
      seen: address ? review.coveredIDs : nil)
  }

  static func badgeText(_ call: ReviewCall.Verdict?) -> String? {
    call?.label
  }

  /// VoiceOver can't see the badge, so the checkbox's label names the call.
  static func checkboxLabel(_ thread: MergeReview.Thread) -> String {
    let label = "Fix \(thread.place) by \(thread.author)"
    return badgeText(thread.call).map { "\(label), \($0)" } ?? label
  }

  var body: some View {
    if let text = review.threadsNote { MergeReviewPanel.note(text) }
    let current = picks.on(item)
    let evaluate = Self.optionIndex(.evaluateThreads, in: item)
    let address = Self.optionIndex(.addressThreads, in: item)
    // A checkbox picks a thread for Address, so it shows only beside the Address button.
    let covered = address == nil ? [] : review.coveredIDs
    ForEach(Array((review.threads?.shown ?? []).enumerated()), id: \.offset) { _, thread in
      ThreadRow(
        session: session, item: item, thread: thread, drafts: MergeReviewPanel.drafts(thread, in: item),
        picked: thread.rootId.flatMap { covered.contains($0) ? picked($0, current) : nil })
    }
    if evaluate != nil || address != nil {
      VStack(alignment: .leading, spacing: 4) {
        WrappingRow(spacing: 8) {
          if let evaluate { optionButton(Self.choice(evaluate, in: item, review: review, picks: current)) }
          if let address { optionButton(Self.choice(address, in: item, review: review, picks: current)) }
        }
        let preview = current.preview(in: review)
        if address != nil, !preview.isEmpty {
          Text(verbatim: preview).font(.caption).foregroundStyle(.secondary)
        }
      }
    }
  }

  private func picked(_ id: Int64, _ current: ThreadPicks) -> Binding<Bool> {
    Binding(
      get: { current.ids.contains(id) },
      set: { _ in
        picks = picks.on(item)
        picks.toggle(id)
      })
  }

  private func optionButton(_ choice: Choice) -> some View {
    Button(choice.label) {
      model.choose(
        session.id, ref: item.ref, option: choice.number, action: choice.action, label: choice.label,
        threads: choice.threads, seen: choice.seen)
    }
    .modifier(OptionControl(session: session, number: choice.number, option: item.options[choice.number - 1]))
  }
}

/// An approval: who, on which commit, its body, and its first inline comments.
private struct ApprovalRow: View {
  let approval: MergeReview.Approval

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      WrappingRow(spacing: 6) {
        InlineText(plain: approval.author, links: false).fontWeight(.semibold)
        if approval.bot == true { BotTag() }
        Text(verbatim: approval.place).foregroundStyle(.secondary)
      }
      .font(.callout)
      if let body = approval.body {
        InlineText(plain: body, links: false).font(.callout)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
      }
      ForEach(Array(approval.notes.enumerated()), id: \.offset) { _, note in
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: note.place)
            .font(.caption.monospaced()).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
          InlineText(plain: note.excerpt, links: false).font(.callout).lineLimit(2).textSelection(.enabled)
          if let url = MergeReviewPanel.link(note.url) {
            Link("Open on GitHub", destination: url).font(.caption)
              .accessibilityLabel("Open on GitHub, \(approval.author)'s comment at \(note.place)")
          }
        }
        .padding(.leading, 10)
      }
      let more = approval.noteCount - approval.notes.count
      if more > 0 {
        Text("\(more) more inline \(more == 1 ? "comment" : "comments") on GitHub")
          .font(.caption).foregroundStyle(.secondary)
      }
      if let url = MergeReviewPanel.link(approval.url) {
        Link("Open the review on GitHub", destination: url).font(.caption)
          .accessibilityLabel("Open the review on GitHub, by \(approval.author)")
      }
    }
    .accessibilityElement(children: .contain)
  }
}

/// An open review thread: a checkbox when the flow covers it, where, the
/// session's call, who, whether you replied, its first comment cut to two
/// lines, and the session's drafts that answer it.
private struct ThreadRow: View {
  let session: SessionSummary
  let item: TriageItem
  let thread: MergeReview.Thread
  let drafts: [InboxDraft]
  /// Whether Address fixes the thread. nil when the flow doesn't cover it.
  let picked: Binding<Bool>?

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        if let picked {
          Toggle(isOn: picked) { place }
            .toggleStyle(.checkbox)
            .accessibilityLabel(ThreadsSection.checkboxLabel(thread))
        } else {
          place
        }
        if let badge = ThreadsSection.badgeText(thread.call) { Text(verbatim: badge).capsuleBadge() }
      }
      if let call = thread.call {
        InlineText(plain: call.reason, links: false).font(.callout)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
      }
      WrappingRow(spacing: 6) {
        InlineText(plain: thread.author, links: false)
        if thread.bot == true { BotTag() }
        Text(verbatim: thread.replyLabel).foregroundStyle(.secondary)
      }
      .font(.callout)
      InlineText(plain: thread.excerpt, links: false).font(.callout).foregroundStyle(.secondary)
        .lineLimit(2)
        .textSelection(.enabled)
      if let url = MergeReviewPanel.link(thread.url) {
        Link("Open on GitHub", destination: url).font(.caption)
          .accessibilityLabel("Open on GitHub, \(thread.author)'s thread at \(thread.place)")
      }
      ForEach(drafts, id: \.number) { DraftEntry(session: session, item: item, draft: $0) }
    }
    .accessibilityElement(children: .contain)
  }

  private var place: some View {
    Text(verbatim: thread.place).font(.callout.monospaced())
      .lineLimit(1).truncationMode(.middle)
  }
}

private struct BotTag: View {
  var body: some View { Text(verbatim: "bot").capsuleBadge() }
}
