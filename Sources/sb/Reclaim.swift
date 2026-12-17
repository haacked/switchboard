import Foundation
import SwitchboardCore

/// `sb reclaim <session> [--dry-run]` and `sb reclaim --list [--project <p>]`.
func reclaimCommand(_ a: Args) {
  if a.switches.contains("--list") {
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
    for check in result["checks"]?.array ?? [] where check["ok"]?.bool == false {
      print("refuses (\(check["check"]?.string ?? "?")): \(check["refusal"]?.string ?? "")")
    }
    print("would delete \(deletes.count) paths (up to \(bytesText(result["estimatedBytes"]))) from \(cwd):")
    deletes.forEach { print("  \($0)") }
  } else {
    print(
      "deleted \(deletes.count) paths from \(cwd). sb get shows the space freed once the trash empties, and sbd restores them before claude next starts."
    )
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
  let skip = a.switches.contains("--skip-command")
  let result = call("restore", ["session": .string(a.session("restore")), "skipCommand": .bool(skip)])
  if a.json { return printJSON(result) }
  print(skip ? "ended the reclaim without the restore command; claude starts" : "restoring; claude starts when it ends")
}

private func bytesText(_ value: JSON?) -> String {
  guard let bytes = value?.double else { return "an unknown size" }
  return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

private func freedText(_ value: JSON?) -> String {
  value?.double == nil ? "" : ", freed \(bytesText(value))"
}
