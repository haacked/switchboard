import Foundation
import SwitchboardCore

/// `sb issues`: the open issues from the configured sources, which sbd caches.
func issues(_ a: Args) {
  let words = Array(a.positional.dropFirst())
  switch a.positional.first {
  case nil:
    var list = decode(call("issues"), as: IssueList.self)
    if a.switches.contains("--mine") { list.issues.removeAll { $0.bucket != .mine } }
    var hiddenBacklog = 0
    if a.switches.contains("--no-backlog") {
      hiddenBacklog = list.issues.filter(\.backlog).count
      list.issues.removeAll(where: \.backlog)
    }
    if a.json { return printJSON((try? JSON(encoding: list)) ?? .null) }
    printIssues(list, hiddenBacklog: hiddenBacklog)
  case "start":
    guard let ref = words.first else { die("usage: sb issues start <owner/name#N> [--preset P] [--project <project>]") }
    var args: [String: JSON] = ["issue": .string(ref)]
    args.merge(a.strings(["--preset": "preset", "--project": "group"])) { $1 }
    if let path = a.values["--path"] { args["path"] = .string(URL(fileURLWithPath: path.expandingTilde).path) }
    printSessionAnswer(a, call("issues-start", args, timeout: 300))
  case "source", "sources":
    issueSource(a, words)
  case "team":
    var args: [String: JSON] = [:]
    if let labels = a.allValues["--label"] { args["labels"] = .array(labels.map(JSON.string)) }
    if let people = a.allValues["--person"] { args["people"] = .array(people.map(JSON.string)) }
    if let backlog = a.allValues["--backlog"] { args["backlog"] = .array(backlog.map(JSON.string)) }
    let team = decode(call(args.isEmpty ? "issues" : "issues-settings", args), as: IssueList.self).team
    if a.json { return printJSON((try? JSON(encoding: team)) ?? .null) }
    print("labels: \(team.labels.isEmpty ? "none" : team.labels.joined(separator: ", "))")
    print("people: \(team.people.isEmpty ? "none" : team.people.joined(separator: ", "))")
    if !team.backlog.isEmpty { print("backlog: \(team.backlog.joined(separator: ", "))") }
  default:
    die("usage: sb issues [--mine] [--no-backlog] | start | source add|rm|ls | team")
  }
}

private func issueSource(_ a: Args, _ words: [String]) {
  // --host names a Switchboard host for sb new. Here it would read as a GitLab host, which sb can't name yet.
  if a.values["--host"] != nil { die("sb issues source can't name a GitLab source yet") }
  // sb ignores a flag it doesn't know or doesn't read here, so one meant to name a GitLab source would act on the
  // GitHub source.
  let unread = a.switches.subtracting(["--json"]).union(Set(a.allValues.keys).subtracting(["--label", "--person"]))
  if let unknown = unread.sorted().first {
    die("sb issues source doesn't take \(unknown)")
  }
  var args = a.strings(["--label": "label", "--person": "person"])
  let result: JSON
  switch words.first {
  case "add", "rm":
    guard words.count == 2 else { die("usage: sb issues source \(words[0]) <org|owner/name> [--label L] [--person P]") }
    args["source"] = .string(words[1])
    result = call("issues-source-\(words[0])", args)
  case "ls", "list", nil:
    result = (try? JSON(encoding: decode(call("issues"), as: IssueList.self).sources)) ?? .array([])
  default:
    die("usage: sb issues source add|rm|ls")
  }
  if a.json { return printJSON(result) }
  let sources = decode(result, as: [IssueSource].self)
  if sources.isEmpty { print(noSources) }
  for source in sources { print(source.key) }
}

/// Prints the buckets, then the backlog under its own heading. `hiddenBacklog` counts the backlog issues that
/// `--no-backlog` left out.
private func printIssues(_ list: IssueList, hiddenBacklog: Int) {
  if list.sources.isEmpty {
    print(noSources)
    return
  }
  if let error = list.error { warn(error) }
  let shown = list.issues.filter { !$0.backlog }
  for bucket in IssueBucket.allCases {
    printIssueSection(bucket.title, shown.filter { $0.bucket == bucket })
  }
  printIssueSection("Backlog", list.issues.filter(\.backlog))
  if hiddenBacklog > 0 { print("Backlog (\(hiddenBacklog)) hidden") }
  if list.issues.isEmpty && hiddenBacklog == 0 { print("No open issues from \(list.sources.count) sources.") }
}

private func printIssueSection(_ title: String, _ rows: [ListedIssue]) {
  guard !rows.isEmpty else { return }
  print("\(title) (\(rows.count))")
  for row in IssueSort.updated.sorted(rows.map(\.issue)) {
    let assignees = row.assignees.isEmpty ? "" : "  @\(row.assignees.joined(separator: " @"))"
    print("  \(row.ref)  \(row.title)\(assignees)")
  }
}

private let noSources = "No sources. Add one with: sb issues source add <org|owner/name> [--label L]"
