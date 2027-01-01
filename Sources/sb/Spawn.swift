import Foundation
import SwitchboardCore

/// The request's `planMode` for `--plan-mode`.
func planMode(_ a: Args) -> Bool? {
  a.switches.contains("--plan-mode") ? true : nil
}

func spawn(_ a: Args) {
  if let card = a.values["--pending"] { return awaitLocalStart(a, card: card) }
  if asksForLocalStart(a) { return askLocalStart(a, repository: a.values["--repo"]) }
  var args = a.strings([
    "--branch": "branch", "--prompt": "prompt", "--after": "after", "--name": "name", "--base": "base",
    "--model": "model", "--account": "account", "--wait": "wait", "--host": "host",
  ])
  // A path on a host is passed as typed, and the host resolves its ~. On a host, a --repo that starts with . is
  // joined to the host's folder, because any other relative value names a repository.
  if let repo = a.values["--repo"] {
    let path: String
    if let cwd = cliCwd {
      path = repo.hasPrefix(".") ? SessionHost.hostFolder(repo, cwd: cwd) : repo
    } else {
      path = SessionHost.namesRemote(a.values["--host"]) ? repo : repo.repositoryArgument
    }
    args["repository"] = .string(path)
  }
  if a.switches.contains("--followup") { args["followup"] = .bool(true) }
  if a.switches.contains("--no-auto") { args["autoMode"] = .bool(false) }
  if let planMode = planMode(a) { args["planMode"] = .bool(planMode) }
  if author == .claude, let parent = ProcessInfo.processInfo.environment["SB_SESSION_ID"] {
    args["parent"] = .string(parent)
  }
  printSessionAnswer(a, call("spawn", args, timeout: 300))
}

/// Whether `new` or `spawn` came from a host and names this Mac. sbd then starts nothing and asks the user.
func asksForLocalStart(_ a: Args) -> Bool { cliHost != nil && a.values["--host"] == SessionHost.local }

/// Asks the user for a session on this Mac. The repository goes as typed, because sbd takes only `owner/name`. Each flag
/// that the user's card can't show goes too, so sbd refuses it by name. A request id doesn't, because sbd answers an
/// equal request with the open card.
func askLocalStart(_ a: Args, repository: String?) {
  var args = a.strings([
    "--branch": "branch", "--prompt": "prompt", "--after": "after", "--name": "name", "--base": "base",
    "--model": "model", "--account": "account", "--wait": "wait", "--project": "group",
  ])
  args["repository"] = repository.map(JSON.string)
  for (flag, key) in [("--followup", "followup"), ("--worktree", "worktree")] where a.switches.contains(flag) {
    args[key] = true
  }
  if a.switches.contains("--no-auto") { args["autoMode"] = false }
  args["planMode"] = planMode(a).map(JSON.bool)
  args.merge(callerArg) { $1 }
  guard let status = resultUnlessJSON(a, "local-start-ask", args, timeout: 300, as: LocalStartStatus.self) else {
    return
  }
  print(
    "Nothing started. Request \(status.pending) waits in the Switchboard app on the user's Mac, where only the user can allow or deny it. Tell the user, then end your turn."
  )
  print("Read the decision later with: sb spawn --pending \(status.pending) --timeout 0")
}

/// The longest `--timeout` of `sb spawn --pending`. sbd stops a host's `sb` after 600 s.
private let longestLocalStartWait: TimeInterval = 540

/// Waits up to `--timeout` seconds, 60 by default, for the user's decision on the request `text`, and prints it.
private func awaitLocalStart(_ a: Args, card text: String) {
  guard let id = Int64(text) else { die("--pending needs the number that sb spawn --host local printed") }
  let timeout = a.values["--timeout"].map { Double($0) ?? -1 } ?? 60
  guard (0...longestLocalStartWait).contains(timeout) else {
    die("--timeout needs a number of seconds from 0 to \(Int(longestLocalStartWait))")
  }
  let status: LocalStartStatus
  do {
    status = try client.awaitLocalStart(id, timeout: timeout)
  } catch {
    die("\(error)")
  }
  if a.json { return printJSON((try? JSON(encoding: status)) ?? .null) }
  switch status.decision {
  case .pending: print("The request still waits for the user's decision, or its session is being made.")
  case .approved: print("The user allowed the request, and the session is on the Mac. You can't read it or message it.")
  case .denied: print("The user denied the request. Do not ask again unless the user tells you to.")
  case .expired: print("Nobody decided within a day, so the request expired. Nothing started.")
  case .failed: print("The start failed on the Mac. The user can see why.")
  }
}
