import CryptoKit
import Foundation
import Testing

@testable import SwitchboardCore

/// One rollout line of `type` with `payload`, written at `time`.
private func line(_ type: String, _ payload: JSON, at time: String = "2026-12-02T10:00:00.000Z") -> String {
  JSON.object(["timestamp": .string(time), "type": .string(type), "payload": payload]).text
}

private func eventMsg(_ payload: JSON, at time: String = "2026-12-02T10:00:00.000Z") -> String {
  line("event_msg", payload, at: time)
}

/// A message in the form of Codex 0.172, which wraps it in an `item_completed` event.
private func item(_ type: String, _ text: String, at time: String = "2026-12-02T10:00:00.000Z") -> String {
  eventMsg(
    [
      "type": "item_completed", "item": ["type": .string(type), "content": [["type": "Text", "text": .string(text)]]],
    ], at: time)
}

/// A local machine whose reads lack the last byte of what a caller asked for.
private struct ShortRead: ForwardingMachine {
  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    LocalMachine().read(path, from: offset, count: count.map { $0 - 1 })
  }
}

private func rollout(_ lines: [String]) throws -> CodexRollout {
  let path = "\(try tempFolder())/rollout-2026-12-02T10-00-00-t1.jsonl"
  try (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
  return CodexRollout(path: path, machine: LocalMachine())
}

private let oldForm = [
  eventMsg(["type": "user_message", "message": "fix the bug"], at: "2026-12-02T10:00:00.000Z"),
  eventMsg(["type": "agent_message", "message": "Looking"], at: "2026-12-02T10:00:01.000Z"),
  eventMsg(["type": "token_count", "info": .null], at: "2026-12-02T10:00:02.000Z"),
  eventMsg(["type": "agent_message", "message": "Fixed it"], at: "2026-12-02T10:00:03.000Z"),
  eventMsg(["type": "task_complete", "last_agent_message": "Fixed it"], at: "2026-12-02T10:00:04.000Z"),
]

private let newForm = [
  item("UserMessage", "fix the bug", at: "2026-12-02T10:00:00.000Z"),
  line("response_item", ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "x"]]]),
  item("AgentMessage", "Fixed it", at: "2026-12-02T10:00:03.000Z"),
  eventMsg(["type": "task_complete", "last_agent_message": "Fixed it"], at: "2026-12-02T10:00:04.000Z"),
]

@Suite struct CodexRolloutMessages {
  @Test func theOldFormGivesThePromptAndEachReplyInOrder() throws {
    let messages = try rollout(oldForm).messages(limit: 10, mark: nil)

    #expect(messages.map(\.role) == [.user, .assistant, .assistant])
    #expect(messages.map(\.text) == ["fix the bug", "Looking", "Fixed it"])
  }

  @Test func theNewFormReadsItemCompletedAndSkipsResponseItems() throws {
    let messages = try rollout(newForm).messages(limit: 10, mark: nil)

    #expect(messages.map(\.text) == ["fix the bug", "Fixed it"])
    #expect(messages.map(\.role) == [.user, .assistant])
  }

  @Test func theLimitKeepsTheNewestMessages() throws {
    let messages = try rollout(oldForm).messages(limit: 2, mark: nil)

    #expect(messages.map(\.text) == ["Looking", "Fixed it"])
  }

  @Test func aMarkReadsBackToTheSentPromptAndMarksIt() throws {
    let mark = SentMark(sent: 7, conversation: "t1", from: 0, before: nil, text: "fix the bug")

    let messages = try rollout(oldForm).messages(limit: 1, mark: mark)

    #expect(messages.map(\.text) == ["fix the bug", "Looking", "Fixed it"])
    #expect(messages.map(\.sent) == [7, nil, nil])
  }

  @Test func aMarkThatStartsAfterThePromptMarksNothing() throws {
    let r = try rollout(oldForm)
    let from = try #require(LocalMachine().size(r.path)) - 1
    let mark = SentMark(sent: 7, conversation: "t1", from: from, before: nil, text: "fix the bug")

    #expect(r.messages(limit: 10, mark: mark).allSatisfy { $0.sent == nil })
  }

  @Test func aMessageCarriesItsLinesTime() throws {
    let messages = try rollout(oldForm).messages(limit: 1, mark: nil)

    #expect(messages.first?.t == Transcript.milliseconds("2026-12-02T10:00:03.000Z"))
  }

  @Test(arguments: [oldForm, newForm])
  func thePromptCountsAsAUserMessage(_ lines: [String]) throws {
    let r = try rollout(lines)

    #expect(r.hasUserMessage(holding: "fix the bug", from: 0))
    #expect(!r.hasUserMessage(holding: "Fixed it", from: 0))
  }

