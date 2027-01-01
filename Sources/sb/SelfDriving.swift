import Foundation
import SwitchboardCore

/// `sb self-driving`: the PostHog self-driving inbox reports that sbd caches. It has no run command, because each
/// run creates a real cloud task. `start` claims a report for a local session and never takes one over.
func selfDriving(_ a: Args) {
  let words = Array(a.positional.dropFirst())
  switch a.positional.first {
  case nil:
    printSelfDrivingList(call("selfdriving"), a)
  case "refresh":
    printSelfDrivingList(call("selfdriving-refresh", ["maxAgeSeconds": 0], timeout: 60), a)
  case "show":
    guard words.count == 1 else { die("usage: sb self-driving show <id> [--json]") }
    let result = call("selfdriving-report", ["id": .string(words[0])], timeout: 60)
    let sessions = decode(call("ls"), as: [SessionSummary].self).filter {
      $0.selfDrivingReport?.matches(words[0]) == true
    }
    if a.json {
      // `InboxReportDetail` has no `localSessions` key.
      var object = result.object ?? [:]
      object["localSessions"] = .array(sessions.map { ["id": .string($0.id), "name": .string($0.name)] })
      return printJSON(.object(object))
    }
    printReport(decode(result, as: InboxReportDetail.self))
    for s in sessions { print("session: \(s.name) (\(s.id))".printable) }
  case "start":
    let usage = "usage: sb self-driving start <id> [--path <folder>] [--project <project>] [--json]"
    guard words.count == 1, a.switches.isSubset(of: ["--json"]),
      Set(a.allValues.keys).isSubset(of: ["--path", "--project"])
    else { die(usage) }
    var args = a.strings(["--project": "group"])
    args["id"] = .string(words[0])
    if let path = a.values["--path"] { args["path"] = .string(URL(fileURLWithPath: path.expandingTilde).path) }
    let result = call("selfdriving-start", args, timeout: 300)
    let answer = decode(result, as: SelfDrivingStart.self)
    if a.json {
      printJSON(result)
    } else if let session = answer.started {
      printSession(session)
    }
    if let holder = answer.heldBy {
      if !a.json { warn(holdingLine(holder)) }
      exit(1)
    }
  case "release":
    guard words.count == 1, a.switches.isSubset(of: ["--json"]), a.allValues.isEmpty else {
      die("usage: sb self-driving release <session> [--json]")
    }
    let result = call("selfdriving-release", ["session": .string(words[0])], timeout: 120)
    if a.json { return printJSON(result) }
    print("Released the PostHog claim of report \(result["released"]?.string ?? "?"). The session stays.")
  case "setup":
    let result = call("selfdriving-setup", timeout: 60)
    if a.json { return printJSON(result) }
    printSetup(decode(result, as: SelfDrivingSetup.self))
  case "key":
    guard words.isEmpty, a.allValues.isEmpty, a.switches.isSubset(of: ["--check", "--json"]) else {
      die("usage: sb self-driving key [--check] [--json], with the key on stdin")
    }
    let check = a.switches.contains("--check")
    let result = call(
      "selfdriving-key",
      [
        "key": .string(
          readSecret(
            "PostHog personal API key: ",
            missing: "no key: paste a PostHog personal API key, or pipe it to sb self-driving key")),
        "save": .bool(!check),
      ], timeout: 90)
    let answer = decode(result, as: SelfDrivingKeyResult.self)
    if a.json {
      printJSON(result)
    } else {
      if answer.saved { print("Saved the key to the login Keychain as \(SelfDriving.keychainService).") }
      printSetup(answer.setup)
    }
    // A key that PostHog refused, or that sbd couldn't save, fails the command.
    let refused = answer.setup.keyError.map { $0.code != .scope } ?? false
    if !answer.saved && (!check || refused) { exit(1) }
  case "settings":
    var args: [String: JSON] = [:]
    let enable = a.switches.contains("--enable")
    let disable = a.switches.contains("--disable")
    if enable && disable { die("pass --enable or --disable, not both") }
    if enable || disable { args["enabled"] = .bool(enable) }
    if let project = a.values["--project"] {
      guard let id = Int(project) else { die("--project takes a PostHog project id, such as 2") }
      args["projectId"] = .number(Double(id))
    }
    if let reviewers = a.allValues["--reviewer"] { args["reviewers"] = .array(reviewers.map(JSON.string)) }
    if let tags = a.allValues["--tag"] { args["tags"] = .array(tags.map(JSON.string)) }
    let result = call(args.isEmpty ? "selfdriving" : "selfdriving-settings", args)
    if a.json { return printJSON(result) }
    let list = decode(result, as: SelfDrivingList.self)
    print(
      "enabled: \(list.enabled ? "yes" : "no")\(list.shown ? "" : " (hidden until it has a project and a reviewer)")")
    print("project: \(list.projectId)")
    print("reviewers: \(list.reviewers.isEmpty ? "none" : list.reviewers.joined(separator: ", "))")
    print("tags: \(list.tags.joined(separator: ", "))")
  default:
    die(
      "usage: sb self-driving [--json] | show <id> [--json] | start <id> | release <session> | refresh | setup [--json] | key [--check] | settings"
    )
  }
}

