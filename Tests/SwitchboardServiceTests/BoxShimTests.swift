import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// One run of the shim. It reads stdout and stderr while the shim runs, so a full pipe can't stall the shim.
private final class ShimRun {
  let process = Process()
  private let output = Pipe()
  private let errors = Pipe()
  private let stdin = Pipe()
  private let ended = DispatchSemaphore(value: 0)
  private let drained = DispatchGroup()
  private var printed = Data()
  private var complained = Data()
  let started = Date()
  private(set) var finished: Date?

  /// A nil `input` leaves stdin open until `send` writes it.
  convenience init(
    python: String, shim: String, arguments: [String], environment: [String: String], input: Data?,
    cwd: String? = nil
  ) throws {
    try self.init(
      executable: python, arguments: [shim] + arguments, environment: environment, input: input, cwd: cwd)
  }

  init(executable: String, arguments: [String], environment: [String: String], input: Data?, cwd: String? = nil)
    throws
  {
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = environment
    if let cwd { process.currentDirectoryURL = URL(fileURLWithPath: cwd) }
    process.standardInput = stdin
    process.standardOutput = output
    process.standardError = errors
    process.terminationHandler = { [self] _ in
      finished = Date()
      ended.signal()
    }
    try process.run()
    drain(output) { [self] in printed = $0 }
    drain(errors) { [self] in complained = $0 }
    if let input { try send(input) }
  }

  private func drain(_ pipe: Pipe, into store: @escaping (Data) -> Void) {
    drained.enter()
    let handle = pipe.fileHandleForReading
    Thread.detachNewThread { [self] in
      store(handle.readDataToEndOfFile())
      drained.leave()
    }
  }

  /// Writes the payload to stdin and closes it.
  func send(_ input: Data) throws {
    stdin.fileHandleForWriting.write(input)
    try stdin.fileHandleForWriting.close()
  }

  var running: Bool { process.isRunning }

  /// The exit status and what the shim printed, or nil when it still runs after the seconds.
  func wait(_ seconds: Double) -> (status: Int32, stdout: String, seconds: Double)? {
    guard let result = waitForBytes(seconds) else { return nil }
    return (result.status, String(decoding: result.stdout, as: UTF8.self), result.seconds)
  }

  /// The exit status and the bytes of both streams, or nil when it still runs after the seconds.
  func waitForBytes(_ seconds: Double) -> (status: Int32, stdout: Data, stderr: Data, seconds: Double)? {
    guard ended.wait(timeout: .now() + seconds) == .success else { return nil }
    ended.signal()
    drained.wait()
    return (process.terminationStatus, printed, complained, (finished ?? Date()).timeIntervalSince(started))
  }

  var pid: pid_t { process.processIdentifier }

  /// Signals a shim that just sent its request. Python misses a signal that arrives just before the shim's read of
  /// the answer blocks, until the read ends.
  func signalAfterRequest(_ signal: Int32) -> Int32 {
    usleep(50_000)
    return kill(pid, signal)
  }

  /// The signal that ended the launched process, or nil when it exited.
  var signalThatEnded: Int32? { process.terminationReason == .uncaughtSignal ? process.terminationStatus : nil }

  func end() {
    if process.isRunning { process.terminate() }
  }
}

/// A FIFO that stands in for one of the shim's streams. Nothing reads what the shim writes until the test does, so a
/// write larger than the FIFO's buffer keeps the shim in that write.
private final class Fifo {
  let path: String
  private let fd: Int32

  init(in folder: String) throws {
    path = "\(folder)/stream"
    try #require(mkfifo(path, 0o600) == 0)
    // The shim's open for writing waits for a reader, so the read end opens first.
    fd = open(path, O_RDONLY | O_NONBLOCK)
    try #require(fd >= 0)
  }

  deinit { close(fd) }

  /// Whether a first byte arrives within 5 s.
  func readFirstByte() -> Bool { take(1) }

  /// Whether the count of bytes arrives within 5 s. It reads no more than them.
  func take(_ count: Int) -> Bool {
    var buffer = [UInt8](repeating: 0, count: count)
    var left = count
    return waitUntil(seconds: 5) {
      left -= max(0, read(fd, &buffer, left))
      return left == 0
    }
  }

  /// The rest of the bytes, once the shim closed its end, or nil when it still holds its end after 10 s.
  func drain() -> Data? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    let ended = waitUntil(seconds: 10) {
      while true {
        let n = read(fd, &buffer, buffer.count)
        guard n > 0 else { return n == 0 }
        data.append(contentsOf: buffer[..<n])
      }
    }
    return ended ? data : nil
  }
}

/// A folder that stands in for the box's `~/.sb`, with the shim in `bin/sb-shim` and, when asked, a listener at
/// `sbd.sock` that the test owns. The folder is under /tmp, because a Unix socket path can't exceed 103 bytes.
private final class ShimBench {
  let home: String
  let shim: String
  let python: String
  private(set) var listener: Int32 = -1
  private var runs: [ShimRun] = []

  /// A test answers a shim that has already gone. macOS refuses SO_NOSIGPIPE on a socket whose peer closed, so
  /// that write would raise SIGPIPE and end the test run.
  private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

  /// The interpreter that python3 runs. A python3 from a version manager can run the interpreter as its child. A
  /// signal to that python3 doesn't reach the shim, and its exit status doesn't tell a signal from an exit.
  private static let interpreter = findExecutable("python3").flatMap { interpreter(of: $0) }

