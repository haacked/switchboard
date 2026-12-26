import Foundation
import SwitchboardCore

func group(_ a: Args) {
  let words = Array(a.positional.dropFirst())
  let by = JSON.string(author.rawValue)
  switch a.positional.first {
  case "ls", "list", nil:
    guard let list = resultUnlessJSON(a, "group-ls", as: GroupList.self) else { return }
    printGroups(list)
  case "show":
    // From a host, sbd answers only for the project of the session that `session` names. So the CLI always sends it.
    var args: [String: JSON] = [:]
    if let ref = words.first { args["group"] = .string(ref) }
    if let session = ProcessInfo.processInfo.environment["SB_SESSION_ID"] { args["session"] = .string(session) }
    guard let g = resultUnlessJSON(a, "group-show", args, as: GroupSummary.self) else { return }
    printGroupDetail(g)
  case "history":
    projectHistory(a, words)
  case "add":
    guard let name = words.first else { die("project add needs a name") }
    var args: [String: JSON] = [
      "name": .string(name), "sessions": .array(words.dropFirst().map(JSON.string)), "by": by,
    ]
    args.merge(a.strings(["--note": "note", "--description": "description"])) { $1 }
    printGroup(call("group-add", args), json: a.json)
  case "rm":
    guard let ref = words.first else { die("project rm needs a project") }
    guard let result = resultUnlessJSON(a, "group-rm", ["group": .string(ref)]) else { return }
    let ungrouped = result["ungrouped"]?.array?.count ?? 0
    print("removed \(result["removed"]?.string ?? ref); \(ungrouped) moved to \(BoardRows.ungroupedTitle)")
  case "move", "mv":
    if words.isEmpty { die("project move needs a session") }
    var args: [String: JSON] = ["sessions": .array(words.map(JSON.string))]
    if a.switches.contains("--no-project") {
      args["ungrouped"] = true
    } else if let to = a.values["--to"] {
      args["group"] = .string(to)
    } else {
      die("project move needs --to <project> or --no-project")
    }
    guard let moved = resultUnlessJSON(a, "group-move", args, as: [SessionSummary].self) else { return }
    for s in moved { print("\(s.id)  \(s.name)".printable) }
  case "note":
    guard let ref = words.first, words.count > 1 else { die("project note needs a project and text") }
    printGroup(
      call("group-note", ["group": .string(ref), "text": .string(words.dropFirst().joined(separator: " ")), "by": by]),
      json: a.json)
  case "describe":
    guard let ref = words.first else { die("project describe needs a project, and text or --clear") }
    var args: [String: JSON] = ["group": .string(ref), "by": by]
    if a.switches.contains("--clear") {
      args["clear"] = true
    } else if words.count > 1 {
      args["text"] = .string(words.dropFirst().joined(separator: " "))
    } else {
      die("project describe needs text, or --clear")
    }
    printGroup(call("group-describe", args), json: a.json)
  case "link":
    groupLink(a, Array(words.dropFirst()), sub: words.first, by: by)
  case "account":
    guard let ref = words.first else { die("project account needs a project, and an account or --clear") }
    var args: [String: JSON] = ["group": .string(ref)]
    if a.switches.contains("--clear") {
      args["clear"] = true
    } else if let account = words.dropFirst().first {
      args["account"] = .string(account)
    }
    let result = call("group-account", args)
    printGroup(result, json: a.json)
    if !a.json {
      let group = decode(result, as: GroupSummary.self)
      if group.account == nil { print("  no account: its sessions use the one Switchboard picks") }
      printStays(group.unaffected ?? [])
    }
  case "suggest":
    if let id = a.values["--accept"] { return printGroup(call("group-suggest", ["accept": .string(id)]), json: a.json) }
    if let id = a.values["--decline"] {
      let result = call("group-suggest", ["decline": .string(id)])
      return a.json ? printJSON(result) : print("declined \(id)".printable)
    }
    if let id = a.values["--undecline"] {
      let result = call("group-suggest", ["undecline": .string(id)])
      return a.json ? printJSON(result) : print("undeclined \(id)".printable)
    }
    if a.switches.contains("--declined") {
      guard let ids = resultUnlessJSON(a, "group-suggest", ["declined": true], as: [String].self) else { return }
      if ids.isEmpty { return print("No declined suggestions.") }
      for id in ids { print(id.printable) }
      return
    }
    guard let suggestions = resultUnlessJSON(a, "group-suggest", as: [GroupSuggestion].self) else { return }
    guard !suggestions.isEmpty else { return print("No suggestions.") }
    for s in suggestions {
      let stays = s.staying().map { "; \($0)" } ?? ""
      print("\(s.id)  \(s.action): \(s.sessions.joined(separator: ", ")) (\(s.reason))\(stays)".printable)
    }
    print("\nAccept one with: sb project suggest --accept <id>, or decline it with --decline <id>")
  default:
    die("usage: sb project ls|show|history|add|rm|move|note|describe|link|account|suggest")
  }
}

