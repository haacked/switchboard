import SwiftUI
import SwitchboardCore

extension BoardModel {
  /// Shows the session's last reply and steps in its side panel, in place of the brief.
  func openReply(_ session: String) {
    openSidePanel = nil
    replyPanel = session
  }
}

/// The reply of an Inbox item, for the side panel: the item it belongs to, and how the card shows the reply.
struct ReplyPanel: Equatable {
  let ref: String
  let presentation: ReplyPresentation
  /// The reply that the card names, or nil for an item that didn't come from a reply.
  let reply: String?

  init(ref: String, _ reply: DecisionCard.SummaryReply) {
    self.ref = ref
    presentation = reply.presentation
    self.reply = DecisionCard.shownReply(reply)
  }

  private var leadsWithReply: Bool { presentation == .collapsed }

  /// The reply that the panel starts with. The card already shows the whole of a short one.
  var leadingReply: String? { leadsWithReply ? reply : nil }

  /// The card's link that opens the panel.
  var linkTitle: String { leadsWithReply ? "Read the full reply" : "See Claude's latest steps" }

  var title: String { leadsWithReply ? "Reply" : "Latest steps" }
}

/// The side panel while it shows an Inbox item's reply and the steps that led to it.
struct ReplyPanelView: View {
  static let widthBeside: CGFloat = 360
  static let widthOver: CGFloat = 480
  static let identifier = "session-reply-panel"

  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let panel: ReplyPanel
  let keys: SidePanelKeysView

  /// The panel's width beside content that needs `content` points.
  static func besideWidth(width: CGFloat, content: CGFloat) -> CGFloat {
    max(SidePanel.width, min(widthBeside, width - content))
  }

  private var header: some View {
    VStack(spacing: 0) {
      HStack {
        SectionTitle(text: panel.title)
        Spacer()
        CardIconButton(systemImage: "xmark", label: "Close", help: "Close the reply (Esc)") { model.closeSidePanel() }
          .clickAnchor("session-reply-close")
      }
      .padding(10)
      Divider().surfaceLine()
    }
    .background(Surface.detail)
  }

  var body: some View {
    DetailPane {
      // A new item starts with its own steps.
      CardDetails(session: session, ref: panel.ref, leadingReply: panel.leadingReply, shownReply: panel.reply)
        .id(panel.ref)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(keys)
        .environment(\.markdownLargestHeading, 3)
    }
    .safeAreaInset(edge: .top, spacing: 0) { header }
    .frame(maxHeight: .infinity, alignment: .top)
    .appSurface(Surface.detail)
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier(Self.identifier)
    .clickAnchor(Self.identifier)
  }
}

