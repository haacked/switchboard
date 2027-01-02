import SwiftUI
import SwitchboardCore

/// The Inbox message of a session. The question is its largest text: an open decision's question, the heading of the
/// session's held card, or the item's title. A card with a decision list starts with what the session did, and then
/// shows one decision at a time. The step view owns ⌘⇧Return there.
struct DecisionCard: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let item: TriageItem
  @Binding var step: DecisionStep?
  var decisionFocus: FocusState<DecisionFocus?>.Binding
  let openAsk: () -> Void
  /// The reply that the card's link opens in the side panel, or nil for no link.
  let replyPanel: ReplyPanel?

  static let rowSpacing: CGFloat = 14

  var body: some View {
    let list = session.stepList
    let held = Self.heldDrafts(item, listOpen: list != nil)
    let reply = Self.summaryReply(of: item, on: session, model: model)
    let cards = Self.cards(of: item, on: session, all: model.sessions)
    VStack(alignment: .leading, spacing: Self.rowSpacing) {
      // The item's own card has a heading, and it draws the summary and the link under it.
      if cards.own == nil {
        if list == nil { title }
        summary(reply, listOpen: list != nil, link: replyPanel?.linkTitle)
      }
      if let list {
        DecisionStepView(session: session, list: list, step: $step, focus: decisionFocus, openAsk: openAsk)
          .id(list.ref)
        Divider().surfaceLine()
      }
      if !item.details.overdueWaits.isEmpty,
        let holder = Self.waitPanelSession(item, on: session, sessions: model.allSessions)
      {
        WaitPanel(store: model.references, session: holder, item: session.id, ids: item.details.overdueWaits)
      }
      if Self.showsReview(item, listOpen: list != nil), let review = item.review {
        MergeReviewPanel(session: session, item: item, review: review, held: held).id(item.ref)
      }
      DraftsSection(session: session, item: item, drafts: Self.sectionDrafts(item, held: held))
      if cards.own == nil { ItemCall(details: item.details) }
      VStack(alignment: .leading, spacing: 8) {
        if list == nil, session.decisionsSent == true {
          if session.decisionsDelivery == .unknown {
            ResendDecisions(session: session)
          } else {
            Text("Sent your answers. The session gets them as its next prompt.").secondaryText()
          }
        }
        actions(cards, link: replyPanel?.linkTitle, listOpen: list != nil)
      }
    }
  }

  /// The item's own card, and the other cards that the Inbox shows with it. An item that isn't a held card's has
  /// neither. A chat's item can be a later card than a group message, so the own card can be any of them.
  static func cards(of item: TriageItem, on session: SessionSummary, all: [SessionSummary]) -> (
    own: Card?, others: [Card]
  ) {
    guard item.source == .card else { return (nil, []) }
    var others = Card.inbox(session, all: all)
    guard let i = others.firstIndex(where: { isOwn($0, of: item, on: session) }) else { return (nil, others) }
    return (others.remove(at: i), others)
  }

  /// Whether `card` shows what `item` asks about. The card's heading and its call then take the place of the item's
  /// title, summary, and call, so a card that draws nothing is not one.
  static func isOwn(_ card: Card, of item: TriageItem, on session: SessionSummary) -> Bool {
    card.session == session.id && card.ref == item.ref && card.drawsContent
  }

  /// The session that holds the item's overdue waits: the Operator for a `held:` item, whose waits sbd routed to
  /// this session, or else the item's own session. Nil when the holder is not listed. `sessions` holds every listed
  /// session, because the filter can hide the holder.
  static func waitPanelSession(_ item: TriageItem, on session: SessionSummary, sessions: [SessionSummary])
    -> SessionSummary?
  {
    guard Triage.isHeldRef(item.ref) else { return session }
    return BoardModel.keptSession(.operator, in: sessions)
  }

  /// What the card shows of the session's last reply. `presentation` reads the hook's `lastReply`, and `text` is
  /// the transcript's text when it was read.
  struct SummaryReply: Equatable {
    var presentation: ReplyPresentation
    var text: String
  }

  static func summaryReply(item: TriageItem, session: SessionSummary, reply: String?, listOpen: Bool)
    -> SummaryReply
  {
    let hook = session.lastReply ?? ""
    let text = reply.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? hook
    return SummaryReply(presentation: Triage.replyPresentation(item: item, reply: hook, listOpen: listOpen), text: text)
  }

  static func summaryReply(of item: TriageItem, on session: SessionSummary, model: BoardModel) -> SummaryReply {
    summaryReply(
      item: item, session: session, reply: model.reply(for: session), listOpen: session.stepList != nil)
  }

  /// The reply text that the card shows whole or behind its "Read the full reply" link, or nil.
  static func shownReply(_ reply: SummaryReply) -> String? {
    reply.presentation == .none ? nil : reply.text
  }

  /// The Summary's text: the reply when it replaces the item's summary, and the item's summary otherwise.
  static func summaryText(_ item: TriageItem, reply: SummaryReply) -> String {
    reply.presentation == .replacesSummary ? reply.text : item.summary
  }

  /// How the card shows the item's summary and callouts.
  enum SummaryLayout {
    /// The callouts are in a group under the summary, so the steps stay near the top.
    case compact
    case columns
    case stack
  }

  static func summaryLayout(summary: String, callouts: [Callout], listOpen: Bool) -> SummaryLayout {
    if listOpen { return .compact }
    return summary.isEmpty || callouts.isEmpty ? .stack : .columns
  }

  /// Whether the card shows Before you merge. The step view takes the card
  /// while a decision list is open.
  static func showsReview(_ item: TriageItem, listOpen: Bool) -> Bool {
    item.review != nil && !listOpen
  }

  /// The indices of the options that the card draws. A card item draws its cards in their place. The card never
  /// draws a review thread option. Only the threads of Before you merge offer those, because only their buttons send
  /// the checked and the shown threads.
  static func actionOptionIndices(_ item: TriageItem) -> [Int] {
    item.source == .card ? [] : item.options.indices.filter { !item.options[$0].action.isReviewThreads }
  }

  /// The numbers of the drafts that the threads of Before you merge show.
  /// None while the card hides the panel.
  static func heldDrafts(_ item: TriageItem, listOpen: Bool) -> Set<Int> {
    guard showsReview(item, listOpen: listOpen) else { return [] }
    return Set(item.review?.draftNumbers ?? [])
  }

  /// The drafts that the Drafts section shows: every draft not in `held`, so
  /// each draft shows once.
  static func sectionDrafts(_ item: TriageItem, held: Set<Int>) -> [InboxDraft] {
    item.drafts.filter { !held.contains($0.number) }
  }

  /// Whether the card says that the item has no summary: a fallback item
  /// with no options whose reply gave no closing section, and whose reply does not show in its place.
  static func showsMissingSummary(_ item: TriageItem, reply: ReplyPresentation) -> Bool {
    if case .replacesSummary = reply { return false }
    return item.source == .fallback && item.summary.isEmpty && item.options.isEmpty
  }

  /// Whether the side panel can hold a part for the session: its reply, the steps of a claude that ran, a PR that sbd
  /// read late, or the recent events. Only the panel shows the last two.
  static func hasReplyPanel(_ reply: ReplyPresentation, session: SessionSummary, showsRecentEvents: Bool) -> Bool {
    reply != .none || (session.runsClaude && !session.waitsToStart) || session.pr?.lateRead != nil
      || showsRecentEvents
  }

  /// The reply that the card's link opens in the side panel, or nil when the panel would be empty.
  static func replyPanel(
    of item: TriageItem, on session: SessionSummary, model: BoardModel, showsRecentEvents: Bool
  ) -> ReplyPanel? {
    let reply = summaryReply(of: item, on: session, model: model)
    guard hasReplyPanel(reply.presentation, session: session, showsRecentEvents: showsRecentEvents) else {
      return nil
    }
    return ReplyPanel(ref: item.ref, reply)
  }

  /// What the session did and needs, the link to its reply, and what to read before deciding.
  private func summary(_ reply: SummaryReply, listOpen: Bool, link: String?) -> some View {
    let text = Self.summaryText(item, reply: reply)
    let layout = Self.summaryLayout(summary: text, callouts: item.callouts, listOpen: listOpen)
    return VStack(alignment: .leading, spacing: 8) {
      switch layout {
      case .compact: CompactSummary(text: text).id(item.ref)
      case .columns:
        SummaryCalloutColumns {
          MarkdownView(text: text).environment(\.markdownQuoteCopy, true)
          CalloutList(callouts: item.callouts)
        }
      case .stack:
        if !text.isEmpty { MarkdownView(text: text).environment(\.markdownQuoteCopy, true) }
        if !item.callouts.isEmpty { CalloutList(callouts: item.callouts) }
      }
      if Self.showsMissingSummary(item, reply: reply.presentation) { Text("No summary yet.").secondaryText() }
      if let link { ReplyLink(title: link, session: session.id) }
      if layout == .compact, !item.callouts.isEmpty { CalloutGroup(callouts: item.callouts).id(item.ref) }
    }
    .font(TypeScale.summary.font)
  }

  private var title: some View {
    // A rule title can reach 100 characters, so it wraps.
    InlineText(plain: session.inboxTitle).cardQuestion()
  }

  @ViewBuilder
  private func actions(_ cards: (own: Card?, others: [Card]), link: String?, listOpen: Bool) -> some View {
    if session.canMerge {
      MergeBatch(sessions: session.readyToMergeSessions(all: model.sessions))
    }
    if item.source == .card {
      if let own = cards.own {
        let lead = CardLead(
          summary: own.repeatsSummary ? "" : item.summary, callouts: item.callouts, linkTitle: link)
        CardView(card: own, draft: model.draft(for: own), placement: .inboxOwn(lead)).id(own.id)
        Divider().surfaceLine()
      }
      ForEach(cards.others) { CardView(card: $0, draft: model.draft(for: $0), placement: .inboxOther) }
      // Send All sends every message, so it comes after all of them.
      GroupMessageBatch(cards: ([cards.own].compactMap { $0 } + cards.others).filter { $0.kind == .send })
    } else if !item.options.isEmpty {
      OptionList(
        session: session, item: item, indices: Self.actionOptionIndices(item),
        takesShortcut: !item.hasDecisionList)
    } else if session.openPrompt {
      // A message would only queue behind the open dialog. The summary says why the prompt has no card.
      OpenTerminalButton().disabled(!session.runsClaude)
    }
    // A Ready to merge card offers Acknowledge as one of its options.
    if session.state != .readyToMerge {
      // Under a question, a box would read as one more answer to it.
      AcknowledgeButton(session: session, primary: session.isInformational, boxed: cards.own == nil && !listOpen)
    }
  }
}

