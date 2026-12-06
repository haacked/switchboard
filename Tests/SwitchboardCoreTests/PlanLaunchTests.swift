import Foundation
import SwitchboardCore
import Testing

/// A Claude session in auto mode that starts in plan mode launches in auto mode and enters plan mode with `/plan`, so
/// Claude Code keeps its auto mode classifier on in plan mode.
@Suite struct PlanLaunchTests {
  static let reportedModes: [String?] = ["plan", "default", "acceptEdits", "auto", nil]

  /// Prompts that the launch prefixes with `/plan `. They hold quotes, new lines, a slash after the start, text
  /// that reads as null or a number, and characters outside ASCII.
  static let plannable = [
    "hello", "Fix the \"cache\" bug.\nThen run the tests.", "Move /tmp files", "null", "42", "Caf\u{E9} \u{1F680}",
    "plan the work",
  ]

  func session(
    planMode: Bool? = true, autoMode: Bool? = true, manualMode: Bool? = nil, agent: Agent? = nil
  ) -> Session {
    var session = Session(id: "s1", name: "s", cwd: "/tmp", claudeSessionId: "c", created: 0)
    session.planMode = planMode
    session.autoMode = autoMode
    session.manualMode = manualMode
    session.agent = agent
    return session
  }

  // MARK: Plan mode entered from auto mode

  @Test(arguments: plannable)
  func aFirstLaunchPassesAutoAndPrefixesThePrompt(prompt: String) {
    let launch = PermissionMode.launch(session(), resume: false, lastReported: nil, prompt: prompt)

    #expect(launch.flag == "auto")
    #expect(launch.prompt == "/plan " + prompt)
  }

  @Test(arguments: plannable)
  func aFirstLaunchRecordsPlanMode(prompt: String) {
    let launch = PermissionMode.launch(session(), resume: false, lastReported: nil, prompt: prompt)

    #expect(launch.mode == "plan")
  }

  /// A first launch passes plan whatever mode claude reported, so it enters plan from auto for each one.
  @Test(arguments: reportedModes)
  func aFirstLaunchEntersPlanFromAutoWhateverWasReported(lastReported: String?) {
    let launch = PermissionMode.launch(session(), resume: false, lastReported: lastReported, prompt: "hello")

    #expect(launch.fields == expectedPlanFromAuto("hello"))
  }

  @Test func aResumeThatLastReportedPlanEntersPlanFromAuto() {
    let launch = PermissionMode.launch(session(), resume: true, lastReported: "plan", prompt: "again")

    #expect(launch.fields == expectedPlanFromAuto("again"))
  }

  @Test(arguments: [nil, Agent.claude])
  func aClaudeSessionEntersPlanFromAuto(agent: Agent?) {
    let launch = PermissionMode.launch(session(agent: agent), resume: false, lastReported: nil, prompt: "hello")

    #expect(launch.fields == expectedPlanFromAuto("hello"))
  }

  /// Claude Code runs `/plan` as a prompt: UserPromptSubmit fires, so sbd tracks a turn that comes.
  @Test func planIsNotABuiltInCommand() {
    #expect(!SlashCommand.isBuiltIn(prompt: "/plan hello"))
  }

  // MARK: Launches that keep passing plan

  /// Plan mode must not come back to auto mode in a session whose auto mode is off.
  @Test(arguments: [false, nil] as [Bool?])
  func aSessionWithoutAutoModePassesPlan(autoMode: Bool?) {
    let launch = PermissionMode.launch(session(autoMode: autoMode), resume: false, lastReported: nil, prompt: "hello")

    #expect(launch.fields == expectedPlan("hello"))
  }

  /// `setStartModes` turns auto mode off with manual mode, but a stored session can carry both.
  @Test func aSessionInManualModePassesPlanEvenWithAutoModeOn() {
    let s = session(autoMode: true, manualMode: true)

    let launch = PermissionMode.launch(s, resume: false, lastReported: nil, prompt: "hello")

    #expect(launch.fields == expectedPlan("hello"))
  }

  @Test func aManualSessionThatStillReportsPlanResumesInPlan() {
    let s = session(autoMode: true, manualMode: true)

    let launch = PermissionMode.launch(s, resume: true, lastReported: "plan", prompt: "again")

    #expect(launch.fields == expectedPlan("again"))
  }

  /// A bare `/plan` starts no turn, so sbd would wait for a turn that never comes. A prompt of only white space reads
  /// as empty.
  @Test(arguments: [nil, "", " ", "\n", " \t\n"] as [String?])
  func aLaunchWithoutAPromptPassesPlan(prompt: String?) {
    let launch = PermissionMode.launch(session(), resume: false, lastReported: nil, prompt: prompt)

    #expect(launch.fields == expectedPlan(prompt))
  }

  /// The text after `/plan ` reaches the model as a message, so a command after it would never run. A prompt that
  /// already starts with `/plan` takes the same rule, so the prefix never doubles.
  @Test(arguments: ["/go do it", "/plan hello", "/compact", "/", " /review now", "\n/go"])
  func aPromptThatStartsWithASlashPassesPlan(prompt: String) {
    let launch = PermissionMode.launch(session(), resume: false, lastReported: nil, prompt: prompt)

    #expect(launch.fields == expectedPlan(prompt))
  }

