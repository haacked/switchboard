import Foundation
import SwitchboardCore
import Testing

/// A Codex session through `sb new`, run by Fixtures/codex-stub.
@Suite(.blocking(timeLimit: .seconds(180))) struct CodexSessionTests {
  // MARK: The agent

  @Test func sbNewOnACodexAccountStartsACodexSession() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()

    let r = try sbd.run(["new", "--json", "--account", Instance.codexName, repo])

    try #require(r.status == 0, "\(r.stderr)")
    #expect(JSON.parse(r.stdout)?["agent"]?.string == "codex")
  }

  @Test func aClaudeSessionIsAClaudeAgent() throws {
    let sbd = try Instance.codexInstance()

    let s = try sbd.new()

    #expect(try sbd.summaryJSON(s.id)["agent"]?.string == "claude")
  }

  /// H2 (b): the agent is stored at creation and reaches every listing.
  @Test func lsAndGetShowTheAgentOfEachSession() throws {
    let sbd = try Instance.codexInstance()
    let claude = try sbd.new(name: "cl")
    let codex = try sbd.newCodex(try sbd.makeRepo())

    let listed = try #require(JSON.parse(try sbd.sb("ls", "--json"))?.array)

    let agents = Dictionary(listed.compactMap { s in s["id"]?.string.map { ($0, s["agent"]?.string ?? "") } }) { $1 }
    #expect(agents[claude.id] == "claude")
    #expect(agents[codex.id] == "codex")
    #expect(try sbd.summaryJSON(codex.id)["agent"]?.string == "codex")
  }

  @Test func theAgentSurvivesARestartOfSbd() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.newCodex(try sbd.makeRepo())

    sbd.stopSbd()
    try sbd.startSbd()

    #expect(try sbd.summaryJSON(s.id)["agent"]?.string == "codex")
  }

  /// The account's folder decides the agent only at creation. A folder that later lists as a Claude account
  /// refuses the launch with a message instead of running either agent there (Risk 3). The folder is named W,
  /// because sbd counts a folder named .codex* as Codex wherever it is listed.
  @Test func aCodexSessionWhoseFolderNowListsAsClaudeRefusesToLaunch() throws {
    let sbd = try Instance(accounts: ["A"], codexAccounts: ["W"], inheriting: .unset, config: ["autoMode": false])
    try sbd.sb("account", "use", "A")
    let folder = sbd.account("W")
    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "hello", account: "W")
    try sbd.waitFor(s.id, "the first reply", timeout: 30) { $0.lastReply == "Done: hello" }
    try sbd.stop(s.id)
    let launches = sbd.codexLaunches().count
    let claudeRuns = sbd.stubCalls().count
    let claudeDirs = (try sbd.config()["claudeConfigDirs"]?.array ?? []) + [.string(folder)]
    try sbd.set("codexHomes", to: [])
    try sbd.set("claudeConfigDirs", to: .array(claudeDirs))
    sbd.stopSbd()
    try sbd.startSbd()
    let seen = try sbd.events(s.id).map(\.id).max() ?? 0

    let r = try sbd.run(["send", s.id, "again"])

    let refusal = try sbd.waitFor(
      "the refusal", timeout: 15,
      fetch: { () -> String? in
        sbd.advanceClockQuietly()
        let text = r.stderr + (try sbd.events(s.id, after: seen).map(\.data.text).joined(separator: "\n"))
        return text.contains("Codex") ? text : nil
      }
    ) { _ in true }
    #expect(sbd.codexLaunches().count == launches, "\(refusal)")
    sbd.expectClaudeNeverRan(in: [folder], since: claudeRuns)
  }

  /// A folder that also holds a Claude login matches both agents, so sbd refuses it as account discovery does.
  @Test func aCodexSessionWhoseFolderGainedAClaudeLoginRefusesToLaunch() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.idleCodex(try sbd.makeRepo())
    try sbd.stop(s.id)
    let launches = sbd.codexLaunches().count
    let claudeRuns = sbd.stubCalls().count
    FileManager.default.createFile(atPath: "\(sbd.codexHome)/.claude.json", contents: Data("{}".utf8))
    let before = [sbd.codexHome: sbd.tree(sbd.codexHome)]
    let seen = try sbd.events(s.id).map(\.id).max() ?? 0

    let r = try sbd.run(["send", s.id, "again"])

    let refusal = try sbd.waitFor(
      "the refusal", timeout: 15,
      fetch: { () -> String? in
        sbd.advanceClockQuietly()
        let text = r.stderr + (try sbd.events(s.id, after: seen).map(\.data.text).joined(separator: "\n"))
        return text.contains("Claude login") ? text : nil
      }
    ) { _ in true }
    #expect(sbd.codexLaunches().count == launches, "\(refusal)")
    sbd.expectClaudeNeverRan(in: [sbd.codexHome], since: claudeRuns, before: before)
  }

  /// Codex compresses a cold rollout to `.jsonl.zst`. A resume still opens the saved thread, so its SessionStart
  /// doesn't replace the thread id.
  @Test func aResumeAfterCodexCompressedTheRolloutOpensTheSavedThread() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.idleCodex(try sbd.makeRepo())
    let thread = try sbd.get(s.id).claudeSessionId
    try sbd.stop(s.id)
    let root = "\(sbd.codexHome)/sessions"
    let rollout = try #require(
      FileManager.default.enumerator(atPath: root)?.compactMap { $0 as? String }.first {
        $0.hasSuffix("-\(thread).jsonl")
      })
    try FileManager.default.moveItem(atPath: "\(root)/\(rollout)", toPath: "\(root)/\(rollout).zst")

    try sbd.sb("send", s.id, "again")

    try sbd.waitFor(s.id, "the resumed turn", timeout: 30) { $0.lastReply == "Done: again" }
    #expect(Array(sbd.codexLaunches().last?.prefix(2) ?? []) == ["resume", thread], "\(sbd.codexLaunches())")
    #expect(try sbd.get(s.id).claudeSessionId == thread)
  }

  /// The rollout lists no commands, and Codex runs none of Claude's.
  @Test func aCodexSessionListsNoSlashCommands() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    try FileManager.default.createDirectory(atPath: "\(repo)/.claude/commands", withIntermediateDirectories: true)
    try "Cut a release.".write(toFile: "\(repo)/.claude/commands/release.md", atomically: true, encoding: .utf8)
    let s = try sbd.idleCodex(repo)

    let answer = try sbd.client.call("slash-commands", ["session": .string(s.id)])

    #expect(answer["commands"]?.array?.isEmpty == true, "\(answer.text)")
  }

  // MARK: sb get

  @Test func sbGetPrintsTheAgent() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.newCodex(try sbd.makeRepo())

    let text = try sbd.sb("get", s.id)

    #expect(text.contains("agent: codex"), "\(text)")
  }

  /// H10: a Codex session's `claudeSessionId` holds the thread id, and `sb get` names it as Codex's.
  @Test func sbGetPrintsTheCodexThreadId() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    let s = try sbd.idleCodex(repo)
    let thread = try sbd.codexThread(in: repo)

    let text = try sbd.sb("get", s.id)

    let line = try #require(text.split(separator: "\n").first { $0.contains(thread) }, "\(text)")
    #expect(line.localizedCaseInsensitiveContains("codex"), "\(line)")
  }

  /// A model can forge a hook's session_id, so `sb get` shows its control characters as escapes.
  @Test func sbGetEscapesAForgedCodexThreadId() throws {
    let sbd = try Instance.codexInstance()
    try expectForgedSessionIdEscaped(sbd, try sbd.newCodex(try sbd.makeRepo()))
  }

  @Test func sbGetEscapesAForgedClaudeSessionId() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.new()
    try sbd.waitFor(s.id, "SessionStart") { $0.live }
    try expectForgedSessionIdEscaped(sbd, s)
  }

  private func expectForgedSessionIdEscaped(_ sbd: Instance, _ s: SessionSummary) throws {
    let forged = "forged\u{1B}[2Kid"
    let payload: JSON = ["hook_event_name": "SessionStart", "session_id": .string(forged), "cwd": .string(s.cwd)]
    let answer = try sbd.sendLine(
      Instance.hookLine(session: .string(s.id), payload: payload, id: nil), to: sbd.home.socket)
    try #require(answer?["ok"] == true, "\(answer?.text ?? "no answer")")
    try sbd.waitFor(s.id, "the forged id", timeout: 10) { $0.claudeSessionId == forged }

    let text = try sbd.sb("get", s.id)

    #expect(!text.contains("\u{1B}"), "\(text)")
    #expect(text.contains("forged\\u{1b}[2Kid"), "\(text)")
  }

  // MARK: The thread id

  /// codex starts its thread at the first prompt, so a session with no prompt has no thread id.
  @Test func theThreadIdIsEmptyUntilSessionStart() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.newCodex(try sbd.makeRepo())
    try sbd.waitFor(s.id, "codex to run", timeout: 30) { $0.claudePid != nil }
    try sbd.waitFor("codex's prompt", timeout: 15) { try sbd.screen(s.id).contains("for shortcuts") }

    #expect(try sbd.get(s.id).claudeSessionId == "")
  }

  @Test func sessionStartRecordsTheThreadId() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()

    let s = try sbd.idleCodex(repo)

    #expect(s.claudeSessionId == (try sbd.codexThread(in: repo)))
  }

  // MARK: Refusals

  @Test func planModeIsRefusedForCodex() throws {
    let sbd = try Instance.codexInstance()

    let r = try sbd.run(["new", "--account", Instance.codexName, "--plan-mode", try sbd.makeRepo()])

    #expect(r.status != 0)
    #expect(r.stderr.contains("Codex") && r.stderr.localizedCaseInsensitiveContains("plan mode"), "\(r.stderr)")
    #expect(sbd.codexLaunches().isEmpty)
  }

  @Test func anImageIsRefusedForACodexSession() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.idleCodex(try sbd.makeRepo())
    let image = "\(sbd.home.path)/shot.png"
    try AttachmentTests.png.write(to: URL(fileURLWithPath: image))

    let r = try sbd.run(["send", s.id, "--image", image, "look"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("Codex") && r.stderr.localizedCaseInsensitiveContains("image"), "\(r.stderr)")
    #expect(try sbd.get(s.id).lastReply == "Done: hello")
  }

  /// Stage 7: a Codex session names a group that has no account, or takes its parent's, and runs on its own
  /// account there.
  @Test func aCodexSessionJoinsAGroupWithNoAccount() throws {
    let sbd = try Instance.codexInstance()
    let g = try decode(GroupSummary.self, sbd.sb("group", "add", "--json", "Flags"))

    let r = try sbd.run(["new", "--json", "--account", Instance.codexName, "--group", "Flags", try sbd.makeRepo()])

    try #require(r.status == 0, "\(r.stderr)")
    let s = try decode(r.stdout)
    #expect(s.group == g.id)
    #expect(s.agent == .codex)
    #expect(s.account.map(real) == real(sbd.codexHome))
  }

  @Test func aCodexChildJoinsItsParentsGroup() throws {
    let sbd = try Instance.codexInstance()
    let parent = try sbd.new(name: "lead")
    let g = try decode(GroupSummary.self, sbd.sb("group", "add", "--json", "Flags", parent.id))

    let s = try sbd.client.call(
      "new",
      ["path": .string(try sbd.makeRepo()), "account": .string(Instance.codexName), "parent": .string(parent.id)],
      as: SessionSummary.self)

    #expect(s.group == g.id)
    #expect(s.parent == parent.id)
    #expect(s.agent == .codex)
  }

  /// sb already refuses --account with --host, because a remote session runs under the host's own Claude login.
  @Test func aRemoteHostIsRefusedForCodex() throws {
    let sbd = try Instance.codexInstance(config: Instance.hostsConfig(["mini": Instance.sshHost("mini.invalid")]))

    let r = try sbd.run(["new", "--account", Instance.codexName, "--host", "mini", "/tmp"])

    #expect(r.status != 0)
    #expect(!r.stderr.isEmpty)
    #expect(sbd.codexLaunches().isEmpty)
    #expect(try sbd.client.sessions().isEmpty)
  }

  enum Move: String, CaseIterable, Sendable, CustomTestStringConvertible {
    /// A Codex session to the Claude account B.
    case codexToClaude
    /// A Claude session to the Codex account.
    case claudeToCodex
    /// A Codex session to a second Codex account.
    case codexToCodex
    var testDescription: String { rawValue }
  }

  /// A move changes the account's folder in place, which a Codex thread can't follow. Every move that involves a
  /// Codex session or account is blocked with a reason that names Codex.
  @Test(arguments: Move.allCases) func anAccountMoveThatInvolvesCodexIsBlocked(_ move: Move) throws {
    let sbd = try Instance(
      accounts: ["A", "B"], codexAccounts: [".codex-work", ".codex-other"], inheriting: .unset,
      config: ["autoMode": false])
    try sbd.sb("account", "use", "A")
    let repo = try sbd.makeRepo()
    let s = move == .claudeToCodex ? try sbd.new(name: "cl") : try sbd.idleCodex(repo)
    let target =
      switch move {
      case .codexToClaude: "B"
      case .claudeToCodex: Instance.codexName
      case .codexToCodex: "codex-other"
      }
    let before = try sbd.summaryJSON(s.id)["account"]

    let r = try sbd.run(["account", "move", "--json", target, "--session", s.id])

    let blocked = JSON.parse(r.stdout)?["blocked"]?.array ?? []
    let reason = blocked.first { $0["session"]?.string == s.id }?["reason"]?.string ?? r.stderr
    #expect(reason.contains("Codex"), "\(r.stdout) \(r.stderr)")
    #expect(try sbd.summaryJSON(s.id)["account"] == before)
  }

  /// Codex has no rule for always-allow and no Claude auto mode to switch to.
  @Test(arguments: ["--always", "--auto"]) func anAllowFlagThatCodexLacksIsRefused(_ flag: String) throws {
    let sbd = try Instance.codexInstance(autoMode: false)
    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "perm touch made")
    try sbd.waitFor(s.id, "the card", timeout: 30) { !$0.cards.isEmpty }

    let r = try sbd.run(["allow", flag, s.id])

    #expect(r.status != 0)
    #expect(r.stderr.contains("Codex"), "\(r.stderr)")
    #expect(try sbd.get(s.id).cards.count == 1)
  }

  // MARK: Turns

  @Test func theFirstPromptRunsATurnAndSetsTheLastReply() throws {
    let sbd = try Instance.codexInstance()

    let s = try sbd.idleCodex(try sbd.makeRepo())

    #expect(s.state == .needsYou)
  }

  @Test func aSentMessageRunsAnotherTurn() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.idleCodex(try sbd.makeRepo())

    try sbd.sb("send", s.id, "second")

    try sbd.waitFor(s.id, "the second reply", timeout: 30) { $0.lastReply == "Done: second" && $0.state == .needsYou }
  }

  /// codex sends Interrupt and no Stop when the user presses Escape, so Interrupt has to end the turn.
  @Test func anInterruptEndsTheTurn() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "slow 60")
    try sbd.waitFor(s.id, "the turn", timeout: 30) { $0.state == .working }

    try sbd.press(s.id, "Escape")

    try sbd.waitFor(s.id, "the turn to end", timeout: 15) { $0.state != .working }
  }

  @Test func anInterruptHookAloneEndsTheTurn() throws {
    let sbd = try Instance.codexInstance()

    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "interrupt now")

    try sbd.waitFor(s.id, "the turn to end", timeout: 30) { !$0.claudeSessionId.isEmpty && $0.state != .working }
  }

  /// codex shows `] Action Required` in its pane title while its own dialog waits, with no hook to say so.
  @Test func codexsOwnDialogShowsAsNeedsYouFromThePaneTitle() throws {
    let sbd = try Instance.codexInstance(autoMode: false)
    sbd.setCodexStub("nohooks")
    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "perm touch made")
    try sbd.waitFor("codex's own dialog", timeout: 30) {
      try sbd.screen(s.id).contains("Would you like to run the following command?")
    }

    let held = try sbd.waitFor(s.id, "Needs you from the title", timeout: 15) { $0.state == .needsYou }

    #expect(held.lastReply == nil)
  }

  // MARK: Permissions

  /// The 2026-12-02 answer: in auto mode sbd releases the request at once with no output, shows no card, and never
  /// answers allow, so codex's reviewer decides.
  @Test func autoModeReleasesAPermissionRequestWithNoCardAndNoAnswer() throws {
    let sbd = try Instance.codexInstance(autoMode: true)
    let repo = try sbd.makeRepo()

    let s = try sbd.newCodex(repo, prompt: "perm touch made")

    let done = try sbd.waitFor(s.id, "the reviewer's run", timeout: 30) { $0.lastReply == "Ran touch made" }
    #expect(done.cards.isEmpty)
    #expect(sbd.permissionAnswers(done.claudeSessionId) == [.null])
    #expect(FileManager.default.fileExists(atPath: "\(repo)/made"))
    let kinds = try sbd.events(s.id).map(\.kind)
    #expect(!kinds.contains("card"), "\(kinds)")
  }

  /// A reviewer denial shows only in the terminal and the model's reply.
  @Test func aReviewerDenialInAutoModeOpensNoCard() throws {
    let sbd = try Instance.codexInstance(autoMode: true)
    let repo = try sbd.makeRepo()

    let s = try sbd.newCodex(repo, prompt: "perm touch risky")

    let done = try sbd.waitFor(s.id, "the reviewer's refusal", timeout: 30) {
      $0.lastReply == "The reviewer refused touch risky."
    }
    #expect(done.cards.isEmpty)
    #expect(sbd.permissionAnswers(done.claudeSessionId) == [.null])
    #expect(!FileManager.default.fileExists(atPath: "\(repo)/risky"))
  }

  @Test func manualModeHoldsACard() throws {
    let sbd = try Instance.codexInstance(autoMode: false)

    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "perm touch made")

    let carded = try sbd.waitFor(s.id, "the card", timeout: 30) { !$0.cards.isEmpty }
    #expect(carded.state == .needsYou)
    #expect(carded.cards.first?.offeredExtras == [], "codex has neither auto mode nor always-allow rules")
  }

  @Test func allowingTheCardRunsTheCommand() throws {
    let sbd = try Instance.codexInstance(autoMode: false)
    let repo = try sbd.makeRepo()
    let s = try sbd.newCodex(repo, prompt: "perm touch made")
    try sbd.waitFor(s.id, "the card", timeout: 30) { !$0.cards.isEmpty }

    try sbd.sb("allow", s.id)

    let done = try sbd.waitFor(s.id, "the run", timeout: 30) { $0.lastReply == "Ran touch made" }
    #expect(done.cards.isEmpty)
    #expect(FileManager.default.fileExists(atPath: "\(repo)/made"))
    #expect(sbd.permissionAnswers(done.claudeSessionId).first?["behavior"] == "allow")
  }

  /// codex fails a hook whose decision has a key besides behavior and message, so the deny sends only those.
  @Test func denyingTheCardSendsTheMessageToCodex() throws {
    let sbd = try Instance.codexInstance(autoMode: false)
    let repo = try sbd.makeRepo()
    let s = try sbd.newCodex(repo, prompt: "perm touch made")
    try sbd.waitFor(s.id, "the card", timeout: 30) { !$0.cards.isEmpty }

    try sbd.sb("deny", s.id, "use the tmp folder")

    let done = try sbd.waitFor(s.id, "the reply", timeout: 30) { $0.lastReply == "Denied: use the tmp folder" }
    #expect(done.cards.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: "\(repo)/made"))
  }

  /// Codex takes a deny as the tool's result and goes on until Stop, so the deny records that the turn continues.
  @Test func aDenyWithoutAMessageLeavesTheTurnToCodexsStop() throws {
    let sbd = try Instance.codexInstance(autoMode: false)
    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "perm touch made")
    try sbd.waitFor(s.id, "the card", timeout: 30) { !$0.cards.isEmpty }

    try sbd.sb("deny", s.id)

    let answered = try #require(try sbd.events(s.id, kind: "answered").last)
    #expect(answered.data["continues"]?.bool == true, "\(answered.data.text)")
  }

  // MARK: Messages before the first prompt

  /// Codex sends SessionStart only at a thread's first prompt. A message queued before the tick marked codex running
  /// is pasted once the tick does. The `hold-snapshot` gate keeps the tick from seeing codex until the message waits.
  @Test func aMessageQueuedBeforeCodexRunsIsPastedOnceTheTickMarksItRunning() throws {
    let sbd = try Instance.codexInstance()
    sbd.hold("hold-snapshot")
    defer { try? sbd.release("hold-snapshot") }
    let s = try sbd.newCodex(try sbd.makeRepo())
    try sbd.waitFor("codex's prompt", timeout: 15) { try sbd.screen(s.id).contains("for shortcuts") }
    try #require(try sbd.sb("send", s.id, "early") == "queued\n")

    try sbd.release("hold-snapshot")

    try sbd.waitFor(s.id, "the reply", timeout: 30) { $0.lastReply == "Done: early" }
    #expect(sbd.codexInputCount("early") == 1)
  }

  /// A message that arrives after the tick marked codex running, but within `pasteSettleSeconds` of a launch with no
  /// prompt, is pasted when that wait ends.
  @Test func aMessageWithinTheSettleWaitOfAPromptlessLaunchIsPastedWhenTheWaitEnds() throws {
    let settle: Int64 = 8_000
    let sbd = try Instance.codexInstance(config: ["pasteSettleSeconds": .number(Double(settle) / 1000)])
    let s = try sbd.newCodex(try sbd.makeRepo())
    try sbd.waitFor("the tick to mark codex running", timeout: 15) { try !sbd.events(s.id, kind: "running").isEmpty }
    let launch = try #require(try sbd.events(s.id).last { $0.kind == "started" }?.t)

    try #require(try sbd.sb("send", s.id, "early") == "queued\n")

    let sent = try #require(try sbd.events(s.id, "sent", text: "early").first?.t)
    try #require(
      sent - launch < settle, "the send came \(sent - launch) ms after the launch, too late to test the wait")
    try sbd.waitFor(s.id, "the reply", timeout: 40) { $0.lastReply == "Done: early" }
    let pasting = try #require(try sbd.events(s.id, "pasting", text: "early").first?.t)
    #expect(pasting - launch >= settle, "pasted \(pasting - launch) ms after the launch")
  }

  // MARK: The rollout reader

  /// Without hooks, sbd learns the last reply from the rollout's task_complete line through CodexRollout.
  @Test func theLastReplyComesFromTheRolloutWithoutHooks() throws {
    let sbd = try Instance.codexInstance()
    sbd.setCodexStub("nohooks")

    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "hello")

    try sbd.waitFor(s.id, "the reply from the rollout", timeout: 45) {
      sbd.advanceClockQuietly()
      return $0.lastReply == "Done: hello"
    }
  }

  /// Mirrors DeliveryTests' aQueuedPasteThatLandedIsNotPastedAgainAfterAKill. sbd records `pasting`, the paste
  /// lands, and sbd dies before it records `delivered`. The restarted sbd finds the message in the rollout with
  /// CodexRollout's user-message check, so it doesn't paste it again.
  @Test func aQueuedPasteThatLandedIsNotPastedAgainAfterAKill() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "slow 4")
    try sbd.waitFor(s.id, "the turn", timeout: 30) { $0.state == .working }
    sbd.hold("hold-delivered")
    let text = "queued before the kill"

    try sbd.sb("send", s.id, text)
    try sbd.waitFor("the rollout's user message", timeout: 30) { sbd.codexRolloutsContain(text) }
    try #require(try sbd.events(s.id, "pasting", text: text).count == 1, "sbd records pasting before the paste")
    sbd.killSbd()
    try sbd.release("hold-delivered")
    try sbd.startSbd()

    try sbd.waitFor("delivered", timeout: 30) { try sbd.events(s.id, "delivered", text: text).count == 1 }
    #expect(try sbd.events(s.id, "delivery_unknown", text: text).isEmpty)
    #expect(sbd.codexInputCount(text) == 1)
  }

  // MARK: hooks-missing

  @Test func aSessionWithNoPromptGetsNoHooksMissingEvent() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.newCodex(try sbd.makeRepo())
    try sbd.waitFor(s.id, "codex to run", timeout: 30) { $0.claudePid != nil }

    try sbd.advanceClock(20_000)
    usleep(1_000_000)

    #expect(try sbd.events(s.id, kind: "hooks-missing").isEmpty)
  }

  /// Old Risk 4: a prompt that gets no SessionStart within 15 s means codex runs none of sbd's hooks.
  @Test func aPromptWithNoSessionStartRecordsHooksMissing() throws {
    let sbd = try Instance.codexInstance()
    sbd.setCodexStub("nohooks")
    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: "hello")
    try sbd.waitFor(s.id, "codex to run", timeout: 30) { $0.claudePid != nil }
    try sbd.waitFor("the reply on screen", timeout: 30) { try sbd.screen(s.id).contains("Done: hello") }

    try sbd.advanceClock(16_000)

    try sbd.waitFor("the hooks-missing event", timeout: 15) {
      try sbd.advanceClock(200)
      return try !sbd.events(s.id, kind: "hooks-missing").isEmpty
    }
    #expect(try sbd.sb("get", s.id).localizedCaseInsensitiveContains("hook"))
  }

  /// A thread title that holds `] Action Required` is no approval dialog, so the idle session takes a message.
  @Test func aThreadTitleThatNamesActionRequiredIsNoDialog() throws {
    let sbd = try Instance.codexInstance()
    let prompt = "[ui] Action Required banner"
    let s = try sbd.newCodex(try sbd.makeRepo(), prompt: prompt)
    try sbd.waitFor(s.id, "the reply", timeout: 30) { $0.lastReply == "Done: \(prompt)" }

    try sbd.sb("send", s.id, "next")

    try sbd.waitFor(s.id, "the reply to next", timeout: 30) { summary in
      sbd.advanceClockQuietly()
      return summary.lastReply == "Done: next"
    }
    #expect(try sbd.events(s.id, kind: "action-required").isEmpty)
  }

  // MARK: Background jobs

  /// codex keeps codex-code-mode-host, a child that leads its own process group, for its whole life. It is no
  /// background job, so an idle Codex session is not Waiting and still stops.
  @Test func codexsCodeModeHostIsNoBackgroundJob() throws {
    let sbd = try Instance.codexInstance()
    let s = try sbd.idleCodex(try sbd.makeRepo())
    let host = try #require(sbd.stubPid("code-mode-host.pid"))
    try #require(getpgid(host) == host, "the stub's helper leads its own process group")

    try sbd.advanceClock(1)

    let idle = try sbd.get(s.id)
    #expect(idle.backgroundJobs == nil)
    #expect(idle.state != .waiting, "\(idle.reason)")
    try sbd.passIdleStop(s.id)
  }

  // MARK: The sandbox

  /// The socket-only profile lets the model's shell run sb against sbd, and nothing else on the network.
  @Test func theModelsShellReachesSbd() throws {
    let sbd = try Instance.codexInstance()
    let repo = try sbd.makeRepo()
    try #"\#(Instance.bin)/sb get "$SB_SESSION_ID" --json >"$SB_HOME/from-codex.json" 2>&1"#
      .write(toFile: "\(sbd.home.path)/probe.sh", atomically: true, encoding: .utf8)

    let s = try sbd.newCodex(repo, prompt: "run probe")

    try sbd.waitFor(s.id, "the probe", timeout: 30) { $0.lastReply == "Ran probe." }
    let got = try String(contentsOfFile: "\(sbd.home.path)/from-codex.json", encoding: .utf8)
    #expect(JSON.parse(got)?["id"]?.string == s.id, "\(got)")
  }
}

extension Instance {
  /// Moves the test clock by one tick and ignores a failure, for a wait whose own check does the asserting.
  func advanceClockQuietly() { _ = try? advanceClock(200) }
}