/// The session's reply, and the transcript steps that lead up to the item. The last reply stands in for the steps when
/// they don't load. The newest events show only with the `showsRecentEvents` setting.
struct CardDetails: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  /// The item's ref. Steps read for another item don't show.
  let ref: String
  /// The reply that shows above the steps, or nil to start at the newest step.
  let leadingReply: String?
  /// The reply that shows here or on the card. The transcript leaves out the final steps that make up the same text.
  let shownReply: String?
  @State private var latestStepsOpen: Bool
  /// How many steps before the item to read.
  @State private var steps = ItemContext.defaultSteps
  /// Set when the details start at the steps, so the pane scrolls to the newest one once they show.
  @State private var scrollsToNewestStep = false
  @Environment(\.detailScroll) private var detailScroll
  /// A debug setting with no menu item: `defaults write <bundle id> showsRecentEvents -bool true`.
  @AppStorage(Self.recentEventsKey) private var showsRecentEvents = false

  static let recentEventsKey = "showsRecentEvents"

  static let empty = "No reply or steps to show."

  init(session: SessionSummary, ref: String, leadingReply: String? = nil, shownReply: String? = nil) {
    self.session = session
    self.ref = ref
    self.leadingReply = leadingReply
    self.shownReply = shownReply
    _latestStepsOpen = State(initialValue: leadingReply == nil)
  }

  /// The step count that "Show more" asks for next: 15, then 30, then 30 more each time, up to the most sbd reads.
  static func nextSteps(after steps: Int) -> Int {
    steps < 15 ? 15 : steps < 30 ? 30 : min(steps + 30, ItemContext.maxSteps)
  }

  /// The loaded steps when they belong to the item that `ref` names.
  static func context(for ref: String, in context: ItemContext?) -> ItemContext? {
    context?.ref == ref ? context : nil
  }

  /// The reply to show when the item's steps did not load or are empty.
  static func lastReply(context: ItemContext?, reply: String?) -> String? {
    guard context?.steps.isEmpty ?? true, let reply, !reply.isBlank else { return nil }
    return reply
  }

  /// The steps that the transcript shows: all of them, less the final text steps that make up the reply that shows already.
  /// sbd keeps each text block of a line as its own trimmed step. The reply joins a line's blocks with a blank line,
  /// as `TranscriptLine.text` does.
  static func shownSteps(_ steps: [TranscriptStep], shownReply: String?) -> [TranscriptStep] {
    guard let reply = shownReply?.trimmed, !reply.isEmpty else { return steps }
    var texts: [String] = []
    for step in steps.reversed() {
      guard step.kind == .text, let text = step.text else { break }
      texts.insert(text, at: 0)
      let joined = texts.joined(separator: "\n\n")
      if joined == reply { return Array(steps.dropLast(texts.count)) }
      if !reply.hasSuffix(joined) { break }
    }
    return steps
  }

  enum Part: Hashable {
    /// `latestSteps` is the transcript of an unanchored context, last and in its own group, which starts closed only
    /// under a leading reply. `lateRead` says that the PR's facts are old.
    case reply, transcript, lateRead, lastReply, recentEvents, latestSteps
  }

  static let latestStepsTitle = "Latest steps in the conversation"

  /// The parts to show, in order. `context` must already belong to the item.
  /// The steps of an item that didn't come from the conversation can be about anything, so they go last.
  /// `showsRecentEvents` is true only when the setting is on and the loaded events are not empty.
  static func parts(
    context: ItemContext?, reply: String?, session: SessionSummary, showsRecentEvents: Bool,
    leadingReply: String? = nil, shownReply: String? = nil
  ) -> [Part] {
    var parts: [Part] = []
    let leads = leadingReply?.isBlank == false
    if leads { parts.append(.reply) }
    // A context with older steps keeps its transcript. Its "Show more" button can still load them.
    let steps =
      context.map { !$0.steps.isEmpty && ($0.more || !shownSteps($0.steps, shownReply: shownReply).isEmpty) } ?? false
    let unanchored = context?.anchor == .unanchored
    if steps, !unanchored { parts.append(.transcript) }
    if session.pr?.lateReadText() != nil { parts.append(.lateRead) }
    if !leads, lastReply(context: context, reply: reply) != nil { parts.append(.lastReply) }
    if showsRecentEvents { parts.append(.recentEvents) }
    if steps, unanchored { parts.append(.latestSteps) }
    return parts
  }

  var body: some View {
    let context = Self.context(for: ref, in: model.itemContexts[session.id])
    let reply = model.reply(for: session)
    let events = showsRecentEvents ? model.recentEvents[session.id] ?? [] : []
    let parts = Self.parts(
      context: context, reply: reply, session: session, showsRecentEvents: !events.isEmpty,
      leadingReply: leadingReply, shownReply: shownReply)
    VStack(alignment: .leading, spacing: 12) {
      if parts.isEmpty { Text(Self.empty).secondaryText() }
      ForEach(parts, id: \.self) { part in
        switch part {
        case .reply:
          MarkdownView(text: leadingReply ?? "").environment(\.markdownQuoteCopy, true)
            .clickAnchor("session-reply-text")
        case .transcript:
          if let context { transcript(context, title: context.anchored ? "Transcript" : "Latest steps") }
        case .latestSteps:
          if let context {
            DisclosureGroup(isExpanded: $latestStepsOpen) {
              transcript(context, title: nil).padding(.top, 4)
            } label: {
              Text(Self.latestStepsTitle).sectionLabel()
            }
          }
        case .lateRead:
          if let pr = session.pr, let titled = SessionInfo(session: session).titledPR {
            CaptionedSection(caption: "Pull request") {
              HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let url = titled.url { Link(destination: url) { titled.label }.linkText() } else { titled.label }
                TimelineView(.everyMinute) { _ in
                  if let late = pr.lateReadText() { Text(late).secondaryText() }
                }
              }
            }
          }
        case .lastReply:
          if let text = Self.lastReply(context: context, reply: reply) { LastReplySection(text: text) }
        case .recentEvents:
          CaptionedSection(caption: "Recent events") {
            ForEach(events, id: \.id) { e in
              Text("\(ago(e.t)) · \(e.kind)").captionFont(.monospaced).foregroundStyle(.secondary)
            }
          }
        }
      }
    }
    .onAppear {
      if leadingReply == nil {
        scrollsToNewestStep = true
        // Steps loaded earlier can show before this runs, and then their onAppear has already passed.
        if Self.context(for: ref, in: model.itemContexts[session.id])?.steps.isEmpty == false {
          scrollToNewestStepIfAsked()
        }
      }
      load()
    }
  }

  private func load() {
    model.loadItemContext(session.id, steps: steps)
    if showsRecentEvents { model.loadEvents(session.id) }
  }

  /// The id of the steps' box in the scrolled pane. Its bottom is the newest step.
  private static let stepsBoxID = "CardDetails.steps"

  private func scrollToNewestStepIfAsked() {
    guard scrollsToNewestStep else { return }
    scrollsToNewestStep = false
    // The steps have no layout in the pane until the next run loop pass.
    DispatchQueue.main.async { detailScroll?.scrollTo(Self.stepsBoxID, anchor: .bottom) }
  }

  /// The steps scroll in a box that starts at the bottom, so the item's own step shows first.
  private func transcript(_ context: ItemContext, title: String?) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline) {
        if let title { Text(title).sectionLabel() }
        Spacer()
        if session.transcriptTarget != nil {
          Button("Open in transcript") { model.openTranscript(session) }.linkButton().captionFont()
        }
      }
      if let caption = context.caption {
        Text(caption).secondaryCaption()
      }
      VStack(alignment: .leading, spacing: 8) {
        if context.more && steps < ItemContext.maxSteps {
          Button("Show more") {
            steps = Self.nextSteps(after: steps)
            model.loadItemContext(session.id, steps: steps)
          }
          .linkButton().captionFont()
        }
        ForEach(Array(Self.shownSteps(context.steps, shownReply: shownReply).enumerated()), id: \.offset) {
          index, step in
          StepRow(step: step, isAnchor: index == context.anchorIndex)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(8)
      .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
      .id(Self.stepsBoxID)
    }
    .onAppear(perform: scrollToNewestStepIfAsked)
  }
}

