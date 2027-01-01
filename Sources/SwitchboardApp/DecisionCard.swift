import SwiftUI
import SwitchboardCore

/// The Inbox message of a session, in sections that never change their
/// order: the Summary (what it did and needs, and what to read before
/// deciding), the overdue waits that raised the item, Before you merge on a
/// Ready to merge item, the Drafts when the session wrote a message for the
/// user to send, the Details (behind a disclosure), and the Action (the buttons).
/// An item with decisions shows them one step at a time in its Action. Its
/// Summary shrinks to its first line, and its callouts move into Details.
/// The step view owns ⌘⇧Return.
struct DecisionCard: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let item: TriageItem
  @Binding var step: DecisionStep?
  var decisionFocus: FocusState<DecisionFocus?>.Binding

  static let rowSpacing: CGFloat = 14

  var body: some View {
    let list = session.stepList
    let held = Self.heldDrafts(item, listOpen: list != nil)
    let reply = Self.summaryReply(
      item: item, session: session, reply: model.reply(for: session), listOpen: list != nil)
    VStack(alignment: .leading, spacing: Self.rowSpacing) {
      header
      VStack(alignment: .leading, spacing: 8) {
        SectionTitle(text: "Summary")
        let text = Self.summaryText(item, reply: reply)
        switch Self.summaryLayout(summary: text, callouts: item.callouts, listOpen: list != nil) {
        case .firstLine:
          // The line can cut a quote short. Its button copies the whole quote.
          if let line = text.split(separator: "\n").first {
            HStack(alignment: .top, spacing: 8) {
              MarkdownView(text: String(line))
              if let quote = MarkdownView.firstQuote(text) { DraftCopyButton.quote(quote.blocks, alert: quote.alert) }
            }
          }
        case .columns:
          SummaryCalloutColumns {
            MarkdownView(text: text).environment(\.markdownQuoteCopy, true)
            callouts
          }
        case .stack:
          if !text.isEmpty { MarkdownView(text: text).environment(\.markdownQuoteCopy, true) }
          if !item.callouts.isEmpty { callouts }
        }
        switch reply.presentation {
        case .collapsed: ReplyDisclosure(text: reply.text).id(item.ref)
        case .none, .replacesSummary: EmptyView()
        }
      }
      .font(TypeScale.summary.font)
      if !item.details.overdueWaits.isEmpty,
        let holder = Self.waitPanelSession(item, on: session, sessions: model.allSessions)
      {
        WaitPanel(store: model.references, session: holder, item: session.id, ids: item.details.overdueWaits)
      }
      if Self.showsReview(item, listOpen: list != nil), let review = item.review {
        MergeReviewPanel(session: session, item: item, review: review, held: held).id(item.ref)
      }
      DraftsSection(session: session, item: item, drafts: Self.sectionDrafts(item, held: held))
      // A new item starts with its own open or closed Details.
      CardDetails(
        session: session, ref: item.ref, details: item.details, callouts: list == nil ? [] : item.callouts,
        shownReply: Self.shownReply(reply)
      )
      .id(item.ref)
      VStack(alignment: .leading, spacing: 8) {
        SectionTitle(text: "Action")
        if let list {
          DecisionStepView(session: session, list: list, step: $step, focus: decisionFocus).id(list.ref)
        } else if session.decisionsSent == true, session.decisionsDelivery == .unknown {
          ResendDecisions(session: session)
        } else if session.decisionsSent == true {
          Text("Sent your answers. The session gets them as its next prompt.").secondaryText()
        }
        actions(reply.presentation)
      }
    }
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

  /// What the Summary shows of the session's last reply. `presentation` reads the hook's `lastReply`, and `text` is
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

  /// The reply text that the Summary shows whole or behind its "Read full reply" button, or nil.
  static func shownReply(_ reply: SummaryReply) -> String? {
    reply.presentation == .none ? nil : reply.text
  }

  /// The Summary's text: the reply when it replaces the item's summary, and the item's summary otherwise.
  static func summaryText(_ item: TriageItem, reply: SummaryReply) -> String {
    reply.presentation == .replacesSummary ? reply.text : item.summary
  }

  /// How the Summary shows the item's summary and callouts.
  enum SummaryLayout {
    /// The summary's first line only, because the step view moves the callouts into Details.
    case firstLine
    case columns
    case stack
  }

  static func summaryLayout(summary: String, callouts: [Callout], listOpen: Bool) -> SummaryLayout {
    if listOpen { return .firstLine }
    return summary.isEmpty || callouts.isEmpty ? .stack : .columns
  }

  /// Whether the card shows Before you merge. The step view takes the card
  /// while a decision list is open.
  static func showsReview(_ item: TriageItem, listOpen: Bool) -> Bool {
    item.review != nil && !listOpen
  }

  /// The indices of the options that the Action draws. A card item draws its cards in their place. The Action never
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

  /// Whether the Action says that the item has no summary: a fallback item
  /// with no options whose reply gave no closing section, and whose reply does not show in its place.
  static func showsMissingSummary(_ item: TriageItem, reply: ReplyPresentation) -> Bool {
    if case .replacesSummary = reply { return false }
    return item.source == .fallback && item.summary.isEmpty && item.options.isEmpty
  }

  /// Whether the item's Details holds this card's call, so the card can
  /// leave it out. An item from an older sbd has no call in its Details, and
  /// its card then shows the call.
  static func detailsHoldCall(cardSession: String, cardRef: String, of item: TriageItem, session: String) -> Bool {
    cardSession == session && cardRef == item.ref && item.details.toolInput != nil
  }

  private var callouts: some View {
    VStack(alignment: .leading, spacing: 8) {
      ForEach(Array(item.callouts.enumerated()), id: \.offset) { CalloutView(callout: $1) }
    }
  }

  private var header: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      // A rule title can reach 100 characters, so it wraps.
      InlineText(plain: session.inboxTitle)
        .font((session.stepList == nil ? TypeScale.question : .name).font).textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
      Text(item.kind.rawValue).pill(session.state)
        .fixedSize()
        .accessibilityLabel("Kind: \(item.kind.rawValue)")
      NotesButton(session: session).fixedSize()
    }
  }

  @ViewBuilder
  private func actions(_ reply: ReplyPresentation) -> some View {
    if session.canMerge {
      MergeBatch(sessions: session.readyToMergeSessions(all: model.sessions))
    }
    if item.source == .card {
      // An approval needs to see the whole tool call. A card leaves it out only when the item's Details shows it.
      let inbox = Card.inbox(session, all: model.sessions)
      // A chat's item can be a later card than a group message, so the item's card leads.
      let own = { (card: Card) in card.session == session.id && card.ref == item.ref }
      let cards = inbox.filter(own) + inbox.filter { !own($0) }
      GroupMessageBatch(cards: cards.filter { $0.kind == .send })
      ForEach(cards) {
        CardView(
          card: $0, draft: model.draft(for: $0),
          compact: Self.detailsHoldCall(cardSession: $0.session, cardRef: $0.ref, of: item, session: session.id),
          offersTerminal: true)
      }
    } else if !item.options.isEmpty {
      OptionList(
        session: session, item: item, indices: Self.actionOptionIndices(item),
        takesShortcut: !item.hasDecisionList)
    } else if session.openPrompt {
      // A message would only queue behind the open dialog. The Summary says why the prompt has no card.
      OpenTerminalButton().disabled(!session.runsClaude)
    } else if Self.showsMissingSummary(item, reply: reply) {
      Text("No summary yet. Details shows the reply.").secondaryCaption()
    }
    // A Ready to merge card offers Acknowledge as one of its options.
    if session.state != .readyToMerge {
      AcknowledgeButton(session: session, primary: session.isInformational, boxed: true)
    }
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
