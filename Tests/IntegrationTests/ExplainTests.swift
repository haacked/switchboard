import Foundation
import SwitchboardCore
import Testing

extension Instance {
  /// The arguments of the last explain call that the stub saw, or nil before any. `--setting-sources ""` is an empty
  /// argument, so empty fields count.
  fileprivate func explainArguments() -> [String]? {
    explainFile("args")?.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
  }

  /// How many explain calls the stub saw.
  fileprivate func explainRuns() -> Int { explainFile("calls.log")?.split(separator: "\n").count ?? 0 }

  fileprivate func explainInput() -> String { explainFile("input.txt") ?? "" }

  /// The stub's copy of the transcript.txt that it found in its working folder.
  fileprivate func explainTranscript() -> String? { explainFile("transcript.txt") }

  /// The physical working folder of the last explain call.
  fileprivate func explainFolder() throws -> String {
    try #require(explainFile("cwd")).trimmingCharacters(in: .newlines)
  }

  fileprivate func explainFile(_ name: String) -> String? {
    try? String(contentsOfFile: "\(home.path)/explain-\(name)", encoding: .utf8)
  }

  /// The text copies that sbd holds.
  fileprivate func explainCopies() -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: "\(home.path)/explain")) ?? []
  }

  /// A session in the folder whose first turn has ended.
  fileprivate func idleSession(in folder: String) throws -> SessionSummary {
    let s = try client.call("new", ["path": .string(folder), "prompt": "hello"], as: SessionSummary.self)
    return try waitFor(s.id, "the first reply", timeout: 30) { $0.lastReply == "Done: hello" }
  }

  @discardableResult
  fileprivate func explain(_ id: String, _ args: [String: JSON] = ["question": "what is done?"]) throws -> JSON {
    try client.call("explain", args.merging(["session": .string(id)]) { $1 }, timeout: 60)
  }
}

/// The path as git and `pwd -P` print it. `resolved` drops a leading `/private`, so it can't stand in.
private func physical(_ path: String) throws -> String {
  try #require(realPath(path), "can't resolve \(path)")
}

private func toplevel(of folder: String, _ sbd: Instance) throws -> String {
  try physical(sbd.git(folder, "rev-parse", "--show-toplevel").trimmingCharacters(in: .newlines))
}

private let stubAnswer = ExplainAnswer(
  answered: true, answer: "It means the tests passed.", basis: ["The reply says so."], model: "sonnet")

