import Combine
import SwiftUI
import SwitchboardCore

/// Where a card shows, which sets its heading, its box, and whether it offers the terminal.
enum CardPlacement: Equatable {
  /// Above the session's terminals.
  case terminals
  /// The card that the Inbox item asks about.
  case inboxOwn(CardLead)
  /// Another card in the same pane.
  case inboxOther

  /// The Inbox shows the session's summary in place of its terminal.
  var offersTerminal: Bool { self != .terminals }
  /// What shows under the heading of the item's own card, or nil for another card.
  var lead: CardLead? {
    if case .inboxOwn(let lead) = self { lead } else { nil }
  }
}

/// A permission prompt, a question, a group message, a folder trust prompt, a new MCP servers
/// prompt, an MCP server request, a script proposal, or a host's request to start a session on this Mac, answered
/// without opening the session.
struct CardView: View {
  /// What the user picked or typed on the card and has not sent. BoardModel keeps one per card, so it outlives the view.
  final class Draft: ObservableObject {
    var message: String {
      get { messageField.text }
      set { messageField.text = newValue }
    }
    /// `MessageDrafts` holds the text fields, so their text outlives the card.
    let messageField: MessageField.Draft
    /// Typed text for each question, which wins over its picks.
    let typed: [MessageField.Draft]
    /// The labels picked for each question, by the question's index.
    @Published var picks: [Int: Set<String>] = [:]
    private var changes: AnyCancellable?

    init(message: MessageField.Draft, typed: [MessageField.Draft]) {
      messageField = message
      self.typed = typed
      changes = Publishers.MergeMany(([message] + typed).map(\.objectWillChange))
        .sink { [weak self] in self?.objectWillChange.send() }
    }

    /// Empties the fields whose text an answer sent, unless the user changed it meanwhile.
    func clear(sentMessage: String, sentAnswers: [String]) {
      messageField.clear(ifStill: sentMessage)
      for (field, sent) in zip(typed, sentAnswers) { field.clear(ifStill: sent) }
    }
  }

