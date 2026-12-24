import Foundation
import SwitchboardCore
import Testing

/// A prompt or a turn that sbd did not see, because it was down when claude sent the hook. sbd must not stop that turn
/// or remove the worktree under it.
@Suite(.blocking(timeLimit: .seconds(180))) struct DoneWorktreeUnseenTurnTests {
  /// Longer than any test runs, so only a move of the clock ends it.
  private let delay = 600
  private let pastDelay: Int64 = 700_000

  private struct Marked {
    let sbd: Instance
    let repo: String
    let s: SessionSummary
    let claude: Int
  }

  /// A session whose first turn ended, so that claude has a transcript. With `done`, it is marked Done and waits for
  /// the delay.
  private func session(done: Bool = true) throws -> Marked {
    let sbd = try Instance.removingDoneWorktrees(delay: delay)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.pushedSession(repo)
    _ = try turn(sbd, s.id, "first")
    try sbd.waitFor("the turn to end") { try !sbd.events(s.id, kind: "Stop").isEmpty }
    if done {
      try sbd.sb("done", s.id)
      try sbd.waitForDoneWorktree(s.id, "waiting")
    }
    return Marked(sbd: sbd, repo: repo, s: s, claude: try sbd.waitForClaudePid(s.id))
  }

  /// Kills sbd, types the line into the Claude pane, waits until the stub shows `status`, runs `change`, and starts
  /// sbd again.
  private func typeWhileDown(
    _ m: Marked, _ line: String, until status: String, change: () throws -> Void = {}
  ) throws {
    let terminals = try m.sbd.client.terminals(m.s.id)
    let before = try transcript(m).split(separator: "\n").count
    m.sbd.killSbd()
    try m.sbd.typeLine(terminals, pane: terminals.claude, line)
    try m.sbd.waitFor("claude to be \(status)") {
      let lines = try transcript(m).split(separator: "\n").count
      return try lines > before && agentStatus(m) == status
    }
    // The call runs its sleep once claude has tried to send the hook, which sbd must not get after its start.
    if status == "busy" { _ = try toolCall(m) }
    try change()
    try m.sbd.startSbd()
  }

  /// The sleep that the running tool call of claude waits for. The call ends with it.
  private func toolCall(_ m: Marked) throws -> pid_t {
    try m.sbd.waitFor(
      "the tool call to run",
      fetch: {
        ProcessTable.readLocal().descendants(of: [m.claude]).map(pid_t.init).first { runsSleep($0) }
      }, until: { _ in true })
  }

  private func transcriptPath(_ m: Marked) throws -> String {
    let files = try FileManager.default.subpathsOfDirectory(atPath: m.sbd.home.path)
    let name = "\(m.s.claudeSessionId).jsonl"
    return "\(m.sbd.home.path)/\(try #require(files.first { $0.hasSuffix(name) }))"
  }

  private func transcript(_ m: Marked) throws -> String {
    try String(contentsOfFile: transcriptPath(m), encoding: .utf8)
  }

  /// The status that `claude agents` lists for the session's claude.
  private func agentStatus(_ m: Marked) throws -> String? {
    let folder = claudeConfigFolder(try transcriptPath(m))
    let row = try? String(contentsOfFile: "\(folder)/status/\(m.s.claudeSessionId)", encoding: .utf8)
    return row.flatMap(JSON.parse)?["status"]?.string
  }

  private func expectUntouched(_ m: Marked, sourceLocation: SourceLocation = #_sourceLocation) throws {
    #expect(Processes.exists(m.claude), "sbd ended claude", sourceLocation: sourceLocation)
    #expect(itemExists(at: "\(m.s.cwd)/\(workFile)"), sourceLocation: sourceLocation)
    #expect(try m.sbd.listsWorktree(m.repo, m.s), sourceLocation: sourceLocation)
  }

  @Test func aTurnThatStartedWhileSbdWasDownKeepsTheWorktree() throws {
    let m = try session()
    try typeWhileDown(m, "slow 300", until: "busy")

    try m.sbd.advanceClock(pastDelay)

    let reason = try m.sbd.waitForDoneWorktree(m.s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("a prompt or a message came"), Comment(rawValue: reason))
    #expect(!reason.contains("stopped"), Comment(rawValue: reason))
    try expectUntouched(m)
  }

  @Test func aTurnThatRanAndEndedWhileSbdWasDownKeepsTheWorktree() throws {
    let m = try session()
    try typeWhileDown(m, "one more thing", until: "idle")

    try m.sbd.advanceClock(pastDelay)

    let reason = try m.sbd.waitForDoneWorktree(m.s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("a prompt or a message came"), Comment(rawValue: reason))
    try expectUntouched(m)
  }

  /// No turn ran before, so sbd knows of no transcript.
  @Test func theFirstPromptOfASessionKeepsTheWorktree() throws {
    let sbd = try Instance.removingDoneWorktrees(delay: delay)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.client.call(
      "new", ["path": .string(repo), "branch": "haacked/feature"], as: SessionSummary.self)
    try sbd.commit(s.cwd, workFile)
    try sbd.push(s)
    let m = Marked(sbd: sbd, repo: repo, s: s, claude: try sbd.waitForClaudePid(s.id))
    try sbd.waitFor(s.id, "claude's prompt") { $0.live }
    try #require(try sbd.events(s.id, kind: "UserPromptSubmit").isEmpty)
    try sbd.sb("done", s.id)
    try sbd.waitForDoneWorktree(s.id, "waiting")
    let terminals = try sbd.client.terminals(s.id)
    sbd.killSbd()
    try sbd.typeLine(terminals, pane: terminals.claude, "one more thing")
    try sbd.waitFor("claude to make the transcript") {
      try FileManager.default.subpathsOfDirectory(atPath: sbd.home.path).contains {
        $0.hasSuffix("\(s.claudeSessionId).jsonl")
      }
    }
    try sbd.waitFor("claude's reply") { try transcript(m).contains("Done: one more thing") }
    try sbd.startSbd()

    try sbd.advanceClock(pastDelay)

    let reason = try sbd.waitForDoneWorktree(s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("a prompt or a message came"), Comment(rawValue: reason))
    try expectUntouched(m)
  }

  /// The prompt is older than the mark, so only claude's own status shows the turn.
  @Test func aMarkDuringAnUnseenTurnWaitsForTheTurn() throws {
    let m = try session(done: false)
    try typeWhileDown(m, "slow 300", until: "busy")
    let before = try m.sbd.get(m.s.id)
    try #require(before.state != .working)

    try m.sbd.sb("done", m.s.id)
    try m.sbd.advanceClock(pastDelay)

    let record = try m.sbd.waitForDoneWorktreeReason(m.s.id, "busy")
    #expect(record["state"]?.string == "waiting")
    try expectUntouched(m)
    kill(try toolCall(m), SIGTERM)
    try m.sbd.waitFor("the turn to end") { try agentStatus(m) == "idle" }
    try m.sbd.advanceClock(pastDelay)
    try m.sbd.waitForDoneWorktree(m.s.id, "removed")
  }

  /// Codex has no command that says whether a turn runs, so sbd waits until no hook came for 5 minutes.
  @Test func aTurnOfACodexSessionThatSbdDidNotSeeHoldsTheRemoval() throws {
    let config = doneWorktreesOn.merging(["removalDelaySeconds": 60, "idleStopSeconds": 100_000]) {
      $1
    }
    let sbd = try Instance.codexInstance(config: config)
    let repo = try sbd.repoWithOrigin()
    let s = try sbd.idleCodex(repo, ["--branch", "haacked/feature"])
    try sbd.commit(s.cwd, workFile)
    try sbd.push(s)
    let pid = try sbd.waitForClaudePid(s.id)
    let terminals = try sbd.client.terminals(s.id)
    sbd.killSbd()
    try sbd.typeLine(terminals, pane: terminals.claude, "slow 300")
    let command = try sbd.waitFor(
      "codex to run the command", timeout: 30,
      fetch: {
        try ProcessTable.readLocal().descendants(of: [pid]).first {
          try runCommand("/bin/ps", ["-o", "args=", "-p", "\($0)"]).stdout.hasPrefix("sleep 300")
        }
      }, until: { _ in true })
    try sbd.startSbd()
    try #require(try sbd.get(s.id).state != .working)

    try sbd.sb("done", s.id)
    try sbd.advanceClock(61_000)

    let record = try sbd.waitForDoneWorktreeReason(s.id, "runs a turn")
    #expect(record["state"]?.string == "waiting")
    #expect(Processes.exists(pid), "sbd ended codex")
    #expect(itemExists(at: "\(s.cwd)/\(workFile)"))
    kill(pid_t(command), SIGTERM)
    try sbd.waitFor(s.id, "the turn to end", timeout: 30) { $0.lastReply == "Slept 300 s." }
    try sbd.advanceClock(pastDelay)
    try sbd.waitForDoneWorktree(s.id, "removed")
  }

  /// claude can accept a prompt before it writes the line.
  @Test func aTurnWhosePromptIsNotInTheTranscriptYetHoldsTheRemoval() throws {
    let m = try session()
    let before = try transcript(m)
    try typeWhileDown(m, "slow 300", until: "busy") {
      try before.write(toFile: transcriptPath(m), atomically: false, encoding: .utf8)
    }

    try m.sbd.advanceClock(pastDelay)

    let record = try m.sbd.waitForDoneWorktreeReason(m.s.id, "busy")
    #expect(record["state"]?.string == "waiting")
    try expectUntouched(m)
  }

  /// `claude agents` then lists claude under another conversation, whose prompts sbd doesn't look for.
  @Test func anotherConversationInTheSameClaudeHoldsTheRemoval() throws {
    let m = try session()
    let next = UUID().uuidString.lowercased()
    try typeWhileDown(m, "one more thing", until: "idle") {
      let status = (claudeConfigFolder(try transcriptPath(m)) as NSString).appendingPathComponent("status")
      let row = try String(contentsOfFile: "\(status)/\(m.s.claudeSessionId)", encoding: .utf8)
      try row.replacingOccurrences(of: m.s.claudeSessionId, with: next).write(
        toFile: "\(status)/\(next)", atomically: true, encoding: .utf8)
      try FileManager.default.removeItem(atPath: "\(status)/\(m.s.claudeSessionId)")
      let lines = try transcript(m).split(separator: "\n")
      let kept = lines.prefix { !$0.contains("one more thing") }.joined(separator: "\n") + "\n"
      try kept.write(toFile: transcriptPath(m), atomically: false, encoding: .utf8)
    }

    try m.sbd.advanceClock(pastDelay)

    let record = try m.sbd.waitForDoneWorktreeReason(m.s.id, "another conversation")
    #expect(record["state"]?.string == "waiting")
    try expectUntouched(m)
  }

  /// The Claude config folder that holds the transcript at `path`.
  private func claudeConfigFolder(_ path: String) -> String {
    let project = (path as NSString).deletingLastPathComponent as NSString
    return (project.deletingLastPathComponent as NSString).deletingLastPathComponent
  }

  @Test(arguments: ["no permission", "a broken line", "gone"])
  func aTranscriptThatCannotBeReadKeepsTheWorktree(_ problem: String) throws {
    let m = try session()
    let path = try transcriptPath(m)
    switch problem {
    case "no permission": try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
    case "gone": try FileManager.default.moveItem(atPath: path, toPath: "\(m.sbd.home.path)/moved.jsonl")
    default:
      try (try transcript(m) + "{\"type\":\"user\",\"mess").write(toFile: path, atomically: false, encoding: .utf8)
    }

    try m.sbd.advanceClock(pastDelay)

    let reason = try m.sbd.waitForDoneWorktree(m.s.id, "kept")["reason"]?.string ?? ""
    #expect(reason.contains("transcript"), Comment(rawValue: reason))
    try expectUntouched(m)
  }

  @Test func aTurnThatRanWhenSbdStoppedHoldsTheRemoval() throws {
    let m = try session(done: false)
    try m.sbd.sb("send", m.s.id, "slow held")
    try m.sbd.waitFor("the tool call") { try !m.sbd.events(m.s.id, kind: "PreToolUse").isEmpty }
    try m.sbd.sb("done", m.s.id)
    m.sbd.killSbd()
    try m.sbd.startSbd()

    try m.sbd.advanceClock(pastDelay)

    let record = try m.sbd.waitForDoneWorktreeReason(m.s.id, "a turn runs")
    #expect(record["state"]?.string == "waiting")
    try expectUntouched(m)
    m.sbd.hold("report")
    try m.sbd.waitForDoneWorktree(m.s.id, "removed")
  }

  /// The user closes claude's pane in the terminal. That is no prompt, although claude writes it as a user line.
  @Test func anExitCommandDoesNotKeepTheWorktree() throws {
    let m = try session()
    let ms = Int64(Date().timeIntervalSince1970 * 1000) + 1_000
    let lines = [
      "<command-name>/exit</command-name>\n<command-message>exit</command-message>",
      "<local-command-stdout>Bye!</local-command-stdout>",
    ]
    let added = try lines.map { try JSONCoding.encode(transcriptLine("user", $0, at: ms)) }.joined(separator: "\n")
    try (try transcript(m) + added + "\n").write(toFile: transcriptPath(m), atomically: false, encoding: .utf8)

    try m.sbd.advanceClock(pastDelay)

    try m.sbd.waitForDoneWorktree(m.s.id, "removed")
  }
}