/// Opens the session's reply in the side panel.
struct ReplyLink: View {
  @EnvironmentObject var model: BoardModel
  let title: String
  let session: String

  var body: some View {
    Button(title) { model.openReply(session) }
      .linkButton()
      .accessibilityHint("Opens it in the side panel")
      .clickAnchor("card-read-reply")
  }
}

/// The call and the targets of an item whose own card isn't drawn, so an approval never hides what it approves.
struct ItemCall: View {
  let details: TriageDetails

  var body: some View {
    if let input = details.toolInput {
      CaptionedSection(caption: details.targets.isEmpty ? "Tool call: \(input.tool)" : "Message") {
        ToolInputBox(text: input.text, markdown: input.markdown, maxHeight: 200)
      }
    }
    if !details.targets.isEmpty {
      CaptionedSection(caption: "Sends to") { ForEach(details.targets, id: \.self) { InlineText(plain: $0) } }
    }
  }
}

/// Texts that would push a decision's options off a small window start cut short, with a button that shows the rest.
enum LongText {
  static let limit = 280

  static func cuts(_ text: String) -> Bool { text.count > limit }
}

struct ShowAllButton: View {
  @Binding var showsAll: Bool

  var body: some View {
    Button(showsAll ? "Show less" : "Show all") { showsAll.toggle() }.linkButton()
  }
}