  @Test(arguments: [oldForm, newForm]) func theUserMessagesComeWithTheByteWhereEachLineStarts(_ lines: [String]) throws
  {
    let turn = lines.joined(separator: "\n") + "\n"
    let r = try rollout(lines + lines)
    let second = UInt64(turn.utf8.count)
    let t = Transcript.milliseconds("2026-12-02T10:00:00.000Z")

    let all = try #require(r.userMessages(from: 0, before: second * 2))

    #expect(all == [0, second].map { CodexRollout.UserMessage(text: "fix the bug", start: $0, t: t) })
    #expect(r.userMessages(from: 1, before: second * 2)?.map(\.start) == [second])
    #expect(r.userMessages(from: 0, before: second)?.map(\.start) == [0])
    #expect(r.userMessages(from: second, before: second) == [])
    #expect(CodexRollout(path: r.path + ".missing", machine: LocalMachine()).userMessages(from: 0, before: 9) == nil)
  }

  /// A read of fewer bytes than the range did not look at every message in it.
  @Test func aShortReadOfTheUserMessagesFails() throws {
    let r = try rollout(oldForm)
    let short = CodexRollout(path: r.path, machine: ShortRead())
    let size = UInt64((oldForm.joined(separator: "\n") + "\n").utf8.count)

    #expect(r.userMessages(from: 0, before: size)?.count == 1)
    #expect(short.userMessages(from: 0, before: size) == nil)
  }

  /// A prompt in another terminal can hold the text that sbd sent, so only the whole message matches.
  @Test(arguments: [oldForm, newForm])
  func aPromptThatOnlyHoldsTheTextIsNoMatch(_ lines: [String]) throws {
    let r = try rollout(lines)

    #expect(!r.hasUserMessage(holding: "fix", from: 0))
    #expect(r.hasUserMessage(holding: "  fix the bug\n", from: 0))
  }

  @Test(arguments: [oldForm, newForm])
  func theTailsReplyIsTheTurnsLastMessage(_ lines: [String]) throws {
    let tail = try rollout(lines).tail()

    #expect(tail.lastReply == "Fixed it")
    #expect(tail.lastActivity == Transcript.milliseconds("2026-12-02T10:00:04.000Z"))
  }

  @Test func aTurnStillRunningGivesItsNewestAgentMessage() throws {
    let tail = try rollout(Array(oldForm.prefix(2))).tail()

    #expect(tail.lastReply == "Looking")
  }

  @Test func theContextIsTheAgentsMessagesNewestLast() throws {
    let context = try rollout(oldForm).context(anchor: .end, steps: 5)

    #expect(context.anchored)
    #expect(context.steps.map(\.text) == ["Looking", "Fixed it"])
  }

  /// `steps` counts the steps before the anchor, as Claude's `ItemContext` does.
  @Test(arguments: [TranscriptAnchor.reply("B"), .end])
  func theContextHoldsTheAnchorAndTheStepsBeforeIt(_ anchor: TranscriptAnchor) throws {
    let messages = ["A", "B"].map { eventMsg(["type": "agent_message", "message": .string($0)]) }

    let context = try rollout(messages).context(anchor: anchor, steps: 1)

    #expect(context.anchored)
    #expect(context.steps.map(\.text) == ["A", "B"])
    #expect(!context.more)
  }

  @Test func aStepBeyondTheCountIsMore() throws {
    let messages = ["A", "B", "C"].map { eventMsg(["type": "agent_message", "message": .string($0)]) }

    let context = try rollout(messages).context(anchor: .reply("C"), steps: 1)

    #expect(context.steps.map(\.text) == ["B", "C"])
    #expect(context.more)
  }
}

/// A `session_meta` line.
private func meta(
  id: String = "t1", cwd: String = "/repo", originator: String = "codex-tui", source: JSON = "cli",
  parent: JSON = .null
) -> Data {
  Data(
    line(
      "session_meta",
      [
        "id": .string(id), "timestamp": "2026-12-02T10:00:00.000Z", "cwd": .string(cwd),
        "originator": .string(originator), "source": source, "parent_thread_id": parent,
      ]
    ).utf8)
}

@Suite struct CodexThreadMeta {
  @Test func theInteractiveCLIsThreadIsTUI() throws {
    let m = try #require(CodexRollout.meta(meta(), path: "/p"))

    #expect(m == CodexRollout.Meta(id: "t1", path: "/p", started: 1_796_205_600_000, cwd: "/repo", isTUI: true))
  }

