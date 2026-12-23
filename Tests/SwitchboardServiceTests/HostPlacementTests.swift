import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let place = "0123456789abcdef0123456789abcdef"
private let mark = HostPlacement.mark(of: place)

/// A host's processes as `ps -A -o pid=,ppid=,pgid=,args=` prints them: init, the tmux server, session a's Claude
/// pane shell with claude below it, session b's Claude pane, and each row of `more`.
private func snapshot(_ more: [String], panes extra: [String: PaneRow] = [:]) -> Service.Snapshot {
  var read = Service.Snapshot()
  read.processes = ProcessTable.parse(
    ([
      "1 0 1 /sbin/init", "50 1 50 tmux -S /home/u/.sb/tmux.sock new-session", "100 50 100 -bash",
      "110 100 100 claude --session-id u-a", "200 50 200 -bash",
    ] + more).joined(separator: "\n"))
  read.panes = ["a-claude": PaneRow(pid: 100, dead: false, clients: 0, server: 50)]
  read.panes["b-claude"] = PaneRow(pid: 200, dead: false, clients: 0, server: 50)
  read.panes.merge(extra) { $1 }
  return read
}

/// The shim's `sb` and its holder, below `parent`. The holder carries `word` in its argv.
private func shim(below parent: Int, pid: Int = 300, word: String = mark) -> [String] {
  [
    "\(pid) \(parent) \(pid) python3 /home/u/.sb/bin/sb-shim cli ls",
    "\(pid + 1) \(pid) \(pid) /bin/sh -c read line \(word)",
  ]
}

/// `HostPlacement` names the session of a shim's `cli` from one read of the host's panes and processes.
@Suite struct HostPlacementTests {
  @Test func aHolderBelowASessionsClaudePanePlacesTheShimInThatSession() {
    #expect(HostPlacement.session(place: place, in: snapshot(shim(below: 110)), sessions: ["a", "b"]) == "a")
  }

  @Test func aHolderBelowASessionsShellPanePlacesTheShimInThatSession() {
    let read = snapshot(
      ["400 50 400 -zsh"] + shim(below: 400), panes: ["b-shell": PaneRow(pid: 400, dead: false, clients: 1, server: 50)]
    )
    #expect(HostPlacement.session(place: place, in: read, sessions: ["a", "b"]) == "b")
  }

  /// tmux lists each pane of a session's tmux session after the first in `others`.
  @Test func aHolderBelowAnotherPaneOfTheSessionsTmuxSessionPlacesTheShim() {
    var read = snapshot(["500 50 500 /bin/sh -c sb"] + shim(below: 500))
    read.panes["a-claude"]?.others = [500]
    #expect(HostPlacement.session(place: place, in: read, sessions: ["a", "b"]) == "a")
  }

  @Test func aHolderBelowThePanesOfTwoSessionsIsPlacedNowhere() {
    var read = snapshot(shim(below: 110))
    read.panes["b-claude"]?.others = [100]
    #expect(HostPlacement.session(place: place, in: read, sessions: ["a", "b"]) == nil)
  }

  @Test(arguments: [
    ("no process carries the mark", shim(below: 110, word: "sb-place-\(String(repeating: "0", count: 64))")),
    ("the mark is part of a longer word", shim(below: 110, word: "x\(mark)")),
    ("two processes carry the mark", shim(below: 110) + shim(below: 200, pid: 600)),
    ("the holder runs outside every pane", ["700 1 700 sshd: u@pts/0"] + shim(below: 700)),
    ("the holder runs in the tmux server outside every pane", shim(below: 50)),
    ("the walk up stops before pid 1", shim(below: 999)),
  ])
  func aShimThatTheReadDoesntPlaceInOneSessionIsPlacedNowhere(_ label: String, _ rows: [String]) {
    #expect(HostPlacement.session(place: place, in: snapshot(rows), sessions: ["a", "b"]) == nil, "\(label)")
  }

  @Test func aPaneOfASessionThatSbdDoesntHoldPlacesNothing() {
    #expect(HostPlacement.session(place: place, in: snapshot(shim(below: 110)), sessions: ["b"]) == nil)
  }

  @Test func aDeadPanePlacesNothing() {
    var read = snapshot(shim(below: 110))
    read.panes["a-claude"]?.dead = true
    #expect(HostPlacement.session(place: place, in: read, sessions: ["a", "b"]) == nil)
  }

  @Test func theMarkIsTheSHA256OfThePlaceInHex() {
    #expect(
      HostPlacement.mark(of: "abc") == "sb-place-ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
  }

  @Test(arguments: [
    (place, true), (String(place.dropLast()), false), (place + "0", false), (place.uppercased(), false),
    (String(place.dropLast()) + "g", false), ("", false),
  ])
  func aPlaceIs32LowercaseHexDigits(_ text: String, _ valid: Bool) {
    #expect(HostPlacement.isPlace(text) == valid)
  }

  @Test func aRunCallsItsLookupOnce() {
    let client = HostCLIClient(site: .host("mini"), place: place)
    var calls = 0
    let find = { (_: String) -> String? in
      calls += 1
      return nil
    }
    #expect(client.session(find) == nil)
    #expect(client.session(find) == nil)
    #expect(calls == 1)
  }

  @Test func aRunCallsALookupThatThrewAgain() {
    let client = HostCLIClient(site: .host("mini"), place: place)
    #expect(throws: APIError.self) { try client.session { _ in throw APIError("unread") } }
    #expect(client.session { _ in "a" } == "a")
  }

  @Test func aRunWithoutAPlaceIsPlacedNowhereWithoutALookup() {
    let client = HostCLIClient(site: .host("mini"), place: nil)
    #expect(client.session { _ in "a" } == nil)
  }
}