/// The summary above a decision list. A long one starts with its first line.
struct CompactSummary: View {
  let text: String
  @State private var showsAll = false

  /// The first line of a long summary, or nil to show the whole text. A cut quote would copy only its first line.
  static func firstLine(_ text: String) -> String? {
    guard LongText.cuts(text), MarkdownView.firstQuote(text) == nil else { return nil }
    let lines = text.split(whereSeparator: \.isNewline)
    return lines.count > 1 ? String(lines[0]) : nil
  }

  var body: some View {
    let line = Self.firstLine(text)
    if !text.isEmpty {
      MarkdownView(text: showsAll ? text : line ?? text).environment(\.markdownQuoteCopy, true)
        .foregroundStyle(.secondary)
    }
    if line != nil { ShowAllButton(showsAll: $showsAll) }
  }
}

/// The callouts of a card with a decision list, behind one line. A warning opens them.
struct CalloutGroup: View {
  let callouts: [Callout]
  @State private var open: Bool

  init(callouts: [Callout]) {
    self.callouts = callouts
    _open = State(initialValue: Self.startsOpen(callouts))
  }

  static func startsOpen(_ callouts: [Callout]) -> Bool { addsWarning(callouts, to: []) }

  /// Whether `callouts` hold a warning that `before` lacks. sbd builds the callouts again on each refresh, so they
  /// compare by their text.
  static func addsWarning(_ callouts: [Callout], to before: [Callout]) -> Bool {
    callouts.contains { $0.kind == .warning && !before.contains($0) }
  }

