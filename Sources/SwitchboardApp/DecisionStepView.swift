import SwiftUI
import SwitchboardCore

/// What has the keyboard in the step view: the view itself, whose keys
/// move through the steps, the typed answer's field, or the field that asks about the decision.
enum DecisionFocus: Hashable {
  case steps, other
  case ask(ref: String, decision: Int)

  var isTextField: Bool { self != .steps }
}

/// The Inbox card's decisions, one step at a time, with a strip of named steps that
/// works as tabs and a Review step that submits every answer in one message.
/// The answers live in sbd. The view sends each one as the user gives it.
struct DecisionStepView: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let list: DecisionList
  @Binding var step: DecisionStep?
  var focus: FocusState<DecisionFocus?>.Binding
  /// Opens the field that asks the session about the current decision, which is outside this view.
  let openAsk: () -> Void
  @State private var confirmingStale = false
  @State private var confirmingDiscard = false
  @State private var confirmingNewer = false
  @State private var finishingFirst = false

  private var actions: DecisionActions { DecisionActions(model: model, session: session.id, list: list, step: $step) }
  private var steps: DecisionSteps { actions.steps }
  private var current: DecisionStep { actions.current }
  private var decision: PendingDecision? { actions.decision }
  /// Why sbd refuses an answer, Submit, or Discard now, or nil.
  private var pendingAskReason: String? { list.pendingAskReason }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      if !list.newer.isEmpty, !finishingFirst { newerBanner() }
      DecisionStepStrip(list: list, current: current) { step = $0 }
      if let decision {
        decisionBody(decision)
      } else {
        review()
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .onChange(of: list.pendingAsk) { asked, now in
      // VoiceOver does not announce the answer that replaces the spinner on the next poll.
      guard let asked, now == nil, let done = list.exchanges.last(where: { $0.number == asked && !$0.pending })
      else { return }
      let name = list.decisions.first { $0.number == asked }?.header ?? "decision \(asked)"
      let text =
        done.reply.map { "Answer about \(name): \(String($0.prefix(300)))" }
        ?? "Your question about \(name) got no answer: \(done.error ?? "")"
      AccessibilityNotification.Announcement(text).post()
    }
    .background {
      Color.clear.contentShape(Rectangle()).onTapGesture { focus.wrappedValue = .steps }
    }
    .focusable()
    .focused(focus, equals: .steps)
    .focusEffectDisabled()
    .onKeyPress(phases: .down, action: handle)
  }

  // MARK: Keys

  private func handle(_ press: KeyPress) -> KeyPress.Result {
    guard
      let action = DecisionSteps.keyAction(
        press.key, modifiers: press.modifiers, onReview: current == .review, options: decision?.options.count ?? 0,
        focus: focus.wrappedValue)
    else { return .ignored }
    switch action {
    case .next: step = steps.next(from: current)
    case .previous: step = steps.previous(from: current)
    case .review: step = .review
    case .pick(let n): actions.pick(n)
    case .focusOther: focus.wrappedValue = .other
    case .focusAsk: openAsk()
    case .skip: actions.skip()
    case .submit: submit()
    }
    return .handled
  }

  // MARK: One decision

  private func decisionBody(_ decision: PendingDecision) -> some View {
    let answer = list.answer(decision.number)
    return VStack(alignment: .leading, spacing: 8) {
      InlineText(plain: decision.question).cardQuestion()
      if let context = decision.context, !context.isEmpty { DecisionContext(text: context).padding(.bottom, 8) }
      ForEach(decision.options.indices, id: \.self) { i in
        optionBox(decision, i, picked: answer?.labels?.contains(decision.options[i].label) == true)
      }
      OtherAnswer(
        session: session.id, ref: list.ref, decision: decision, answered: answer?.text,
        disabledReason: pendingAskReason,
        draft: model.otherAnswerDraft(
          session: session.id, ref: list.ref, decision: decision.number, about: decision),
        focus: focus)
      if let pendingAskReason { PendingAskNote(reason: pendingAskReason) }
      let exchanges = list.exchanges(about: decision.number)
      if !exchanges.isEmpty { DecisionThread(exchanges: exchanges).padding(.top, 8) }
    }
    .id(decision.number)
  }

  private func optionBox(_ decision: PendingDecision, _ i: Int, picked: Bool) -> some View {
    let option = decision.options[i]
    return Button {
      actions.pick(i + 1)
    } label: {
      OptionCardLabel(
        mark: .number(i + 1, on: picked, checkbox: decision.multiSelect), title: option.label,
        description: option.detail, tag: option.recommended ? "Recommended" : nil)
    }
    .buttonStyle(OptionCardStyle(ticked: picked))
    .disabled(pendingAskReason != nil)
    .help(pendingAskReason ?? (i < 9 ? "Press \(i + 1)" : ""))
    .accessibilityLabel(option.recommended ? "\(option.label), recommended" : option.label)
    .accessibilityHint(option.detail ?? "")
    .accessibilityAddTraits(picked ? .isSelected : [])
  }

  // MARK: Review

  private func review() -> some View {
    let recommendable = list.decisions.filter { d in
      list.answer(d.number) == nil && d.options.contains(where: \.recommended)
    }
    return VStack(alignment: .leading, spacing: 10) {
      Text("Review your answers").cardQuestion()
      ForEach(list.decisions, id: \.number) { reviewRow($0) }
      if !recommendable.isEmpty {
        let count = recommendable.count
        Button("Use the recommendation for \(count) unanswered decision\(count == 1 ? "" : "s")") {
          for d in recommendable {
            guard let i = d.options.firstIndex(where: \.recommended) else { continue }
            model.answerDecision(session.id, ref: list.ref, number: d.number, .options([i + 1]))
          }
        }
        .disabled(pendingAskReason != nil)
        .help(pendingAskReason ?? "")
      }
      submitBox()
      if session.decisions != nil { discard() }
    }
  }

  private func reviewRow(_ d: PendingDecision) -> some View {
    let answer = list.answer(d.number).map {
      DecisionList.text(of: $0, for: d, skip: "Not decided", recommended: " (recommended)", period: false)
    }
    return HStack(alignment: .firstTextBaseline, spacing: 8) {
      Text("\(d.number)").monospacedDigit().secondaryText()
      VStack(alignment: .leading, spacing: 2) {
        InlineText(plain: d.header).fontWeight(.medium)
        InlineText(plain: answer ?? "(unanswered)").font(.callout)
          .foregroundStyle(answer == nil ? .primary : .secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .textSelection(.enabled)
      Spacer(minLength: 8)
      Button("Edit") { step = .decision(d.number) }
        .accessibilityLabel("Edit \(d.header)")
    }
    .accessibilityElement(children: .contain)
  }

  private func submitBox() -> some View {
    let message = list.message
    let open = list.unanswered.map(String.init)
    let sendable = message != nil && pendingAskReason == nil
    let note =
      pendingAskReason.map { "\($0)." }
      ?? message.map { "Sends:\n\($0)" }
      ?? "Off until decision\(open.count == 1 ? "" : "s") \(englishList(open)) \(open.count == 1 ? "has" : "have") an answer."
    return VStack(alignment: .leading, spacing: 8) {
      Button(action: submit) {
        OptionCardLabel(mark: .go, title: "Submit", note: note, shortcut: sendable)
      }
      .buttonStyle(OptionCardStyle(prominent: sendable))
      .disabled(!sendable || model.deciding.contains("\(session.id)/submit"))
      .primaryShortcut(true)
      .accessibilityLabel("Submit the answers")
      .accessibilityHint(note)
      if confirmingStale {
        confirmation(
          "The session replied since these decisions. Send your answers anyway?", action: "Send Anyway",
          disabledReason: pendingAskReason
        ) {
          model.submitDecisions(session.id, stale: true)
        } cancel: {
          confirmingStale = false
        }
      }
    }
  }

  private func submit() {
    actions.submit { confirmingStale = true }
  }

  @ViewBuilder
  private func discard() -> some View {
    if confirmingDiscard {
      confirmation(
        "Discard your answers to these decisions?", action: "Discard Answers", disabledReason: pendingAskReason
      ) {
        model.discardDecisions(session.id)
      } cancel: {
        confirmingDiscard = false
      }
    } else {
      Button("Discard answers…") { confirmingDiscard = true }
        .disabled(pendingAskReason != nil || model.deciding.contains("\(session.id)/discard"))
        .help(pendingAskReason ?? "")
        .accessibilityLabel("Discard answers")
        .accessibilityHint(pendingAskReason ?? "")
    }
  }

  // MARK: Newer decisions

  private func newerBanner() -> some View {
    let count = list.newer.count
    let style = CalloutView.style(.decision)
    return VStack(alignment: .leading, spacing: 8) {
      Label("The session replied with \(count) new decision\(count == 1 ? "" : "s").", systemImage: style.icon)
        .fontWeight(.medium)
      if confirmingNewer {
        confirmation(
          "Discard your answers to these decisions and answer the new ones?", action: "Discard Answers",
          disabledReason: pendingAskReason
        ) {
          model.discardDecisions(session.id)
        } cancel: {
          confirmingNewer = false
        }
      } else {
        WrappingRow(spacing: 8) {
          Button("Answer the new ones…") { confirmingNewer = true }
            .disabled(pendingAskReason != nil)
            .help(pendingAskReason ?? "")
          Button("Finish these first") { finishingFirst = true }
        }
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .calloutChrome(style.color)
  }

  /// A question that the card asks inside itself, with a button that does the
  /// change and Cancel. `disabledReason` turns the change off and says why.
  private func confirmation(
    _ question: String, action: String, disabledReason: String? = nil, confirm: @escaping () -> Void,
    cancel: @escaping () -> Void
  ) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(question).fixedSize(horizontal: false, vertical: true)
      HStack {
        Button(action) {
          cancel()
          confirm()
        }
        .disabled(disabledReason != nil)
        .help(disabledReason ?? "")
        Button("Cancel", action: cancel)
      }
      if let disabledReason { PendingAskNote(reason: disabledReason) }
    }
  }
}

/// The context of a question, which shows whole unless it is long.
private struct DecisionContext: View {
  let text: String
  @State private var showsAll = false

  var body: some View {
    let cuts = LongText.cuts(text)
    VStack(alignment: .leading, spacing: 4) {
      InlineText(plain: text).font(TypeScale.summary.font).secondaryText().textSelection(.enabled)
        .lineLimit(cuts && !showsAll ? 4 : nil)
        .fixedSize(horizontal: false, vertical: true)
      if cuts { ShowAllButton(showsAll: $showsAll) }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// One step per decision, by its number and name, and Review. A step shows whether its decision is unanswered,
/// answered, or skipped, and a click goes to it.
struct DecisionStepStrip: View {
  let list: DecisionList
  let current: DecisionStep
  let go: (DecisionStep) -> Void

  static let minimumColumn: CGFloat = 100
  static let spacing: CGFloat = 8

  /// How many equal columns hold `count` steps in `width`. The steps wrap into rows when they don't all fit.
  static func columns(count: Int, width: CGFloat) -> Int {
    max(1, min(count, Int((width + spacing) / (minimumColumn + spacing))))
  }

  /// The decision's own number, which the submitted message and `sb decide` use, and its name.
  static func title(_ d: PendingDecision) -> String { "\(d.number). \(d.header)" }

  private enum Status: String {
    case unanswered, answered, skipped
  }

  var body: some View {
    let marks = list.threadMarks
    StepColumns {
      ForEach(Array(list.decisions.enumerated()), id: \.element.number) { i, d in
        let answer = list.answer(d.number)
        let status = answer == nil ? Status.unanswered : answer?.skip == true ? .skipped : .answered
        step(
          .decision(d.number), title: Self.title(d), status: status, mark: marks[d.number],
          help: "\(d.header): \(d.question)",
          label:
            "\(d.header), step \(i + 1) of \(list.decisions.count + 1), \(status.rawValue)\(Self.spoken(marks[d.number]))"
        )
        .clickAnchor("card-step-\(d.number)")
      }
      step(
        .review, title: "Review", status: .unanswered, mark: nil, help: "Every answer and Submit (R)", label: "Review"
      )
      .clickAnchor("card-step-review")
    }
  }

  private static func spoken(_ mark: DecisionThreadMark?) -> String {
    switch mark {
    case .asked: ", you asked about it"
    case .answering: ", the session is answering your question"
    case nil: ""
    }
  }

  private func step(
    _ target: DecisionStep, title: String, status: Status, mark: DecisionThreadMark?, help: String, label: String
  ) -> some View {
    let here = current == target
    return Button {
      go(target)
    } label: {
      VStack(alignment: .leading, spacing: 7) {
        bar(status, here: here)
        HStack(alignment: .firstTextBaseline, spacing: 4) {
          switch status {
          case .answered: Image(systemName: "checkmark").fontWeight(.semibold)
          case .skipped: Image(systemName: "minus").fontWeight(.semibold)
          case .unanswered: EmptyView()
          }
          Text(verbatim: title).fontWeight(here ? .semibold : .regular).lineLimit(2).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
          threadMark(mark)
        }
        .font(TypeScale.secondary.font)
        .foregroundStyle(here ? Ink.primary : Ink.tertiary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(help)
    .accessibilityLabel(label)
    .accessibilityAddTraits(here ? .isSelected : [])
  }

  private func bar(_ status: Status, here: Bool) -> some View {
    let color = here ? Surface.accent : status == .answered ? Surface.accent.opacity(0.45) : Surface.line
    let dash: [CGFloat] = !here && status == .skipped ? [5, 6] : []
    return StepBarLine().stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: dash)).frame(height: 3)
  }

  /// A speech mark on a decision that the user asked about, and a spinner while the session answers.
  @ViewBuilder
  private func threadMark(_ mark: DecisionThreadMark?) -> some View {
    switch mark {
    case .asked:
      Image(systemName: "bubble.left.fill").font(.system(size: 11))
    case .answering:
      ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
        // A spinner that VoiceOver sees splits the step's button into parts.
        .accessibilityHidden(true)
    case nil:
      EmptyView()
    }
  }
}

private struct StepBarLine: Shape {
  func path(in rect: CGRect) -> Path {
    Path { path in
      path.move(to: CGPoint(x: rect.minX + 1.5, y: rect.midY))
      path.addLine(to: CGPoint(x: rect.maxX - 1.5, y: rect.midY))
    }
  }
}

/// Places the steps in equal columns, in as many rows as they need.
private struct StepColumns: Layout {
  static let rowSpacing: CGFloat = 10

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let spacing = DecisionStepStrip.spacing
    let ideal = CGFloat(subviews.count) * (DecisionStepStrip.minimumColumn + spacing) - spacing
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
    let heights = rows(subviews, width: width).map(\.height)
    return CGSize(
      width: width, height: heights.reduce(0, +) + Self.rowSpacing * CGFloat(max(heights.count - 1, 0)))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    var y = bounds.minY
    for row in rows(subviews, width: bounds.width) {
      for (i, view) in row.views.enumerated() {
        view.place(
          at: CGPoint(x: bounds.minX + CGFloat(i) * (row.column + DecisionStepStrip.spacing), y: y),
          proposal: ProposedViewSize(width: row.column, height: nil))
      }
      y += row.height + Self.rowSpacing
    }
  }

  private func rows(_ subviews: Subviews, width: CGFloat) -> [(
    views: ArraySlice<LayoutSubview>, column: CGFloat, height: CGFloat
  )] {
    let views = Array(subviews)
    let columns = DecisionStepStrip.columns(count: views.count, width: width)
    let column = max(0, (width - DecisionStepStrip.spacing * CGFloat(columns - 1)) / CGFloat(columns))
    return stride(from: 0, to: views.count, by: columns).map { start in
      let row = views[start..<min(start + columns, views.count)]
      let height = row.map { $0.sizeThatFits(ProposedViewSize(width: column, height: nil)).height }.max() ?? 0
      return (row, column, height)
    }
  }
}

/// The actions of the current step, under the card's scrolling body, so they stay in view on a
/// short window. sbd's refusal of an answer, a question, Submit, or Discard shows here.
struct DecisionStepBar: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let list: DecisionList
  @Binding var step: DecisionStep?
  let openAsk: () -> Void
  @State private var oneRow = true

  /// The width that holds every button in one row.
  static let oneRowWidth: CGFloat = 430

  static func fitsOneRow(_ width: CGFloat) -> Bool { width >= oneRowWidth }

  var body: some View {
    let actions = DecisionActions(model: model, session: session.id, list: list, step: $step)
    VStack(alignment: .leading, spacing: 6) {
      RefusalLabel(refusal: model.decisionErrors[session.id])
      if let decision = actions.decision, !oneRow {
        HStack(spacing: 16) { about(decision, actions) }
        HStack { navigation(actions) }
      } else {
        HStack {
          if let decision = actions.decision { HStack(spacing: 16) { about(decision, actions) } }
          Spacer(minLength: 8)
          navigation(actions)
        }
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .onGeometryChange(for: Bool.self) {
      Self.fitsOneRow($0.size.width)
    } action: {
      oneRow = $0
    }
    .padding(.vertical, 8)
    .announcesRefusal(model.decisionErrors[session.id])
  }

  @ViewBuilder
  private func about(_ decision: PendingDecision, _ actions: DecisionActions) -> some View {
    let skipped = list.answer(decision.number)?.skip == true
    Button(skipped ? "Skipped" : "Skip") { actions.skip() }
      .buttonStyle(.borderless)
      .disabled(skipped || list.pendingAskReason != nil)
      .help(list.pendingAskReason ?? "Answers \"\(DecisionList.skipText)\" (S)")
      .accessibilityLabel(skipped ? "\(decision.header) is skipped" : "Skip \(decision.header)")
      .clickAnchor("card-skip")
    AskButton(
      decision: decision,
      draft: model.askDraft(session: session.id, ref: list.ref, decision: decision.number, about: decision),
      isOpen: model.asksDecision(session: session.id, ref: list.ref, decision: decision.number), open: openAsk)
  }

  @ViewBuilder
  private func navigation(_ actions: DecisionActions) -> some View {
    let steps = actions.steps
    let current = actions.current
    Button {
      step = steps.previous(from: current)
    } label: {
      Label("Back", systemImage: "chevron.left")
    }
    .disabled(steps.previous(from: current) == current)
    .help("Previous question ([)")
    .accessibilityLabel("Back")
    .clickAnchor("card-back")
    if current != .review {
      let next = steps.next(from: current)
      Button {
        step = next
      } label: {
        Label(next == .review ? "Review" : "Next", systemImage: "chevron.right").labelStyle(TrailingIcon())
      }
      .buttonStyle(.borderedProminent)
      .primaryShortcut(true)
      .help(
        "\(next == .review ? "Review every answer" : "Next question") (\(AppShortcut.glyphs(AppShortcut.decisionNext.keys[0])) or \(AppShortcut.primaryAction.glyphs))"
      )
      .accessibilityLabel(next == .review ? "Review" : "Next")
      .clickAnchor("card-next")
    }
  }

  private struct TrailingIcon: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
      HStack(spacing: 4) {
        configuration.title
        configuration.icon
      }
    }
  }
}

/// Opens the field that asks the session about a decision. A pencil marks a closed field with unsent text.
private struct AskButton: View {
  let decision: PendingDecision
  @ObservedObject var draft: MessageField.Draft
  let isOpen: Bool
  let open: () -> Void

  var body: some View {
    let unsent = !isOpen && !draft.text.isBlank
    Button(action: open) {
      HStack(spacing: 4) {
        if unsent { Image(systemName: "pencil") }
        Text("Ask about this")
      }
    }
    .buttonStyle(.borderless)
    .help("Ask the session a question about this (A)")
    .accessibilityLabel("Ask about this")
    .accessibilityValue(unsent ? "Unsent question" : "")
    .clickAnchor("card-ask")
  }
}

/// The last option of a decision: a field for an answer in the user's own words. A typed
/// answer replaces any picked option. The row shows the answer that sbd
/// recorded, because the field empties once sbd accepts it.
struct OtherAnswer: View {
  @EnvironmentObject var model: BoardModel
  let session: String
  let ref: String
  let decision: PendingDecision
  let answered: String?
  /// Why sbd refuses an answer now, or nil.
  let disabledReason: String?
  @ObservedObject var draft: MessageField.Draft
  var focus: FocusState<DecisionFocus?>.Binding

  /// Text that sbd doesn't hold yet must not read as an answer.
  static func note(answered: String?, text: String) -> String? {
    text.isBlank ? answered.map { "Your answer: \($0)" } : "Press Return to use this answer"
  }

  var body: some View {
    let note = Self.note(answered: answered, text: draft.text)
    TypedAnswerRow(
      mark: .number(decision.options.count + 1, on: answered != nil, checkbox: false), ticked: answered != nil,
      note: note, focus: { focus.wrappedValue = .other }
    ) {
      TextField(TypedAnswer.prompt, text: $draft.text, axis: .vertical)
        .focused(focus, equals: .other)
        .sendsOnReturn(send)
        .onExitCommand { focus.wrappedValue = .steps }
        .accessibilityLabel("Your own answer to \(decision.header)")
        .accessibilityHint(note ?? "")
      if !draft.text.isBlank {
        Button("Answer", action: send)
          .disabled(disabledReason != nil || model.deciding.contains("\(session)/\(decision.number)"))
          .help(disabledReason ?? "")
          .accessibilityLabel("Answer \(decision.header) with the typed text")
      }
    }
    .help(disabledReason ?? "Press \(decision.options.count + 1) or O")
  }

  /// Return sends too, so it checks the pending question that turns the Answer button off.
  private func send() {
    guard disabledReason == nil else { return }
    Self.submit($draft.text, session: session, ref: ref, decision: decision.number, to: model)
  }

  /// Sends the trimmed text as the decision's answer, as a reply option sends its text.
  static func submit(_ text: Binding<String>, session: String, ref: String, decision: Int, to model: BoardModel) {
    TextOption.submit(text) { model.answerDecision(session, ref: ref, number: decision, .text($0), answered: $1) }
  }
}

/// Places its children in rows from the leading edge, and starts a new row
/// when the next child doesn't fit the width. A child wider than a whole row gets the row's width.
struct WrappingRow: Layout {
  var spacing: CGFloat = 8
  /// The space between rows, or nil for `spacing`.
  var lineSpacing: CGFloat?

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
    let size = flow.size(Array(subviews), limit: width ?? .infinity)
    return CGSize(width: width ?? size.width, height: size.height)
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    flow.place(Array(subviews), at: bounds.origin, limit: bounds.width)
  }

  private var flow: WrappingFlow {
    WrappingFlow(lineSpacing: lineSpacing ?? spacing) { _, _ in spacing }
  }
}

/// The rows of a `WrappingRow`, for a layout that places other children too.
struct WrappingFlow {
  /// The space between rows.
  let lineSpacing: CGFloat
  /// The space between two children on a row.
  let gap: (LayoutSubview, LayoutSubview) -> CGFloat

  func size(_ subviews: [LayoutSubview], limit: CGFloat) -> CGSize {
    let rows = rows(subviews, limit: limit)
    return CGSize(
      width: rows.map(\.width).max() ?? 0,
      height: rows.map(\.height).reduce(0, +) + lineSpacing * CGFloat(max(rows.count - 1, 0)))
  }

  func place(_ subviews: [LayoutSubview], at origin: CGPoint, limit: CGFloat) {
    var y = origin.y
    for row in rows(subviews, limit: limit) {
      for (view, size, x) in row.children {
        view.place(
          at: CGPoint(x: origin.x + x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
      }
      y += row.height + lineSpacing
    }
  }

  private static func size(_ subview: LayoutSubview, limit: CGFloat) -> CGSize {
    let ideal = subview.sizeThatFits(.unspecified)
    return ideal.width <= limit ? ideal : subview.sizeThatFits(ProposedViewSize(width: limit, height: nil))
  }

  private struct Row {
    var children: [(view: LayoutSubview, size: CGSize, x: CGFloat)] = []
    var height: CGFloat = 0

    var width: CGFloat { children.last.map { $0.x + $0.size.width } ?? 0 }
  }

  private func rows(_ subviews: [LayoutSubview], limit: CGFloat) -> [Row] {
    var rows: [Row] = []
    var row = Row()
    for view in subviews {
      let size = Self.size(view, limit: limit)
      var x = row.children.last.map { row.width + gap($0.view, view) } ?? 0
      if !row.children.isEmpty, x + size.width > limit {
        rows.append(row)
        row = Row()
        x = 0
      }
      row.children.append((view, size, x))
      row.height = max(row.height, size.height)
    }
    if !row.children.isEmpty { rows.append(row) }
    return rows
  }
}