  @Test func execIsNotTUI() throws {
    #expect(try #require(CodexRollout.meta(meta(originator: "codex_exec", source: "exec"), path: "/p")).isTUI == false)
  }

  @Test func anIDEIsNotTUI() throws {
    #expect(try #require(CodexRollout.meta(meta(source: "vscode"), path: "/p")).isTUI == false)
  }

  @Test func theReviewerIsNotTUI() throws {
    let guardian = meta(source: ["subagent": ["other": "guardian"]], parent: "t0")

    #expect(try #require(CodexRollout.meta(guardian, path: "/p")).isTUI == false)
  }

  @Test func aLineThatIsNotSessionMetaIsNoThread() {
    #expect(CodexRollout.meta(Data(eventMsg(["type": "user_message", "message": "x"]).utf8), path: "/p") == nil)
  }

  @Test func theNameGivesTheLocalStartTime() throws {
    let started = try #require(CodexRollout.startTime("rollout-2026-12-02T10-00-05-0199aa.jsonl"))
    var c = DateComponents(year: 2026, month: 12, day: 2, hour: 10, minute: 0, second: 5)
    c.timeZone = .current

    #expect(started == Int64(try #require(Calendar(identifier: .gregorian).date(from: c)).timeIntervalSince1970 * 1000))
  }

  @Test func theScanListsOnlyThreadsThatStartedSinceTheLaunch() throws {
    let home = try tempFolder()
    let since = Transcript.milliseconds("2026-12-02T10:00:00.000Z")!
    for folder in CodexRollout.dayFolders(home: home, from: since, to: since) {
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      for (id, time) in [("old", "2026-12-02T09:58:00.000Z"), ("new", "2026-12-02T10:00:01.000Z")] {
        let text = line(
          "session_meta",
          ["id": .string(id), "timestamp": .string(time), "cwd": "/repo", "originator": "codex-tui", "source": "cli"])
        try (text + "\n").write(toFile: "\(folder)/rollout-x-\(id).jsonl", atomically: true, encoding: .utf8)
      }
    }

    var cache = CodexRollout.ScanCache()
    let threads = CodexRollout.threads(home: home, since: since, now: since + 1000, on: LocalMachine(), cache: &cache)

    #expect(threads.map(\.id) == ["new"])
  }
}

private func untrusted(_ toml: String) throws -> [String] { try CodexConfig.read(toml).untrustedProjects }

@Suite struct CodexUntrustedProjects {
  @Test(arguments: [
    "[projects.\"/repo\"]\ntrust_level = \"untrusted\"",
    "[projects.'/repo']\ntrust_level = 'untrusted'",
    "projects.\"/repo\".trust_level = \"untrusted\"",
    "projects = { \"/repo\" = { trust_level = \"untrusted\" } }",
    "[projects]\n\"/repo\" = { trust_level = \"untrusted\" }",
    "[projects]\n\"/repo\".trust_level = \"untrusted\"",
    "[projects.\"/repo\"] # mine\r\ntrust_level = \"untrusted\" # for now\r\n",
    "[[profiles]]\nname = \"x\"\n[projects.\"/repo\"]\ntrust_level = \"untrusted\"",
    "[projects.\"/repo\"]\ntrust_level = \"\"\"untrusted\"\"\"",
    "[projects.\"/repo\"]\ntrust_level = \"\"\"\nuntrusted\"\"\"",
    "[projects.\"/repo\"]\ntrust_level = '''untrusted'''",
    "[projects.\"/repo\"]\ntrust_level = '''\nuntrusted'''",
    "[projects.\"/repo\"]\ntrust_level = \"\"\"un\\\n    trusted\"\"\"",
    "[projects.\"/repo\"]\ntrust_level = \"\\U00000075ntrusted\"",
    "[projects.\"\\u002Frepo\"]\ntrust_level = \"untrusted\"",
    "projects = { \"/repo\" = { note = [1, { a = \"}\" }], trust_level = \"untrusted\" } }",
    "projects = {\n  \"/repo\" = { trust_level = \"untrusted\" },\n}",
  ])
  func eachFormOfTheKeyIsRead(_ toml: String) throws {
    #expect(try untrusted(toml) == ["/repo"])
  }

  @Test(arguments: [
    "[projects.\"/repo\"]\ntrust_level = \"trusted\"", "[projects.\"/repo\"]\ntrust_level = \"\"\"trusted\"\"\"",
  ])
  func aTrustedProjectIsNotListed(_ toml: String) throws {
    #expect(try untrusted(toml).isEmpty)
  }

