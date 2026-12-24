import Foundation
import SwitchboardCore
import Testing

/// The config of an instance that names unnamed sessions. The prefix makes the auto branch easy to spot.
private let namesOn: [String: JSON] = ["sessionNames": ["enabled": true], "branchPrefix": "haacked/"]

private let namingPrompt = "Fix the login redirect"

private let loginGoal = "Logging in returns people to the page they left."

private func summary(_ text: String) throws -> SessionSummary { try JSONCoding.decode(SessionSummary.self, from: text) }

extension Instance {
  /// How many naming calls the stub saw.
  fileprivate func sessionNameCalls() -> Int {
    let text = (try? String(contentsOfFile: "\(home.path)/session-name-calls.log", encoding: .utf8)) ?? ""
    return text.split(separator: "\n").count
  }

  /// The input of the last naming call that the stub saw.
  fileprivate func sessionNameInput() -> String {
    (try? String(contentsOfFile: "\(home.path)/session-name-input.txt", encoding: .utf8)) ?? ""
  }

  /// The arguments of the last naming call. `--tools ""` and `--setting-sources ""` are empty arguments, so empty
  /// fields count.
  fileprivate func sessionNameArguments() throws -> [String] {
    let text = try String(contentsOfFile: "\(home.path)/session-name-args", encoding: .utf8)
    return text.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
  }

  /// Makes the stub answer each naming call with the name, and with the goal when there is one.
  fileprivate func answerSessionName(_ name: String, goal: String? = nil) throws {
    var answer: [String: JSON] = ["name": .string(name)]
    if let goal { answer["goal"] = .string(goal) }
    try JSON.object(answer).text.write(
      toFile: "\(home.path)/session-name-answer.json", atomically: true, encoding: .utf8)
  }

  /// Starts an unnamed session in `work` whose naming call answers with `loginGoal`, and waits for its first reply.
  fileprivate func startSessionWithGoal() throws -> SessionSummary {
    try answerSessionName("fix-login-redirect", goal: loginGoal)
    let s = try client.call("new", ["path": .string(work), "prompt": .string(namingPrompt)], as: SessionSummary.self)
    _ = try waitForSessionNameEvent(s.id)
    try waitFor(s.id, "the first reply") { $0.lastReply == "Done: \(namingPrompt)" }
    return s
  }

  fileprivate func sessionNameEvents(_ id: String) throws -> [Event] {
    try events(id).filter { $0.kind == "session-name" }
  }

  /// The session's `session-name` event, once one exists.
  fileprivate func waitForSessionNameEvent(_ id: String) throws -> Event {
    try waitFor("the session-name event of \(id)", fetch: { try sessionNameEvents(id).first }, until: { _ in true })
  }

  /// The `session-name` events of every session, removed ones included.
  fileprivate func allSessionNameEvents() throws -> [Event] {
    try client.call("events", ["limit": 10_000, "full": true], as: [Event].self).filter { $0.kind == "session-name" }
  }

  /// The id that `sb get <key>` resolves.
  fileprivate func idOf(_ key: String) throws -> String { try summary(try sb("get", key, "--json")).id }

  /// Starts an unnamed session with a prompt in `work` and waits until its naming call answered. A call that an
  /// earlier request queued by mistake runs before this one, so the stub has logged it by then.
  fileprivate func startControlSession() throws -> SessionSummary {
    let control = try client.call("new", ["path": .string(work), "prompt": "Add dark mode"], as: SessionSummary.self)
    _ = try waitForSessionNameEvent(control.id)
    return control
  }
}

