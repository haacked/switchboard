import Foundation
import SwitchboardCore
import Testing

/// Old Risk 4: when codex runs none of sbd's hooks, sbd learns the thread id from a rollout under the account's
/// `sessions/<launch date>/`. It adopts one only when exactly one rollout was created after the launch, in the
/// session's folder, by the CLI TUI, holds a prompt that sbd sent the session, and is owned by no other session.
/// These tests turn off the stub's hooks. Most also turn off its own rollout, so the only candidates are the ones the
/// test writes.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexThreadScanTests {
  /// A Codex session in a new repo whose codex ran no hook and, with `ownRollout` false, wrote no rollout, after
  /// its first prompt reached the screen.
  func silentSession(_ sbd: Instance, ownRollout: Bool = false, name: String = "cx", repo: String? = nil) throws -> (
    session: SessionSummary, repo: String, launched: Date
  ) {
    sbd.setCodexStub("nohooks")
    if !ownRollout { sbd.setCodexStub("no-rollout") }
    let folder = try repo ?? sbd.makeRepo()
    let launched = Date()
    let s = try sbd.newCodex(folder, prompt: "hello", name: name)
    try sbd.waitFor("the reply on screen", timeout: 30) { try sbd.screen(s.id).contains("Done: hello") }
    return (s, folder, launched)
  }

  /// Runs ticks for `seconds` of the test clock and gives sbd a moment of real time to act on them.
  func tick(_ sbd: Instance, seconds: Int = 5) throws {
    for _ in 0..<(seconds * 5) { try sbd.advanceClock(200) }
    usleep(500_000)
  }

  func waitForThread(_ sbd: Instance, _ s: SessionSummary, _ thread: String) throws {
    try sbd.waitFor(s.id, "the thread \(thread)", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.claudeSessionId == thread
    }
  }

  // MARK: Adopted

  @Test func theOnlyRolloutThatCodexWroteIsAdopted() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd, ownRollout: true)

    try waitForThread(sbd, silent.session, try sbd.codexThread(in: silent.repo))
  }

  @Test func aSingleMatchingRolloutIsAdopted() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd)

    let rollout = HandRollout(cwd: real(silent.repo), started: Date())
    try rollout.write(in: sbd.codexHome)

    try waitForThread(sbd, silent.session, rollout.id)
  }

  /// A session whose codex exits before the hook wait ends still adopts the thread that its rollout shows, so the
  /// next message resumes that thread.
  @Test func aSessionThatExitsBeforeTheHookWaitAdoptsItsThread() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd, ownRollout: true)
    let thread = try sbd.codexThread(in: silent.repo)

    try sbd.stop(silent.session.id)

    try waitForThread(sbd, silent.session, thread)
    try sbd.sb("send", silent.session.id, "again")
    _ = try sbd.waitFor("the resume", timeout: 30, fetch: { sbd.codexLaunches().last }) {
      $0.prefix(2) == ["resume", thread]
    }
  }

  /// A session that stopped before the rollout started could not own it.
  @Test func aSessionThatStoppedBeforeTheRolloutStartedIsNoRival() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    let gone = try sbd.newCodex(repo, name: "gone")
    try sbd.stop(gone.id)

    let silent = try silentSession(sbd, ownRollout: true, repo: repo)

    try waitForThread(sbd, silent.session, try sbd.codexThread(in: repo))
  }

  /// A session that stopped after the rollout started could own it, so sbd adopts it for neither session.
  @Test func aSessionThatStoppedAfterTheRolloutStartedIsARival() throws {
    let sbd = try Instance.codexInstance()
    let one = try silentSession(sbd, name: "one")
    let two = try silentSession(sbd, name: "two", repo: one.repo)
    let started = Date()
    try sbd.stop(one.session.id)

    try HandRollout(cwd: real(one.repo), started: started).write(in: sbd.codexHome)

    try sbd.waitFor(two.session.id, "thread-ambiguous", timeout: 30) { _ in
      sbd.advanceClockQuietly()
      return (try? sbd.events(two.session.id).contains { $0.kind == "thread-ambiguous" }) ?? false
    }
    #expect(try sbd.get(two.session.id).claudeSessionId == "")
  }

  /// A thread that started after the session's codex exited is not its thread.
  @Test func aRolloutThatStartedAfterTheExitIsNotAdopted() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd)
    try HandRollout(cwd: real(silent.repo), started: Date().addingTimeInterval(5)).write(in: sbd.codexHome)

    try sbd.stop(silent.session.id)
    try tick(sbd, seconds: 20)

    #expect(try sbd.get(silent.session.id).claudeSessionId == "")
  }

  /// An adopted session takes the messages after its first prompt, each once its turn shows complete in the rollout.
  @Test func anAdoptedSessionTakesTheNextMessages() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd, ownRollout: true)
    try waitForThread(sbd, silent.session, try sbd.codexThread(in: silent.repo))
    try sbd.waitFor(silent.session.id, "the reply from the rollout", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Done: hello"
    }

    for text in ["again", "third"] {
      try sbd.sb("send", silent.session.id, text)
      try sbd.waitFor(silent.session.id, "the reply to \(text)", timeout: 30) { summary in
        sbd.advanceClockQuietly()
        return summary.lastReply == "Done: \(text)"
      }
      #expect(sbd.codexInputCount(text) == 1)
    }
  }

  /// A message sent while the turn before it runs waits in the queue, whose first paste gives up. The rollout's turn
  /// end pastes it.
  @Test func aMessageQueuedDuringATurnIsPastedOnceTheRolloutShowsTheTurnEnded() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd, ownRollout: true)
    let id = silent.session.id
    try waitForThread(sbd, silent.session, try sbd.codexThread(in: silent.repo))
    try sbd.waitFor(id, "the reply from the rollout", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Done: hello"
    }
    try sbd.sb("send", id, "slow 3")
    try sbd.waitFor("the slow prompt's paste", timeout: 30) { sbd.codexInputCount("slow 3") == 1 }

    try sbd.sb("send", id, "again")
    usleep(500_000)

    try sbd.waitFor(id, "the reply to again", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Done: again"
    }
    #expect(sbd.codexInputCount("again") == 1)
  }

  /// A resume of an adopted thread whose codex runs no hook and exits before the hook wait ends still records the
  /// reply that the rollout gained.
  @Test func aResumeThatExitsBeforeTheHookWaitRecordsItsReply() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd, ownRollout: true)
    let id = silent.session.id
    try waitForThread(sbd, silent.session, try sbd.codexThread(in: silent.repo))
    try sbd.waitFor(id, "the reply from the rollout", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Done: hello"
    }
    try sbd.stop(id)

    try sbd.sb("send", id, "again")
    try sbd.waitFor("the resumed reply on screen", timeout: 30) { try sbd.screen(id).contains("Done: again") }
    try sbd.stop(id)

    try sbd.waitFor(id, "the resumed reply", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Done: again"
    }
  }

  /// A resume after the adoption opens the adopted thread.
  @Test func aResumeOpensTheAdoptedThread() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd, ownRollout: true)
    let thread = try sbd.codexThread(in: silent.repo)
    try waitForThread(sbd, silent.session, thread)

    try sbd.stop(silent.session.id)
    try sbd.sb("send", silent.session.id, "again")

    _ = try sbd.waitFor("the resume", timeout: 30, fetch: { sbd.codexLaunches().last }) {
      $0.prefix(2) == ["resume", thread]
    }
  }

  // MARK: The tail

  /// The rollout of the thread in the Codex account.
  func rollout(of thread: String, in sbd: Instance) throws -> String {
    let root = "\(sbd.codexHome)/sessions"
    let paths = FileManager.default.enumerator(atPath: root)?.compactMap { $0 as? String } ?? []
    return "\(root)/\(try #require(paths.first { $0.hasSuffix("-\(thread).jsonl") }, "no rollout of \(thread)"))"
  }

  /// Appends one rollout line of `type` with `payload`, written at `time`.
  func append(_ type: String, _ payload: JSON, at time: Date, to path: String) throws {
    let utc = ISO8601DateFormatter()
    utc.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let line: JSON = [
      "timestamp": .string(utc.string(from: time)), "ordinal": 0, "type": .string(type), "payload": payload,
    ]
    let handle = try #require(FileHandle(forWritingAtPath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data((line.text + "\n").utf8))
  }

  /// A turn of a hookless codex writes rollout lines while it runs. sbd records their activity at most once a
  /// minute, not once per tick, and records a new reply at once.
  @Test func aRunningTurnRecordsNoEventPerTick() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd, ownRollout: true)
    let thread = try sbd.codexThread(in: silent.repo)
    try waitForThread(sbd, silent.session, thread)
    try sbd.waitFor(silent.session.id, "the reply from the rollout", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Done: hello"
    }
    let path = try rollout(of: thread, in: sbd)
    let mark = try sbd.lastEventId(silent.session.id)
    var time = Date(timeIntervalSince1970: Double(try sbd.now()) / 1000)

    for _ in 0..<20 {
      time += 1
      try append("response_item", ["type": "function_call_output", "output": "working"], at: time, to: path)
      try sbd.advanceClock(1000)
    }

    let recorded = try sbd.events(silent.session.id, after: mark).filter { $0.kind == "reconciled" }
    #expect(recorded.count <= 1, "\(recorded.map(\.t))")
    try append("event_msg", ["type": "task_complete", "last_agent_message": "Later"], at: time + 1, to: path)
    try sbd.waitFor(silent.session.id, "the new reply", timeout: 15) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Later"
    }
  }

  /// A Stop without text clears the last reply, and the rollout still ends at the reply that sbd read. sbd records
  /// no `reconciled` event for that reply again.
  @Test func aReplyThatSbdReadRecordsNoEventPerTick() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd, ownRollout: true)
    let id = silent.session.id
    let thread = try sbd.codexThread(in: silent.repo)
    try waitForThread(sbd, silent.session, thread)
    try sbd.waitFor(id, "the reply from the rollout", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Done: hello"
    }
    try sbd.postHook(id, "Stop")
    try sbd.waitFor(id, "the Stop without text", timeout: 15) { ($0.lastReply ?? "").isEmpty }
    let mark = try sbd.lastEventId(id)

    for _ in 0..<20 { try sbd.advanceClock(1000) }
    usleep(500_000)

    let recorded = try sbd.events(id, after: mark).filter { $0.kind == "reconciled" }
    #expect(recorded.isEmpty, "\(recorded.map(\.t))")
    #expect((try sbd.get(id).lastReply ?? "").isEmpty)
  }

  /// A read that fails after codex exits runs again at a later tick, so the reply that the rollout gained shows once
  /// the rollout can be read.
  @Test func aFailedReadAfterTheExitRunsAgain() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd, ownRollout: true)
    let id = silent.session.id
    let thread = try sbd.codexThread(in: silent.repo)
    try waitForThread(sbd, silent.session, thread)
    try sbd.waitFor(id, "the reply from the rollout", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Done: hello"
    }
    let path = try rollout(of: thread, in: sbd)
    let time = Date(timeIntervalSince1970: Double(try sbd.now()) / 1000) + 1
    try append("event_msg", ["type": "task_complete", "last_agent_message": "Later"], at: time, to: path)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }

    try sbd.stop(id)
    try tick(sbd)
    #expect(try sbd.get(id).lastReply == "Done: hello")
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)

    try sbd.waitFor(id, "the reply that the rollout gained", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Later"
    }
  }

  // MARK: Not adopted

  enum Decoy: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// A thread in another folder.
    case otherFolder
    /// A thread in the parent of the session's folder.
    case parentFolder
    /// A thread that started before the session's launch.
    case beforeLaunch
    /// A thread from `codex exec`.
    case execOriginator
    /// A thread whose source is not the CLI, as the Desktop app's.
    case otherSource
    /// The reviewer's subagent thread in the same folder.
    case guardian
    /// A thread of a codex that the user started in another terminal, in the same folder and account.
    case standaloneTerminal
    /// Such a thread whose prompt holds the prompt that sbd sent.
    case promptThatHoldsTheSentText
    var testDescription: String { rawValue }
  }

  func write(_ decoy: Decoy, for silent: (session: SessionSummary, repo: String, launched: Date), in sbd: Instance)
    throws
  {
    var rollout = HandRollout(cwd: real(silent.repo), started: Date())
    switch decoy {
    case .otherFolder: rollout.cwd = real(try sbd.makeRepo("other"))
    case .parentFolder: rollout.cwd = (real(silent.repo) as NSString).deletingLastPathComponent
    case .beforeLaunch: rollout.started = silent.launched.addingTimeInterval(-120)
    case .execOriginator: rollout.originator = "codex_exec"
    case .otherSource: rollout.source = "vscode"
    case .guardian:
      rollout.source = ["subagent": ["other": "guardian"]]
      rollout.parent = UUID().uuidString.lowercased()
    case .standaloneTerminal: rollout.prompt = "a turn in another terminal"
    case .promptThatHoldsTheSentText: rollout.prompt = "say hello again"
    }
    try rollout.write(in: sbd.codexHome)
  }

  @Test(arguments: Decoy.allCases) func aRolloutThatIsNotTheSessionsIsNotAdopted(_ decoy: Decoy) throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd)

    try write(decoy, for: silent, in: sbd)
    try tick(sbd, seconds: 20)

    #expect(try sbd.get(silent.session.id).claudeSessionId == "")
  }

  /// The guardian's rollout names the parent thread in session_id, so a scan that reads session_id instead of id
  /// adopts the parent's id from it. With the stub's own rollout as well, the session must adopt its own thread.
  @Test func theReviewersRolloutDoesNotMakeTheScanAmbiguous() throws {
    let sbd = try Instance.codexInstance(autoMode: true)
    sbd.setCodexStub("nohooks")
    let repo = try sbd.makeRepo()

    let s = try sbd.newCodex(repo, prompt: "perm touch made")
    try sbd.waitFor("the run on screen", timeout: 30) { try sbd.screen(s.id).contains("Ran touch made") }

    try waitForThread(sbd, s, try sbd.codexThread(in: repo))
  }

  /// Two candidates can't be told apart, so sbd adopts neither, records an event, and shows Needs you.
  @Test func twoCandidatesAreRefusedWithAnEventAndNeedsYou() throws {
    let sbd = try Instance.codexInstance()
    let silent = try silentSession(sbd)
    for _ in 0..<2 { try HandRollout(cwd: real(silent.repo), started: Date()).write(in: sbd.codexHome) }

    let after = try sbd.waitFor(silent.session.id, "Needs you for the ambiguous thread", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.state == .needsYou
        && ((try? sbd.events(silent.session.id).contains { $0.data.text.contains("Codex thread") }) ?? false)
    }

    #expect(after.claudeSessionId == "")
  }

  /// A rollout that started after two sessions in one folder launched could be either's, so sbd adopts it for
  /// neither and records `thread-ambiguous` on both.
  @Test func aRolloutThatTwoSessionsCouldOwnIsAdoptedByNeither() throws {
    let sbd = try Instance.codexInstance()
    let first = try silentSession(sbd, name: "one")
    let second = try silentSession(sbd, name: "two", repo: first.repo)
    let rollout = HandRollout(cwd: real(first.repo), started: Date())

    try rollout.write(in: sbd.codexHome)

    for s in [first.session, second.session] {
      try sbd.waitFor(s.id, "thread-ambiguous", timeout: 30) { _ in
        sbd.advanceClockQuietly()
        return (try? sbd.events(s.id).contains { $0.kind == "thread-ambiguous" }) ?? false
      }
    }
    for s in [first.session, second.session] {
      #expect(try sbd.get(s.id).claudeSessionId == "")
    }
  }
}
