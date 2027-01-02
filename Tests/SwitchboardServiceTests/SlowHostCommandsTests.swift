import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// A session `s1` on a host whose file commands the test can fail or hold, one path at a time.
///
/// The service builds its own site, which has no `CallRecorder`. So the host's shell logs each file command instead.
struct SlowHost {
  struct FileCommand {
    var isRead: Bool
    var path: String
    /// The first byte that a read asks for.
    var start: UInt64
    /// Nil for a read up to the end of the file.
    var count: UInt64?
  }

  let b: SiteBench
  let service: Service
  let home: String

  var account: String { "\(home)/.claude" }
  var project: String { "\(home)/work/.claude" }
  var transcript: String { "\(account)/projects/elsewhere/u-s1.jsonl" }

  init(_ b: SiteBench, _ service: Service, _ facts: BoxFacts) throws {
    (self.b, self.service, home) = (b, service, facts.home)
    try FileManager.default.createDirectory(atPath: "\(facts.home)/work", withIntermediateDirectories: true)
    let bin = "\(b.home)/box-bin"
    try FileManager.default.moveItem(atPath: "\(bin)/sh", toPath: "\(bin)/sh-site")
    // `$2` is the script's text, `$4` is the path, and a read has its first byte, counted from 1, and its count next.
    // A held command gives up after about 20 s, so a failed test leaves no process behind.
    try SiteBench.write(
      """
      #!/bin/sh
      d=\(shellQuote(b.home))
      if [ -f "$d/new-home" ]; then HOME=$(cat "$d/new-home"); export HOME; fi
      if [ "$3" = sb ]; then
        case $2 in *'tail -c'*) kind=read ;; *) kind=other ;; esac
        printf '%s\\t%s\\t%s\\t%s\\n' "$kind" "$4" "$5" "$6" >>"$d/file-commands"
        if [ -f "$d/fault" ]; then . "$d/fault"; fi
      fi
      exec \(shellQuote("\(bin)/sh-site")) "$@"

      """, to: "\(bin)/sh")
    try addSession()
  }

  func addSession() throws {
    let session = remoteSession("s1", cwd: "\(home)/work")
    try service.store.save(session)
    service.queue.sync { service.entries["s1"] = Service.Entry(session: session) }
  }

  // MARK: The host's files

  func append(_ text: String, to path: String) throws {
    let file = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
    defer { try? file.close() }
    try file.seekToEnd()
    try file.write(contentsOf: Data(text.utf8))
  }

  /// One file in each folder that the request scans, and a skill folder without a SKILL.md.
  func writeCommands() throws {
    try write("account skill", to: "\(account)/skills/account-skill/SKILL.md")
    try write("project skill", to: "\(project)/skills/project-skill/SKILL.md")
    try write("account command", to: "\(account)/commands/account-command.md")
    try write("project command", to: lastFile)
    try FileManager.default.createDirectory(atPath: noSkill, withIntermediateDirectories: true)
  }

  static let names: Set = ["account-skill", "project-skill", "account-command", "project-command"]

  var noSkill: String { "\(account)/skills/a-folder-without-a-skill" }
  /// The file of `writeCommands` that the scan reads last.
  var lastFile: String { "\(project)/commands/project-command.md" }

  // MARK: Faults

  /// Runs the shell text before each file command, until `answerAgain`.
  func fault(_ script: String) throws { try b.set("fault", script) }

  func leaveUnanswered(_ path: String) throws {
    try fault("if [ \"$4\" = \(shellQuote(path)) ]; then exit 143; fi\n")
  }

  /// The host still answers whether a transcript exists and how long it is.
  func leaveTranscriptTextUnanswered() throws {
    try fault("case $4 in *.jsonl) if [ \"$kind\" = read ]; then exit 143; fi ;; esac\n")
  }

  /// The commands on the path get no answer until `answerAgain`.
  func hold(_ path: String) throws {
    try fault(
      """
      if [ "$4" = \(shellQuote(path)) ]; then
        i=0
        while [ -f "$d/fault" ] && [ $i -lt 400 ]; do i=$((i + 1)); /bin/sleep 0.05; done
      fi

      """)
  }

  /// The host runs the commands on the path, but each one ends only at `answerAgain`.
  func answerLate(_ path: String) throws {
    try fault(
      """
      if [ "$4" = \(shellQuote(path)) ]; then
        \(shellQuote("\(b.home)/box-bin/sh-site")) "$@"
        status=$?
        i=0
        while [ -f "$d/fault" ] && [ $i -lt 400 ]; do i=$((i + 1)); /bin/sleep 0.05; done
        exit $status
      fi

      """)
  }

  func answerAgain() { try? FileManager.default.removeItem(atPath: "\(b.home)/fault") }

  // MARK: The host's log

  var commands: [FileCommand] {
    let text = (try? String(contentsOfFile: "\(b.home)/file-commands", encoding: .utf8)) ?? ""
    return text.split(separator: "\n").compactMap {
      let f = $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
      guard f.count == 4 else { return nil }
      return FileCommand(isRead: f[0] == "read", path: f[1], start: (UInt64(f[2]) ?? 1) - 1, count: UInt64(f[3]))
    }
  }

