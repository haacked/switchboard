import Foundation
import SwitchboardCore

private let extensionsUsage =
  "usage: sb ext [--json] | add <file> [--yes] | approve <id> [--yes] | rm <id> | on <id> | off <id> | set <id> <key>=<value> | set <id> <key>, with an API key on stdin"

/// `sb ext`: the installed extensions, each of which is a manifest that maps an MCP server to a source of work items.
func ext(_ a: Args) {
  let words = Array(a.positional.dropFirst())
  func takes(_ count: Int, switches: Set<String> = []) {
    guard words.count == count else { die(extensionsUsage) }
    requireKnownFlags(
      a, (["ext"] + a.positional.prefix(1)).joined(separator: " "), switches: switches.union(["--json"]))
  }
  func show(_ result: JSON) {
    if a.json { printJSON(result) } else { printExtension(decode(result, as: ExtensionInfo.self)) }
  }
  switch a.positional.first {
  case nil:
    takes(0)
    let result = call("extensions")
    if a.json { return printJSON(result) }
    let installed = decode(result, as: [ExtensionInfo].self)
    installed.forEach(printExtension)
    if installed.isEmpty { print("No extensions. sb ext add <file> installs one.") }
  case "add":
    takes(1, switches: ["--yes"])
    let path = URL(fileURLWithPath: words[0].expandingTilde).standardizedFileURL.path
    let result = call("extension-add", ["path": .string(path)], timeout: 60)
    show(approved(result, a))
  case "approve":
    takes(1, switches: ["--yes"])
    show(approved(installed(words[0]), a))
  case "rm":
    takes(1)
    let result = call("extension-rm", ["id": .string(words[0])], timeout: 60)
    if a.json { return printJSON(result) }
    let links = result["links"]?.int ?? 0
    let left = links == 1 ? " 1 item stays as it is" : " \(links) items stay as they are"
    print("Removed \(words[0]) and its API key.\(links > 0 ? "\(left) in its tracker." : "")".printable)
  case "on", "off":
    takes(1)
    show(
      call(
        "extension-enable", ["id": .string(words[0]), "enabled": .bool(a.positional[0] == "on")], timeout: 60))
  case "set":
    takes(2)
    let parts = words[1].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    show(call("extension-settings", ["id": .string(words[0]), "values": setting(words[0], parts)], timeout: 60))
  default:
    die(extensionsUsage)
  }
}

/// The installed extension with the id. It ends `sb` when there is none.
private func installed(_ id: String) -> JSON {
  guard let found = call("extensions").array?.first(where: { $0["id"]?.string == id }) else {
    die("no extension \(id). sb ext lists the installed ones")
  }
  return found
}

/// The `values` of `extension-settings` for `key=value`, or for a secret's bare `key`. `key=` clears the setting.
private func setting(_ id: String, _ parts: [String]) -> JSON {
  let info = decode(installed(id), as: ExtensionInfo.self)
  if info.permissions == nil { die(info.state.text ?? "sbd can't read the manifest of \(id)") }
  // The value of a misspelled setting can be an API key, so no message may ask for it on the command line.
  guard let secret = info.settings.first(where: { $0.key == parts[0] })?.secret else {
    die("\(id) has no setting \(parts[0]). sb ext lists its settings")
  }
  guard parts.count == 2 else {
    guard secret else { die("set \(parts[0]) with \(parts[0])=<value>") }
    return [parts[0]: .string(readSecret("\(parts[0]): ", missing: "no key: type it, or pipe it to sb ext set"))]
  }
  if parts[1].isEmpty { return [parts[0]: .null] }
  if secret {
    die("\(parts[0]) is a secret, which your shell would keep in its history. Run sb ext set \(id) \(parts[0])")
  }
  return [parts[0]: .string(parts[1])]
}

/// Asks on the terminal for the approval of an extension that needs it, and returns the extension as it is then. With
/// `--json` and without `--yes`, it asks nothing and approves nothing.
private func approved(_ result: JSON, _ a: Args) -> JSON {
  let info = decode(result, as: ExtensionInfo.self)
  guard !info.approved, let permissions = info.permissions, let hash = info.permissionsHash else { return result }
  let yes = a.switches.contains("--yes")
  if a.json && !yes { return result }
  if !yes {
    confirm(
      verb: "approve", "these permissions of \(info.name) (\(info.id))",
      permissions.lines.joined(separator: "\n").printableLines,
      refused: "Not approved, so sbd calls none of its tools. sb ext approve \(info.id) asks again.")
  }
  return call("extension-approve", ["id": .string(info.id), "permissions": .string(hash)], timeout: 60)
}

private func printExtension(_ e: ExtensionInfo) {
  var state = e.enabled ? e.state.text ?? "ready" : "off"
  if e.enabled && e.permissions != nil && !e.approved { state = "needs your approval: sb ext approve \(e.id)" }
  print([e.id, e.name, e.version, state].filter { !$0.isEmpty }.joined(separator: "  ").printable)
  for s in e.settings {
    let value = s.isSet ? s.value ?? "set" : s.optional ? "not set, optional" : "not set"
    print("  \(s.key) (\(s.label)): \(value)".printable)
  }
}
