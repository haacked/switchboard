import Foundation
import SwitchboardCore

/// `sb host [ls]` lists the remote hosts and their ssh links. `sb host connect <host>` and
/// `sb host disconnect <host>` open and close one link and print the host's row. `sb host setup <host>` and
/// `sb host doctor <host>` print one line per check and exit 1 when a check fails.
func host(_ a: Args) {
  let verb = a.positional.first ?? "ls"
  switch verb {
  case "ls":
    guard let hosts = resultUnlessJSON(a, "hosts", as: [HostStatus].self) else { return }
    if hosts.isEmpty {
      print("No hosts. Add them under hosts in \(client.home.config).")
      return
    }
    printHosts(hosts)
    // sbd fills every row from the same read.
    if let readAt = hosts.lazy.compactMap(\.boxReadAt).first {
      print("The box states are \(ago(readAt)) old. sbd is reading them again, so run `sb host ls` again to see them.")
    }
  case "connect", "disconnect":
    guard a.positional.count > 1 else { die("host \(verb) needs a host") }
    guard let result = resultUnlessJSON(a, "host-\(verb)", ["host": .string(a.positional[1])]) else { return }
    printHosts([decode(result, as: HostStatus.self)])
  case "setup", "doctor":
    guard a.positional.count > 1 else { die("host \(verb) needs a host") }
    let hostWait = (try? client.home.readConfig())?.hostWaitSeconds ?? Config().hostWaitSeconds
    let timeout = verb == "setup" ? HostCheck.setupSeconds(hostWaitSeconds: hostWait) : HostCheck.doctorSeconds
    let result = call("host-\(verb)", ["host": .string(a.positional[1])], timeout: timeout)
    let checks = decode(result, as: [HostCheck].self)
    if a.json {
      printJSON(result)
    } else {
      for c in checks { print("\(c.result.rawValue) \(c.check) \(c.detail)") }
    }
    if checks.contains(where: \.fails) { exit(1) }
  default:
    die("unknown host command \(verb). Use ls, connect, disconnect, setup, or doctor")
  }
}

private func printHosts(_ hosts: [HostStatus]) {
  let width = hosts.map(\.name.count).max() ?? 0
  let boxes = hosts.contains { $0.box != nil }
  func pad(_ text: String, _ length: Int) -> String { text.padding(toLength: length, withPad: " ", startingAt: 0) }
  for h in hosts {
    let state = h.problem != nil ? "invalid" : h.link?.rawValue ?? "-"
    let boxCount = h.boxes.map { ", \($0) \($0 == 1 ? "box" : "boxes")" } ?? ""
    let detail = h.problem ?? h.destination ?? "perSession layout\(boxCount)"
    // The widths of the longest kind, hogli, the longest state, disconnected, and the longest box status, canceling.
    let box = boxes ? "\(pad(h.box ?? "", 9))  " : ""
    print("\(pad(h.name, width))  \(pad(h.kind ?? "-", 5))  \(pad(state, 12))  \(box)\(detail)")
    for line in h.error?.split(whereSeparator: \.isNewline) ?? [] { print("    \(line)") }
    if let retryAt = h.retryAt { print("    Tries again in \(max(0, retryAt - nowMs()) / 1000) s") }
  }
}
