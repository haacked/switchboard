import Foundation
import SwitchboardCore

func account(_ a: Args) {
  let words = a.positional
  switch words.first {
  case nil, "ls", "list":
    printAccounts(call("accounts"), json: a.json)
  case "use":
    guard words.count == 2 else { die("usage: sb account use <name|folder> [--move | --new-only]") }
    let ref = words[1]
    if a.switches.contains("--move") && a.switches.contains("--new-only") { die("--move and --new-only conflict") }
    let move = moveChoice(a, ref)
    let accounts = call("account-use", ["account": .string(ref)])
    guard move else { return printAccounts(accounts, json: a.json) }
    let moved = call("account-move", ["account": .string(ref)])
    if a.json { return printJSON(["accounts": accounts, "move": moved]) }
    printAccounts(accounts, json: false)
    printMove(decode(moved, as: AccountMove.self))
  case "add":
    guard words.count == 2, let agent = a.values["--agent"] else { die("usage: sb account add \(addUsage)") }
    let result = call("account-add", ["name": .string(words[1]), "agent": .string(agent)])
    if a.json { return printJSON(result) }
    print("Made \(result["folder"]?.string ?? words[1]). Sign it in with:\n  \(result["login"]?.string ?? "")")
  case "move":
    guard words.count == 2 else { die("usage: sb account move \(moveUsage)") }
    let sessions = a.allValues["--session"] ?? []
    let dryRun = a.switches.contains("--dry-run")
    var args: [String: JSON] = ["account": .string(words[1]), "dryRun": .bool(dryRun)]
    if !sessions.isEmpty { args["sessions"] = .array(sessions.map(JSON.string)) }
    if a.switches.contains("--stop") { args["stop"] = .bool(true) }
    let result = call("account-move", args)
    let move = decode(result, as: AccountMove.self)
    if a.json { printJSON(result) } else { printMove(move, dryRun: dryRun) }
    if !sessions.isEmpty && !move.blocked.isEmpty {
      let n = move.blocked.count
      die("\(n) named session\(n == 1 ? "" : "s") did not move")
    }
  default:
    die("usage: sb account [use <name|folder> [--move | --new-only] | add \(addUsage) | move \(moveUsage)]")
  }
}

private let moveUsage = "<name|folder> [--session <ref>]... [--stop] [--dry-run]"
private let addUsage = "<name> --agent \(Agent.allCases.map(\.rawValue).joined(separator: "|"))"

/// Whether `use` also moves the existing sessions. `--move` and `--new-only`
/// answer it. Without either, a terminal asks when a session could move, and a
/// script gets the new sessions only.
func moveChoice(_ a: Args, _ ref: String) -> Bool {
  if a.switches.contains("--move") { return true }
  if a.switches.contains("--new-only") || a.json || isatty(0) == 0 { return false }
  let plan = decode(call("account-move", ["account": .string(ref), "dryRun": .bool(true)]), as: AccountMove.self)
  guard !plan.moved.isEmpty else { return false }
  printMove(plan, dryRun: true)
  print("\n\(AccountMove.consequences)\n")
  print("Move \(plan.moved.count) session\(plan.moved.count == 1 ? "" : "s") too? [y/N] ", terminator: "")
  return ["y", "yes"].contains(readLine()?.lowercased() ?? "")
}

func printAccounts(_ result: JSON, json: Bool) {
  if json { return printJSON(result) }
  for info in decode(result, as: [AccountInfo].self) {
    let folder = (info.folder as NSString).abbreviatingWithTildeInPath
    let count = "\(info.sessions) session\(info.sessions == 1 ? "" : "s")"
    let name = info.name.padding(toLength: 12, withPad: " ", startingAt: 0)
    let agent = info.agent.rawValue.padding(toLength: 6, withPad: " ", startingAt: 0)
    print("\(info.active ? "*" : " ") \(name)  \(agent)  \(folder), \(count)")
  }
}

func printMove(_ move: AccountMove, dryRun: Bool = false) {
  let name = Account.name(ofFolder: move.account)
  let n = move.moved.count
  print(
    "\(dryRun ? "\(n) session\(n == 1 ? "" : "s") would move" : "Moved \(n) session\(n == 1 ? "" : "s")") to \(name)")
  printStays(move.blocked)
  for (id, servers) in (move.mcpDropped ?? [:]).sorted(by: { $0.key < $1.key }) {
    print("  drops MCP servers: \(id): \(servers.joined(separator: ", "))")
  }
}

/// A line per session that keeps its account, and why.
func printStays(_ sessions: [AccountMove.Blocked]) {
  for b in sessions { print("  stays: \(b.session)  \(b.name): \(b.reason)".printable) }
}
