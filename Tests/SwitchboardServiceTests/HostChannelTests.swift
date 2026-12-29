import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// A program on the host that runs until the test releases it. It gives up after 20 s, because a time limit can't
/// interrupt a test whose thread is blocked.
private struct HeldProgram {
  let path: String
  private var starts: String { "\(path).starts" }

  init(_ name: String, in bench: LinkBench) throws {
    path = "\(bench.home.path)/\(name)"
    try SiteBench.write(
      """
      #!/bin/sh
      f=\(shellQuote(path))
      echo "$$" >>\(shellQuote(pidFile(bench)))
      echo "$PPID" >>"$f.starts"
      i=0
      while [ ! -e "$f.release" ] && [ $i -lt 400 ]; do /bin/sleep 0.05; i=$((i + 1)); done
      echo \(shellQuote("\(name) finished"))

      """, to: path)
  }

  /// The pid of the shell that ran the program, for each time it started.
  var shells: [Int32] { pids(in: starts) }

  func release() throws { try Data().write(to: URL(fileURLWithPath: "\(path).release")) }
}

private func pidFile(_ bench: LinkBench) -> String { "\(bench.home.path)/host-pids" }

private func pids(in path: String) -> [Int32] {
  ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { Int32($0) }
}

/// A command that adds the pid of the shell that ran it to the file, then prints `ran`.
private func countedCommand(_ file: String) -> [String] {
  ["-c", #"echo "$PPID" >>"$1"; echo ran"#, "sb", file]
}

extension LinkBench {
  /// Every run of the stub as a client of the master, which is how a channel runs.
  fileprivate var channels: [StubRun] {
    runs().filter { run in !run.argv.prefix { $0 != "--" }.contains { ["-M", "-G", "-O"].contains($0) } }
  }

  /// The pids of the clients that `interceptChannels` kept from the stub.
  fileprivate var intercepted: [Int32] { pids(in: "\(home.path)/intercepted") }

  /// Runs the `/bin/sh` script for each later client of the master, in place of the stub. The bench must have an
  /// ssh script of its own.
  fileprivate func interceptChannels(_ script: String) throws {
    let wrapper = "\(home.path)/ssh-wrapper"
    try FileManager.default.moveItem(atPath: wrapper, toPath: "\(wrapper).real")
    try SiteBench.write(
      """
      #!/bin/sh
      case " $* " in
      *" -M "*|*" -G "*|*" -O "*) exec \(shellQuote("\(wrapper).real")) "$@" ;;
      esac
      echo "$$" >>\(shellQuote("\(home.path)/intercepted"))
      \(script)

      """, to: wrapper)
  }

  /// Makes the server refuse every later session, as one at its MaxSessions limit does.
  fileprivate func refuseChannels() throws { try interceptChannels(Self.refuse) }

  fileprivate static let refuse = "echo 'Session open refused by peer' >&2\nexit 255"

  /// Ends what `close()` does not know about.
  fileprivate func endStrays() {
    for pid in pids(in: pidFile(self)) + channels.map(\.pid) + intercepted where !LinkBench.ended(pid) {
      kill(pid, SIGKILL)
    }
  }

  /// A short command on the host, which must answer.
  fileprivate func echo(_ text: String) throws -> String {
    try link.machine(slack: 3, check: nil).run("/bin/echo", [text], env: nil, input: nil, timeout: 5).stdout
  }
}

private func withLink(
  channelSeconds: Double = HostTimeouts.sshHelperSeconds, _ body: (LinkBench) throws -> Void
) throws {
  let bench = try LinkBench(channelSeconds: channelSeconds, ssh: { sshWrapper($0) })
  defer { bench.close() }
  defer { bench.endStrays() }
  try body(bench)
}

private func withSite(_ body: (SiteBench) throws -> Void) throws {
  let b = try SiteBench()
  defer { b.close() }
  defer { b.bench.endStrays() }
  try b.ready()
  try body(b)
}

/// A command that can take long runs on an ssh channel of its own, so the host's other commands do not wait for it.
@Suite struct HostChannelTests {
  static let networkCommands = ["fetch", "ls-remote", "push"]

  // MARK: Overlap

  @Test(.timeLimit(.minutes(1)))
  func aShortCommandAnswersWhileALongCommandRuns() throws {
    try withLink { bench in
      try bench.connect()
      let held = try HeldProgram("long", in: bench)
      let long = Flight(bench.link.machine, held.path, timeout: 600)
      try bench.wait("the long command to start") { held.shells.count == 1 }

      let answer = try bench.echo("short")
      let stillRan = long.isRunning
      try held.release()
      let result = try long.wait().get()

      #expect(answer == "short\n")
      #expect(stillRan)
      #expect(result.status == 0)
      #expect(result.stdout == "long finished\n")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aPaneReadAnswersWhileALongCommandRuns() throws {
    try withSite { b in
      let held = try HeldProgram("long", in: b.bench)
      let long = Flight(b.site.machine, held.path, timeout: 600)
      try b.bench.wait("the long command to start") { held.shells.count == 1 }

      let table = try b.site.processes()
      let stillRan = long.isRunning
      try held.release()

      #expect(table.row(Int(getpid())) != nil)
      #expect(stillRan)
      #expect(try long.wait().get().stdout == "long finished\n")
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: networkCommands)
  func aShortCommandAndAPaneReadAnswerWhileGitUsesTheNetwork(subcommand: String) throws {
    try withSite { b in
      let git = try HeldProgram("git", in: b.bench)
      let long = Flight(b.site.machine, git.path, ["-C", b.home, subcommand, "origin"], timeout: 30)
      try b.bench.wait("git to start") { git.shells.count == 1 }

      let answer = try b.bench.echo("short")
      let table = try b.site.processes()
      let stillRan = long.isRunning
      try git.release()

      #expect(answer == "short\n")
      #expect(table.row(Int(getpid())) != nil)
      #expect(stillRan)
      #expect(try long.wait().get().stdout == "git finished\n")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func twoLongCommandsOverlapAndEachGetsItsOwnOutput() throws {
    try withLink { bench in
      try bench.connect()
      let first = try HeldProgram("first", in: bench)
      let second = try HeldProgram("second", in: bench)
      let firstRun = Flight(bench.link.machine, first.path, timeout: 600)
      try bench.wait("the first command to start") { first.shells.count == 1 }
      let secondRun = Flight(bench.link.machine, second.path, timeout: 600)
      try bench.wait("the second command to start") { second.shells.count == 1 }

      try second.release()
      let secondResult = try secondRun.wait().get()
      let firstStillRan = firstRun.isRunning
      try first.release()
      let firstResult = try firstRun.wait().get()

      #expect(firstStillRan)
      #expect(firstResult.stdout == "first finished\n")
      #expect(secondResult.stdout == "second finished\n")
    }
  }

  // MARK: Which commands get a channel

  @Test(.timeLimit(.minutes(1)))
  func onlyALongCommandGetsAChannel() throws {
    try withLink { bench in
      try bench.connect()
      let git = "\(bench.home.path)/git"
      try SiteBench.write("#!/bin/sh\nexit 0\n", to: git)
      let rows: [(program: String, args: [String], timeout: Double?, channel: Bool)] = [
        ("/usr/bin/true", [], 5, false),
        ("/usr/bin/true", [], 30, false),
        ("/usr/bin/true", [], 30.5, true),
        ("/usr/bin/true", [], 600, true),
        ("/usr/bin/true", [], nil, false),
        ("/usr/bin/true", ["fetch"], 30, false),
        (git, ["fetch"], 5, true),
        (git, ["-C", "/tmp", "fetch", "origin"], 30, true),
        (git, ["-C", "/tmp", "ls-remote", "origin"], 30, true),
        (git, ["-C", "/tmp", "push", "origin"], 30, true),
        (git, ["-c", "a.b=c", "-C", "/tmp", "fetch"], 30, true),
        (git, ["-C", "/tmp", "status"], 30, false),
        (git, ["-C", "/tmp", "log", "fetch"], 30, false),
        (git, ["-C", "/tmp", "branch", "push"], 30, false),
        (git, ["-C", "fetch", "status"], 30, false),
        (git, ["-C", "/tmp", "status"], 120, false),
        (git, ["-C", "/tmp", "worktree", "list"], 120, false),
        (git, ["-C", "/tmp", "worktree", "add", "/tmp/x"], 600, true),
        (git, ["-C", "/tmp", "worktree", "remove", "/tmp/x"], 600, true),
        (git, ["-C", "/tmp", "switch", "x"], 600, true),
        (git, ["--no-pager", "-C", "/tmp", "fetch", "origin"], 30, true),
        (git, ["-C", "/tmp", "branch", "--", "worktree", "add"], 30, false),
        ("/usr/bin/true", ["worktree", "add"], 30, false),
      ]

      for row in rows {
        let before = bench.channels.count
        let r = try bench.link.machine.run(row.program, row.args, env: nil, input: nil, timeout: row.timeout)
        let used = bench.channels.count - before

        let comment: Comment = "\(row.program) \(row.args) with the timeout \(String(describing: row.timeout))"
        #expect(r.status == 0, comment)
        #expect(used == (row.channel ? 1 : 0), comment)
      }
    }
  }

  /// ssh connects again by itself when the master is gone, unless the `ProxyCommand` fails.
  @Test(.timeLimit(.minutes(1)))
  func aChannelForwardsTheAgentAndCanNotOpenAConnectionOfItsOwn() throws {
    try withLink { bench in
      try bench.connect()

      _ = try bench.link.machine.run("/usr/bin/true", [], env: nil, input: nil, timeout: 600)
      let channel = try #require(bench.channels.first, "the command got no channel")

      #expect(channel.argv.contains("-T"))
      #expect(channel.options["ControlPath"] == bench.controlPath)
      #expect(channel.options["ForwardAgent"] == "yes")
      #expect(channel.options["ProxyCommand"] == "/usr/bin/false")
      #expect(channel.afterDashes.first == LinkBench.destination)
    }
  }

  // MARK: A refused channel

  @Test(.timeLimit(.minutes(1)))
  func aCommandWhoseChannelIsRefusedRunsOnceOnTheSharedShell() throws {
    try withLink { bench in
      let master = try bench.connect()
      let connection = bench.link.status.connection
      let ran = "\(bench.home.path)/ran"
      try bench.refuseChannels()

      let r = try bench.link.machine.run("/bin/sh", countedCommand(ran), env: nil, input: nil, timeout: 600)

      #expect(r.status == 0)
      #expect(r.stdout == "ran\n")
      #expect(bench.intercepted.count == 1)
      #expect(pids(in: ran) == [master.pid])
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == connection)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func confirmedSucceedsWhenTheSharedShellRunsARefusedCommand() throws {
    try withSite { b in
      let master = try #require(b.bench.masters().last)
      let ran = "\(b.home)/ran"
      try b.bench.refuseChannels()

      let text = try b.site.confirmed("a long read") { machine in
        try machine.run("/bin/sh", countedCommand(ran), env: nil, input: nil, timeout: 600).stdout
      }

      #expect(text == "ran\n")
      #expect(b.bench.intercepted.count == 1)
      #expect(pids(in: ran) == [master.pid])
    }
  }

  /// The link closes the channel when the connection ends, so the command fails then, before the next connection. The
  /// channel's ssh ignores SIGTERM, so its refusal arrives once the next connection is up, where nothing waits for it.
  @Test(.timeLimit(.minutes(1)))
  func aDropFailsACommandThatWaitsForItsChannelAndTheLateRefusalRunsNothing() throws {
    try withLink { bench in
      try bench.connect()
      let ran = "\(bench.home.path)/ran"
      let release = "\(bench.home.path)/refuse-now"
      try bench.interceptChannels(
        """
        trap '' TERM
        i=0
        while [ ! -e \(shellQuote(release)) ] && [ $i -lt 400 ]; do /bin/sleep 0.05; i=$((i + 1)); done
        \(LinkBench.refuse)
        """)
      let long = Flight(bench.link.machine, "/bin/sh", countedCommand(ran), timeout: 40)
      try bench.wait("the channel to start") { bench.intercepted.count == 1 }
      let channel = try #require(bench.intercepted.first)

      bench.drop(try #require(bench.masters().last))
      let down = try bench.waitFor(.unreachable)
      // Only a tick starts the next attempt, so this outcome arrives while the link is unreachable.
      let outcome = try long.wait()
      let stateAtOutcome = bench.link.status.state
      bench.tick(retryDelayMs(failuresInARow: down.failures))
      let up = try bench.waitFor(.connected)
      try Data().write(to: URL(fileURLWithPath: release))
      try bench.waitForExit(channel)
      let next = try bench.echo("next")

      #expect {
        try outcome.get()
      } throws: { "\($0)".contains("link dropped before the command was sent") }
      #expect(stateAtOutcome == .unreachable)
      #expect(next == "next\n")
      #expect(pids(in: ran).isEmpty)
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == up.connection)
    }
  }

  /// A child of the master keeps its stderr open, so the link stays `connected` for a second after the master's end.
  /// The new client reaches a shell then, as it does when another host's master has taken the control path.
  @Test(.timeLimit(.minutes(1)))
  func aCommandWhoseMasterEndedBeforeItsChannelOpenedNeverRuns() throws {
    let bench = try LinkBench(ssh: { sshWrapper($0, beforeMaster: "/bin/sleep 5 </dev/null >/dev/null &") })
    defer { bench.close() }
    defer { bench.endStrays() }
    let master = try bench.connect()
    let shared = try bench.link.shell()
    let ran = "\(bench.home.path)/ran"
    let open = "\(bench.home.path)/open"
    try bench.interceptChannels("while [ ! -e \(shellQuote(open)) ]; do sleep 0.02; done\nexec /bin/sh")

    let long = Flight(bench.link.machine, "/bin/sh", countedCommand(ran), timeout: 600)
    try bench.wait("the new client to start") { !bench.intercepted.isEmpty }
    bench.drop(master)
    try bench.wait("the master to exit") { !shared.isRunning }
    try Data().write(to: URL(fileURLWithPath: open))
    let outcome = try long.wait()

    #expect(throws: (any Error).self) { try outcome.get() }
    #expect(pids(in: ran).isEmpty)
  }

  // MARK: A channel that never opens

  @Test(.timeLimit(.minutes(1)))
  func aCommandWhoseChannelNeverShakesHandsThrowsAndNeverRuns() throws {
    try withLink(channelSeconds: 2) { bench in
      try bench.connect()
      let connection = bench.link.status.connection
      let ran = "\(bench.home.path)/ran"
      try bench.interceptChannels("/bin/cat >/dev/null")

      let long = Flight(bench.link.machine, "/bin/sh", countedCommand(ran), timeout: 600)
      let outcome = try long.wait()
      let next = try bench.echo("next")

      #expect {
        try outcome.get()
      } throws: { "\($0)".contains("opened no second session") }
      #expect(next == "next\n")
      #expect(pids(in: ran).isEmpty)
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == connection)
      try bench.waitForExit(try #require(bench.intercepted.first))
    }
  }

  // MARK: A channel that ends early

  @Test(.timeLimit(.minutes(1)))
  func aChannelThatDiesDuringItsCommandFailsItWithoutASecondRun() throws {
    try withLink { bench in
      try bench.connect()
      let connection = bench.link.status.connection
      let held = try HeldProgram("long", in: bench)
      let long = Flight(bench.link.machine, held.path, timeout: 40)
      try bench.wait("the long command to start") { held.shells.count == 1 }
      let channel = try #require(bench.channels.first, "the command got no channel")

      kill(channel.pid, SIGKILL)
      let outcome = try long.wait()
      let next = try bench.echo("next")

      #expect(throws: (any Error).self) { try outcome.get() }
      #expect(next == "next\n")
      #expect(held.shells.count == 1)
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == connection)
    }
  }

  /// The link stays connected, so only the report of the unanswered command makes `confirmed` throw.
  @Test(.timeLimit(.minutes(1)))
  func confirmedThrowsWhenAChannelDiesThoughTheBodySwallowedTheFailure() throws {
    try withSite { b in
      let connection = b.link.status.connection
      let held = try HeldProgram("long", in: b.bench)

      let result = Result {
        try b.site.confirmed("a long read") { machine in
          let long = Flight(machine, held.path, timeout: 40)
          try b.bench.wait("the long command to start") { held.shells.count == 1 }
          let channel = try #require(b.bench.channels.first, "the command got no channel")
          kill(channel.pid, SIGKILL)
          let answer = try long.wait()
          return (try? answer.get()) == nil ? "no answer" : "answered"
        }
      }

      #expect {
        try result.get()
      } throws: { isUnread($0) }
      #expect(b.link.status.state == .connected)
      #expect(b.link.status.connection == connection)
    }
  }

  /// The host shakes hands on the channel and then never answers, so only the local deadline ends the command.
  @Test(.timeLimit(.minutes(1)))
  func aLongCommandThatMissesItsDeadlineThrowsAndLeavesTheLinkConnected() throws {
    try withLink { bench in
      let master = try bench.connect()
      let connection = bench.link.status.connection
      let silent = "\(bench.home.path)/silent-host"
      let asked = "\(bench.home.path)/asked"
      try SiteBench.write(
        FakeShell.script(
          then:
            "while IFS= read -r l; do case $l in *sb_run*) : >\(shellQuote(asked)); break;; esac; done\ncat >/dev/null"),
        to: silent)
      try bench.interceptChannels("exec /bin/sh \(shellQuote(silent))")
      let git = "\(bench.home.path)/git"
      let ran = "\(bench.home.path)/ran"
      try SiteBench.write("#!/bin/sh\necho \"$PPID\" >>\(shellQuote(ran))\n", to: git)

      // The slack keeps the deadline above the time that a slow handshake takes.
      let machine = bench.link.machine(slack: 4, check: nil)
      let long = Flight(machine, git, ["-C", "/tmp", "fetch"], timeout: 1)
      let outcome = try long.wait(seconds: 20)
      let next = try bench.echo("next")

      #expect {
        try outcome.get()
      } throws: { "\($0)".contains("the host did not answer command") }
      #expect(FileManager.default.fileExists(atPath: asked), "the channel's host never got the command")
      #expect(next == "next\n")
      #expect(bench.intercepted.count == 1)
      #expect(pids(in: ran).isEmpty, "a command that went to a channel ran again on the shared shell")
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == connection)
      #expect(try bench.link.shell().pid == master.pid)
      try bench.waitForExit(try #require(bench.intercepted.first))
    }
  }

  enum Ending: String, CaseIterable, Sendable {
    case drop, disconnect
  }

  /// A client of the stub outlives its master, so the command fails only when the link closes the channel.
  @Test(.timeLimit(.minutes(1)), arguments: Ending.allCases)
  func theEndOfTheConnectionFailsALongCommandAndEndsItsChannel(ending: Ending) throws {
    try withLink { bench in
      let master = try bench.connect()
      let held = try HeldProgram("long", in: bench)
      let long = Flight(bench.link.machine, held.path, timeout: 40)
      try bench.wait("the long command to start") { held.shells.count == 1 }
      let channel = try #require(bench.channels.first, "the command got no channel")

      switch ending {
      case .drop: bench.drop(master)
      case .disconnect: bench.link.disconnect()
      }
      let outcome = try long.wait()

      #expect(throws: (any Error).self) { try outcome.get() }
      try bench.waitFor(ending == .drop ? .unreachable : .disconnected)
      try bench.waitForExit(channel.pid)
      #expect(held.shells.count == 1)
    }
  }

  // MARK: What comes back

  /// The shared shell and a channel must give the same answer to the same command.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: ["", "null", "it's \"quoted\" $HOME\n\n", String(repeating: "0123456789 é\n", count: 10_000)])
  func aChannelReturnsWhatTheSharedShellReturns(input: String) throws {
    try withLink { bench in
      let master = try bench.connect()
      let shells = "\(bench.home.path)/shells"
      let words = ["it's", "two  words", "", "new\nline", "$HOME `x` \\"]
      let script = #"""
        echo "$PPID" >>"$1"; shift
        printf '[%s]' "${GREETING-unset}" "$@"
        /bin/cat
        printf 'err %s' "${GREETING-unset}" >&2
        exit 7
        """#
      let environments: [[String: String]?] = [nil, ["GREETING": "a 'b'  \"c\"\nd"]]

      for env in environments {
        func run(timeout: Double) throws -> CommandResult {
          try bench.link.machine.run(
            "/bin/sh", ["-c", script, "sb", shells] + words, env: env, input: Data(input.utf8), timeout: timeout)
        }
        let shared = try run(timeout: 20)
        let channel = try run(timeout: 600)

        let greeting = env?["GREETING"] ?? "unset"
        #expect(channel.status == 7)
        #expect(channel.stdout == ([greeting] + words).map { "[\($0)]" }.joined() + input)
        #expect(channel.stderr == "err \(greeting)")
        #expect(!channel.timedOut)
        #expect(channel.status == shared.status)
        #expect(channel.stdout == shared.stdout)
        #expect(channel.stderr == shared.stderr)
        #expect(channel.timedOut == shared.timedOut)
      }
      let onMaster = pids(in: shells).map { $0 == master.pid }
      #expect(onMaster == [true, false, true, false], "each second run must be on a channel")
    }
  }

  // MARK: The channel's process

  @Test(.timeLimit(.minutes(1)))
  func aChannelsProcessEndsWithItsCommandHoweverTheCommandEnds() throws {
    try withLink { bench in
      try bench.connect()
      let connection = bench.link.status.connection
      let git = try HeldProgram("git", in: bench)
      let machine = bench.link.machine

      let good = try machine.run("/bin/sh", ["-c", "exit 0"], env: nil, input: nil, timeout: 600)
      let bad = try machine.run("/bin/sh", ["-c", "exit 1"], env: nil, input: nil, timeout: 600)
      let late = try machine.run(git.path, ["-C", "/tmp", "fetch"], env: nil, input: nil, timeout: 0.5)

      #expect(good.status == 0)
      #expect(bad.status == 1)
      #expect(late.timedOut)
      let channels = bench.channels
      #expect(channels.count == 3)
      for channel in channels { try bench.waitForExit(channel.pid) }
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == connection)
    }
  }
}