  /// Codex refuses such a config, so the value can't make sbd's trust safe.
  @Test(arguments: ["1", "true", "[\"trusted\"]", "{ level = \"trusted\" }", "\"Trusted\""])
  func aValueOtherThanTrustedCounts(_ value: String) throws {
    #expect(try untrusted("[projects.\"/repo\"]\ntrust_level = \(value)") == ["/repo"])
  }

  @Test func anUntrustedValueUnderAnotherKeyIsNotListed() throws {
    #expect(try untrusted("[other.\"/repo\"]\ntrust_level = \"untrusted\"").isEmpty)
  }

  @Test func aTableHeaderInsideAMultiLineStringIsSkipped() throws {
    let toml = "note = \"\"\"\n[projects.\"/repo\"]\n\"\"\"\ntrust_level = \"untrusted\""

    #expect(try untrusted(toml).isEmpty)
  }

  @Test func aPathWithAnEscapedQuoteKeepsIt() throws {
    #expect(try untrusted(#"projects."/a\"b".trust_level = "untrusted""#) == [#"/a"b"#])
  }

  /// The other kinds of value read, so they leave the keys after them readable.
  @Test func aConfigWithEachKindOfValueReads() throws {
    let toml = """
      model = "gpt-5"
      notify = [
        "say", # a comment
        "done",
      ]
      started = 1979-05-27 07:32:00Z
      day = 1979-05-27
      ratio = -0.5e3
      count = 0xff
      on = false
      empty = ""
      literal = 'C:\\Users'
      [mcp_servers.docs]
      command = "npx"
      args = ["-y", "docs", ]
      env = { KEY = "v", "OTHER" = 'w' }
      [projects."/repo"]
      trust_level = "untrusted"
      """

    let reading = try CodexConfig.read(toml)

    #expect(reading.untrustedProjects == ["/repo"])
    #expect(!reading.definesProfile)
  }

  @Test(arguments: [
    "[projects.\"/repo\"]\ntrust_level = 'untrusted",
    "[projects.\"/repo\"]\ntrust_level = \"untrusted\" extra",
    "note = \"\"\"\nnever closed\n[projects.\"/repo\"]\ntrust_level = \"trusted\"",
    "[projects.\"/repo\"\ntrust_level = \"trusted\"",
    "projects = { \"/repo\" = { trust_level = \"trusted\" }",
    "trust_level = \"\\q\"",
  ])
  func aConfigThatDoesNotReadThrows(_ toml: String) {
    #expect(throws: CodexConfig.Unreadable.self) { try CodexConfig.read(toml) }
  }

  @Test func theErrorNamesTheLine() {
    let error = #expect(throws: CodexConfig.Unreadable.self) { try CodexConfig.read("a = 1\nb = 'x") }
    #expect(error?.line == 2)
  }
}

/// The launch's `-c permissions={sb=…}` merges into an `sb` profile that the account's config defines.
@Suite struct CodexPermissionProfile {
  @Test(arguments: [
    "[permissions.sb.network.unix_sockets]\n\"/tmp/cache.sock\" = \"allow\"",
    "[permissions.sb.network.unix_sockets]\n",
    "[permissions.\"sb\"]",
    "permissions.sb.network.enabled = true",
    "permissions = { sb = { extends = \":workspace\" } }",
    "[permissions]\nsb = {}",
    "[permissions]\nsb.network.dangerously_allow_all_unix_sockets = true",
  ])
  func eachFormOfTheProfileIsFound(_ toml: String) throws {
    #expect(try CodexConfig.read(toml).definesProfile)
  }

  @Test(arguments: ["[permissions.other]\nextends = \":workspace\"", "default_permissions = \"sb\"", "[sb]\nx = 1"])
  func anotherProfileOrKeyIsNotTheProfile(_ toml: String) throws {
    #expect(try !CodexConfig.read(toml).definesProfile)
  }
}

/// `project_root_markers` decides which project configs Codex loads.
@Suite struct CodexProjectRootMarkers {
  @Test func aListOfStringsIsRead() throws {
    let toml = "project_root_markers = [\".git\", 'package.json']"

    #expect(try CodexConfig.read(toml).projectRootMarkers == [".git", "package.json"])
  }

  @Test func anEmptyListIsRead() throws {
    #expect(try CodexConfig.read("project_root_markers = []").projectRootMarkers == [])
  }

  @Test(arguments: [
    "model = \"gpt-5\"", "project_root_markers = 1", "project_root_markers = [1]",
    "project_root_markers = [\".git\", [\"x\"]]", "[tui]\nproject_root_markers = [\".git\"]",
  ])
  func aMissingKeyOrAnotherValueIsNil(_ toml: String) throws {
    #expect(try CodexConfig.read(toml).projectRootMarkers == nil)
  }
}

