import Foundation
import SwitchboardCore
import Testing

/// What `sb spawn` and `sb new` send and print for a start on this Mac that a session on a host asks for. `sb` runs as
/// sbd runs it for a host, against a socket that the test answers. `LocalStartRemoteTests` runs the same commands on a
/// box.
@Suite(.blocking(timeLimit: .seconds(60))) struct LocalStartCommandTests {
  /// The two commands that start a session, up to the repository.
  enum Command: String, CaseIterable, CustomTestStringConvertible, Sendable {
    case spawn, new

    func args(_ repository: String = "o/n", _ more: [String] = []) -> [String] {
      (self == .spawn ? ["spawn", "--repo", repository] : ["new", repository])
        + ["--branch", "b", "--prompt", "Fix it.", "--host", "local"] + more
    }
  }

  /// A home whose socket gives canned answers.
  private final class Bench {
    let root: String
    let sbd: CannedListener

    init(decision: String = "pending", answers: [String: JSON] = [:], errors: [String: String] = [:]) throws {
      var template = Array("/tmp/sbt-XXXXXX".utf8CString)
      guard let dir = mkdtemp(&template) else { throw TestError(description: "mkdtemp failed") }
      root = String(cString: dir)
      let status: JSON = ["pending": 42, "decision": .string(decision)]
      sbd = try CannedListener(
        Home(path: root).socket,
        answers: ["local-start-ask": status, "local-start-pending": status].merging(answers) { $1 }, errors: errors)
    }

    deinit {
      sbd.stop()
      try? FileManager.default.removeItem(atPath: root)
    }

    /// Runs `sb` as sbd does for the session m1 on mini.
    func onHost(_ args: [String], _ more: [String: String] = [:]) throws -> CommandResult {
      try run(args, ["SB_CLI_HOST": "mini", "SB_CLI_CWD": "/home/tester/work"].merging(more) { $1 })
    }

    /// Runs `sb` in Claude Code in the session m1.
    func run(_ args: [String], _ more: [String: String] = [:]) throws -> CommandResult {
      let env = ["SB_HOME": root, "HOME": root, "PATH": "/usr/bin:/bin", "SB_SESSION_ID": "m1", "CLAUDECODE": "1"]
      return try runCommand("\(Instance.bin)/sb", args, env: env.merging(more) { $1 }, timeout: 30)
    }

    var ops: [String] { sbd.requests.compactMap { $0["op"]?.string } }
    /// The arguments of the only request.
    func sent() throws -> [String: JSON] {
      try #require(sbd.requests.count == 1, "\(sbd.requests.map(\.text))")
      return try #require(sbd.requests[0]["args"]?.object)
    }
  }

  // MARK: The ask

  @Test(arguments: Command.allCases)
  func theAskHoldsTheRequestAndTheCallerAndNoParent(_ command: Command) throws {
    let bench = try Bench()

    let r = try bench.onHost(command.args())

    #expect(r.status == 0, "\(text(r))")
    #expect(bench.ops == ["local-start-ask"])
    #expect(try bench.sent() == ["repository": "o/n", "branch": "b", "prompt": "Fix it.", "caller": "m1"])
  }

  @Test(arguments: Command.allCases)
  func theAskHoldsEachOptionThatTheCardShows(_ command: Command) throws {
    let bench = try Bench()

    let r = try bench.onHost(
      command.args("o/n", ["--base", "origin/release", "--name", "fix login", "--model", "opus", "--plan-mode"]))

    #expect(r.status == 0, "\(text(r))")
    #expect(
      try bench.sent() == [
        "repository": "o/n", "branch": "b", "prompt": "Fix it.", "caller": "m1", "base": "origin/release",
        "name": "fix login", "model": "opus", "planMode": true,
      ])
  }

  @Test(arguments: Command.allCases)
  func noAutoAsksForManualMode(_ command: Command) throws {
    let bench = try Bench()

    let r = try bench.onHost(command.args("o/n", ["--no-auto"]))

    #expect(r.status == 0, "\(text(r))")
    #expect(try bench.sent()["autoMode"] == false)
  }

  /// sbd returns the open card for an equal request, so a retry needs no id. It refuses a request that has one.
  @Test(arguments: Command.allCases)
  func aRequestIdIsLeftOut(_ command: Command) throws {
    let bench = try Bench()

    let r = try bench.onHost(command.args("o/n", ["--request-id", "typed"]), ["SB_CLI_REQUEST_ID": "from-the-shim"])

    #expect(r.status == 0, "\(text(r))")
    #expect(try bench.sent() == ["repository": "o/n", "branch": "b", "prompt": "Fix it.", "caller": "m1"])
  }

  /// sbd refuses each of these by its name. A flag that `sb` dropped would start something else than the session asked
  /// for.
  @Test(
    arguments: Command.allCases,
    [
      (["--account", "work"], "account", "work"), (["--project", "g1"], "group", "g1"),
      (["--wait", "done"], "wait", "done"),
      (["--followup"], "followup", true), (["--after", "pr:1"], "after", "pr:1"), (["--worktree"], "worktree", true),
    ] as [([String], String, JSON)])
  func aFlagThatTheCardCannotShowReachesSbd(_ command: Command, _ flag: ([String], String, JSON)) throws {
    let (words, key, value) = flag
    let refusal = "local-start-ask from mini doesn't take \(key)"
    let bench = try Bench(errors: ["local-start-ask": refusal])

    let r = try bench.onHost(command.args("o/n", words))

    #expect(bench.ops == ["local-start-ask"])
    #expect(try bench.sent()[key] == value)
    #expect(r.status == 1, "\(text(r))")
    #expect(r.stderr.contains(refusal), "\(r.stderr)")
  }

  @Test(arguments: Command.allCases)
  func theAskPrintsTheIdAndHowToReadTheDecision(_ command: Command) throws {
    let r = try Bench().onHost(command.args())

    #expect(r.status == 0, "\(text(r))")
    #expect(r.stdout.contains("sb spawn --pending 42 --timeout"), "\(r.stdout)")
    #expect(r.stdout.lowercased().contains("end your turn"), "\(r.stdout)")
  }

  @Test(arguments: Command.allCases)
  func theAskPrintsItsStatusAsJSON(_ command: Command) throws {
    let r = try Bench().onHost(command.args("o/n", ["--json"]))

    #expect(r.status == 0, "\(text(r))")
    #expect(JSON.parse(r.stdout) == ["pending": 42, "decision": "pending"], "\(r.stdout)")
  }

  // MARK: Starts that stay as they are

  /// On this Mac, `--host local` starts a session at once.
  @Test(arguments: Command.allCases)
  func hostLocalOnThisMacStartsASession(_ command: Command) throws {
    let bench = try Bench()

    _ = try bench.run(command.args("o/n", ["--json"]))

    #expect(bench.ops == [command.rawValue])
    let sent = try bench.sent()
    #expect(sent["host"] == "local")
    #expect(sent["parent"] == "m1")
  }

  @Test(arguments: Command.allCases, [[], ["--host", "mini"]])
  func anyOtherStartFromAHostAsksForNoCard(_ command: Command, _ host: [String]) throws {
    let bench = try Bench()
    let words = command == .spawn ? ["spawn", "--repo", "o/n"] : ["new", "/srv/repo"]

    _ = try bench.onHost(words + ["--branch", "b", "--prompt", "p", "--json"] + host)

    #expect(bench.ops == [command.rawValue])
    #expect(try bench.sent()["parent"] == "m1")
  }

  // MARK: The decision

  @Test(
    arguments: [
      ("pending", "wait"), ("approved", "allowed"), ("denied", "denied"), ("expired", "expired"),
      ("failed", "The start failed on the Mac. The user can see why."),
    ])
  func pendingPrintsTheDecision(_ decision: String, _ says: String) throws {
    let bench = try Bench(decision: decision)

    let r = try bench.onHost(["spawn", "--pending", "42", "--timeout", "0"])

    #expect(r.status == 0, "\(text(r))")
    #expect(r.stdout.contains(says), "\(r.stdout)")
    #expect(bench.ops == ["local-start-pending"])
    #expect(try bench.sent()["card"] == 42)
  }

  @Test(arguments: ["pending", "approved", "denied", "expired", "failed"])
  func pendingPrintsTheStatusAsJSON(_ decision: String) throws {
    let r = try Bench(decision: decision).onHost(["spawn", "--pending", "42", "--timeout", "0", "--json"])

    #expect(r.status == 0, "\(text(r))")
    #expect(JSON.parse(r.stdout) == ["pending": 42, "decision": .string(decision)], "\(r.stdout)")
  }

  /// A number that no card has still goes to sbd, which answers that the session has no such request.
  @Test func pendingTakesTheLargestNumber() throws {
    let bench = try Bench(errors: ["local-start-pending": "no request of yours"])

    let r = try bench.onHost(["spawn", "--pending", "9223372036854775807", "--timeout", "0"])

    #expect(r.status == 1, "\(text(r))")
    #expect(r.stderr.contains("no request of yours"), "\(text(r))")
  }

  /// sbd stops a host's `sb` after 600 s, so the longest wait that `sb` takes ends before that.
  @Test func pendingTakesATimeoutOf540Seconds() throws {
    let bench = try Bench(decision: "approved")

    let r = try bench.onHost(["spawn", "--pending", "42", "--timeout", "540"])

    #expect(r.status == 0, "\(text(r))")
    #expect(bench.ops == ["local-start-pending"])
  }

  @Test(arguments: ["541", "540.5", "600", "inf"])
  func pendingRefusesALongerTimeout(_ timeout: String) throws {
    let bench = try Bench(decision: "approved")

    let r = try bench.onHost(["spawn", "--pending", "42", "--timeout", timeout])

    #expect(r.status == 1, "\(text(r))")
    #expect(r.stderr.contains("540"), "\(r.stderr)")
    #expect(bench.ops.isEmpty)
  }

  @Test(arguments: [["42", "--timeout", "-1"], ["42", "--timeout", "nan"], ["42", "--timeout", "soon"], ["first"]])
  func pendingRefusesWhatIsNoNumber(_ words: [String]) throws {
    let bench = try Bench(decision: "approved")

    let r = try bench.onHost(["spawn", "--pending"] + words)

    #expect(r.status == 1, "\(text(r))")
    #expect(r.stderr.contains(words.count > 1 ? "--timeout" : "--pending"), "\(r.stderr)")
    #expect(bench.ops.isEmpty)
  }

  /// The app's own answer and `sb allow` get the same status from sbd.
  @Test(arguments: [("allow", "approved"), ("deny", "denied")])
  func anAnswerPrintsTheDecision(_ command: String, _ decision: String) throws {
    let bench = try Bench(answers: ["answer": ["pending": 42, "decision": .string(decision)]])

    let r = try runCommand(
      "\(Instance.bin)/sb", [command, "m1", "--card", "42"],
      env: ["SB_HOME": bench.root, "HOME": bench.root, "PATH": "/usr/bin:/bin"], timeout: 30)

    #expect(r.status == 0, "\(text(r))")
    #expect(r.stdout == "\(decision)\n")
  }
}
