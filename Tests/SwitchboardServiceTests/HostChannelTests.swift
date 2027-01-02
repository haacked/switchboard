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
    try makeParent(of: path)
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

/// A program on the host that records the shell of each run and prints `ran`.
private struct CountedProgram {
  let path: String
  private let bench: LinkBench
  private var runs: String { "\(path).runs" }

  init(_ name: String, in bench: LinkBench) throws {
    self.bench = bench
    path = "\(bench.home.path)/\(name)"
    try makeParent(of: path)
    try SiteBench.write("#!/bin/sh\necho \"$PPID\" >>\(shellQuote(runs))\necho ran\n", to: path)
  }

  /// The pid of the shell that ran the program, for each run.
  var shells: [Int32] { pids(in: runs) }

  /// Runs the program, which must answer.
  func run(_ args: String..., sourceLocation: SourceLocation = #_sourceLocation) throws {
    let r = try bench.link.machine(slack: 3, check: nil).run(path, args, env: nil, input: nil, timeout: 5)
    #expect(r.stdout == "ran\n", sourceLocation: sourceLocation)
  }

  /// Whether the flight neither ran the program nor ended within half a second.
  func waits(_ flight: Flight) -> Bool { !waitUntil(seconds: 0.5) { !flight.isRunning || !shells.isEmpty } }
}

private func makeParent(of path: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
}

private func pidFile(_ bench: LinkBench) -> String { "\(bench.home.path)/host-pids" }

private func pids(in path: String) -> [Int32] {
  ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { Int32($0) }
}