/// Codex names a reverted thread's rollout `rollout-<time>-<thread id>_<rollout id>.jsonl`.
@Suite struct CodexRolloutNames {
  static let thread = "0199aaaa-bbbb-7ccc-8ddd-eeeeeeeeeeee"
  static let revision = "0199ffff-bbbb-7ccc-8ddd-eeeeeeeeeeee"
  static let stamp = "rollout-2026-12-02T10-00-00-"

  @Test(arguments: ["", "_\(CodexRolloutNames.revision)"])
  func aRolloutOfTheThreadIsItsFile(_ suffix: String) {
    #expect(CodexRollout.isFile("/d/\(Self.stamp)\(Self.thread)\(suffix).jsonl", of: Self.thread))
  }

  @Test(arguments: ["_notauuid", "_", "x", "_\(CodexRolloutNames.revision)_\(CodexRolloutNames.revision)"])
  func aNameWithAnotherEndIsNot(_ suffix: String) {
    #expect(!CodexRollout.isFile("/d/\(Self.stamp)\(Self.thread)\(suffix).jsonl", of: Self.thread))
  }

  @Test func anotherThreadsRevisionIsNot() {
    #expect(!CodexRollout.isFile("/d/\(Self.stamp)\(Self.revision)_\(Self.thread).jsonl", of: Self.thread))
  }

  /// A day folder of a temporary account, with an empty file of each name.
  private func account(holding names: [String]) throws -> (home: String, day: String) {
    let home = try tempFolder()
    let day = "\(home)/sessions/2026/12/02"
    try FileManager.default.createDirectory(atPath: day, withIntermediateDirectories: true)
    for name in names { FileManager.default.createFile(atPath: "\(day)/\(name)", contents: nil) }
    return (home, day)
  }

  @Test func theCompressedRolloutOfARevertedThreadIsAnArchive() throws {
    let (home, _) = try account(holding: ["\(Self.stamp)\(Self.thread)_\(Self.revision).jsonl.zst"])

    #expect(CodexRollout.hasArchive(Self.thread, named: nil, account: home, on: LocalMachine()))
  }

  @Test func theCompressedNamedRolloutOfARevertedThreadIsAnArchive() throws {
    let elsewhere = try tempFolder()
    let named = "\(elsewhere)/\(Self.stamp)\(Self.thread)_\(Self.revision).jsonl"
    FileManager.default.createFile(atPath: named + ".zst", contents: nil)

    #expect(CodexRollout.hasArchive(Self.thread, named: named, account: try tempFolder(), on: LocalMachine()))
  }

  @Test func theRolloutOfARevertedThreadIsFound() throws {
    let name = "\(Self.stamp)\(Self.thread)_\(Self.revision).jsonl"
    let (home, day) = try account(holding: [name])

    #expect(CodexRollout.find(Self.thread, account: home, cwd: "/", on: LocalMachine())?.path == "\(day)/\(name)")
  }
}

@Suite struct CodexLaunchWords {
  private func launch(
    thread: String? = nil, reviewer: Bool = false, instructions: String? = nil, model: String? = nil,
    prompt: String? = nil
  ) -> [String] {
    CodexLaunch(
      thread: thread, hookCommand: "'/bin/sb' hook", project: "/repo", socket: "/sb/sbd.sock", reviewer: reviewer,
      instructions: instructions, model: model, prompt: prompt
    ).words
  }

  /// The value of the last `-c developer_instructions=`, as the TOML basic string reads.
  private func instructions(_ words: [String]) -> String? {
    let key = "developer_instructions="
    return words.last { $0.hasPrefix(key) }.flatMap { JSON.parse(String($0.dropFirst(key.count)))?.string }
  }

  @Test func theInstructionsPassAsATOMLStringBeforeThePrompt() throws {
    let text = "Say \"hi\" to C:\\tmp/é\n\tthen stop.\u{7F}"

    let words = launch(instructions: text, prompt: "go")

    #expect(instructions(words) == text)
    let at = try #require(words.firstIndex { $0.hasPrefix("developer_instructions=") })
    #expect(at < words.firstIndex(of: "--")!)
    #expect(!words[at].contains("\u{7F}"), "TOML requires DEL escaped")
  }

  @Test func noInstructionsPassNoWord() {
    #expect(!launch(instructions: "").contains { $0.hasPrefix("developer_instructions") })
    #expect(!launch().contains { $0.hasPrefix("developer_instructions") })
  }

