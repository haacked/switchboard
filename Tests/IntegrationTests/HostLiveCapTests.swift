import Foundation
import SwitchboardCore
import Testing

private let refusal = "ssh: connect to host mini.local port 22: Operation timed out"

/// A remote session as these tests start it.
private struct OnHost {
  var id: String
  var claudeSessionId: String
}

/// Each host has its own live cap: its `liveCap` key, else config.json's `liveCap`. A host's cap counts only the
/// sessions on that host, and the Mac's cap counts only local sessions. A session whose host sbd can't read keeps
/// its slot, and sbd stops nothing on a host it can't read.
@Suite(.blocking(timeLimit: .seconds(180))) struct HostLiveCapTests {
  /// A sbd whose Mac has the cap `macCap`, with the host mini, whose `liveCap` key is `hostCap` or absent.
  private func instance(macCap: Int = 1, hostCap: Int? = 1) throws -> Instance {
    try Instance.remote(
      host: hostCap.map { ["liveCap": .number(Double($0))] } ?? [:], config: ["liveCap": .number(Double(macCap))])
  }

  /// Starts a session on mini in its own folder, named after the folder, with the prompt.
  private func newOnHost(_ sbd: Instance, _ folder: String, prompt: String) throws -> OnHost {
    try sbd.makeBoxFolder(folder)
    let summary = try sbd.newOnHost("~/\(folder)", "--prompt", prompt, "--name", folder)
    return OnHost(id: try sbd.id(of: summary), claudeSessionId: try #require(summary["claudeSessionId"]?.string))
  }

  /// A session on mini in the middle of a long tool call.
  private func busyOnHost(_ sbd: Instance, _ folder: String, seconds: Int = 30) throws -> OnHost {
    let s = try newOnHost(sbd, folder, prompt: "slow \(seconds)")
    try sbd.waitFor(s.id, "\(folder)'s slow tool on the box", timeout: 30) {
      $0.state == .working && $0.claudePid != nil
    }
    return s
  }

  /// A session on mini whose first turn has ended, with claude still running.
  private func idleOnHost(_ sbd: Instance, _ folder: String) throws -> OnHost {
    let s = try newOnHost(sbd, folder, prompt: "hello")
    try sbd.waitFor(s.id, "\(folder)'s first reply on the box", timeout: 30) {
      $0.lastReply == "Done: hello" && $0.claudePid != nil
    }
    return s
  }

  /// Whether the session's start waits for a slot. The text of a host's queued reason is not fixed, so this reads
  /// only that it is queued and names a full cap.
  private func isQueued(_ s: SessionSummary, cap: Int) -> Bool {
    s.claudePid == nil && s.reason.contains("queued") && s.reason.contains("\(cap) of \(cap)")
  }

  @discardableResult
  private func waitForQueued(_ sbd: Instance, _ id: String, cap: Int = 1) throws -> SessionSummary {
    try sbd.waitFor(id, "the queued start", timeout: 30) { isQueued($0, cap: cap) }
  }

  /// The row of `sb live --json`'s `hosts` for the host.
  private func hostRow(_ sbd: Instance, _ host: String = "mini") throws -> JSON {
    let status = try sbd.liveStatus()
    let rows = try #require(status["hosts"]?.array, "sb live --json has no hosts: \(status.text)")
    return try #require(rows.first { $0["host"]?.string == host }, "no row for \(host): \(status.text)")
  }

  private func ids(_ row: JSON, _ list: String) -> [String] {
    (row[list]?.array ?? []).compactMap { $0["session"]?.string }
  }

  /// Whether the box's claude stub ever ran for the conversation.
  private func startedOnBox(_ sbd: Instance, _ s: OnHost) -> Bool {
    sbd.boxStubArgs().contains { $0.contains(s.claudeSessionId) }
  }

  // MARK: Each cap counts its own sessions

  /// The Mac's cap of 2 would let the second start on mini run, so a queue shows that mini's own key wins.
  @Test func aHostWithACapOfOneQueuesItsSecondStartWhileTheMacStartsASession() throws {
    let sbd = try instance(macCap: 2, hostCap: 1)
    _ = try busyOnHost(sbd, "a")

    let local = try sbd.new(prompt: "hello", name: "mac")
    let b = try newOnHost(sbd, "b", prompt: "hello")

    try sbd.waitFor(local.id, "the local session's reply") { $0.lastReply == "Done: hello" }
    try waitForQueued(sbd, b.id)
    try sbd.advanceClock(1_000)
    #expect(!startedOnBox(sbd, b), "the second start on mini ran past the host's cap")
    #expect(try sbd.events(b.id).contains { $0.kind == "start-queued" })
  }

  @Test func sbLiveJsonListsTheHostWithItsCapItsLiveAndItsQueuedSessions() throws {
    let sbd = try instance(macCap: 1, hostCap: 1)
    let a = try busyOnHost(sbd, "a")
    let local = try sbd.new(prompt: "hello", name: "mac")
    try sbd.waitFor(local.id, "the local session's reply") { $0.lastReply == "Done: hello" }
    let b = try newOnHost(sbd, "b", prompt: "hello")
    try waitForQueued(sbd, b.id)

    let status = try sbd.liveStatus()
    let row = try hostRow(sbd)

    #expect(status["cap"]?.int == 1)
    #expect(try sbd.liveIds("live") == [local.id], "the Mac's live list holds a session on mini")
    #expect(try sbd.liveIds("queued").isEmpty)
    #expect(row["cap"]?.int == 1)
    #expect(ids(row, "live") == [a.id])
    #expect(ids(row, "queued") == [b.id])
    #expect((row["live"]?.array ?? []).allSatisfy { $0["pid"]?.int != nil && $0["name"]?.string != nil })
    #expect(row["queued"]?.array?.first?["since"]?.int != nil)
    #expect(status["hosts"]?.array?.count == 1, "\(status.text)")
  }

  /// The text of the host's line is not fixed. It names the host, its count of live sessions, and its cap.
  @Test func sbLivePrintsALineForTheHost() throws {
    let sbd = try instance(macCap: 1, hostCap: 1)
    _ = try busyOnHost(sbd, "alpha-on-mini")
    let b = try newOnHost(sbd, "bravo-on-mini", prompt: "hello")
    try waitForQueued(sbd, b.id)

    let text = try sbd.sb("live")

    let lines = text.split(separator: "\n").map(String.init)
    #expect(lines.contains { $0.contains("mini") && $0.contains("1 of 1") }, "\(text)")
    #expect(text.contains("alpha-on-mini"), "\(text)")
    #expect(text.contains("bravo-on-mini"), "\(text)")
    #expect(lines.first?.hasPrefix("0 of 1 claude processes live, 0 queued") == true, "\(text)")
  }

  /// With no `liveCap` key, the host takes config.json's `liveCap`, and its sessions still count only against it.
  @Test func aHostWithNoLiveCapTakesTheCapOfTheConfigAndARemoteSessionLeavesTheMacsSlotFree() throws {
    let sbd = try instance(macCap: 1, hostCap: nil)
    let a = try busyOnHost(sbd, "a")

    let local = try sbd.new(prompt: "hello", name: "mac")

    let started = try sbd.waitFor(local.id, "the local session's reply") { $0.lastReply == "Done: hello" }
    #expect(started.reason.contains("queued") == false)
    let row = try hostRow(sbd)
    #expect(row["cap"]?.int == 1)
    #expect(ids(row, "live") == [a.id])
  }

  @Test func sbLiveSetSetsTheMacsCapAndLeavesTheHostsCap() throws {
    let sbd = try instance(macCap: 1, hostCap: 1)
    _ = try busyOnHost(sbd, "a")

    try sbd.sb("live", "--set", "3")

    #expect(try sbd.liveStatus()["cap"]?.int == 3)
    #expect(try hostRow(sbd)["cap"]?.int == 1)
  }

  // MARK: A slot frees on the host

  @Test func aQueuedStartOnAHostRunsWhenASlotOnThatHostFrees() throws {
    let sbd = try instance(macCap: 1, hostCap: 1)
    let a = try busyOnHost(sbd, "a")
    let b = try newOnHost(sbd, "b", prompt: "hello")
    try waitForQueued(sbd, b.id)

    try sbd.sb("stop", a.id)

    try sbd.waitFor(b.id, "the queued start on mini to run", timeout: 45) { $0.lastReply == "Done: hello" }
    #expect(ids(try hostRow(sbd), "queued").isEmpty)
  }

  /// A sbd whose box runs its own `true`. While the home's `true-gate` exists, that `true` creates `true-waiting` and
  /// waits for the gate to go. The box's tmux is wrapped because a pane gets the PATH of the client that creates it.
  private func instanceWithHeldPlaceholder(hostCap: Int) throws -> Instance {
    let sbd = try Instance.remote(
      host: ["liveCap": .number(Double(hostCap))], boxBin: true, startingSbd: false)
    let tmux = try #require(findExecutable("tmux"))
    let held = """
      #!/bin/sh
      if [ -e '\(sbd.gate("true-gate"))' ]; then : >'\(sbd.gate("true-waiting"))'; fi
      while [ -e '\(sbd.gate("true-gate"))' ]; do /bin/sleep 0.05; done

      """
    try sbd.writeBoxProgram("true", held)
    try sbd.writeBoxProgram("tmux", "#!/bin/sh\nexport PATH='\(sbd.boxBin)':\"$PATH\"\nexec '\(tmux)' \"$@\"\n")
    try sbd.startSbd()
    return sbd
  }

  /// sbd's read of the host after a stop also reads b's pane, so the queued start meets a placeholder that tmux
  /// reports as running. The cap leaves a slot for the start even when sbd counts the placeholder as a claude.
  @Test func aQueuedStartRunsWhileThePlaceholderOfItsPaneStillRuns() throws {
    let sbd = try instanceWithHeldPlaceholder(hostCap: 2)
    let a = try busyOnHost(sbd, "a", seconds: 120)
    let c = try busyOnHost(sbd, "c", seconds: 120)
    try sbd.makeBoxFolder("b")
    let summary = try sbd.newOnHost("~/b", "--name", "b")
    let b = OnHost(id: try sbd.id(of: summary), claudeSessionId: try #require(summary["claudeSessionId"]?.string))
    try waitForQueued(sbd, b.id, cap: 2)
    sbd.hold("true-gate")
    defer { try? sbd.release("true-gate") }
    let pane = try sbd.client.open(b.id).claude
    try sbd.waitFor("b's placeholder to run") { FileManager.default.fileExists(atPath: sbd.gate("true-waiting")) }
    try #require(try sbd.boxTmux("display-message", "-p", "-t", "=\(pane):", "#{pane_dead}").stdout == "0\n")

    try sbd.sb("stop", a.id)
    try sbd.sb("stop", c.id)

    try sbd.waitFor(b.id, "b's queued start on mini to run", timeout: 45) {
      $0.live && $0.claudePid != nil && startedOnBox(sbd, b)
    }
    #expect(try sbd.launchEvents(b.id, after: 0).map(\.kind) == ["started"])
  }

  /// Gives mini the cap 1 and the repositories, each at a folder below the host's home. sbd must not run.
  private func giveRepos(_ sbd: Instance, _ repos: [String: JSON]) throws {
    let mini = Instance.remoteHost(Instance.boxDestination, ["liveCap": 1, "repos": .object(repos)])
    try sbd.set("hosts", to: ["mini": mini])
  }

  /// config.json gives ~/b to another repository while b's first start waits for a slot.
  @Test func aQueuedFirstStartRunsOnlyInTheRepositoryItWasStartedFor() throws {
    let sbd = try Instance.remote(startingSbd: false)
    try giveRepos(sbd, ["Acme/Ledger": "~/b"])
    try sbd.startSbd()
    let a = try busyOnHost(sbd, "a", seconds: 120)
    let folder = try Repos.create("\(sbd.boxHome)/b", origin: "https://github.com/Acme/Charts.git")
    let b = try newOnHost(sbd, "b", prompt: "hello")
    try waitForQueued(sbd, b.id)

    sbd.stopSbd()
    try giveRepos(sbd, ["Acme/Charts": "~/b"])
    try sbd.startSbd()
    try sbd.connectHost()
    try sbd.sb("stop", a.id)
    try sbd.waitFor(a.id, "a to stop", timeout: 30) { $0.claudePid == nil && !$0.live }

    let refused = try sbd.run("open", b.id)
    #expect(refused.status != 0)
    #expect(refused.stderr.contains("was started for Acme/Ledger"), "\(refused.stderr)")
    try sbd.advanceClock(600_000)
    try sbd.advanceClock(600_000)
    #expect(!startedOnBox(sbd, b), "claude ran in another repository")

    try Repos.git(folder, "remote", "set-url", "origin", "https://github.com/Acme/Ledger.git")
    try sbd.sb("open", b.id)
    try sbd.waitFor(b.id, "b's start in its repository", timeout: 45) { $0.lastReply == "Done: hello" }
    #expect(try sbd.events(b.id, kind: "UserPromptSubmit").count == 1)
    #expect(try sbd.launchEvents(b.id, after: 0).count == 1)
  }

  @Test func anIdleRemoteSessionIsStoppedToMakeRoomOnItsHost() throws {
    let sbd = try instance(macCap: 1, hostCap: 1)
    let a = try idleOnHost(sbd, "a")

    let b = try newOnHost(sbd, "b", prompt: "hello")

    try sbd.waitFor(b.id, "b's start on mini", timeout: 45) { $0.lastReply == "Done: hello" }
    #expect(try !sbd.capStops(a.id).isEmpty)
    #expect(try sbd.get(a.id).claudePid == nil)
  }

  /// A start that waits for a slot on mini never stops a session on this Mac.
  @Test func anIdleLocalSessionIsNotStoppedForAQueuedStartOnAHost() throws {
    let sbd = try instance(macCap: 1, hostCap: 1)
    let local = try sbd.new(prompt: "hello", name: "mac")
    let idle = try sbd.waitFor(local.id, "the local reply") { $0.lastReply == "Done: hello" && $0.claudePid != nil }
    _ = try busyOnHost(sbd, "a")
    let b = try newOnHost(sbd, "b", prompt: "hello")
    try waitForQueued(sbd, b.id)

    try sbd.advanceClock(1_000)
    try sbd.advanceClock(1_000)

    #expect(try sbd.get(local.id).claudePid == idle.claudePid)
    #expect(try sbd.capStops(local.id).isEmpty)
    #expect(try !sbd.events(local.id).contains { $0.kind == "stopped" })
  }

  /// A start that waits for a slot on this Mac never stops a session on a host.
  @Test func anIdleRemoteSessionIsNotStoppedForAQueuedStartOnTheMac() throws {
    let sbd = try instance(macCap: 1, hostCap: 1)
    let remote = try idleOnHost(sbd, "a")
    let pid = try #require(try sbd.get(remote.id).claudePid)
    let busy = try sbd.new(prompt: "slow 30", name: "busy")
    try sbd.waitFor(busy.id, "the local slow tool") { $0.state == .working && $0.claudePid != nil }
    let queued = try sbd.new(prompt: "hello", name: "queued")
    try sbd.waitFor(queued.id, "the local queued start") { $0.reason.contains("queued") && $0.claudePid == nil }

    try sbd.advanceClock(1_000)
    try sbd.advanceClock(1_000)

    #expect(try sbd.get(remote.id).claudePid == pid)
    #expect(try sbd.capStops(remote.id).isEmpty)
    #expect(sbd.runs(pid))
  }

  // MARK: A host that sbd can't read

  /// A session whose host sbd can't read may still run there, so it holds its slot, and the host's queued start
  /// waits.
  @Test func aFrozenSessionKeepsItsSlotOnItsHost() throws {
    let sbd = try instance(macCap: 1, hostCap: 1)
    let a = try busyOnHost(sbd, "a")
    let b = try newOnHost(sbd, "b", prompt: "hello")
    try waitForQueued(sbd, b.id)

    try sbd.dropLinkAndRefuse(refusal)
    for _ in 0..<3 { try sbd.advanceClock(11_000) }

    #expect(!startedOnBox(sbd, b))
    #expect(try sbd.get(b.id).claudePid == nil)
    let row = try hostRow(sbd)
    #expect(ids(row, "live") == [a.id], "\(row.text)")
    #expect(ids(row, "queued") == [b.id], "\(row.text)")
    #expect(try sbd.capStops(a.id).isEmpty)
  }

  /// The turn of `a` ends on the box while the link is down, so `a` is idle there, but sbd can't read that. sbd
  /// stops nothing to make room while the host reads `.unknown`. After the reconnect, the normal rule stops `a`
  /// and `b` starts.
  @Test func anIdleSessionIsNotStoppedForASlotWhileItsHostReadsUnknown() throws {
    let sbd = try instance(macCap: 1, hostCap: 1)
    let a = try busyOnHost(sbd, "a", seconds: 12)
    let pid = try #require(try sbd.get(a.id).claudePid)
    let b = try newOnHost(sbd, "b", prompt: "hello")
    try waitForQueued(sbd, b.id)

    try sbd.dropLinkAndRefuse(refusal)
    try sbd.waitFor("a's turn to end on the box", timeout: 40) {
      sbd.boxSpoolLines().contains {
        $0["session"]?.string == a.id && $0["payload"]?["hook_event_name"]?.string == "Stop"
      }
    }
    for _ in 0..<3 { try sbd.advanceClock(11_000) }

    #expect(sbd.runs(pid), "sbd stopped a claude on a host that it could not read")
    #expect(try sbd.capStops(a.id).isEmpty)
    #expect(try !sbd.events(a.id).contains { $0.kind == "stopped" })
    #expect(!startedOnBox(sbd, b))

    try sbd.restoreLink()
    try sbd.waitFor(b.id, "b's start after the reconnect", timeout: 60) { $0.lastReply == "Done: hello" }
    #expect(try !sbd.capStops(a.id).isEmpty)
  }

  /// When the link drops during the tmux command that starts a queued session's pane.
  enum Drop: String, CaseIterable {
    case beforeTmuxRan = "before"
    case afterTmuxRan = "after"
  }

  /// Puts a tmux on the box that ends the link once, at a start of a pane. The home's `start-drop` file holds the pid
  /// of the ssh master to kill, and whether to kill it before or after the real tmux ran. The `start-status` file
  /// then holds the real tmux's exit status, or `skipped`.
  private func installDroppingTmux(_ sbd: Instance) throws {
    let tmux = try #require(findExecutable("tmux"))
    try sbd.writeBoxProgram(
      "tmux",
      """
      #!/bin/sh
      home='\(sbd.home.path)'
      case " $* " in
      *" new-session "* | *" respawn-pane "*)
        if [ -e "$home/start-drop" ]; then
          read -r when master <"$home/start-drop"
          mv "$home/start-drop" "$home/start-dropped"
          status=skipped
          [ "$when" = before ] || { '\(tmux)' "$@"; status=$?; }
          echo "$status" >"$home/start-status"
          kill -KILL "$master"
          exit 0
        fi
        ;;
      esac
      exec '\(tmux)' "$@"

      """)
  }

  /// Makes the next start of a pane on the box end the link, which then refuses to connect until `restoreLink`.
  private func dropLinkAtNextStart(_ sbd: Instance, _ drop: Drop) throws {
    let master = try #require(try sbd.sshStubPid(Instance.boxDestination))
    try sbd.setSSHStub("refuse", refusal + "\n")
    try "\(drop.rawValue) \(master)\n".write(
      toFile: "\(sbd.home.path)/start-drop", atomically: true, encoding: .utf8)
  }

  private func expectDropped(_ sbd: Instance, _ drop: Drop) throws {
    try sbd.waitFor("the link to drop during the start", timeout: 30) {
      FileManager.default.fileExists(atPath: "\(sbd.home.path)/start-dropped")
    }
    try sbd.waitForHost("mini", "mini's link to be unreachable") { $0.link == .unreachable }
    // The after case needs a pane that tmux started before the link dropped.
    let status = try String(contentsOfFile: "\(sbd.home.path)/start-status", encoding: .utf8)
    #expect(status == (drop == .beforeTmuxRan ? "skipped\n" : "0\n"))
  }

  /// The answer to the start never arrives, so sbd can't tell whether claude runs until it reads the host again.
  @Test(arguments: Drop.allCases, [nil, "hello"])
  func aQueuedStartWhoseLinkDropsPartwayRunsOnceAfterTheReconnect(drop: Drop, prompt: String?) throws {
    let sbd = try Instance.remote(host: ["liveCap": 1], boxBin: true, startingSbd: false)
    try installDroppingTmux(sbd)
    try sbd.startSbd()
    let a = try busyOnHost(sbd, "a", seconds: 120)
    try sbd.makeBoxFolder("b")
    let summary = try sbd.newOnHost("~/b", "--name", "b")
    let b = OnHost(id: try sbd.id(of: summary), claudeSessionId: try #require(summary["claudeSessionId"]?.string))
    try waitForQueued(sbd, b.id)
    if let prompt { try sbd.sb("send", b.id, prompt) }

    try dropLinkAtNextStart(sbd, drop)
    try sbd.sb("stop", a.id)
    try expectDropped(sbd, drop)
    #expect(ids(try hostRow(sbd), "queued") == [b.id])

    try sbd.restoreLink()
    try sbd.waitFor(b.id, "b's claude after the reconnect", timeout: 60) {
      $0.claudePid != nil && (prompt == nil || $0.lastReply == "Done: hello")
    }
    try sbd.waitFor("b's start to leave the queue") { ids(try hostRow(sbd), "queued").isEmpty }
    if prompt == nil {
      try sbd.sb("send", b.id, "hello")
      try sbd.waitFor(b.id, "b's first reply", timeout: 30) { $0.lastReply == "Done: hello" }
    }
    func runs() -> [String] { sbd.boxStubArgs().filter { $0.contains(b.claudeSessionId) } }
    #expect(runs().count == 1, "\(runs())")
    #expect(try sbd.events(b.id).filter { $0.kind == "UserPromptSubmit" }.count == 1)

    // A conversation that sbd doesn't know as started would get `--session-id`, which claude refuses here.
    try sbd.sb("stop", b.id)
    try sbd.waitFor(b.id, "b to stop", timeout: 30) { $0.claudePid == nil && !$0.live }
    try sbd.sb("send", b.id, "again")
    try sbd.waitFor(b.id, "b's reply after the resume", timeout: 30) { $0.lastReply == "Done: again" }
    #expect(runs().last?.hasPrefix("--resume \(b.claudeSessionId)") == true, "\(runs())")
  }

  /// The resume succeeds although sbd can't tell whether claude runs, because a second resume would queue the message
  /// again. The message reaches claude once.
  @Test(arguments: Drop.allCases)
  func aResumeWhoseLinkDropsPartwaySendsItsMessageOnceAfterTheReconnect(drop: Drop) throws {
    let sbd = try Instance.remote(boxBin: true, startingSbd: false)
    try installDroppingTmux(sbd)
    try sbd.startSbd()
    let a = try idleOnHost(sbd, "a")
    try sbd.sb("pause", a.id)
    try sbd.waitFor(a.id, "a to stop", timeout: 30) { $0.claudePid == nil && !$0.live }

    try dropLinkAtNextStart(sbd, drop)
    try sbd.sb("resume", a.id, "--message", "go on")
    try expectDropped(sbd, drop)

    try sbd.restoreLink()
    try sbd.waitFor(a.id, "the reply to the resume's message", timeout: 60) { $0.lastReply == "Done: go on" }
    try sbd.sb("send", a.id, "again")
    try sbd.waitFor(a.id, "the next reply", timeout: 30) { $0.lastReply == "Done: again" }

    let prompts = try sbd.events(a.id, kind: "UserPromptSubmit").map { $0.data["prompt"]?.string }
    #expect(prompts.filter { $0 == "go on" }.count == 1, "\(prompts)")
    let runs = sbd.boxStubArgs().filter { $0.contains(a.claudeSessionId) }
    #expect(runs.count == 2, "\(runs)")
  }

  /// Sessions on a host that sbd can't read once held a slot of this Mac's cap each.
  @Test(arguments: [false, true])
  func sessionsOnADisconnectedHostDoNotHoldTheMacsSlots(running: Bool) throws {
    let sbd = try instance(macCap: 1, hostCap: nil)
    let a = try idleOnHost(sbd, "a")
    if !running {
      try sbd.sb("stop", a.id)
      try sbd.waitFor(a.id, "a to stop on the box") { $0.claudePid == nil && !$0.live }
    }
    try sbd.dropLinkAndRefuse(refusal)
    try sbd.advanceClock(1_000)

    let local = try sbd.new(prompt: "hello", name: "mac")

    let started = try sbd.waitFor(local.id, "the local session's reply") { $0.lastReply == "Done: hello" }
    #expect(!started.reason.contains("queued"))
    #expect(try sbd.liveIds("live") == [local.id])
  }
}
