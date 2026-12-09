import Foundation
import SwitchboardCore

/// `sb manager [ls | new [--name N] [--mcp S] [text] | mcp <conv> … | model [<name>] | skills … | pin <conv> | unpin <conv> |
/// end <conv> [--drop <id>]… [--new [--name N]] | hint <conv> [--dismiss] | <conv> [text] [--log | --read]]`.
/// Without a conversation it opens the most recent one.
func manager(_ a: Args) {
  var words = a.positional[...]
  switch words.first {
  case "ls":
    guard let result = resultUnlessJSON(a, "manager-ls") else { return }
    return printConversations(result)
  case "mcp":
    words.removeFirst()
    return managerMCP(a, Array(words))
  case "model":
    words.removeFirst()
    return modelCommand(
      a, Array(words), "manager", runs: "Manager conversations and project chats run",
      switches: "A running conversation switches when its claude next starts.")
  case "skills":
    words.removeFirst()
    return managerSkills(a, Array(words))
  case "pin", "unpin":
    let verb = words.removeFirst()
    guard let ref = words.first else { die("manager \(verb) needs a conversation") }
    let result = call("manager-pin", ["session": .string(ref), "pinned": .bool(verb == "pin")])
    if a.json { return printJSON(result) }
    let s = summary(result)
    return print("\(s.name): \(s.pinned == true ? "pinned" : "not pinned")".printable)
  case "end":
    words.removeFirst()
    guard let ref = words.first else { die("manager end needs a conversation") }
    return endConversation(a, ref, command: "sb manager end")
  case "hint":
    words.removeFirst()
    return managerHint(a, Array(words))
  case "new":
    words.removeFirst()
    var args: [String: JSON] = ["new": true]
    if let name = a.values["--name"] { args["name"] = .string(name) }
    if let servers = a.values["--mcp"] {
      // A conversation that read injected instructions could otherwise start one with wider servers.
      refuseInsideAgent(
        "manager new --mcp needs the user, so it doesn't run inside Claude Code. Call the request_mcp_server tool instead"
      )
      args["mcp"] =
        servers == ManagerSettings.allServers
        ? .string(servers) : .array((servers == "none" ? [] : splitList(servers)).map(JSON.string))
    }
    let text = words.joined(separator: " ")
    if !text.isEmpty { args["text"] = .string(text) }
    return printOpenOrSend(a, call("manager", args, timeout: 300))
  default:
    break
  }
  var args: [String: JSON] = [:]
  if let ref = words.popFirst() { args["session"] = .string(ref) }
  let conversation = args.merging(["manager": true]) { $1 }
  if a.switches.contains("--log") { return printChatLog(a, conversation) }
  if a.switches.contains("--read") { return markRead(a, conversation) }
  let text = words.joined(separator: " ")
  if !text.isEmpty { args["text"] = .string(text) }
  printOpenOrSend(a, call("manager", args, timeout: 300))
}

/// Prints each conversation of a `manager-ls` or `chat-ls` answer on a line.
func printConversations(_ result: JSON) {
  for s in decode(result, as: [SessionSummary].self) {
    var marks: [String] = []
    if let unread = s.activity?.unread, unread > 0 { marks.append("\(unread) unread") }
    if s.pinned == true { marks.append("pinned") }
    if s.activity?.archived == true { marks.append("archived") }
    if s.endHint != nil { marks.append("suggest ending") }
    let extra = marks.map { "  \($0)" }.joined()
    print("\(s.id)  \(s.name)  \(s.state.title)  \(Manager.serversText(s.mcp))\(extra)".printable)
  }
}

