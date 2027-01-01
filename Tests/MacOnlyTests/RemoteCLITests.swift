import Foundation
import SwitchboardCore
import Testing

private let refusal = "ssh: connect to host mini.local port 22: Connection refused"
private let boxSocketRefusal = "a session on a per-session box can't start sessions. Start them from the Mac"

/// `sb` on a remote host, end to end over the ssh stub: the box's `~/.sb/bin/sb` runs the shim's `cli`, the
/// forward carries the request to the host's socket, and sbd runs this Mac's `sb` in its sandbox as a client of
/// that socket. `BoxShimTests`, `HostCLITests`, and `CLISandboxTests` cover each part's shapes.
@Suite(.blocking(timeLimit: .seconds(300))) struct RemoteCLITests {
  /// One instance walks every step, because each step needs the real forward and listener, and each new instance
  /// would start the box again.
  @Test func aSessionOnTheBoxRunsSbThroughTheShim() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait)
    let local = try sbd.new()
    let s = try sbd.startOnHost()
    let box = ["SB_SESSION_ID": s.id]
    let claude = ["SB_SESSION_ID": s.id, "CLAUDECODE": "1"]
    #expect(FileManager.default.isExecutableFile(atPath: "\(sbd.boxSB)/bin/sb"), "setup wrote no ~/.sb/bin/sb")

    let ls = try sbd.boxSb(["ls", "--json"], env: box)
    #expect(ls.status == 0, "\(text(ls))")
    let listed = (JSON.parse(ls.stdout)?.array ?? []).compactMap { $0["id"]?.string }
    #expect(listed == [s.id], "\(ls.stdout)")

    // The route names this Mac's ssh and control socket, which the box has no use for.
    let terminals = try sbd.boxSb(["open", s.id, "--terminals"], env: box)
    #expect(terminals.status == 0, "\(text(terminals))")
    #expect(JSON.parse(terminals.stdout)?["host"] == "mini", "\(terminals.stdout)")
    #expect(JSON.parse(terminals.stdout)?["route"] == nil, "\(terminals.stdout)")

    let sentBefore = try sbd.events(local.id, kind: "sent").count
    let send = try sbd.boxSb(["send", local.id, "hi"], env: box)
    #expect(send.status == 1, "\(text(send))")
    #expect(send.stderr.contains("that session is not on mini"), "\(send.stderr)")
    #expect(try sbd.events(local.id, kind: "sent").count == sentBefore)

    let marker = "card-\(UUID().uuidString)"
    let card = Data(JSON.object(["summary": .string(marker)]).text.utf8)
    let summary = try sbd.boxSb(["summary", "set"], env: claude, stdin: card)
    #expect(summary.status == 0, "\(text(summary))")
    let cards = try sbd.events(s.id, kind: Triage.sessionEvent)
    #expect(cards.contains { $0.data["summary"]?.string == marker }, "\(cards.map(\.data))")

    let allow = try sbd.boxSb(["allow", s.id], env: claude)
    #expect(allow.status == 1, "\(text(allow))")
    #expect(allow.stderr.contains("allow answers for you, so it doesn't run inside Claude Code"), "\(allow.stderr)")

    let named = try sbd.macCalls(holding: sbd.namesOfRemoteSession(s.id, cwd: s.cwd) + [s.claudeSessionId])
    #expect(
      named.isEmpty, "this Mac's machine log holds \(named.count) calls for the remote session: \(named.prefix(3))")

    try sbd.dropLinkAndRefuse(refusal)
    let started = Date()
    let down = try sbd.boxSb(["ls"], env: box)
    let seconds = Date().timeIntervalSince(started)
    #expect(down.status == 1, "\(text(down))")
    #expect(seconds < 3, "the box's sb took \(seconds) s with the link down")
    #expect(down.stderr.contains("can't reach Switchboard on the Mac"), "\(down.stderr)")
  }

  /// sbd takes the box's `sb` as the session whose pane it runs below, whatever `SB_SESSION_ID` says. A command that
  /// runs outside every pane, and a request that a box process writes to the socket itself, run as no session.
  @Test func theBoxsSbActsOnlyAsTheSessionWhosePaneItRunsIn() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait)
    let a = try sbd.startOnHost()
    let b = try sbd.startOnHost("sb-box-repo-2")
    let url = { (label: String) in "https://example.com/rfcs/\(label)-\(UUID().uuidString)" }
    let (own, asB, outside, raw) = (url("own"), url("as-b"), url("outside"), url("raw"))
    let claude = { (id: String) in ["SB_SESSION_ID": id, "CLAUDECODE": "1"] }

    let added = try sbd.boxSbInPane(a.id, ["link", "add", a.id, own], env: claude(a.id))
    let forged = try sbd.boxSbInPane(a.id, ["link", "add", b.id, asB], env: claude(b.id))
    let unplaced = try sbd.boxSb(["link", "add", a.id, outside], env: claude(a.id))
    let written = try sbd.sendLine(
      Instance.requestLine(
        "link-add", ["session": .string(a.id), "url": .string(raw), "by": "claude", "caller": .string(a.id)]),
      to: sbd.boxSocket)
    let sentAsB = try sbd.boxSbInPane(a.id, ["send", b.id, "as-b"], env: claude(b.id))
    let sentAsA = try sbd.boxSbInPane(a.id, ["send", b.id, "from-a"], env: claude(a.id))

    #expect(added.status == 0, "\(text(added))")
    #expect(forged.status == 1, "\(text(forged))")
    #expect(forged.stderr.contains("as its caller, but it runs inside"), "\(forged.stderr)")
    #expect(unplaced.status == 1, "\(text(unplaced))")
    #expect(unplaced.stderr.contains("only from inside its own session"), "\(unplaced.stderr)")
    #expect(written?["ok"] == false, "\(written?.text ?? "no answer")")
    #expect(
      written?["error"]?.string?.contains("only from inside its own session") == true,
      "\(written?.text ?? "no answer")")
    #expect(sentAsB.status == 1, "\(text(sentAsB))")
    #expect(sentAsB.stderr.contains("but it runs inside"), "\(sentAsB.stderr)")
    #expect(try sbd.sessionLinks(a.id)?.compactMap { $0["url"]?.string } == [own])
    #expect(try sbd.sessionLinks(b.id) == nil)
    #expect(sentAsA.status == 0, "\(text(sentAsA))")
    let sent = try sbd.events(b.id, kind: "sent")
    #expect(sent.map { $0.data["from"]?.string } == [a.id], "\(sent.map(\.data))")
  }

  /// `sb resume` in a session on the box starts another stopped session there with its message, which counts as Claude's.
  @Test func aSessionOnTheBoxResumesAStoppedOne() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait)
    let a = try sbd.startOnHost()
    let b = try sbd.startOnHost("sb-box-repo-2")
    let claude = { (id: String) in ["SB_SESSION_ID": id, "CLAUDECODE": "1"] }
    let authors = { (text: String) in
      try sbd.events(b.id, kind: "sent").filter { $0.data["text"]?.string == text }.map { $0.data["by"]?.string }
    }
    try sbd.stop(b.id)

    let forged = try sbd.boxSbInPane(a.id, ["resume", b.id, "--message", "as-b"], env: claude(b.id))
    let resumed = try sbd.boxSbInPane(a.id, ["resume", b.id, "--message", "from-a"], env: claude(a.id))

    #expect(forged.status == 1, "\(text(forged))")
    #expect(forged.stderr.contains("as its from, but it runs inside"), "\(forged.stderr)")
    #expect(resumed.status == 0, "\(text(resumed))")
    try sbd.waitFor(b.id, "b's reply after the resume", timeout: 30) { $0.lastReply == "Done: from-a" }
    #expect(try authors("from-a") == ["claude"])

    // Without `CLAUDECODE`, the box's `sb` says that the user runs the command.
    try sbd.stop(b.id)
    let outside = try sbd.boxSb(["resume", b.id, "--message", "outside"], env: ["SB_SESSION_ID": a.id])
    #expect(outside.status == 0, "\(text(outside))")
    try sbd.waitFor(b.id, "b's reply to the outside resume", timeout: 30) { $0.lastReply == "Done: outside" }
    #expect(try authors("outside") == ["claude"])
  }

  /// `sb resume` in a session on the box recreates the worktree of a stopped session there. A box can't end a pause, so
  /// the resume of a paused one makes no folder.
  @Test func aSessionOnTheBoxRecreatesTheWorktreeOfAStoppedOneOnly() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait)
    try sbd.connectHost()
    try sbd.makeBoxRepoWithOrigin()
    let b = try sbd.startBoxWorktree(branch: "haacked/feature")
    let a = try sbd.startOnHost("sb-box-repo-2")
    let claude = ["SB_SESSION_ID": a.id, "CLAUDECODE": "1"]
    try sbd.stop(b.id)
    try FileManager.default.removeItem(atPath: b.cwd)

    let resumed = try sbd.boxSbInPane(a.id, ["resume", b.id, "--message", "from-a"], env: claude)

    #expect(resumed.status == 0, "\(text(resumed))")
    try sbd.waitFor(b.id, "b's reply after the resume", timeout: 30) { $0.lastReply == "Done: from-a" }
    #expect(try sbd.git(b.cwd, "symbolic-ref", "--short", "HEAD") == "haacked/feature")

    try sbd.pauseJSON(b.id)
    try sbd.waitForPausedExit(b.id)
    try FileManager.default.removeItem(atPath: b.cwd)
    let refused = try sbd.boxSbInPane(a.id, ["resume", b.id, "--message", "again"], env: claude)

    #expect(refused.status == 1 && refused.stderr.contains("is paused"), "\(text(refused))")
    #expect(!FileManager.default.fileExists(atPath: b.cwd))
  }

  /// A child that a session on the box starts runs on the box, with that session as its parent, whether `sb spawn`
  /// or `sb new` starts it. It is the one end-to-end proof of host inheritance through the shim.
  @Test func aChildStartedFromTheBoxRunsOnTheBox() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait)
    let repo = try Repos.create("\(sbd.boxHome)/sb-box-repo", origin: "https://github.com/o/n.git")
    try sbd.restart(
      setting: "hosts",
      to: ["mini": Instance.remoteHost(Instance.boxDestination, ["repos": ["o/n": .string(repo)]])])
    let parent = try sbd.startOnHost()
    try sbd.makeBoxFolder("repo2")
    try sbd.makeBoxFolder("repo3")
    let claude = ["SB_SESSION_ID": parent.id, "CLAUDECODE": "1"]

    let spawned = try sbd.boxSb(["spawn", "--repo", "o/n", "--branch", "b", "--prompt", "p", "--json"], env: claude)
    let made = try sbd.boxSb(["new", "~/repo2", "--json"], env: claude)
    let toMac = try sbd.boxSb(["new", "~/repo2", "--host", "local", "--json"], env: claude)
    let relative = try sbd.boxSb(["new", "repo3", "--json"], env: claude)

    #expect(spawned.status == 0, "\(text(spawned))")
    #expect(made.status == 0, "\(text(made))")
    for child in [spawned, made] {
      let summary = try #require(JSON.parse(child.stdout), "\(child.stdout)")
      let id = try sbd.id(of: summary)
      let saved = try sbd.summaryJSON(id)
      #expect(saved["host"] == "mini", "\(saved.text)")
      #expect(saved["parent"]?.string == parent.id, "\(saved.text)")
    }
    let madeCwd = JSON.parse(made.stdout)?["cwd"]?.string
    #expect(madeCwd.map(real) == real("\(sbd.boxHome)/repo2"), "\(madeCwd ?? "")")
    #expect(relative.status == 0, "\(text(relative))")
    let relativeCwd = JSON.parse(relative.stdout)?["cwd"]?.string
    #expect(relativeCwd.map(real) == real("\(sbd.boxHome)/repo3"), "\(relativeCwd ?? "")")
    #expect(toMac.status == 1, "\(text(toMac))")
    #expect(toMac.stderr.contains("a session on mini can start sessions only on mini"), "\(toMac.stderr)")
  }

  /// The first `sb new` loses its connection after sbd made the session and before sbd answers. The box's tmux holds
  /// the start of the Claude pane, which comes after sbd saved the session, so no answer exists when the connection
  /// closes. The same command with its id returns that session.
  @Test func aRepeatOfAHostsNewWhoseAnswerWasLostReturnsTheSameSession() throws {
    let sbd = try Instance.remote(boxBin: true, startingSbd: false)
    let tmux = try #require(findExecutable("tmux"))
    let reached = sbd.gate("claude-start-reached")
    let gate = sbd.gate("claude-start-gate")
    try sbd.writeBoxProgram(
      "tmux",
      """
      #!/bin/sh
      case " $* " in
      *" new-session "*"-claude "*)
        : >\(shellQuote(reached))
        while [ -e \(shellQuote(gate)) ]; do /bin/sleep 0.05; done
        ;;
      esac
      exec \(shellQuote(tmux)) "$@"

      """)
    try sbd.startSbd()
    try sbd.makeBoxFolder()
    try sbd.connectHost()
    try sbd.waitFor("the box's sb and its socket") {
      FileManager.default.isExecutableFile(atPath: "\(sbd.boxSB)/bin/sb")
        && FileManager.default.fileExists(atPath: sbd.boxSocket)
    }
    let id = "0123456789abcdef0123456789abcdef"
    let command = ["new", "~/sb-box-repo", "--json"]
    sbd.hold("claude-start-gate")
    defer { try? sbd.release("claude-start-gate") }

    let lost = try HeldLine(
      Instance.requestLine(
        "cli",
        [
          "argv": .array(command.map(JSON.string)), "cwd": .string(real(sbd.boxHome)), "requestId": .string(id),
        ]),
      to: sbd.boxSocket)
    try sbd.waitFor("the start of the Claude pane on the box", timeout: 30) {
      FileManager.default.fileExists(atPath: reached)
    }
    // The held tmux blocks sbd's state queue, so a request to sbd here would wait until the start times out.
    lost.close()
    // The close ends the read, so an answer here is one that the client read before the close.
    let answer = lost.wait(5)
    try sbd.release("claude-start-gate")
    let made = try sbd.client.sessions().map(\.id)
    let again = try sbd.boxSb(command + ["--request-id", id])

    #expect(answer == nil, "sbd answered the first new before its connection closed: \(answer?.text ?? "")")
    #expect(made.count == 1, "\(made)")
    #expect(again.status == 0, "\(text(again))")
    #expect(JSON.parse(again.stdout)?["id"]?.string == made.first, "\(again.stdout)")
    #expect(try sbd.client.sessions().map(\.id) == made)
  }

  /// ssh's mux answers a forward that the master already holds and binds nothing. Setup on a connection where it
  /// already ran removes the socket file, so it cancels the forward first, and the box's `sb` still reaches sbd.
  @Test func setupAgainOnTheSameConnectionKeepsTheSocketForward() throws {
    let sbd = try Instance.healthyBox()
    _ = try sbd.stoppedSession()
    let masters = sbd.sshStubMasters().count

    let setup = try sbd.run(["host", "setup", Instance.hogliHostName, "--json"], timeout: 120)
    let listed = try sbd.boxSb(["ls"])

    #expect(setup.status == 0, "\(text(setup))")
    #expect(sbd.sshStubMasters().count == masters)
    #expect(listed.status == 0, "\(text(listed))")
  }

  /// The box's `sb` runs `sb wait` with no session. sbd takes the session from `SB_SESSION_ID`. The poller resolves
  /// the wait. Its message reaches the box's claude.
  @Test func aCIWaitSetFromTheBoxResumesTheSessionOnceTheChecksPass() throws {
    let github = try FakeGitHub()
    let (sbd, s, _) = try finishedOnBox(github, state: "OPEN")
    github.checks(122953, "PENDING")

    let wait = try sbd.boxSb(["wait", "--kind", "ci", "--note", "then merge"], env: inside(s.id))
    #expect(wait.status == 0, "\(text(wait))")
    #expect(try sbd.get(s.id).waits.count == 1)
    #expect(try sbd.poll()["resolved"]?.int == 0)
    github.checks(122953, "SUCCESS")
    #expect(try sbd.poll()["resolved"]?.int == 0)
    #expect(try sbd.poll()["resolved"]?.int == 1)

    let message = "CI on the session's PR: the checks passed. Your note: then merge."
    try sbd.waitFor(s.id, "the resumed turn on the box", timeout: 30) {
      $0.lastReply == "Done: Switchboard: \(message)"
    }
    #expect(try sbd.get(s.id).waits.isEmpty)
    #expect(try sbd.macCalls(for: s).isEmpty)
  }

  @Test func aBoxsSbListsOnlyItsOwnSessionThroughTheCliRequest() throws {
    let sbd = try Instance.remoteBoxes()
    let a = try sbd.readyBoxSession("tester/feat-a")
    _ = try sbd.readyBoxSession("tester/feat-b")

    let ls = try sbd.perSessionSb("devbox-tester-feat-a", ["ls", "--json"], env: ["SB_SESSION_ID": a])

    #expect(ls.status == 0, "\(text(ls))")
    #expect((JSON.parse(ls.stdout)?.array ?? []).compactMap { $0["id"]?.string } == [a], "\(ls.stdout)")
  }

  /// A child of a session on a box would get a billed box of its own, which its parent's box can't see. Every way a
  /// program on the box can ask for a session is refused.
  @Test func aBoxSocketCantStartASession() throws {
    let sbd = try Instance.remoteBoxes()
    let a = try sbd.readyBoxSession()
    let socket = sbd.boxSocket(session: a)
    let claude = ["SB_SESSION_ID": a, "CLAUDECODE": "1"]
    let runs = sbd.hogliLog().count

    let cliNew = try sbd.perSessionSb(
      Instance.boxWorkspace, ["new", "~/posthog", "--branch", "tester/kid", "--json"], env: claude)
    let cliSpawn = try sbd.perSessionSb(
      Instance.boxWorkspace,
      ["spawn", "--repo", "PostHog/posthog", "--branch", "tester/kid", "--prompt", "p", "--json"],
      env: claude)
    let rawNew = try sbd.sendLine(
      Instance.requestLine("new", ["path": "~/posthog", "branch": "tester/kid"]), to: socket)
    let rawSpawn = try sbd.sendLine(
      Instance.requestLine("spawn", ["repository": "PostHog/posthog", "branch": "tester/kid", "prompt": "p"]),
      to: socket)

    for r in [cliNew, cliSpawn] {
      #expect(r.status == 1, "\(text(r))")
      #expect(r.stderr.contains(boxSocketRefusal), "\(r.stderr)")
    }
    for answer in [rawNew, rawSpawn] {
      #expect(answer?["ok"] == false, "\(answer?.text ?? "no answer")")
      #expect(answer?["error"]?.string?.contains(boxSocketRefusal) == true, "\(answer?.text ?? "no answer")")
    }
    #expect(try sbd.client.sessions().map(\.id) == [a])
    #expect(sbd.hogliLog().count == runs)
  }
}