  func clearLog() throws { try b.set("file-commands", "") }

  /// The skill and command files that the host was asked to read since `clearLog`, with a path for each read.
  var skillReads: [String] {
    commands.filter { $0.isRead && $0.path.hasSuffix(".md") }.map(\.path)
  }

  // MARK: The request

  func request() -> Response {
    requestCommands(service)
  }

  /// Sends the request on another thread. The function that it returns waits for the answer.
  func requestInBackground() -> () -> Response {
    let done = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var answer: Response?
    nonisolated(unsafe) let host = self
    DispatchQueue.global().async {
      answer = host.request()
      done.signal()
    }
    return {
      done.wait()
      return answer!
    }
  }

  var link: HostLink? { service.sites.link(.host("mini")) }

  /// Connects the link again and leaves setup to the caller.
  func reconnect() throws {
    let link = try #require(link)
    let before = link.status.connection
    link.disconnect()
    link.connect()
    try #require(waitUntil(seconds: 10) { link.status.state == .connected && link.status.connection > before })
  }

  /// The host has another home folder on its next connection. Returns the folder.
  func moveHome() throws -> String {
    let moved = "\(b.home)/new-home-folder"
    try FileManager.default.createDirectory(atPath: moved, withIntermediateDirectories: true)
    try b.set("new-home", moved)
    return moved
  }

  func setUp() throws { _ = try #require(service.sites.site(.host("mini"))).prepare() }
}

private func requestCommands(_ service: Service) -> Response {
  service.handleOnLargeStack(Request(op: "slash-commands", args: ["session": "s1"]))
}

/// Runs a step once, after a request's work on the state queue and before its read of the host.
private final class InterruptedScheduler: WorkScheduler, @unchecked Sendable {
  private let base = DispatchScheduler()
  private let lock = NSLock()
  private var step: (@Sendable () throws -> Void)?
  private var result: Result<Void, any Error>?

  /// How the step ended, or nil when it has not run.
  var interruption: Result<Void, any Error>? { lock.withLock { result } }

  func beforeNextRead(_ step: @escaping @Sendable () throws -> Void) { lock.withLock { self.step = step } }

  func run<T: Sendable>(until deadline: DispatchTime, _ body: @escaping @Sendable () -> T) -> T? {
    let next = lock.withLock {
      defer { step = nil }
      return step
    }
    if let next {
      let ended = Result { try next() }
      lock.withLock { result = ended }
    }
    return base.run(until: deadline, body)
  }