/// `sb manager end <conv> [--drop <id>]… [--new [--name N]]`, or `sb chat <project> --end <conv> …` with `group` in
/// `scope`. Only the user ends a conversation, so it refuses inside Claude Code, and sbd refuses a session caller.
func endConversation(_ a: Args, _ ref: String, scope: [String: JSON] = [:], command: String) {
  refuseInsideAgent(
    "only the user ends a conversation, so \(command) doesn't run inside Claude Code. End it from the Switchboard app")
  var args = callerArg.merging(scope) { $1 }
  args["session"] = .string(ref)
  args["drop"] = .array((a.allValues["--drop"] ?? []).map(JSON.string))
  if a.switches.contains("--new") {
    args["new"] = true
    if let name = a.values["--name"] { args["name"] = .string(name) }
  }
  guard let result = resultUnlessJSON(a, "manager-end", args, timeout: 300) else { return }
  let name = result["name"]?.string ?? ref
  if let transcript = result["transcript"]?.string {
    print("Ended \(name). Its transcript is at \(transcript).".printable)
  } else {
    print(
      "Ended \(name). sbd found no transcript of its Claude session \(result["claudeSessionId"]?.string ?? "")."
        .printable)
  }
  let handed = result["handed"]?.array?.compactMap(\.string) ?? []
  if !handed.isEmpty {
    let waits = handed.count == 1 ? "1 wait" : "\(handed.count) waits"
    print("The operator still follows \(waits) it handed off: \(handed.joined(separator: ", ")).")
  }
  if let started = result["started"] {
    let s = summary(started)
    print("Started \(s.name) (\(s.id))".printable)
  }
}

/// `sb manager hint <conv> [--dismiss]`. sbd refuses a dismissal from a session, because the hint is the user's.
private func managerHint(_ a: Args, _ words: [String]) {
  guard let ref = words.first else { die("manager hint needs a conversation") }
  var args: [String: JSON] = ["session": .string(ref)]
  if a.switches.contains("--dismiss") {
    args.merge(callerArg) { $1 }
    args["dismiss"] = true
  }
  guard let s = resultUnlessJSON(a, "manager-hint", args, as: SessionSummary.self) else { return }
  print("\(s.name): \(s.endHint?.text ?? "No suggestion")".printable)
}

/// `sb manager model [<name>]` and `sb operator model [<name>]`, where `who` is manager or operator. `runs` starts the
/// line that names the model, and `switches` says when a new model takes effect.
func modelCommand(_ a: Args, _ words: [String], _ who: String, runs: String, switches: String) {
  var args: [String: JSON] = [:]
  if let model = words.first {
    guard words.count == 1 else { die("\(who) model takes one model name") }
    // A conversation that read injected instructions could otherwise move sessions to a pricier model.
    refuseInsideAgent("\(who) model <name> needs the user, so it doesn't run inside Claude Code")
    args["model"] = .string(model)
  }
  guard let result = resultUnlessJSON(a, "\(who)-model", args) else { return }
  print("\(runs) \(result["model"]?.string ?? "")".printable)
  if !args.isEmpty { print(switches) }
}

/// `sb manager skills [<conv>]` or `sb manager skills relabel [<name>…]`.
private func managerSkills(_ a: Args, _ words: [String]) {
  var args: [String: JSON] = [:]
  if words.first == "relabel" {
    let names = words.dropFirst()
    if names.isEmpty {
      args["all"] = true
    } else {
      args["relabel"] = .array(names.map(JSON.string))
    }
  } else if let ref = words.first {
    if words.count > 1 { die("manager skills takes one conversation, or relabel and skill names") }
    args["session"] = .string(ref)
  }
  guard let rows = resultUnlessJSON(a, "manager-skills", args, as: [ManagerSkillRow].self) else { return }
  for row in rows { print(row.line.printable) }
}

/// `sb manager mcp <conv> [add <server>… | rm <server>… | --all | --none]`.
private func managerMCP(_ a: Args, _ words: [String]) {
  guard let ref = words.first else { die("manager mcp needs a conversation") }
  var args: [String: JSON] = ["session": .string(ref)]
  let rest = words.dropFirst()
  if let verb = rest.first {
    guard verb == "add" || verb == "rm" else { die("manager mcp takes add or rm, not \(verb)") }
    let names = rest.dropFirst()
    if names.isEmpty { die("\(verb) needs a server name") }
    args[verb] = .array(names.map(JSON.string))
  }
  if a.switches.contains("--all") { args["all"] = true }
  if a.switches.contains("--none") { args["none"] = true }
  // A conversation that read injected instructions could otherwise widen its own servers.
  if args["add"] != nil || args["all"] != nil {
    refuseInsideAgent(
      "manager mcp add and --all need the user's approval, so they don't run inside Claude Code. Call the request_mcp_server tool instead"
    )
  }
  guard let answer = resultUnlessJSON(a, "manager-mcp", args, as: ManagerMCPAnswer.self) else { return }
  print("\(answer.name): \(Manager.serversText(answer.servers))".printable)
  if answer.pending { print(Manager.relaunchPendingText) }
  if !answer.available.isEmpty { print("Servers you can add: \(answer.available.joined(separator: ", "))") }
}