/// An unnamed work session with a prompt gets a short name from Haiku after it starts. The branch and the worktree
/// keep theirs.
@Suite(.blocking(timeLimit: .seconds(180))) struct SessionNameTests {
  @Test func aWorktreeSessionGetsTheModelsNameAndKeepsItsBranchAndFolder() throws {
    let sbd = try Instance(config: namesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    try sbd.answerSessionName("fix-login-redirect")

    let s = try summary(try sbd.sb("new", repo, "--worktree", "--prompt", namingPrompt, "--json"))

    let branch = try #require(s.branch)
    #expect(branch.hasPrefix("haacked/session"))
    #expect(s.name == branch)
    let named = try sbd.waitFor(s.id, "the model's name") { $0.name == "fix-login-redirect" }
    #expect(named.branch == branch)
    #expect(named.cwd == s.cwd)
    #expect(try sbd.git(named.cwd, "branch", "--show-current") == branch)
    #expect(try sbd.idOf("fix-login-redirect") == s.id)
    let event = try sbd.waitForSessionNameEvent(s.id)
    #expect(event.data["name"]?.string == "fix-login-redirect")
    #expect(event.data["from"]?.string == s.name)
    #expect(headlessUsage(event.data["usage"]) == stubUsage)
    #expect(event.data["model"]?.string == "claude-haiku-5-5")
    let row = try sbd.waitForHeadlessUsageRow("sessionName", calls: 1)
    #expect(row["errors"]?.int == 0)
    #expect(row["models"]?.array?.compactMap(\.string) == ["claude-haiku-5-5"])
  }

  /// The call runs the configured model with no tools. A folder outside git has no repository or branch, so the
  /// input holds only the prompt.
  @Test func aFolderOutsideGitSendsOnlyThePromptToTheConfiguredModel() throws {
    let sbd = try Instance(config: ["sessionNames": ["enabled": true, "model": "haiku"]])

    let s = try sbd.client.call(
      "new", ["path": .string(sbd.work), "prompt": .string(namingPrompt)], as: SessionSummary.self)
    _ = try sbd.waitForSessionNameEvent(s.id)

    #expect(try sbd.sessionNameArguments() == SessionNamer.arguments(model: "haiku"))
    #expect(
      sbd.sessionNameInput() == SessionNamer.input(prompt: namingPrompt, repository: nil, branch: nil, issue: nil))
  }

  /// The folder's own branch and the session's issue go with the prompt. An issue without a repository takes the
  /// folder's.
  @Test func aSessionWithoutAWorktreeSendsTheFoldersBranchAndItsIssue() throws {
    let sbd = try Instance(config: namesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    try sbd.git(repo, "switch", "-q", "-c", "feature/login-page")
    try sbd.answerSessionName("fix-login-redirect")

    let s = try sbd.client.call(
      "new", ["path": .string(repo), "prompt": .string(namingPrompt), "issue": ["number": 42]],
      as: SessionSummary.self)

    #expect(s.cwd == repo)
    _ = try sbd.waitFor(s.id, "the model's name") { $0.name == "fix-login-redirect" }
    #expect(
      sbd.sessionNameInput()
        == SessionNamer.input(
          prompt: namingPrompt, repository: "acme/widgets", branch: "feature/login-page", issue: "acme/widgets#42"))
  }

  /// An empty branch is no branch that the caller chose, so the session still gets a name.
  @Test func anEmptyBranchStillGetsAName() throws {
    let sbd = try Instance(config: namesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")

    let s = try sbd.client.call(
      "new", ["path": .string(repo), "branch": "", "prompt": .string(namingPrompt)], as: SessionSummary.self)

    _ = try sbd.waitFor(s.id, "the stub's name") { $0.name == "stub-session-name" }
  }
}

// MARK: - The start doesn't wait for the call

extension SessionNameTests {
  @Test func newReturnsTheFallbackAndClaudeRepliesWhileTheAnswerIsHeld() throws {
    let sbd = try Instance(config: namesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    sbd.hold("hold-session-name")

    let s = try summary(try sbd.sb("new", repo, "--worktree", "--prompt", namingPrompt, "--json"))

    #expect(s.name == s.branch)
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: \(namingPrompt)" }
    try sbd.waitFor("the naming call") { sbd.sessionNameCalls() == 1 }
    #expect(try sbd.sessionNameEvents(s.id).isEmpty)
    #expect(try sbd.get(s.id).name == s.name)
    try sbd.release("hold-session-name")
    _ = try sbd.waitFor(s.id, "the stub's name") { $0.name == "stub-session-name" }
  }
}

// MARK: - Requests that make no call

extension SessionNameTests {
  /// A request without a prompt makes no call, with or without a name. A control session started after them makes the
  /// one call that the stub sees.
  @Test func aRequestWithoutAPromptMakesNoCall() throws {
    let sbd = try Instance(config: namesOn)
    try sbd.answerSessionName("add-dark-mode", goal: "People can read the app at night.")
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    let shapes: [[String: JSON]] = [
      [:], ["prompt": ""], ["prompt": "  \n\t"], ["name": "mine"], ["name": "Mine too", "prompt": " \n"],
      ["branch": "feature-x", "prompt": ""],
    ]
    let started = try shapes.map {
      try sbd.client.call("new", $0.merging(["path": .string(repo)]) { $1 }, as: SessionSummary.self)
    }

    let control = try sbd.startControlSession()

    #expect(try sbd.get(control.id).goal == "People can read the app at night.")
    #expect(sbd.sessionNameCalls() == 1)
    for s in started {
      #expect(try sbd.sessionNameEvents(s.id).isEmpty, "\(s.name)")
      #expect(try sbd.get(s.id).name == s.name)
      #expect(try sbd.get(s.id).goal == nil, "\(s.name)")
    }
  }
}

// MARK: - Sessions whose name or branch the caller chose

extension SessionNameTests {
  /// A request that names the session or chooses its branch makes one call for the goal, and the answer's name is never
  /// used. That covers `sb new --name`, `sb new --branch`, `sb spawn`, which always passes a branch, and a follow-up.
  @Test func aRequestThatNamesTheSessionOrItsBranchKeepsItsNameAndGetsAGoalFromOneCall() throws {
    let repos = try Repos()
    try repos.make("acme/widgets")
    let sbd = try Instance(config: namesOn.merging(["repoRoots": [.string(repos.root)]]) { $1 })
    try sbd.answerSessionName("fix-login-redirect", goal: loginGoal)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    let shapes: [([String: JSON], String)] = [
      (["name": "mine"], "mine"), (["name": ""], ""), (["branch": "feature-x"], "feature-x"),
      (["branch": "feature-y", "worktree": true], "feature-y"),
    ]
    var started: [(SessionSummary, String)] = []
    for (shape, name) in shapes {
      let args = (["path": .string(repo), "prompt": .string(namingPrompt)] as [String: JSON]).merging(shape) { $1 }
      started.append((try sbd.client.call("new", args, as: SessionSummary.self), name))
    }
    started.append(
      (try summary(try sbd.sb("new", repo, "--worktree", "--name", "Mine", "--prompt", namingPrompt, "--json")), "Mine")
    )
    started.append(
      (try summary(try sbd.sb("new", repo, "--branch", "feature-z", "--prompt", namingPrompt, "--json")), "feature-z"))
    let parent = started[0].0
    let child = try summary(
      try sbd.sb(
        "spawn", "--json", "--repo", "acme/widgets", "--branch", "kid", "--prompt", namingPrompt,
        env: ["SB_SESSION_ID": parent.id, "CLAUDECODE": "1"])
    )
    #expect(child.parent == parent.id)
    started.append((child, "kid"))
    let followup = try sbd.client.call(
      "followup-add", ["prompt": .string(namingPrompt), "repository": "acme/widgets", "title": "Later work"],
      as: SessionSummary.self)
    #expect(try sbd.sessionNameEvents(followup.id).isEmpty)
    started.append(
      (
        try sbd.client.call("followup-start", ["session": .string(followup.id)], as: SessionSummary.self),
        followup.name
      ))

    for (s, name) in started {
      let event = try sbd.waitForSessionNameEvent(s.id)
      #expect(event.data["goal"]?.string == loginGoal, "\(name)")
      for key in ["name", "from", "skipped", "error"] { #expect(event.data[key] == nil, "\(name) \(key)") }
      #expect(s.name == name)
      let got = try sbd.get(s.id)
      #expect(got.name == name)
      #expect(got.goal == loginGoal, "\(name)")
      #expect(try sbd.sessionNameEvents(s.id).count == 1, "\(name)")
    }
    #expect(sbd.sessionNameCalls() == started.count)
    let row = try sbd.waitForHeadlessUsageRow("sessionName", calls: started.count)
    #expect(row["errors"]?.int == 0)
  }

  /// The caller's name and branch say nothing that the prompt does not, so the call reads the prompt alone.
  @Test func theCallOfANamedSessionReadsOnlyThePrompt() throws {
    let sbd = try Instance(config: namesOn)
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")

    let s = try summary(try sbd.sb("new", repo, "--name", "mine", "--prompt", namingPrompt, "--json"))
    _ = try sbd.waitForSessionNameEvent(s.id)

    #expect(
      sbd.sessionNameInput() == SessionNamer.input(prompt: namingPrompt, repository: nil, branch: nil, issue: nil))
  }

  /// More sessions than the queue runs calls at once start and reply while every answer is held.
  @Test func namedSessionsStartAndReplyWhileTheirCallsAreHeld() throws {
    let sbd = try Instance(config: namesOn)
    try sbd.answerSessionName("fix-login-redirect", goal: loginGoal)
    sbd.hold("hold-session-name")

    let started = try (1...4).map {
      try sbd.client.call(
        "new", ["path": .string(sbd.work), "name": .string("mine-\($0)"), "prompt": .string(namingPrompt)],
        as: SessionSummary.self)
    }

    for s in started { try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: \(namingPrompt)" } }
    #expect(sbd.sessionNameCalls() <= 2)
    for s in started { #expect(try sbd.sessionNameEvents(s.id).isEmpty) }
    try sbd.release("hold-session-name")
    for s in started {
      _ = try sbd.waitForSessionNameEvent(s.id)
      #expect(try sbd.get(s.id).goal == loginGoal)
    }
    #expect(sbd.sessionNameCalls() == 4)
  }

  /// BAD-NAME answers no goal and a name that `validate` refuses. A named session doesn't use the name, so that call
  /// didn't fail.
  @Test func aFailedCallLeavesANamedSessionRunningUnderItsName() throws {
    let sbd = try Instance(config: ["sessionNames": ["enabled": true, "timeoutSeconds": 1]])

    for (marker, fails) in [("FAIL-NAME", true), ("SLOW-NAME", true), ("BAD-NAME", false)] {
      let prompt = "Handle \(marker) now"
      let s = try sbd.client.call(
        "new", ["path": .string(sbd.work), "name": .string(marker.lowercased()), "prompt": .string(prompt)],
        as: SessionSummary.self)
      let event = try sbd.waitForSessionNameEvent(s.id)
      #expect((event.data["error"] != nil) == fails, "\(event.data)")
      let replied = try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: \(prompt)" }
      #expect(replied.name == marker.lowercased())
      #expect(replied.goal == nil)
    }
    #expect(sbd.sessionNameCalls() == 3)
  }
}

// MARK: - The goal

extension SessionNameTests {
  @Test func theGoalOfTheFirstPromptShowsInGetAndLs() throws {
    let sbd = try Instance(config: namesOn)

    let s = try sbd.startSessionWithGoal()

    #expect(try sbd.sb("get", s.id).contains(loginGoal))
    let got = try #require(JSON.parse(try sbd.sb("get", s.id, "--json")))
    #expect(got["goal"]?.string == loginGoal)
    #expect(got["name"]?.string == "fix-login-redirect")
    let rows = try #require(JSON.parse(try sbd.sb("ls", "--json"))?.array)
    #expect(rows.first { $0["id"]?.string == s.id }?["goal"]?.string == loginGoal)
    #expect(sbd.sessionNameCalls() == 1)
  }

  /// The model gives no goal for a prompt that only names a file or a command.
  @Test(arguments: ["Read docs/briefs/login.md", "/go --plan-file login.md"])
  func aPromptWhoseAnswerHasNoGoalGetsItsNameAndNoGoal(_ prompt: String) throws {
    let sbd = try Instance(config: namesOn)
    try sbd.answerSessionName("follow-login-brief")

    let s = try sbd.client.call("new", ["path": .string(sbd.work), "prompt": .string(prompt)], as: SessionSummary.self)
    _ = try sbd.waitForSessionNameEvent(s.id)

    let got = try #require(JSON.parse(try sbd.sb("get", s.id, "--json")))
    #expect(got["name"]?.string == "follow-login-brief")
    #expect(got["goal"] == nil)
  }

  /// A second naming call would answer with the other goal.
  @Test func aSecondPromptKeepsTheGoalAndMakesNoCall() throws {
    let sbd = try Instance(config: namesOn)
    let s = try sbd.startSessionWithGoal()
    try sbd.answerSessionName("add-dark-mode", goal: "People can read the app at night.")

    try sbd.sb("send", s.id, "Add dark mode")
    try sbd.waitFor(s.id, "the second reply") { $0.lastReply == "Done: Add dark mode" }

    #expect(try sbd.get(s.id).goal == loginGoal)
    #expect(sbd.sessionNameCalls() == 1)
  }

  @Test(arguments: [true, false])
  func theGoalSurvivesARestart(snapshot: Bool) throws {
    let sbd = try Instance(config: namesOn)
    let s = try sbd.startSessionWithGoal()
    if snapshot { try sbd.sb("snapshots", "--write") }

    try sbd.restart(snapshotEvery: snapshot ? 500 : 0)

    let how = try sbd.loaded()[s.id]?["loaded"]?.string ?? ""
    try #require(how.hasPrefix(snapshot ? "snapshot + " : "replay of "), "loaded by \(how)")
    #expect(try sbd.get(s.id).goal == loginGoal)
    #expect(sbd.sessionNameCalls() == 1)
  }
}

// MARK: - Failures keep the fallback

extension SessionNameTests {
  /// FAIL-NAME exits 1, SLOW-NAME outlasts a 1 s timeout, and BAD-NAME answers a name that `validate` refuses.
  @Test func aFailedCallKeepsTheFallbackAndRecordsAnError() throws {
    let sbd = try Instance(config: ["sessionNames": ["enabled": true, "timeoutSeconds": 1]])

    let started = try ["FAIL-NAME", "SLOW-NAME", "BAD-NAME"].map { marker in
      try sbd.client.call(
        "new", ["path": .string(sbd.work), "prompt": .string("Handle \(marker) now")], as: SessionSummary.self)
    }

    for s in started {
      let event = try sbd.waitForSessionNameEvent(s.id)
      #expect(event.data["error"]?.string?.isEmpty == false, "\(event.data)")
      #expect(event.data["name"] == nil)
      #expect(try sbd.get(s.id).name == s.name)
    }
    let row = try sbd.waitForHeadlessUsageRow("sessionName", calls: 3)
    #expect(row["errors"]?.int == 3)
  }
}

// MARK: - Renames and removals before the answer (Risk 1)

extension SessionNameTests {
  /// A rename keeps its name, and so does a rename back to the fallback, because the user touched it.
  @Test func aRenameBeforeTheAnswerIsKept() throws {
    let sbd = try Instance(config: namesOn)
    sbd.hold("hold-session-name")
    let renamed = try sbd.client.call(
      "new", ["path": .string(sbd.work), "prompt": .string(namingPrompt)], as: SessionSummary.self)
    let renamedBack = try sbd.client.call(
      "new", ["path": .string(sbd.work), "prompt": .string(namingPrompt)], as: SessionSummary.self)
    try sbd.waitFor("the naming calls") { sbd.sessionNameCalls() == 2 }

    try sbd.sb("rename", renamed.id, "mine")
    try sbd.sb("rename", renamedBack.id, "other")
    try sbd.sb("rename", renamedBack.id, renamedBack.name)
    try sbd.release("hold-session-name")

    for (s, name) in [(renamed, "mine"), (renamedBack, renamedBack.name)] {
      let event = try sbd.waitForSessionNameEvent(s.id)
      #expect(event.data["skipped"]?.string == "renamed")
      #expect(try sbd.get(s.id).name == name)
    }
  }

  @Test func aRemovalBeforeTheAnswerLeavesSbdHealthyAndRecordsNoEvent() throws {
    let sbd = try Instance(config: namesOn)
    sbd.hold("hold-session-name")
    let s = try sbd.client.call(
      "new", ["path": .string(sbd.work), "prompt": .string(namingPrompt)], as: SessionSummary.self)
    try sbd.waitFor("the naming call") { sbd.sessionNameCalls() == 1 }

    try sbd.sb("rm", s.id)
    try sbd.waitFor("the removal") { try !sbd.client.sessions().contains { $0.id == s.id } }
    try sbd.release("hold-session-name")
    let control = try sbd.startControlSession()

    #expect(try sbd.allSessionNameEvents().allSatisfy { $0.session != s.id })
    #expect(try sbd.listedIds().contains(control.id))
    #expect(try !sbd.client.sessions().contains { $0.id == s.id })
  }
}

// MARK: - Duplicate answers (Risk 2)

extension SessionNameTests {
  /// Both answers apply on the state queue one after the other, and `sb get` resolves each name to its session.
  @Test func twoSessionsWithTheSameAnswerGetTheNameAndTwo() throws {
    let sbd = try Instance(config: namesOn)
    try sbd.answerSessionName("fix-login-redirect")

    let a = try sbd.client.call(
      "new", ["path": .string(sbd.work), "prompt": .string(namingPrompt)], as: SessionSummary.self)
    let b = try sbd.client.call(
      "new", ["path": .string(sbd.work), "prompt": "Fix the login redirect again"], as: SessionSummary.self)
    _ = try sbd.waitForSessionNameEvent(a.id)
    _ = try sbd.waitForSessionNameEvent(b.id)

    let names = Set([try sbd.get(a.id).name, try sbd.get(b.id).name])
    #expect(names == ["fix-login-redirect", "fix-login-redirect-2"])
    let first = try sbd.idOf("fix-login-redirect")
    let second = try sbd.idOf("fix-login-redirect-2")
    #expect(Set([first, second]) == [a.id, b.id])
  }
}

// MARK: - Outbound text (Risk 3)

extension SessionNameTests {
  /// The remote URL carries a token, and the paths name the user's folders. Only the prompt and owner/name leave.
  /// A worktree's branch is the auto branch, which tells the model nothing, so it is not sent either.
  @Test func theInputHoldsThePromptAndOwnerNameAndNoPathTokenOrAutoBranch() throws {
    let sbd = try Instance(config: namesOn)
    let remote = "https://user:secret-token@github.com/acme/widgets.git"
    let repo = try sbd.makeRepo("widgets", origin: remote)

    let s = try summary(try sbd.sb("new", repo, "--worktree", "--prompt", namingPrompt, "--json"))
    _ = try sbd.waitForSessionNameEvent(s.id)

    let input = sbd.sessionNameInput()
    #expect(
      input == SessionNamer.input(prompt: namingPrompt, repository: "acme/widgets", branch: nil, issue: nil),
      "\(input)")
    for leak in [
      "secret-token", "user:", "github.com", remote, sbd.home.path, real(sbd.home.path), repo, s.cwd, real(s.cwd),
      NSHomeDirectory(), s.id, s.claudeSessionId, try #require(s.branch),
    ] {
      #expect(!input.contains(leak), "the input holds \(leak): \(input)")
    }
    let args = try sbd.sessionNameArguments().joined(separator: " ")
    for leak in ["secret-token", sbd.home.path, real(sbd.home.path), s.cwd, s.id] {
      #expect(!args.contains(leak), "the arguments hold \(leak)")
    }
  }
}
