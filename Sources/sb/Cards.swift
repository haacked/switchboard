import Foundation
import SwitchboardCore

/// Lists the open cards of every session, or of one, oldest first.
func cards(_ a: Args) {
  let sessions =
    a.positional.first.map { [summary(call("get", ["session": .string($0)]))] }
    ?? decode(call("ls"), as: [SessionSummary].self)
  let cards = sessions.flatMap { s in s.cards.map { (name: s.name, card: $0) } }.sorted {
    $0.card.since < $1.card.since
  }
  if a.json { return printJSON((try? JSON(encoding: cards.map(\.card))) ?? .null) }
  if cards.isEmpty {
    print(
      "No permission prompts, questions, project messages, folder trust prompts, account prompts, new MCP server prompts, MCP server requests, script proposals, or requests to start a session on this Mac are open."
    )
    return
  }
  // Claude chose this text, so control characters print as escapes.
  func out(_ line: String) { print(line.printable) }
  for (name, card) in cards {
    let head =
      "\(card.id)  \(sessionMention(name: name, id: card.session))  \(ago(card.since))\(card.deferred ? ", deferred" : "")\(card.hookClosed ? ", hook closed" : "")"
    switch card.kind {
    case .permission:
      // `allow` approves the whole call, so the whole call prints.
      let extras = card.offeredExtras
      out("\(head)  approve \(card.tool)\(extras.map { ", \($0.flag) offered" }.joined())")
      for line in card.details.split(separator: "\n", omittingEmptySubsequences: false) { out("      \(line)") }
      for extra in extras {
        if let note = card.note(extra) { out("      \(extra.flag): \(note)") }
      }
    case .trust:
      out("\(head)  trust \(card.summary)")
      if !card.trustNeedsTerminal { out("      allow trusts the folder, deny exits claude") }
      if let note = card.trustNote() { out("      \(note)") }
    case .projectServers:
      guard let dialog = card.serversDialog else { break }
      out("\(head)  \(card.summary)")
      if dialog.isComplete { out("      allow: \(dialog.enableLabel), deny: \(dialog.rejectLabel)") }
      out("      \(dialog.note)")
    case .account:
      guard let dialog = card.accountDialog else { break }
      let started = dialog.from.map(TurnFailure.accountName) ?? dialog.startedAs
      out("\(head)  account: started as \(started), logged in as \(dialog.loggedInAs)")
      if dialog.canPick {
        out("      allow copies the session to \(dialog.loggedInAs) and continues, deny exits claude")
        out("      pick Change login in the terminal to sign in as another account")
      } else {
        out("      sbd can't read the dialog's menu; answer it in the terminal")
      }
    case .send:
      // `allow` sends exactly this text to exactly these sessions, so both print in full.
      out("\(head)  send \(card.summary)")
      for t in card.send?.targets ?? [] { out("      to \(t.id)  \(t.name)") }
      for line in (card.send?.text ?? "").split(separator: "\n", omittingEmptySubsequences: false) {
        out("      | \(line)")
      }
    case .mcp:
      out("\(head)  \(card.summary)")
      out("      reason: \(card.mcpRequest?.reason ?? "")")
      out("      allow restarts claude with it, deny leaves the servers as they are")
    case .script:
      // `allow` stores exactly this command for exactly this session, so both print in full.
      guard let p = card.scriptProposal?.value else { break }
      out("\(head)  \(p.whatText)")
      out("      in \(p.targetName) (\(p.target))  \(p.folder)")
      out("      \(p.timingText)")
      for line in p.command.split(separator: "\n", omittingEmptySubsequences: false) { out("      $ \(line)") }
      if let before = p.before {
        for line in before.command.split(separator: "\n", omittingEmptySubsequences: false) {
          out("      was: \(line)")
        }
      }
      if !p.reason.isEmpty { out("      reason: \(p.reason)") }
      out("      \(ScriptProposal.worktreeNote)")
      out("      allow stores the schedule, deny drops it")
    case .localStart:
      // `allow` starts exactly this, so all of it prints.
      out("\(head)  start a session on this Mac")
      for line in card.localStart?.listing ?? [] { out("      \(line)") }
    case .question:
      out("\(head)  question")
      for q in card.questions {
        out("      \(q.header.map { "\($0): " } ?? "")\(q.question)\(q.multiSelect ? " (pick any)" : "")")
        for o in q.options { out("        \(o.label)\(o.description.map { ": \($0)" } ?? "")") }
      }
    }
  }
}

/// Waits up to `--timeout` seconds, 60 by default, for the decision on the card that `text` numbers. Returns nil after it
/// printed the status as JSON. `source` says which number `--pending` needs and which command printed it.
func awaitPending<T: Encodable>(
  _ a: Args, card text: String, source: String, longest: TimeInterval = .infinity,
  _ wait: (Int64, TimeInterval) throws -> T
) -> T? {
  guard let id = Int64(text) else { die("--pending needs the \(source) printed") }
  let timeout = a.values["--timeout"].map { Double($0) ?? -1 } ?? 60
  guard (0...longest).contains(timeout) else {
    die("--timeout needs a number of seconds\(longest.isFinite ? " from 0 to \(Int(longest))" : "")")
  }
  let status: T
  do {
    status = try wait(id, timeout)
  } catch {
    die("\(error)")
  }
  guard a.json else { return status }
  printJSON((try? JSON(encoding: status)) ?? .null)
  return nil
}

/// Runs `allow`, `deny`, and `answer`, which answer a session's card.
func answer(_ command: String, _ a: Args) {
  // A session that read injected instructions could otherwise approve its
  // own or another session's tool calls.
  refuseInsideAgent("\(command) answers for you, so it doesn't run inside Claude Code")
  var args: [String: JSON] = ["session": .string(a.session(command))]
  if let card = a.values["--card"] {
    guard let n = Int(card) else { die("--card needs a card number") }
    args["card"] = .number(Double(n))
  }
  let words = Array(a.positional.dropFirst())
  switch command {
  case "allow":
    args["behavior"] = "allow"
    for extra in AllowExtra.allCases where a.switches.contains(extra.flag) { args[extra.argument] = true }
  case "deny":
    args["behavior"] = "deny"
    if !words.isEmpty { args["message"] = .string(words.joined(separator: " ")) }
  default:
    if words.isEmpty { die("answer needs an answer for each question") }
    args["answers"] = .array(words.map(JSON.string))
  }
  guard let result = resultUnlessJSON(a, "answer", args) else { return }
  if result["targets"] != nil {
    let sent = decode(result, as: GroupSend.self)
    print(sent.decision?.rawValue ?? "")
    return printDeliveries(sent)
  }
  if result["reason"] != nil {
    let status = decode(result, as: MCPServerRequestStatus.self)
    return print("\(status.decision.rawValue). \(status.name): \(Manager.serversText(status.loaded))".printable)
  }
  if result["pending"] != nil {
    // A script proposal and a request to start a session on this Mac both answer with a decision. Only the script has a
    // schedule.
    let schedule = result["schedule"]?.string.map { ": schedule \($0)" } ?? ""
    return print("\(result["decision"]?.string ?? "")\(schedule)".printable)
  }
  print(result["delivery"]?.string ?? "answered")
}