/// The most lines with `+` that no line with `-` has followed yet, at any point of the file.
private func mostAtOnce(in log: String) throws -> Int {
  var running = 0
  var most = 0
  for line in try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n") {
    running += line == "+" ? 1 : -1
    most = max(most, running)
  }
  return most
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

  /// The `interceptChannels` script that runs the stub after all.
  fileprivate var passOn: String { "exec \(shellQuote("\(home.path)/ssh-wrapper.real")) \"$@\"" }

  /// Makes the first later client shake hands and then never answer. Every client after it reaches the stub.
  fileprivate func silenceNextChannel() throws {
    let silent = "\(home.path)/silent-host"
    try SiteBench.write(FakeShell.script(then: "cat >/dev/null"), to: silent)
    try interceptChannels(
      "if mkdir \(shellQuote("\(silent).used")) 2>/dev/null; then exec /bin/sh \(shellQuote(silent)); fi\n\(passOn)")
  }

  fileprivate func end(_ ending: HostChannelTests.Ending) throws {
    switch ending {
    case .drop:
      drop(try #require(masters().last))
      try waitFor(.unreachable)
    case .disconnect:
      link.disconnect()
      try waitFor(.disconnected)
    }
  }

  fileprivate func reconnect(after ending: HostChannelTests.Ending) throws {
    switch ending {
    case .drop:
      tick(retryDelayMs(failuresInARow: link.status.failures))
      try waitFor(.connected)
    case .disconnect: try connect()
    }
  }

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

/// `beforeSetup` runs before the site's setup looks for the host's tools.
private func withSite(beforeSetup: (SiteBench) throws -> Void = { _ in }, _ body: (SiteBench) throws -> Void) throws {
  let b = try SiteBench()
  defer { b.close() }
  defer { b.bench.endStrays() }
  try beforeSetup(b)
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

  enum Shell { case shared, git, own }

  @Test(.timeLimit(.minutes(1)))
  func eachCommandRunsInTheShellOfItsKind() throws {
    try withLink { bench in
      let master = try bench.connect()
      let git = try CountedProgram("counted/git", in: bench)
      let other = try CountedProgram("counted/other", in: bench)
      try git.run("status")
      let gitShell = try #require(git.shells.first)
      let rows: [(program: CountedProgram, args: [String], timeout: Double?, shell: Shell)] = [
        (other, [], 5, .shared),
        (other, [], 30.5, .own),
        (other, [], nil, .shared),
        (other, ["fetch"], 30, .shared),
        (other, ["status"], 30, .shared),
        (git, ["-C", "/tmp", "fetch", "origin"], 30, .own),
        (git, ["-C", "/tmp", "worktree", "add", "/tmp/x"], 600, .own),
        (git, ["-C", "/tmp", "status"], 120, .git),
        (git, ["-C", "/tmp", "status"], nil, .git),
        (git, ["--version"], 30, .git),
      ]

      for row in rows {
        let before = bench.channels.count
        let r = try bench.link.machine.run(row.program.path, row.args, env: nil, input: nil, timeout: row.timeout)
        let opened = bench.channels.dropFirst(before).map(\.pid)

        let comment: Comment = "\(row.program.path) \(row.args) with the timeout \(String(describing: row.timeout))"
        let ran = try #require(row.program.shells.last, comment)
        #expect(r.status == 0, comment)
        switch row.shell {
        case .shared: #expect(ran == master.pid && opened.isEmpty, comment)
        case .git: #expect(ran == gitShell && opened.isEmpty, comment)
        case .own: #expect(opened == [ran], comment)
        }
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
      } throws: { $0 is HostCommandNotSent && "\($0)".contains("link dropped before the command was sent") }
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

    #expect(throws: HostCommandNotSent.self) { try outcome.get() }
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
      } throws: { $0 is HostCommandNotSent && "\($0)".contains("opened no second session") }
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

      #expect { try outcome.get() } throws: { !$0.sentNothingToHost }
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
      } throws: { isUnread($0) && !$0.sentNothingToHost }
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
      } throws: { !$0.sentNothingToHost && "\($0)".contains("the host did not answer command") }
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
      try bench.connect()
      let held = try HeldProgram("long", in: bench)
      let long = Flight(bench.link.machine, held.path, timeout: 40)
      try bench.wait("the long command to start") { held.shells.count == 1 }
      let channel = try #require(bench.channels.first, "the command got no channel")

      try bench.end(ending)
      let outcome = try long.wait()

      #expect(throws: (any Error).self) { try outcome.get() }
      try bench.waitForExit(channel.pid)
      #expect(held.shells.count == 1)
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

/// A git command that is not long runs in one of the connection's git shells, which stay open for the next one. Each
/// kind of command has a limit on its shells, and a command over the limit waits.
@Suite struct HostGitShellTests {
  enum Kind: String, CaseIterable, Sendable {
    case read, long

    var subcommand: String { self == .read ? "status" : "fetch" }
    var limit: Int { self == .read ? 2 : 3 }
  }

  /// Starts as many held git commands of the kind as its limit allows, and waits until each runs.
  private func fill(_ kind: Kind, in bench: LinkBench) throws -> [(program: HeldProgram, flight: Flight)] {
    let held = try (1...kind.limit).map { n in
      let git = try HeldProgram("\(kind.rawValue)\(n)/git", in: bench)
      return (program: git, flight: Flight(bench.link.machine, git.path, ["-C", "/tmp", kind.subcommand], timeout: 30))
    }
    for (git, _) in held { try bench.wait("\(git.path) to start") { git.shells.count == 1 } }
    return held
  }

  // MARK: Overlap

  @Test(.timeLimit(.minutes(1)))
  func gitCommandsOneAfterAnotherReuseOneShell() throws {
    try withLink { bench in
      let master = try bench.connect()
      let git = try CountedProgram("git", in: bench)

      try git.run("-C", "/tmp", "status")
      try git.run("-C", "/tmp", "log")
      try git.run("-C", "/tmp", "status")

      let shell = try #require(git.shells.first)
      #expect(shell != master.pid)
      #expect(git.shells == [shell, shell, shell])
      #expect(bench.channels.map(\.pid) == [shell])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aGitCommandThatItsTimeoutEndsLeavesItsShellForTheNext() throws {
    try withLink { bench in
      try bench.connect()
      let slow = try HeldProgram("slow/git", in: bench)
      let next = try CountedProgram("next/git", in: bench)

      let late = try bench.link.machine.run(slow.path, ["status"], env: nil, input: nil, timeout: 0.5)
      try next.run("status")

      #expect(late.timedOut)
      #expect(next.shells.count == 1)
      #expect(next.shells == bench.channels.map(\.pid))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func twoGitReadsOverlapAndAThirdWaitsWhileAPaneReadAnswers() throws {
    try withSite { b in
      let held = try fill(.read, in: b.bench)
      let third = try CountedProgram("third/git", in: b.bench)
      let flight = Flight(b.site.machine, third.path, ["-C", b.home, "status"], timeout: 30)

      let waited = third.waits(flight)
      let table = try b.site.processes()
      let answer = try b.bench.echo("short")
      let stillWaited = flight.isRunning && third.shells.isEmpty
      try held[0].program.release()
      let result = try flight.wait().get()
      let secondStillRan = held[1].flight.isRunning
      try held[1].program.release()

      #expect(waited)
      #expect(table.row(Int(getpid())) != nil)
      #expect(answer == "short\n")
      #expect(stillWaited)
      #expect(result.stdout == "ran\n")
      #expect(secondStillRan)
      #expect(third.shells == held[0].program.shells)
      #expect(Set(held.flatMap(\.program.shells)).count == 2)
      #expect(b.bench.channels.count == 2)
      for (_, flight) in held { #expect(try flight.wait().get().status == 0) }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func gitReadsAndLongCommandsDoNotUseUpEachOthersShells() throws {
    try withLink { bench in
      try bench.connect()

      let held = try fill(.read, in: bench) + fill(.long, in: bench)
      let answer = try bench.echo("short")
      let allRan = held.allSatisfy(\.flight.isRunning)
      for (git, _) in held { try git.release() }

      #expect(answer == "short\n")
      #expect(allRan)
      #expect(Set(held.flatMap(\.program.shells)).count == Kind.read.limit + Kind.long.limit)
      for (_, flight) in held { #expect(try flight.wait().get().status == 0) }
    }
  }

  // MARK: The limits

  /// No shell shakes hands until the gate opens, so a shell that is still opening must count against the limit.
  @Test(.timeLimit(.minutes(1)), arguments: Kind.allCases)
  func aBurstNeverExceedsTheLimitAndEveryCommandRunsOnce(kind: Kind) throws {
    try withLink { bench in
      try bench.connect()
      let gate = "\(bench.home.path)/gate"
      let git = "\(bench.home.path)/git"
      let log = "\(git).log"
      try SiteBench.write(
        """
        #!/bin/sh
        echo + >>\(shellQuote(log))
        /bin/sleep 0.2
        echo - >>\(shellQuote(log))
        echo ran

        """, to: git)
      try bench.interceptChannels(
        """
        i=0
        while [ ! -e \(shellQuote(gate)) ] && [ $i -lt 400 ]; do /bin/sleep 0.05; i=$((i + 1)); done
        \(bench.passOn)
        """)
      let count = kind.limit + 3

      let flights = (0..<count).map { _ in
        Flight(bench.link.machine, git, ["-C", "/tmp", kind.subcommand], timeout: 30)
      }
      try bench.wait("the first shells to start") { bench.intercepted.count == kind.limit }
      let exceeded = waitUntil(seconds: 0.5) { bench.intercepted.count > kind.limit }
      try Data().write(to: URL(fileURLWithPath: gate))
      let answers = try flights.map { try $0.wait(seconds: 20).get().stdout }

      let starts = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").filter { $0 == "+" }
      #expect(!exceeded)
      #expect(answers == Array(repeating: "ran\n", count: count))
      #expect(starts.count == count)
      #expect(try mostAtOnce(in: log) <= kind.limit)
      #expect(bench.intercepted.count == (kind == .read ? kind.limit : count))
    }
  }

  /// How sbd comes to close a shell.
  enum Closing: String, Sendable {
    case afterItsCommand, afterNoAnswer, beforeItsHandshake
  }

  /// Each session's ssh ignores SIGTERM and ends 4 s after its shell on the host, as one does that the host still ends.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (Kind.long, Closing.afterItsCommand), (.long, .afterNoAnswer), (.long, .beforeItsHandshake),
      (.read, .afterNoAnswer), (.read, .beforeItsHandshake),
    ])
  func aClosedShellCountsTowardTheLimitUntilItsProcessEnds(kind: Kind, closing: Closing) throws {
    try withLink(channelSeconds: closing == .beforeItsHandshake ? 0.3 : HostTimeouts.sshHelperSeconds) { bench in
      try bench.connect()
      let git = try CountedProgram("git", in: bench)
      let log = "\(bench.home.path)/sessions"
      let silent = "\(bench.home.path)/silent-host"
      try SiteBench.write(FakeShell.script(then: "cat >/dev/null"), to: silent)
      let session =
        switch closing {
        case .afterItsCommand: "\(shellQuote("\(bench.home.path)/ssh-wrapper.real")) \"$@\""
        case .afterNoAnswer: "/bin/sh \(shellQuote(silent))"
        case .beforeItsHandshake: "/bin/cat >/dev/null"
        }
      try bench.interceptChannels(
        """
        trap '' TERM
        echo + >>\(shellQuote(log))
        (trap - TERM; \(session))
        /bin/sleep 4
        echo - >>\(shellQuote(log))
        """)
      let machine = bench.link.machine(slack: closing == .afterNoAnswer ? 0.3 : 3, check: nil)

      var answers: [String?] = []
      for _ in 0...kind.limit {
        let timeout = closing == .afterNoAnswer ? 0.3 : 10
        answers.append(try? machine.run(git.path, [kind.subcommand], env: nil, input: nil, timeout: timeout).stdout)
        // A git command would otherwise go to the shared shell after a shell that did not open.
        bench.clock.advance(HostChannels.retryMs + 1_000)
      }

      let starts = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").filter { $0 == "+" }
      #expect(try mostAtOnce(in: log) <= kind.limit)
      switch closing {
      case .afterItsCommand: #expect(answers == Array(repeating: "ran\n", count: kind.limit + 1))
      case .afterNoAnswer: #expect(answers == Array(repeating: nil, count: kind.limit + 1))
      case .beforeItsHandshake:
        #expect(answers == Array(repeating: nil, count: kind.limit + 1))
        #expect(starts.count == kind.limit + 1, "the last command opened no session once one had ended")
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aLongCommandOverTheLimitRunsInAShellOfItsOwnOnceASlotFrees() throws {
    try withLink { bench in
      let master = try bench.connect()
      let held = try fill(.long, in: bench)
      let queued = try CountedProgram("queued/git", in: bench)
      let flight = Flight(bench.link.machine, queued.path, ["fetch"], timeout: 30)

      let waited = queued.waits(flight)
      let channelsMeanwhile = bench.channels.count
      try held[0].program.release()
      let result = try flight.wait().get()
      let othersStillRan = held.dropFirst().allSatisfy(\.flight.isRunning)
      for (git, _) in held.dropFirst() { try git.release() }

      #expect(waited)
      #expect(channelsMeanwhile == Kind.long.limit)
      #expect(result.stdout == "ran\n")
      #expect(othersStillRan)
      #expect(queued.shells.count == 1)
      #expect(!queued.shells.contains(master.pid))
      #expect(Set(held.flatMap(\.program.shells)).isDisjoint(with: queued.shells))
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Kind.allCases)
  func aWaitingCommandWhoseDeadlinePassesFailsAndNeverRuns(kind: Kind) throws {
    try withLink { bench in
      try bench.connect()
      let connection = bench.link.status.connection
      let held = try fill(kind, in: bench)
      let queued = try CountedProgram("queued/git", in: bench)
      let next = try CountedProgram("next/git", in: bench)

      let flight = Flight(bench.link.machine(slack: 1, check: nil), queued.path, [kind.subcommand], timeout: 0.5)
      let outcome = try flight.wait()
      let heldStillRan = held.allSatisfy(\.flight.isRunning)
      for (git, _) in held { try git.release() }
      for (_, flight) in held { #expect(try flight.wait().get().status == 0) }
      for _ in 0..<kind.limit { try next.run(kind.subcommand) }

      #expect(throws: HostCommandNotSent.self) { try outcome.get() }
      #expect(heldStillRan)
      #expect(next.shells.count == kind.limit)
      #expect(queued.shells.isEmpty)
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == connection)
    }
  }

  /// What a command that waited 1.5 s of its 3 s for a slot needs next before sbd can send it.
  enum Next: String, Sendable {
    case anIdleShell, aQuickHandshake, aSlowHandshake, theBusySharedShell
  }

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (Kind.read, Next.anIdleShell), (.read, .aSlowHandshake), (.long, .aQuickHandshake), (.long, .aSlowHandshake),
      (.long, .theBusySharedShell),
    ])
  func aCommandThatWaitedForASlotIsSentOnlyWithinItsDeadline(kind: Kind, next: Next) throws {
    try withLink { bench in
      try bench.connect()
      let held = try fill(kind, in: bench)
      let queued = try CountedProgram("queued/git", in: bench)
      let busy = "\(bench.home.path)/busy"
      switch next {
      case .anIdleShell, .aQuickHandshake: break
      case .aSlowHandshake: try bench.interceptChannels("/bin/sleep 2\n\(bench.passOn)")
      case .theBusySharedShell: try bench.refuseChannels()
      }

      let flight = Flight(bench.link.machine(slack: 1, check: nil), queued.path, [kind.subcommand], timeout: 2)
      let waited = queued.waits(flight)
      Thread.sleep(forTimeInterval: 1)
      if next == .theBusySharedShell {
        _ = Flight(bench.link.machine, "/bin/sh", ["-c", #": >"$1"; /bin/sleep 2.2"#, "sb", busy], timeout: 5)
        try bench.wait("the shared shell's command to start") { FileManager.default.fileExists(atPath: busy) }
      }
      // A git shell that ended leaves no idle shell, so the waiting command opens one.
      if kind == .read, next == .aSlowHandshake {
        kill(try #require(held[0].program.shells.first), SIGKILL)
      } else {
        try held[0].program.release()
      }
      let outcome = try flight.wait()
      for (git, _) in held { try git.release() }

      #expect(waited)
      switch next {
      case .anIdleShell, .aQuickHandshake:
        #expect(try outcome.get().stdout == "ran\n")
        #expect(queued.shells.count == 1)
      case .aSlowHandshake:
        #expect {
          try outcome.get()
        } throws: { $0 is HostCommandNotSent && "\($0)".contains("opened no second session") }
        #expect(queued.shells.isEmpty)
      case .theBusySharedShell:
        #expect {
          try outcome.get()
        } throws: { $0 is HostCommandNotSent && "\($0)".contains("ran another command until the deadline") }
        #expect(queued.shells.isEmpty)
      }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Kind.allCases)
  func aCommandWhoseDeadlineHasPassedStartsNoSession(kind: Kind) throws {
    try withLink { bench in
      try bench.connect()
      let git = try CountedProgram("git", in: bench)

      let outcome = try Flight(bench.link.machine(slack: 0, check: nil), git.path, [kind.subcommand], timeout: 0).wait()

      let opened = waitUntil(seconds: 1) { !bench.channels.isEmpty }

      #expect(throws: HostCommandNotSent.self) { try outcome.get() }
      #expect(git.shells.isEmpty)
      #expect(!opened)
    }
  }

  /// One command more than the limit fails or falls back in turn, so the last one needs a slot that an earlier one
  /// gave back.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aLongCommandWhoseShellDoesNotOpenGivesItsSlotBack(refused: Bool) throws {
    try withLink(channelSeconds: refused ? HostTimeouts.sshHelperSeconds : 1) { bench in
      let master = try bench.connect()
      let git = try CountedProgram("git", in: bench)
      if refused { try bench.refuseChannels() } else { try bench.interceptChannels("/bin/cat >/dev/null") }

      for _ in 0...Kind.long.limit {
        let outcome = try Flight(bench.link.machine(slack: 3, check: nil), git.path, ["fetch"], timeout: 5).wait()
        if refused {
          #expect(try outcome.get().stdout == "ran\n")
        } else {
          #expect {
            try outcome.get()
          } throws: { "\($0)".contains("opened no second session") }
        }
      }

      #expect(bench.intercepted.count == Kind.long.limit + 1)
      #expect(git.shells == (refused ? Array(repeating: master.pid, count: Kind.long.limit + 1) : []))
    }
  }

  // MARK: The end of the connection

  /// The deadline of the waiting command is 45 s away, so only the end of the connection can fail it in time.
  @Test(.timeLimit(.minutes(1)), arguments: Kind.allCases, HostChannelTests.Ending.allCases)
  func theEndOfTheConnectionFailsAWaitingCommandWhichNeverRuns(kind: Kind, ending: HostChannelTests.Ending) throws {
    try withLink { bench in
      try bench.connect()
      let held = try fill(kind, in: bench)
      let queued = try CountedProgram("queued/git", in: bench)
      let next = try CountedProgram("next/git", in: bench)
      let flight = Flight(bench.link.machine, queued.path, [kind.subcommand], timeout: 30)
      let waited = queued.waits(flight)

      try bench.end(ending)
      let outcome = try flight.wait()
      let stateAtOutcome = bench.link.status.state
      try bench.reconnect(after: ending)
      for _ in 0...kind.limit { try next.run(kind.subcommand) }
      for (git, _) in held { try git.release() }
      let ranLate = waitUntil(seconds: 0.5) { !queued.shells.isEmpty }

      #expect(waited)
      #expect(throws: HostCommandNotSent.self) { try outcome.get() }
      #expect(stateAtOutcome == (ending == .drop ? .unreachable : .disconnected))
      #expect(next.shells.count == kind.limit + 1)
      #expect(!ranLate)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: HostChannelTests.Ending.allCases)
  func theEndOfTheConnectionEndsIdleAndBusyGitShells(ending: HostChannelTests.Ending) throws {
    try withLink { bench in
      try bench.connect()
      let slow = try HeldProgram("slow/git", in: bench)
      let quick = try CountedProgram("quick/git", in: bench)
      let busy = Flight(bench.link.machine, slow.path, ["status"], timeout: 30)
      try bench.wait("git status to start") { slow.shells.count == 1 }
      try quick.run("status")
      let shells = slow.shells + quick.shells
      let openBefore = shells.filter { !LinkBench.ended($0) }

      try bench.end(ending)
      let outcome = try busy.wait()

      #expect(Set(shells).count == 2)
      #expect(openBefore == shells)
      #expect(throws: (any Error).self) { try outcome.get() }
      for shell in shells { try bench.waitForExit(shell) }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: HostChannelTests.Ending.allCases)
  func theEndOfTheConnectionFailsAGitCommandWhoseShellStillOpens(ending: HostChannelTests.Ending) throws {
    try withLink { bench in
      try bench.connect()
      let git = try CountedProgram("git", in: bench)
      try bench.interceptChannels("/bin/cat >/dev/null")
      let flight = Flight(bench.link.machine, git.path, ["status"], timeout: 30)
      try bench.wait("the git shell to start") { bench.intercepted.count == 1 }

      try bench.end(ending)
      let outcome = try flight.wait()

      #expect(throws: HostCommandNotSent.self) { try outcome.get() }
      #expect(git.shells.isEmpty)
      try bench.waitForExit(try #require(bench.intercepted.first))
    }
  }

  // MARK: A git shell that ends early

  /// A child of the shell's ssh that holds its stdout keeps the shell open after the process ended.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aGitShellKilledWhileIdleIsReplaced(aChildHoldsStdout: Bool) throws {
    try withLink { bench in
      let master = try bench.connect()
      let connection = bench.link.status.connection
      let git = try CountedProgram("git", in: bench)
      if aChildHoldsStdout {
        try bench.interceptChannels("/bin/sleep 20 &\necho $! >>\(shellQuote(pidFile(bench)))\n\(bench.passOn)")
      }
      try git.run("status")
      let first = try #require(git.shells.first)

      kill(first, SIGKILL)
      try bench.wait("sbd to reap the git shell") { kill(first, 0) != 0 }
      // The shell reports its process as ended a moment after sbd reaped it.
      Thread.sleep(forTimeInterval: 0.2)
      try git.run("status")

      #expect(git.shells.count == 2)
      #expect(git.shells.last != first)
      #expect(git.shells.last != master.pid)
      #expect(bench.channels.count == 2)
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == connection)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aGitShellThatDiesDuringItsCommandFailsItWithoutASecondRun() throws {
    try withLink { bench in
      let master = try bench.connect()
      let connection = bench.link.status.connection
      let slow = try HeldProgram("slow/git", in: bench)
      let next = try CountedProgram("next/git", in: bench)
      let status = Flight(bench.link.machine, slow.path, ["status"], timeout: 30)
      try bench.wait("git status to start") { slow.shells.count == 1 }
      let shell = try #require(slow.shells.first)

      kill(shell, SIGKILL)
      let outcome = try status.wait()
      try next.run("status")

      #expect { try outcome.get() } throws: { !$0.sentNothingToHost }
      #expect(slow.shells.count == 1)
      #expect(next.shells.count == 1)
      #expect(!next.shells.contains(shell))
      #expect(!next.shells.contains(master.pid))
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == connection)
    }
  }

  // MARK: A git command that gets no answer

  @Test(.timeLimit(.minutes(1)))
  func aGitCommandThatMissesItsDeadlineClosesOnlyItsOwnShell() throws {
    try withLink { bench in
      let master = try bench.connect()
      let connection = bench.link.status.connection
      let git = try CountedProgram("git", in: bench)
      try bench.silenceNextChannel()

      // The slack keeps the deadline above the time that a slow handshake takes.
      let flight = Flight(bench.link.machine(slack: 4, check: nil), git.path, ["status"], timeout: 1)
      let outcome = try flight.wait(seconds: 20)
      let silent = try #require(bench.intercepted.first)
      let ranBefore = git.shells
      try git.run("status")

      #expect {
        try outcome.get()
      } throws: { "\($0)".contains("the host did not answer command") }
      #expect(ranBefore.isEmpty)
      #expect(git.shells.count == 1)
      #expect(git.shells == bench.intercepted.filter { $0 != silent })
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == connection)
      #expect(try bench.link.shell().pid == master.pid)
      try bench.waitForExit(silent)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func confirmedThrowsWhenAGitCommandMissesItsDeadlineThoughTheBodySwallowedTheFailure() throws {
    try withSite { b in
      let connection = b.link.status.connection
      let git = try CountedProgram("git", in: b.bench)
      try b.bench.silenceNextChannel()

      let result = Result {
        try b.site.confirmed("a git read") { machine in
          let answer = try Flight(machine, git.path, ["status"], timeout: 1).wait(seconds: 20)
          return (try? answer.get()) == nil ? "no answer" : "answered"
        }
      }

      #expect {
        try result.get()
      } throws: { isUnread($0) }
      #expect(b.bench.intercepted.count == 1)
      #expect(b.link.status.state == .connected)
      #expect(b.link.status.connection == connection)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Kind.allCases)
  func confirmedThrowsWhenACommandWaitsPastItsDeadlineThoughTheBodySwallowedTheFailure(kind: Kind) throws {
    try withSite { b in
      let held = try fill(kind, in: b.bench)
      let queued = try CountedProgram("queued/git", in: b.bench)

      let result = Result {
        try b.site.confirmed("a git command", slack: 1) { machine in
          let answer = try Flight(machine, queued.path, [kind.subcommand], timeout: 0.5).wait()
          return (try? answer.get()) == nil ? "no answer" : "answered"
        }
      }
      let heldStillRan = held.allSatisfy(\.flight.isRunning)
      for (git, _) in held { try git.release() }

      #expect {
        try result.get()
      } throws: { isUnread($0) && $0.sentNothingToHost }
      #expect(heldStillRan)
      #expect(queued.shells.isEmpty)
      #expect(b.link.status.state == .connected)
    }
  }

  // MARK: A refused git shell

  @Test(.timeLimit(.minutes(1)))
  func aRefusedGitCommandRunsOnceOnTheSharedShellAndNoSessionOpensFor60Seconds() throws {
    try withLink { bench in
      let master = try bench.connect()
      let connection = bench.link.status.connection
      let git = try CountedProgram("git", in: bench)
      try bench.refuseChannels()

      try git.run("status")
      let afterFirst = (ran: git.shells, sessions: bench.intercepted.count)
      try git.run("status")
      bench.clock.advance(59_000)
      try git.run("status")
      let sessionsWithin60Seconds = bench.intercepted.count
      bench.clock.advance(2_000)
      try git.run("status")

      #expect(afterFirst.ran == [master.pid])
      #expect(afterFirst.sessions == 1)
      #expect(sessionsWithin60Seconds == 1)
      #expect(bench.intercepted.count == 2)
      #expect(git.shells == Array(repeating: master.pid, count: 4))
      #expect(bench.link.status.state == .connected)
      #expect(bench.link.status.connection == connection)
    }
  }

  /// What ended the wait for the handshake of a git shell that the host never answers.
  enum Cut: String, CaseIterable, Sendable {
    case theHandshakeLimit, itsDeadline, itsDeadlineAfterAWaitForASession
  }

  /// A command that waited for a session can have too little time left for any host to answer, so the next command
  /// tries again.
  @Test(.timeLimit(.minutes(1)), arguments: Cut.allCases)
  func aGitCommandWhoseShellShakesNoHandsInTimeFailsAndTheNextRunsWhereTheHostAllows(cut: Cut) throws {
    try withLink(channelSeconds: cut == .theHandshakeLimit ? 1 : HostTimeouts.sshHelperSeconds) { bench in
      let master = try bench.connect()
      let git = try CountedProgram("git", in: bench)
      let held = cut == .itsDeadlineAfterAWaitForASession ? try fill(.read, in: bench) : []
      let used = shellQuote("\(bench.home.path)/used")
      try bench.interceptChannels("if mkdir \(used) 2>/dev/null; then /bin/cat >/dev/null; exit; fi\n\(bench.passOn)")

      let machine = cut == .theHandshakeLimit ? bench.link.machine : bench.link.machine(slack: 1, check: nil)
      let flight = Flight(machine, git.path, ["status"], timeout: cut == .theHandshakeLimit ? 30 : 0.5)
      var waited = true
      if let first = held.first {
        waited = git.waits(flight)
        // A git shell that ended leaves no idle shell, so the waiting command opens one.
        kill(try #require(first.program.shells.first), SIGKILL)
      }
      let outcome = try flight.wait()
      let ranBefore = git.shells
      try git.run("status")
      for (program, _) in held { try program.release() }

      #expect(waited)
      #expect {
        try outcome.get()
      } throws: { "\($0)".contains("opened no second session") }
      #expect(ranBefore.isEmpty)
      if cut == .itsDeadlineAfterAWaitForASession {
        #expect(bench.intercepted.count == 2)
        #expect(git.shells == [try #require(bench.intercepted.last)])
      } else {
        #expect(bench.intercepted.count == 1)
        #expect(git.shells == [master.pid])
      }
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHostThatAllowsSessionsAgainGetsAGitShellAfter60Seconds() throws {
    try withLink { bench in
      let master = try bench.connect()
      let git = try CountedProgram("git", in: bench)
      let allow = "\(bench.home.path)/allow"
      try bench.interceptChannels("if [ -e \(shellQuote(allow)) ]; then \(bench.passOn); fi\n\(LinkBench.refuse)")
      try git.run("status")

      try Data().write(to: URL(fileURLWithPath: allow))
      bench.clock.advance(61_000)
      try git.run("status")
      try git.run("status")

      let shell = try #require(bench.intercepted.last)
      #expect(git.shells == [master.pid, shell, shell])
      #expect(bench.intercepted.count == 2)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Kind.allCases)
  func aRefusalOfOneKindLeavesTheOtherKindItsOwnShell(refused: Kind) throws {
    try withLink { bench in
      let master = try bench.connect()
      let git = try CountedProgram("git", in: bench)
      let other: Kind = refused == .read ? .long : .read
      let allow = "\(bench.home.path)/allow"
      try bench.interceptChannels("if [ -e \(shellQuote(allow)) ]; then \(bench.passOn); fi\n\(LinkBench.refuse)")
      try git.run(refused.subcommand)

      try Data().write(to: URL(fileURLWithPath: allow))
      try git.run(other.subcommand)

      let shell = try #require(bench.intercepted.last)
      #expect(git.shells == [master.pid, shell])
      #expect(bench.intercepted.count == 2)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anIdleGitShellIsUsedWithin60SecondsOfARefusal() throws {
    try withLink { bench in
      let master = try bench.connect()
      let slow = try HeldProgram("slow/git", in: bench)
      let git = try CountedProgram("quick/git", in: bench)
      let status = Flight(bench.link.machine, slow.path, ["status"], timeout: 30)
      try bench.wait("git status to start") { slow.shells.count == 1 }
      try bench.refuseChannels()

      try git.run("status")
      try slow.release()
      _ = try status.wait().get()
      try git.run("status")

      #expect(git.shells == [master.pid] + slow.shells)
      #expect(bench.intercepted.count == 1)
    }
  }

  // MARK: What comes back

  /// The shared shell, a new git shell, a reused git shell, and a long command's shell must give the same answer to the
  /// same command.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: ["", "null", "it's \"quoted\" $HOME\n\n", String(repeating: "0123456789 é\n", count: 10_000)])
  func eachShellReturnsTheSameAnswer(input: String) throws {
    try withLink { bench in
      let master = try bench.connect()
      let shells = "\(bench.home.path)/shells"
      let words = ["status", "it's", "two  words", "", "new\nline", "$HOME `x` \\"]
      let git = "\(bench.home.path)/git"
      let other = "\(bench.home.path)/other"
      for path in [git, other] {
        try SiteBench.write(
          #"""
          #!/bin/sh
          echo "$PPID" >>\#(shellQuote(shells))
          printf '[%s]' "${GREETING-unset}" "$@"
          /bin/cat
          printf 'err %s' "${GREETING-unset}" >&2
          exit 7

          """#, to: path)
      }
      let environments: [[String: String]?] = [["GREETING": "a 'b'  \"c\"\nd"], nil]

      for env in environments {
        for (program, timeout) in [(other, 20.0), (git, 20), (git, 20), (other, 600)] {
          let r = try bench.link.machine.run(program, words, env: env, input: Data(input.utf8), timeout: timeout)

          let greeting = env?["GREETING"] ?? "unset"
          #expect(r.status == 7)
          #expect(r.stdout == ([greeting] + words).map { "[\($0)]" }.joined() + input)
          #expect(r.stderr == "err \(greeting)")
          #expect(!r.timedOut)
        }
      }
      let opened = bench.channels.map(\.pid)
      try #require(opened.count == 3)
      let (git1, long1, long2) = (opened[0], opened[1], opened[2])
      #expect(pids(in: shells) == [master.pid, git1, git1, long1, master.pid, git1, git1, long2])
    }
  }
}

/// A git read on a host that gets no answer stops the reads of that repo, as one that runs past its timeout does.
@Suite struct HostGitStallTests {
  private struct Host {
    let site: RemoteSite
    let bench: LinkBench
    let service: Service
    let git: CountedProgram
    let repo: String

    /// The site with 1 s for each git read.
    var brief: CheckedSite { CheckedSite(site, machine: site.machine, gitSeconds: 1) }
    var stalls: [GitStall] { service.gitStalls.list(now: nowMs()) }

    func status(at site: any SessionSite, limit: GitLimit = .read) throws -> CommandResult {
      try service.runGit(repo, ["status"], at: site, limit: limit)
    }

    /// A `git status` that asks for 10 s in a request with 1 s left.
    func requestStatus() throws -> CommandResult {
      try HostReadLimit.$request.withValue(HostReadLimit(seconds: 1)) { try status(at: site) }
    }

    /// The error of a `git status` that records no stall and leaves the link connected.
    func failureWithoutStall(
      limit: GitLimit = .read, at site: (any SessionSite)? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> any Error {
      let connection = bench.link.status.connection

      let error = try #require(
        #expect(throws: (any Error).self, sourceLocation: sourceLocation) {
          try status(at: site ?? brief, limit: limit)
        }, sourceLocation: sourceLocation)

      #expect(!(error is GitUnanswered), "\(error)", sourceLocation: sourceLocation)
      #expect(stalls.isEmpty, sourceLocation: sourceLocation)
      #expect(bench.link.status.state == .connected, sourceLocation: sourceLocation)
      #expect(bench.link.status.connection == connection, sourceLocation: sourceLocation)
      return error
    }
  }

  private func withHost(_ body: (Host) throws -> Void) throws {
    var git: CountedProgram?
    try withSite(beforeSetup: { git = try CountedProgram("box-bin/git", in: $0.bench) }) { b in
      let git = try #require(git)
      try #require(try b.site.git() == git.path)
      let repo = "\(b.home)/repo"
      try FileManager.default.createDirectory(atPath: "\(repo)/.git", withIntermediateDirectories: true)
      try withService(config: ["gitTimeoutSeconds": 10]) { service, _ in
        try body(Host(site: b.site, bench: b.bench, service: service, git: git, repo: repo))
      }
    }
  }

  // MARK: A stall

  @Test(.timeLimit(.minutes(1)))
  func anUnansweredReadRecordsOneStallOnTheHostAndLeavesTheLinkConnected() throws {
    try withHost { host in
      let connection = host.bench.link.status.connection
      try host.bench.silenceNextChannel()

      #expect(throws: GitUnanswered.self) { try host.status(at: host.brief) }

      let stall = try #require(host.stalls.first)
      #expect(host.stalls.count == 1)
      #expect(stall.repo == "\(host.repo)/.git")
      #expect(stall.host == "mini")
      #expect(stall.command == "status")
      #expect(stall.seconds == 1)
      #expect(host.git.shells.isEmpty)
      #expect(host.bench.link.status.state == .connected)
      #expect(host.bench.link.status.connection == connection)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func afterAnUnansweredReadOnlyAReadWithMoreTimeRuns() throws {
    try withHost { host in
      try host.bench.silenceNextChannel()
      #expect(throws: GitUnanswered.self) { try host.status(at: host.brief) }

      #expect(throws: GitUnanswered.self) { try host.status(at: host.brief) }
      let refused = (runs: host.git.shells.count, sessions: host.bench.intercepted.count)
      let longer = try host.status(at: host.site)

      #expect(refused.runs == 0)
      #expect(refused.sessions == 1, "the refused read opened an ssh session")
      #expect(longer.stdout == "ran\n")
      #expect(host.git.shells.count == 1)
    }
  }

  /// The scope sends nothing after the unanswered read, so it can't look for the repo's `.git`. The stall then names the
  /// folder of the read.
  @Test(.timeLimit(.minutes(1)))
  func anUnansweredReadInAScopeThrowsHostUnreadAndRecordsTheStall() throws {
    try withHost { host in
      try host.bench.silenceNextChannel()

      #expect {
        try host.site.scoped("a git read") { scope in
          try host.status(at: CheckedSite(scope.site, machine: scope.site.machine, gitSeconds: 1))
        }
      } throws: { isUnread($0) && !$0.sentNothingToHost }

      #expect(host.stalls.map(\.host) == ["mini"])
      #expect(host.stalls.map(\.repo) == [host.repo])
      #expect(throws: GitUnanswered.self) { try host.status(at: host.brief) }
      #expect(host.git.shells.isEmpty)
      #expect(host.bench.intercepted.count == 1)
    }
  }

  /// The link drops with its shared shell, so sbd can't look for the repo's `.git`. The stall then names the folder of
  /// the read.
  @Test(.timeLimit(.minutes(1)))
  func anUnansweredReadInTheSharedShellKeepsItsStallAfterAReconnect() throws {
    try withHost { host in
      try host.bench.refuseChannels()
      let master = try #require(host.bench.masters().last)
      kill(master.pid, SIGSTOP)

      #expect(throws: GitUnanswered.self) { try host.status(at: host.brief) }
      // A shell that SIGCONT resumes could run the git command that it has not read yet, so this kills the shell.
      try host.bench.end(.drop)
      try host.bench.reconnect(after: .drop)

      #expect(host.stalls.map(\.repo) == [host.repo])
      #expect(throws: GitUnanswered.self) { try host.status(at: host.brief) }
      #expect(host.git.shells.isEmpty)
    }
  }

  /// The host gives git only the time that the request has left, and at least 5 s.
  @Test(.timeLimit(.minutes(1)))
  func aStallOfARequestsReadLastsOnlyForTheTimeThatGitHad() throws {
    try withHost { host in
      try host.bench.silenceNextChannel()

      #expect(throws: GitUnanswered.self) { try host.requestStatus() }

      #expect(host.stalls.map(\.seconds) == [RemoteSite.commandSeconds])
      #expect(throws: GitUnanswered.self) { try host.status(at: host.brief) }
      #expect(throws: GitUnanswered.self, "the next request gets no more time") { try host.requestStatus() }
      #expect(host.git.shells.isEmpty)
      let longer = try host.status(at: CheckedSite(host.site, machine: host.site.machine, gitSeconds: 6))
      #expect(longer.stdout == "ran\n")
    }
  }

  /// A stall of a slow repo would otherwise refuse each request on its sessions for 10 minutes.
  @Test(.timeLimit(.minutes(1)))
  func aRequestsReadThatAsksForMoreTimeRunsDuringAStall() throws {
    try withHost { host in
      let repo = SitePath("\(host.repo)/.git", at: host.site)
      host.service.gitStalls.record(repo, command: "status", seconds: 8, now: nowMs())

      let answer = try host.requestStatus()
      #expect(answer.stdout == "ran\n")
    }
  }

  // MARK: No stall

  /// What the git shell does with a read, other than to leave it unanswered.
  enum Fault: String, CaseIterable, Sendable {
    case diesDuringTheCommand, exitsWhileAChildHoldsItsOutput, startsAHeaderAndStops, startsAnAnswerAndStops
    case neverShakesHands

    fileprivate var script: String {
      switch self {
      case .diesDuringTheCommand: FakeShell.script(then: "\(FakeShell.awaitRequest)exit 0")
      case .exitsWhileAChildHoldsItsOutput:
        FakeShell.script(then: "\(FakeShell.awaitRequest)sleep 10 &\nexit 0")
      case .startsAHeaderAndStops:
        FakeShell.script(then: "\(FakeShell.awaitRequest)printf 'SB1 1 0'\ncat >/dev/null")
      case .startsAnAnswerAndStops:
        FakeShell.script(then: "\(FakeShell.awaitRequest)printf 'SB1 1 0 100 0\\nran'\ncat >/dev/null")
      case .neverShakesHands: "cat >/dev/null"
      }
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: Fault.allCases)
  func aReadThatFailsInAnotherWayRecordsNoStall(fault: Fault) throws {
    try withHost { host in
      let shell = "\(host.bench.home.path)/faulty-host"
      try SiteBench.write(fault.script, to: shell)
      try host.bench.interceptChannels("exec /bin/sh \(shellQuote(shell))")

      let error = try host.failureWithoutStall()

      #expect(error.sentNothingToHost == (fault == .neverShakesHands), "\(error)")
      #expect(host.bench.intercepted.count == 1)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func anUnansweredCommandWithAnotherLimitRecordsNoStall(network: Bool) throws {
    try withHost { host in
      try host.bench.silenceNextChannel()
      // The site's own machine gives a command without a timeout 30 s.
      let machine = TimedMachine(host.bench.link.machine(slack: 3, check: nil), fallback: 1)

      let error = try host.failureWithoutStall(
        limit: network ? .network(seconds: 1) : .unlimited, at: CheckedSite(host.site, machine: machine))

      #expect("\(error)".contains("the host did not answer command"), "\(error)")
    }
  }
}