/// `sb explain` and the `explain` request: a one-shot, read-only `claude -p` run over a text copy of the session's
/// transcript. It changes nothing in the session, and its copy is gone once the call ends.
@Suite(.blocking(timeLimit: .seconds(180))) struct ExplainTests {
  /// Triage is off, so no summary run changes the sessions or the events while a test compares them.
  func instance(accounts: [String] = [], _ extra: [String: JSON] = [:]) throws -> Instance {
    try Instance(
      accounts: accounts, inheriting: accounts.isEmpty ? .scratch : .unset,
      config: ["triage": ["systemPrompt": "", "enabled": false]].merging(extra) { $1 })
  }

  // MARK: The answer

  @Test func explainWithJSONPrintsTheWholeAnswer() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()

    let out = try sbd.sb("explain", "--json", s.id, "what is done?")

    #expect(try JSONCoding.decode(ExplainAnswer.self, from: out) == stubAnswer)
    #expect(sbd.explainRuns() == 1)
  }

  @Test func explainJoinsTheWordsAndPrintsTheAnswerText() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()
    try #"{"answered":false,"answer":" Nothing\u001b[2K defines it.\n","basis":[]}"#.write(
      toFile: "\(sbd.home.path)/explain-answer.json", atomically: true, encoding: .utf8)

    let out = try sbd.sb("explain", s.id, "what", "is", "zephyr?")

    #expect(out.contains("Nothing\\u{1b}[2K defines it."))
    #expect(!out.contains("\u{1B}"))
    #expect(sbd.explainInput().contains("what is zephyr?"))
  }

  @Test(arguments: [
    (["what", "does", "--force", "do"], "what does --force do"), (["what does --force do"], "what does --force do"),
    (["what", "does", "--model", "sonnet", "mean"], "what does --model sonnet mean"),
    (["what", "is", "--base"], "what is --base"), (["--force", "means", "what"], "--force means what"),
    (["what", "does", "--json", "do"], "what does --json do"),
    (["what", "is", "done", "--json"], "what is done --json"), (["--json", "what", "is", "--json"], "what is --json"),
  ])
  func aFlagInTheQuestionStaysInIt(_ words: [String], _ question: String) throws {
    let sbd = try instance()
    let s = try sbd.idleSession()

    let out = try sbd.sb(["explain", s.id] + words)

    #expect(sbd.explainInput().contains(question))
    #expect(out.hasPrefix("{") == (words.first == "--json"))
  }

  @Test func explainWithoutAQuestionAsksForPlainWords() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()

    try sbd.sb("explain", s.id)

    #expect(sbd.explainInput().localizedCaseInsensitiveContains("plain words"))
  }

  // MARK: What the run gets

  @Test func theInputHoldsTheReplyAndThePassageAndNamesTheCopy() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()

    try sbd.explain(s.id, ["question": "what is done?", "passage": "zephyr passage"])

    let input = sbd.explainInput()
    #expect(input.contains("<explain-reply>\nDone: hello\n</explain-reply>"))
    #expect(input.contains("<explain-passage>\nzephyr passage\n</explain-passage>"))
    let copy = "/explain/\((try sbd.explainFolder() as NSString).lastPathComponent)/transcript.txt"
    #expect(input.contains(copy), "\(input)")
  }

  @Test func theRunStartsInAFolderThatHoldsTheTextCopy() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()

    try sbd.explain(s.id)

    let folder = try sbd.explainFolder()
    #expect((folder as NSString).deletingLastPathComponent == "\(try physical(sbd.home.path))/explain")
    let copy = try #require(sbd.explainTranscript())
    #expect(copy.contains("[user text]\nhello"))
    #expect(copy.contains("[assistant text]\nDone: hello"))
    #expect(sbd.explainCopies().isEmpty)
  }

  @Test func aSessionInAGitWorktreeAddsOnlyThatFolder() throws {
    let sbd = try instance()
    let tree = try sbd.addWorktree(try sbd.makeRepo(), "zephyr")
    let s = try sbd.idleSession(in: tree)

    try sbd.explain(s.id)

    let arguments = try #require(sbd.explainArguments())
    let added = try #require(arguments.last)
    #expect(try physical(added) == physical(tree))
    #expect(arguments == Explain.arguments(model: "sonnet", worktree: added))
    #expect(sbd.explainInput().contains(added))
  }

  @Test func aSessionInAPlainFolderAddsNoFolder() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()

    try sbd.explain(s.id)

    #expect(sbd.explainArguments() == Explain.arguments(model: "sonnet", worktree: nil))
  }

  /// The worktree here holds sbd's own folder, which holds every session's files.
  @Test func aWorktreeThatHoldsTheStateFolderIsNotAdded() throws {
    let sbd = try instance()
    try sbd.git(sbd.home.path, "init", "-q")
    let s = try sbd.idleSession()
    try #require(try toplevel(of: sbd.work, sbd) == physical(sbd.home.path))

    try sbd.explain(s.id)

    #expect(sbd.explainArguments() == Explain.arguments(model: "sonnet", worktree: nil))
  }

  /// The repository's own config can name any folder as its worktree. "nest" holds the repository, and "outside" does
  /// not.
  @Test(arguments: ["nest", "outside"])
  func aConfiguredWorktreeThatIsNoCheckoutIsNotAdded(_ name: String) throws {
    let sbd = try instance()
    let repo = try sbd.makeRepo("nest/repo")
    let s = try sbd.idleSession(in: repo)
    let folder = "\(sbd.home.path)/\(name)"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    try sbd.git(repo, "config", "core.worktree", folder)
    try #require(try toplevel(of: repo, sbd) == physical(folder))

    try sbd.explain(s.id)

    #expect(sbd.explainArguments() == Explain.arguments(model: "sonnet", worktree: nil))
  }

  @Test func aSessionWhoseFolderIsGoneStillWorks() throws {
    let sbd = try instance()
    let repo = try sbd.makeRepo()
    let s = try sbd.idleSession(in: repo)
    try sbd.stop(s.id)
    try FileManager.default.removeItem(atPath: repo)

    let answer = try sbd.explain(s.id)

    #expect(answer["answer"]?.string == stubAnswer.answer)
    #expect(sbd.explainArguments() == Explain.arguments(model: "sonnet", worktree: nil))
  }

  /// `config.claudeArgs` adds flags to a session's claude. An explain run must not get them.
  @Test func onlyTheConfiguredModelChangesTheArguments() throws {
    let sbd = try instance(["explain": ["model": "haiku"], "claudeArgs": ["--dangerously-skip-permissions"]])
    let s = try sbd.idleSession()

    let answer = try sbd.explain(s.id)

    #expect(answer["model"] == "haiku")
    #expect(sbd.explainArguments() == Explain.arguments(model: "haiku", worktree: nil))
  }

  @Test func theRunUsesTheSessionsOwnAccount() throws {
    let sbd = try instance(accounts: ["A", "B"])
    try sbd.sb("account", "use", "A")
    let s = try sbd.idleSession()
    try sbd.sb("account", "use", "B")

    try sbd.explain(s.id)

    #expect(sbd.explainFile("account") == sbd.account("A"))
  }

  @Test func aCodexSessionsRolloutIsExplained() throws {
    let sbd = try Instance.codexInstance(config: ["triage": ["systemPrompt": "", "enabled": false]])
    let s = try sbd.idleCodex(try sbd.makeRepo())

    try sbd.explain(s.id)

    let copy = try #require(sbd.explainTranscript())
    #expect(copy.contains("[user text]\nhello"))
    #expect(copy.contains("[assistant text]\nDone: hello"))
    #expect(sbd.explainFile("account") == sbd.account("A"))
  }

  // MARK: The PR

  /// The poller holds a summary of the description of a PR that is ready to merge, and none for a draft.
  @Test(arguments: [false, true])
  func theInputHoldsThePRsTitleAndDescription(_ draft: Bool) throws {
    let github = try FakeGitHub()
    github.change(MergeTests.number) {
      $0["title"] = "Add the zephyr step"
      $0["body"] = "The step waits for the canary.\n\n## Test plan\n\nRun the zephyr drill."
      $0["isDraft"] = .bool(draft)
    }
    let sbd = try Instance.withMergeStub(github, config: ["triage": ["systemPrompt": "", "enabled": false]])
    let s = try MergeTests().readySession(sbd)

    try sbd.explain(s.id)

    let input = sbd.explainInput()
    #expect(input.contains("<explain-pr>"))
    #expect(input.contains("Add the zephyr step"))
    #expect(input.contains("The step waits for the canary."))
    #expect(input.contains("Run the zephyr drill."))
  }

  /// The poller's summary stands in for the description of the ready PR. It holds none for the draft.
  @Test(arguments: [false, true])
  func aDescriptionThatGitHubRefusesDoesNotStopTheRun(_ draft: Bool) throws {
    let github = try FakeGitHub()
    github.change(MergeTests.number) {
      $0["title"] = "Add the zephyr step"
      $0["body"] = "The step waits for the canary."
      $0["isDraft"] = .bool(draft)
    }
    github.fail(MergeTests.number, in: .description)
    let sbd = try Instance.withMergeStub(github, config: ["triage": ["systemPrompt": "", "enabled": false]])
    let s = try MergeTests().readySession(sbd)

    let answer = try sbd.explain(s.id)

    #expect(answer["answer"]?.string == stubAnswer.answer)
    let pr = try #require(sbd.explainInput().components(separatedBy: "<explain-pr>").last)
    #expect(pr.contains("Add the zephyr step"))
    #expect(pr.contains(draft ? "couldn't read the description" : "The step waits for the canary."), "\(pr)")
  }

  // MARK: What the run leaves behind

  @Test(arguments: ["what is done?", "FAIL-EXPLAIN"])
  func explainRecordsNoEventAndChangesNoSession(_ question: String) throws {
    let sbd = try instance()
    let s = try sbd.idleSession()
    let before = try sbd.settledSessions()
    let events = try sbd.newestEventId()
    let typed = sbd.stubInput()

    _ = try sbd.run(["explain", s.id, question])

    #expect(sbd.explainRuns() == 1)
    #expect(try sbd.client.sessions() == before)
    #expect(try sbd.newestEventId() == events)
    #expect(sbd.stubInput() == typed)
  }

  @Test func theUsageReportCountsTheRunAsExplain() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()

    try sbd.explain(s.id)

    let row = try sbd.waitForHeadlessUsageRow("explain", calls: 1)
    #expect(headlessUsage(row["usage"]) == stubUsage)
  }

  @Test func onlyTheUserCanReadTheCopyWhileTheRunGoes() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()
    let run = try BackgroundSb(sbd, ["explain", s.id, "SLOW-EXPLAIN"])
    try sbd.waitFor("the explain run to start") { sbd.stubPid("explain.pid") != nil }
    let folder = try sbd.explainFolder()

    let modes = try [folder, "\(folder)/transcript.txt"].map {
      try FileManager.default.attributesOfItem(atPath: $0)[.posixPermissions] as? Int
    }

    #expect(modes == [0o700, 0o600])
    kill(run.pid, SIGTERM)
  }

  /// A crash of sbd ends no run's cleanup, so the next start does it.
  @Test func sbdDeletesTheLeftoverCopiesAtStart() throws {
    let sbd = try instance()
    sbd.killSbd()
    let leftover = "\(sbd.home.path)/explain/\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: leftover, withIntermediateDirectories: true)
    try "[user text]\nhello\n".write(toFile: "\(leftover)/transcript.txt", atomically: true, encoding: .utf8)

    try sbd.startSbd()

    try sbd.waitFor("the leftover copy to go") { !FileManager.default.fileExists(atPath: leftover) }
  }

  // MARK: Refusals

  private func expectRefusal(
    _ sbd: Instance, _ id: String, _ args: [String: JSON] = [:], naming reason: String,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let error = #expect(throws: APIError.self, sourceLocation: sourceLocation) { try sbd.explain(id, args) }
    #expect(
      error?.description.localizedCaseInsensitiveContains(reason) == true, "\(String(describing: error))",
      sourceLocation: sourceLocation)
    #expect(sbd.explainRuns() == 0, sourceLocation: sourceLocation)
    #expect(sbd.explainCopies().isEmpty, sourceLocation: sourceLocation)
  }

  @Test func aTooLongQuestionOrPassageIsRefused() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()

    for (key, limit) in [("question", Explain.maxQuestion), ("passage", Explain.maxPassage)] {
      expectRefusal(sbd, s.id, [key: .string(String(repeating: "x", count: limit + 1))], naming: key)
    }
    try sbd.explain(
      s.id,
      [
        "question": .string(String(repeating: "x", count: Explain.maxQuestion)),
        "passage": .string(String(repeating: "y", count: Explain.maxPassage)),
      ])
    #expect(sbd.explainRuns() == 1)
  }

  /// The transcript already holds the prompt, so only the missing reply can refuse the run.
  @Test func aSessionWithNoReplyYetIsRefused() throws {
    let sbd = try instance()
    let s = try sbd.new(prompt: "perm touch x")
    try sbd.waitFor(s.id, "the card") { !$0.cards.isEmpty }
    #expect(sbd.transcriptContains(s, "perm touch x"))

    expectRefusal(sbd, s.id, naming: "no reply yet")
  }

  /// The Stop hook's reply is still known here, so only the missing transcript can refuse the run.
  @Test func aSessionWithoutATranscriptIsRefused() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()
    let files = FileManager.default.enumerator(atPath: sbd.home.path)?.compactMap { $0 as? String } ?? []
    let transcripts = files.filter { $0.hasSuffix("/\(s.claudeSessionId).jsonl") }
    try #require(!transcripts.isEmpty)
    for path in transcripts { try FileManager.default.removeItem(atPath: "\(sbd.home.path)/\(path)") }

    expectRefusal(sbd, s.id, naming: "transcript")
  }

  @Test func aSessionOnARemoteHostIsRefused() throws {
    let sbd = try Instance.remote()
    let s = try sbd.startOnHost(prompt: "hello")
    try sbd.waitFor(s.id, "the first reply on the box", timeout: 30) { $0.lastReply == "Done: hello" }

    expectRefusal(sbd, s.id, naming: "mini")
  }

  /// The active account A is signed in, so only the session's own account can refuse the run.
  @Test func aSessionWhoseAccountIsSignedOutIsRefused() throws {
    let fake = try FakeUsage()
    let sbd = try Instance.withUsage(fake, accounts: ["A", "B"])
    try sbd.signIn("A", token: "token-a")
    let s = try decode(sbd.sb("new", "--json", "--account", "B", "--prompt", "hello", sbd.work))
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    try #require(try sbd.usage(of: "A").error == nil)
    try #require(try sbd.usage(of: "B").signedOut == true)

    expectRefusal(sbd, s.id, naming: "/login")
  }

  @Test func sbExplainWithNoSessionExitsNonZero() throws {
    let sbd = try instance()

    let r = try sbd.run(["explain"])

    #expect(r.status != 0)
    #expect(sbd.explainRuns() == 0)
  }

  // MARK: Failures

  @Test func aFailedRunPrintsTheReasonAndDeletesTheCopy() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()

    let r = try sbd.run(["explain", s.id, "FAIL-EXPLAIN"])

    #expect(r.status != 0)
    #expect(r.stderr.contains("exited with status 1"), "\(r.stderr)")
    #expect(sbd.explainTranscript() != nil)
    #expect(sbd.explainCopies().isEmpty)
  }

  @Test func aSlowRunTimesOutAndLeavesNoProcessOrCopy() throws {
    let sbd = try instance(["explain": ["timeoutSeconds": 1]])
    let s = try sbd.idleSession()

    let error = #expect(throws: APIError.self) { try sbd.explain(s.id, ["question": "SLOW-EXPLAIN"]) }

    #expect(error?.description.contains("timed out") == true, "\(String(describing: error))")
    let pid = try #require(sbd.stubPid("explain.pid"))
    try sbd.waitFor("the timed-out stub to exit", timeout: 1) { kill(pid, 0) != 0 }
    #expect(sbd.explainTranscript() != nil)
    #expect(sbd.explainCopies().isEmpty)
  }

  /// The client is gone before sbd ends the run, so the copy goes a moment later.
  @Test func aCancelledRunLeavesNoProcessOrCopy() throws {
    let sbd = try instance()
    let s = try sbd.idleSession()
    let run = try BackgroundSb(sbd, ["explain", s.id, "SLOW-EXPLAIN"])
    try sbd.waitFor("the explain run to start") { sbd.stubPid("explain.pid") != nil }
    let pid = try #require(sbd.stubPid("explain.pid"))
    try #require(sbd.explainCopies().count == 1)

    kill(run.pid, SIGTERM)

    try sbd.waitFor("the cancelled stub to exit", timeout: 2) { kill(pid, 0) != 0 }
    try sbd.waitFor("the copy of the cancelled run to go", timeout: 2) { sbd.explainCopies().isEmpty }
    #expect(run.exits(within: 5))
  }
}
