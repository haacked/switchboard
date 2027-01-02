import Foundation
import SwitchboardCore
import Testing

/// A session on a remote host that asks to start a session on this Mac, end to end over the ssh stub. The box's `sb`
/// runs below the session's pane, and the test's own client answers the card in the app's place.
@Suite(.blocking(timeLimit: .seconds(300))) struct LocalStartRemoteTests {
  private static let childName = "zq-mac-child"
  private static let notOnHost = "that session is not on mini"

  /// A sbd with a checkout of acme/widgets on this Mac, and a session on mini.
  private struct Bench {
    let sbd: Instance
    let caller: String
    let checkout: String

    init() throws {
      sbd = try Instance.remote(config: Instance.shortHostWait, accounts: ["zq-account"], startingSbd: false)
      checkout = try Repos.create("\(sbd.home.path)/zq-checkout", origin: "https://github.com/acme/widgets.git")
      // A clone has these refs, which name the default base.
      try Repos.git(checkout, "update-ref", "refs/remotes/origin/main", "HEAD")
      try Repos.git(checkout, "symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/main")
      try sbd.set("repos", to: ["acme/widgets": .string(checkout)])
      // The account that `sb account use` chose. The allow refuses an account with no login.
      try "\(sbd.home.path)/zq-account\n".write(toFile: sbd.home.activeAccount, atomically: true, encoding: .utf8)
      try sbd.startSbd()
      let caller = try sbd.startOnHost(prompt: "hello").id
      try sbd.waitFor(caller, "the caller's reply", timeout: 30) { $0.lastReply == "Done: hello" }
      self.caller = caller
    }

    /// Runs the box's `sb` below the caller's pane, as its claude does.
    func sb(_ args: String...) throws -> CommandResult {
      try sbd.boxSbInPane(caller, args, env: inside(caller))
    }

    /// The card that the command opened. sbd logs the reason of a refusal that the box doesn't get.
    func card(_ r: CommandResult, sourceLocation: SourceLocation = #_sourceLocation) throws -> Int64 {
      let status = JSON.parse(r.stdout)
      let id = try #require(
        status?["pending"]?.int, "\(text(r))\nsbd's log: \(log.suffix(2000))", sourceLocation: sourceLocation)
      #expect(status == ["pending": .number(Double(id)), "decision": "pending"], sourceLocation: sourceLocation)
      return Int64(id)
    }

    /// Answers the card as the app does.
    func answer(_ card: Int64, _ behavior: String) throws -> JSON {
      try sbd.client.call(
        "answer",
        ["session": .string(caller), "card": .number(Double(card)), "behavior": .string(behavior)], timeout: 120)
    }

    func decision(_ card: Int64) throws -> JSON? {
      JSON.parse(try sb("spawn", "--pending", "\(card)", "--timeout", "0", "--json").stdout)?["decision"]
    }

    var log: String { (try? String(contentsOfFile: sbd.home.log, encoding: .utf8)) ?? "" }

    /// What a start would change on this Mac.
    func untouched() throws -> [String] {
      [
        try Repos.git(checkout, "for-each-ref"), try Repos.git(checkout, "worktree", "list", "--porcelain"),
        try sbd.client.sessions().map(\.id).sorted().joined(separator: " "),
      ]
    }
  }

  @Test func anAllowedStartRunsOnThisMacAndTheBoxCannotReachIt() throws {
    let bench = try Bench()
    let sbd = bench.sbd
    let before = try bench.untouched()

    let asked = try bench.sb(
      "spawn", "--repo", "acme/widgets", "--branch", "robin/kid", "--prompt", "Say hi.", "--name", Self.childName,
      "--host", "local", "--json")
    let card = try bench.card(asked)
    #expect(try sbd.get(bench.caller).cards.map(\.id) == [card])
    #expect(try bench.untouched() == before)
    #expect(try bench.decision(card) == "pending")
    let read = try bench.sb("get", bench.caller, "--json")
    #expect(read.status == 0, "\(text(read))")
    #expect(!read.stdout.contains("zq-checkout") && !read.stdout.contains("zq-account"), "\(read.stdout)")
    let printed = try sbd.sb("cards")
    #expect(printed.contains("Branch: robin/kid") && printed.contains("| Say hi."), "\(printed)")

    #expect(try bench.answer(card, "allow")["decision"] == "approved")

    let added = try sbd.client.sessions().filter { $0.id != bench.caller }
    let child = try #require(added.first)
    #expect(added.count == 1)
    #expect(child.name == Self.childName)
    #expect(child.host == nil)
    #expect(child.branch == "robin/kid")
    #expect(child.repo.map(real) == real(bench.checkout))
    let saved = try sbd.summaryJSON(child.id)
    #expect(saved["parent"]?.string == nil, "\(saved.text)")
    #expect(saved["group"]?.string == nil, "\(saved.text)")
    try sbd.waitFor(child.id, "the new session's reply", timeout: 30) { $0.lastReply == "Done: Say hi." }
    #expect(try bench.decision(card) == "approved")

    // The box chose the name, so it can try that as well as an id.
    for ref in [child.id, Self.childName] {
      let refused = [
        ["get", ref], ["send", ref, "from-the-box"], ["reply", ref], ["screen", ref], ["events", "--session", ref],
        ["wait", ref, "--note", "from-the-box"], ["wait", bench.caller, "--kind", "session", "--target", ref],
        ["resume", ref, "--message", "from-the-box"], ["rename", ref, "from-the-box"], ["stop", ref],
      ]
      for command in refused {
        let r = try sbd.boxSbInPane(bench.caller, command, env: inside(bench.caller))
        #expect(r.status == 1, "sb \(command): \(text(r))")
        #expect(r.stderr.contains(Self.notOnHost), "sb \(command): \(text(r))")
      }
    }
    // The commands work on a session that the box may read.
    for command in [["get"], ["reply"], ["screen"], ["events", "--session"]] {
      let r = try sbd.boxSbInPane(bench.caller, command + [bench.caller], env: inside(bench.caller))
      #expect(r.status == 0, "sb \(command): \(text(r))")
    }
    let listed = try bench.sb("ls", "--json")
    #expect(
      (JSON.parse(listed.stdout)?.array ?? []).compactMap { $0["id"]?.string } == [bench.caller], "\(text(listed))")
    let events = try bench.sb("events", "--all", "--full", "--json")
    #expect(events.status == 0, "\(text(events))")
    #expect(events.stdout.contains("local_start_decided"), "\(events.stdout)")
    for secret in [child.id, "zq-checkout", "zq-account", child.cwd] {
      #expect(!events.stdout.contains(secret), "the box reads \(secret)")
    }

    let after = try sbd.get(child.id)
    #expect(after.live)
    #expect(after.name == Self.childName)
    #expect(after.waits.isEmpty)
    #expect(after.lastReply == "Done: Say hi.")
    #expect(!(try sbd.events(child.id, kind: "sent")).contains { $0.data["text"]?.string == "from-the-box" })
  }

  @Test func aDenyReachesTheBoxAndStartsNothing() throws {
    let bench = try Bench()
    let before = try bench.untouched()

    let asked = try bench.sb(
      "new", "acme/widgets", "--branch", "robin/kid", "--prompt", "Say hi.", "--host", "local", "--json")
    let card = try bench.card(asked)
    #expect(try bench.answer(card, "deny")["decision"] == "denied")

    let read = try bench.sb("spawn", "--pending", "\(card)", "--timeout", "0")
    #expect(read.status == 0, "\(text(read))")
    #expect(read.stdout.contains("denied"), "\(text(read))")
    #expect(try bench.decision(card) == "denied")
    let again = try bench.sb(
      "spawn", "--repo", "acme/widgets", "--branch", "robin/other", "--prompt", "Say hi.", "--host", "local")
    #expect(again.status == 1, "\(text(again))")
    #expect(again.stderr.contains("in the last 10 minutes"), "\(text(again))")
    #expect(try bench.sbd.get(bench.caller).cards.isEmpty)
    #expect(try bench.untouched() == before)
  }

  /// Each command is refused for its own reason, and none opens a card.
  @Test func aRefusedAskOpensNoCard() throws {
    let bench = try Bench()
    let before = try bench.untouched()
    let rest = ["--branch", "robin/kid", "--prompt", "Say hi.", "--host", "local"]
    let spawn = ["spawn", "--repo", "acme/widgets"] + rest
    let refusals: [(command: [String], reason: String)] = [
      (["new", "~/sb-box-repo"] + rest, "owner/name"),
      (["new", "./sb-box-repo"] + rest, "owner/name"),
      (["new", "widgets"] + rest, "owner/name"),
      (["spawn", "--repo", "~/sb-box-repo"] + rest, "owner/name"),
      (["new", "acme/widgets", "--prompt", "p", "--host", "local"], "branch"),
      (["new", "acme/widgets", "--branch", "robin/kid", "--host", "local"], "prompt"),
      (spawn + ["--account", "zq-account"], "doesn't take account"),
      (spawn + ["--wait", "done"], "doesn't take wait"),
      (["spawn", "--pending", "1", "--timeout", "541"], "540"),
      (["spawn", "--pending", "999999", "--timeout", "0"], "no request 999999 of yours"),
    ]

    for (command, reason) in refusals {
      let r = try bench.sbd.boxSbInPane(bench.caller, command, env: inside(bench.caller))
      #expect(r.status == 1, "sb \(command): \(text(r))")
      #expect(r.stderr.contains(reason), "sb \(command): \(text(r))")
      #expect(!r.stderr.contains(bench.sbd.home.path), "sb \(command): \(text(r))")
    }
    // Any program on the box can name the session in its environment.
    let outside = try bench.sbd.boxSb(spawn, env: inside(bench.caller))
    #expect(outside.status == 1, "\(text(outside))")
    #expect(outside.stderr.contains("can't tell which session on mini"), "\(text(outside))")

    #expect(try bench.sbd.get(bench.caller).cards.isEmpty)
    #expect(try bench.untouched() == before)
  }
}