/// `sb project link add <project> <url> [--title T]` and `sb project link rm <project> <link-id>`.
private func groupLink(_ a: Args, _ words: [String], sub: String?, by: JSON) {
  switch sub {
  case "add":
    guard words.count == 2 else { die("project link add needs a project and a URL") }
    var args: [String: JSON] = ["group": .string(words[0]), "url": .string(words[1]), "by": by]
    if let title = a.values["--title"] { args["title"] = .string(title) }
    printGroup(call("group-link-add", args), json: a.json)
  case "rm":
    guard words.count == 2 else { die("project link rm needs a project and a link id") }
    printGroup(
      call("group-link-rm", ["group": .string(words[0]), "link": .string(words[1]), "by": by]), json: a.json)
  default:
    die("usage: sb project link add <project> <url> [--title T] | rm <project> <link-id>")
  }
}

private func printGroup(_ result: JSON, json: Bool) {
  if json { return printJSON(result) }
  let g = decode(result, as: GroupSummary.self)
  print("\(g.id)  \(g.name)  \(g.sessions.count == 1 ? "1 session" : "\(g.sessions.count) sessions")".printable)
  printGroupHeader(g)
}

/// The lines under a group's name: its description, its account, and a `link:` line per link, such as
/// `link: l4k2m  Flag Evaluations RFC  https://…`. A description or link of the user's that waits for approval
/// carries `waitsMark`.
private func printGroupHeader(_ g: GroupSummary) {
  if let d = g.description {
    let mark = g.descriptionBy == .claude ? "  (written by Claude)" : g.descriptionWaitsForApproval ? waitsMark : ""
    print("  \(d)\(mark)".printable)
  }
  if let account = g.account { print("  account: \(Account.name(ofFolder: account)) (\(account))".printable) }
  for link in g.links ?? [] {
    let mark = link.waitsForApproval ? waitsMark : ""
    print("  link: \(link.id)  \(link.title)  \(link.url)\(mark)".printable)
  }
}

private let waitsMark = "  (waits for approval in the Switchboard app)"

private func printGroups(_ list: GroupList) {
  if list.groups.isEmpty && list.ungrouped.isEmpty {
    print("No projects. Add one with: sb project add <name> [<session>...]")
  }
  for g in list.groups {
    print("\(g.name)  (\(g.id))".printable)
    printGroupHeader(g)
    for note in g.notes { print("  note: \(oneLine(note.text, max: 200))".printable) }
    printArtifactsPlansAndSessions(g)
  }
  if !list.ungrouped.isEmpty {
    if !list.groups.isEmpty { print("") }
    print(BoardRows.ungroupedTitle)
    print("  " + list.ungrouped.joined(separator: " "))
  }
}

/// One project with every note in full and each note's author, for `sb project show`.
private func printGroupDetail(_ g: GroupSummary) {
  print("\(g.name)  (\(g.id))".printable)
  printGroupHeader(g)
  for note in g.notes {
    let lines = note.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    print("  note by \(note.by == .claude ? "Claude" : "you"): \(lines.first ?? "")".printable)
    for line in lines.dropFirst() { print("    \(line)".printable) }
  }
  printArtifactsPlansAndSessions(g)
}

private func printArtifactsPlansAndSessions(_ g: GroupSummary) {
  for a in g.artifacts ?? [] {
    let source = [a.sessionName.map { "by \($0)" }, a.link.map { "link \($0)" }].compactMap { $0 }
    print(
      "  artifact: \(a.title)  \(a.url)  \(source.joined(separator: ", "))\(a.removed == nil ? "" : " (removed)")"
        .printable)
  }
  for p in g.plans ?? [] { printPlan(p, indent: "  ") }
  print(g.sessions.isEmpty ? "  no sessions" : "  " + g.sessions.joined(separator: " "))
}