  @EnvironmentObject var model: BoardModel
  let card: Card
  @ObservedObject var draft: Draft
  var placement = CardPlacement.terminals
  /// The question whose typed answer has the keyboard.
  @FocusState private var typing: Int?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if card.hookClosed {
        HStack(alignment: .firstTextBaseline) {
          Label(Self.hookClosedCaption(card), systemImage: "keyboard").secondaryCaption()
          if placement.offersTerminal {
            Spacer(minLength: 8)
            OpenTerminalButton().controlSize(.small)
          }
        }
      }
      switch card.kind {
      case .permission: permission
      case .question: questions.disabled(card.needsTerminal)
      case .send: groupMessage
      case .trust: trust
      case .account: account
      case .projectServers: projectServers
      case .mcp: mcpRequest
      case .script: scriptProposal
      case .localStart: localStart
      }
      RefusalLabel(refusal: model.cardErrors[card.id])
    }
    .announcesRefusal(model.cardErrors[card.id])
    .disabled(model.answering.contains(card.id))
    .frame(maxWidth: .infinity, alignment: .leading)
    .modifier(CardBox(shows: placement.lead == nil))
  }

  /// The card's heading, Claude's description of the call, and in the item's own card, the lead under them.
  @ViewBuilder
  private func heading(_ text: String, description: String? = nil) -> some View {
    if let lead = placement.lead {
      Text(verbatim: text).cardQuestion()
      if let description {
        InlineText(plain: "Claude describes it as \u{201C}\(description)\u{201D}.")
          .font(TypeScale.summary.font).secondaryText().textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
      }
      CardLeadView(lead: lead, session: card.session)
    } else {
      Text(verbatim: text).font(TypeScale.heading.font).accessibilityAddTraits(.isHeader)
      if let description { InlineText(plain: description).secondaryText() }
    }
  }

  /// What an answer does once the card's hook closed. sbd types only into a dialog that it can find on the screen.
  static func hookClosedCaption(_ card: Card) -> String {
    let closed = "Claude Code stopped waiting on Switchboard."
    guard !card.needsTerminal else {
      return "\(closed) Switchboard can't read this prompt's dialog, so answer it in the terminal."
    }
    return card.kind == .permission
      ? "\(closed) Your answer is typed into the terminal."
      : "\(closed) Answering cancels the terminal's question and sends your answers as a message."
  }

  private var permission: some View {
    let extras = card.offeredExtras.map { (extra: $0, note: card.note($0)) }
    return VStack(alignment: .leading, spacing: 8) {
      heading(
        placement == .terminals ? "Claude wants to use \(card.tool)" : card.permissionQuestion,
        description: card.claudesDescription)
      ToolInputBox(text: card.details, markdown: card.markdown, maxHeight: 160).clickAnchor("card-command")
      if placement != .terminals, let other = card.otherInput {
        CaptionedSection(caption: "Other input") { Self.textBox(other, maxHeight: 80) }
      }
      Group {
        if placement.lead != nil {
          WrappingRow(spacing: 8) { permissionButtons(extras) }
          denyField
        } else {
          HStack {
            permissionButtons(extras)
            denyField
          }
        }
      }
      .disabled(card.needsTerminal)
      Text("Deny without a message stops the turn. With a message, Claude reads it and goes on.")
        .secondaryCaption()
      ForEach(extras.compactMap(\.note), id: \.self) { note in
        Text(note).secondaryCaption()
      }
    }
  }

  @ViewBuilder
  private func permissionButtons(_ extras: [(extra: AllowExtra, note: String?)]) -> some View {
    Button("Allow") { model.answer(card, behavior: "allow") }
      .buttonStyle(.borderedProminent)
      .clickAnchor("card-allow")
    ForEach(extras, id: \.extra) { extra, note in
      Button(extra.label) { model.answer(card, behavior: "allow", extra: extra) }
        .help(note ?? "")
    }
    Button("Deny", action: deny)
  }

  private var denyField: some View {
    TextField("Message for Claude (optional)", text: $draft.message, axis: .vertical)
      .textFieldStyle(.roundedBorder)
      .sendsOnReturn { if Self.deniesOnReturn(draft.message) { deny() } }
  }

  private var trust: some View {
    VStack(alignment: .leading, spacing: 8) {
      heading("Claude Code asks whether you trust this folder")
      Self.textBox(card.summary, maxHeight: 80)
      if let note = card.trustNote() { Text(verbatim: note) }
      HStack {
        Group {
          Button("Trust") { model.answer(card, behavior: "allow") }
            .buttonStyle(.borderedProminent)
          Button("Exit") { model.answer(card, behavior: "deny") }
        }
        .disabled(card.trustNeedsTerminal)
        if placement.offersTerminal, card.trustNeedsTerminal { OpenTerminalButton() }
      }
      Text(
        "Trust lets Claude Code read, edit, and run files here. Exit stops it and keeps your message for the next start."
      )
      .secondaryCaption()
    }
  }

  /// The names come from the checkout's `.mcp.json`, so they show verbatim.
  @ViewBuilder
  private var projectServers: some View {
    if let dialog = card.serversDialog {
      VStack(alignment: .leading, spacing: 8) {
        heading("Claude Code found \(dialog.counted) in this project")
        if !dialog.servers.isEmpty { Self.textBox(dialog.servers.joined(separator: "\n"), maxHeight: 100) }
        HStack {
          Group {
            Button(dialog.enableLabel) { model.answer(card, behavior: "allow") }
            Button(dialog.rejectLabel) { model.answer(card, behavior: "deny") }
          }
          .disabled(!dialog.isComplete)
          if placement.offersTerminal, !dialog.isComplete { OpenTerminalButton() }
        }
        Text(verbatim: dialog.note).secondaryCaption()
      }
    }
  }

  private var account: some View {
    let dialog = card.accountDialog
    let picks = dialog?.canPick == true
    return VStack(alignment: .leading, spacing: 8) {
      heading("Claude Code asks which account continues this session")
      Self.textBox("Logged in as \(card.summary)", maxHeight: 40)
      if picks {
        HStack {
          Button("Copy and continue") { model.answer(card, behavior: "allow") }
            .buttonStyle(.borderedProminent)
          Button("Exit") { model.answer(card, behavior: "deny") }
        }
      }
      HStack(alignment: .firstTextBaseline) {
        Text(
          verbatim: picks
            ? "Copy and continue copies the session to this login. "
              + (dialog?.keepsMessage == true
                ? "Exit stops Claude Code and keeps your message for the next start. "
                : "Exit stops Claude Code. ")
              + "To sign in as another account, choose Change login in the terminal."
            : "Switchboard can't read the prompt's menu, as when the terminal is too narrow for it. "
              + "Answer it in the terminal."
        )
        .secondaryCaption()
        if placement.offersTerminal {
          Spacer(minLength: 8)
          OpenTerminalButton().controlSize(.small)
        }
      }
    }
  }

  /// Claude wrote the reason. It can quote PR comments or logs, so it shows verbatim and is never read as
  /// Markdown.
  private var mcpRequest: some View {
    VStack(alignment: .leading, spacing: 8) {
      heading(Triage.capitalized(card.summary))
      if let reason = card.mcpRequest?.reason { Self.textBox(reason, maxHeight: 80) }
      HStack {
        Button("Allow") { model.answer(card, behavior: "allow") }
          .buttonStyle(.borderedProminent)
        Button("Deny") { model.answer(card, behavior: "deny") }
      }
      Text(card.mcpRequest?.effect ?? "")
        .secondaryCaption()
    }
  }

  /// Claude wrote the command and the reason. Allow stores the command as shown, so it shows in full, with each
  /// control character as an escape, and never as Markdown.
  @ViewBuilder
  private var scriptProposal: some View {
    if let proposal = card.scriptProposal?.value {
      VStack(alignment: .leading, spacing: 8) {
        let asker = model.allSessions.first { $0.id == card.session }?.name ?? card.session
        heading("\(asker) wants to \(proposal.whatText)")
        VStack(alignment: .leading, spacing: 2) {
          Text(verbatim: "In \(proposal.targetName) · \(proposal.folder)")
          Text(verbatim: proposal.timingText)
        }
        .secondaryCaption()
        Self.textBox(proposal.command.printableLines, maxHeight: 160)
          .accessibilityLabel("Command: \(proposal.command.printable)")
          .clickAnchor("script-card-\(card.id)-command")
        if let before = proposal.before {
          Text("Replaces").secondaryCaption()
          Self.textBox(before.command.printableLines, maxHeight: 80)
            .accessibilityLabel("Replaces: \(before.command.printable)")
        }
        if !proposal.reason.isEmpty { Self.textBox(proposal.reason, maxHeight: 60) }
        HStack {
          Button("Allow") { model.answer(card, behavior: "allow") }
            .help("Store the loop. Its command then runs on the interval with no permission prompt.")
            .clickAnchor("script-card-\(card.id)-allow")
          Button("Deny") { model.answer(card, behavior: "deny") }
          Spacer()
          ExpiryLabel(ms: proposal.expires)
        }
        Text("Nothing runs until you allow it. \(ScriptProposal.worktreeNote)")
          .secondaryCaption()
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  /// A session on a host wrote the request, and Allow starts exactly what the card shows. So it shows every value in
  /// each placement, reads nothing as Markdown, and gives each value a `Text` of its own in a column of its own, where a value
  /// that wraps can't read as another row. The prompt's box doesn't scroll, because a cut at the end of a line would
  /// look like the prompt's end beside Allow.
  @ViewBuilder
  private var localStart: some View {
    if let proposal = card.localStart?.value {
      let starting = card.starting == true
      VStack(alignment: .leading, spacing: 8) {
        heading("\(card.session) on \(proposal.host) asks to start a session on this Mac")
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
          ForEach(proposal.settings, id: \.label) { row in
            GridRow {
              Text(verbatim: row.label).secondaryText().fixedSize()
              Text(verbatim: Self.leftToRight(row.value.printable))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
          }
        }
        LocalStartPrompt(prompt: proposal.request.prompt)
        HStack {
          Group {
            // A copy without what sbd resolved on this Mac doesn't show what would start.
            Button("Allow") { model.answer(card, behavior: "allow") }
              .disabled(proposal.mac == nil)
            Button("Deny") { model.answer(card, behavior: "deny") }
          }
          .disabled(starting)
          Spacer()
          if !starting { ExpiryLabel(ms: proposal.expires) }
        }
        Text(
          starting
            ? "Starting the session on this Mac…"
            : "Nothing starts until you allow it. Read the whole prompt first, because the new session follows it on this Mac."
        )
        .secondaryCaption()
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  /// The text with each line laid out from the left. A line whose first letter is Hebrew or Arabic is otherwise laid out
  /// from the right, and its parts show in another order than the one that Claude reads. Each line then starts with an
  /// invisible left-to-right mark. Only the drawn text gets the marks, and ASCII text needs none.
  static func leftToRight(_ text: String) -> String {
    guard text.unicodeScalars.contains(where: { !$0.isASCII }) else { return text }
    return text.split(separator: "\n", omittingEmptySubsequences: false).map { "\u{200E}\($0)" }.joined(separator: "\n")
  }

  static func textBox(_ text: String, maxHeight: CGFloat) -> some View { TextBox(text: text, maxHeight: maxHeight) }

  /// Whether Return in the deny message denies. A blank message does not, because a deny without a
  /// message stops Claude's turn.
  static func deniesOnReturn(_ message: String) -> Bool { !message.isBlank }

  private var denyMessage: String { draft.message.trimmed }

  private func deny() { model.answer(card, behavior: "deny", message: denyMessage) }

  /// Claude wrote the text. It can quote PR comments or logs, so it shows
  /// verbatim and is never read as Markdown.
  @ViewBuilder
  private var groupMessage: some View {
    if let message = card.send {
      VStack(alignment: .leading, spacing: 8) {
        // The Inbox lists other sessions' send cards in this session's pane.
        let asker = model.allSessions.first { $0.id == card.session }?.name ?? card.session
        heading("\(asker) wants to send \(message.summary)")
        VStack(alignment: .leading, spacing: 2) {
          ForEach(message.targets, id: \.id) { target in
            HStack(spacing: 6) {
              Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary).accessibilityHidden(true)
              Text(verbatim: target.name)
              Text(verbatim: target.id).captionFont(.monospaced).secondaryText()
            }
          }
        }
        Self.textBox(message.text, maxHeight: 200)
        HStack {
          Button("Send") { model.answer(card, behavior: "allow") }
            .buttonStyle(.borderedProminent)
          Button("Cancel") { model.answer(card, behavior: "deny") }
          Spacer()
          ExpiryLabel(ms: message.expires)
        }
        Text(
          "Nothing is sent until you send it. The text can quote PR comments or logs, so read it before you send it."
        )
        .secondaryCaption()
      }
    }
  }

  @ViewBuilder
  private func questionText(_ q: Question) -> some View {
    if placement.lead != nil {
      // One question's header only repeats the question. It tells several questions apart.
      if card.questions.count > 1, let header = q.header { InlineText(plain: header).sectionLabel() }
      InlineText(plain: q.question).cardQuestion()
      if q.multiSelect { Text("Pick any that apply.").secondaryCaption() }
    } else {
      HStack(spacing: 6) {
        if let header = q.header {
          InlineText(plain: header)
            .pill(.needsYou)
        }
        InlineText(plain: q.question).fontWeight(.medium)
        if q.multiSelect { Text("pick any").secondaryCaption() }
      }
    }
  }

  /// The field for an answer in the user's own words, which is the last option on the Inbox's card.
  @ViewBuilder
  private func typedAnswer(_ i: Int, _ q: Question, _ answers: [String]) -> some View {
    let text = Binding(get: { draft.typed[i].text }, set: { draft.typed[i].text = $0 })
    // A click on a box answers this question, so only typed text needs a button.
    let send = Button("Send") { submit(answers) }.disabled(answers[0].isEmpty)
    let on = !text.wrappedValue.isBlank
    // A card that answers on a click marks no row.
    let mark: OptionCardLabel.Mark = oneClick ? .none : q.multiSelect ? .checkbox(on) : .radio(on)
    let selected: AccessibilityTraits = mark.isOn ? .isSelected : []
    if placement.lead != nil {
      TypedAnswerRow(mark: mark, focus: { typing = i }) {
        TextField(TypedAnswer.prompt, text: text, axis: .vertical)
          .focused($typing, equals: i)
          .sendsOnReturn { if oneClick { submit(answers) } }
          .accessibilityLabel("Your own answer to: \(q.question)")
          .accessibilityAddTraits(selected)
        if oneClick, on { send }
      }
    } else {
      HStack {
        OptionMark(mark: mark).contentShape(Rectangle()).onTapGesture { typing = i }
        TextField("Or type an answer", text: text, axis: .vertical)
          .focused($typing, equals: i)
          .textFieldStyle(.roundedBorder)
          .frame(maxWidth: 360)
          .sendsOnReturn { if oneClick { submit(answers) } }
          .accessibilityAddTraits(selected)
        if oneClick { send }
      }
    }
  }

  private var questions: some View {
    let answers = answers
    return VStack(alignment: .leading, spacing: 14) {
      if let lead = placement.lead { CardLeadView(lead: lead, session: card.session) }
      if card.deferred {
        Label("Claude stopped waiting for this answer. Answering resumes the session.", systemImage: "moon.zzz")
          .secondaryCaption()
      }
      ForEach(Array(card.questions.enumerated()), id: \.offset) { i, q in
        VStack(alignment: .leading, spacing: 6) {
          questionText(q)
          let picks = Self.shownPicks(draft.picks[i], typed: draft.typed[i].text)
          ForEach(q.options, id: \.label) { option in
            let on = picks.contains(option.label)
            let mark: OptionCardLabel.Mark = oneClick ? .go : q.multiSelect ? .checkbox(on) : .radio(on)
            Button {
              if oneClick {
                model.answer(card, answers: [option.label])
              } else {
                pick(i, option.label, multiSelect: q.multiSelect)
              }
            } label: {
              OptionCardLabel(mark: mark, title: option.label, description: option.description)
            }
            .buttonStyle(OptionCardStyle(ticked: mark.isOn))
            .accessibilityAddTraits(mark.isOn ? .isSelected : [])
          }
          typedAnswer(i, q, answers)
        }
      }
      if !oneClick {
        let ready = !answers.contains(where: \.isEmpty)
        Button {
          submit(answers)
        } label: {
          OptionCardLabel(
            mark: .go, title: "Submit",
            note: ready ? nil : card.questions.count == 1 ? OptionPicks.prompt : "Answer each question.")
        }
        .buttonStyle(OptionCardStyle(prominent: ready))
        .disabled(!ready)
      }
    }
  }

  /// Whether a click on an option answers the card at once: one question
  /// that takes one option. Any other card waits for Submit.
  static func answersOnClick(_ questions: [Question]) -> Bool {
    questions.count == 1 && questions.first?.multiSelect == false
  }

  private var oneClick: Bool { Self.answersOnClick(card.questions) }

  /// Answers the card once every question has an answer.
  private func submit(_ answers: [String]) {
    if !answers.contains(where: \.isEmpty) { model.answer(card, answers: answers) }
  }

  private func pick(_ i: Int, _ label: String, multiSelect: Bool) {
    // A click changes the marks that the card shows, and typed text hides the earlier picks.
    var picked = Self.shownPicks(draft.picks[i], typed: draft.typed[i].text)
    if multiSelect {
      if picked.remove(label) == nil { picked.insert(label) }
    } else {
      picked = [label]
    }
    draft.picks[i] = picked
    draft.typed[i].text = ""
  }

  /// The picks that a question marks as selected: none while typed text is the answer in their place.
  static func shownPicks(_ picks: Set<String>?, typed: String) -> Set<String> {
    typed.isBlank ? picks ?? [] : []
  }

  /// A question's answer: its typed text, or its picks in the options' order.
  static func answer(to question: Question, picks: Set<String>?, typed: String) -> String {
    guard typed.isBlank else { return typed.trimmed }
    let picked = shownPicks(picks, typed: typed)
    return question.options.map(\.label).filter(picked.contains).joined(separator: ", ")
  }

  private var answers: [String] {
    card.questions.enumerated().map { i, q in Self.answer(to: q, picks: draft.picks[i], typed: draft.typed[i].text) }
  }
}

/// The tinted box that sets a held card apart from the content around it.
private struct CardBox: ViewModifier {
  let shows: Bool

  func body(content: Content) -> some View {
    if shows {
      content
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(AttentionState.needsYou.color.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(AttentionState.needsYou.color.opacity(0.35)))
    } else {
      content
    }
  }
}

/// What the Inbox item adds to its own card: the summary, which is empty when the card says the same, the callouts, and
/// the link that opens the session's reply.
struct CardLead: Equatable {
  let summary: String
  let callouts: [Callout]
  /// Nil for a session that has no reply and no steps.
  let linkTitle: String?
}

private struct CardLeadView: View {
  let lead: CardLead
  let session: String

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if !lead.summary.isEmpty { MarkdownView(text: lead.summary).environment(\.markdownQuoteCopy, true) }
      if let title = lead.linkTitle { ReplyLink(title: title, session: session) }
      if !lead.callouts.isEmpty { CalloutList(callouts: lead.callouts) }
    }
    .font(TypeScale.summary.font)
  }
}

extension Card {
  /// Whether `CardView` has something to draw. Three kinds draw nothing without the value that sbd reads from the call.
  var drawsContent: Bool {
    switch kind {
    case .permission, .trust, .account, .mcp: true
    case .question: !questions.isEmpty
    case .send: send != nil
    case .script: scriptProposal?.value != nil
    case .localStart: localStart?.value != nil
    case .projectServers: serversDialog != nil
    }
  }

  /// Whether the item's summary says only what the card shows: the call, the questions, or the start.
  var repeatsSummary: Bool { kind == .question || kind == .localStart || (kind == .permission && markdown == nil) }

  /// The heading of a permission card in the Inbox.
  var permissionQuestion: String {
    if markdown != nil { return Triage.planTitle(self) }
    return tool == "Bash" ? "Allow this command?" : "Allow Claude to use \(tool)?"
  }
}

/// The session's open cards above its other content, followed by a divider, or nothing without cards.
struct CardList: View {
  @EnvironmentObject var model: BoardModel
  let cards: [Card]

  var body: some View {
    if !cards.isEmpty {
      // A card with several questions would otherwise squeeze out the content below it.
      ScrollView {
        VStack(spacing: 8) {
          ForEach(cards) { CardView(card: $0, draft: model.draft(for: $0)) }
        }
        .padding(8)
      }
      .frame(maxHeight: 360)
      .fixedSize(horizontal: false, vertical: true)
      Divider().surfaceLine()
    }
  }
}

/// The text verbatim, in a box that scrolls past `maxHeight`.
private struct TextBox: View {
  let text: String
  let maxHeight: CGFloat

  var body: some View {
    ScrollBox(maxHeight: maxHeight) {
      Text(verbatim: text)
        .font(TypeScale.body.font.monospaced())
        .textSelection(.enabled)
    }
  }
}

/// A box that scrolls past `maxHeight`. In the Inbox's detail pane, which scrolls, the box takes the content's full
/// height.
private struct ScrollBox<Content: View>: View {
  @Environment(\.detailScroll) private var detailScroll
  let maxHeight: CGFloat
  @ViewBuilder let content: Content

  var body: some View {
    let content = content.frame(maxWidth: .infinity, alignment: .leading)
    if detailScroll == nil {
      ScrollView { content }
        .frame(maxHeight: maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
    } else {
      let shape = RoundedRectangle(cornerRadius: 8)
      content
        .padding(.vertical, 12).padding(.horizontal, 14)
        .background(shape.fill(Surface.terminal))
        .overlay(shape.strokeBorder(Surface.line))
    }
  }
}

/// A tool call's input. The part that `Card.markdown` names draws as Markdown. A button
/// switches to the whole input verbatim. An input without that part shows verbatim.
struct ToolInputBox: View {
  let text: String
  let markdown: String?
  let maxHeight: CGFloat
  @State private var showsRaw = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      if markdown != nil {
        Button(showsRaw ? "Show formatted" : "Show raw input") { showsRaw.toggle() }
          .linkButton()
          .accessibilityHint(
            showsRaw ? "Draws the call's text as formatted Markdown" : "Shows the call's whole input as JSON")
      }
      if let markdown, !showsRaw {
        ScrollBox(maxHeight: maxHeight) { MarkdownView(text: markdown) }
      } else {
        TextBox(text: text, maxHeight: maxHeight)
      }
    }
  }
}

/// `Expires in` and the time left until `ms`, in milliseconds since the epoch, which counts down as it shows.
struct ExpiryLabel: View {
  let ms: Int64

  var body: some View {
    HStack(spacing: 4) {
      Text("Expires in")
      Text(Date(timeIntervalSince1970: Double(ms) / 1000), style: .relative)
    }
    .secondaryCaption()
  }
}

/// The prompt of a `localStart` card. It is a view of its own, so a change of the board doesn't scan the prompt again.
private struct LocalStartPrompt: View {
  let prompt: String

  var body: some View {
    let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false).count
    let characters = prompt.unicodeScalars.count
    VStack(alignment: .leading, spacing: 8) {
      Text(
        verbatim:
          "Prompt: \(lines) \(lines == 1 ? "line" : "lines"), \(characters) \(characters == 1 ? "character" : "characters")"
      )
      .secondaryCaption()
      CardView.textBox(CardView.leftToRight(prompt.printableLines), maxHeight: .infinity)
    }
  }
}