  /// Claude Code runs `/plan open` and `/plan share` as its own actions, which start no turn.
  @Test(arguments: ["open", "share", " open ", "share\n"])
  func aPromptThatIsAPlanActionPassesPlan(prompt: String) {
    let launch = PermissionMode.launch(session(), resume: false, lastReported: nil, prompt: prompt)

    #expect(launch.fields == expectedPlan(prompt))
  }

  @Test(arguments: ["open the file", "share it", "Open"])
  func aPromptThatOnlyStartsWithAPlanActionEntersPlanFromAuto(prompt: String) {
    let launch = PermissionMode.launch(session(), resume: false, lastReported: nil, prompt: prompt)

    #expect(launch.flag == "auto")
    #expect(launch.prompt == "/plan " + prompt)
  }

  @Test func aLaunchWithSlashCommandsOffPassesPlan() {
    let launch = PermissionMode.launch(
      session(), resume: false, lastReported: nil, prompt: "hello", slashCommands: false)

    #expect(launch.fields == expectedPlan("hello"))
  }

  @Test func aResumeWithASlashPromptPassesPlan() {
    let launch = PermissionMode.launch(session(), resume: true, lastReported: "plan", prompt: "/go again")

    #expect(launch.fields == expectedPlan("/go again"))
  }

  @Test(arguments: [true, false])
  func aCodexSessionPassesPlan(resume: Bool) {
    let launch = PermissionMode.launch(
      session(agent: .codex), resume: resume, lastReported: "plan", prompt: "hello")

    #expect(launch.fields == expectedPlan("hello"))
  }

  // MARK: Launches outside plan mode

  /// The session left plan mode, so the resume falls back to its auto mode with the prompt unchanged.
  @Test(arguments: reportedModes.filter { $0 != "plan" })
  func aResumeAfterLeavingPlanModeDoesNotPrefixThePrompt(lastReported: String?) {
    let launch = PermissionMode.launch(session(), resume: true, lastReported: lastReported, prompt: "again")

    #expect(launch.flag == "auto")
    #expect(launch.mode == "auto")
    #expect(launch.prompt == "again")
  }

  /// A session that the user switched into plan mode with Shift+Tab never had planMode, so nothing enters plan.
  @Test(arguments: [false, nil] as [Bool?])
  func aSessionWithoutPlanModeNeverPrefixesThePrompt(planMode: Bool?) {
    for resume in [false, true] {
      for lastReported in Self.reportedModes {
        let launch = PermissionMode.launch(
          session(planMode: planMode), resume: resume, lastReported: lastReported, prompt: "hello")

        #expect(launch.prompt == "hello", "resume \(resume), lastReported \(lastReported ?? "nil")")
      }
    }
  }

  // MARK: Every other launch matches forLaunch

  /// Every launch that does not enter plan from auto passes and records the mode of `forLaunch`, with the prompt
  /// unchanged. Each one that does passes auto, records plan, and prefixes the prompt.
  @Test(arguments: [false, true])
  func everyLaunchMatchesForLaunchUnlessItEntersPlanFromAuto(resume: Bool) {
    let flags: [Bool?] = [true, false, nil]
    let prompts: [String?] = [nil, "", "  ", "hello", "/go", " /go", "null"]
    for planMode in flags {
      for autoMode in flags {
        for manualMode in flags {
          for agent in [nil, Agent.claude, .codex] {
            for lastReported in Self.reportedModes {
              for prompt in prompts {
                let s = session(planMode: planMode, autoMode: autoMode, manualMode: manualMode, agent: agent)
                let old = PermissionMode.forLaunch(s, resume: resume, lastReported: lastReported)
                let entersFromAuto =
                  old == "plan" && agent != .codex && autoMode == true && manualMode != true
                  && prompt?.first(where: { !$0.isWhitespace }).map { $0 != "/" } == true

                let launch = PermissionMode.launch(s, resume: resume, lastReported: lastReported, prompt: prompt)

                let expected = entersFromAuto ? expectedPlanFromAuto(prompt!) : expectedSame(old, prompt)
                #expect(
                  launch.fields == expected,
                  """
                  planMode \(String(describing: planMode)), autoMode \(String(describing: autoMode)), \
                  manualMode \(String(describing: manualMode)), agent \(String(describing: agent)), \
                  lastReported \(lastReported ?? "nil"), prompt \(prompt.debugDescription)
                  """)
              }
            }
          }
        }
      }
    }
  }

  // MARK: Expected launches

  /// The flag, mode, and prompt of a launch that enters plan from auto mode.
  func expectedPlanFromAuto(_ prompt: String) -> [String?] { ["auto", "plan", "/plan " + prompt] }

  func expectedPlan(_ prompt: String?) -> [String?] { expectedSame("plan", prompt) }

  /// The flag, mode, and prompt of a launch that passes `mode` and the prompt unchanged.
  func expectedSame(_ mode: String?, _ prompt: String?) -> [String?] { [mode, mode, prompt] }
}

extension LaunchMode {
  var fields: [String?] { [flag, mode, prompt] }
}