/// Content under a caption.
struct CaptionedSection<Content: View>: View {
  let caption: String
  let content: Content

  init(caption: String, @ViewBuilder content: () -> Content) {
    self.caption = caption
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(caption).sectionLabel()
      content
    }
  }
}

/// The session's last reply as Markdown, under a caption.
struct LastReplySection: View {
  let text: String

  var body: some View {
    CaptionedSection(caption: "Last reply") { MarkdownView(text: text) }
  }
}

extension EnvironmentValues {
  /// The pane that scrolls the whole content, such as the Inbox's card. A text box in it drops its own height cap.
  @Entry var detailScroll: ScrollViewProxy? = nil
}

/// One of Claude's steps: its text as Markdown, or a tool call on one line.
/// The item's own step has an accent bar on its leading edge.
private struct StepRow: View {
  let step: TranscriptStep
  let isAnchor: Bool

  var body: some View {
    HStack(alignment: .top, spacing: 6) {
      RoundedRectangle(cornerRadius: 1).fill(isAnchor ? Color.accentColor : .clear).frame(width: 3)
      if step.kind == .tool {
        let line = step.summary ?? ""
        Text(verbatim: line).captionFont(.monospaced).lineLimit(1).truncationMode(.tail).help(line)
          .textSelection(.enabled)
      } else {
        MarkdownView(text: step.text ?? "")
      }
    }
    .accessibilityElement(children: .combine)
    .accessibilityHint(isAnchor ? "The step this item came from" : "")
  }
}
