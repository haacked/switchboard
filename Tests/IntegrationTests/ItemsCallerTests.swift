import Foundation
import SwitchboardCore
import Testing

/// Only the app starts, acts on, or releases an item. Each instance runs the sbd that trusts the C `Switchboard`
/// beside it, so the test's `sb` and `client` are a terminal's, and `appCall` is the app's.
@Suite(.blocking(timeLimit: .seconds(300))) struct ItemsCallerTests {
  /// Each op that starts, acts, or releases. The arguments claim the user, which no request field can.
  private static func writes(_ session: String) -> [(op: String, args: [String: JSON])] {
    let user: [String: JSON] = ["by": "you", "insideClaude": false]
    let requests: [(op: String, args: [String: JSON])] = [
      ("items-start", ["source": "fixture", "id": "SEC-12"]),
      ("items-do", ["source": "fixture", "id": "SEC-12", "action": "snooze"]),
      ("items-release", ["session": .string(session)]),
      ("items-start", ["source": "fixture", "id": "SEC-14", "takeover": ["name": "Ana"]]),
    ]
    return requests.map { (op: $0.op, args: $0.args.merging(user) { $1 }) }
  }

  /// The app's own requests, with the arguments that the other caller sent, get past the check. The start runs last,
  /// because it makes a session.
  private func expectTheAppPasses(_ b: ItemsBench, _ session: String) throws {
    let requests = Self.writes(session)
    #expect(try b.sbd.appCall("items-do", requests[1].args) == ["action": "snooze", "id": "SEC-12"])
    let release = try b.sbd.appFailure("items-release", requests[2].args)
    #expect(release.contains("holds no claim on an item"), "\(release)")
    let start = try b.sbd.appCall("items-start", requests[0].args, as: ItemStart.self)
    #expect(start.started?.item?.value.id == "SEC-12")
    #expect(start.started?.branch == ItemsBench.branch)
  }

  private func worker(_ b: ItemsBench) throws -> SessionSummary {
    let s = try decode(SessionSummary.self, b.sbd.sb("new", b.sbd.work, "--name", "work", "--json"))
    return try b.sbd.waitFor(s.id, "claude's pid") { $0.claudePid != nil }
  }

  // MARK: A terminal

  @Test func aTerminalThatSaysItIsTheUserIsRefused() throws {
    let b = try ItemsBench(besideApp: true)
    let s = try worker(b)

    try b.expectNoTrace {
      for (op, args) in Self.writes(s.id) {
        let refusal = failure(b.sbd, op, args)
        #expect(refusal.contains(Instance.appOnlyRefusal), "\(op): \(refusal)")
      }
    }

    try expectTheAppPasses(b, s.id)
  }

  @Test func aTerminalsSbIsRefused() throws {
    let b = try ItemsBench(besideApp: true)
    let s = try worker(b)

    try b.expectNoTrace {
      for args in [
        ["items", "start", "fixture", "SEC-12"], ["items", "do", "fixture", "SEC-12", "snooze"],
        ["items", "release", s.id],
      ] {
        let r = try b.sbd.run(args)
        #expect(r.status != 0, "\(args): \(text(r))")
        #expect(r.stderr.contains(Instance.appOnlyRefusal), "\(args): \(text(r))")
      }
    }
  }

  // MARK: Inside a session

  /// Where a process of a session sends the requests from.
  enum Place: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case workClaude, workShell, manager, projectChat, scriptRun
    /// A process that left the pane's process tree for launchd.
    case escaped
  }

  /// Runs the script that `writeScript` wrote as `items` from the place, and returns its result.
  private func runItems(from place: Place, _ b: ItemsBench, worker s: SessionSummary) throws -> CommandResult {
    let sbd = b.sbd
    let run: (String) throws -> Void = { id in
      try sbd.waitFor(id, "claude's pid") { $0.claudePid != nil }
      try sbd.appCall("send", ["session": .string(id), "text": "run items"])
    }
    switch place {
    case .workClaude, .escaped: try run(s.id)
    case .workShell:
      let terminals = try sbd.client.terminals(s.id)
      // A tick installs a snapshot that holds the shell pane's pid.
      try sbd.advanceClock(1)
      try sbd.typeInShell(terminals, "sh \"$SB_HOME/items.sh\"")
    case .manager:
      let manager = try sbd.appCall("manager", [:])
      try run(try #require(manager["id"]?.string, "\(manager.text)"))
    case .projectChat:
      let group = try sbd.appAddGroup("Flags")
      let chat = try sbd.appCall("chat", ["group": .string(group.id)])
      try run(try #require(chat["id"]?.string, "\(chat.text)"))
    case .scriptRun:
      let home = shellQuote(sbd.home.path)
      let made = try sbd.appCall(
        "schedule",
        [
          "session": .string(s.id), "every": "1h", "prompt": .string("SB_HOME=\(home) sh \(home)/items.sh"),
          "runner": "script", "by": "you",
        ])
      try sbd.sb("schedule", "run", try #require(made["schedule"]?["id"]?.string, "\(made.text)"))
    }
    return try sbd.scriptResult("items", timeout: 60)
  }

  /// Sends the requests as raw JSON on sbd's socket, so no `sb` can refuse them or add a session's fields.
  @Test(arguments: Place.allCases)
  func aProcessOfASessionIsRefused(_ place: Place) throws {
    let b = try ItemsBench(besideApp: true)
    let s = try worker(b)
    let requests = Self.writes(s.id)
    let sends = requests.map {
      "printf '%s\\n' \(shellQuote(Instance.requestLine($0.op, $0.args))) | /usr/bin/nc -U \(shellQuote(b.sbd.home.socket))"
    }.joined(separator: "; ")
    // The subshell exits at once, so launchd adopts the backgrounded commands before they connect. The script waits
    // for them, because a loaded Mac can take seconds to answer.
    let command =
      place == .escaped
      ? "{ ( sleep 1; { { \(sends); } >\"$SB_HOME/escaped.out\" 2>&1; touch \"$SB_HOME/escaped.done\"; } & ); "
        + "for i in $(seq 300); do [ -e \"$SB_HOME/escaped.done\" ] && break; sleep 0.1; done; "
        + "cat \"$SB_HOME/escaped.out\"; }"
      : "{ \(sends); }"
    try b.sbd.writeScript("items", command)
    let before = try b.traces()

    let r = try runItems(from: place, b, worker: s)

    let answers = r.stdout.split(separator: "\n").map { JSON.parse(String($0)) }
    #expect(answers.count == requests.count, "\(text(r))")
    for (request, answer) in zip(requests, answers) {
      #expect(answer?["ok"] == false, "\(request.op): \(text(r))")
      #expect(answer?["error"]?.string?.contains(Instance.appOnlyRefusal) == true, "\(request.op): \(text(r))")
    }
    let after = try b.traces()
    #expect(after.items.isEmpty)
    #expect(after.branches == before.branches)
    #expect(after.worktrees == before.worktrees)
    #expect(after.folders == before.folders)
    try expectTheAppPasses(b, s.id)
  }

  /// `sb` without the variables that mark a session's command sends the request as a terminal's `sb` does.
  @Test func aSessionsSbWithItsVariablesUnsetIsRefused() throws {
    let b = try ItemsBench(besideApp: true)
    let s = try worker(b)
    try b.sbd.writeScript(
      "items",
      "env -u CLAUDECODE -u SB_SESSION_ID \(shellQuote("\(Instance.bin)/sb")) items start fixture SEC-12 --json")

    let r = try b.expectNoTrace { try runItems(from: .workClaude, b, worker: s) }

    #expect(r.status != 0, "\(text(r))")
    #expect(r.stderr.contains(Instance.appOnlyRefusal), "\(text(r))")
  }
}
