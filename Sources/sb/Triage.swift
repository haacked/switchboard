import Foundation
import SwitchboardCore

/// Prints an item: its title, then its Summary, its Action, and a line that names what its Details hold.
func printTriage(_ s: SessionSummary, position: Int? = nil) {
  guard let item = s.triage else { return }
  func out(_ line: String) { print(line.printable) }
  let number = position.map { "\($0). " } ?? ""
  out("\(number)\(item.title)  [\(item.kind.rawValue)]")
  let folder = s.repoFolder.map { ($0 as NSString).lastPathComponent + ", " } ?? ""
  out("   \(sessionMention(name: s.name, id: s.id)), \(folder)\(ago(s.since))")
  out("   Summary:")
  if !item.summary.isEmpty { out("      \(oneLine(item.summary, max: 300))") }
  for c in item.callouts {
    out("      [\(c.kind.rawValue)] \(c.title)\(c.body.isEmpty ? "" : ": \(oneLine(c.body, max: 200))")")
  }
  if let review = item.review {
    out("   Before you merge:")
    for line in review.lines {
      out("      [\(line.amber ? "amber" : "ok")] \(line.title)")
      for detail in line.details { out("         \(oneLine(detail, max: 200))") }
    }
  }
  for draft in item.drafts {
    out("   Draft \(draft.number)\(draft.label.map { ": \($0)" } ?? ""):")
    for line in draft.text.split(separator: "\n", omittingEmptySubsequences: false) { out("      > \(line)") }
    if let state = draftStateLine(draft, session: s.id) { out("      \(state)") }
  }
  out("   Action:")
  if item.hasTickable {
    out("      pick any, as in: sb choose \(s.id) 1,3")
  }
  // The same condition that `sb decide` and the app's step view use.
  let list = s.shownDecisions
  if let list { out("      \(list.decisions.count) decisions, answered one at a time: sb decide \(s.id)") }
  if item.options.isEmpty && list == nil {
    // A held card with several questions has no options. `sb ack` would hide its blocked turn.
    out(
      item.source == .card
        ? "      answer the questions: sb answer \(s.id) <answer>..."
        : "      none, except Acknowledge: sb ack \(s.id)")
  }
  for (i, o) in item.options.enumerated() {
    out("   " + optionLine(i + 1, o.label, recommended: o.recommended, detail: o.detail))
    // Clicking sends this text as you, so you read it first.
    out("         \(o.action == .reply ? "Sends what you give with --text" : o.effect(mergeMethod: s.pr?.mergeMethod))")
    if o.needsThreadLink { out("         Give the link with --text") }
  }
  let held = item.details.parts
  out("   Details: \(held.isEmpty ? "none" : held.joined(separator: ", ")) (sb get --json \(s.id))")
}

/// An option as `sb triage` and `sb decide` list it, under its item.
func optionLine(_ number: Int, _ label: String, recommended: Bool, detail: String?) -> String {
  "   \(number)) \(label)\(recommended ? " (recommended)" : "")\(detail.map { ": \($0)" } ?? "")"
}

/// The options that a key separated by commas names, each trimmed.
func commaKeys(_ key: String) -> JSON {
  .array(key.split(separator: ",").map { .string($0.trimmingCharacters(in: .whitespaces)) })
}

/// `sb triage` lists the sessions that need you or that Claude can continue,
/// in the order to go through them.
func triage(_ a: Args) {
  guard let list = resultUnlessJSON(a, "triage", as: [SessionSummary].self) else { return }
  defer { warnPollHealth() }
  if list.isEmpty { return print("Nothing needs you.") }
  for (i, s) in list.enumerated() {
    if i > 0 { print("") }
    printTriage(s, position: i + 1)
  }
}

/// `sb next` prints the first item of the triage list.
func next(_ a: Args) {
  let first = decode(call("triage"), as: [SessionSummary].self).first
  if a.json { return printJSON(first.flatMap { try? JSON(encoding: $0) } ?? .null) }
  guard let first else { return print("Nothing needs you.") }
  printTriage(first)
}