  /// The path that the python reports as its interpreter, or nil when the python doesn't run.
  static func interpreter(
    of python: String, environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> String? {
    // PYTHONEXECUTABLE changes the path that Python reports, even with -I. A launcher can set other PYTHON* variables,
    // which -I leaves out.
    guard
      let result = try? runCommand(
        python, ["-I", "-c", "import sys; print(sys.executable)"],
        env: environment.filter { !$0.key.hasPrefix("PYTHON") }), result.status == 0
    else { return nil }
    let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    return path.isEmpty ? nil : path
  }

  enum Socket {
    /// A socket that the test listens on.
    case listening
    /// No file at the path.
    case missing
    /// A socket file that nothing listens on, as a dropped forward leaves.
    case stale
  }

  init(_ socket: Socket = .listening) throws {
    _ = ShimBench.ignoreSIGPIPE
    var template = Array("/tmp/sb-shim.XXXXXX".utf8CString)
    guard let dir = mkdtemp(&template) else { throw APIError("mkdtemp failed") }
    home = String(cString: dir)
    shim = "\(home)/bin/sb-shim"
    python = try #require(ShimBench.interpreter, "python3 is not installed")
    try FileManager.default.createDirectory(atPath: "\(home)/bin", withIntermediateDirectories: true)
    try Data(BoxShim.source.utf8).write(to: URL(fileURLWithPath: shim))
    switch socket {
    case .listening: listener = try UnixSocket.listen(path: socketPath)
    case .stale: Darwin.close(try UnixSocket.listen(path: socketPath))
    case .missing: break
    }
  }

  func close() {
    runs.forEach { $0.end() }
    if listener >= 0 { Darwin.close(listener) }
    try? FileManager.default.removeItem(atPath: home)
  }

  var socketPath: String { "\(home)/sbd.sock" }
  var spoolPath: String { "\(home)/spool.jsonl" }
  var spool: Data { FileManager.default.contents(atPath: spoolPath) ?? Data() }

  /// Starts `sb-shim hook` with the payload on stdin. A nil payload leaves stdin open for `ShimRun.send`. A nil
  /// session leaves `SB_SESSION_ID` out.
  func hook(_ payload: Data?, session: String? = "s1", sbHome: String?? = nil) throws -> ShimRun {
    var env = ["PATH": "/usr/bin:/bin", "HOME": home]
    if let session { env["SB_SESSION_ID"] = session }
    if let folder = sbHome ?? .some(home) { env["SB_HOME"] = folder }
    let run = try ShimRun(python: python, shim: shim, arguments: ["hook"], environment: env, input: payload)
    runs.append(run)
    return run
  }

  func hook(_ payload: JSON, session: String? = "s1") throws -> ShimRun {
    try hook(Data(payload.text.utf8), session: session)
  }

  /// The folder that a `cli` run starts in, as claude's folder on the box.
  var work: String { "\(home)/work" }

  /// Starts `sb-shim cli <argv…>` in `work`. A nil `input` leaves stdin open, so a shim that reads it waits.
  /// A nil `sbHome` sets SB_HOME to the bench's folder, and `.some(nil)` leaves it out.
  /// `python` runs the shim in place of the bench's python3.
  func cli(
    _ argv: [String], env more: [String: String] = [:], input: Data? = nil, sbHome: String?? = nil,
    python: String? = nil
  ) throws -> ShimRun {
    try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
    var env = ["PATH": "/usr/bin:/bin", "HOME": home]
    if let folder = sbHome ?? .some(home) { env["SB_HOME"] = folder }
    env.merge(more) { $1 }
    let run = try ShimRun(
      python: python ?? self.python, shim: shim, arguments: ["cli"] + argv, environment: env, input: input, cwd: work)
    runs.append(run)
    return run
  }

  /// Runs the statements in Python, then `sb-shim cli <argv…>` in the same process.
  func cli(_ argv: [String], after statements: String, env more: [String: String] = [:]) throws -> ShimRun {
    let script = """
      import os
      \(statements)
      import runpy, sys
      sys.argv = sys.argv[1:]
      runpy.run_path(sys.argv[0], run_name="__main__")
      """
    return try start(python, ["-c", script, shim, "cli"] + argv, env: more)
  }

  /// The Python statements that make a call of the function create the file at `pausedPath` and then sleep.
  func pausing(at function: String) -> String {
    """
    import socket, subprocess, time
    def pause(*rest, **named):
        open("\(pausedPath)", "w").close()
        time.sleep(30)
    \(function) = pause
    """
  }

  var pausedPath: String { "\(home)/paused" }

  func waitForPause() -> Bool { waitUntil(seconds: 10) { FileManager.default.fileExists(atPath: pausedPath) } }

  /// Starts a program with the bench's SB_HOME, as a claude on the box starts `~/.sb/bin/sb`.
  func start(
    _ executable: String, _ arguments: [String], input: Data? = nil, env more: [String: String] = [:]
  ) throws -> ShimRun {
    let env = ["PATH": "/usr/bin:/bin", "HOME": home, "SB_HOME": home].merging(more) { $1 }
    let run = try ShimRun(executable: executable, arguments: arguments, environment: env, input: input)
    runs.append(run)
    return run
  }

  /// Answers the request on the connection with one line.
  func answer(_ fd: Int32, _ line: String) throws {
    try UnixSocket.write(fd, Data((line + "\n").utf8))
  }

  /// The next connection to the listener, or nil when none arrives within the seconds.
  func accept(_ seconds: Double = 5) -> Int32? {
    var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    guard poll(&waiting, 1, Int32(seconds * 1000)) == 1 else { return nil }
    let fd = Darwin.accept(listener, nil, nil)
    guard fd >= 0 else { return nil }
    UnixSocket.configure(fd, timeout: 5)
    return fd
  }

  /// The request that the shim sent on the connection.
  func request(_ fd: Int32) throws -> JSON {
    var reader = UnixSocket.LineReader(fd: fd)
    let line = try #require(try reader.next(), "the shim closed the connection before it sent a request")
    return try #require(JSON.parse(String(decoding: line, as: UTF8.self)), "the request is not JSON")
  }
}

/// The count of the carriers of `place` that run below `launched` at any depth, and of all its carriers. The shim
/// is the launched process or one below it, because a python3 from a version manager can run the interpreter as
/// its child.
private func carriers(of place: String, below launched: Process) -> (below: Int, all: Int) {
  let table = ProcessTable.readLocal()
  let found = HostPlacement.carriers(of: place, in: table)
  let below = found.filter { carrier in
    var seen: Set<Int> = []
    var pid = carrier.ppid
    while pid != Int(launched.processIdentifier), seen.insert(pid).inserted, let row = table.row(pid) { pid = row.ppid }
    return pid == Int(launched.processIdentifier)
  }
  return (below.count, found.count)
}

private func withBench(_ socket: ShimBench.Socket = .listening, _ body: (ShimBench) throws -> Void) throws {
  let b = try ShimBench(socket)
  defer { b.close() }
  try body(b)
}

/// A hook payload of the kind, shaped like claude's.
private func payload(_ kind: String, tool: String? = nil, _ more: [String: JSON] = [:]) -> JSON {
  var fields: [String: JSON] = [
    "hook_event_name": .string(kind), "session_id": "c0ffee00-0000-4000-8000-000000000001",
    "transcript_path": "/home/u/.claude/projects/-srv-repo/c0ffee00.jsonl", "permission_mode": "default",
  ]
  if let tool {
    fields["tool_name"] = .string(tool)
    fields["tool_input"] =
      tool == "AskUserQuestion"
      ? ["questions": [["question": "Which fruit?", "header": "Fruit", "options": [["label": "apple"]]]]]
      : ["command": "touch x"]
  }
  return .object(fields.merging(more) { $1 })
}

private let allow: JSON = [
  "hookSpecificOutput": ["hookEventName": "PermissionRequest", "decision": ["behavior": "allow"]]
]

/// The hooks that wait for sbd's answer: a PermissionRequest, and a PreToolUse whose tool is AskUserQuestion.
private let waiting: [(kind: String, tool: String?)] = [
  ("PermissionRequest", "Bash"), ("PermissionRequest", "AskUserQuestion"), ("PermissionRequest", "Edit"),
  ("PreToolUse", "AskUserQuestion"),
]

/// The hooks that send their event and exit.
private let notWaiting: [(kind: String, tool: String?)] = [
  ("SessionStart", nil), ("SessionEnd", nil), ("UserPromptSubmit", nil), ("PreToolUse", "Bash"),
  ("PreToolUse", "Edit"), ("PostToolUse", "Bash"), ("PostToolUse", "AskUserQuestion"), ("PostToolUseFailure", "Bash"),
  ("Notification", nil), ("Stop", nil), ("StopFailure", nil), ("SubagentStart", nil), ("SubagentStop", nil),
]

/// Each way the socket can have no listener, with a hook that waits and one that does not.
private let noListener: [(socket: ShimBench.Socket, kind: String, tool: String?)] = [
  (.missing, "PermissionRequest", "Bash"), (.missing, "PreToolUse", "AskUserQuestion"), (.missing, "Stop", nil),
  (.stale, "PermissionRequest", "Bash"), (.stale, "PreToolUse", "AskUserQuestion"), (.stale, "Stop", nil),
]

/// The shim that sbd writes to `~/.sb/bin/sb-shim` on a host. Each test runs it with python3 against a socket that
/// the test owns, in a folder that stands in for the host's `~/.sb`.
@Suite struct BoxShimTests {
  // MARK: The request

  @Test(.timeLimit(.minutes(1)))
  func theShimSendsAHookRequestWithItsSessionItsPayloadAndAnEventId() throws {
    try withBench { b in
      let sent = payload("Stop", ["last_assistant_message": "Done: \"x\"\nand ✓"])
      let run = try b.hook(sent, session: "abc123")
      let fd = try #require(b.accept(), "the shim did not connect to $SB_HOME/sbd.sock")
      defer { close(fd) }

      let request = try b.request(fd)

      #expect(request["op"] == "hook")
      #expect(request["args"]?["session"] == "abc123")
      #expect(request["args"]?["payload"] == sent)
      let id = try #require(request["args"]?["id"]?.string, "the request names no event id")
      let parsed = try #require(HostEventID(id), "\(id) is not an event id")
      let now = UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
      #expect(parsed.ns <= now && now - parsed.ns < 60_000_000_000, "the id's clock is \(parsed.ns), and now is \(now)")
      #expect(Set(request.object?.keys.map { $0 } ?? []) == ["op", "args"])
      _ = run.wait(5)
    }
  }

  /// The spool line is on disk before sbd can see the request, so an event that sbd recorded is one that the spool
  /// holds.
  @Test(.timeLimit(.minutes(1)))
  func theShimSpoolsTheEventBeforeItSendsTheRequest() throws {
    try withBench { b in
      let run = try b.hook(payload("Stop"))
      let fd = try #require(b.accept())
      defer { close(fd) }

      let request = try b.request(fd)
      let spooled = Spool.parse(b.spool)

      try #require(spooled.lines.count == 1, "the spool held \(spooled.lines.count) lines when the request arrived")
      #expect(spooled.lines[0].id == HostEventID(request["args"]?["id"]?.string ?? ""))
      #expect(spooled.lines[0].session == "s1")
      #expect(spooled.lines[0].payload == request["args"]?["payload"])
      _ = run.wait(5)
    }
  }

  // MARK: A hook that waits

  @Test(.timeLimit(.minutes(1)), arguments: waiting.indices)
  func aHookThatWaitsPrintsSbdsAnswer(index: Int) throws {
    try withBench { b in
      let hook = waiting[index]
      let run = try b.hook(payload(hook.kind, tool: hook.tool))
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      // The answer comes when the card is answered, which can take a day.
      Thread.sleep(forTimeInterval: 2.5)
      let stillWaits = run.running
      try UnixSocket.write(fd, Data((JSON.object(["ok": true, "result": allow]).text + "\n").utf8))
      let result = try #require(run.wait(5), "the shim still runs 5 s after the answer")

      #expect(stillWaits, "\(hook.kind) for \(hook.tool ?? "no tool") did not wait for its answer")
      #expect(result.status == 0)
      #expect(JSON.parse(result.stdout) == allow, "\(result.stdout)")
    }
  }