  static func title(_ count: Int) -> String { "\(count) note\(count == 1 ? "" : "s") to read first" }

  var body: some View {
    DisclosureGroup(isExpanded: $open) {
      CalloutList(callouts: callouts).padding(.top, 6)
    } label: {
      Text(Self.title(callouts.count)).secondaryText()
    }
    .font(TypeScale.body.font)
    .onChange(of: callouts) { before, now in if Self.addsWarning(now, to: before) { open = true } }
  }
}

struct CalloutList: View {
  let callouts: [Callout]

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(Array(callouts.enumerated()), id: \.offset) { CalloutView(callout: $1) }
    }
  }
}

extension View {
  /// The largest text on an Inbox card: what it asks the user.
  func cardQuestion() -> some View {
    font(TypeScale.question.font)
      .textSelection(.enabled)
      .fixedSize(horizontal: false, vertical: true)
      // VoiceOver gets no heading from selectable text itself.
      .accessibilityElement(children: .combine)
      .accessibilityAddTraits(.isHeader)
      .clickAnchor("card-question")
  }
}

/// What a decisions card shows when sbd can't tell whether the session got the answers.
struct ResendDecisions: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(
        "sbd restarted while it was sending your answers, so it can't tell whether the session got them."
      )
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      RefusalLabel(refusal: model.decisionErrors[session.id])
      Button("Send again") { model.resendDecisions(session.id) }
        .disabled(model.deciding.contains("\(session.id)/resend"))
        .accessibilityLabel("Send the answers again")
        .accessibilityHint("Sends the same answers once more. The session may get them twice.")
    }
    .announcesRefusal(model.decisionErrors[session.id])
  }
}

/// Shows the Inbox session's Claude terminal in place of its summary.
struct OpenTerminalButton: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    Button("Open Terminal") { model.openInboxTerminal() }
      .help("Show the session's Claude terminal in place of its summary")
  }
}

/// sbd's refusal of the user's last action, in red, or nothing without one.
/// The stack that holds it calls `announcesRefusal`, because a view gets no
/// `onChange` when it first appears.
struct RefusalLabel: View {
  let refusal: String?

  var body: some View {
    if let refusal {
      Label {
        InlineText(plain: refusal)
      } icon: {
        Image(systemName: "exclamationmark.triangle.fill")
      }
      .foregroundStyle(ProblemTone.failed.text).font(.callout)
      .fixedSize(horizontal: false, vertical: true)
      .textSelection(.enabled)
    }
  }
}

extension View {
  /// Has VoiceOver read each new refusal. A refused action leaves the view as
  /// it was, so VoiceOver would say nothing.
  func announcesRefusal(_ refusal: String?) -> some View {
    onChange(of: refusal) {
      if let refusal { AccessibilityNotification.Announcement(refusal).post() }
    }
  }
}

extension TriageOption {
  /// What VoiceOver reads for the option's button. An option that acts on
  /// the PR also names the PR, because several cards show the same option.
  /// The label starts with the visible text, because Voice Control matches a
  /// spoken name against it.
  func accessibilityLabel(pr: Int?) -> String {
    guard action.needsClick, let pr, label.range(of: "#\(pr)(?![0-9])", options: .regularExpression) == nil else {
      return label
    }
    return action == .merge ? "\(label), merge #\(pr)" : "\(label), #\(pr)"
  }