  func async(on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) { base.async(on: queue, work) }
  func async(on queue: DispatchQueue, after seconds: Double, _ work: @escaping @Sendable () -> Void) {
    base.async(on: queue, after: seconds, work)
  }
  func sleep(microseconds: UInt32) { base.sleep(microseconds: microseconds) }
  func now() -> Date { base.now() }
  func uptimeMs() -> Int64 { base.uptimeMs() }
  func uptime() -> DispatchTime { base.uptime() }
  func mapAtOnce<T, U>(_ items: [T], _ transform: (T) -> U) -> [U] { base.mapAtOnce(items, transform) }
}

func withSlowHost(runtime: ServiceRuntime = ServiceRuntime(), _ body: (SlowHost) throws -> Void) throws {
  try withReadyService(runtime: runtime) { b, service, facts in
    let host = try SlowHost(b, service, facts)
    defer { host.answerAgain() }
    try body(host)
  }
}

/// The rows of the answer, less Claude Code's own commands, from name to description.
private func rows(_ response: Response, sourceLocation: SourceLocation = #_sourceLocation) throws -> [String: String] {
  try #require(response.ok, "\(response.error ?? "")", sourceLocation: sourceLocation)
  let commands = try #require(response.result?["commands"]?.array, sourceLocation: sourceLocation)
  return Dictionary(
    commands.filter { $0["source"]?.string != "builtIn" }.map {
      ($0["name"]?.string ?? "", $0["description"]?.string ?? "")
    }, uniquingKeysWith: { first, _ in first })
}

private func listing(_ items: [String: String], initial: Bool) -> String {
  let names = items.keys.sorted()
  let attachment: JSON = [
    "type": "skill_listing", "isInitial": .bool(initial), "names": .array(names.map { .string($0) }),
    "content": .string(names.map { "- \($0): \(items[$0]!)" }.joined(separator: "\n")),
  ]
  return (["type": "attachment", "isSidechain": false, "attachment": attachment] as JSON).text + "\n"
}

/// An answer is the whole list, or the request fails.
@Suite struct SlowHostWholeAnswerTests {
  @Test(.timeLimit(.minutes(1)))
  func anAnsweredReadGivesEveryCommand() throws {
    try withSlowHost { host in
      try host.writeCommands()
      try write(listing(["listed": "from the transcript"], initial: true), to: host.transcript)

      let answer = host.request()

      // With a listing, a scanned skill that the model can call comes only from the listing.
      #expect(try rows(answer) == ["listed": "from the transcript"])
      #expect(answer.result?["listing"]?.bool == true)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func filesAndFoldersThatTheHostAnsweredAreMissingAreNoFailure() throws {
    try withSlowHost { host in
      let empty = host.request()
      #expect(try rows(empty).isEmpty)
      #expect(empty.result?["listing"]?.bool == false)

      try host.writeCommands()

      #expect(try Set(rows(host.request()).keys) == SlowHost.names)
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: noAnswerShapes)
  func aRequestWhoseCommandsGetNoAnswerFails(shape: String) throws {
    try withSlowHost { host in
      try host.writeCommands()
      try makeUnanswered(shape, host.b, host.service)

      #expect(!host.request().ok)
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ".claude/skills", ".claude/commands", "work/.claude/skills", "work/.claude/commands",
      ".claude/skills/account-skill/SKILL.md", ".claude/skills/a-folder-without-a-skill/SKILL.md",
      ".claude/commands/account-command.md", "work/.claude/skills/project-skill/SKILL.md",
      "work/.claude/commands/project-command.md", ".claude/settings.json", ".claude/projects",
      ".claude/projects/elsewhere/u-s1.jsonl",
    ])
  func oneCommandWithNoAnswerFailsTheRequest(path: String) throws {
    try withSlowHost { host in
      try host.writeCommands()
      try write(listing(["listed": "x"], initial: true), to: host.transcript)
      try host.leaveUnanswered("\(host.home)/\(path)")

      let answer = host.request()

      try #require(host.commands.contains { $0.path == "\(host.home)/\(path)" }, "the request never asked for the path")
      #expect(!answer.ok)
    }
  }

  /// Without the name from its SKILL.md, a skill has the name of its folder.
  @Test(.timeLimit(.minutes(1)))
  func aSkillFileThatTailCannotReadFailsTheRequest() throws {
    try withSlowHost { host in
      try write("---\nname: named-skill\n---\n", to: "\(host.account)/skills/a-folder/SKILL.md")
      let broken = "\(host.b.home)/broken-bin"
      try FileManager.default.createDirectory(atPath: broken, withIntermediateDirectories: true)
      try SiteBench.write("#!/bin/sh\nexit 1\n", to: "\(broken)/tail")
      try host.fault("case $4 in */SKILL.md) PATH=\(shellQuote(broken)):$PATH; export PATH ;; esac\n")

      #expect(!host.request().ok)
      host.answerAgain()

      #expect(try Set(rows(host.request()).keys) == ["named-skill"])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aTranscriptReadWithNoAnswerFailsTheRequest() throws {
    try withSlowHost { host in
      try write(listing(["listed": "x"], initial: true), to: host.transcript)
      try host.leaveTranscriptTextUnanswered()

      #expect(!host.request().ok)
    }
  }

  /// The host answers each command, but a chunk of the transcript comes one byte short of a file that has its size
  /// still, or the host can't read the transcript.
  @Test(.timeLimit(.minutes(1)), arguments: ["a short chunk", "an unreadable file"])
  func aTranscriptReadThatFailsFailsTheRequest(failure: String) throws {
    try withSlowHost { host in
      try write(listing(["listed": "from the transcript"], initial: true), to: host.transcript)
      if failure == "a short chunk" {
        try host.fault(
          """
          case $4 in *.jsonl)
            if [ "$kind" = read ] && [ "$6" != 1 ]; then
              \(shellQuote("\(host.b.home)/box-bin/sh-site")) "$@" | head -c "$(($6 - 1))"
              exit 0
            fi ;;
          esac

          """)
      } else {
        chmod(host.transcript, 0)
      }

      let failed = host.request()

      #expect(!failed.ok)
      #expect(failed.error?.contains("transcript") == true, "\(failed.error ?? "")")
      host.answerAgain()
      chmod(host.transcript, 0o644)
      let answer = host.request()
      #expect(try rows(answer) == ["listed": "from the transcript"])
      #expect(answer.result?["listing"]?.bool == true)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHomeFolderThatMovesBeforeTheReadGivesTheCommandsOfTheNewOne() throws {
    let work = InterruptedScheduler()
    var runtime = ServiceRuntime()
    runtime.work = work
    try withSlowHost(runtime: runtime) { host in
      try host.writeCommands()
      let moved = try host.moveHome()
      try write("moved skill", to: "\(moved)/.claude/skills/moved-skill/SKILL.md")
      nonisolated(unsafe) let movedHost = host
      work.beforeNextRead {
        try movedHost.reconnect()
        try movedHost.setUp()
      }

      let found = try rows(host.request())

      try #require(work.interruption).get()
      #expect(found["moved-skill"] == "moved skill")
      #expect(found["account-skill"] == nil)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aConnectionWhoseSetupHasNotRunFailsTheRequest() throws {
    try withSlowHost { host in
      try host.writeCommands()
      try host.reconnect()
      try #require(host.service.sites.site(.host("mini"))?.facts == nil)

      #expect(!host.request().ok)
    }
  }
}

/// What a failed request leaves for the next one.
@Suite struct SlowHostRetryTests {
  enum Failure: String, CaseIterable, Sendable {
    case noAnswer, outOfTime, droppedLink
  }

  /// Sends a request that fails at the path, which is `lastFile` without one, then lets the host answer again. It
  /// returns the other paths that the host was asked for, out of those that `asked` takes from its log.
  private func failOnce(
    _ failure: Failure, _ host: SlowHost, at path: String? = nil, asked: (SlowHost) -> [String] = { $0.skillReads }
  ) throws -> Set<String> {
    let path = path ?? host.lastFile
    try host.clearLog()
    let usual = host.service.slashReadSeconds
    let dropped = DispatchSemaphore(value: 0)
    switch failure {
    case .noAnswer:
      try host.leaveUnanswered(path)
    case .outOfTime:
      try host.hold(path)
      host.service.slashReadSeconds = 3
    case .droppedLink:
      try host.hold(path)
      nonisolated(unsafe) let host = host
      DispatchQueue.global().async {
        _ = waitUntil(seconds: 15) { host.commands.contains { $0.path == path } }
        host.link?.disconnect()
        dropped.signal()
      }
    }

    let answer = host.request()

    if failure == .droppedLink { dropped.wait() }
    host.answerAgain()
    host.service.slashReadSeconds = usual
    #expect(!answer.ok)
    let read = Set(asked(host))
    try #require(read.contains(path), "the request never reached \(path)")
    if failure == .droppedLink {
      try host.reconnect()
      try host.setUp()
    }
    try host.clearLog()
    return read.subtracting([path])
  }

  @Test(.timeLimit(.minutes(1)), arguments: Failure.allCases)
  func theNextRequestReadsOnlyTheFilesThatTheHostDidNotAnswer(failure: Failure) throws {
    try withSlowHost { host in
      try host.writeCommands()
      let answered = try failOnce(failure, host)
      try #require(answered.contains("\(host.noSkill)/SKILL.md"))

      let found = try rows(host.request())

      #expect(Set(found.keys) == SlowHost.names)
      #expect(answered.isDisjoint(with: host.skillReads), "\(host.skillReads)")
    }
  }

  /// A read that fails again and again still gets further each time.
  @Test(.timeLimit(.minutes(1)))
  func answersAddUpOverSeveralFailedRequests() throws {
    try withSlowHost { host in
      try host.writeCommands()
      let first = "\(host.project)/skills/project-skill/SKILL.md"
      try host.leaveUnanswered(first)
      #expect(!host.request().ok)
      _ = try failOnce(.noAnswer, host)

      #expect(try Set(rows(host.request()).keys) == SlowHost.names)
      #expect(host.skillReads == [host.lastFile])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aFileWithNoAnswerIsReadAgainAndNotTakenAsMissing() throws {
    try withSlowHost { host in
      try host.writeCommands()
      _ = try failOnce(.noAnswer, host)

      let found = try rows(host.request())

      #expect(host.skillReads.contains(host.lastFile))
      #expect(found["project-command"] == "project command")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anEditShowsOnTheRequestAfterASuccess() throws {
    try withSlowHost { host in
      try host.writeCommands()
      _ = try failOnce(.noAnswer, host)
      #expect(try rows(host.request())["account-skill"] == "account skill")
      try write("edited", to: "\(host.account)/skills/account-skill/SKILL.md")
      try write("new", to: "\(host.noSkill)/SKILL.md")

      let found = try rows(host.request())

      #expect(found["account-skill"] == "edited")
      #expect(found["a-folder-without-a-skill"] == "new")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aRemovedSessionLeavesNoAnswers() throws {
    try withSlowHost { host in
      try host.writeCommands()
      let answered = try failOnce(.noAnswer, host)
      try onQueue(host.service) { try host.service.forgetSession("s1", resolving: []) }
      try host.addSession()
      try write("edited", to: "\(host.account)/skills/account-skill/SKILL.md")

      let found = try rows(host.request())

      #expect(found["account-skill"] == "edited")
      #expect(answered.isSubset(of: host.skillReads))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSkillAddedOrRemovedBetweenTwoAttemptsIsSeen() throws {
    try withSlowHost { host in
      try host.writeCommands()
      _ = try failOnce(.noAnswer, host)
      try FileManager.default.removeItem(atPath: "\(host.account)/skills/account-skill")
      try write("added", to: "\(host.account)/skills/added/SKILL.md")

      let found = try rows(host.request())

      #expect(Set(found.keys) == SlowHost.names.subtracting(["account-skill"]).union(["added"]))
    }
  }

  /// The first request runs out of time while the host answers its read of the settings, which is its last command.
  @Test(.timeLimit(.minutes(1)))
  func settingsThatChangeBetweenTwoAttemptsAreSeen() throws {
    try withSlowHost { host in
      try host.writeCommands()
      let settings = "\(host.account)/settings.json"
      try write(#"{"skillOverrides": {"project-skill": "off"}}"#, to: settings)
      try host.answerLate(settings)
      let usual = host.service.slashReadSeconds
      host.service.slashReadSeconds = 3
      let first = host.request()
      host.service.slashReadSeconds = usual
      #expect(!first.ok)
      try #require(host.commands.contains { $0.path == settings }, "the request never asked for the settings")
      try write(#"{"skillOverrides": {"account-skill": "off"}}"#, to: settings)
      host.answerAgain()

      #expect(try Set(rows(host.request()).keys) == SlowHost.names.subtracting(["account-skill"]))
    }
  }

  /// A request that starts while another one has the saved answers gets each file from the host. The other one shows
  /// a file as the failed request read it, when it answers. Either answer leaves no saved answer.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aRequestThatStartsDuringAnotherUsesNoSavedAnswer(firstAnswers: Bool) throws {
    try withSlowHost { host in
      try host.writeCommands()
      let answered = try failOnce(.noAnswer, host)
      try write("edited", to: "\(host.account)/skills/account-skill/SKILL.md")
      try host.hold(host.lastFile)
      let usual = host.service.slashReadSeconds
      if !firstAnswers { host.service.slashReadSeconds = 3 }
      let first = host.requestInBackground()
      try #require(waitUntil(seconds: 15) { host.skillReads.contains(host.lastFile) })
      host.service.slashReadSeconds = usual
      let second = host.requestInBackground()
      if firstAnswers {
        // The second request has started by then.
        Thread.sleep(forTimeInterval: 0.5)
        host.answerAgain()
        #expect(try rows(first())["account-skill"] == "account skill")
      } else {
        #expect(!first().ok)
        host.answerAgain()
      }

      #expect(try rows(second())["account-skill"] == "edited")

      try host.clearLog()
      #expect(try rows(host.request())["account-skill"] == "edited")
      #expect(answered.isSubset(of: host.skillReads), "\(host.skillReads)")
    }
  }

  private static let found = listing(["listed": "from the transcript"], initial: true)

  /// The transcripts that the host was asked about since `clearLog`.
  private func lookups(_ host: SlowHost) -> [String] {
    host.commands.filter { !$0.isRead && $0.path.hasSuffix(".jsonl") }.map(\.path)
  }

  private func transcriptInCwdFolder(_ host: SlowHost) -> String {
    "\(host.account)/projects/\(ClaudeFolder.name("\(host.home)/work"))/u-s1.jsonl"
  }

  /// Makes eight project folders without a transcript. Returns the path that the transcript would have in each, in the
  /// order that a search asks for them.
  private func makeProjects(_ host: SlowHost) throws -> [String] {
    for i in 1...8 {
      try FileManager.default.createDirectory(
        atPath: "\(host.account)/projects/p\(i)", withIntermediateDirectories: true)
    }
    #expect(host.request().ok)
    let search = lookups(host).filter { $0 != transcriptInCwdFolder(host) }
    try #require(Set(search).count == 8 && search.count == 8, "\(search)")
    try host.clearLog()
    return search
  }

  /// The transcript is in the folder whose check fails, or in a later one.
  @Test(.timeLimit(.minutes(1)), arguments: Failure.allCases, [3, 5])
  func theNextRequestSearchesOnlyTheFoldersThatTheHostDidNotAnswer(failure: Failure, holder: Int) throws {
    try withSlowHost { host in
      let search = try makeProjects(host)
      try write(Self.found, to: search[holder])
      let answered = try failOnce(failure, host, at: search[3], asked: lookups).intersection(search)
      try #require(!answered.isEmpty)

      #expect(try rows(host.request())["listed"] == "from the transcript")

      let asked = lookups(host)
      #expect(answered.isDisjoint(with: asked), "\(asked)")
      // The held check can still get its answer after its request ran out of time.
      if failure != .outOfTime { #expect(asked.contains(search[3])) }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aTranscriptThatAppearsWhereClaudeWritesItIsFound(atTheRecordedPath: Bool) throws {
    try withSlowHost { host in
      let search = try makeProjects(host)
      let path = atTheRecordedPath ? "\(host.home)/recorded/u-s1.jsonl" : transcriptInCwdFolder(host)
      if atTheRecordedPath {
        host.service.queue.sync { host.service.entries["s1"]!.facts.transcriptPath = path }
      }
      try #require(try failOnce(.noAnswer, host, at: search[3], asked: lookups).contains(path))
      try write(Self.found, to: path)

      #expect(try rows(host.request())["listed"] == "from the transcript")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theRequestAfterASuccessSearchesEveryFolderAgain() throws {
    try withSlowHost { host in
      let search = try makeProjects(host)
      try write(Self.found, to: search[7])
      _ = try failOnce(.noAnswer, host, at: search[3], asked: lookups)
      #expect(host.request().ok)
      try host.clearLog()

      #expect(try rows(host.request())["listed"] == "from the transcript")

      #expect(Set(search).isSubset(of: lookups(host)), "\(lookups(host))")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aNewConversationIsFoundInAFolderThatLackedTheOldOne() throws {
    try withSlowHost { host in
      let search = try makeProjects(host)
      let answered = try failOnce(.noAnswer, host, at: search[3], asked: lookups).intersection(search)
      let folder = (try #require(answered.first) as NSString).deletingLastPathComponent
      try write(Self.found, to: "\(folder)/u-s2.jsonl")
      host.service.queue.sync { host.service.entries["s1"]!.session.claudeSessionId = "u-s2" }

      #expect(try rows(host.request())["listed"] == "from the transcript")
    }
  }
}

/// The walk back through a transcript that is longer than one read.
@Suite struct SlowHostTranscriptTests {
  /// What happens to the transcript between the two attempts.
  enum Change: String, CaseIterable, Sendable {
    case nothing, addedDelta, addedInitial, finishedLine, shorter
  }

  private static let filler = String(
    repeating: (["type": "user", "text": .string(String(repeating: "x", count: 1000))] as JSON).text + "\n", count: 400)
  private static let added = listing(["added": "later"], initial: false)

  /// The initial listing is at the start of the file, 400 KB before a later listing that changes one of its items. The
  /// host answers the reads of the last 100 KB only. Returns the length of the file.
  private func failPartWay(_ host: SlowHost, unfinished: String = "") throws -> UInt64 {
    let text =
      listing(["first": "old", "second": "kept"], initial: true) + Self.filler
      + listing(["first": "new"], initial: false) + unfinished
    try write(text, to: host.transcript)
    let size = text.utf8.count
    try host.fault(
      """
      case $4 in *.jsonl) if [ "$kind" = read ] && [ "$5" -lt \(size - 100_000) ]; then exit 143; fi ;; esac

      """)
    #expect(!host.request().ok)
    host.answerAgain()
    return UInt64(size)
  }

  /// How many of the file's bytes from `start` to `end` the host was asked for since `clearLog`.
  private func bytesRead(_ host: SlowHost, from start: UInt64, to end: UInt64) -> UInt64 {
    host.commands.filter { $0.isRead && $0.path == host.transcript }.reduce(0) { sum, read in
      let last = min(read.count.map { read.start + $0 } ?? end, end)
      let first = max(read.start, start)
      return sum + (last > first ? last - first : 0)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Change.allCases)
  func theNextRequestHasEveryListing(change: Change) throws {
    try withSlowHost { host in
      let half = Self.added.utf8.count / 2
      _ = try failPartWay(host, unfinished: change == .finishedLine ? String(Self.added.prefix(half)) : "")
      var expected = ["first": "new", "second": "kept"]
      switch change {
      case .nothing: break
      case .addedDelta:
        try host.append(Self.added, to: host.transcript)
        expected["added"] = "later"
      case .addedInitial:
        try host.append(listing(["only": "this"], initial: true), to: host.transcript)
        expected = ["only": "this"]
      case .finishedLine:
        try host.append(String(Self.added.dropFirst(half)), to: host.transcript)
        expected["added"] = "later"
      case .shorter:
        try write(listing(["short": "file"], initial: true), to: host.transcript)
        expected = ["short": "file"]
      }

      let answer = host.request()

      #expect(try rows(answer) == expected)
      #expect(answer.result?["listing"]?.bool == true)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theNextRequestWalksOnFromWhereTheFirstOneStopped() throws {
    try withSlowHost { host in
      try host.clearLog()
      let size = try failPartWay(host)
      let lowest = try #require(
        host.commands.filter {
          $0.isRead && $0.path == host.transcript && $0.start >= size - 100_000 && ($0.count ?? 0) > 1
        }.map(\.start).min(), "the host answered no part of the walk")
      try host.clearLog()

      #expect(try rows(host.request()) == ["first": "new", "second": "kept"])

      // A line that crosses the edge of the last answered read can be read again.
      let again = bytesRead(host, from: lowest, to: size)
      #expect(again < (size - lowest) / 2, "\(again) of \(size - lowest) bytes were read again")
    }
  }
  /// The transcript ends in an empty line, and loses that line's new line after the host answered the read of the
  /// last byte.
  @Test(.timeLimit(.minutes(1)))
  func aTranscriptThatBecomesShorterDuringTheWalkBackStillGivesItsListing() throws {
    try withSlowHost { host in
      let text = listing(["listed": "from the transcript"], initial: true)
      try write(text + "\n", to: host.transcript)
      let shorter = "\(host.b.home)/shorter"
      try write(text, to: shorter)
      try host.fault(
        """
        case $4 in *.jsonl)
          if [ "$kind" = read ] && [ "$6" != 1 ] && [ -f "$d/shorter" ]; then /bin/mv "$d/shorter" "$4"; fi ;;
        esac

        """)

      let answer = host.request()

      try #require(!FileManager.default.fileExists(atPath: shorter), "the transcript never became shorter")
      #expect(try rows(answer) == ["listed": "from the transcript"])
      #expect(answer.result?["listing"]?.bool == true)
    }
  }
}

/// A host whose project folders the test names. It compares paths by their bytes, as a Linux host does.
private final class ProjectsMachine: ForwardingMachine, @unchecked Sendable {
  private let folders: [String]
  private let transcript: [UInt8]
  private let lock = NSLock()
  private var unanswered: [UInt8]?
  private var gotNoAnswer = false
  private var checks: [[UInt8]] = []

  init(folders: [String], transcript: String, unanswered: String? = nil) {
    self.folders = folders
    self.transcript = Array(transcript.utf8)
    self.unanswered = unanswered.map { Array($0.utf8) }
  }

  /// Whether the host was asked if the path exists.
  func wasAsked(_ path: String) -> Bool { lock.withLock { checks.contains(Array(path.utf8)) } }

  func requireAnswered() throws {
    if lock.withLock({ gotNoAnswer }) { throw APIError("a command got no answer") }
  }

  func list(_ folder: String) -> [String] { folders }

  func exists(_ path: String) -> Bool {
    lock.withLock {
      let path = Array(path.utf8)
      checks.append(path)
      if path == unanswered { gotNoAnswer = true }
      return !gotNoAnswer && path == transcript
    }
  }
}

/// The transcripts that a search saved as missing, for folders whose names differ.
@Suite struct SavedSearchTests {
  /// Swift compares the first two names as equal, and a Linux host holds them as two folders.
  static let names = [["p\u{E9}", "pe\u{301}"], ["p1", "p2"]]

  private func path(_ folder: String) -> String { "/account/projects/\(folder)/u-s1.jsonl" }

  private func search(_ progress: SlashReadProgress, on machine: ProjectsMachine) -> String? {
    let site = CheckedSite(ServiceSitesTests.HostSite(folder: ""), machine: machine)
    let scope = SiteScope(site: site, require: { try machine.requireAnswered() })
    return Transcript.find("u-s1", account: "/account", cwd: "/work", on: progress.savingSearch(in: scope))
  }

  @Test(arguments: names, [0, 1])
  func aSearchFindsTheTranscriptInTheFolderThatHoldsIt(names: [String], holder: Int) throws {
    let machine = ProjectsMachine(folders: names, transcript: path(names[holder]))

    let found = search(SlashReadProgress(site: .host("mini")), on: machine)

    #expect(found.map { Array($0.utf8) } == Array(path(names[holder]).utf8))
  }

  /// The first request got an answer for the first folder and none for the second, which holds the transcript.
  @Test(arguments: names)
  func theNextSearchAsksOnlyForTheFolderThatGotNoAnswer(names: [String]) throws {
    let progress = SlashReadProgress(site: .host("mini"))
    let holder = path(names[1])
    #expect(search(progress, on: ProjectsMachine(folders: names, transcript: holder, unanswered: holder)) == nil)
    let machine = ProjectsMachine(folders: names, transcript: holder)

    let found = search(progress, on: machine)

    #expect(found.map { Array($0.utf8) } == Array(holder.utf8))
    #expect(!machine.wasAsked(path(names[0])))
  }
}

/// What a read saved for one path, and a second path with other bytes.
@Suite struct SavedPathBytesTests {
  private func initial(_ name: String) -> String { listing([name: "x"], initial: true) }

  @Test(arguments: SavedSearchTests.names)
  func theListingOfAnEarlierRequestIsUsedOnlyForItsOwnPath(names: [String]) throws {
    try withService { service, _ in
      let paths = names.map { "/account/projects/\($0)/u-s1.jsonl" }
      let machine = BytePathMachine([(paths[0], initial("first")), (paths[1], initial("second"))])
      var earlier = SkillListing.State()
      try #require(SkillListing.read(paths[0], into: &earlier, on: machine))

      let found = service.skillListing(
        "s1", findTranscript: { ClaudeTranscript(path: paths[1], machine: machine) }, cached: (paths[0], earlier))

      #expect(found.commands?.map(\.name) == ["second"])
    }
  }

  /// A read of the first path starts over and fails, while the session's entry is another request's listing of the
  /// second path with the same state.
  @Test(arguments: SavedSearchTests.names + [["p1", "p1"]])
  func aReadThatStartsOverAndFailsRemovesOnlyTheEntryOfItsOwnPath(names: [String]) throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let paths = names.map { "/account/projects/\($0)/u-s1.jsonl" }
      var earlier = SkillListing.State()
      earlier.offset = 4096
      service.queue.sync { service.slashListings["s1"] = (paths[1], earlier) }
      let machine = BytePathMachine([(paths[0], initial("first"))], answersChunks: false)

      let found = service.skillListing(
        "s1", findTranscript: { ClaudeTranscript(path: paths[0], machine: machine) }, cached: (paths[0], earlier))

      #expect(!found.read)
      let left = service.queue.sync { service.slashListings["s1"]?.state }
      #expect(left == (names[0].utf8.elementsEqual(names[1].utf8) ? nil : earlier))
    }
  }

  /// The host answers the first file's head, or that it can't read the file.
  @Test(arguments: SavedSearchTests.names, [true, false])
  func aSavedHeadAnswersOnlyForItsOwnPath(names: [String], firstIsReadable: Bool) {
    let paths = names.map { "/account/skills/\($0)/SKILL.md" }
    let machine = BytePathMachine((firstIsReadable ? [(paths[0], "first")] : []) + [(paths[1], "second")])
    let site = CheckedSite(ServiceSitesTests.HostSite(folder: ""), machine: machine)
    let heads = SlashReadProgress(site: .host("mini")).savingHeads(in: SiteScope(site: site, require: {}))

    #expect(heads.read(paths[0], from: 0, count: 64) == (firstIsReadable ? Data("first".utf8) : nil))

    #expect(heads.read(paths[1], from: 0, count: 64) == Data("second".utf8))
  }
}

/// What the request does before and after its reads, and a session on this Mac.
@Suite struct CommandsRequestTests {
  /// Adds `s1` on this Mac. Its account and its cwd are folders in the service's home.
  private func addLocalSession(_ service: Service, _ home: Home) throws -> (account: String, cwd: String) {
    let (account, cwd) = ("\(home.path)/account", "\(home.path)/work")
    var session = Session(id: "s1", name: "s1", cwd: cwd, claudeSessionId: "u-s1", created: 5)
    session.started = true
    var entry = Service.Entry(session: session)
    entry.facts.transcriptPath = "\(account)/projects/p/u-s1.jsonl"
    try write("account skill", to: "\(account)/skills/account-skill/SKILL.md")
    try write("project command", to: "\(cwd)/.claude/commands/project-command.md")
    try write(listing(["listed": "x"], initial: true), to: "\(account)/projects/p/u-s1.jsonl")
    service.queue.sync { service.entries["s1"] = entry }
    return (account, cwd)
  }

  @Test func theRequestLooksUpNoSender() throws {
    try withService { service, _ in
      let caller = Caller.client(pid: Int(getpid()), auditToken: try ownAuditToken())

      let sender = try service.sender(of: "slash-commands", origin: .mac, caller: caller) { _ in
        Issue.record("the request read the processes of its caller")
        return nil
      }

      #expect(sender == .unverified)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theWaitForTheStateQueueCountsTowardTheLimit() throws {
    try withService { service, home in
      _ = try addLocalSession(service, home)
      service.slashReadSeconds = 0.5
      let release = DispatchSemaphore(value: 0)
      service.queue.async { _ = release.wait(timeout: .now() + 10) }
      DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { release.signal() }

      #expect(!requestCommands(service).ok)
    }
  }

  /// The state queue is busy from the request's last host command until the answer.
  @Test(.timeLimit(.minutes(1)))
  func anAnswerDoesNotWaitForTheStateQueue() throws {
    try withSlowHost { host in
      try host.writeCommands()
      let settings = "\(host.account)/settings.json"
      try host.hold(settings)
      let answer = host.requestInBackground()
      try #require(waitUntil(seconds: 15) { host.commands.contains { $0.path == settings } })
      let (held, release, waitedOut) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0), LockedFlag())
      host.service.queue.async {
        held.signal()
        if release.wait(timeout: .now() + 10) == .timedOut { waitedOut.set(true) }
      }
      held.wait()
      host.answerAgain()

      let response = answer()

      release.signal()
      host.service.queue.sync {}
      #expect(response.ok, "\(response.error ?? "")")
      #expect(!waitedOut.value, "the answer came only after the state queue was free")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theTranscriptSearchUsesTheAccountThatItGets() throws {
    try withSlowHost { host in
      try write(listing(["listed": "x"], initial: true), to: host.transcript)

      let find = try #require(host.service.queue.sync { host.service.transcriptLookup("s1") })

      #expect(find(LocalMachine(), host.account)?.path == host.transcript)
      #expect(find(LocalMachine(), nil) == nil)
    }
  }

  @Test func anEditOnThisMacShowsOnTheNextRequest() throws {
    try withService { service, home in
      let (account, _) = try addLocalSession(service, home)
      try FileManager.default.removeItem(atPath: "\(account)/projects/p/u-s1.jsonl")
      #expect(
        try rows(requestCommands(service)) == ["account-skill": "account skill", "project-command": "project command"])
      try write("edited", to: "\(account)/skills/account-skill/SKILL.md")

      #expect(try rows(requestCommands(service))["account-skill"] == "edited")
    }
  }

  /// A file on this Mac that can't be read is left out of the answer.
  @Test(arguments: ["skills/account-skill/SKILL.md", "projects/p/u-s1.jsonl"])
  func aFileOnThisMacThatCannotBeReadFailsNoRequest(file: String) throws {
    try withService { service, home in
      let (account, _) = try addLocalSession(service, home)
      let transcript = "\(account)/projects/p/u-s1.jsonl"
      if !file.hasSuffix(".jsonl") { try FileManager.default.removeItem(atPath: transcript) }
      chmod("\(account)/\(file)", 0)

      let found = try rows(requestCommands(service))

      #expect(found["project-command"] == "project command")
      #expect(found["account-skill"] == (file.hasSuffix(".jsonl") ? "account skill" : nil))
    }
  }
}