/// `sb choose <session> <option>` does what a click on the option does.
func choose(_ a: Args) {
  let id = a.session("choose")
  // Everything after the session is the option's name, up to a --text, except a --threads and its value.
  var words = Array(a.positional.dropFirst())
  var text = a.values["--text"]
  if let i = words.firstIndex(of: "--text") {
    guard i + 1 < words.count else { die("--text needs a value") }
    text = words[(i + 1)...].joined(separator: " ")
    words = Array(words[..<i])
  }
  var threads = a.values["--threads"]
  if let i = words.firstIndex(of: "--threads") {
    guard i + 1 < words.count else { die("--threads needs a value") }
    threads = words[i + 1]
    words.removeSubrange(i...(i + 1))
  }
  let key = words.joined(separator: " ")
  if key.isEmpty { die("choose needs an option, by number or label") }
  // The item that the user is about to click, so a new one is not clicked by mistake.
  guard let item = summary(call("get", ["session": .string(id)])).triage else { die("\(id) needs nothing from you") }
  guard !item.options.isEmpty else { die("\(id) offers no options. Send it a message instead") }
  /// The option of the item that sb read. A poll can add an option to the item before the choice reaches sbd, so sb
  /// never sends a key that names no option here.
  func option(_ key: String) -> TriageOption {
    do { return try item.option(key) } catch { die("\(error)") }
  }
  var args: [String: JSON] = ["session": .string(id), "ref": .string(item.ref)]
  // A multi-select card takes several options separated by commas, as `sb answer` does.
  // A label that holds a comma still names its own option.
  if item.multiSelect, key.contains(","), (try? item.option(key)) == nil {
    // sbd skips a blank key, which would match no option here.
    let keys = (commaKeys(key).strings ?? []).filter { !$0.isEmpty }
    let options = keys.map(option)
    args["options"] = .array(keys.map(JSON.string))
    args["labels"] = .array(options.map { .string($0.label) })
    // Without `messages`, sbd's own error names the option that runs on its own.
    let messages = options.compactMap(\.sentText)
    if messages.count == options.count { args["messages"] = .array(messages.map(JSON.string)) }
  } else {
    let option = option(key)
    // sbd refuses the choice when a poll put another option under the number, or another message under the label,
    // since the `get` above.
    args["option"] = .string(key)
    args["action"] = .string(option.action.rawValue)
    args["label"] = .string(option.label)
    args["message"] = option.sentText.map(JSON.string)
  }
  if let text { args["text"] = .string(text) }
  if let threads { args["threads"] = commaKeys(threads) }
  // A choice can allow, answer, merge, or request a review. `allow`, `answer`, `merge`, and `review` refuse those
  // inside an agent.
  if insideAgent() { args["insideClaude"] = true }
  // A merge option waits up to two minutes for `gh pr merge`, as `sb merge` does. A pause option waits longer, for
  // sbd's read of the Slack thread.
  let result = call("choose", args, timeout: 180)
  if a.json { printJSON(result) } else { print(result["delivery"]?.string ?? "answered") }
}

/// `sb reply <session>` prints the session's last reply as Markdown.
func replyCommand(_ a: Args) {
  let result = call("reply", ["session": .string(a.session("reply"))])
  if a.json { printJSON(result) } else { print(controlsEscaped(result["reply"]?.string ?? "")) }
}

/// `sb context <session> [--steps N]` prints Claude's steps that lead up to
/// the session's current item, oldest first, and marks the item's own step.
func contextCommand(_ a: Args) {
  var args: [String: JSON] = ["session": .string(a.session("context"))]
  if let steps = a.values["--steps"] {
    guard let n = Int(steps) else { die("--steps needs a whole number") }
    args["steps"] = .number(Double(n))
  }
  guard let context = resultUnlessJSON(a, "item-context", args, as: ItemContext.self) else { return }
  if let caption = context.caption { print("\(caption) The latest steps:") }
  for (index, step) in context.steps.enumerated() {
    let line = step.kind == .tool ? "→ \(step.summary ?? "")" : "Claude: \(step.text ?? "")"
    let mark = index == context.anchorIndex ? "▶ " : ""
    print(mark + controlsEscaped(line))
  }
}

/// The text with each control character but newline and tab shown as an
/// escape, so that a reply can't drive the terminal.
func controlsEscaped(_ text: String) -> String {
  text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.printable }.joined(separator: "\n")
}

/// `sb summary set [session]` records the Inbox card that a session writes
/// for its turn, read as JSON on stdin. `sb summary help` prints the format.
func summaryCommand(_ a: Args) {
  switch a.positional.first {
  case "set":
    let env = ProcessInfo.processInfo.environment
    // A card's buttons send text as the user, so Claude in one session doesn't write another's card.
    if insideAgent(), a.positional.count > 1 {
      die("inside Claude Code, summary set writes only this session's card. Leave out the session")
    }
    guard let session = a.positional.dropFirst().first ?? env["SB_SESSION_ID"] else {
      die("summary set needs a session, or SB_SESSION_ID, which Switchboard sets in its sessions")
    }
    let input = FileHandle.standardInput.readDataToEndOfFile()
    guard let card = try? JSONCoding.decoder.decode(JSON.self, from: input) else {
      die("summary set reads the card as JSON on stdin. See sb summary help")
    }
    guard let result = resultUnlessJSON(a, "summary-set", ["session": .string(session), "card": card]) else { return }
    let options = result["options"]?.int ?? 0
    let callouts = result["callouts"]?.int ?? 0
    let decisions = result["decisions"]?.int ?? 0
    let drafts = result["drafts"]?.int ?? 0
    let calls = result["reviewCalls"]?.int ?? 0
    let counts = [
      "\(options) option\(options == 1 ? "" : "s")", "\(callouts) callout\(callouts == 1 ? "" : "s")",
      decisions == 0 ? nil : "\(decisions) decision\(decisions == 1 ? "" : "s")",
      drafts == 0 ? nil : "\(drafts) draft\(drafts == 1 ? "" : "s")",
      calls == 0 ? nil : "\(calls) review call\(calls == 1 ? "" : "s")",
    ]
    print("Recorded the summary with \(englishList(counts.compactMap { $0 })).")
    for line in result["dropped"]?.array ?? [] { print("Dropped \(line.string ?? "")".printable) }
    let children = result["childItems"]?.array ?? []
    if !children.isEmpty {
      print(
        "These sessions you started already ask the user in their own Inbox items. If your summary repeats one of their questions, run `sb summary set` again without it and link to the session instead:"
      )
      for child in children {
        let link = SessionLink.markdown(name: child["name"]?.string ?? "", id: child["session"]?.string ?? "")
        print("  \(link): \(child["title"]?.string ?? "")".printable)
      }
    }
  case "help", nil:
    print(TriageCard.instructions)
  default:
    die("summary takes set or help")
  }
}
