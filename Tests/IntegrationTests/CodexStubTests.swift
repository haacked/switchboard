import Foundation
import SwitchboardCore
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

  // MARK: The sandbox

  /// The model's shell reaches sbd.sock only with the socket-only permission profile.
  @Test(arguments: [true, false]) func theModelsShellReachesSbdOnlyWithTheSocketProfile(_ profile: Bool) throws {
    let c = try StubPane()
    try #"nc -U -w1 "$SB_HOME/sbd.sock" </dev/null && echo connected || echo blocked"#
      .write(toFile: "\(c.base)/probe.sh", atomically: true, encoding: .utf8)
    let listener = try c.listen()
    defer { listener.stop() }
    try c.start(flags: profile ? c.socketProfile : [])

    try c.paste("run probe")
    let post = try c.waitForHook("PostToolUse")

    #expect(post.payload["tool_response"]?.string == (profile ? "connected\n" : "blocked\n"))
  }
}

/// The codex stub in a private tmux server, run the way sbd runs codex, with the CodexPane hooks and a CODEX_HOME
/// of its own. Each hook runs hook.sh, which appends its payload to hooks.jsonl. A PermissionRequest hook waits for
/// `answer(_:)`. The folder is short, because a Unix socket path can't pass 104 bytes.
final class StubPane {
  let base: String
  let home: String
  let repo: String
  private let host: TerminalHost
  private var hooksFile: String { "\(base)/hooks.jsonl" }

  init() throws {
    Blocking.requireSlot()
    var template = Array("/tmp/sbcs.XXXXXX".utf8CString)
    guard let made = mkdtemp(&template), let real = realPath(String(cString: made)) else {
      throw TestError(description: "mkdtemp failed")
    }
    base = real
    home = "\(base)/home"
    repo = "\(base)/repo"
    try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    try CodexScratch.makeRepo(repo)
    host = try TerminalHost(home: Home(path: base), config: Config(), machine: LocalMachine())
    try """
    #!/bin/sh
    dir=$(dirname "$0")
    payload=$(cat)
    printf '%s\\n' "$payload" >>"$dir/hooks.jsonl"
    if [ "$1" = PermissionRequest ]; then
      while [ -d "$dir" ] && [ ! -f "$dir/answer.json" ]; do sleep 0.1; done
      cat "$dir/answer.json" 2>/dev/null
      rm -f "$dir/answer.json"
    fi
    exit 0

    """.write(toFile: "\(base)/hook.sh", atomically: true, encoding: .utf8)
    chmod("\(base)/hook.sh", 0o755)
  }

  deinit {
    host.kill("codex")
    try? FileManager.default.removeItem(atPath: base)
  }

  var hooks: [CodexHook] { CodexHook.switchboard(command: { "\(self.base)/hook.sh \($0)" }, permissionTimeout: 600) }

  /// The socket-only permission profile, which lets the model's shell reach only $SB_HOME/sbd.sock.
  var socketProfile: [String] {
    [
      "-c", "features.network_proxy=true", "-c", #"default_permissions="sb""#, "-c",
      #"permissions={sb={extends=":workspace",network={enabled=true,unix_sockets={"\#(base)/sbd.sock"="allow"}}}}"#,
    ]
  }

  /// Starts the stub in the repo, or in `cwd`, as a new thread or a resume of `thread`.
  func start(
    flags: [String] = [], hookFlags: [String]? = nil, resume thread: String? = nil, trustRepo: Bool = true,
    cwd: String? = nil, waitForPrompt: Bool = true, keepPaneAfterExit: Bool = false
  ) throws {
    var args = [Instance.codexStub] + (thread.map { ["resume", $0] } ?? []) + ["--no-daemon"]
    args += hookFlags ?? CodexFlags.hooks(hooks)
    args += (trustRepo ? CodexFlags.trustProject(repo) : []) + flags
    let command = args.map(shellQuote).joined(separator: " ")
    // tmux closes a pane whose program exits, so a test that reads codex's last words keeps the shell.
    try (keepPaneAfterExit ? "\(command)\nsleep 600\n" : "exec \(command)\n")
      .write(toFile: "\(base)/launch.sh", atomically: true, encoding: .utf8)
    try host.create(
      "codex", cwd: cwd ?? repo, env: ["CODEX_HOME": home, "SB_SESSION_ID": "codex-test", "SB_HOME": base],
      command: "sh \(base)/launch.sh")
    guard waitForPrompt else { return }
    do {
      try waitFor("codex to draw its prompt", timeout: 15) { try screen().contains("for shortcuts") }
    } catch let error as TestError {
      throw TestError(description: "\(error.description). Screen:\n\((try? screen()) ?? "")")
    }
  }