private func printSelfDrivingList(_ result: JSON, _ a: Args) {
  if a.json { return printJSON(result) }
  let list = decode(result, as: SelfDrivingList.self)
  // sbd releases claims while the view is hidden too.
  if let waiting = list.claimsToRelease, waiting > 0 {
    warn("\(waiting) \(waiting == 1 ? "claim waits" : "claims wait") to be released in PostHog")
  }
  guard list.shown else {
    return print(SelfDriving.offHint)
  }
  if let error = list.error { printSelfDrivingError(error, appURL: list.appURL) }
  for r in list.reports {
    let age = r.createdMs.map { ago($0) } ?? "?"
    let repo = r.repoSlug.map { "  \($0)" } ?? ""
    print(
      "\((r.priority ?? "--").padding(toLength: 3, withPad: " ", startingAt: 0)) \(age.padding(toLength: 4, withPad: " ", startingAt: 0))  \(ConventionalCommit.plainTitle(r.title))\(repo)  \(r.id)"
    )
  }
  if list.reports.isEmpty && list.error == nil {
    print(list.polledAt == nil ? "No reports read yet. sb self-driving refresh reads them." : "No reports.")
  }
}

/// The error, then the steps that fix a missing, refused, or short-scoped key.
private func printSelfDrivingError(_ error: SelfDrivingError, appURL: String) {
  warn(error.message)
  switch error.code {
  case .noKey, .refused, .scope:
    warn(
      """
      Make a personal API key at \(SelfDriving.keyURL(appURL: appURL)) with the scopes \(SelfDriving.keyScopes). \
      \(SelfDriving.scopeDelay) Then save it in Settings ▸ Self-driving, or with this command, which prompts for it:
        sb self-driving key
      """)
  case .other, .claimConflict, .claimGone:
    break
  }
}

/// The key's state, then the projects and reviewers that `settings --project` and `--reviewer` take.
private func printSetup(_ setup: SelfDrivingSetup) {
  if let error = setup.keyError {
    print("key: \(error.message)")
  } else {
    print("key: works\(setup.keyLabel.map { " (\($0))" } ?? "")")
  }
  if let organization = setup.organizationId { print("organization: \(organization)") }
  if let error = setup.projectsError { warn(error) }
  if !setup.projects.isEmpty {
    print("projects:")
    for p in setup.projects { print("  \(p.id)  \(p.name)") }
  }
  if let error = setup.membersError { warn(error) }
  if setup.membersLimited { warn(SelfDriving.membersLimitedHint) }
  if !setup.members.isEmpty {
    print("reviewers you can pick:")
    for m in setup.members {
      print("  \(m.uuid)  \(m.name.isEmpty ? "-" : m.name)  \(m.email)\(m.isKeyOwner ? "  (you)" : "")")
    }
  }
}

/// A key from stdin. A terminal gets the prompt without echo, so the key stays off the screen and out of shell history.
/// `missing` is the error for an empty key.
func readSecret(_ prompt: String, missing: String) -> String {
  var text: String
  if isatty(STDIN_FILENO) != 0 {
    #if os(Linux)
      die("sb can't hide a typed key on Linux. Pipe the key to sb")
    #else
      var buffer = [CChar](repeating: 0, count: 4096)
      guard readpassphrase(prompt, &buffer, buffer.count, RPP_ECHO_OFF) != nil else {
        die("couldn't read the key")
      }
      text = String(cString: buffer)
      buffer.withUnsafeMutableBufferPointer { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }
    #endif
  } else {
    text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
  }
  text = text.trimmingCharacters(in: .whitespacesAndNewlines)
  guard !text.isEmpty else { die(missing) }
  return text
}

/// Who holds a report that `start` didn't claim, and since when.
private func holdingLine(_ holder: ReportHolder) -> String {
  let since = holder.sinceMs.map { " since \(ago($0)) ago" } ?? ""
  let who = holder.isYou ? "You (\(holder.name))" : holder.name
  return "\(who) has worked on this report\(since), so sbd didn't claim it."
}

private func printReport(_ d: InboxReportDetail) {
  let r = d.report
  print(ConventionalCommit.plainTitle(r.title))
  let facts = [
    r.priority, r.repoSlug, r.createdMs.map { "\(ago($0)) ago" }, d.signalCount.map { "\($0) signals" },
    r.tags.isEmpty ? nil : r.tags.joined(separator: ", "),
  ].compactMap { $0 }
  print(facts.joined(separator: " · "))
  print("state: \(d.workState ?? "unknown")\(d.assignee.map { ", claimed by \($0)" } ?? "")")
  if let pr = d.implementationPRURL { print("pull request: \(pr)") }
  print(r.posthogURL)
  print("")
  print(d.summary)
}
