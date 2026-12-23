import Foundation
import SwitchboardCore

func askCommand(_ a: Args) {
  let question = a.positional.joined(separator: " ")
  if question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { die("usage: sb ask <question>") }
  let result = call("quick-ask", ["question": .string(question)], timeout: QuickAsk.clientTimeout)
  if a.json { return printJSON(result) }
  print(decode(result, as: QuickAskAnswer.self).answer)
}

/// `sb explain <session> [question]` prints a plain answer about the session's last reply. The answer can hold text
/// from the transcript, so a control character in it must not reach the terminal. Every word after the session is the
/// question's, but for a `--json` right after it.
func explainCommand(_ a: Args) {
  let session = a.session("explain")
  var words = a.positional.dropFirst()
  let json = words.first == "--json"
  if json { words.removeFirst() }
  let result = call(
    "explain", ["session": .string(session), "question": .string(words.joined(separator: " "))],
    timeout: Explain.clientTimeout)
  if a.json || json { return printJSON(result) }
  print(controlsEscaped(decode(result, as: ExplainAnswer.self).answer))
}
