import Foundation
import SwitchboardCore

/// `sb operator [<text>] [--log]`. It opens the Operator chat, and creates it when none exists.
/// `sb operator background [<text>] [--log]` does the same for the background session, Follow-through. `background`,
/// `clear`, `tasks`, `report`, `reports`, `approve`, `model`, and `judge` are reserved first words.
func operatorCommand(_ a: Args) {
  switch a.positional.first {
  case "background": return openOrSend(a, Array(a.positional.dropFirst()), op: "operator", log: ["operator": true])
  case "clear", "tasks":
    if a.positional.count > 1 {
      die(
        "sb operator \(a.positional[0]) takes no words. To send a message that starts with \"\(a.positional[0])\", "
          + "quote it: sb operator '\(a.positional.joined(separator: " "))'")
    }
    return a.positional[0] == "clear" ? operatorClear(a) : operatorTasks(a)
  case "report": return operatorReport(a)
  case "reports": return operatorReports(a)
  case "approve": return operatorApprove(a)
  case "model":
    return modelCommand(
      a, Array(a.positional.dropFirst()), "operator", runs: "The operator and its judges run",
      switches: "The operator switches when its claude next starts.")
  case "judge": return operatorJudge(a)
  default: break
  }
  openOrSend(a, a.positional, op: "operator-chat", log: ["operatorChat": true])
}

/// Sends the words to the session that `op` names, or opens it without words. `--log` prints its messages instead.
private func openOrSend(_ a: Args, _ words: [String], op: String, log: [String: JSON]) {
  if a.switches.contains("--log") { return printChatLog(a, log) }
  var args = fromArg
  let text = words.joined(separator: " ")
  if !text.isEmpty { args["text"] = .string(text) }
  printOpenOrSend(a, call(op, args, timeout: 300))
}

/// `sb operator clear`: a new task in the Operator chat. Only the user starts one. It refuses inside Claude Code.
/// sbd refuses it from a session's pane.
private func operatorClear(_ a: Args) {
  refuseInsideAgent(
    "only you start a new task in the Operator chat, so sb operator clear doesn't run inside Claude Code. "
      + "Run it in a terminal outside Claude Code")
  guard let result = resultUnlessJSON(a, "operator-clear", [:], timeout: 60) else { return }
  if result["cleared"]?.bool == true {
    print("Started a new task in the Operator chat. Its next message starts a fresh conversation.")
  } else {
    print("Stopping the Operator chat's claude. Its next message starts a fresh conversation.")
  }
}

/// `sb operator tasks`: the Operator chat's tasks, newest first.
private func operatorTasks(_ a: Args) {
  guard let tasks = resultUnlessJSON(a, "operator-tasks", as: [OperatorTask].self) else { return }
  if tasks.isEmpty { return print("The Operator chat has no finished tasks.") }
  for task in tasks {
    print("\(Wait.formatTime(task.t))  \(task.summary)".printable)
    for s in task.sessions {
      print("    \(sessionMention(name: s.name, id: s.id))  \(s.state?.title ?? "removed")".printable)
    }
  }
}

/// `sb operator report [--needs-you] [--session S] <text>`, which only the operator runs.
private func operatorReport(_ a: Args) {
  let text = a.positional.dropFirst().joined(separator: " ")
  if text.isEmpty { die("operator report needs text") }
  var args = callerArg
  args["text"] = .string(text)
  args["needsYou"] = .bool(a.switches.contains("--needs-you"))
  if let about = a.values["--session"] { args["session"] = .string(about) }
  guard let result = resultUnlessJSON(a, "operator-report", args) else { return }
  print(reportLine(result))
}

/// `sb operator approve <wait>`, which only the operator runs: it approves the merge that a `judgment needed`
/// message asks about.
private func operatorApprove(_ a: Args) {
  guard a.positional.count == 2 else { die("operator approve needs one wait id") }
  var args = callerArg
  args["wait"] = .string(a.positional[1])
  guard resultUnlessJSON(a, "wait-approve", args) != nil else { return }
  print("approved wait \(a.positional[1]). sbd checks it again before it merges.")
}

/// `sb operator reports [--all]`: the operator's reports, oldest first.
private func operatorReports(_ a: Args) {
  let result = call("operator-reports", a.switches.contains("--all") ? ["all": true] : [:])
  if a.json { return printJSON(result) }
  for row in result.array ?? [] { print(reportLine(row)) }
}

/// A report on one line: its time, whether it is open, the session that it is about, and its text.
private func reportLine(_ row: JSON) -> String {
  let time = Wait.formatTime(Int64(row["t"]?.int ?? 0))
  let status = row["open"]?.bool == true ? "open" : row["needsYou"]?.bool == true ? "closed" : "info"
  let about = row["aboutName"]?.string.map { "\($0): " } ?? ""
  return "\(time)  \(status)  \(about)\(row["text"]?.string ?? "")".printable
}

/// `sb operator judge --kind K --input FILE [--model M]`.
private func operatorJudge(_ a: Args) {
  guard let kind = a.values["--kind"], let path = a.values["--input"] else {
    die("usage: sb operator judge --kind reply-gate|ci-failure|pick-issues --input <file> [--model M]")
  }
  guard let text = try? String(contentsOfFile: path, encoding: .utf8), let input = JSON.parse(text), input.object != nil
  else { die("\(path) isn't a JSON object") }
  var args: [String: JSON] = ["kind": .string(kind), "input": input]
  if let model = a.values["--model"] { args["model"] = .string(model) }
  guard let result = resultUnlessJSON(a, "operator-judge", args, timeout: 300) else { return }
  print("\(result["answer"]?.string ?? "")  \(result["detail"]?.string ?? "")".printable)
}