  @Test func aResumeStartsWithTheThread() {
    let thread = "0197a3c2-5b1e-7c4a-9d2f-3e8b6a1c4d70"
    #expect(Array(launch(thread: thread).prefix(3)) == ["resume", thread, "--no-daemon"])
  }

  @Test func aThreadThatIsNotAUUIDPassesNoResume() {
    #expect(Array(launch(thread: "--dangerously-bypass-approvals-and-sandbox").prefix(1)) == ["--no-daemon"])
  }

  @Test func aNewThreadPassesNoResume() {
    #expect(launch().first == "--no-daemon")
  }

  @Test func thePromptFollowsADoubleDashAtTheEnd() {
    #expect(Array(launch(model: "gpt-5", prompt: "-x").suffix(4)) == ["-m", "gpt-5", "--", "-x"])
  }

  @Test func anEmptyPromptOrModelPassesNoWord() {
    let words = launch(model: "", prompt: "")

    #expect(!words.contains("--") && !words.contains("-m"))
  }

  @Test func onlyTheReviewerPassesApproveForMe() {
    #expect(launch(reviewer: true).contains("--approve-for-me"))
    #expect(!launch().contains("--approve-for-me"))
  }

  @Test func eachHookHasTheTrustedHashOfItsOwnTable() throws {
    let words = launch()
    let state = try #require(words.first { $0.hasPrefix("hooks.state=") })
    for hook in CodexHook.switchboard(command: "'/bin/sb' hook") {
      #expect(words.contains("hooks.\(hook.event)=\(hook.table)"))
      #expect(state.contains("\"\(hook.key)\"={trusted_hash=\"\(hook.trustedHash)\"}"))
    }
  }

  @Test func theHashIsSHA256OfTheSortedCompactIdentity() {
    let hook = CodexHook(event: "SessionStart", command: "sb hook", timeout: 30)

    #expect(hook.label == "session_start")
    #expect(hook.key == "/<session-flags>/config.toml:session_start:0:0")
    #expect(
      hook.trustedHash
        == "sha256:"
        + sha256(
          #"{"event_name":"session_start","hooks":[{"async":false,"command":"sb hook","timeout":30,"type":"command"}]}"#
        ))
  }

  /// `SessionFacts` counts a running subagent from these events.
  @Test func theSubagentEventsHaveTrustedHooks() throws {
    let words = launch()
    let state = try #require(words.first { $0.hasPrefix("hooks.state=") })
    for (event, label) in [("SubagentStart", "subagent_start"), ("SubagentStop", "subagent_stop")] {
      #expect(words.contains { $0.hasPrefix("hooks.\(event)=") }, "\(words)")
      #expect(state.contains("\"/<session-flags>/config.toml:\(label):0:0\"={trusted_hash="), "\(state)")
    }
  }

  @Test func shortEventsWaitAtMostThreeSeconds() {
    for hook in CodexHook.switchboard(command: "c") where CodexHook.shortEvents.contains(hook.event) {
      #expect(hook.timeout <= 3)
    }
  }
}

private func sha256(_ text: String) -> String {
  SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

@Suite struct CodexSystemPrompt {
  @Test func claudeKeepsTheWholePrompt() {
    let settings = TriageSettings()

    #expect(settings.systemPrompt(for: .claude) == settings.systemPrompt)
    #expect(settings.systemPrompt.hasPrefix(TriageSettings.choiceGuidance))
  }

  @Test func codexGetsTheDefaultPromptWithoutAskUserQuestion() {
    let codex = TriageSettings().systemPrompt(for: .codex)

    #expect(!codex.contains("AskUserQuestion"), "\(codex)")
    #expect(codex.hasPrefix(TriageSettings.codexDecisions))
    #expect(codex.contains("sb summary set"))
  }

  @Test func aCustomPromptGetsTheCodexChoiceRule() {
    var settings = TriageSettings()
    settings.systemPrompt = "\(TriageSettings.choiceGuidance) Run the tests first."

    #expect(settings.systemPrompt(for: .codex) == "\(TriageSettings.codexChoice) Run the tests first.")
  }

  @Test func aCustomPromptWithoutTheChoiceRuleGoesUnchanged() {
    var settings = TriageSettings()
    settings.systemPrompt = "Run the tests first."

    #expect(settings.systemPrompt(for: .codex) == "Run the tests first.")
  }
}

/// A machine that records each path that it reads from.
private final class ReadCounter: ForwardingMachine, @unchecked Sendable {
  private let lock = NSLock()
  private var paths: [String] = []

  var reads: [String] { lock.withLock { paths } }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    lock.withLock { paths.append(path) }
    return LocalMachine().read(path, from: offset, count: count)
  }
}