  /// Whether the option's box shows `effect` under its description. A
  /// session writes the label, so the box shows what a click does unless the
  /// label is the text that a click sends.
  var showsEffect: Bool { action != .send || messageOrLabel != label }

  /// What VoiceOver reads after the label: the option's detail and what a
  /// click does.
  func accessibilityHint(mergeMethod: MergeMethod?) -> String {
    let effect = effect(mergeMethod: mergeMethod)
    guard let detail, !detail.isEmpty else { return effect }
    return detail.last.map(".?!".contains) == true ? "\(detail) \(effect)" : "\(detail). \(effect)"
  }
}

/// Places its two children, the summary and the callouts, side by side when
/// the callout column gets at least `minimumColumn`, and stacks them
/// otherwise. Both columns start at the top, and the taller one sets the
/// height. ViewThatFits measures wrapped text at its one-line width, so it
/// would stack every summary longer than the pane.
struct SummaryCalloutColumns: Layout {
  static let spacing: CGFloat = 16
  static let minimumColumn: CGFloat = 260
  static let summaryShare: CGFloat = 0.55

  /// The column widths for the width the card gets, or nil when the two stack.
  static func widths(for width: CGFloat) -> (summary: CGFloat, callouts: CGFloat)? {
    let shared = width - spacing
    let callouts = shared * (1 - summaryShare)
    guard callouts >= minimumColumn else { return nil }
    return (shared * summaryShare, callouts)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    guard subviews.count == 2 else { return .zero }
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
    if let width, let columns = Self.widths(for: width) {
      let summary = subviews[0].sizeThatFits(ProposedViewSize(width: columns.summary, height: nil))
      let callouts = subviews[1].sizeThatFits(ProposedViewSize(width: columns.callouts, height: nil))
      return CGSize(width: width, height: max(summary.height, callouts.height))
    }
    let sizes = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
    return CGSize(
      width: width ?? sizes.map(\.width).max() ?? 0,
      height: sizes[0].height + DecisionCard.rowSpacing + sizes[1].height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    guard subviews.count == 2 else { return }
    if let columns = Self.widths(for: bounds.width) {
      subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: columns.summary, height: nil))
      subviews[1].place(
        at: CGPoint(x: bounds.minX + columns.summary + Self.spacing, y: bounds.minY),
        proposal: ProposedViewSize(width: columns.callouts, height: nil))
      return
    }
    let proposal = ProposedViewSize(width: bounds.width, height: nil)
    let summary = subviews[0].sizeThatFits(proposal)
    subviews[0].place(at: bounds.origin, proposal: proposal)
    subviews[1].place(
      at: CGPoint(x: bounds.minX, y: bounds.minY + summary.height + DecisionCard.rowSpacing), proposal: proposal)
  }
}

extension View {
  /// The tinted, outlined box that a callout sits in.
  func calloutChrome(_ color: Color) -> some View {
    background(RoundedRectangle(cornerRadius: 8).fill(color.opacity(0.1)))
      .overlay(RoundedRectangle(cornerRadius: 8).stroke(color.opacity(0.35)))
  }
}

/// A callout: an icon and tint for its kind, a title, and a body.
struct CalloutView: View {
  let callout: Callout

  static func style(_ kind: Callout.Kind) -> (icon: String, color: Color) {
    switch kind {
    case .warning: return ("exclamationmark.triangle.fill", ProblemTone.warning.text)
    case .decision: return ("arrow.triangle.branch", Ink.secondary)
    case .info: return ("info.circle.fill", Hue.blue)
    }
  }

  var body: some View {
    let style = Self.style(callout.kind)
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      Image(systemName: style.icon).foregroundStyle(style.color).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        InlineText(plain: callout.title).fontWeight(.semibold)
        if !callout.body.isEmpty {
          MarkdownView(text: callout.body).font(.callout).foregroundStyle(.secondary)
        }
      }
      .textSelection(.enabled)
      Spacer(minLength: 0)
    }
    .padding(10)
    .calloutChrome(style.color)
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(callout.kind.rawValue.capitalized): \(callout.title). \(callout.body)")
  }
}

/// The heading of one of a message's sections.
struct SectionTitle: View {
  let text: String

  var body: some View {
    Text(text).sectionLabel().accessibilityAddTraits(.isHeader)
  }
}
