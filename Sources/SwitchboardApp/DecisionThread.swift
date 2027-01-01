import SwiftUI
import SwitchboardCore

/// What a decision's step shows about the questions asked about it.
enum DecisionThreadMark: Equatable, Sendable {
  /// The user asked about the decision, and no question waits for its answer.
  case asked
  /// The session is answering a question about the decision.
  case answering
}

extension DecisionList {
  /// The questions about decision `number` and their answers, oldest first.
  func exchanges(about number: Int) -> [DecisionExchange] { exchanges.filter { $0.number == number } }

  /// The mark of each decision that the user asked about, by decision number.
  var threadMarks: [Int: DecisionThreadMark] {
    exchanges.reduce(into: [:]) { marks, x in
      if x.pending { marks[x.number] = .answering } else if marks[x.number] == nil { marks[x.number] = .asked }
    }
  }

  /// Why Ask is off, or nil. The answers, Submit, and Discard show `pendingAskReason`, which is sbd's refusal.
  /// sbd also refuses an ask about a stale list.
  var askOffReason: String? {
    if let pendingAsk { return "The session is still answering your question about decision \(pendingAsk)" }
    return stale ? "The session took a turn since these decisions. Send your question as a message instead" : nil
  }
}

/// One decision's questions to the session and its answers, oldest first.
struct DecisionThread: View {
  let exchanges: [DecisionExchange]

  var body: some View {
    VStack(alignment: .leading, spacing: 10) { ForEach(exchanges, id: \.askId) { exchange($0) } }
      .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func exchange(_ exchange: DecisionExchange) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      InlineText(plain: exchange.text).fontWeight(.medium).textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel("You asked: \(exchange.text)")
      if exchange.pending {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text("Claude is answering…").secondaryText()
        }
      } else if let reply = exchange.reply {
        MarkdownView(text: reply).font(.callout)
      } else if let error = exchange.error {
        Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          .textSelection(.enabled)
      }
    }
    .padding(.leading, 10)
    .overlay(alignment: .leading) { QuoteBar() }
    .accessibilityElement(children: .contain)
  }

}

/// Asks the session about one decision, in place of the message field. sbd sends the question to the session, and the
/// answer comes from the turn it starts.
struct DecisionAskField: View {
  static let caption = "The session answers in its own conversation."

  @EnvironmentObject var model: BoardModel
  let session: String
  let list: DecisionList
  let decision: PendingDecision
  @ObservedObject var draft: MessageField.Draft
  var focus: FocusState<DecisionFocus?>.Binding
  /// Set when the user opened the field. A field that opens for its unsent text leaves the keyboard alone.
  @Binding var takesFocus: Bool
  /// Whether the card still shows this decision.
  let isCurrent: () -> Bool

  var body: some View {
    let reason = list.askOffReason
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        InlineText(plain: "Ask about \(decision.header)").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
        Spacer()
        CardIconButton(systemImage: "xmark", label: "Close", help: "Close the question (Esc)", action: close)
          .clickAnchor("card-ask-close")
      }
      HStack(alignment: .bottom) {
        TextField("Ask the session a question", text: $draft.text, axis: .vertical)
          .textFieldStyle(.roundedBorder)
          .focused(focus, equals: .ask)
          .sendsOnReturn(send)
          .onExitCommand(perform: close)
          .accessibilityLabel("Question about \(decision.header)")
        Button("Ask", action: send)
          .disabled(!canAsk)
          .help(reason ?? "Sends the question to the session (Return)")
          .accessibilityLabel("Ask the session about \(decision.header)")
          .accessibilityHint(reason ?? "")
      }
      if let reason {
        PendingAskNote(reason: reason, systemImage: list.pendingAsk == nil ? "info.circle" : "hourglass")
      }
      Text(Self.caption).secondaryCaption().fixedSize(horizontal: false, vertical: true)
    }
    .onAppear {
      // The field stays open when the user deletes the text that opened it.
      setOpen(true)
      guard takesFocus else { return }
      takesFocus = false
      // The field can't take the focus until it is in the window.
      DispatchQueue.main.async { focus.wrappedValue = .ask }
    }
  }

  private var canAsk: Bool {
    !draft.text.isBlank && list.askOffReason == nil
      && !model.deciding.contains("\(session)/ask")
  }

  private func setOpen(_ open: Bool) {
    model.setAsksDecision(open, session: session, ref: list.ref, decision: decision.number)
  }

  /// The steps take the focus first, because the field's removal would otherwise leave nothing focused.
  private func close() {
    focus.wrappedValue = .steps
    setOpen(false)
  }

  /// Return sends too, so the checks of the Ask button apply here as well.
  private func send() {
    guard canAsk else { return }
    Self.submit($draft.text, session: session, ref: list.ref, decision: decision.number, to: model) {
      // Another decision's open field has the same focus value, and the user can be in it when sbd answers.
      if isCurrent(), focus.wrappedValue == .ask { focus.wrappedValue = .steps }
    }
  }

  /// Asks the trimmed text, as a reply option sends its text. The field closes once sbd accepts the question, unless
  /// the user typed more in the meantime. `closing` runs just before the field closes.
  static func submit(
    _ text: Binding<String>, session: String, ref: String, decision: Int, to model: BoardModel,
    closing: @escaping () -> Void = {}
  ) {
    TextOption.submit(text) { question, clear in
      model.askDecision(session, ref: ref, number: decision, text: question) {
        clear()
        if text.wrappedValue.isBlank {
          closing()
          model.setAsksDecision(false, session: session, ref: ref, decision: decision)
        }
      }
    }
  }
}

/// Why a control of the step view is off while a question about a decision waits for its answer.
struct PendingAskNote: View {
  let reason: String
  var systemImage = "hourglass"

  var body: some View {
    Label("\(reason).", systemImage: systemImage).font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}
