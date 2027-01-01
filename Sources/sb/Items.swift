import Foundation
import SwitchboardCore

private let itemsUsage =
  "usage: sb items [--json] | <source> [--view V] [--refresh] | show <source> <item> | start <source> <item> [--preset P] [--project <project>] [--path FOLDER | --host HOST] | do <source> <item> <action> | release <session>"

/// `sb items`: the work items that the sources list. A source can't be named `show`, `start`, `do`, or `release`.
func items(_ a: Args) {
  let words = Array(a.positional.dropFirst())
  /// Ends the command for a wrong count of words, and for a flag that it doesn't read.
  func takes(_ count: Int, values: Set<String> = [], switches: Set<String> = []) {
    guard words.count == count else { die(itemsUsage) }
    let command = (["items"] + a.positional.prefix(1)).joined(separator: " ")
    requireKnownFlags(a, command, switches: switches.union(["--json"]), values: values)
  }
  func item() -> [String: JSON] { ["source": .string(words[0]), "id": .string(words[1])] }
  switch a.positional.first {
  case nil:
    takes(0)
    let result = call("items-sources")
    if a.json { return printJSON(result) }
    let sources = decode(result, as: [SourceDescriptor].self)
    for s in sources { printWrapped(sourceLine(s)) }
    if sources.isEmpty { print("No sources.") }
  case "show":
    takes(2)
    let result = call("item", item(), timeout: 60)
    if a.json { return printJSON(result) }
    printItem(decode(result, as: WorkItemDetail.self))
  case "start":
    takes(2, values: ["--preset", "--project", "--path", "--host"])
    var args = item()
    args.merge(a.strings(["--preset": "preset", "--project": "group", "--host": "host"])) { $1 }
    if let path = a.values["--path"] { args["path"] = .string(URL(fileURLWithPath: path.expandingTilde).path) }
    let result = call("items-start", args, timeout: 300)
    let answer = decode(result, as: ItemStart.self)
    if a.json {
      printJSON(result)
    } else if let session = answer.started {
      printSession(session)
    }
    if let holder = answer.heldBy {
      if !a.json { warn("\(holderLine(holder)), so sbd started nothing.") }
      exit(1)
    }
  case "do":
    takes(3)
    // sbd can read the item before the action, and each of the two can take 30 seconds.
    let result = call("items-do", item().merging(["action": .string(words[2])]) { $1 }, timeout: 120)
    if a.json { printJSON(result) } else { print("Ran \(words[2]) on \(words[1]).".printable) }
  case "release":
    takes(1)
    let result = call("items-release", ["session": .string(words[0])], timeout: 300)
    if a.json { return printJSON(result) }
    let note = result["note"]?.string.map { " \($0)" } ?? ""
    print(
      "Released \(result["released"]?.string ?? "?") of \(result["source"]?.string ?? "?"). The session stays.\(note)"
        .printable)
  case let source?:
    takes(0, values: ["--view"], switches: ["--refresh"])
    var args = a.strings(["--view": "view"])
    args["source"] = .string(source)
    let refresh = a.switches.contains("--refresh")
    let result = call(refresh ? "items-refresh" : "items", args, timeout: 60)
    if a.json { return printJSON(result) }
    printItems(decode(result, as: WorkItemList.self))
  }
}

private func sourceLine(_ s: SourceDescriptor) -> String {
  let state = s.state.text ?? s.count.map { "\($0) items" } ?? "ready"
  let views = "views: \(s.views.map(\.id).joined(separator: ", "))"
  return ([s.id, s.title, state, views] + [s.links?.waitingText].compactMap { $0 }).joined(separator: "  ")
}

extension SourceDescriptor.State {
  /// What keeps the source from working, or nil for one that is ready.
  var text: String? {
    switch self {
    case .ready: nil
    case .needsSignIn: "needs a sign-in"
    case .needsSettings: "needs settings"
    case .needsApproval: "needs your approval"
    case .failed(let message): message
    }
  }
}

private func printItems(_ list: WorkItemList) {
  if let error = list.error { warn(error) }
  for item in list.items {
    let facts = [item.status, item.repo, item.session.map { "worked on by \($0)" }].compactMap { $0 }
    print(([item.id, item.title] + facts).joined(separator: "  ").printable)
  }
  if list.items.isEmpty && list.error == nil { print("No items.") }
  if let notice = list.cutNotice { warn(notice) }
}

private func printItem(_ d: WorkItemDetail) {
  let item = d.item
  print((d.heading ?? item.title).printable)
  let facts = [item.id, item.status, item.repo, item.updatedAt.map { "updated \($0)" }].compactMap { $0 }
  print(facts.joined(separator: " · ").printable)
  for field in d.fields { print("\(field.label): \(field.value)".printable) }
  if let holder = d.holder { print(holderLine(holder).printable) }
  if let session = item.session { print("session: \(session)".printable) }
  if let url = item.url { print(url.printable) }
  if let body = d.body, !body.isEmpty { print("\n\(body.printableLines)") }
}

private func holderLine(_ holder: WorkItemHolder) -> String {
  let who = holder.isYou ? "You (\(holder.name)) work" : "\(holder.name) works"
  return "\(who) on this item\(holder.since.map { " since \($0)" } ?? "")"
}