  /// What sbd can send that is no decision. Claude Code shows a failed hook in the conversation, so the shim prints
  /// nothing and exits 0.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      #"{"ok":true,"result":{}}"#, #"{"ok":true}"#, #"{"ok":true,"result":null}"#,
      #"{"ok":false,"error":"that session is not on mini"}"#, #"{"ok":false,"result":{"hookSpecificOutput":{}}}"#,
      "not json", #"{"ok":true,"result":{"hookSpec"#, "", "close",
    ])
  func aHookThatWaitsPrintsNothingAndExitsZeroWhenSbdGivesNoDecision(reply: String) throws {
    try withBench { b in
      let run = try b.hook(payload("PermissionRequest", tool: "Bash"))
      let fd = try #require(b.accept())
      _ = try b.request(fd)

      if reply != "close" { try UnixSocket.write(fd, Data((reply + "\n").utf8)) }
      close(fd)
      let result = try #require(run.wait(5), "the shim still runs 5 s after sbd closed the connection")

      #expect(result.status == 0)
      #expect(result.stdout.isEmpty, "\(result.stdout)")
      #expect(Spool.parse(b.spool).lines.count == 1)
    }
  }

  // MARK: A hook that does not wait

  @Test(.timeLimit(.minutes(1)), arguments: notWaiting.indices)
  func aHookThatDoesNotWaitExitsBeforeTheTestAnswers(index: Int) throws {
    try withBench { b in
      let hook = notWaiting[index]
      let sent = payload(hook.kind, tool: hook.tool)
      let run = try b.hook(sent)
      let fd = try #require(b.accept())
      defer { close(fd) }
      let request = try b.request(fd)

      // The test never answers.
      let result = try #require(run.wait(3), "\(hook.kind) for \(hook.tool ?? "no tool") waited for an answer")

      #expect(result.status == 0)
      #expect(result.stdout.isEmpty, "\(result.stdout)")
      #expect(request["args"]?["payload"] == sent)
      #expect(Spool.parse(b.spool).lines.count == 1)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHookThatDoesNotWaitPrintsNothingEvenWhenSbdAnswersAtOnce() throws {
    try withBench { b in
      let run = try b.hook(payload("UserPromptSubmit"))
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)
      try? UnixSocket.write(fd, Data((JSON.object(["ok": true, "result": allow]).text + "\n").utf8))

      let result = try #require(run.wait(3))

      #expect(result.status == 0)
      #expect(result.stdout.isEmpty, "\(result.stdout)")
    }
  }

  // MARK: No listener

  @Test(.timeLimit(.minutes(1)), arguments: noListener.indices)
  func withNoListenerTheShimExitsZeroWithin3SecondsAndLeavesOneSpoolLine(index: Int) throws {
    let shape = noListener[index]
    try withBench(shape.socket) { b in
      let sent = payload(shape.kind, tool: shape.tool)

      let run = try b.hook(sent)
      let result = try #require(run.wait(3), "the shim still runs after 3 s with no listener")

      #expect(result.status == 0)
      #expect(result.stdout.isEmpty, "\(result.stdout)")
      let spooled = Spool.parse(b.spool)
      #expect(spooled.lines.map(\.session) == ["s1"])
      #expect(spooled.lines.map(\.payload) == [sent])
      #expect(spooled.firstUnreadable == nil)
      #expect(spooled.complete == b.spool.count, "the spool's last line has no newline")
    }
  }

  /// A listener that takes no connection off its queue. A hook that does not wait has nothing to wait for.
  @Test(.timeLimit(.minutes(1)))
  func aListenerThatNeverAcceptsDoesNotKeepAHookThatDoesNotWait() throws {
    try withBench { b in
      let run = try b.hook(payload("Stop"))

      let result = try #require(run.wait(3), "the shim waited for a listener that never accepted")

      #expect(result.status == 0)
      #expect(result.stdout.isEmpty)
      #expect(Spool.parse(b.spool).lines.count == 1)
    }
  }

  // MARK: The spool

  @Test(.timeLimit(.minutes(1)))
  func eachSpoolLineIsOneVersionedLineThatParsesAsASpoolLine() throws {
    try withBench(.missing) { b in
      let tricky = payload(
        "UserPromptSubmit",
        [
          "prompt": "line one\nline two \"quoted\" \\ back \u{2028}\u{2029} ✓ 🎉 \u{0}", "null": "null", "empty": "",
          "number": "007", "nothing": .null, "nested": ["list": [1, "1", true, 1.5]],
        ])

      for sent in [payload("SessionStart"), tricky, payload("Stop")] { _ = try #require(try b.hook(sent).wait(5)) }

      let data = b.spool
      let text = try #require(String(data: data, encoding: .utf8))
      let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
      try #require(lines.count == 4 && lines[3].isEmpty, "the spool is not three lines that each end in a newline")
      for line in lines.dropLast() {
        let json = try #require(JSON.parse(String(line)), "\(line)")
        #expect(json["v"] == 1)
        #expect(Set(json.object?.keys.map { $0 } ?? []) == ["v", "id", "session", "payload"])
      }
      let parsed = Spool.parse(data)
      #expect(parsed.firstUnreadable == nil)
      #expect(parsed.complete == data.count)
      #expect(parsed.lines.map(\.payload) == [payload("SessionStart"), tricky, payload("Stop")])
      #expect(parsed.lines.map(\.session) == ["s1", "s1", "s1"])
      #expect(parsed.lines.map(\.id) == parsed.lines.map(\.id).sorted(), "a later hook got a lower id")
      #expect(Set(parsed.lines.map(\.id)).count == 3)
      #expect(FileManager.default.fileExists(atPath: "\(b.home)/spool.lock"))
    }
  }

  /// Each line is longer than a pipe's atomic write, so a shim that wrote in pieces or without the lock would
  /// mix two lines. A shim makes its id under the lock, so a shim without the lock could also append its line
  /// behind a line with a later id. Every shim starts and waits for its stdin, and the test then writes every
  /// stdin at once, so the shims spool at the same time.
  @Test(.timeLimit(.minutes(2)), arguments: [2, 12])
  func shimsThatRunAtOnceLeaveOneWholeLineEach(count: Int) throws {
    try withBench(.missing) { b in
      let sent = (0..<count).map { n in
        payload("PostToolUse", tool: "Bash", ["tool_response": .string(String(repeating: "\(n % 10)", count: 200_000))])
      }

      let runs = try (0..<count).map { n in try b.hook(nil, session: "s\(n)") }
      DispatchQueue.concurrentPerform(iterations: count) { n in try? runs[n].send(Data(sent[n].text.utf8)) }
      let results = runs.map { $0.wait(30) }

      #expect(results.allSatisfy { $0?.status == 0 }, "\(results.map { $0?.status })")
      let data = b.spool
      let parsed = Spool.parse(data)
      #expect(
        parsed.firstUnreadable == nil, "a line is torn or mixed with another at byte \(parsed.firstUnreadable ?? -1)")
      #expect(parsed.complete == data.count)
      try #require(parsed.lines.count == count)
      #expect(Set(parsed.lines.map(\.id)).count == count, "two shims made the same id")
      #expect(parsed.lines.map(\.id) == parsed.lines.map(\.id).sorted(), "a line is behind a line with a later id")
      for line in parsed.lines {
        let n = try #require(Int(line.session.dropFirst()))
        #expect(line.payload == sent[n], "the line of s\(n) holds another shim's payload")
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSecondHookAppendsToTheSpoolAndKeepsTheFirstLine() throws {
    try withBench(.missing) { b in
      _ = try #require(try b.hook(payload("SessionStart")).wait(5))
      let first = b.spool

      _ = try #require(try b.hook(payload("Stop")).wait(5))

      #expect(b.spool.prefix(first.count) == first)
      #expect(Spool.parse(b.spool).lines.count == 2)
    }
  }

  // MARK: Nothing to send

  @Test(.timeLimit(.minutes(1)), arguments: [nil, ""] as [String?])
  func aMissingSessionIdWritesNothingAndSendsNothing(session: String?) throws {
    try withBench { b in
      let run = try b.hook(payload("Stop"), session: session)

      let result = try #require(run.wait(5))

      #expect(result.status == 0)
      #expect(result.stdout.isEmpty, "\(result.stdout)")
      #expect(b.spool.isEmpty, "the shim spooled an event that names no session")
      #expect(b.accept(0.3) == nil, "the shim sent a request that names no session")
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "", "not json", "{\"hook_event_name\":", "[1, 2]", "\"text\"", #"{"hook_event_name":"Stop","x":NaN}"#,
      #"{"hook_event_name":"Stop","x":"\ud800"}"#,
    ])
  func aPayloadThatIsNotAJSONObjectWritesNothingAndSendsNothing(input: String) throws {
    try withBench { b in
      let run = try b.hook(Data(input.utf8))

      let result = try #require(run.wait(5))

      #expect(result.status == 0)
      #expect(result.stdout.isEmpty, "\(result.stdout)")
      #expect(b.spool.isEmpty)
      #expect(b.accept(0.3) == nil)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aMissingSBHomeExitsZeroAndPrintsNothing() throws {
    try withBench { b in
      let run = try b.hook(Data(payload("Stop").text.utf8), sbHome: .some(nil))

      let result = try #require(run.wait(5))

      #expect(result.status == 0)
      #expect(result.stdout.isEmpty, "\(result.stdout)")
      #expect(b.spool.isEmpty)
      #expect(b.accept(0.3) == nil)
    }
  }

  /// A spool that the shim can't write must not fail the hook.
  @Test(.timeLimit(.minutes(1)))
  func aSpoolThatCantBeWrittenStillExitsZeroAndPrintsNothing() throws {
    try withBench(.missing) { b in
      try FileManager.default.createDirectory(atPath: b.spoolPath, withIntermediateDirectories: true)

      let result = try #require(try b.hook(payload("Stop")).wait(5))

      #expect(result.status == 0)
      #expect(result.stdout.isEmpty, "\(result.stdout)")
    }
  }
}

// MARK: sb on the box

/// sbd's answer to a `cli` request: the exit status and both streams in base64. A nil `interrupted` leaves the field
/// out, as an older sbd does.
private func cliAnswer(status: Int, stdout: Data = Data(), stderr: Data = Data(), interrupted: Bool? = nil) -> String {
  var result: [String: JSON] = [
    "status": .number(Double(status)), "stdout": .string(stdout.base64EncodedString()),
    "stderr": .string(stderr.base64EncodedString()),
  ]
  if let interrupted { result["interrupted"] = .bool(interrupted) }
  return JSON.object(["ok": true, "result": .object(result)]).text
}

/// The bytes of the request's `stdin`, which are none when the key is absent, or nil when it is not base64.
private func sentStdin(_ request: JSON) -> Data? {
  guard let field = request["args"]?["stdin"] else { return Data() }
  return field.string.flatMap { Data(base64Encoded: $0) }
}

/// The argv of `sb summary set` in each form that `sb` reads as that command.
private let summarySets: [[String]] = [
  ["summary", "set"], ["summary", "set", "--json"], ["summary", "--json", "set"], ["summary", "set", "s1"],
]

/// Commands that never get the box's stdin.
private let noStdin: [[String]] = [
  ["ls", "--json"], ["send", "s1", "hi"], ["summary", "help"], ["summary"], ["hook"],
  ["draft", "post", "s1", "1", "--text", "-"], ["set", "summary"],
]

/// What sbd can write before it closes the connection without an answer that the shim can read. None of them shows
/// that the Mac ran no `sb`. sbd's own answer has a status from 0 to 255, both streams as base64 strings, and
/// `interrupted` as a boolean or not at all.
private let lostAnswers: [String] = [
  "", "\n", #"{"ok":true,"result":{"status":0"#, "not json\n", "[]\n", "{}\n", #"{"ok":0,"error":"boom"}\#n"#,
  #"{"ok":true,"result":[]}\#n"#,
  #"{"ok":true,"result":{"stdout":"","stderr":""}}\#n"#,
  #"{"ok":true,"result":{"status":256,"stdout":"","stderr":""}}\#n"#,
  #"{"ok":true,"result":{"status":512,"stdout":"","stderr":""}}\#n"#,
  #"{"ok":true,"result":{"status":-1,"stdout":"","stderr":""}}\#n"#,
  #"{"ok":true,"result":{"status":1.5,"stdout":"","stderr":""}}\#n"#,
  #"{"ok":true,"result":{"status":true,"stdout":"","stderr":""}}\#n"#,
  #"{"ok":true,"result":{"status":"0","stdout":"","stderr":""}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stderr":""}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":""}}\#n"#,
  #"{"ok":true,"result":{"status":0}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":null,"stderr":""}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":"","stderr":5}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":"not base64!","stderr":""}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":"","stderr":"not base64!"}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":"","stderr":"","interrupted":"true"}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":"","stderr":"","interrupted":"false"}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":"","stderr":"","interrupted":1}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":"","stderr":"","interrupted":0}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":"","stderr":"","interrupted":null}}\#n"#,
  #"{"ok":true,"result":{"status":0,"stdout":"","stderr":"","interrupted":[]}}\#n"#,
]

/// The line that tells how to repeat a `new` with the id.
private func hint(_ id: String) -> String {
  "sb: the session may exist. To try again without making a second one, add --request-id \(id) to the same command"
}

/// The lines of stderr that are not empty.
private func lines(_ stderr: Data) -> [String] {
  String(decoding: stderr, as: UTF8.self).split(separator: "\n").map(String.init)
}

/// The id in the retry hint, or nil unless stderr is one line with an error and then the hint.
private func hintedId(_ stderr: Data) -> String? {
  let lines = String(decoding: stderr, as: UTF8.self).components(separatedBy: "\n")
  guard lines.count == 3, lines[0].hasPrefix("sb: "), lines[0].count > "sb: ".count, lines[2].isEmpty,
    let id = lines[1].components(separatedBy: "--request-id ").last?.components(separatedBy: " ").first,
    lines[1] == hint(id)
  else { return nil }
  return id
}

private func isRequestId(_ id: String) -> Bool { HostPlacement.isPlace(id) }

/// The line that the shim of a `new` prints for the signal, before the hint.
private func signalLine(_ signal: Named<Int32>) -> String {
  signal.value == SIGINT ? "sb: KeyboardInterrupt" : "sb: ended by \(signal.testDescription)"
}

/// Signals by their names, which Python's `signal` module and the shim's message use.
private let hup = Named("SIGHUP", SIGHUP)
private let int = Named("SIGINT", SIGINT)
private let term = Named("SIGTERM", SIGTERM)
private let alarmSignal = Named("SIGALRM", SIGALRM)
/// The signals whose death the shim of a `new` explains.
private let explainedSignals = [
  hup, Named("SIGQUIT", SIGQUIT), alarmSignal, term, Named("SIGUSR1", SIGUSR1),
  Named("SIGUSR2", SIGUSR2),
]

/// The Python statements that fill the pipe or FIFO that `sink` writes to with newlines, and make it stderr.
private let fullStderr = """
  os.set_blocking(sink, False)
  for size in (4096, 1):
      try:
          while True: os.write(sink, b"\\n" * size)
      except BlockingIOError: pass
  os.set_blocking(sink, True)
  os.dup2(sink, 2)
  """

/// The Python statements that make stderr a pipe that is full, or has room for less than the hint, and that nothing
/// reads. The shim holds the read end, so a write waits and never fails.
private func unreadStderr(room: Int) -> String {
  "source, sink = os.pipe()\n\(fullStderr)\nos.read(source, \(room))"
}

/// The Python statements that make stderr a pipe with room that nothing reads, and that fill the pipe when
/// `select` reports the room, as another writer to a shared pipe can.
private let stderrThatFillsAfterACheck = """
  import select
  \(unreadStderr(room: 4096))
  check = select.select
  def fill(readers, writers, *rest):
      ready = check(readers, writers, *rest)
      if ready[1]:
          os.set_blocking(2, False)
          try: os.write(2, b"\\n" * 4096)
          except BlockingIOError: pass
          os.set_blocking(2, True)
      return ready
  select.select = fill
  """

/// How a run ended: the signal for a death by one, and the exit status otherwise.
private enum Ending: Equatable {
  case signal(Int32)
  case exit(Int32)

  init(_ run: ShimRun, status: Int32) { self = run.signalThatEnded.map(Ending.signal) ?? .exit(status) }

  /// The ending that the signal gives the shim: Ctrl-C exits 1, and another signal ends it.
  init(of signal: Int32) { self = signal == SIGINT ? .exit(1) : .signal(signal) }
}

/// The Python statements that give each explained signal its default action, and SIGINT Python's own handler. The
/// test runner can ignore any of them, and the shim would inherit that. SIGQUIT leaves no core file.
private let defaultSignals = """
  import resource, signal
  resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
  signal.signal(signal.SIGINT, signal.default_int_handler)
  for name in \(explainedSignals.map(\.testDescription)): signal.signal(getattr(signal, name), signal.SIG_DFL)
  """

/// `sb-shim cli`, which the box's `~/.sb/bin/sb` runs: it sends its argv in one `cli` request to
/// `$SB_HOME/sbd.sock`, then writes the answer's bytes and exits with its status. Each test runs it with python3
/// against a socket that the test owns.
@Suite struct BoxShimCLITests {
  // MARK: The request

  @Test(.timeLimit(.minutes(1)))
  func theShimSendsOneCliRequestWithItsArgvItsFolderItsSessionAndClaudecode() throws {
    try withBench { b in
      let argv = ["send", "s1", "a b", "", "$(touch x)", "--json", "é ✓ 🎉", "line\nbreak", "SB_HOME=/x"]
      let run = try b.cli(argv, env: ["SB_SESSION_ID": "s1a2b3", "CLAUDECODE": "1"])
      let fd = try #require(b.accept(), "the shim did not connect to $SB_HOME/sbd.sock")
      defer { close(fd) }

      let request = try b.request(fd)
      try b.answer(fd, cliAnswer(status: 0))
      _ = run.wait(5)

      #expect(Set(request.object?.keys.map { $0 } ?? []) == ["op", "args"])
      #expect(request["op"] == "cli")
      let keys = Set(request["args"]?.object?.keys.map { $0 } ?? [])
      #expect(keys.isSubset(of: ["argv", "cwd", "session", "claudecode", "stdin", "place", "requestId"]), "\(keys)")
      #expect(request["args"]?["argv"] == .array(argv.map(JSON.string)))
      #expect(request["args"]?["cwd"]?.string.map(real) == real(b.work))
      #expect(request["args"]?["session"] == "s1a2b3")
      #expect(request["args"]?["claudecode"] == "1")
      #expect(sentStdin(request) == Data())
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func withoutSBSessionIdOrClaudecodeTheRequestLeavesThoseKeysOut() throws {
    try withBench { b in
      let run = try b.cli(["ls", "--json"])
      let fd = try #require(b.accept())
      defer { close(fd) }

      let request = try b.request(fd)
      try b.answer(fd, cliAnswer(status: 0))
      _ = run.wait(5)

      #expect(request["args"]?["session"] == nil)
      #expect(request["args"]?["claudecode"] == nil)
    }
  }

  /// Until sbd answers, a child of the shim carries the mark of the request's place in its argv, which is how sbd
  /// finds the shim's session on the host. The child ends with the shim.
  @Test(.timeLimit(.minutes(1)))
  func untilTheAnswerAChildOfTheShimCarriesTheMarkOfTheRequestsPlace() throws {
    try withBench { b in
      let run = try b.cli(["ls"], env: ["SB_SESSION_ID": "s1"])
      let fd = try #require(b.accept())
      defer { close(fd) }
      let request = try b.request(fd)
      let place = try #require(request["args"]?["place"]?.string)

      let held = carriers(of: place, below: run.process)
      try b.answer(fd, cliAnswer(status: 0))
      _ = try #require(run.wait(5))

      #expect(HostPlacement.isPlace(place), "\(place)")
      #expect(held == (1, 1), "\(held)")
      #expect(carriers(of: place, below: run.process).all == 0)
    }
  }

  /// The shim's environment can tell a shell to end `read` early or to run other code first. The child is a shell,
  /// and it runs until the answer whatever the shim's environment holds. `TMOUT=1` ends the `read` of a shell that
  /// takes it after 1 s, so each row looks for the child 1.5 s after the request.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "nothing more", "TMOUT=1", "an exported function named read", "ENV names a script that exits",
      "python3 is a launcher that runs Python as its child",
    ])
  func theChildRunsUntilTheAnswerWhateverTheShimsEnvironmentHolds(environment: String) throws {
    try withBench { b in
      let exits = "\(b.home)/exits.sh"
      try Data("exit 0\n".utf8).write(to: URL(fileURLWithPath: exits))
      let more: [String: String] =
        switch environment {
        case "TMOUT=1": ["TMOUT": "1"]
        case "an exported function named read": ["BASH_FUNC_read%%": "() { exit 0; }"]
        case "ENV names a script that exits": ["ENV": exits]
        default: [:]
        }
      // A version manager's python3 can run the interpreter as its child, so the shim is not the launched process.
      let launcher = "\(b.home)/python3"
      // The interpreter's path goes in a variable, so the shell never parses it.
      try Data("#!/bin/sh\n\"$SB_TEST_PYTHON\" \"$@\"\nexit $?\n".utf8).write(to: URL(fileURLWithPath: launcher))
      chmod(launcher, 0o755)
      let launched = environment.hasPrefix("python3 is a launcher")
      let run = try b.cli(
        ["ls"], env: launched ? ["SB_TEST_PYTHON": b.python] : more, python: launched ? launcher : nil)
      let fd = try #require(b.accept())
      defer { close(fd) }
      let place = try #require(try b.request(fd)["args"]?["place"]?.string)

      usleep(1_500_000)
      let held = carriers(of: place, below: run.process)
      try b.answer(fd, cliAnswer(status: 0))
      _ = try #require(run.wait(5))

      #expect(held == (1, 1), "\(held)")
    }
  }

  /// The user's process limit keeps the shim from starting the child. Without the child sbd would run the command
  /// as no session's, so the shim sends nothing.
  @Test(.timeLimit(.minutes(1)))
  func aShimThatCantStartItsChildExits1AndSendsNothing() throws {
    try withBench { b in
      // The limit is set inside Python, because a python3 that a version manager wraps forks before it runs Python.
      let run = try b.cli(
        ["send", "s2", "hi"], after: "import resource; resource.setrlimit(resource.RLIMIT_NPROC, (1, 1))")

      let result = try #require(run.waitForBytes(10), "the shim still runs")

      #expect(result.status == 1)
      let stderr = String(decoding: result.stderr, as: UTF8.self)
      #expect(stderr.hasPrefix("sb: can't start the process that shows Switchboard which session runs sb"), "\(stderr)")
      #expect(b.accept(0.2) == nil, "the shim sent the command")
    }
  }

  /// Decision 16: a command's answer could be stale after a reconnect.
  @Test(.timeLimit(.minutes(1)))
  func theCliRequestIsNeverSpooled() throws {
    try withBench { b in
      let run = try b.cli(["ls"], env: ["SB_SESSION_ID": "s1"])
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)
      try b.answer(fd, cliAnswer(status: 0))

      _ = try #require(run.wait(5))

      #expect(b.spool.isEmpty)
    }
  }

  // MARK: stdin

  @Test(.timeLimit(.minutes(1)), arguments: summarySets)
  func summarySetSendsTheWholeStdinAsBase64(argv: [String]) throws {
    try withBench { b in
      let card = Data([0xFF, 0x00, 0x0A]) + Data(#"{"summary":"Done: \"x\"\nand ✓"}"#.utf8)
      let run = try b.cli(argv, env: ["SB_SESSION_ID": "s1", "CLAUDECODE": "1"], input: card)
      let fd = try #require(b.accept())
      defer { close(fd) }

      let request = try b.request(fd)
      try b.answer(fd, cliAnswer(status: 0))
      _ = run.wait(5)

      #expect(sentStdin(request) == card, "\(argv)")
    }
  }

  /// stdin stays open, so a shim that read it would never send its request.
  @Test(.timeLimit(.minutes(1)), arguments: noStdin)
  func aCommandOtherThanSummarySetSendsNoStdinAndDoesNotReadIt(argv: [String]) throws {
    try withBench { b in
      let run = try b.cli(argv, env: ["SB_SESSION_ID": "s1"])
      let fd = try #require(b.accept(), "the shim sent no request for \(argv)")
      defer { close(fd) }

      let request = try b.request(fd)
      try b.answer(fd, cliAnswer(status: 0))
      _ = run.wait(5)

      #expect(sentStdin(request) == Data(), "\(argv)")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aCommandOtherThanSummarySetSendsNoneOfAStdinThatIsThere() throws {
    try withBench { b in
      let secret = Data("a secret on the box".utf8)
      let run = try b.cli(["send", "s1", "hi"], input: secret)
      let fd = try #require(b.accept())
      defer { close(fd) }

      let request = try b.request(fd)
      try b.answer(fd, cliAnswer(status: 0))
      _ = run.wait(5)

      #expect(sentStdin(request) == Data())
      #expect(!request.text.contains(secret.base64EncodedString()))
    }
  }

  // MARK: The answer

  /// The bytes are not UTF-8, and they hold a NUL and no final newline.
  @Test(.timeLimit(.minutes(1)), arguments: [0, 1, 3, 255])
  func theShimWritesTheAnswersBytesAndExitsWithItsStatus(status: Int) throws {
    try withBench { b in
      let stdout = Data([0xFF, 0xFE, 0x00, 0x61, 0x0A, 0xC3, 0x28])
      let stderr = Data([0x80, 0x65, 0x00, 0x1B, 0x5B, 0x32, 0x4A])
      let run = try b.cli(["ls"])
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try b.answer(fd, cliAnswer(status: status, stdout: stdout, stderr: stderr))
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after the answer")

      #expect(result.status == Int32(status))
      #expect(result.stdout == stdout)
      #expect(result.stderr == stderr)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [["ls"], ["new", "~/repo"]], [0, 1])
  func theShimReadsAnAnswerThatComesLateOrInPieces(argv: [String], firstPiece: Int) throws {
    try withBench { b in
      let run = try b.cli(argv)
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)
      let answer = Data((cliAnswer(status: 3, stdout: Data("made s1\n".utf8)) + "\n").utf8)

      try UnixSocket.write(fd, answer.prefix(firstPiece))
      usleep(300_000)
      try UnixSocket.write(fd, answer.dropFirst(firstPiece))
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after the answer")

      #expect(result.status == 3)
      #expect(result.stdout == Data("made s1\n".utf8))
      #expect(result.stderr.isEmpty, "\(String(decoding: result.stderr, as: UTF8.self))")
    }
  }

  /// The request is larger than the socket's buffer, so the shim waits for sbd while it sends.
  @Test(.timeLimit(.minutes(1)))
  func aRequestThatSbdReadsLateArrivesWhole() throws {
    try withBench { b in
      let prompt = String(repeating: "x", count: 300_000)
      let run = try b.cli(["send", "s1", prompt])
      let fd = try #require(b.accept())
      defer { close(fd) }

      usleep(300_000)
      let request = try b.request(fd)
      try b.answer(fd, cliAnswer(status: 0))
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after the answer")

      #expect(request["args"]?["argv"] == .array(["send", "s1", .string(prompt)]))
      #expect(result.status == 0)
      #expect(result.stderr.isEmpty, "\(String(decoding: result.stderr, as: UTF8.self))")
    }
  }

  /// A process can start the shim with a thousand descriptors open, and `select` takes no descriptor from 1024.
  @Test(.timeLimit(.minutes(1)), arguments: [["ls"], ["new", "~/repo"]])
  func theShimReadsAnAnswerOnASocketWithAHighDescriptorNumber(argv: [String]) throws {
    try withBench { b in
      let run = try b.cli(
        argv,
        after: """
          import resource
          hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]
          resource.setrlimit(resource.RLIMIT_NOFILE, (min(4096, hard), hard))
          while os.dup(0) < 1023: pass
          """)
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try b.answer(fd, cliAnswer(status: 0, stdout: Data("listed\n".utf8)))
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after the answer")

      #expect(result.status == 0)
      #expect(result.stdout == Data("listed\n".utf8))
      #expect(result.stderr.isEmpty, "\(String(decoding: result.stderr, as: UTF8.self))")
    }
  }

  /// The bench's shim waits 2 s where the real one waits 660 s. sbd sends nothing, or one byte and no more.
  @Test(.timeLimit(.minutes(1)), arguments: ["", "{"])
  func theShimStopsWaitingForAnAnswerAfterItsLimit(sent: String) throws {
    try withBench { b in
      let limit = "CLI_ANSWER_SECONDS = 660"
      try #require(BoxShim.source.contains(limit))
      let source = BoxShim.source.replacingOccurrences(of: limit, with: "CLI_ANSWER_SECONDS = 2")
      try Data(source.utf8).write(to: URL(fileURLWithPath: b.shim))
      let run = try b.cli(["ls"])
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try UnixSocket.write(fd, Data(sent.utf8))
      let result = try #require(run.waitForBytes(10), "the shim still waits 10 s after its request")

      #expect(result.status == 1)
      #expect(String(decoding: result.stderr, as: UTF8.self) == "sb: timed out\n")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anOutputLargerThanAPipesBufferArrivesWhole() throws {
    try withBench { b in
      let stdout = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
      let run = try b.cli(["events", "--json"])
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try b.answer(fd, cliAnswer(status: 0, stdout: stdout))
      let result = try #require(run.waitForBytes(10))

      #expect(result.status == 0)
      #expect(result.stdout == stdout)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aFailureAnswerPrintsTheErrorAndExits1() throws {
    try withBench { b in
      let run = try b.cli(["send", "l1", "hi"])
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try b.answer(fd, #"{"ok":false,"error":"that session is not on mini"}"#)
      let result = try #require(run.waitForBytes(5))

      #expect(result.status == 1)
      #expect(result.stdout.isEmpty)
      #expect(String(decoding: result.stderr, as: UTF8.self) == "sb: that session is not on mini\n")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: lostAnswers)
  func anAnswerThatTheShimCantReadExits1(reply: String) throws {
    try withBench { b in
      let run = try b.cli(["ls"])
      let fd = try #require(b.accept())
      _ = try b.request(fd)

      if !reply.isEmpty { try UnixSocket.write(fd, Data(reply.utf8)) }
      close(fd)
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after sbd closed the connection")

      #expect(result.status == 1, "\(reply)")
      #expect(result.stdout.isEmpty)
      #expect(!String(decoding: result.stderr, as: UTF8.self).contains("--request-id"))
    }
  }

  // MARK: The retry id of `sb new`

  @Test(.timeLimit(.minutes(1)), arguments: lostAnswers)
  func aNewWhoseAnswerIsLostPrintsTheIdThatItSent(reply: String) throws {
    try withBench { b in
      let run = try b.cli(["new", "~/repo"])
      let fd = try #require(b.accept())
      let sent = try #require(try b.request(fd)["args"]?["requestId"]?.string)

      if !reply.isEmpty { try UnixSocket.write(fd, Data(reply.utf8)) }
      close(fd)
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after sbd closed the connection")

      #expect(result.status == 1)
      #expect(result.stdout.isEmpty)
      #expect(hintedId(result.stderr) == sent, "\(String(decoding: result.stderr, as: UTF8.self))")
    }
  }

  /// `sb` reads the flag only as a word of its own, so `--request-id=x` gives it no id. An id that the shim added to
  /// argv would look like the user's own.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [["new"], ["new", "~/repo", "--json"], ["new", "~/repo", "--request-id=x"]])
  func aNewWithoutTheFlagSendsAnIdBesideItsArgv(argv: [String]) throws {
    try withBench { b in
      let run = try b.cli(argv)
      let fd = try #require(b.accept())
      let args = try b.request(fd)["args"]
      close(fd)
      let result = try #require(run.waitForBytes(5))

      let sent = try #require(args?["requestId"]?.string)
      #expect(isRequestId(sent), "\(sent)")
      #expect(sent != args?["place"]?.string, "the printed id is the request's secret place")
      #expect(args?["argv"] == .array(argv.map(JSON.string)))
      #expect(hintedId(result.stderr) == sent, "\(String(decoding: result.stderr, as: UTF8.self))")
    }
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ["new", "~/repo", "--request-id", "mine"], ["new", "~/repo", "--prompt", "--request-id"], ["ls"],
      ["send", "s1", "new"], ["spawn", "--repo", "o/n", "--prompt", "p"],
    ])
  func aCommandThatTheShimPicksNoIdForSendsNoneAndPrintsNone(argv: [String]) throws {
    try withBench { b in
      let run = try b.cli(argv)
      let fd = try #require(b.accept())
      let args = try #require(try b.request(fd)["args"]?.object)
      close(fd)
      let result = try #require(run.waitForBytes(5))

      let stderr = String(decoding: result.stderr, as: UTF8.self)
      #expect(args["requestId"] == nil)
      #expect(result.status == 1)
      #expect(stderr.hasPrefix("sb: "), "\(stderr)")
      #expect(!stderr.contains("--request-id"), "\(stderr)")
    }
  }

  /// The request is larger than the socket's buffer, so the shim is still sending when the connection closes.
  @Test(.timeLimit(.minutes(1)))
  func aNewWhoseRequestIsCutOffPrintsAnId() throws {
    try withBench { b in
      let run = try b.cli(["new", "~/repo", "--prompt", String(repeating: "x", count: 300_000)])
      close(try #require(b.accept()))

      let result = try #require(run.waitForBytes(5))

      let stderr = String(decoding: result.stderr, as: UTF8.self)
      #expect(result.status == 1)
      #expect(hintedId(result.stderr).map(isRequestId) == true, "\(stderr)")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [["new", "~/repo"], ["ls"]])
  func ctrlCDuringTheWaitNamesTheInterruptAndPrintsTheIdOfANew(argv: [String]) throws {
    try withBench { b in
      let run = try b.cli(argv, after: defaultSignals)
      let fd = try #require(b.accept())
      defer { close(fd) }
      let args = try b.request(fd)["args"]

      try #require(run.signalAfterRequest(SIGINT) == 0)
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after SIGINT")

      let stderr = String(decoding: result.stderr, as: UTF8.self)
      #expect(result.status == 1)
      #expect(stderr.hasPrefix("sb: KeyboardInterrupt\n"), "\(stderr)")
      #expect(hintedId(result.stderr) == args?["requestId"]?.string, "\(stderr)")
      #expect(stderr.contains("--request-id") == (argv.first == "new"), "\(stderr)")
    }
  }

  /// sbd refuses a request only when it ran no `sb`. A decoded answer holds what `sb` printed, with any id in it.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (#"{"ok":false,"error":"boom"}"#, "sb: boom\n"),
      (cliAnswer(status: 1, stderr: Data("sb: no such folder".utf8)), "sb: no such folder"),
    ])
  func aNewThatSbdAnsweredPrintsOnlyThatAnswer(answer: String, printed: String) throws {
    try withBench { b in
      let run = try b.cli(["new", "~/repo"])
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try b.answer(fd, answer)
      let result = try #require(run.waitForBytes(5))

      #expect(result.status == 1)
      #expect(result.stderr == Data(printed.utf8), "\(String(decoding: result.stderr, as: UTF8.self))")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aNewWhoseAnswerCantBeWrittenToStdoutPrintsTheIdOnlyForAMarkedAnswer(interrupted: Bool) throws {
    try withBench { b in
      // A write to a descriptor that is open only for reading fails.
      let run = try b.cli(["new", "~/repo"], after: "os.dup2(os.open(os.devnull, os.O_RDONLY), 1)")
      let fd = try #require(b.accept())
      defer { close(fd) }
      let sent = try b.request(fd)["args"]?["requestId"]?.string

      try b.answer(fd, cliAnswer(status: 0, stdout: Data("made s1".utf8), interrupted: interrupted))
      let result = try #require(run.waitForBytes(5))

      let stderr = String(decoding: result.stderr, as: UTF8.self)
      #expect(result.status == 1)
      #expect(stderr.hasPrefix("sb: "), "\(stderr)")
      #expect(hintedId(result.stderr) == (interrupted ? sent : nil), "\(stderr)")
      #expect(stderr.contains("--request-id") == interrupted, "\(stderr)")
    }
  }

  // MARK: A `new` that a signal ends

  @Test(.timeLimit(.minutes(1)), arguments: explainedSignals)
  func aSignalDuringTheWaitOfANewPrintsTheIdAndStillEndsTheShim(signal: Named<Int32>) throws {
    try withBench { b in
      let run = try b.cli(["new", "~/repo"], after: defaultSignals)
      let fd = try #require(b.accept())
      defer { close(fd) }
      let sent = try #require(try b.request(fd)["args"]?["requestId"]?.string)

      try #require(run.signalAfterRequest(signal.value) == 0)
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after \(signal.testDescription)")

      #expect(run.signalThatEnded == signal.value, "status \(result.status)")
      #expect(result.stdout.isEmpty)
      #expect(
        String(decoding: result.stderr, as: UTF8.self) == "sb: ended by \(signal.testDescription)\n\(hint(sent))\n")
    }
  }

  @Test(
    .timeLimit(.minutes(1)), arguments: [["ls"], ["new", "~/repo", "--request-id", "mine"]],
    [hup, term])
  func aSignalEndsACommandThatTheShimPicksNoIdForWithNoOutput(argv: [String], signal: Named<Int32>) throws {
    try withBench { b in
      let run = try b.cli(argv, after: defaultSignals)
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try #require(run.signalAfterRequest(signal.value) == 0)
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after \(signal.testDescription)")

      #expect(run.signalThatEnded == signal.value, "status \(result.status)")
      #expect(result.stdout.isEmpty)
      #expect(result.stderr.isEmpty, "\(String(decoding: result.stderr, as: UTF8.self))")
    }
  }

  /// The signal rows read how the launched process ended. An exit with 128 plus a signal is not a death by it.
  @Test(.timeLimit(.minutes(1)), arguments: [("exit 143", nil), ("kill -TERM $$", SIGTERM)] as [(String, Int32?)])
  func onlyADeathByASignalReadsAsOne(script: String, signal: Int32?) throws {
    try withBench { b in
      let run = try b.start("/bin/sh", ["-c", script])

      _ = try #require(run.waitForBytes(5))

      #expect(run.signalThatEnded == signal)
    }
  }

  /// A signal to a python3 that runs the interpreter as its child doesn't reach the shim, and that python3 exits
  /// with a status for a death of its child. So the bench runs the interpreter.
  /// The launcher can set a variable that changes how Python encodes what it prints, as the test run's own
  /// environment can.
  @Test(.timeLimit(.minutes(1)), arguments: ["", "export PYTHONIOENCODING=utf-16\n"])
  func theBenchRunsTheInterpreterOfAPython3ThatRunsItAsItsChild(setup: String) throws {
    try withBench { b in
      let launcher = "\(b.home)/python3"
      let check = "[ \"$PROBE$PYTHONEXECUTABLE\" = 1 ] || exit 1\n"
      try Data("#!/bin/sh\n\(check)\(setup)\(shellQuote(b.python)) \"$@\"\nexit $?\n".utf8)
        .write(to: URL(fileURLWithPath: launcher))
      chmod(launcher, 0o755)

      let environment = [
        "PATH": "/usr/bin:/bin", "PROBE": "1", "PYTHONEXECUTABLE": "/missing", "PYTHONIOENCODING": "utf-16",
      ]
      #expect(ShimBench.interpreter(of: launcher, environment: environment) == b.python)
      #expect(ShimBench.interpreter(of: "\(b.home)/missing") == nil)
    }
  }

  /// `nohup sb new` starts the shim with SIGHUP ignored.
  @Test(.timeLimit(.minutes(1)), arguments: explainedSignals + [int])
  func aSignalThatTheShimInheritsIgnoredDoesNotEndANew(signal: Named<Int32>) throws {
    try withBench { b in
      let run = try b.cli(
        ["new", "~/repo"], after: defaultSignals + "\nsignal.signal(signal.\(signal.testDescription), signal.SIG_IGN)")
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try #require(run.signalAfterRequest(signal.value) == 0)
      try b.answer(fd, cliAnswer(status: 3, stdout: Data("made s1\n".utf8)))
      let result = try #require(run.waitForBytes(5))

      #expect(Ending(run, status: result.status) == .exit(3))
      #expect(result.stdout == Data("made s1\n".utf8))
      #expect(result.stderr.isEmpty, "\(String(decoding: result.stderr, as: UTF8.self))")
    }
  }

  /// A closing terminal can send SIGHUP twice, and a user can press Ctrl-C twice. stderr is a full FIFO, so the shim
  /// is still printing when the second signal arrives. Python doesn't buffer stderr, as with PYTHONUNBUFFERED, so a
  /// write that the second signal cut off would be lost.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (hup, hup), (hup, term), (int, int), (int, term), (term, int), (term, alarmSignal), (alarmSignal, alarmSignal),
    ])
  func aSecondSignalDoesNotCutOffTheId(first: Named<Int32>, second: Named<Int32>) throws {
    try withBench { b in
      let fifo = try Fifo(in: b.home)
      let run = try b.cli(
        ["new", "~/repo"], after: defaultSignals + "\nsink = os.open('\(fifo.path)', os.O_WRONLY)\n" + fullStderr,
        env: ["PYTHONUNBUFFERED": "1"])
      let fd = try #require(b.accept())
      defer { close(fd) }
      let sent = try #require(try b.request(fd)["args"]?["requestId"]?.string)

      try #require(run.signalAfterRequest(first.value) == 0)
      // A shim that takes longer than this to handle the first signal still passes.
      usleep(300_000)
      // The shim is gone here when it did not wait for its stderr.
      kill(run.pid, second.value)
      let printed = lines(try #require(fifo.drain(), "the shim still holds stderr"))
      let result = try #require(run.waitForBytes(5))

      let ending = Ending(run, status: result.status)
      #expect(
        ending == Ending(of: first.value) || ending == Ending(of: second.value), "status \(result.status)")
      #expect(printed.contains(hint(sent)), "\(printed)")
    }
  }

  /// A caller can share a non-blocking pipe with the shim. A write to it fails at once while it is full.
  @Test(.timeLimit(.minutes(1)))
  func aSignalWaitsForAFullStderrThatDoesNotBlock() throws {
    try withBench { b in
      let fifo = try Fifo(in: b.home)
      let run = try b.cli(
        ["new", "~/repo"],
        after: defaultSignals + "\nsink = os.open('\(fifo.path)', os.O_WRONLY)\n" + fullStderr
          + "\nos.set_blocking(2, False)")
      let fd = try #require(b.accept())
      defer { close(fd) }
      let sent = try #require(try b.request(fd)["args"]?["requestId"]?.string)

      try #require(run.signalAfterRequest(SIGTERM) == 0)
      usleep(300_000)
      let printed = lines(try #require(fifo.drain(), "the shim still holds stderr"))
      _ = try #require(run.waitForBytes(5))

      #expect(run.signalThatEnded == SIGTERM)
      #expect(printed == ["sb: ended by SIGTERM", hint(sent)], "\(printed)")
    }
  }

  /// `sb new 2>&-` starts the shim without descriptor 2, so the socket to sbd gets that number.
  @Test(.timeLimit(.minutes(1)), arguments: [term, int])
  func aSignalWithStderrClosedWritesNothingToSbd(signal: Named<Int32>) throws {
    try withBench { b in
      let run = try b.cli(["new", "~/repo"], after: defaultSignals + "\nimport sys\nos.close(2)\nsys.stderr = None")
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try #require(run.signalAfterRequest(signal.value) == 0)
      let result = try #require(run.waitForBytes(5))
      var byte: UInt8 = 0

      #expect(Ending(run, status: result.status) == Ending(of: signal.value), "status \(result.status)")
      #expect(read(fd, &byte, 1) == 0, "the shim wrote to sbd after the request")
    }
  }

  /// A signal ends the shim whether or not stderr takes the hint. A full pipe that nothing reads never takes it, so
  /// the shim stops waiting after HINT_SECONDS.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      Named("stderr is open only for reading", "os.dup2(os.open(os.devnull, os.O_RDONLY), 2)"),
      Named("nobody reads stderr", "source, sink = os.pipe(); os.close(source); os.dup2(sink, 2)"),
      Named("stderr is full and stays full", unreadStderr(room: 0)),
      Named("stderr has room for less than the hint", unreadStderr(room: 40)),
      Named(
        "stderr is full and the shim inherits a mask that blocks SIGALRM",
        "signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGALRM])\n" + unreadStderr(room: 0)),
      Named("another writer fills stderr after a check for room", stderrThatFillsAfterACheck),
    ], [term, int])
  func aSignalEndsANewWhoseStderrCantBeWritten(_ stderr: Named<String>, signal: Named<Int32>) throws {
    try withBench { b in
      let run = try b.cli(["new", "~/repo"], after: defaultSignals + "\n" + stderr.value)
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try #require(run.signalAfterRequest(signal.value) == 0)
      let result = try #require(run.waitForBytes(10), "the shim still runs 10 s after \(signal.testDescription)")

      #expect(Ending(run, status: result.status) == Ending(of: signal.value), "status \(result.status)")
    }
  }

  /// One signal each 0.5 s must not move the time at which the shim stops waiting for a stderr that nothing reads.
  @Test(.timeLimit(.minutes(1)))
  func signalsThatKeepArrivingDoNotKeepAShimWhoseStderrIsFull() throws {
    try withBench { b in
      let run = try b.cli(["new", "~/repo"], after: defaultSignals + "\n" + unreadStderr(room: 0))
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      let ended = waitUntil(seconds: 10) {
        if run.running { kill(run.pid, SIGTERM) }
        usleep(500_000)
        return !run.running
      }

      try #require(ended, "the shim still runs after 10 s of SIGTERM")
      #expect(run.signalThatEnded == SIGTERM)
    }
  }

  /// One signal each ms arrives faster than the shim prints. A handler that starts inside the handler of each
  /// earlier signal uses up the stack, and the shim then dies by SIGSEGV with nothing printed.
  @Test(.timeLimit(.minutes(1)), arguments: [[term], [int], [hup, term]])
  func manySignalsPrintTheIdOnceAndEndTheShimAsTheFirst(signals: [Named<Int32>]) throws {
    try withBench { b in
      let fifo = try Fifo(in: b.home)
      let run = try b.cli(
        ["new", "~/repo"], after: defaultSignals + "\nsink = os.open('\(fifo.path)', os.O_WRONLY)\n" + fullStderr)
      let fd = try #require(b.accept())
      defer { close(fd) }
      let sent = try #require(try b.request(fd)["args"]?["requestId"]?.string)

      // The shim waits 2 s for stderr, so the test reads it well before that.
      let stop = ContinuousClock.now + .seconds(1)
      var index = 0
      // A handler that names a later signal passes when only one arrives.
      while run.running && (index < 2 || ContinuousClock.now < stop) {
        kill(run.pid, signals[index % signals.count].value)
        index += 1
        usleep(1_000)
      }
      let printed = lines(try #require(fifo.drain(), "the shim still holds stderr"))
      let result = try #require(run.waitForBytes(5))

      #expect(Ending(run, status: result.status) == Ending(of: signals[0].value), "status \(result.status)")
      #expect(printed == [signalLine(signals[0]), hint(sent)], "\(printed)")
    }
  }

  /// macOS reports a pipe as writable only when it has room for 512 bytes, which is more than the hint needs.
  @Test(.timeLimit(.minutes(1)))
  func aSignalPrintsTheIdToAStderrWithRoomForNoMoreThanIt() throws {
    try withBench { b in
      let fifo = try Fifo(in: b.home)
      let run = try b.cli(
        ["new", "~/repo"], after: defaultSignals + "\nsink = os.open('\(fifo.path)', os.O_WRONLY)\n" + fullStderr)
      let fd = try #require(b.accept())
      defer { close(fd) }
      let sent = try #require(try b.request(fd)["args"]?["requestId"]?.string)
      try #require(fifo.take(200), "stderr is not full")

      try #require(run.signalAfterRequest(SIGTERM) == 0)
      // The test reads the rest only after the shim ended, so the shim printed into the room that it had.
      let result = try #require(run.waitForBytes(10), "the shim still runs 10 s after SIGTERM")
      let printed = lines(try #require(fifo.drain(), "the shim still holds stderr"))

      #expect(run.signalThatEnded == SIGTERM, "status \(result.status)")
      #expect(printed == ["sb: ended by SIGTERM", hint(sent)], "\(printed)")
    }
  }

  /// A stream socket that is nearly full takes fewer bytes than a write asks for.
  @Test(.timeLimit(.minutes(1)), arguments: [term, int])
  func aSignalPrintsTheWholeIdToAStderrThatTakesAFewBytesPerWrite(signal: Named<Int32>) throws {
    try withBench { b in
      let run = try b.cli(
        ["new", "~/repo"],
        after: defaultSignals + "\nwrite = os.write\nos.write = lambda fd, data: write(fd, bytes(data)[:7])")
      let fd = try #require(b.accept())
      defer { close(fd) }
      let sent = try #require(try b.request(fd)["args"]?["requestId"]?.string)

      try #require(run.signalAfterRequest(signal.value) == 0)
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after \(signal.testDescription)")

      #expect(Ending(run, status: result.status) == Ending(of: signal.value), "status \(result.status)")
      #expect(lines(result.stderr) == [signalLine(signal), hint(sent)])
    }
  }

  /// The request is larger than the socket's buffer and the test reads one byte of it, so the shim is still sending.
  @Test(.timeLimit(.minutes(1)))
  func aSignalWhileTheRequestOfANewIsSentPrintsAnId() throws {
    try withBench { b in
      let run = try b.cli(
        ["new", "~/repo", "--prompt", String(repeating: "x", count: 300_000)], after: defaultSignals)
      let fd = try #require(b.accept())
      defer { close(fd) }
      var byte: UInt8 = 0
      try #require(recv(fd, &byte, 1, 0) == 1)

      try #require(kill(run.pid, SIGTERM) == 0)
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after SIGTERM")

      let stderr = String(decoding: result.stderr, as: UTF8.self)
      #expect(run.signalThatEnded == SIGTERM, "status \(result.status)")
      #expect(stderr.hasPrefix("sb: ended by SIGTERM\n"), "\(stderr)")
      #expect(hintedId(result.stderr).map(isRequestId) == true, "\(stderr)")
    }
  }

  /// The Mac got no request, so there is nothing to repeat safely.
  @Test(.timeLimit(.minutes(1)))
  func aSignalBeforeTheRequestOfANewIsSentPrintsNothing() throws {
    try withBench { b in
      let run = try b.cli(
        ["new", "~/repo"], after: defaultSignals + "\n" + b.pausing(at: "socket.socket.connect"))
      try #require(b.waitForPause(), "the shim did not reach its connect")

      try #require(kill(run.pid, SIGTERM) == 0)
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after SIGTERM")

      #expect(run.signalThatEnded == SIGTERM, "status \(result.status)")
      #expect(result.stderr.isEmpty, "\(String(decoding: result.stderr, as: UTF8.self))")
    }
  }

  /// The test reads one byte of an answer far larger than the FIFO's buffer, so the shim is still writing it. The
  /// answer's stderr holds only newlines, which `lines` leaves out.
  @Test(.timeLimit(.minutes(1)), arguments: [term, int], ["stdout", "stderr"])
  func aSignalWhileTheAnswerOfANewIsWrittenPrintsTheId(signal: Named<Int32>, stream: String) throws {
    try withBench { b in
      let fifo = try Fifo(in: b.home)
      let onStdout = stream == "stdout"
      let run = try b.cli(
        ["new", "~/repo"],
        after: defaultSignals + "\nos.dup2(os.open('\(fifo.path)', os.O_WRONLY), \(onStdout ? 1 : 2))")
      let fd = try #require(b.accept())
      defer { close(fd) }
      let sent = try #require(try b.request(fd)["args"]?["requestId"]?.string)
      let large = Data(repeating: UInt8(ascii: "\n"), count: 1 << 20)

      try b.answer(
        fd, cliAnswer(status: 0, stdout: onStdout ? large : Data(), stderr: onStdout ? Data() : large))
      try #require(fifo.readFirstByte(), "the shim wrote nothing")
      try #require(kill(run.pid, signal.value) == 0)
      // The hint follows the answer's bytes on a stderr that the test drains. The test never drains stdout.
      let drained = onStdout ? Data() : try #require(fifo.drain(), "the shim still holds stderr")
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after \(signal.testDescription)")

      #expect(Ending(run, status: result.status) == Ending(of: signal.value), "status \(result.status)")
      #expect(
        lines(onStdout ? result.stderr : drained)
          == [signalLine(signal), hint(sent)])
    }
  }

  /// The shim waits for its child after it wrote the answer or read the refusal, so the test holds it there.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [cliAnswer(status: 0, stdout: Data("made s1\n".utf8)), #"{"ok":false,"error":"boom"}"#],
    [hup, term, int])
  func aSignalAfterTheAnswerOfANewPrintsNoId(answer: String, signal: Named<Int32>) throws {
    try withBench { b in
      let run = try b.cli(
        ["new", "~/repo"], after: defaultSignals + "\n" + b.pausing(at: "subprocess.Popen.wait"))
      let fd = try #require(b.accept())
      defer { close(fd) }
      _ = try b.request(fd)

      try b.answer(fd, answer)
      try #require(b.waitForPause(), "the shim did not wait for its child")
      try #require(kill(run.pid, signal.value) == 0)
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after \(signal.testDescription)")

      let stderr = String(decoding: result.stderr, as: UTF8.self)
      #expect(Ending(run, status: result.status) == Ending(of: signal.value), "status \(result.status)")
      #expect(stderr.contains("sb: KeyboardInterrupt\n") == (signal.value == SIGINT), "\(stderr)")
      #expect(!stderr.contains("ended by"), "\(stderr)")
      #expect(!stderr.contains("--request-id"), "\(stderr)")
    }
  }

  /// Python before 3.9 doesn't flush a piped stderr at the end of each line. The shim waits for its child after it
  /// printed the hint, so the test ends it there.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [cliAnswer(status: 1, stderr: Data("sb: why it ended\n".utf8), interrupted: true), "not an answer"])
  func aSignalAfterTheHintDoesNotLoseItInABufferedStderr(answer: String) throws {
    try withBench { b in
      let run = try b.cli(
        ["new", "~/repo"],
        after: defaultSignals + "\n" + b.pausing(at: "subprocess.Popen.wait")
          + "\nimport sys\nsys.stderr.reconfigure(line_buffering=False)")
      let fd = try #require(b.accept())
      defer { close(fd) }
      let sent = try #require(try b.request(fd)["args"]?["requestId"]?.string)

      try b.answer(fd, answer)
      try #require(b.waitForPause(), "the shim did not wait for its child")
      try #require(kill(run.pid, SIGTERM) == 0)
      let result = try #require(run.waitForBytes(5), "the shim still runs 5 s after SIGTERM")

      #expect(run.signalThatEnded == SIGTERM, "status \(result.status)")
      #expect(hintedId(result.stderr) == sent, "\(String(decoding: result.stderr, as: UTF8.self))")
    }
  }

  // MARK: An answer for an `sb` that did not end on its own

  /// sbd marks the answer when it stopped the `sb` or a signal ended it. The answer says why, so the shim adds only
  /// the hint.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (["new", "~/repo"], 1, true, true), (["new", "~/repo"], 139, true, true), (["new", "~/repo"], 139, false, false),
      (["new", "~/repo"], 139, nil, false), (["new", "~/repo", "--request-id", "mine"], 139, true, false),
      (["ls"], 139, true, false),
    ] as [([String], Int, Bool?, Bool)])
  func onlyAMarkedAnswerToANewWithAPickedIdAddsTheHint(
    argv: [String], status: Int, interrupted: Bool?, hints: Bool
  ) throws {
    try withBench { b in
      let run = try b.cli(argv)
      let fd = try #require(b.accept())
      defer { close(fd) }
      let args = try b.request(fd)["args"]

      try b.answer(
        fd,
        cliAnswer(
          status: status, stdout: Data("part".utf8), stderr: Data("sb: why it ended\n".utf8), interrupted: interrupted))
      let result = try #require(run.waitForBytes(5))

      let added = hints ? hint(try #require(args?["requestId"]?.string)) + "\n" : ""
      #expect(result.status == Int32(status))
      #expect(result.stdout == Data("part".utf8))
      #expect(String(decoding: result.stderr, as: UTF8.self) == "sb: why it ended\n" + added)
    }
  }

  // MARK: No listener

  /// A command that never reached the Mac started nothing, so a `new` prints no id to repeat it with.
  @Test(.timeLimit(.minutes(1)), arguments: ["missing", "stale"], [["ls", "--json"], ["new", "~/repo"]])
  func withNoListenerTheShimExits1Within3SecondsWithOnlyTheMessage(socket: String, argv: [String]) throws {
    try withBench(socket == "missing" ? .missing : .stale) { b in
      let run = try b.cli(argv, env: ["SB_SESSION_ID": "s1"])

      let result = try #require(run.waitForBytes(3), "the shim still runs after 3 s with no listener")

      #expect(result.status == 1)
      #expect(result.stdout.isEmpty)
      let stderr = String(decoding: result.stderr, as: UTF8.self)
      #expect(stderr.hasPrefix("sb: can't reach Switchboard on the Mac"), "\(stderr)")
      #expect(!stderr.contains("--request-id"), "\(stderr)")
      #expect(b.spool.isEmpty, "the shim spooled a cli request")
    }
  }

  /// Without SB_HOME, the shim finds the socket next to its own folder, as `spool-drop` does, and not in the
  /// folder that it runs in.
  @Test(.timeLimit(.minutes(1)), arguments: ["unset", "empty"])
  func withoutSBHomeTheShimConnectsToTheSocketOfItsOwnFolder(sbHome: String) throws {
    try withBench { b in
      let run = try b.cli(["ls"], sbHome: sbHome == "unset" ? .some(nil) : "")
      let fd = try #require(b.accept(), "the shim did not connect to the socket of its folder")
      defer { close(fd) }

      let request = try b.request(fd)
      try b.answer(fd, cliAnswer(status: 0))
      _ = run.wait(5)

      #expect(request["op"] == "cli")
    }
  }

  // MARK: The wrapper

  /// `~/.sb/bin/sb` runs the shim's `cli` with every argument, so a claude on the box runs `sb` as it does on
  /// this Mac.
  @Test(.timeLimit(.minutes(1)))
  func theSbWrapperRunsTheShimsCliWithEveryArgument() throws {
    try withBench { b in
      let boxHome = "\(b.home)/box"
      try FileManager.default.createDirectory(atPath: boxHome, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(atPath: "\(boxHome)/.sb", withDestinationPath: b.home)
      let facts = BoxFacts(
        epoch: 1, home: boxHome, shell: "/bin/sh", user: "", lang: "", tmux: "/usr/bin/true", git: "/usr/bin/true",
        python: b.python, clockOffsetMs: 0)
      let wrapper = "\(b.home)/bin/sb"
      try Data(BoxShim.wrapper(for: facts).utf8).write(to: URL(fileURLWithPath: wrapper))
      chmod(wrapper, 0o700)
      let argv = ["send", "s1", "two words", "", "$HOME", "--json"]

      let run = try b.start(wrapper, argv)
      let fd = try #require(b.accept(), "the wrapper's shim did not connect")
      defer { close(fd) }
      let request = try b.request(fd)
      try b.answer(fd, cliAnswer(status: 4, stdout: Data("out".utf8)))
      let result = try #require(run.waitForBytes(5))

      #expect(request["op"] == "cli")
      #expect(request["args"]?["argv"] == .array(argv.map(JSON.string)))
      #expect(result.status == 4)
      #expect(result.stdout == Data("out".utf8))
    }
  }
}
