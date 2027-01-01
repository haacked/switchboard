import Foundation
import SwitchboardCore

private let extensionsUsage =
  "usage: sb ext [--json] | browse | add <file> [--yes] | add <id> [--from <owner/name:path>] [--yes] | update [<id>] [--yes] | approve <id> [--yes] | rm <id> [--force] | on <id> | off <id> | signin <id> | signout <id> | set <id> <key>=<value> | set <id> <key>, with an API key on stdin"

/// sbd first waits for a running refresh of the sign-in, which can take 30 seconds. It then runs `security`.
let signOutTimeout: TimeInterval = 120

/// Before a removal, sbd tries for 60 seconds to release the claims of the extension's sessions. The last try can read
/// the item after its call, and each request can take 30 seconds.
private let removalTimeout: TimeInterval = signOutTimeout + 240

/// `sb ext`: the installed extensions, each of which is a manifest that maps an MCP server to a source of work items.
func ext(_ a: Args) {
  let words = Array(a.positional.dropFirst())
  func takes(_ count: Int, switches: Set<String> = [], values: Set<String> = []) {
    guard words.count == count else { die(extensionsUsage) }
    requireKnownFlags(
      a, (["ext"] + a.positional.prefix(1)).joined(separator: " "), switches: switches.union(["--json"]),
      values: values)
  }
  switch a.positional.first {
  case nil:
    takes(0)
    let result = call("extensions")
    if a.json { return printJSON(result) }
    let installed = decode(result, as: [ExtensionInfo].self)
    installed.forEach(printExtension)
    if installed.isEmpty { print("No extensions. sb ext add <file> installs one.") }
  case "browse":
    takes(0)
    browseExtensions(a)
  case "add":
    takes(1, switches: ["--yes"], values: ["--from"])
    if a.values["--from"] != nil || namesMarketplaceExtension(words[0]) {
      return addFromMarketplace(words[0], a)
    }
    let path = URL(fileURLWithPath: words[0].expandingTilde).standardizedFileURL.path
    let result = call("extension-add", ["path": .string(path)], timeout: signOutTimeout)
    show(approved(result, a), a)
  case "update":
    takes(min(words.count, 1), switches: ["--yes"])
    if let id = words.first { updateExtension(id, a) } else { updateExtensions(a) }
  case "approve":
    takes(1, switches: ["--yes"])
    show(approved(installed(words[0]), a), a)
  case "rm":
    takes(1, switches: ["--force"])
    let result = call(
      "extension-rm", ["id": .string(words[0]), "force": .bool(a.switches.contains("--force"))],
      timeout: removalTimeout)
    if a.json { return printJSON(result) }
    let links = result["links"]?.int ?? 0
    let left = links == 1 ? " 1 item stays as it is" : " \(links) items stay as they are"
    let claims = result["claims"]?.int ?? 0
    let kept =
      claims == 1 ? " sbd's claim of 1 item can stay there." : " sbd's claims of \(claims) items can stay there."
    print(
      "Removed \(words[0]) and its sign-in or API key.\(links > 0 ? "\(left) in its tracker." : "")\(claims > 0 ? kept : "")"
        .printable)
  case "on", "off":
    takes(1)
    show(
      call(
        "extension-enable", ["id": .string(words[0]), "enabled": .bool(a.positional[0] == "on")], timeout: 60), a)
  case "signin":
    takes(1)
    show(signIn(words[0], a), a)
  case "signout":
    takes(1)
    let result = call("extension-signout", ["id": .string(words[0])], timeout: signOutTimeout)
    if a.json {
      printJSON(result)
    } else {
      print("Signed out on this Mac. The server can still list the sign-in.")
    }
  case "set":
    takes(2)
    let parts = words[1].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    show(call("extension-settings", ["id": .string(words[0]), "values": setting(words[0], parts)], timeout: 60), a)
  default:
    die(extensionsUsage)
  }
}

func show(_ info: JSON, _ a: Args) {
  if a.json { printJSON(info) } else { printExtension(decode(info, as: ExtensionInfo.self)) }
}

/// The installed extension with the id. It ends `sb` when there is none.
func installed(_ id: String) -> JSON {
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

/// Signs in to the extension in the browser, and returns the extension as it is then. It ends `sb` when that fails, and
/// when the user doesn't say yes to the hosts that sbd asks about.
private func signIn(_ id: String, _ a: Args) -> JSON {
  var args: [String: JSON] = ["id": .string(id)]
  // The hosts or the server can change between the question and the yes, and sbd then asks again.
  while true {
    switch decode(call("extension-signin", args, timeout: 120), as: SignInAnswer.self) {
    case .started(let start):
      sayPage(start.url, to: "sign in", openError: start.openError, a)
      return call(
        "extension-signin-wait", ["id": .string(id), "attempt": .string(start.attempt)],
        // The exchange of the code and the Keychain come after the browser's time limit.
        timeout: TimeInterval(start.timeoutSeconds) + 120)
    case .question(let asked):
      let question = asked.text(for: id).printableLines
      if a.json || isatty(STDIN_FILENO) == 0 {
        die("\(question)\nRun sb ext signin \(id) in a terminal to answer")
      }
      confirm(
        verb: "continue", "with the sign-in to \(id)", question,
        refused: "Not signed in. sb ext signin \(id) asks again.")
      args["answer"] = try? JSON(encoding: asked)
    }
  }
}

func printExtension(_ e: ExtensionInfo) {
  var state = e.enabled ? e.state.text ?? "ready" : "off"
  if e.enabled && e.state == .needsSignIn { state = "needs you to sign in: sb ext signin \(e.id)" }
  if e.enabled && e.permissions != nil && !e.approved { state = "needs your approval: sb ext approve \(e.id)" }
  printWrapped([e.id, e.name, e.version, state].filter { !$0.isEmpty }.joined(separator: "  "))
  if let signIn = e.signIn {
    let progress = signIn.waiting ? "waiting for your browser" : signIn.signedIn ? "signed in" : "not signed in"
    printWrapped("  sign-in: \([progress, signIn.error].compactMap { $0 }.joined(separator: ", "))")
  }
  for s in e.settings {
    var value = s.isSet ? s.value ?? "set" : s.optional ? "not set, optional" : "not set"
    if s.isDefault == true, let text = s.value { value = "\(text) (the default)" }
    if s.isUnknown == true { value = "sbd can't tell, because it has no answer from the login Keychain" }
    printWrapped("  \(s.key) (\(s.label)): \(value)")
  }
}
