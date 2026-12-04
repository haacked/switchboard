import Foundation
import SwitchboardCore

/// `sb host [ls]` lists the remote hosts and their ssh links. `sb host connect <host>` and
/// `sb host disconnect <host>` open and close one link and print the host's row.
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
  case "connect", "disconnect":
    guard a.positional.count > 1 else { die("host \(verb) needs a host") }
    guard let result = resultUnlessJSON(a, "host-\(verb)", ["host": .string(a.positional[1])]) else { return }
    printHosts([decode(result, as: HostStatus.self)])
  default:
    die("unknown host command \(verb). Use ls, connect, or disconnect")
  }
}

private func printHosts(_ hosts: [HostStatus]) {
  let width = hosts.map(\.name.count).max() ?? 0
  let boxes = hosts.contains { $0.box != nil }
  func pad(_ text: String, _ length: Int) -> String { text.padding(toLength: length, withPad: " ", startingAt: 0) }
  for h in hosts {
    let state = h.problem != nil ? "invalid" : h.link?.rawValue ?? "-"
    let detail = h.problem ?? h.destination ?? "perSession layout"
    // The widths of the longest kind, hogli, the longest state, disconnected, and the longest box status, canceling.
    let box = boxes ? "\(pad(h.box ?? "", 9))  " : ""
    print("\(pad(h.name, width))  \(pad(h.kind ?? "-", 5))  \(pad(state, 12))  \(box)\(detail)")
    for line in h.error?.split(whereSeparator: \.isNewline) ?? [] { print("    \(line)") }
    if let retryAt = h.retryAt { print("    Tries again in \(max(0, retryAt - nowMs()) / 1000) s") }
  }
}
