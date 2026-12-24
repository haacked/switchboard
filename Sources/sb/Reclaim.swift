import Foundation
import SwitchboardCore

/// `sb reclaim <session> [--dry-run]` and `sb reclaim --list [--project <p>]`.
func reclaimCommand(_ a: Args) {
  let listing = a.switches.contains("--list")
  requireFlags(
    a, "reclaim", switches: ["--list", "--dry-run", "--json"], values: ["--project"], sessions: listing ? 0 : 1)
  if listing {
    var args: [String: JSON] = ["list": true]
    if let project = a.values["--project"] { args["project"] = .string(project) }
    let result = call("reclaim", args, timeout: 600)
    if a.json { return printJSON(result) }
    for row in result["sessions"]?.array ?? [] {
      let name = row["name"]?.string ?? ""
      let id = row["session"]?.string ?? ""
      if let reclaim = row["reclaim"] {
        print("\(id)  \(name)  reclaimed (\(reclaim["state"]?.string ?? "?"))\(freedText(reclaim["freedBytes"]))")
      } else if let refusal = row["refusal"]?.string {
        print("\(id)  \(name)  can't: \(refusal)")
      } else {
        print("\(id)  \(name)  up to \(bytesText(row["estimatedBytes"]))")
      }
    }
    return
  }
  let dryRun = a.switches.contains("--dry-run")
  let result = call(
    "reclaim", ["session": .string(a.session("reclaim")), "dryRun": .bool(dryRun)], timeout: 600)
  if a.json { return printJSON(result) }
  let deletes = (result["deletes"]?.array ?? []).compactMap(\.string)
  let cwd = result["cwd"]?.string ?? ""
  if dryRun {
    for check in result["checks"]?.array ?? [] {
      let name = check["check"]?.string ?? "?"
      print(check["ok"]?.bool == false ? "refuses (\(name)): \(check["refusal"]?.string ?? "")" : "ok (\(name))")
    }
    print("would delete \(deletes.count) paths (up to \(bytesText(result["estimatedBytes"]))) from \(cwd):")
    deletes.forEach { print("  \($0)") }
  } else {
    let pending = (result["pending"]?.array ?? []).count
    let after = "sb get shows the space freed once they are gone, and sbd restores them before claude next starts."
    if pending > 0 {
      // The folder is on another volume than the trash, so sbd deletes in place after it answers.
      print("deleting \(pending) paths in \(cwd). \(after)")
    } else {
      print("deleted \(deletes.count) paths from \(cwd). \(after)")
    }
  }
  for (key, label) in [("keeps", "keeps"), ("leaves", "leaves, because no rule names them")] {
    let paths = (result[key]?.array ?? []).compactMap(\.string)
    guard !paths.isEmpty else { continue }
    print("\(label):")
    paths.forEach { print("  \($0)") }
  }
}

/// `sb restore <session> [--skip-command]`.
func restoreCommand(_ a: Args) {
  requireFlags(a, "restore", switches: ["--skip-command", "--json"], sessions: 1)
  let skip = a.switches.contains("--skip-command")
  let result = call("restore", ["session": .string(a.session("restore")), "skipCommand": .bool(skip)])
  if a.json { return printJSON(result) }
  print(skip ? "ended the reclaim without the restore command; claude starts" : "restoring; claude starts when it ends")
}

/// Refuses a flag that the command doesn't define, which sb would otherwise ignore.
func requireKnownFlags(_ a: Args, _ command: String, switches: Set<String>, values: Set<String> = []) {
  let unknown = a.switches.subtracting(switches).union(Set(a.allValues.keys).subtracting(values)).sorted()
  if !unknown.isEmpty { die("sb \(command) doesn't take \(unknown.joined(separator: ", "))") }
}

/// Refuses a flag that the command doesn't define, and any word beyond its `sessions` session arguments. sb reads
/// a word that starts with `--` as a switch and every other word as an argument, so a misspelled `--dry-run`, such
/// as `-dry-run`, would otherwise delete the files.
private func requireFlags(
  _ a: Args, _ command: String, switches: Set<String>, values: Set<String> = [], sessions: Int
) {
  requireKnownFlags(a, command, switches: switches, values: values)
  let extra = a.positional.dropFirst(sessions)
  if !extra.isEmpty { die("sb \(command) doesn't take \(extra.joined(separator: " "))") }
}

private func bytesText(_ value: JSON?) -> String {
  guard let bytes = value?.double else { return "an unknown size" }
  return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

private func freedText(_ value: JSON?) -> String {
  value?.double == nil ? "" : ", freed \(bytesText(value))"
}
