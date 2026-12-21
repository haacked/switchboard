import Foundation
import SwitchboardCore
import Testing

private let codeMode = "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE"

/// A local session saves config.json's `env` and `claudeArgs` as `launchSettings` when it starts a new conversation.
/// Each resume applies the current `env` plus each saved key that the current `env` lacks, and passes the saved
/// `claudeArgs` instead of the current ones. A host session saves none. sbd fills in the snapshot of a local session
/// that an older sbd stored when it loads the store.
///
/// The tests read the environment of the claude process through the stub's `run envdump`. tmux keeps the variables
/// that `new-session` stored in the pane's session, and `respawn-pane -e` sets them only for the new program, so
/// `show-environment` can't show what a resumed claude got. The tests read the snapshot from the store as JSON.
@Suite(.blocking(timeLimit: .seconds(180))) struct LaunchSettingsTests {
  // MARK: Helpers

  /// The `launchSettings` of the session's stored row, or nil when the row has none.
  func snapshot(_ sbd: Instance, _ id: String) throws -> JSON? {
    let r = try sbd.sqlite("SELECT json FROM sessions WHERE id = '\(id)'")
    try #require(r.status == 0, "\(r.stderr)")
    let row = try #require(JSON.parse(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)), "\(r.stdout)")
    guard let settings = row["launchSettings"], settings != .null else { return nil }
    return settings
  }

  /// The snapshot as sbd stores it.
  func settings(env: [String: String], claudeArgs: [String]) -> JSON {
    .object(["env": .object(env.mapValues(JSON.string)), "claudeArgs": .array(claudeArgs.map(JSON.string))])
  }

  /// Removes `launchSettings` from the session's row, as an older sbd stored it. sbd must not run.
  func stripSnapshot(_ sbd: Instance, _ id: String) throws {
    let r = try sbd.sqlite("UPDATE sessions SET json = json_remove(json, '$.launchSettings') WHERE id = '\(id)'")
    try #require(r.status == 0, "\(r.stderr)")
    try #require(try snapshot(sbd, id) == nil)
  }

  /// Writes the script that the stub's `run envdump` runs as a tool call. It writes the environment of the session's
  /// claude to `env-<session>` in the home, each variable with a NUL after it.
  func installEnvDump(_ sbd: Instance) throws {
    try
      #"env -0 >"$SB_HOME/env-$SB_SESSION_ID.tmp" && mv "$SB_HOME/env-$SB_SESSION_ID.tmp" "$SB_HOME/env-$SB_SESSION_ID""#
      .write(toFile: "\(sbd.home.path)/envdump.sh", atomically: true, encoding: .utf8)
  }

  func envFile(_ sbd: Instance, _ id: String) -> String { "\(sbd.home.path)/env-\(id)" }

  /// Waits for the environment that `run envdump` wrote for the session, and returns it.
  func claudeEnv(_ sbd: Instance, _ id: String) throws -> [String: String] {
    let path = envFile(sbd, id)
    try sbd.waitFor("claude's environment in \(path)", timeout: 20) { FileManager.default.fileExists(atPath: path) }
    var env: [String: String] = [:]
    for entry in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\0") {
      guard let eq = entry.firstIndex(of: "=") else { continue }
      env[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
    }
    return env
  }

  /// Resumes the stopped session with `run envdump` and returns the environment of the claude that the resume started.
  func resumedEnv(_ sbd: Instance, _ id: String) throws -> [String: String] {
    try? FileManager.default.removeItem(atPath: envFile(sbd, id))
    try sbd.sb("send", id, "run envdump")
    return try claudeEnv(sbd, id)
  }

  /// A session whose first turn ended and whose claude then stopped, on an sbd whose config.json has `env` and,
  /// unless nil, `claudeArgs`.
  func stoppedSession(env: [String: String], claudeArgs: [String]? = nil) throws -> (Instance, SessionSummary) {
    var config: [String: JSON] = ["env": .object(env.mapValues(JSON.string))]
    if let claudeArgs { config["claudeArgs"] = .array(claudeArgs.map(JSON.string)) }
    let sbd = try Instance(config: config)
    try installEnvDump(sbd)
    let s = try sbd.idleSession()
    try sbd.stop(s.id)
    return (sbd, s)
  }

  /// Sets config.json's `env` and, unless nil, `claudeArgs`, then restarts sbd, which reads the config when it starts.
  func restart(_ sbd: Instance, env: [String: String], claudeArgs: [String]? = nil) throws {
    if let claudeArgs { try sbd.set("claudeArgs", to: .array(claudeArgs.map(JSON.string))) }
    try sbd.restart(setting: "env", to: .object(env.mapValues(JSON.string)))
  }

  /// Makes the stub refuse each `--resume` that claude 2.1.335 refuses for Code Mode, checking the places that claude
  /// checks: its environment and the settings files.
  func failResumesWithout(_ sbd: Instance, _ name: String) throws {
    try "\(name)\n".write(toFile: "\(sbd.home.path)/resume-needs-env", atomically: true, encoding: .utf8)
  }

  // MARK: The snapshot

  /// The snapshot holds config.env's values as config.json has them, before sbd expands a `~`.
  @Test func aLocalSessionSavesConfigEnvAndClaudeArgsWhenItFirstStarts() throws {
    let sbd = try Instance(config: [
      "env": .object([codeMode: "1", "SB_TEST_DIR": "~/sb-marks"]), "claudeArgs": ["--verbose"],
    ])

    let s = try sbd.new(prompt: "hello")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }

    #expect(
      try snapshot(sbd, s.id)
        == settings(env: [codeMode: "1", "SB_TEST_DIR": "~/sb-marks"], claudeArgs: ["--verbose"]))
  }

  /// config.env and claudeArgs never reach a host's pane, so a host session has nothing to save. The local session
  /// shows that the load's backfill ran and skipped the host session.
  @Test func aHostSessionGetsNoSnapshotWhenItStartsOrWhenSbdLoads() throws {
    let sbd = try Instance.remote(config: ["env": .object([codeMode: "1"]), "claudeArgs": ["--verbose"]])
    try sbd.makeBoxFolder()
    let id = try sbd.id(of: try sbd.newOnHost("~/sb-box-repo"))
    try sbd.waitFor("the claude on the box", timeout: 30) { !sbd.boxStubArgs().isEmpty }
    let local = try sbd.new(name: "local")
    try sbd.waitFor(local.id, "the local claude") { $0.live }

    #expect(try snapshot(sbd, id) == nil)

    sbd.stopSbd()
    try stripSnapshot(sbd, local.id)
    try sbd.startSbd()
    try sbd.waitFor("the backfill of the local session") { try snapshot(sbd, local.id) != nil }

    #expect(try snapshot(sbd, id) == nil)
  }

  // MARK: The backfill at load

  /// A session that an older sbd stored gets the settings in effect when the new sbd loads it, and keeps them after
  /// config.json drops a key.
  @Test func aSessionStoredWithoutASnapshotGetsTheConfigAtLoadAndKeepsItAfterTheKeyIsDeleted() throws {
    let (sbd, s) = try stoppedSession(env: [codeMode: "1"])
    // The strip below would change nothing if sbd stored the snapshot under another name.
    try #require(try snapshot(sbd, s.id)?["env"]?[codeMode]?.string == "1")
    sbd.stopSbd()
    try stripSnapshot(sbd, s.id)

    try sbd.startSbd()

    let loaded = try sbd.waitFor(
      "the backfill", fetch: { try snapshot(sbd, s.id) }, until: { _ in true })
    #expect(loaded == settings(env: [codeMode: "1"], claudeArgs: []))

    try restart(sbd, env: [:])
    #expect(try resumedEnv(sbd, s.id)[codeMode] == "1")
  }

  /// A follow-up that never started has no claude to keep settings for, so the load saves none, and its first start
  /// saves the config in effect then.
  @Test func aFollowupThatNeverStartedGetsTheConfigOfItsFirstStart() throws {
    let repos = try Repos()
    try repos.make("acme/widgets")
    let sbd = try Instance(config: ["repoRoots": [.string(repos.root)], "env": .object([codeMode: "1"])])
    let f = try JSONCoding.decode(
      SessionSummary.self, from: try sbd.sb("followup", "add", "--json", "--repo", "acme/widgets", "Fix the cache."))
    try #require(try snapshot(sbd, f.id) == nil)
    sbd.stopSbd()
    try sbd.set("env", to: ["SB_TEST_ADDED": "added"])
    // sbd runs the backfill before it answers a request.
    try sbd.startSbd()
    _ = try sbd.sb("ls")
    #expect(try snapshot(sbd, f.id) == nil)

    try sbd.sb("followup", "start", f.id)

    try sbd.waitFor("the follow-up's snapshot") { try snapshot(sbd, f.id) != nil }
    #expect(try snapshot(sbd, f.id) == settings(env: ["SB_TEST_ADDED": "added"], claudeArgs: []))
  }

  /// An imported session counts as started, but sbd never launched it, so its first launch saves the config in
  /// effect then.
  @Test func anImportedSessionGetsTheConfigOfItsFirstLaunch() throws {
    let sbd = try Instance(accounts: ["A"], config: ["env": .object([codeMode: "1"]), "claudeArgs": ["--verbose"]])
    let id = UUID().uuidString.lowercased()
    try sbd.writeAgents("A", [OperatorResetTests().agentRow(sbd, id, name: "unprompted")])
    let now = nowMs()
    try sbd.writeTranscript(
      "A", id, [transcriptLine("user", "Begin.", at: now - 1_000), transcriptLine("assistant", "Begun.", at: now)])
    let s = try #require(try sbd.client.importSessions([id]).imported.first)
    #expect(try snapshot(sbd, s.id) == nil)

    try sbd.sb("send", s.id, "begin")

    try sbd.waitFor(s.id, "the first turn's reply") { $0.lastReply == "Done: begin" }
    let launch = sbd.stubArgs().last { $0.contains(s.claudeSessionId) }
    #expect(launch?.hasPrefix("--resume \(s.claudeSessionId) ") == true, "\(sbd.stubArgs())")
    #expect(try snapshot(sbd, s.id) == settings(env: [codeMode: "1"], claudeArgs: ["--verbose"]))
  }

  /// The snapshot is never refreshed: a restart with another config leaves it as the session's first start saved it.
  @Test func aSessionWithASnapshotKeepsItAtLoad() throws {
    let (sbd, s) = try stoppedSession(env: [codeMode: "1"], claudeArgs: ["--verbose"])
    try #require(try snapshot(sbd, s.id) == settings(env: [codeMode: "1"], claudeArgs: ["--verbose"]))

    try sbd.set("env", to: ["SB_BUILD_SLOTS": "5"])
    try sbd.restart(setting: "claudeArgs", to: ["--debug"])

    #expect(try snapshot(sbd, s.id) == settings(env: [codeMode: "1"], claudeArgs: ["--verbose"]))
  }

  // MARK: The environment of a resume

  @Test func aResumeKeepsAKeyThatConfigEnvNoLongerHas() throws {
    let (sbd, s) = try stoppedSession(env: [codeMode: "1"])

    try restart(sbd, env: [:])

    #expect(try resumedEnv(sbd, s.id)[codeMode] == "1")
    // A resume must not save the snapshot again, or the next resume would lose the key.
    #expect(try snapshot(sbd, s.id) == settings(env: [codeMode: "1"], claudeArgs: []))
  }

  /// A headless run takes the session's pane environment, which the shell pane also gets, so the merge applies
  /// outside `startClaude` too. sbd unsets SB_SESSION_ID for the run, so the dump goes to a fixed file.
  @Test func aHeadlessRunOfASessionKeepsAKeyThatConfigEnvNoLongerHas() throws {
    let headless = ScheduleHeadlessTests()
    let (sbd, s) = try stoppedSession(env: [codeMode: "1"])
    let dump = "\(sbd.home.path)/headless-env"
    try #"env -0 >"$SB_HOME/headless-env""#
      .write(toFile: "\(sbd.home.path)/schedule-run.sh", atomically: true, encoding: .utf8)
    try restart(sbd, env: [:])
    let made = try headless.addHeadless(sbd, s.id)

    try headless.runNow(sbd, s.id, made.id)

    let text = try String(contentsOfFile: dump, encoding: .utf8)
    #expect(text.split(separator: "\0").map(String.init).contains("\(codeMode)=1"))
  }

  @Test func aSessionThatStartsAfterTheKeyIsDeletedDoesNotGetIt() throws {
    let sbd = try Instance(config: ["env": .object([codeMode: "1"])])
    try installEnvDump(sbd)
    try restart(sbd, env: [:])

    let s = try sbd.new(prompt: "run envdump")

    #expect(try claudeEnv(sbd, s.id)[codeMode] == nil)
    #expect(try snapshot(sbd, s.id) == settings(env: [:], claudeArgs: []))
  }

  /// A session whose transcript is gone starts a new conversation, which takes the current config and saves it in
  /// place of the old snapshot.
  @Test func aNewConversationTakesTheCurrentConfigAndSavesIt() throws {
    let (sbd, s) = try stoppedSession(env: [codeMode: "1"], claudeArgs: ["--verbose"])
    try #require(try snapshot(sbd, s.id) == settings(env: [codeMode: "1"], claudeArgs: ["--verbose"]))
    let transcript = try #require(Transcript.find(s.claudeSessionId, account: sbd.inheritedAccount!, cwd: s.cwd))
    try FileManager.default.removeItem(atPath: transcript)
    try restart(sbd, env: [:], claudeArgs: ["--debug"])

    try sbd.sb("send", s.id, "run envdump")

    #expect(try claudeEnv(sbd, s.id)[codeMode] == nil)
    #expect(try snapshot(sbd, s.id) == settings(env: [:], claudeArgs: ["--debug"]))
    let launch = try #require(sbd.stubArgs().last { $0.contains(s.claudeSessionId) })
    #expect(launch.hasPrefix("--session-id \(s.claudeSessionId) "), "\(launch)")
    #expect(launch.contains("--debug") && !launch.contains("--verbose"), "\(launch)")
  }

  /// A key that config.env still has takes its current value, as a tunable such as SB_BUILD_SLOTS must, and a key
  /// that config.env added applies.
  @Test func aResumeTakesTheCurrentValueOfEachKeyThatConfigEnvHas() throws {
    let (sbd, s) = try stoppedSession(env: [codeMode: "1", "SB_BUILD_SLOTS": "3"])

    try restart(sbd, env: ["SB_BUILD_SLOTS": "5", "SB_TEST_ADDED": "added"])

    let env = try resumedEnv(sbd, s.id)
    #expect(env["SB_BUILD_SLOTS"] == "5")
    #expect(env["SB_TEST_ADDED"] == "added")
    #expect(env[codeMode] == "1")
  }

  /// An empty value is a value. Only a deleted key falls back to the snapshot.
  @Test func anEmptyValueInConfigEnvWinsOverTheSavedValue() throws {
    let (sbd, s) = try stoppedSession(env: ["SB_TEST_MARK": "saved"])

    try restart(sbd, env: ["SB_TEST_MARK": ""])

    #expect(try resumedEnv(sbd, s.id)["SB_TEST_MARK"] == "")
  }

  @Test func aSavedValueWithATildeReachesClaudeExpanded() throws {
    let (sbd, s) = try stoppedSession(env: ["SB_TEST_DIR": "~/sb-marks"])

    try restart(sbd, env: [:])

    #expect(try resumedEnv(sbd, s.id)["SB_TEST_DIR"] == ("~/sb-marks" as NSString).expandingTildeInPath)
  }

  /// The session's account folder sets CLAUDE_CONFIG_DIR after config.env does, and so after the snapshot does.
  @Test func theSessionsAccountWinsOverASavedClaudeConfigDir() throws {
    let sbd = try Instance(accounts: ["two"])
    let saved = "\(sbd.home.path)/env-account"
    try sbd.restart(setting: "env", to: ["CLAUDE_CONFIG_DIR": .string(saved)])
    let s = try sbd.idleSession()
    try sbd.stop(s.id)
    try #require(try snapshot(sbd, s.id)?["env"]?["CLAUDE_CONFIG_DIR"]?.string == saved)
    sbd.stopSbd()
    let moved = try sbd.sqlite(
      "UPDATE sessions SET json = json_set(json, '$.claudeConfigDir', '\(sbd.account("two"))') WHERE id = '\(s.id)'")
    try #require(moved.status == 0, "\(moved.stderr)")
    try sbd.set("env", to: [:])
    try sbd.startSbd()
    let before = sbd.stubCalls().count

    try sbd.sb("send", s.id, "again")

    let launch = try sbd.waitFor(
      "the next launch", fetch: { sbd.stubCalls().dropFirst(before).last { $0.args.contains(s.claudeSessionId) } },
      until: { _ in true })
    #expect(launch.account == sbd.account("two"))
  }

  // MARK: claudeArgs

  @Test func aResumeUsesTheSavedClaudeArgsInsteadOfTheCurrentOnes() throws {
    let (sbd, s) = try stoppedSession(env: [:], claudeArgs: ["--verbose"])
    try sbd.restart(setting: "claudeArgs", to: ["--debug"])

    try sbd.sb("send", s.id, "again")
    try sbd.waitFor(s.id, "the resumed reply") { $0.lastReply == "Done: again" }

    let args = try sbd.launchArguments(s.id)
    #expect(args.contains("--resume"), "\(args)")
    #expect(args.contains("--verbose"), "\(args)")
    #expect(!args.contains("--debug"), "\(args)")
  }

  /// A session that started with no claudeArgs keeps none. An empty saved list is a list, not a missing one.
  @Test func aSavedEmptyClaudeArgsListReplacesTheCurrentOne() throws {
    let (sbd, s) = try stoppedSession(env: [:])
    try sbd.restart(setting: "claudeArgs", to: ["--debug"])

    try sbd.sb("send", s.id, "again")
    try sbd.waitFor(s.id, "the resumed reply") { $0.lastReply == "Done: again" }

    let args = try sbd.launchArguments(s.id)
    #expect(args.contains("--resume"), "\(args)")
    #expect(!args.contains("--debug"), "\(args)")
  }

  @Test func aSessionThatStartsAfterTheChangeGetsTheCurrentClaudeArgs() throws {
    let sbd = try Instance(config: ["claudeArgs": ["--verbose"]])
    try sbd.restart(setting: "claudeArgs", to: ["--debug"])

    let s = try sbd.idleSession()

    let args = try sbd.launchArguments(s.id)
    #expect(args.contains("--debug"), "\(args)")
    #expect(!args.contains("--verbose"), "\(args)")
  }

  /// A headless run passes the options of the session's own launch (`ScheduleHeadlessTests`), so it passes the
  /// saved claudeArgs too.
  @Test func aHeadlessRunOfASessionWithASnapshotPassesTheSavedClaudeArgs() throws {
    let headless = ScheduleHeadlessTests()
    let (sbd, s) = try stoppedSession(env: [:], claudeArgs: ["--verbose"])
    try sbd.restart(setting: "claudeArgs", to: ["--debug"])
    let made = try headless.addHeadless(sbd, s.id)

    try headless.runNow(sbd, s.id, made.id)

    let run = try headless.stubRun(sbd, made.id)
    #expect(run.options.contains("--verbose"), "\(run)")
    #expect(!run.options.contains("--debug"), "\(run)")
  }

  // MARK: Code Mode

  /// The reported case: Code Mode came from config.env, the user turned it off, and every resume of a session that
  /// started with it failed.
  @Test func aCodeModeSessionResumesAfterTheKeyIsDeleted() throws {
    let (sbd, s) = try stoppedSession(env: [codeMode: "1"])
    try failResumesWithout(sbd, codeMode)
    try restart(sbd, env: [:])
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("send", s.id, "again")

    try sbd.waitFor(s.id, "the resumed reply", timeout: 20) { $0.lastReply == "Done: again" }
    #expect(try sbd.events(s.id, after: mark).contains { $0.kind == "SessionStart" })
  }

  // MARK: A resume that claude refuses for Code Mode

  /// The resumes of the conversation that the stub ran, oldest first.
  func resumes(_ sbd: Instance, _ s: SessionSummary) -> [String] {
    sbd.stubArgs().filter { $0.hasPrefix("--resume \(s.claudeSessionId) ") }
  }

  /// The prompts that claude read in the session after the event `mark`.
  func prompts(_ sbd: Instance, _ id: String, after mark: Int64) throws -> [String] {
    try sbd.events(id, after: mark).filter { $0.kind == "UserPromptSubmit" }.compactMap { $0.data["prompt"]?.string }
  }

  /// The `code_mode_refused` events of the session after the event `mark`.
  func refusals(_ sbd: Instance, _ id: String, after mark: Int64) throws -> [Event] {
    try sbd.events(id, after: mark).filter { $0.kind == "code_mode_refused" }
  }

  /// The folder that the stub reads as the session's account: its CLAUDE_CONFIG_DIR, or `claude` in the home. The
  /// test writes into the folder, so it refuses a folder outside the instance's home, such as a real account that a
  /// login profile picks.
  func accountFolder(_ sbd: Instance, _ s: SessionSummary) throws -> String {
    let call = try #require(sbd.stubCalls().last { $0.args.contains(s.claudeSessionId) })
    let folder = call.account.isEmpty ? "\(sbd.home.path)/claude" : call.account
    func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
    try #require(
      resolved(folder).hasPrefix("\(resolved(sbd.home.path))/"),
      "the stub's account \(folder) is outside the test's home")
    return folder
  }

  /// The reported case's first half: claude refuses the resume, so sbd resumes again with Code Mode on. The message
  /// that the refused launch carried arrives once.
  @Test func aResumeThatClaudeRefusesForCodeModeResumesWithCodeModeOn() throws {
    let (sbd, s) = try stoppedSession(env: [:])
    try failResumesWithout(sbd, codeMode)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("send", s.id, "again")

    try sbd.waitFor(s.id, "the resumed reply", timeout: 30) { $0.lastReply == "Done: again" }
    #expect(resumes(sbd, s).count == 2, "\(sbd.stubArgs())")
    let refused = try refusals(sbd, s.id, after: mark)
    #expect(refused.map { $0.data["cause"]?.string } == ["off"], "\(refused)")
    #expect(refused.map { $0.data["retry"]?.bool } == [true], "\(refused)")
    #expect(try prompts(sbd, s.id, after: mark) == ["again"])
  }

  /// The retry's claude gets the variable at 1, and sbd's `--settings` file sets it to 1 too, so neither the pane's
  /// environment nor the settings file that sbd passes turns Code Mode off.
  @Test func theRetryTurnsCodeModeOnInClaudesEnvironmentAndInSbdsSettings() throws {
    let (sbd, s) = try stoppedSession(env: [:])
    try failResumesWithout(sbd, codeMode)

    #expect(try resumedEnv(sbd, s.id)[codeMode] == "1")
    let settings = try String(contentsOfFile: "\(sbd.home.path)/sessions/\(s.id)/claude-settings.json", encoding: .utf8)
    #expect(JSON.parse(settings)?["env"]?[codeMode]?.string == "1", "\(settings)")
  }

  /// config.env's 0 reaches the pane, which turns Code Mode off in claude's environment. The retry's 1 wins over it.
  @Test func aRetryResumesAConversationThatConfigEnvTurnsOff() throws {
    let (sbd, s) = try stoppedSession(env: [codeMode: "1"])
    try failResumesWithout(sbd, codeMode)
    try restart(sbd, env: [codeMode: "0"])
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("send", s.id, "again")

    try sbd.waitFor(s.id, "the resumed reply", timeout: 30) { $0.lastReply == "Done: again" }
    #expect(try refusals(sbd, s.id, after: mark).map { $0.data["cause"]?.string } == ["shell"])
  }

  /// sbd keeps Code Mode on for the conversation, so a later resume doesn't fail first, also after sbd restarts.
  @Test func aLaterResumeStartsWithCodeModeOn() throws {
    let (sbd, s) = try stoppedSession(env: [:])
    try failResumesWithout(sbd, codeMode)
    try sbd.sb("send", s.id, "again")
    try sbd.waitFor(s.id, "the resumed reply", timeout: 30) { $0.lastReply == "Done: again" }
    try sbd.stop(s.id)
    sbd.stopSbd()
    try sbd.startSbd()
    let before = resumes(sbd, s).count
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("send", s.id, "once more")

    try sbd.waitFor(s.id, "the next reply", timeout: 30) { $0.lastReply == "Done: once more" }
    #expect(resumes(sbd, s).count == before + 1, "\(sbd.stubArgs())")
    #expect(try refusals(sbd, s.id, after: mark).isEmpty)
    #expect(try prompts(sbd, s.id, after: mark) == ["once more"])
  }

  /// A new conversation didn't start in Code Mode, so its launches leave Code Mode as config.env has it.
  @Test func aNewConversationClearsCodeMode() throws {
    let (sbd, s) = try stoppedSession(env: [:])
    try failResumesWithout(sbd, codeMode)
    try sbd.sb("send", s.id, "again")
    try sbd.waitFor(s.id, "the resumed reply", timeout: 30) { $0.lastReply == "Done: again" }
    try sbd.stop(s.id)
    let transcript = try #require(Transcript.find(s.claudeSessionId, account: sbd.inheritedAccount!, cwd: s.cwd))
    try FileManager.default.removeItem(atPath: transcript)

    #expect(try resumedEnv(sbd, s.id)[codeMode] == nil)
    let launch = try #require(sbd.stubArgs().last { $0.contains(s.claudeSessionId) })
    #expect(launch.hasPrefix("--session-id \(s.claudeSessionId) "), "\(launch)")
    let folder = "\(sbd.home.path)/sessions/\(s.id)"
    let launcher = try String(contentsOfFile: "\(folder)/claude.sh", encoding: .utf8)
    #expect(!launcher.contains(codeMode), "\(launcher)")
    let settings = try String(contentsOfFile: "\(folder)/claude-settings.json", encoding: .utf8)
    #expect(JSON.parse(settings)?["env"] == nil, "\(settings)")
    let r = try sbd.sqlite(
      "SELECT coalesce(json_extract(json, '$.codeMode'), 'none') FROM sessions WHERE id = '\(s.id)'")
    #expect(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "none", "\(r.stdout)")
  }

  /// `/clear` in the pane starts another conversation, which didn't start in Code Mode, so its resumes leave Code Mode
  /// as config.env has it.
  @Test func aConversationThatThePaneSwitchesToClearsCodeMode() throws {
    let (sbd, s) = try stoppedSession(env: [:])
    try failResumesWithout(sbd, codeMode)
    try sbd.sb("send", s.id, "again")
    try sbd.waitFor(s.id, "the resumed reply", timeout: 30) { $0.lastReply == "Done: again" }
    let query = "SELECT coalesce(json_extract(json, '$.codeMode'), 'none') FROM sessions WHERE id = '\(s.id)'"
    try #require(try sbd.sqlite(query).stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "1")
    let next = UUID().uuidString.lowercased()

    try sbd.sb("send", s.id, "clear \(next)")

    try sbd.waitFor(s.id, "the new conversation") { $0.claudeSessionId == next }
    let r = try sbd.sqlite(query)
    #expect(r.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "none", "\(r.stdout)")
  }

  /// The account's settings.json turns Code Mode off, which no environment or `--settings` file of sbd overrides. sbd
  /// retries once, then the session is Needs you with the reason, and the message waits in the queue. Once the user
  /// removes the value, the next message delivers both.
  @Test func aRefusalThatTheRetryCantFixIsNeedsYouAndKeepsTheMessage() throws {
    let (sbd, s) = try stoppedSession(env: [:])
    try failResumesWithout(sbd, codeMode)
    let userSettings = "\(try accountFolder(sbd, s))/settings.json"
    try #"{"env":{"\#(codeMode)":"0"}}"#.write(toFile: userSettings, atomically: true, encoding: .utf8)
    let mark = try sbd.lastEventId(s.id)

    try sbd.sb("send", s.id, "again")

    try sbd.waitFor(s.id, "the refusal's reason", timeout: 30) {
      $0.state == .needsYou && $0.reason.contains("settings.json")
    }
    let item = try #require(try sbd.get(s.id).triage)
    #expect(item.summary.contains(codeMode), "\(item)")
    #expect(resumes(sbd, s).count == 2, "\(sbd.stubArgs())")
    #expect(try refusals(sbd, s.id, after: mark).map { $0.data["retry"]?.bool } == [true, false])
    #expect(!(try sbd.events(s.id, after: mark).contains { $0.kind == "SessionStart" }))

    try FileManager.default.removeItem(atPath: userSettings)
    try sbd.sb("send", s.id, "next")

    try sbd.waitFor(s.id, "the reply to the second message", timeout: 30) { $0.lastReply == "Done: next" }
    #expect(try prompts(sbd, s.id, after: mark) == ["again", "next"])
  }

  /// A Manager conversation gets the same refusal, and the Inbox lists its rule item until the next reply (#647).
  @Test func aManagerConversationThatClaudeRefusesForCodeModeIsInTriage() throws {
    let sbd = try Instance(config: ["env": .object([:])])
    let c = try idleConversation(sbd)
    try sbd.stop(c.id)
    try failResumesWithout(sbd, codeMode)
    let userSettings = "\(try accountFolder(sbd, c))/settings.json"
    try #"{"env":{"\#(codeMode)":"0"}}"#.write(toFile: userSettings, atomically: true, encoding: .utf8)

    try sbd.sb("send", c.id, "again")

    try sbd.waitFor(c.id, "the refusal's reason", timeout: 30) {
      $0.state == .needsYou && $0.reason.contains("settings.json")
    }
    let refused = try #require(try sbd.triage().first { $0.id == c.id }, "sb triage doesn't list the conversation")
    let item = try #require(refused.triage)
    #expect(item.source == .rule)
    #expect(item.summary.contains(codeMode), "\(item)")
    #expect(refused.claudeBlocked == true)

    try FileManager.default.removeItem(atPath: userSettings)
    try sbd.sb("send", c.id, "next")

    let replied = try sbd.waitFor(c.id, "the reply to the second message", timeout: 30) { $0.lastReply == "Done: next" }
    #expect(replied.claudeBlocked == nil)
    #expect(!(try sbd.triage().contains { $0.id == c.id }))
  }
}