  func screen() throws -> String { try host.screen("codex") }

  func title() throws -> String { try format("#{pane_title}") }

  func pid() throws -> pid_t? { pid_t(try format("#{pane_pid}")) }

  private func format(_ format: String) throws -> String {
    try host.run(["display-message", "-p", "-t", "=codex:", format]).trimmingCharacters(in: .newlines)
  }

  func press(_ key: String) throws { try host.press("codex", [key]) }

  func paste(_ text: String) throws { try host.paste("codex", text) }

  /// Sends SIGTERM to the stub and returns how long it took to exit.
  @discardableResult
  func stop() throws -> Duration {
    let pid = try #require(try pid())
    let start = ContinuousClock.now
    kill(pid, SIGTERM)
    try waitFor("codex to exit", timeout: 10) { kill(pid, 0) != 0 }
    return ContinuousClock.now - start
  }

  /// Every rollout under the CODEX_HOME.
  func rollouts() -> [String] {
    let paths = FileManager.default.enumerator(atPath: "\(home)/sessions")?.compactMap { $0 as? String } ?? []
    return paths.filter { $0.hasSuffix(".jsonl") }.map { "\(home)/sessions/\($0)" }
  }

  /// A Unix socket at $SB_HOME/sbd.sock that accepts one client.
  func listen() throws -> CodexPane.Listener {
    let listener = CodexPane.Listener(path: "\(base)/sbd.sock", process: Process(), output: "\(base)/received")
    FileManager.default.createFile(atPath: listener.output, contents: nil)
    listener.process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
    listener.process.arguments = ["-lU", listener.path]
    listener.process.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: listener.output))
    try listener.process.run()
    try waitFor("nc to listen", timeout: 5) { FileManager.default.fileExists(atPath: listener.path) }
    return listener
  }

  func payloads() -> [JSON] {
    let text = (try? String(contentsOfFile: hooksFile, encoding: .utf8)) ?? ""
    return text.split(separator: "\n").dropLast(text.hasSuffix("\n") ? 0 : 1).compactMap { JSON.parse(String($0)) }
  }

  @discardableResult
  func waitForHook(_ event: String, after: Int = 0, timeout: Double = 15) throws -> (index: Int, payload: JSON) {
    var found: (Int, JSON)?
    do {
      try waitFor("\(event) after payload \(after)", timeout: timeout) {
        found = payloads().enumerated().dropFirst(after).first { $0.element["hook_event_name"]?.string == event }
          .map { ($0.offset, $0.element) }
        return found != nil
      }
    } catch let error as TestError {
      let events = payloads().compactMap { $0["hook_event_name"]?.string }.joined(separator: ", ")
      throw TestError(description: "\(error.description)\nhooks: \(events)\nscreen:\n\((try? screen()) ?? "")")
    }
    return found!
  }

  /// Answers the held PermissionRequest with the decision. nil answers with no output.
  func answer(_ decision: JSON?) throws {
    let text = decision.map { decision -> String in
      let output: JSON = ["hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": decision]]
      return output.text
    }
    try (text ?? "").write(toFile: "\(base)/answer.json", atomically: true, encoding: .utf8)
  }

  func waitFor(_ what: String, timeout: Double, _ condition: () throws -> Bool) throws {
    let deadline = Date().addingTimeInterval(timeout * Instance.timeoutScale)
    while Date() < deadline {
      if try condition() { return }
      usleep(50_000)
    }
    throw TestError(description: "timed out waiting for \(what)")
  }
}
