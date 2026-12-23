import Foundation
import SwitchboardCore

extension BoardModel {
  func openQuickAsk() {
    if quickAsk == nil { quickAsk = AskState() }
  }

  /// Asks the question. An ask that is still running is cancelled first.
  func submitQuickAsk(_ text: String) {
    guard var state = quickAsk else { return }
    let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !question.isEmpty else { return }
    state.asked = question
    state.phase = .asking
    quickAsk = state
    let ask = ask
    quickAskRunner.start {
      try JSONCoding.convert(ask(question, $0), to: QuickAskAnswer.self).answer
    } show: {
      self.quickAsk?.phase = $0
    }
  }

  /// Closes the panel, which discards the answer and ends a running ask.
  func closeQuickAsk() {
    quickAskRunner.cancel()
    if quickAsk != nil { quickAsk = nil }
  }

  /// Starts a Manager conversation whose first prompt carries the asked question and, once it arrived, the answer.
  func continueQuickAskAsChat() {
    guard let state = quickAsk, let question = state.asked else { return }
    closeQuickAsk()
    let text = QuickAsk.chatPrompt(question: question, answer: state.phase.answer)
    performAndSelect("manager", ["new": true, "text": .string(text)])
  }
}
