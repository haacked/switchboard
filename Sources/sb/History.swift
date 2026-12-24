import Foundation
import SwitchboardCore

/// `sb project history`. `words` are the arguments after `history`.
func projectHistory(_ a: Args, _ words: [String]) {
  let modes = ["--show", "--forget"].filter { a.values[$0] != nil } + ["--backfill"].filter(a.switches.contains)
  let filters = ["--search", "--since", "--limit"].filter { a.values[$0] != nil }
  let exclusive = modes.isEmpty ? [] : modes + filters
  if exclusive.count > 1 { die("\(exclusive[0]) and \(exclusive[1]) conflict") }
  if a.values["--project"] != nil { die("name the project without --project: sb project history <project>") }
  if words.count > 1 { die("project history takes one project. Quote a name that has spaces") }
  let noProject = a.switches.contains("--no-project")
  if noProject, !words.isEmpty { die("name a project or pass --no-project, not both") }
  if let mode = modes.first, mode != "--show", noProject || !words.isEmpty { die("\(mode) takes no project") }

  if let session = a.values["--forget"] {
    guard let result = resultUnlessJSON(a, "project-history-forget", ["session": .string(session)]) else { return }
    return print("deleted the closing record of \(result["forgotten"]?.string ?? session)".printable)
  }
  if a.switches.contains("--backfill") {
    guard let result = resultUnlessJSON(a, "project-history-backfill", timeout: 600) else { return }
    let added = result["added"]?.int ?? 0
    return print("added \(added == 1 ? "1 closing record" : "\(added) closing records")")
  }
  var args = callerArg
  if let ref = words.first { args["group"] = .string(ref) }
  if noProject { args["ungrouped"] = true }
  if let session = a.values["--show"] {
    args["session"] = .string(session)
    guard let record = resultUnlessJSON(a, "project-history", args, as: SessionRecord.self) else { return }
    return printRecord(record)
  }
  args.merge(a.strings(["--search": "search", "--since": "since"])) { $1 }
  if let limit = a.limit { args["limit"] = .number(Double(limit)) }
  guard let history = resultUnlessJSON(a, "project-history", args, as: ProjectHistory.self) else { return }
  for line in history.lines { print(line) }
}

private func printRecord(_ r: SessionRecord) {
  print("\(r.id)  \(oneLine(r.name, max: .max))".printable)
  let facts: [(String, String?)] = [
    ("project", r.project.map { "\(r.projectName ?? $0) (\($0))" } ?? "none"),
    ("removed", Wait.formatTime(r.removed)), ("created", r.created.map { Wait.formatTime($0) }),
    ("started", r.neverStarted ? "never" : nil),
    ("source", r.backfilled ? "a summary that the Inbox audit saved before the removal" : nil),
    ("repo", r.repo), ("branch", r.branch),
    ("pr", r.pr.map { "#\($0.number) \($0.state.rawValue.lowercased())  \($0.title)  \($0.url)" }),
    ("issue", r.issue?.label), ("parent", r.parent), ("host", r.host),
    ("account", r.account), ("claude session", r.claudeSessionId), ("transcript", r.transcriptPath),
  ]
  for (name, value) in facts { if let value { print("  \(name): \(oneLine(value, max: .max))".printable) } }
  for link in r.links { print("  link: \(oneLine(link.title, max: .max))  \(link.url)".printable) }
  for note in r.notes {
    let by = note.by == .claude ? "Claude" : "you"
    let resolved = note.resolved.map { ", resolved \(Wait.formatTime($0.t))" }
    printText("\(note.kind == .todo ? "to-do" : "note") by \(by)\(resolved ?? "")", note.text)
  }
  if let card = r.card { printText("card", "\(card.title)\n\(card.summary)") }
  if let prompt = r.prompt { printText("prompt", prompt) }
  for reply in r.replies { printText("reply \(Wait.formatTime(reply.t))", reply.text) }
}

private func printText(_ label: String, _ text: String) {
  print("  \(label):")
  for line in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
    print("    \(line)".printable)
  }
}