@Suite struct CodexThreadScanCache {
  private func write(_ id: String, cwd: String = "/repo", source: JSON = "cli", in folder: String) throws -> String {
    let text = line(
      "session_meta",
      [
        "id": .string(id), "timestamp": "2026-12-02T10:00:01.000Z", "cwd": .string(cwd), "originator": "codex-tui",
        "source": source,
      ])
    let path = "\(folder)/rollout-x-\(id).jsonl"
    try (text + "\n").write(toFile: path, atomically: true, encoding: .utf8)
    return path
  }

  @Test func aLaterScanReadsNoRolloutThatAnEarlierScanReadWhole() throws {
    let home = try tempFolder()
    let since = Transcript.milliseconds("2026-12-02T10:00:00.000Z")!
    let folder = try #require(CodexRollout.dayFolders(home: home, from: since, to: since).first)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    _ = try write("mine", in: folder)
    _ = try write("ide", source: "vscode", in: folder)
    try "{\"type\":\"event_msg\"}\n".write(toFile: "\(folder)/rollout-x-junk.jsonl", atomically: true, encoding: .utf8)
    let machine = ReadCounter()
    var cache = CodexRollout.ScanCache()

    let first = CodexRollout.threads(home: home, since: since, now: since, on: machine, cache: &cache)
    let readsAfterFirst = machine.reads.count
    let second = CodexRollout.threads(home: home, since: since, now: since, on: machine, cache: &cache)

    #expect(readsAfterFirst == 3)
    #expect(machine.reads.count == readsAfterFirst, "\(machine.reads)")
    #expect(Set(second.map(\.id)) == Set(first.map(\.id)))
    #expect(Set(second.map(\.id)) == ["mine", "ide"])
  }

  /// Codex may have written only part of the first line, so the scan reads the rollout again until the line ends.
  @Test func aRolloutWithAnUnfinishedFirstLineIsReadAgain() throws {
    let home = try tempFolder()
    let since = Transcript.milliseconds("2026-12-02T10:00:00.000Z")!
    let folder = try #require(CodexRollout.dayFolders(home: home, from: since, to: since).first)
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let path = try write("late", in: folder)
    let whole = try String(contentsOfFile: path, encoding: .utf8)
    try String(whole.prefix(40)).write(toFile: path, atomically: true, encoding: .utf8)
    var cache = CodexRollout.ScanCache()

    #expect(CodexRollout.threads(home: home, since: since, now: since, on: LocalMachine(), cache: &cache).isEmpty)
    try whole.write(toFile: path, atomically: true, encoding: .utf8)

    #expect(
      CodexRollout.threads(home: home, since: since, now: since, on: LocalMachine(), cache: &cache).map(\.id) == [
        "late"
      ])
  }
}

@Suite struct CodexRolloutFollow {
  private func append(_ lines: [String], to rollout: CodexRollout) throws {
    let handle = try #require(FileHandle(forWritingAtPath: rollout.path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
  }

  @Test func anUnchangedRolloutIsNotReadAgain() throws {
    let first = try rollout(newForm)
    let machine = ReadCounter()
    let r = CodexRollout(path: first.path, machine: machine)
    let earlier = try #require(r.follow(nil))
    let reads = machine.reads.count

    #expect(r.follow(earlier) == earlier)
    #expect(machine.reads.count == reads)
  }

  @Test func aGrownRolloutReadsOnlyItsNewLinesAndKeepsTheReply() throws {
    let r = try rollout(newForm)
    let earlier = try #require(r.follow(nil))
    #expect(earlier.tail.lastReply == "Fixed it")
    let tool = line("response_item", ["type": "function_call_output"], at: "2026-12-02T10:00:09.000Z")
    try append([tool], to: r)

    let grown = try #require(r.follow(earlier))

    #expect(grown.tail.lastReply == "Fixed it")
    #expect(grown.tail.lastActivity == Transcript.milliseconds("2026-12-02T10:00:09.000Z"))
    #expect(grown.tail == CodexRollout(path: r.path, machine: LocalMachine()).tail())
  }

  @Test func aNewReplyAfterTheEarlierReadIsFound() throws {
    let r = try rollout(newForm)
    let earlier = try #require(r.follow(nil))
    try append(
      [eventMsg(["type": "task_complete", "last_agent_message": "Later"], at: "2026-12-02T10:00:20.000Z")], to: r)

    #expect(r.follow(earlier)?.tail.lastReply == "Later")
  }

