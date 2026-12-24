import AppKit
import SwitchboardCore

/// The Explain panel's state. It lives only as long as the panel.
struct ExplainState: Equatable {
  /// Tells this opening of the panel from a later one.
  let id = UUID()
  let session: String
  /// The part of the last reply that the question is about: the clipboard's text, when the reply holds it.
  var passage: String?
  /// The model is still looking for the clipboard's text in the reply.
  var findingPassage = false
  var ask = AskState()
}

extension BoardModel {
  /// The session that Explain Last Reply asks about: the selected session, else the current Inbox item or Board card.
  /// It is nil for a session without a claude. A session on a remote host stays a target, so the panel can show why sbd
  /// refuses it.
  var explainTarget: SessionSummary? { terminalTarget.flatMap { $0.runsClaude ? $0 : nil } }

  /// Opens the panel for `explainTarget`. The clipboard's text reaches the panel and sbd only when the session's
  /// last reply holds it.
  func openExplain() {
    guard explain == nil, let session = explainTarget?.id else { return }
    let copied = clipboardText().flatMap { $0.isBlank ? nil : $0 }
    let opened = ExplainState(session: session, findingPassage: copied != nil)
    explain = opened
    guard let copied else { return }
    let send = send
    slowWork.async {
      let reply = try? send("reply", ["session": .string(session)])["reply"]?.string
      let passage = reply.flatMap { Explain.passage(in: copied, of: $0) }
      Task { @MainActor in
        guard let state = self.explain, state.id == opened.id else { return }
        self.explain?.passage = passage
        self.explain?.findingPassage = false
        if let asked = state.ask.asked { self.submitExplain(asked) }
      }
    }
  }

  /// Drops the passage. A running ask is about the passage, so it starts again without it.
  func dropExplainPassage() {
    explain?.passage = nil
    if let ask = explain?.ask, ask.phase == .asking, let asked = ask.asked { submitExplain(asked) }
  }

  /// Asks about the reply, or for a plain explanation of it when the question is empty. It cancels an ask that is
  /// still running first. While the panel looks for the passage, the question waits for it.
  func submitExplain(_ text: String) {
    guard var state = explain else { return }
    let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
    state.ask = AskState(asked: question, phase: .asking)
    explain = state
    guard !state.findingPassage else { return }
    var args: [String: JSON] = ["session": .string(state.session), "question": .string(question)]
    if let passage = state.passage { args["passage"] = .string(passage) }
    let call = explainCall
    explainRunner.start { [args] in
      try JSONCoding.convert(call(args, $0), to: ExplainAnswer.self).answer
    } show: {
      self.explain?.ask.phase = $0
    }
  }

  /// Closes the panel, which discards the answer and ends a running ask.
  func closeExplain() {
    explainRunner.cancel()
    if explain != nil { explain = nil }
  }
}