/// Lists the group's targets, asks the user to confirm, then sends. Session
/// text can quote PR comments and logs that carry instructions, so inside
/// Claude it only opens a card in the app. The user sends it from there.
/// Claude supplies its own flags, so --yes changes nothing inside Claude.
func sendGroup(_ a: Args, group: String) {
  let text = a.positional.joined(separator: " ")
  if text.isEmpty { die("send needs text") }
  var args: [String: JSON] = ["group": .string(group), "text": .string(text)]
  if author == .claude {
    // sbd replaces `from` with the session that it finds the client runs in, and drops it when it finds none.
    if let from = ProcessInfo.processInfo.environment["SB_SESSION_ID"] { args["from"] = .string(from) }
    args["confirmed"] = true
    guard let card = resultUnlessJSON(a, "send-group", args, as: GroupSend.self) else { return }
    let list = card.targets.map { "  \($0.id)  \($0.name)".printable }.joined(separator: "\n")
    print(
      "Nothing was sent. Switchboard shows the user this message for \(card.targets.count == 1 ? "1 session" : "\(card.targets.count) sessions"). The user sends or cancels it there:\n\(list)"
    )
    print("Wait for the user's decision with: sb send --pending \(card.pending ?? 0)")
    return
  }
  let preview = decode(call("send-group", args), as: GroupSend.self)
  if preview.targets.isEmpty { die("\(group) has no session to send to") }
  let list = preview.targets.map { "  \($0.id)  \($0.name)".printable }.joined(separator: "\n")
  let count = preview.targets.count == 1 ? "this session" : "these \(preview.targets.count) sessions"
  if !a.switches.contains("--yes") { confirm(verb: "send to", count, list, refused: "not sent") }
  args["confirmed"] = true
  args["targets"] = .array(preview.targets.map { .string($0.id) })
  guard let sent = resultUnlessJSON(a, "send-group", args, as: GroupSend.self) else { return }
  if let pending = sent.pending {
    print(
      "Nothing was sent. sbd counts a command in a session's pane as that session's, so Switchboard shows this message in the app, where you send or cancel it."
    )
    return print("Wait for the decision with: sb send --pending \(pending)")
  }
  printDeliveries(sent)
}

/// Waits for the user's decision on a project message that Claude asked for.
func awaitGroupMessage(_ a: Args, id text: String) {
  guard let id = Int64(text) else { die("--pending needs the id that sb send --project printed") }
  let timeout = a.values["--timeout"].map { Double($0) ?? -1 } ?? 60
  guard timeout >= 0 else { die("--timeout needs a number of seconds") }
  let status: GroupSend
  do {
    status = try client.awaitGroupMessage(id, timeout: timeout)
  } catch {
    die("\(error)")
  }
  if a.json { return printJSON((try? JSON(encoding: status)) ?? .null) }
  switch status.decision {
  case .pending?:
    print("The message still waits for the user's decision. Nothing was sent.")
  case .cancelled?:
    print("The user cancelled the message. Nothing was sent. Do not send it again unless the user asks you to.")
  case .expired?:
    print(
      "Nobody decided in time, so the message expired. Nothing was sent. Do not send it again unless the user asks you to."
    )
  case .sent?:
    print("The user sent the message.")
    printDeliveries(status)
  case nil:
    die("sbd returned no decision for message \(id)")
  }
}

func printDeliveries(_ sent: GroupSend) {
  for d in sent.deliveries ?? [] {
    print("\(d.session)  \(d.delivery?.rawValue ?? "failed: \(d.error ?? "")")".printable)
  }
}

/// Lists the sessions and asks on the terminal, for example "Send to these 3
/// sessions? [y/N]". It exits unless the answer is yes. Without a terminal,
/// it exits and asks for --yes.
func confirm(verb: String, _ count: String, _ list: String, refused: String) {
  do {
    guard try isConfirmed(verb: verb, count, list) else { die(refused) }
  } catch {
    die("\(error)")
  }
}

/// Asks as `confirm` does and returns whether the answer is yes. Without a terminal, it throws an error that holds the
/// list. On a terminal too narrow for the list, it says so and answers no. When stdout doesn't take the whole
/// question, it throws and reads no answer.
func isConfirmed(verb: String, _ count: String, _ list: String) throws -> Bool {
  guard isatty(STDIN_FILENO) != 0 else {
    throw APIError("pass --yes to \(verb) \(count) without asking:\n\(list)")
  }
  // The output of `sb … | cat` still ends on the terminal that answers.
  let columns = terminalColumns(STDOUT_FILENO) ?? terminalColumns(STDIN_FILENO)
  if let columns, columns < String.minWrapColumns {
    // `warn` prints a dot for a line that such a terminal can't show.
    let message = "sb: the terminal is too narrow to show what you would \(verb). Make it wider and try again\n"
    FileHandle.standardError.write(Data(message.utf8))
    return false
  }
  let question = "\(list)\n\(verb.prefix(1).uppercased() + verb.dropFirst()) \(count)? [y/N] "
  // Sends the text that `sb` printed before the question. A failure there says nothing about the question.
  fflush(stdout)
  do {
    // `print` would hold the question back on a pipe until `sb` ends, and the answer comes before that.
    try UnixSocket.write(STDOUT_FILENO, Data(question.wrapped(columns: columns).utf8))
  } catch {
    throw APIError("couldn't write the whole question to stdout, so sb read no answer")
  }
  let answer = readLine()?.lowercased()
  return answer == "y" || answer == "yes"
}
