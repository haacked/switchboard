import SwiftUI
import SwitchboardCore

/// The tool call or group message, the callouts that the step view moves
/// here, the transcript steps that lead up to the item, the PR and its
/// checks, and waits. The last reply stands in for the steps when they don't
/// load. The newest events show only with the `showsRecentEvents` setting.
/// They stay collapsed until the user opens them, except for a permission
/// call that the Summary shows in part.
struct CardDetails: View {
  @EnvironmentObject var model: BoardModel
  @Environment(\.sessionNames) private var names
  let session: SessionSummary
  /// The item's ref. Steps read for another item don't show.
  let ref: String
  let details: TriageDetails
  /// The item's callouts, when the step view takes their place on the card.
  let callouts: [Callout]
  /// The reply that the Summary shows. The transcript leaves out the final steps that make up the same text.
  let shownReply: String?
  @State private var open: Bool
  @State private var latestStepsOpen = false
  /// How many steps before the item to read.
  @State private var steps = ItemContext.defaultSteps
  /// Set when the user opens Details, so the pane scrolls to the newest step once the steps show.
  @State private var scrollsToNewestStep = false
  @Environment(\.detailScroll) private var detailScroll
  /// A debug setting with no menu item: `defaults write <bundle id> showsRecentEvents -bool true`.
  @AppStorage("showsRecentEvents") private var showsRecentEvents = false

  init(
    session: SessionSummary, ref: String, details: TriageDetails, callouts: [Callout] = [], shownReply: String?
  ) {
    self.session = session
    self.ref = ref
    self.details = details
    self.callouts = callouts
    self.shownReply = shownReply
    _open = State(initialValue: details.openByDefault || Snapshot.opensDetails)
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
    guard context?.steps.isEmpty ?? true, let reply, !reply.isEmpty else { return nil }
    return reply
  }

  /// The steps that the transcript shows: all of them, less the final text steps that make up the Summary's reply.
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
    /// `latestSteps` is the transcript of an unanchored context, last and in a closed group.
    case toolInput, targets, callouts, transcript, pullRequest, waits, lastReply, recentEvents, latestSteps
  }

  static let latestStepsTitle = "Latest steps in the conversation"

  /// The parts that Details shows, in order. `context` must already belong to the item.
  /// The steps of an item that didn't come from the conversation can be about anything, so they go last.
  /// `showsRecentEvents` is true only when the setting is on and the loaded events are not empty.
  /// A transcript whose only step is the Summary's reply shows nothing. No last reply takes its place.
  static func parts(
    details: TriageDetails, callouts: [Callout], context: ItemContext?, reply: String?, session: SessionSummary,
    showsRecentEvents: Bool, shownReply: String? = nil
  ) -> [Part] {
    var parts: [Part] = []
    if details.toolInput != nil { parts.append(.toolInput) }
    if !details.targets.isEmpty { parts.append(.targets) }
    if !callouts.isEmpty { parts.append(.callouts) }
    // A context with older steps keeps its transcript. Its "Show more" button can still load them.
    let steps =
      context.map { !$0.steps.isEmpty && ($0.more || !shownSteps($0.steps, shownReply: shownReply).isEmpty) } ?? false
    let unanchored = context?.anchor == .unanchored
    if steps, !unanchored { parts.append(.transcript) }
    if session.pr != nil { parts.append(.pullRequest) }
    if !session.waits.isEmpty { parts.append(.waits) }
    if lastReply(context: context, reply: reply) != nil { parts.append(.lastReply) }
    if showsRecentEvents { parts.append(.recentEvents) }
    if steps, unanchored { parts.append(.latestSteps) }
    return parts
  }

  var body: some View {
    let context = Self.context(for: ref, in: model.itemContexts[session.id])
    let reply = model.reply(for: session)
    let events = showsRecentEvents ? model.recentEvents[session.id] ?? [] : []
    let parts = Self.parts(
      details: details, callouts: callouts, context: context, reply: reply, session: session,
      showsRecentEvents: !events.isEmpty, shownReply: shownReply)
    DisclosureGroup(isExpanded: $open) {
      VStack(alignment: .leading, spacing: 12) {
        ForEach(parts, id: \.self) { part in
          switch part {
          case .toolInput:
            if let input = details.toolInput {
              CaptionedSection(caption: details.targets.isEmpty ? "Tool call: \(input.tool)" : "Message") {
                ToolInputBox(text: input.text, markdown: input.markdown, maxHeight: 200)
              }
            }
          case .targets:
            CaptionedSection(caption: "Sends to") { ForEach(details.targets, id: \.self) { InlineText(plain: $0) } }
          case .callouts:
            CaptionedSection(caption: "Callouts") {
              ForEach(Array(callouts.enumerated()), id: \.offset) { CalloutView(callout: $1) }
            }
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
          case .pullRequest:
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
          case .waits:
            CaptionedSection(caption: "Waits") {
              ForEach(session.waits, id: \.id) { InlineText($0.lineText(names: names)) }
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
      .padding(.top, 6)
    } label: {
      SectionTitle(text: "Details")
    }
    .onAppear { if open { load() } }
    .onChange(of: open) {
      guard open else { return }
      scrollsToNewestStep = true
      // Steps loaded earlier can show before this runs, and then their onAppear has already passed.
      if Self.context(for: ref, in: model.itemContexts[session.id])?.steps.isEmpty == false {
        scrollToNewestStepIfAsked()
      }
      load()
    }
  }

  private func load() {
    model.loadItemContext(session.id, steps: steps)
    if showsRecentEvents { model.loadEvents(session.id) }
  }

  /// The id of the steps' box in the Inbox's detail pane. Its bottom is the newest step.
  private static let stepsBoxID = "CardDetails.steps"

  /// Scrolls the pane to the newest step after the user opens Details. A Details that starts open leaves the pane
  /// at the Summary.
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

/// Content under a caption, as Details shows each of its parts.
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

/// A "Read full reply" button that shows the session's last reply in place.
struct ReplyDisclosure: View {
  let text: String
  @State private var open = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Button(open ? "Hide full reply" : "Read full reply") { open.toggle() }
        .linkButton()
        .accessibilityHint(open ? "Hides the session's last reply" : "Shows the session's last reply here")
      if open { MarkdownView(text: text) }
    }
  }
}

extension EnvironmentValues {
  /// The Inbox's detail pane, which scrolls the whole card. A text box in it drops its own height cap.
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