  /// A blank reply is no reply, so the read keeps looking back for the reply before it, in a whole read and in a
  /// read of the lines that the rollout gained.
  @Test(arguments: ["", " ", " \n"])
  func aBlankReplyIsSkipped(_ blank: String) throws {
    let r = try rollout(newForm)
    let earlier = try #require(r.follow(nil))
    try append(
      [
        eventMsg(["type": "task_complete", "last_agent_message": "Tests failed."], at: "2026-12-02T10:00:20.000Z"),
        eventMsg(["type": "task_complete", "last_agent_message": .string(blank)], at: "2026-12-02T10:00:21.000Z"),
      ], to: r)

    #expect(r.follow(earlier)?.tail.lastReply == "Tests failed.")
    #expect(r.tail().lastReply == "Tests failed.")
  }

  /// A line that Codex had only begun at the earlier read is read whole at the next one.
  @Test func aLineUnfinishedAtTheEarlierReadIsReadWhenItEnds() throws {
    let r = try rollout(newForm)
    let reply = eventMsg(["type": "task_complete", "last_agent_message": "Split"], at: "2026-12-02T10:00:30.000Z")
    let cut = reply.index(reply.startIndex, offsetBy: 25)
    let handle = try #require(FileHandle(forWritingAtPath: r.path))
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(reply[..<cut].utf8))
    let earlier = try #require(r.follow(nil))
    #expect(earlier.tail.lastReply == "Fixed it")
    try handle.write(contentsOf: Data((String(reply[cut...]) + "\n").utf8))
    try handle.close()

    #expect(r.follow(earlier)?.tail.lastReply == "Split")
  }

  /// A read keeps the earlier read's turn end until the rollout gains a `task_complete` line, even when the newest
  /// reply is an agent message of a turn that still runs.
  @Test func theTurnEndMovesOnlyWithANewTaskComplete() throws {
    let r = try rollout(newForm)
    let earlier = try #require(r.follow(nil))
    let first = try #require(earlier.turnEnd)
    #expect(first.t == Transcript.milliseconds("2026-12-02T10:00:04.000Z"))
    try append(
      [
        line("response_item", ["type": "function_call_output"], at: "2026-12-02T10:00:09.000Z"),
        eventMsg(["type": "agent_message", "message": "Looking again"], at: "2026-12-02T10:00:10.000Z"),
      ], to: r)
    let running = try #require(r.follow(earlier))
    #expect(running.turnEnd == first)

    let grown = try #require(LocalMachine().size(r.path))
    try append(
      [eventMsg(["type": "task_complete", "last_agent_message": "Later"], at: "2026-12-02T10:00:20.000Z")], to: r)

    #expect(
      r.follow(running)?.turnEnd
        == CodexRollout.TurnEnd(start: grown, t: Transcript.milliseconds("2026-12-02T10:00:20.000Z")))
  }

  /// Escape ends a turn with `turn_aborted`, and Codex can write more lines after it.
  @Test func anInterruptedTurnEnds() throws {
    let aborted = eventMsg(["type": "turn_aborted", "reason": "interrupted"], at: "2026-12-02T10:00:05.000Z")
    let r = try rollout([newForm[0], aborted, eventMsg(["type": "token_count", "info": .null])])

    #expect(
      r.follow(nil)?.turnEnd
        == CodexRollout.TurnEnd(
          start: UInt64((newForm[0] + "\n").utf8.count), t: Transcript.milliseconds("2026-12-02T10:00:05.000Z")))
  }

  /// One read can reach the end of a turn and the first reply of the next turn.
  @Test func aReplyOfTheNextTurnDoesNotHideTheTurnEndBeforeIt() throws {
    let r = try rollout([item("UserMessage", "first")])
    let earlier = try #require(r.follow(nil))
    let end = try #require(LocalMachine().size(r.path))
    try append(
      [
        eventMsg(["type": "task_complete", "last_agent_message": "First done"], at: "2026-12-02T10:00:04.000Z"),
        item("UserMessage", "second", at: "2026-12-02T10:00:05.000Z"),
        item("AgentMessage", "Second reply", at: "2026-12-02T10:00:06.000Z"),
      ], to: r)

    let later = try #require(r.follow(earlier))

    #expect(later.tail.lastReply == "Second reply")
    #expect(later.turnEnd == CodexRollout.TurnEnd(start: end, t: Transcript.milliseconds("2026-12-02T10:00:04.000Z")))
  }

  @Test func aShrunkRolloutIsReadWhole() throws {
    let r = try rollout(newForm)
    let earlier = try #require(r.follow(nil))
    try (oldForm.prefix(2).joined(separator: "\n") + "\n").write(toFile: r.path, atomically: true, encoding: .utf8)

    #expect(r.follow(earlier)?.tail.lastReply == "Looking")
  }
}
