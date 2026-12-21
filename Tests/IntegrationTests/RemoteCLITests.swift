import Foundation
import SwitchboardCore
import Testing

private let refusal = "ssh: connect to host mini.local port 22: Connection refused"

/// `sb` on a remote host, end to end over the ssh stub: the box's `~/.sb/bin/sb` runs the shim's `cli`, the
/// forward carries the request to the host's socket, and sbd runs this Mac's `sb` in its sandbox as a client of
/// that socket. `BoxShimTests`, `HostCLITests`, and `CLISandboxTests` cover each part's shapes.
@Suite(.blocking(timeLimit: .seconds(180))) struct RemoteCLITests {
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
}
