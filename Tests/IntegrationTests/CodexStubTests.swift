import Foundation
import SwitchboardCore
import TestHomes
import Testing

@testable import SwitchboardService

/// Fixtures/codex-stub, run alone in a private tmux server the way sbd runs codex, against the payloads and rollout
/// lines that the real codex 0.172 recorded in Fixtures/codex (CodexTurnTests). These tests hold the stub to the real
/// codex, so the Codex session tests that use the stub test sbd against codex's behavior.
@Suite(.blocking(timeLimit: .seconds(120))) struct CodexStubTests {
  // MARK: Fixtures

  static func fixture(_ step: String) throws -> [JSON] {
    try Recording.read("\(Recording.codexFolder)/\(step).jsonl")
  }

  static func names(_ payloads: [JSON]) -> [String] { payloads.compactMap { $0["hook_event_name"]?.string } }

  /// The keys of each payload, which must match the recorded payload's keys.
  static func keys(_ payloads: [JSON]) -> [Set<String>] { payloads.map { Set($0.object?.keys.map { $0 } ?? []) } }

  /// Checks that the payloads have the recorded step's events, in order, with the same keys, and no placeholder.
  func expectStep(
    _ payloads: [JSON], _ step: String, sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let recorded = try Self.fixture(step)
    #expect(Self.names(payloads) == Self.names(recorded), sourceLocation: sourceLocation)
    #expect(Self.keys(payloads) == Self.keys(recorded), sourceLocation: sourceLocation)
    #expect(!payloads.contains { $0.text.contains("{{") }, "\(payloads)", sourceLocation: sourceLocation)
    #expect(payloads.allSatisfy { $0["permission_mode"]?.string == "default" }, sourceLocation: sourceLocation)
  }

  // MARK: Turns

  @Test func noHookRunsBeforeTheFirstPrompt() throws {
    let c = try StubPane()
    try c.start()

    usleep(1_000_000)

    #expect(c.payloads().isEmpty)
  }

  @Test func theFirstPromptPlaysTheRecordedStartupStep() throws {
    let c = try StubPane()
    try c.start()

    try c.paste("hello")
    try c.waitForHook("Stop")

    let hooks = c.payloads()
    try expectStep(hooks, "startup")
    #expect(hooks.first?["source"]?.string == "startup")
    #expect(hooks[1]["prompt"]?.string == "hello")
    #expect(hooks.last?["last_assistant_message"]?.string == "Done: hello")
  }

  @Test func everyPayloadOfAThreadNamesItsIdAndItsRollout() throws {
    let c = try StubPane()
    try c.start()

    try c.paste("hello")
    try c.waitForHook("Stop")

    let hooks = c.payloads()
    let id = try #require(hooks.first?["session_id"]?.string)
    let rollout = try #require(hooks.first?["transcript_path"]?.string)
    #expect(hooks.allSatisfy { $0["session_id"]?.string == id && $0["transcript_path"]?.string == rollout })
    #expect(rollout.hasPrefix("\(c.home)/sessions/"))
    #expect(rollout.hasSuffix("-\(id).jsonl"))
    #expect(hooks.allSatisfy { $0["cwd"]?.string == c.repo })
  }

  @Test func aShellCommandPlaysTheRecordedToolStepWithTheThreadIdInItsShell() throws {
    let c = try StubPane()
    try #"echo "$CODEX_THREAD_ID $SB_SESSION_ID"; env | grep -c "^CLAUDE" || true"#
      .write(toFile: "\(c.base)/probe.sh", atomically: true, encoding: .utf8)
    try c.start()

    try c.paste("run probe")
    try c.waitForHook("Stop")

    let hooks = c.payloads()
    try expectStep(hooks, "tool")
    let id = try #require(hooks.first?["session_id"]?.string)
    let post = try #require(hooks.first { $0["hook_event_name"] == "PostToolUse" })
    #expect(post["tool_response"]?.string == "\(id) codex-test\n0\n")
  }

  @Test func aPermissionRequestPlaysTheRecordedDenyThenAllowSteps() throws {
    let c = try StubPane()
    try c.start()

    try c.paste("perm touch made-a")
    let denied = try c.waitForHook("PermissionRequest")
    usleep(500_000)
    let heldTitle = try c.title()
    try c.answer(["behavior": "deny", "message": "use the repo folder"])
    let deniedStop = try c.waitForHook("Stop", after: denied.index)
    try c.paste("perm touch made-b")
    let allowed = try c.waitForHook("PermissionRequest", after: deniedStop.index)
    try c.answer(["behavior": "allow"])
    try c.waitForHook("Stop", after: allowed.index)

    try expectStep(c.payloads(), "permission")
    #expect(!heldTitle.contains("Action Required"), "\(heldTitle)")
    #expect(deniedStop.payload["last_assistant_message"]?.string == "Denied: use the repo folder")
    #expect(!FileManager.default.fileExists(atPath: "\(c.repo)/made-a"))
    #expect(FileManager.default.fileExists(atPath: "\(c.repo)/made-b"))
  }

  /// Empty hook output hands the request to codex's own dialog, which shows Action Required in the title.
  @Test func emptyHookOutputShowsCodexsOwnDialog() throws {
    let c = try StubPane()
    try c.start()
    try c.paste("perm touch made")
    let request = try c.waitForHook("PermissionRequest")

    try c.answer(nil)

    try c.waitFor("codex's own dialog", timeout: 10) { try c.title().contains("] Action Required") }
    try c.press("y")
    try c.waitForHook("PostToolUse", after: request.index)
    try c.waitFor("the idle title", timeout: 10) { try !c.title().contains("Action Required") }
  }

  /// A decision with a key besides behavior and message fails the hook, so codex asks in its own dialog.
  @Test(
    arguments: [
      ["behavior": "allow", "updatedPermissions": [["type": "setMode", "mode": "acceptEdits"]]],
      ["behavior": "allow", "updatedInput": ["command": "touch other"]], ["behavior": "deny", "interrupt": true],
    ] as [JSON])
  func aDecisionWithAnUnsupportedFieldFailsTheHook(_ decision: JSON) throws {
    let c = try StubPane()
    try c.start()
    try c.paste("perm touch made")
    try c.waitForHook("PermissionRequest")

    try c.answer(decision)

    try c.waitFor("codex's own dialog", timeout: 10) { try c.title().contains("] Action Required") }
    #expect(!c.payloads().contains { $0["hook_event_name"] == "PostToolUse" })
  }

  @Test func approveForMeHandsAnEmptyAnswerToTheReviewer() throws {
    let c = try StubPane()
    try c.start(flags: ["--approve-for-me"])

    try c.paste("perm touch made")
    try c.waitForHook("PermissionRequest")
    try c.answer(nil)
    try c.waitForHook("Stop")

    try expectStep(c.payloads(), "approve-for-me")
    #expect(FileManager.default.fileExists(atPath: "\(c.repo)/made"))
    #expect(try !c.title().contains("Action Required"))
  }

  /// A reviewer denial fires no hook besides the turn's Stop and never shows Action Required.
  @Test func theReviewerDeniesARiskyCommandWithNoHookAndNoActionRequired() throws {
    let c = try StubPane()
    try c.start(flags: ["--approve-for-me"])

    try c.paste("perm touch risky")
    let request = try c.waitForHook("PermissionRequest")
    try c.answer(nil)
    let stop = try c.waitForHook("Stop", after: request.index)

    #expect(Self.names(Array(c.payloads()[request.index...])) == ["PermissionRequest", "Stop"])
    #expect(stop.payload["last_assistant_message"]?.string == "The reviewer refused touch risky.")
    #expect(try c.screen().contains("✗ Request denied for codex to run touch risky"))
    #expect(!FileManager.default.fileExists(atPath: "\(c.repo)/risky"))
  }

  /// The reviewer is a subagent thread in the same folder. Its rollout names the parent in session_id and
  /// parent_thread_id, as codex 0.172 writes it.
  @Test func theReviewerWritesAGuardianRolloutInTheSameFolder() throws {
    let c = try StubPane()
    try c.start(flags: ["--approve-for-me"])
    try c.paste("perm touch made")
    try c.waitForHook("PermissionRequest")
    try c.answer(nil)
    let stop = try c.waitForHook("Stop")
    let thread = try #require(stop.payload["session_id"]?.string)

    let metas = try c.rollouts().compactMap { try Recording.read($0).first?["payload"] }

    let guardian = try #require(metas.first { $0["id"]?.string != thread })
    #expect(guardian["parent_thread_id"]?.string == thread)
    #expect(guardian["session_id"]?.string == thread)
    #expect(guardian["source"] == ["subagent": ["other": "guardian"]])
    #expect(guardian["cwd"]?.string == c.repo)
    #expect(guardian["originator"]?.string == "codex-tui")
  }

  @Test func anInterruptPlaysTheRecordedStepWithNoStop() throws {
    let c = try StubPane()
    try c.start()

    try c.paste("interrupt now")
    try c.waitForHook("Interrupt")
    usleep(1_000_000)

    try expectStep(c.payloads(), "interrupt")
  }

  @Test func escapeInterruptsASlowCommand() throws {
    let c = try StubPane()
    try c.start()
    try c.paste("slow 30")
    let pre = try c.waitForHook("PreToolUse")

    try c.press("Escape")

    try c.waitForHook("Interrupt", after: pre.index, timeout: 10)
    usleep(1_000_000)
    #expect(!c.payloads().contains { $0["hook_event_name"] == "Stop" })
  }

  @Test func resumePlaysTheRecordedResumeStepAtTheFirstPrompt() throws {
    let c = try StubPane()
    try c.start()
    try c.paste("hello")
    let first = try c.waitForHook("Stop")
    let thread = try #require(first.payload["session_id"]?.string)
    try c.stop()

    try c.start(resume: thread)
    usleep(1_000_000)
    let before = c.payloads().count
    try c.paste("again")
    try c.waitForHook("Stop", after: before)

    let resumed = Array(c.payloads()[before...])
    try expectStep(resumed, "resume")
    #expect(resumed.allSatisfy { $0["session_id"]?.string == thread })
    #expect(resumed.first?["source"]?.string == "resume")
  }

  @Test func resumeOfAThreadWithNoRolloutFails() throws {
    let c = try StubPane()

    try c.start(resume: "01a23323-0000-7000-8000-000000000000", waitForPrompt: false, keepPaneAfterExit: true)

    try c.waitFor("codex's error", timeout: 10) { try c.screen().contains("no rollout found") }
  }

  @Test func sigtermEndsCodexAtOnceWithNoHook() throws {
    let c = try StubPane()
    try c.start()
    try c.paste("hello")
    let stop = try c.waitForHook("Stop")

    let took = try c.stop()

    #expect(took < .seconds(2))
    #expect(c.payloads().count == stop.index + 1)
  }

  // MARK: Rollouts

  /// The rollout starts with the thread's session_meta, then has the recorded turn's lines with this turn's text.
  @Test func theRolloutHoldsTheMetaAndTheRecordedTurnLines() throws {
    let c = try StubPane()
    try c.start()
    try c.paste("hello")
    let stop = try c.waitForHook("Stop")
    let path = try #require(stop.payload["transcript_path"]?.string)

    let lines = try Recording.read(path)

    let meta = try #require(lines.first)
    #expect(meta["type"]?.string == "session_meta")
    #expect(meta["payload"]?["id"] == stop.payload["session_id"])
    #expect(meta["payload"]?["cwd"]?.string == c.repo)
    #expect(meta["payload"]?["originator"]?.string == "codex-tui")
    #expect(meta["payload"]?["source"]?.string == "cli")
    let turn = Array(lines.dropFirst())
    let recorded = try Self.fixture("rollout-turn")
    #expect(turn.map(Self.shape) == recorded.map(Self.shape))
    #expect(turn.last?["payload"]?["last_agent_message"]?.string == "Done: hello")
    #expect(!turn.contains { $0.text.contains("{{") })
  }

  /// A line's type, its payload's type, and its role or item type.
  static func shape(_ line: JSON) -> [String] {
    let payload = line["payload"]
    return [
      line["type"]?.string, payload?["type"]?.string, payload?["role"]?.string, payload?["item"]?["type"]?.string,
    ].map { $0 ?? "" }
  }

  // MARK: Hook trust

  @Test func hooksWithoutTrustNeverRun() throws {
    let c = try StubPane()
    try c.start(hookFlags: CodexFlags.hooks(c.hooks, trusted: false))

    try c.paste("hello")
    try c.waitFor("the reply", timeout: 10) { try c.screen().contains("Done: hello") }

    #expect(c.payloads().isEmpty)
    #expect(try c.screen().contains("need review"))
  }

  /// A trust entry whose hash is not the hook's own leaves that hook untrusted and the others trusted.
  @Test func aHookWhoseTrustedHashDiffersNeverRuns() throws {
    let c = try StubPane()
    let start = try #require(c.hooks.first { $0.event == "SessionStart" })
    let flags = CodexFlags.hooks(c.hooks).map { $0.replacingOccurrences(of: start.trustedHash, with: "sha256:00") }

    try c.start(hookFlags: flags)
    try c.paste("hello")
    try c.waitForHook("Stop")

    #expect(Self.names(c.payloads()) == ["UserPromptSubmit", "Stop"])
  }

  @Test func theNohooksFileRunsNoHookAndStillWritesTheRollout() throws {
    let c = try StubPane()
    FileManager.default.createFile(atPath: "\(c.home)/stub-nohooks", contents: nil)
    try c.start()

    try c.paste("hello")
    try c.waitFor("the reply", timeout: 10) { try c.screen().contains("Done: hello") }

    #expect(c.payloads().isEmpty)
    #expect(c.rollouts().count == 1)
  }

  // MARK: Project trust

  @Test func anUntrustedProjectAsksForTrustBeforeTheThread() throws {
    let c = try StubPane()

    try c.start(trustRepo: false, waitForPrompt: false)

    try c.waitFor("the trust question", timeout: 10) {
      try c.screen().contains("Do you trust the contents of this directory?")
    }
  }

  /// codex keys a linked worktree's trust by its main checkout.
  @Test func aLinkedWorktreeIsTrustedByItsMainCheckout() throws {
    let c = try StubPane()
    let tree = "\(c.base)/tree"
    let git = try runCommand(
      "/usr/bin/git",
      [
        "-C", c.repo, "-c", "user.name=sb", "-c", "user.email=sb@example.com", "commit", "-q", "--allow-empty", "-m",
        "first",
      ])
    try #require(git.status == 0, "\(git.problem)")
    let add = try runCommand("/usr/bin/git", ["-C", c.repo, "worktree", "add", "-q", "-b", "kid", tree])
    try #require(add.status == 0, "\(add.problem)")

    try c.start(cwd: tree)

    #expect(try !c.screen().contains("Do you trust"))
  }
}
