import Foundation
import SwitchboardCore

/// `sb argocd`: sbd's login to ArgoCD.
func argoCD(_ a: Args) {
  switch a.positional.first {
  case nil, "status":
    guard a.positional.count <= 1 else { die(argoCDUsage) }
    finish(decode(call("argocd-status", timeout: 60), as: ArgoCDStatus.self), a)
  case "login":
    guard a.positional.count == 1 else { die(argoCDUsage) }
    let start = decode(call("argocd-login-start", timeout: 60), as: ArgoCDLoginStart.self)
    sayPage(start.url, to: "log in to ArgoCD", openError: start.openError, a)
    let result = call("argocd-login-wait", ["id": .string(start.id)], timeout: TimeInterval(start.timeoutSeconds + 30))
    finish(decode(result, as: ArgoCDStatus.self), a)
  default:
    die(argoCDUsage)
  }
}

private let argoCDUsage = "usage: sb argocd [status] [--json] | login [--json]"

/// Says that sbd opens the page of a sign-in, with the URL for a browser that doesn't open.
func sayPage(_ url: String, to purpose: String, openError: String?, _ a: Args) {
  // With --json, stdout holds only the answer, so the URL goes to stderr.
  // A broken URL can't be copied, so only the terminal wraps its line.
  let intro = "Opening your browser to \(purpose). If it doesn't open, visit:"
  let link = "  \(url.printable)"
  if a.json {
    warn(intro)
    FileHandle.standardError.write(Data("\(link)\n".utf8))
  } else {
    printWrapped(intro)
    print(link)
  }
  // A pipe gets the URL now, and not once the sign-in ends.
  fflush(stdout)
  if let openError { warn("The browser didn't open: \(openError)") }
}

/// Prints the status and exits 0 only when sbd is logged in.
private func finish(_ status: ArgoCDStatus, _ a: Args) -> Never {
  if a.json {
    printJSON((try? JSON(encoding: status)) ?? [:])
  } else {
    print(status.line)
  }
  exit(status.state == .loggedIn ? 0 : 1)
}
