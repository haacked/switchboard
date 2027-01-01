import Foundation
import SwitchboardCore
import Testing

private let onDevbox = Instance.onDevbox
private let recordGate = "hold-items-record"
private let ana = GuardedTickets.ana
private let bo = GuardedTickets.claim("C-BO", user: "Bo")
private let minute: Int64 = 60_000

/// A link with `link.guarded`: the server refuses a call that names a claim which no longer holds the item. Each test
/// runs several items on one sbd, because each start of an sbd is slow.
@Suite(.blocking(timeLimit: .seconds(300))) struct ExtensionGuardedLinkTests {
  private static let rows = (1...24).map { ExtensionBench.row("T-\($0)", "Ticket \($0)") }

  /// A bench with the approved guarded manifest.
  private func bench(github: Bool = false, _ changes: [String: JSON] = [:]) throws -> (ExtensionBench, GuardedTickets) {
    let b = try ExtensionBench(rows: Self.rows, github: github ? try FakeGitHub() : nil)
    let tickets = GuardedTickets()
    tickets.serve(on: b.fake)
    try b.add(GuardedTickets.manifest().merging(changes) { $1 })
    return (b, tickets)
  }

  /// sbd's record of the link with the item.
  private func record(_ b: ExtensionBench, _ id: String) throws -> JSON? {
    try b.records().first { $0["itemId"] == .string(id) }
  }

  /// Runs `body`, which makes a link's call fail, and waits until sbd has recorded a new failure.
  private func waitForFailure(_ b: ExtensionBench, _ body: () throws -> Void) throws {
    let before = b.failures
    try body()
    try b.sbd.waitFor("a failure", timeout: 30) { b.failures > before }
  }

  /// Expects that the item has no record any more, and that the only ends that sbd sent named these claims.
  private func expectEnded(
    _ b: ExtensionBench, _ tickets: GuardedTickets, _ id: String, with claims: [String],
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    #expect(try record(b, id) == nil, "\(id)", sourceLocation: sourceLocation)
    #expect(tickets.ends(id) == claims, "\(id)", sourceLocation: sourceLocation)
  }

  // MARK: The start

  @Test func theClaimInTheAnswerOfAStartSaysWhoHoldsTheItem() throws {
    let (b, tickets) = try bench()

    let s = try b.started("T-1")
    let made = try #require(try record(b, "T-1"))
    #expect(made["guarded"] == true)
    #expect(made["token"] == "C-1")
    #expect(made["session"] == .string(s.id))
    #expect(try b.sourceLinks()?["waiting"] == 0)

    tickets.setClaim("T-2", ana)
    #expect(
      try b.start("T-2").heldBy == WorkItemHolder(name: "Ana", since: GuardedTickets.since, claimId: "C-ANA"))
    #expect(tickets.calls("take_ticket", "T-2").isEmpty)

    let resumed = [
      GuardedTickets.claim("C-HAND", user: "Robin"), GuardedTickets.claim("C-DESK", agent: "Acme Desk"),
      GuardedTickets.claim("C-CASE", agent: "switchboard"),
      GuardedTickets.claim("C-TASK", agent: "Switchboard", kind: "task"),
    ]
    for (i, claim) in resumed.enumerated() {
      let id = "T-\(i + 3)"
      tickets.next(id, .resumes(claim))

      let answer = try b.start(id)

      #expect(answer.started == nil, "\(claim.text)")
      #expect(answer.heldBy?.isYou == true, "\(claim.text)")
      #expect(answer.heldBy?.claimId == claim["id"]?.string, "\(claim.text)")
      #expect(try record(b, id) == nil, "\(claim.text)")
      #expect(tickets.claim(id) == claim, "\(claim.text)")
    }
    try b.passWaits()
    #expect(!tickets.log.contains { $0.hasPrefix("drop_ticket") }, "\(tickets.log)")
    #expect(try ls(b.sbd).map(\.id) == [s.id])
  }

  /// A tool error doesn't prove that the tool didn't run, so sbd reads the item.
  @Test func afterAToolErrorOfAStartTheItemSaysWhoHoldsIt() throws {
    let (b, tickets) = try bench()

    tickets.next("T-1", .loses(ana))
    #expect(
      try b.start("T-1").heldBy == WorkItemHolder(name: "Ana", since: GuardedTickets.since, claimId: "C-ANA"))
    #expect(try record(b, "T-1") == nil)

    tickets.next("T-2", .fails("the tracker is busy", lands: true))
    let landed = b.startFailure("T-2")
    #expect(landed.contains("the tracker is busy"), "\(landed)")
    try b.sbd.advance(until: "the end of T-2") { try record(b, "T-2") == nil }
    try expectEnded(b, tickets, "T-2", with: ["C-1"])
    #expect(tickets.claim("T-2") == nil)

    // The claim can still land, so the record stays, and a second start would claim the item twice.
    tickets.next("T-3", .fails("the tracker is busy", lands: false))
    try waitForFailure(b) {
      let free = b.startFailure("T-3")
      #expect(free.contains("the tracker is busy"), "\(free)")
    }
    #expect(try record(b, "T-3")?["state"] == "starting")
    let second = b.startFailure("T-3")
    #expect(second.contains("sbd still"), "\(second)")
    #expect(tickets.calls("take_ticket", "T-3").count == 1)
    tickets.setClaim("T-3", GuardedTickets.sbds("C-LATE"))
    try b.sbd.advance(until: "the end of T-3") { try record(b, "T-3") == nil }
    try expectEnded(b, tickets, "T-3", with: ["C-LATE"])

    // The first read is the one before the claim.
    b.fake.answerNext(tool: "read_ticket", [nil, .http(status: 503, body: "busy")])
    tickets.next("T-4", .fails("the tracker is busy", lands: true))
    #expect(b.startFailure("T-4") != "no error")
    try b.sbd.advance(until: "the end of T-4") { try record(b, "T-4") == nil }
    try expectEnded(b, tickets, "T-4", with: ["C-2"])

    #expect(try ls(b.sbd).isEmpty)
    #expect(tickets.ends("T-1").isEmpty)
    #expect(tickets.claim("T-1") == ana)
  }

  /// The server refused the key or its scopes before it ran the tool, so no claim can land later.
  @Test func aStartThatTheServerNeverRanDropsItsRecordAtOnce() throws {
    let (b, tickets) = try bench()
    tickets.next("T-1", .fails("The connection is missing the required scope(s): tickets:write.", lands: false))
    for id in ["T-2", "T-3"] { tickets.next(id, .nothing) }

    let scope = b.startFailure("T-1")
    b.fake.answerNext(tool: "take_ticket", [.http(status: 401, body: "no key")])
    let unauthorized = b.startFailure("T-2")
    b.fake.answerNext(tool: "take_ticket", [.http(status: 403, body: "no access")])
    let forbidden = b.startFailure("T-3")

    #expect(scope.contains("missing the required scope"), "\(scope)")
    for error in [unauthorized, forbidden] { #expect(error != "no error") }
    #expect(try b.records().isEmpty)
    #expect(try b.sourceLinks()?["waiting"] == 0)
    for id in ["T-1", "T-2", "T-3"] { _ = try b.started(id) }
    #expect(!tickets.log.contains { $0.hasPrefix("drop_ticket") }, "\(tickets.log)")
  }

  /// What happens around the claim that the server answers with 401.
  enum Renewal: String, CaseIterable, Sendable {
    /// The sign-in server gives a new token, refuses the refresh token, or fails.
    case renewed, refused, outage
    /// The handshake of the claim's connection got a 401 first, so the claim sends a token that sbd just renewed.
    case afterAHandshakeRenewal
    /// sbd can't delete the record of the start.
    case recordStays
  }

  /// A renewal of the sign-in is a call over the network. A stop of sbd during it would leave the record of a claim that
  /// the server refused, so sbd drops the record first, and renews nothing while it can't. The credential then hears of
  /// the token that the claim sent, and the start answers what the renewal did. The server here takes the token for
  /// every read and refuses it only for the claim, so no read would renew the sign-in.
  @Test(arguments: Renewal.allCases)
  func aClaimThatA401RefusesDropsItsRecordBeforeTheSignInIsRenewed(_ renewal: Renewal) throws {
    let b = try ExtensionBench(rows: Self.rows, signIn: true)
    let tickets = GuardedTickets()
    tickets.serve(on: b.fake)
    try b.add(GuardedTickets.manifest().merging(b.withSignIn()) { $1 })
    try b.signIn()
    defer { b.oauth.releaseTokens() }

    tickets.next("T-1", .nothing)
    b.fake.answerNext(tool: "take_ticket", [FakeMCP.badToken])
    switch renewal {
    case .renewed: break
    case .refused: b.oauth.tokenAnswer = .echo(status: 400)
    case .outage: b.oauth.tokenAnswer = .http(status: 503, body: "busy")
    case .afterAHandshakeRenewal:
      tickets.duringNext("read_ticket", "T-1") { [oauth = b.oauth] in oauth.revokeAccess() }
    case .recordStays: try b.sbd.block("DELETE", on: "item_links")
    }
    let holds = [Renewal.renewed, .refused, .outage].contains(renewal)
    if holds { b.oauth.holdTokens() }
    let start = try b.backgroundStart("T-1")
    if holds {
      try b.sbd.waitFor("the renewal", timeout: 30) { b.oauth.refreshes.count == 1 }
      #expect(try b.records().isEmpty, "sbd renewed the sign-in while it still had the record")
      b.oauth.releaseTokens()
    }
    let refused = try start.finish(within: 60)

    #expect(refused.status != 0, "\(text(refused))")
    #expect(try b.records().isEmpty == (renewal != .recordStays))
    #expect(b.oauth.refreshes.count == (renewal == .recordStays ? 0 : 1))
    #expect(try b.progress()?.signedIn == [Renewal.renewed, .outage, .recordStays].contains(renewal))
    let said =
      switch renewal {
      case .renewed: "sbd renewed the sign-in, so try again"
      case .refused, .afterAHandshakeRenewal: "sb ext signin"
      case .outage: "sbd couldn't renew the sign-in"
      case .recordStays: "store is read-only"
      }
    #expect(refused.stderr.contains(said), "\(text(refused))")
    #expect(!tickets.log.contains { $0.hasPrefix("drop_ticket") }, "\(tickets.log)")
    guard renewal == .renewed else { return }

    _ = try b.started("T-1")
    #expect(b.oauth.refreshes.count == 1)
    // The token ended before the start. The read before the claim renews it, and the claim goes on.
    b.oauth.revokeAccess()
    _ = try b.started("T-2")
    #expect(b.oauth.refreshes.count == 2)
    #expect(try record(b, "T-2")?["state"] == "held")
    #expect(!tickets.log.contains { $0.hasPrefix("drop_ticket") }, "\(tickets.log)")
  }

  /// The texts in `refusals` also count in a JSON-RPC error, which FakeMCP answers for a tool that it doesn't have.
  @Test func aStartThatAJSONRPCErrorRefusesDropsItsRecordAtOnce() throws {
    let start: JSON = [["tool": "missing_tool", "args": ["key": "{item.id}"]]]
    let (b, tickets) = try bench(GuardedTickets.manifest(["start": start, "refusals": ["unknown tool"]]))

    let error = b.startFailure("T-1")

    #expect(error.contains("unknown tool missing_tool"), "\(error)")
    #expect(try b.records().isEmpty)
    #expect(tickets.ends("T-1").isEmpty)
  }

  /// The tool ran, and sbd got no answer that says so.
  @Test func aStartWithoutAnAnswerIsEndedOnceAReadShowsItsClaim() throws {
    let (b, tickets) = try bench()
    let answers: [FakeMCP.Answer] = [.drop, .http(status: 503, body: "busy"), .http(status: 200, body: "<html>")]
    for (i, answer) in answers.enumerated() {
      let id = "T-\(i + 1)"
      b.fake.answerNext(tool: "take_ticket", [answer])

      #expect(b.startFailure(id) != "no error", "\(answer)")

      try b.sbd.advance(until: "the end of \(id)") { try record(b, id) == nil }
      try expectEnded(b, tickets, id, with: ["C-\(i + 1)"])
      #expect(tickets.claim(id) == nil, "\(answer)")
      #expect(tickets.calls("take_ticket", id).count == 1, "\(answer)")
    }
    #expect(try ls(b.sbd).isEmpty)
  }

  @Test func aTakeoverStartsAGuardedLink() throws {
    let (b, tickets) = try bench()
    for id in ["T-1", "T-2"] { tickets.setClaim(id, ana) }
    let seen: [String: JSON] = [
      "takeover": ["name": "Ana", "since": .string(GuardedTickets.since), "claimId": "C-ANA"]
    ]

    let s = try b.started("T-1", seen)
    // Bo claims the item between sbd's read and its takeover.
    tickets.next("T-2", .loses(bo))
    let lost = try b.start("T-2", seen)

    #expect(tickets.calls("take_over_ticket", "T-1") == ["take_over_ticket T-1 C-ANA"])
    #expect(try record(b, "T-1")?["guarded"] == true)
    #expect(try record(b, "T-1")?["token"] == "C-1")
    #expect(lost.heldBy?.name == "Bo")
    #expect(lost.heldBy?.claimId == "C-BO")
    #expect(try record(b, "T-2") == nil)
    try b.sbd.sb("rm", s.id)
    try expectEnded(b, tickets, "T-1", with: ["C-1"])
    #expect(tickets.claim("T-2") == bo)
  }

  /// A file where the worktree's parent folder goes makes git fail after every check before the claim.
  @Test func aStartThatFailsAfterTheClaimEndsIt() throws {
    let (b, tickets) = try bench()
    let blocker = "\(b.sbd.home.path)/worktrees/ledger/robin"
    try write("", to: blocker)

    #expect(b.startFailure("T-1") != "no error")
    try expectEnded(b, tickets, "T-1", with: ["C-1"])

    tickets.refuse("drop_ticket", "the tracker is read-only")
    let waits = b.startFailure("T-2")
    #expect(waits.contains("tries again later"), "\(waits)")
    #expect(try record(b, "T-2")?["state"] == "ending")
    tickets.refuse("drop_ticket", nil)
    try b.sbd.advance(until: "the end of T-2") { try record(b, "T-2") == nil }
    #expect(tickets.claim("T-2") == nil)
    try FileManager.default.removeItem(atPath: blocker)

    b.sbd.hold(recordGate)
    let start = try b.backgroundStart("T-3")
    try b.sbd.waitFor("the session", timeout: 30) { try ls(b.sbd).count == 1 }
    try b.sbd.sb("rm", try #require(try ls(b.sbd).first).id)
    try b.sbd.release(recordGate)
    let r = try start.finish(within: 60)
    #expect(r.status != 0 && r.stderr.contains("was removed before its start finished"), "\(text(r))")
    try expectEnded(b, tickets, "T-3", with: ["C-3"])
  }

  /// The first call claimed the item, so a failure of the second one ends that claim by its id.
  @Test func aSecondStartCallThatFailsEndsTheClaimOfTheFirst() throws {
    let (b, tickets) = try bench([
      "link": try #require(
        GuardedTickets.manifest([
          "start": [
            ["tool": "take_ticket", "args": ["key": "{item.id}"]],
            ["tool": "note_ticket", "args": ["key": "{item.id}"]],
          ]
        ])["link"])
    ])
    b.fake.addRefusing("note_ticket") { _ in throw TestError(description: "missing the required scope") }

    let refused = b.startFailure("T-1")
    b.fake.answerNext(tool: "note_ticket", [.drop])
    let lost = b.startFailure("T-2")
    b.fake.answerNext(tool: "note_ticket", [.http(status: 403, body: "no access")])
    let forbidden = b.startFailure("T-3")

    for (i, error) in [refused, lost, forbidden].enumerated() {
      let id = "T-\(i + 1)"
      #expect(error.contains("sbd released the \(ExtensionBench.id) claim"), "\(error)")
      try expectEnded(b, tickets, id, with: ["C-\(i + 1)"])
      #expect(tickets.claim(id) == nil)
    }
    #expect(try ls(b.sbd).isEmpty)
  }

  /// sbd words the error of a tool that gives no text, so a text of `link.refusals` in those words proves nothing.
  @Test func aRefusalTextCountsOnlyInTheServersOwnWords() throws {
    let (b, tickets) = try bench([
      "link": try #require(GuardedTickets.manifest(["refusals": ["failed"]])["link"])
    ])
    tickets.next("T-1", .fails("", lands: true))

    let silent = b.startFailure("T-1")

    #expect(silent.contains("take_ticket failed"), "\(silent)")
    try b.sbd.advance(until: "the end of T-1") { try record(b, "T-1") == nil }
    try expectEnded(b, tickets, "T-1", with: ["C-1"])
    #expect(tickets.claim("T-1") == nil)
  }

  /// A start whose server answers as if it ran the tool, and without an id that the later calls can name.
  @Test func anAnswerThatDoesNotNameTheClaimKeepsTheRecord() throws {
    let (b, tickets) = try bench()
    tickets.next("T-1", .nothing)

    let silent = b.startFailure("T-1")

    #expect(silent.contains("shows no claim of sbd's"), "\(silent)")
    #expect(try record(b, "T-1")?["state"] == "starting")
    tickets.setClaim("T-1", GuardedTickets.sbds("C-LATE"))
    try b.sbd.advance(until: "the end of T-1") { try record(b, "T-1") == nil }
    try expectEnded(b, tickets, "T-1", with: ["C-LATE"])

    // `startToken` names another place than `holder.claim`.
    try b.add(GuardedTickets.manifest(["startToken": "$.key"]))
    let other = b.startFailure("T-2")
    #expect(other.contains("link.startToken"), "\(other)")
    try b.sbd.advance(until: "the end of T-2") { try record(b, "T-2") == nil }
    try expectEnded(b, tickets, "T-2", with: ["C-1"])
    #expect(try ls(b.sbd).isEmpty)
  }

  /// The claim of a teammate's Switchboard meets `ours` too. A takeover that failed can still land, and until then the
  /// teammate holds the item.
  @Test func aFailedTakeoverNeverEndsTheClaimThatItReplaces() throws {
    let (b, tickets) = try bench()
    let mate = GuardedTickets.sbds("C-MATE", person: "ana-1")
    for id in ["T-1", "T-2", "T-3"] { tickets.setClaim(id, mate) }
    let seen: [String: JSON] = [
      "takeover": ["name": "Someone", "since": .string(GuardedTickets.since), "claimId": "C-MATE"]
    ]

    for id in ["T-1", "T-2"] {
      tickets.next(id, .fails("the tracker is busy", lands: false))
      try waitForFailure(b) {
        let failed = b.startFailure(id, seen)
        #expect(failed.contains("the tracker is busy"), "\(failed)")
      }
      #expect(try record(b, id)?["state"] == "starting")
    }
    tickets.next("T-3", .resumes(mate))
    let same = b.startFailure("T-3", seen)
    #expect(same.contains("still names the claim"), "\(same)")

    tickets.setClaim("T-1", GuardedTickets.sbds("C-NEW"))
    try b.sbd.advance(until: "the end of T-1") { try record(b, "T-1") == nil }
    try expectEnded(b, tickets, "T-1", with: ["C-NEW"])
    #expect(try record(b, "T-2") != nil)
    try b.passWaits()
    try b.sbd.waitFor("the other records to go", timeout: 30) { try b.records().isEmpty }
    for id in ["T-2", "T-3"] {
      try expectEnded(b, tickets, id, with: [])
      #expect(tickets.claim(id) == mate)
    }
    #expect(try ls(b.sbd).isEmpty)
  }

  /// The claim of a teammate's Switchboard can go and sbd's land, so the record waits out the 10 minutes.
  @Test func aLostStartNeverEndsTheClaimOfATeammatesSwitchboard() throws {
    let (b, tickets) = try bench()
    let mate = GuardedTickets.sbds("C-MATE", person: "ana-1")
    for id in ["T-1", "T-2"] {
      tickets.next(id, .fails("the tracker is busy", lands: false))
      try waitForFailure(b) { #expect(b.startFailure(id) != "no error") }
      tickets.setClaim(id, mate)
    }

    try waitForFailure(b) { try b.sbd.advanceClock(31_000) }
    #expect(try record(b, "T-1")?["state"] == "starting")
    tickets.setClaim("T-2", GuardedTickets.sbds("C-LATE", person: "ROBIN-1"))
    try b.sbd.advance(until: "the end of T-2") { try record(b, "T-2") == nil }
    try expectEnded(b, tickets, "T-2", with: ["C-LATE"])

    try b.passWaits()
    try b.sbd.waitFor("the record of T-1 to go", timeout: 30) { try record(b, "T-1") == nil }
    try expectEnded(b, tickets, "T-1", with: [])
    #expect(tickets.claim("T-1") == mate)
  }

  /// An update can drop `holder.you`, and sbd then can't tell a teammate's claim from its own.
  @Test func anUpdateWithoutYouMakesAStartWithoutATokenWait() throws {
    let (b, tickets) = try bench()
    let mate = GuardedTickets.sbds("C-MATE", person: "ana-1")
    tickets.next("T-1", .fails("the tracker is busy", lands: false))
    try waitForFailure(b) { #expect(b.startFailure("T-1") != "no error") }
    tickets.setClaim("T-1", mate)
    var manifest = GuardedTickets.manifest(guarded: false)
    var detail = try #require(manifest["detail"]?.object)
    var holder = try #require(detail["holder"]?.object)
    holder["you"] = nil
    detail["holder"] = .object(holder)
    manifest["detail"] = .object(detail)
    try b.add(manifest)

    try b.passWaits()

    #expect(tickets.ends("T-1").isEmpty)
    #expect(tickets.claim("T-1") == mate)
    #expect(try record(b, "T-1")?["state"] == "starting")
    try b.add(GuardedTickets.manifest())
    try b.sbd.waitFor("the record of T-1 to go", timeout: 30) { try record(b, "T-1") == nil }
    try expectEnded(b, tickets, "T-1", with: [])
  }

  /// The holder that the start answers. It records a start that throws, so the test goes on to its next item.
  private func heldBy(_ b: ExtensionBench, _ id: String) -> WorkItemHolder? {
    do {
      return try b.start(id).heldBy
    } catch {
      Issue.record("the start of \(id) failed: \(error)")
      return nil
    }
  }

  private static let conflict = "already has an active claim"

  /// The server ran no start, so a claim that looks like sbd's is another Switchboard's.
  @Test func aStartThatADefiniteRefusalStopsNeverEndsAClaim() throws {
    let listed: [String: JSON] = ["refusals": ["missing the required scope", .string(Self.conflict)]]
    let (b, tickets) = try bench()
    let mate = GuardedTickets.sbds("C-MATE", person: "ana-1")
    let otherMac = GuardedTickets.sbds("C-MAC", person: GuardedTickets.me)

    try b.add(GuardedTickets.manifest(listed, me: nil))
    tickets.next("T-1", .loses(mate))
    let untold = heldBy(b, "T-1")
    #expect(untold?.claimId == "C-MATE" && untold?.isYou == false, "\(String(describing: untold))")

    try b.add(GuardedTickets.manifest(listed))
    tickets.next("T-2", .loses(otherMac))
    let yours = heldBy(b, "T-2")
    #expect(yours?.claimId == "C-MAC" && yours?.isYou == true, "\(String(describing: yours))")

    tickets.next("T-3", .loses(otherMac))
    b.fake.answerNext(tool: "take_ticket", [.http(status: 409, body: "The ticket \(Self.conflict).")])
    #expect(heldBy(b, "T-3")?.claimId == "C-MAC", "T-3")

    // The first read is the one before the claim.
    tickets.next("T-4", .loses(otherMac))
    b.fake.answerNext(tool: "read_ticket", [nil, .http(status: 503, body: "busy")])
    let unread = b.startFailure("T-4")
    #expect(unread.contains(Self.conflict), "\(unread)")

    #expect(try b.records().isEmpty)
    try b.passWaits()
    #expect(!tickets.log.contains { $0.hasPrefix("drop_ticket") }, "\(tickets.log)")
    #expect(tickets.claim("T-1") == mate)
    for id in ["T-2", "T-3", "T-4"] { #expect(tickets.claim(id) == otherMac, "\(id)") }

    // sbd stops during the read that names the holder. Its record is gone by then, so the next sbd ends nothing.
    tickets.next("T-6", .loses(otherMac))
    b.fake.answerNext(tool: "read_ticket", [nil, .stall])
    let cutOff = try b.backgroundStart("T-6")
    try b.sbd.waitFor("the read after the refusal", timeout: 30) { tickets.calls("read_ticket", "T-6").count == 2 }
    #expect(try record(b, "T-6") == nil)
    b.sbd.killSbd()
    _ = try cutOff.finish(within: 30)
    try b.sbd.startSbd()
    try b.passWaits()
    #expect(!tickets.log.contains { $0.hasPrefix("drop_ticket") }, "\(tickets.log)")
    #expect(tickets.claim("T-6") == otherMac)

    // The user turns the extension off while the server runs the claim. The source that made the call is then no longer
    // the current one, so it reads nothing after the refusal, and no other source reads for it.
    tickets.next("T-7", .loses(otherMac))
    let (reached, done) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
    tickets.duringNext("take_ticket", "T-7") {
      reached.signal()
      _ = done.wait(timeout: .now() + 25)
    }
    let replaced = try b.backgroundStart("T-7")
    #expect(reached.wait(timeout: .now() + 30) == .success)
    _ = try b.ext(["off", ExtensionBench.id])
    done.signal()
    let refused = try replaced.finish(within: 60)
    #expect(refused.status != 0 && refused.stderr.contains(Self.conflict), "\(text(refused))")
    #expect(tickets.calls("read_ticket", "T-7").count == 1)
    #expect(try record(b, "T-7") == nil)
    _ = try b.ext(["on", ExtensionBench.id])

    // A proxy can answer 503 after the tool ran, whatever its text says.
    b.fake.answerNext(tool: "take_ticket", [.http(status: 503, body: "The ticket \(Self.conflict).")])
    #expect(b.startFailure("T-5") != "no error")
    try b.sbd.advance(until: "the end of T-5") { try record(b, "T-5") == nil }
    try expectEnded(b, tickets, "T-5", with: ["C-1"])
    #expect(try ls(b.sbd).isEmpty)
  }

  /// `you` tells the claim of a teammate's Switchboard from sbd's, also when the error isn't in `link.refusals`.
  @Test func aStartThatATeammatesSwitchboardWinsAnswersTheTeammate() throws {
    let (b, tickets) = try bench()
    let mate = GuardedTickets.sbds("C-MATE", person: "ana-1")
    for (id, race) in [("T-1", GuardedTickets.Race.loses(mate)), ("T-2", .resumes(mate)), ("T-3", .loses(mate))] {
      tickets.next(id, race)
      if id == "T-3" { b.fake.answerNext(tool: "take_ticket", [.http(status: 409, body: "conflict")]) }

      let holder = heldBy(b, id)

      #expect(holder?.claimId == "C-MATE", "\(id)")
      #expect(holder?.isYou == false, "\(id)")
      #expect(try record(b, id) == nil, "\(id)")
    }
    try b.passWaits()
    #expect(!tickets.log.contains { $0.hasPrefix("drop_ticket") }, "\(tickets.log)")
    #expect(try ls(b.sbd).isEmpty)
  }

  /// sbd saved the session before tmux failed to make its pane, so the session stays and the claim ends.
  @Test func aStartWhosePaneFailsOnThisMacEndsItsClaimAndKeepsTheSession() throws {
    let (tmux, flag) = try PaneListTests.failingTmux("new-session")
    defer { try? FileManager.default.removeItem(atPath: (flag as NSString).deletingLastPathComponent) }
    let b = try ExtensionBench(rows: Self.rows, tmux: tmux)
    let tickets = GuardedTickets()
    tickets.serve(on: b.fake)
    try b.add(GuardedTickets.manifest())
    FileManager.default.createFile(atPath: flag, contents: nil)

    let released = b.startFailure("T-1")
    tickets.refuse("drop_ticket", "the tracker is read-only")
    let waits = b.startFailure("T-2")
    try FileManager.default.removeItem(atPath: flag)

    #expect(released.contains("sbd released the \(ExtensionBench.id) claim"), "\(released)")
    try expectEnded(b, tickets, "T-1", with: ["C-1"])
    #expect(tickets.claim("T-1") == nil)
    let s = try #require(try ls(b.sbd).first { $0.item?.value.id == "T-1" })
    let again = b.startFailure("T-1")
    #expect(again.contains("already works on this item"), "\(again)")
    try b.sbd.sb("rm", s.id)
    #expect(tickets.ends("T-1") == ["C-1"])

    #expect(waits.contains("tries again later"), "\(waits)")
    #expect(try record(b, "T-2")?["state"] == "ending")
    tickets.refuse("drop_ticket", nil)
    try b.sbd.advance(until: "the end of T-2") { try record(b, "T-2") == nil }
    #expect(tickets.claim("T-2") == nil)
  }

  // MARK: The end

  /// The parts share an sbd, and each one leaves no record and no session.
  @Test func anEndNamesTheClaimAndAfterARefusalTheItemDecides() throws {
    let (b, tickets) = try bench()

    try endsAClaimByItsIdWithoutAReadOfTheItem(b, tickets)
    try keepsARefusedEndWhileNoReadSaysWhoHoldsTheItem(b, tickets)
    try readsTheItemAfterARefusedEnd(b, tickets)
    try keepsAStartWhoseAnswerNamesSbdsClaimWithoutItsId(b, tickets)
    try keepsARefusedEndWhileTheItemShowsTheClaim(b, tickets)
  }

  /// The server refuses a claim that no longer holds the item, so sbd compares nothing itself before the end.
  private func endsAClaimByItsIdWithoutAReadOfTheItem(_ b: ExtensionBench, _ tickets: GuardedTickets) throws {
    let s = try b.started("T-1")
    tickets.rename("T-1", to: "Robin")
    tickets.setUnreadable("T-1", true)
    let reads = tickets.calls("read_ticket", "T-1").count

    try b.sbd.sb("rm", s.id)

    try expectEnded(b, tickets, "T-1", with: ["C-1"])
    #expect(tickets.claim("T-1") == nil)
    #expect(tickets.calls("read_ticket", "T-1").count == reads)
  }

  /// Only a read that says who holds the item can show that the claim is gone.
  private func keepsARefusedEndWhileNoReadSaysWhoHoldsTheItem(_ b: ExtensionBench, _ tickets: GuardedTickets) throws {
    let s = try b.started("T-2")
    // The end finds no claim, and the read fails.
    tickets.setClaim("T-2", nil)
    tickets.setUnreadable("T-2", true)
    try waitForFailure(b) { try b.sbd.sb("rm", s.id) }
    #expect(try record(b, "T-2")?["state"] == "ending")

    // This answer doesn't name the item.
    b.fake.add("read_ticket") { _ in ["note": "No such page."] }
    try waitForFailure(b) { try b.sbd.advanceClock(31_000) }
    #expect(try record(b, "T-2")?["state"] == "ending")

    tickets.serve(on: b.fake)
    tickets.setUnreadable("T-2", false)
    try b.sbd.advance(until: "the record to go") { try record(b, "T-2") == nil }
    #expect(tickets.claim("T-2") == nil)
  }

  private func readsTheItemAfterARefusedEnd(_ b: ExtensionBench, _ tickets: GuardedTickets) throws {
    let sessions = try ["T-3", "T-4", "T-5", "T-6"].map { try b.started($0).id }
    tickets.setClaim("T-3", ana)
    tickets.setClaim("T-4", nil)
    tickets.setClaim("T-5", GuardedTickets.sbds("C-OTHER"))

    for (i, id) in ["T-3", "T-4", "T-5"].enumerated() {
      try b.sbd.sb("rm", sessions[i])
      try b.sbd.waitFor("the record of \(id) to go", timeout: 30) { try record(b, id) == nil }
    }
    tickets.refuse("drop_ticket", "the tracker is read-only")
    try waitForFailure(b) { try b.sbd.sb("rm", sessions[3]) }

    #expect(try record(b, "T-6")?["state"] == "ending")
    #expect(tickets.ends("T-6") == ["C-6"])
    try tick(b.sbd)
    #expect(tickets.ends("T-6") == ["C-6"], "sbd sent the end again before its wait")
    tickets.refuse("drop_ticket", nil)
    try b.sbd.advance(until: "the end of T-6") { try record(b, "T-6") == nil }
    #expect(tickets.claim("T-6") == nil)

    try b.passWaits()
    for (i, id) in ["T-3", "T-4", "T-5"].enumerated() { try expectEnded(b, tickets, id, with: ["C-\(i + 3)"]) }
    #expect(tickets.claim("T-3") == ana)
    #expect(tickets.claim("T-5") == GuardedTickets.sbds("C-OTHER"))
  }

  /// The claim may be sbd's, and sbd can only end it by its id.
  private func keepsAStartWhoseAnswerNamesSbdsClaimWithoutItsId(_ b: ExtensionBench, _ tickets: GuardedTickets) throws {
    tickets.next("T-7", .resumes(GuardedTickets.sbds(nil)))

    try waitForFailure(b) { #expect(b.startFailure("T-7") != "no error") }

    #expect(try ls(b.sbd).isEmpty)
    #expect(try record(b, "T-7")?["state"] == "starting")
    #expect(try b.sourceLinks()?["waiting"] == 1)
    tickets.setClaim("T-7", GuardedTickets.sbds("C-LATE"))
    try b.sbd.advance(until: "the end") { try record(b, "T-7") == nil }
    try expectEnded(b, tickets, "T-7", with: ["C-LATE"])
    #expect(tickets.claim("T-7") == nil)
  }

  /// The tracker moves the item on while sbd's claim still holds it, so `holder.when` says that no one holds it.
  private func keepsARefusedEndWhileTheItemShowsTheClaim(_ b: ExtensionBench, _ tickets: GuardedTickets) throws {
    try b.add(GuardedTickets.manifest(when: "TAKEN"))
    let s = try b.started("T-8")
    tickets.setPhase("T-8", "REVIEW")
    tickets.refuse("drop_ticket", "the tracker is busy")

    try waitForFailure(b) { try b.sbd.sb("rm", s.id) }

    #expect(try record(b, "T-8")?["state"] == "ending")
    tickets.refuse("drop_ticket", nil)
    try b.sbd.advance(until: "the end of T-8") { try record(b, "T-8") == nil }
    #expect(tickets.ends("T-8") == ["C-7", "C-7"])
    #expect(tickets.claim("T-8") == nil)
  }

  /// The user approves an update whose link isn't guarded and whose end doesn't name the claim. That call could end
  /// someone else's claim, and without a call the claim would stay.
  @Test func anUpdateWithoutAGuardedEndMakesTheLinkWait() throws {
    let (b, tickets) = try bench()
    let bare: JSON = [["tool": "drop_ticket", "args": ["key": "{item.id}"]]]
    let ends = ["endWithPullRequest", "endMerged", "endWithoutPullRequest"]
    let updates: [(id: String, end: JSON?)] = [("T-1", bare), ("T-2", nil)]
    for (id, end) in updates {
      let s = try b.started(id)
      var manifest = GuardedTickets.manifest(guarded: false)
      var link = try #require(manifest["link"]?.object)
      for event in ends { link[event] = end }
      manifest["link"] = .object(link)
      try b.add(manifest)
      let blocks = b.waits(of: 300)

      try b.sbd.sb("rm", s.id)
      try b.sbd.waitFor("\(id) to be blocked", timeout: 30) { b.waits(of: 300) > blocks }

      #expect(tickets.ends(id).isEmpty)
      #expect(try record(b, id)?["state"] == "ending")
      try b.add(GuardedTickets.manifest())
      try b.sbd.waitFor("the record of \(id) to go", timeout: 30) { try record(b, id) == nil }
      #expect(tickets.ends(id).count == 1)
      #expect(tickets.claim(id) == nil)
    }
  }

  /// The end with a PR names the PR, and sbd names only github.com PRs to a tracker.
  @Test func aGitLabMergeRequestDoesNotKeepTheClaim() throws {
    let end: JSON = [
      ["tool": "add_ticket_link", "args": ["key": "{item.id}", "claim": "{link.token}", "url": "{pr.url}"]],
      ["tool": "drop_ticket", "args": ["key": "{item.id}", "claim": "{link.token}"]],
    ]
    let b = try ExtensionBench(rows: Self.rows, github: try FakeGitHub())
    let tickets = GuardedTickets()
    tickets.serve(on: b.fake)
    try b.add(GuardedTickets.manifest(["endWithPullRequest": end]))
    let s = try b.started("T-1")
    try b.givePR(s, number: 45, url: "https://gitlab.com/acme/ledger/-/merge_requests/45")

    try b.sbd.sb("rm", s.id)

    try expectEnded(b, tickets, "T-1", with: ["C-1"])
    #expect(tickets.claim("T-1") == nil)
    #expect(tickets.calls("add_ticket_link", "T-1").isEmpty)
  }

  /// In a link without `guarded`, a refusal after a lost answer counts as done.
  @Test func aRefusalAfterAnEndWithoutAnAnswerDoesNotCountAsDone() throws {
    let (b, tickets) = try bench()
    let answers: [FakeMCP.Answer] = [.drop, .http(status: 503, body: "busy"), .http(status: 401, body: "no key")]
    for (i, answer) in answers.enumerated() {
      let id = "T-\(i + 1)"
      let s = try b.started(id)
      // The refused tool changes nothing, and the first try's answer doesn't say so.
      tickets.refuse("drop_ticket", "the tracker is read-only")
      b.fake.answerNext(tool: "drop_ticket", [answer])
      try waitForFailure(b) { try b.sbd.sb("rm", s.id) }
      try waitForFailure(b) { try b.sbd.advanceClock(31_000) }

      #expect(tickets.ends(id).count == 2, "\(answer)")
      #expect(try record(b, id)?["state"] == "ending", "\(answer)")
      tickets.refuse("drop_ticket", nil)
      try b.sbd.advance(until: "the end of \(id)") { try record(b, id) == nil }
      #expect(tickets.claim(id) == nil, "\(answer)")
    }

    // The first try worked, so the second one finds no claim.
    let s = try b.started("T-4")
    b.fake.answerNext(tool: "drop_ticket", [.drop])
    try waitForFailure(b) { try b.sbd.sb("rm", s.id) }
    try b.sbd.advance(until: "the record of T-4 to go") { try record(b, "T-4") == nil }
    try expectEnded(b, tickets, "T-4", with: ["C-4", "C-4"])
  }

  /// A server can refuse a call with an HTTP status in place of a tool error.
  @Test func anHTTPRefusalOfAPullRequestOrAnEndCountsAsOne() throws {
    let (b, tickets) = try bench(github: true)
    let refusedPR = try b.started("T-1")
    b.fake.answer(tool: "add_ticket_link", .http(status: 422, body: "no such PR"))
    try waitForFailure(b) { try b.givePR(refusedPR, number: 41) }
    try b.sbd.sb("rm", refusedPR.id)
    try expectEnded(b, tickets, "T-1", with: ["C-1"])
    #expect(tickets.claim("T-1") == nil)

    let lost = try b.started("T-2")
    tickets.setClaim("T-2", ana)
    b.fake.answerNext(tool: "drop_ticket", [.http(status: 409, body: GuardedTickets.noLongerActive)])
    try b.sbd.sb("rm", lost.id)
    try b.sbd.waitFor("the record of T-2 to go", timeout: 30) { try record(b, "T-2") == nil }
    #expect(tickets.claim("T-2") == ana)

    tickets.refuse("drop_ticket", "the tracker is read-only")
    for (i, status) in [403, 422, 429].enumerated() {
      let id = "T-\(i + 3)"
      let held = try b.started(id)
      b.fake.answerNext(tool: "drop_ticket", [.http(status: status, body: "not now")])
      try waitForFailure(b) { try b.sbd.sb("rm", held.id) }
      #expect(try record(b, id)?["state"] == "ending", "\(status)")
    }
    tickets.refuse("drop_ticket", nil)
    for id in ["T-3", "T-4", "T-5"] {
      try b.sbd.advance(until: "the end of \(id)") { try record(b, id) == nil }
      #expect(tickets.claim(id) == nil)
    }
  }

  @Test func aReleaseEndsAGuardedLinkAndKeepsTheSession() throws {
    let (b, tickets) = try bench()
    let first = try b.started("T-1")
    let second = try b.started("T-2")

    let answer = try b.sbd.client.call("items-release", ["session": .string(first.id)], timeout: 60)
    #expect(answer["released"] == "T-1")
    try expectEnded(b, tickets, "T-1", with: ["C-1"])
    #expect(failure(b.sbd, "items-release", ["session": .string(first.id)]).contains("holds no claim on an item"))

    tickets.refuse("drop_ticket", "the tracker is read-only")
    let refused = failure(b.sbd, "items-release", ["session": .string(second.id)])
    #expect(refused.contains("tries again later"), "\(refused)")
    #expect(try record(b, "T-2")?["state"] == "ending")
    #expect(try Set(ls(b.sbd).map(\.id)) == [first.id, second.id])

    try b.sbd.sb("rm", first.id)
    try tick(b.sbd)
    #expect(tickets.ends("T-1") == ["C-1"])
  }

  // MARK: A pull request

  @Test func aPullRequestNamesTheClaimAndNeverHoldsUpTheEnd() throws {
    let (b, tickets) = try bench(github: true)

    let attached = try b.started("T-1")
    let url = try b.givePR(attached, number: 41)
    try b.sbd.waitFor("the PR of T-1", timeout: 30) { tickets.pullRequests("T-1") == [url] }
    try tick(b.sbd)
    try b.sbd.sb("done", attached.id)
    try tick(b.sbd)
    #expect(tickets.ends("T-1").isEmpty, "a Done session keeps its claim")
    try b.sbd.sb("rm", attached.id)
    #expect(tickets.calls("add_ticket_link", "T-1") == ["add_ticket_link T-1 C-1 \(url)"])
    try expectEnded(b, tickets, "T-1", with: ["C-1"])

    // Ana took the item over, so the record goes, and no later call about it follows.
    let lost = try b.started("T-2")
    tickets.setClaim("T-2", ana)
    try b.givePR(lost, number: 42)
    try b.sbd.waitFor("the record of T-2 to go", timeout: 30) { try record(b, "T-2") == nil }
    try b.sbd.sb("rm", lost.id)
    try tick(b.sbd)
    #expect(tickets.calls("add_ticket_link", "T-2").count == 1)
    try expectEnded(b, tickets, "T-2", with: [])
    #expect(tickets.claim("T-2") == ana)

    let refused = try b.started("T-3")
    tickets.refuse("add_ticket_link", "no such PR")
    try waitForFailure(b) { try b.givePR(refused, number: 43) }
    try tick(b.sbd)
    #expect(tickets.calls("add_ticket_link", "T-3").count == 1, "sbd sent the PR again before its wait")
    #expect(try record(b, "T-3")?["state"] == "held")
    try b.sbd.sb("rm", refused.id)
    try expectEnded(b, tickets, "T-3", with: ["C-3"])
    tickets.refuse("add_ticket_link", nil)

    // The wait after a failed PR doesn't hold up the end, which sends the PR first.
    let failed = try b.started("T-4")
    b.fake.answer(tool: "add_ticket_link", .http(status: 503, body: "busy"))
    try waitForFailure(b) { try b.givePR(failed, number: 44) }
    b.fake.answer(tool: "add_ticket_link", nil)
    try b.sbd.sb("rm", failed.id)
    try expectEnded(b, tickets, "T-4", with: ["C-4"])
    #expect(
      tickets.log.suffix(2) == [
        "add_ticket_link T-4 C-4 https://github.com/acme/ledger/pull/44", "drop_ticket T-4 C-4",
      ], "\(tickets.log)")

    let gitLab = try b.started("T-5")
    try b.givePR(gitLab, number: 45, url: "https://gitlab.com/acme/ledger/-/merge_requests/45")
    try tick(b.sbd)
    try b.sbd.sb("rm", gitLab.id)
    #expect(tickets.calls("add_ticket_link", "T-5").isEmpty)
    try expectEnded(b, tickets, "T-5", with: ["C-5"])
  }

  /// sbd saves the PR with the session's deletion, so a crash right after the deletion loses neither.
  @Test func aCrashRightAfterARemovalStillSendsThePullRequestAndTheEnd() throws {
    let (b, tickets) = try bench(github: true)
    let s = try b.started("T-1")
    tickets.refuse("add_ticket_link", "the tracker is read-only")
    var url = ""
    try waitForFailure(b) { url = try b.givePR(s) }
    let gate = "hold-selfdriving-removed"
    b.sbd.hold(gate)
    let rm = try BackgroundSb(b.sbd, ["rm", s.id])
    let store = try Store(path: b.sbd.home.database)
    try b.sbd.waitFor("the deletion", timeout: 30) { try !store.sessions().contains { $0.id == s.id } }
    b.sbd.killSbd()
    _ = try rm.finish(within: 60)
    try b.sbd.release(gate)
    tickets.refuse("add_ticket_link", nil)

    try b.sbd.startSbd()

    try b.sbd.advance(until: "the record to go") { try record(b, "T-1") == nil }
    #expect(tickets.pullRequests("T-1") == [url])
    try expectEnded(b, tickets, "T-1", with: ["C-1"])
  }

  /// The deletion and the link's end are one transaction.
  @Test func aRemovalThatCanNotSaveAGuardedLinkKeepsTheSession() throws {
    let (b, tickets) = try bench()
    let s = try b.started("T-1")
    try b.sbd.waitFor(s.id, "the first reply", timeout: 30) { $0.lastReply != nil }
    try b.sbd.block("INSERT", on: "item_links")

    let refused = try b.sbd.run(["rm", s.id], timeout: 120)

    #expect(refused.status != 0, "\(text(refused))")
    #expect(try b.sbd.get(s.id).live)
    #expect(tickets.ends("T-1").isEmpty)
    let unblocked = try b.sbd.sqlite("DROP TRIGGER block_insert_item_links;")
    try #require(unblocked.status == 0, "\(text(unblocked))")
    try b.sbd.sb("rm", s.id)
    try expectEnded(b, tickets, "T-1", with: ["C-1"])
  }

  // MARK: After a crash

  /// One sbd dies at three points of three starts: during the claim's call, before the session, and after it.
  @Test func aCrashDuringAStartEndsItsClaimUnlessASessionWorksOnTheItem() throws {
    let (b, tickets) = try bench()
    b.sbd.hold(recordGate)
    let after = try b.backgroundStart("T-3")
    try b.sbd.waitFor("the session", timeout: 30) { try ls(b.sbd).count == 1 }
    let s = try #require(try ls(b.sbd).first)
    b.sbd.hold(ItemsBench.sessionGate)
    let before = try b.backgroundStart("T-2")
    try b.sbd.waitFor("the claim's id to be saved", timeout: 30) { try record(b, "T-2")?["token"] == "C-2" }
    b.fake.answerNext(tool: "take_ticket", [.stall])
    let during = try b.backgroundStart("T-1")
    try b.sbd.waitFor("the claim's call", timeout: 30) { tickets.claim("T-1") != nil }
    #expect(try record(b, "T-1")?["token"] == nil)

    b.sbd.killSbd()
    for start in [after, before, during] { _ = try start.finish(within: 30) }
    for gate in [recordGate, ItemsBench.sessionGate] { try b.sbd.release(gate) }
    try b.sbd.startSbd()

    try b.sbd.advance(until: "the ends") { try record(b, "T-1") == nil && record(b, "T-2") == nil }
    try expectEnded(b, tickets, "T-1", with: ["C-3"])
    try expectEnded(b, tickets, "T-2", with: ["C-2"])
    try b.sbd.waitFor("the record to name the session", timeout: 30) { try record(b, "T-3")?["state"] == "held" }
    #expect(try record(b, "T-3")?["session"] == .string(s.id))
    try b.passWaits()
    #expect(tickets.ends("T-3").isEmpty)
    #expect(try ls(b.sbd).map(\.id) == [s.id])
    try b.sbd.sb("rm", s.id)
    try expectEnded(b, tickets, "T-3", with: ["C-1"])
  }

  /// A record that a crash left, and what sbd does with it.
  private struct Left {
    enum Outcome: Equatable {
      /// sbd sends the end with this id, and the record goes.
      case ends(String)
      /// The record goes, and sbd sends no end.
      case goes
      case stays
    }

    var what: String
    var state = "starting"
    var token: String?
    var minutes: Int64
    var claim: JSON?
    var isUnreadable = false
    var outcome: Outcome
  }

  private static let left: [Left] = {
    let sbds = GuardedTickets.sbds("C-1")
    let other = GuardedTickets.sbds("C-OTHER")
    let noId = GuardedTickets.sbds(nil)
    let mate = GuardedTickets.sbds("C-MATE", person: "ana-1")
    let desk = GuardedTickets.claim("C-DESK", agent: "Acme Desk")
    let (young, old): (Int64, Int64) = (5, 11)
    return [
      // The test follows T-1 to T-3 and T-9 to T-11 further, by their place here. Add new rows at the end.
      Left(what: "no claim yet, which lands later", minutes: young, outcome: .stays),
      Left(what: "no claim yet, which never lands", minutes: young, outcome: .stays),
      Left(what: "Ana's claim, soon after the start", minutes: young, claim: ana, outcome: .stays),
      Left(what: "sbd's claim, soon after the start", minutes: young, claim: sbds, outcome: .ends("C-1")),
      Left(what: "sbd's claim, long after the start", minutes: old, claim: sbds, outcome: .ends("C-1")),
      Left(what: "no claim, long after the start", minutes: old, outcome: .goes),
      Left(what: "Ana's claim, long after the start", minutes: old, claim: ana, outcome: .goes),
      Left(what: "another agent's claim, long after the start", minutes: old, claim: desk, outcome: .goes),
      Left(what: "sbd's claim without its id", minutes: young, claim: noId, outcome: .stays),
      Left(what: "sbd's claim without its id, long after", minutes: old, claim: noId, outcome: .stays),
      Left(what: "an item that can't be read", minutes: old, claim: sbds, isUnreadable: true, outcome: .stays),
      Left(what: "the recorded claim", token: "C-1", minutes: young, claim: sbds, outcome: .ends("C-1")),
      Left(what: "another claim of sbd's", token: "C-1", minutes: young, claim: other, outcome: .goes),
      Left(what: "Ana's claim in place of the recorded one", token: "C-1", minutes: young, claim: ana, outcome: .goes),
      Left(what: "no claim in place of the recorded one", token: "C-1", minutes: young, outcome: .goes),
      Left(
        what: "an end that sbd didn't send", state: "ending", token: "C-1", minutes: old, claim: sbds,
        outcome: .ends("C-1")),
      Left(
        what: "a claim whose session is gone", state: "held", token: "C-1", minutes: old, claim: sbds,
        outcome: .ends("C-1")),
      Left(what: "an end without a claim's id", state: "ending", minutes: old, claim: sbds, outcome: .goes),
      Left(
        what: "a teammate's Switchboard's claim, soon after the start", minutes: young, claim: mate, outcome: .stays),
      Left(what: "a teammate's Switchboard's claim, long after the start", minutes: old, claim: mate, outcome: .goes),
      Left(
        what: "the recorded claim, which no longer reads as sbd's", token: "C-1", minutes: young,
        claim: GuardedTickets.claim("C-1", user: "Ana"), outcome: .ends("C-1")),
    ]
  }()

  /// Writes the records into the store of a stopped sbd, so one start settles them all.
  @Test func aRestartSettlesEachGuardedRecordByWhatItsItemSays() throws {
    let (b, tickets) = try bench()
    b.sbd.stopSbd()
    let now = nowMs()
    for (i, left) in Self.left.enumerated() {
      let id = "T-\(i + 1)"
      var row: [String: JSON] = [
        "source": .string(ExtensionBench.id), "itemId": .string(id), "server": .string(b.fake.url.absoluteString),
        "state": .string(left.state), "sentPRs": [], "guarded": true,
        "createdMs": .number(Double(now - left.minutes * minute)),
        "values": ["item.id": .string(id), "session.name": "ticket", "session.branch": "robin/ticket"],
      ]
      row["token"] = left.token.map(JSON.string)
      if left.token != nil { row["took"] = true }
      if left.state == "held" { row["session"] = "swb_gone" }
      if left.state == "ending" { row["end"] = "withoutPullRequest" }
      let saved = try b.sbd.sqlite(
        "INSERT INTO item_links (source, item, json) VALUES ('\(ExtensionBench.id)', '\(id)', '\(JSON.object(row).text)')"
      )
      try #require(saved.status == 0, "\(text(saved))")
      tickets.setClaim(id, left.claim)
      tickets.setUnreadable(id, left.isUnreadable)
    }

    try b.sbd.startSbd()

    let staying = Self.left.indices.filter { Self.left[$0].outcome == .stays }.map { "T-\($0 + 1)" }
    try b.sbd.waitFor("the other records to go", timeout: 60) { try b.records().count <= staying.count }
    try b.sbd.waitFor("each staying record to be read", timeout: 30) {
      staying.allSatisfy { !tickets.calls("read_ticket", $0).isEmpty }
    }
    #expect(try Set(b.records().compactMap { $0["itemId"]?.string }) == Set(staying))
    for (i, left) in Self.left.enumerated() {
      let id = "T-\(i + 1)"
      let ends = if case .ends(let claim) = left.outcome { [claim] } else { [String]() }
      #expect(tickets.ends(id) == ends, "\(left.what)")
      #expect(tickets.claim(id) == (ends.isEmpty ? left.claim : nil), "\(left.what)")
    }

    // The claim of T-1 lands 5 minutes after the start, and the one of T-3 is a takeover from Ana.
    tickets.setClaim("T-1", GuardedTickets.sbds("C-LATE"))
    tickets.setClaim("T-3", GuardedTickets.sbds("C-LATER"))
    try b.sbd.advanceClock(31_000)
    try b.sbd.waitFor("the late claims to end", timeout: 30) { try record(b, "T-1") == nil && record(b, "T-3") == nil }
    try expectEnded(b, tickets, "T-1", with: ["C-LATE"])
    try expectEnded(b, tickets, "T-3", with: ["C-LATER"])

    // Less than 10 minutes after the start, another read still keeps the record of T-2.
    let reads = tickets.calls("read_ticket", "T-2").count
    try b.sbd.advanceClock(2 * minute)
    try b.sbd.waitFor("another read of T-2", timeout: 30) { tickets.calls("read_ticket", "T-2").count > reads }
    try tick(b.sbd)
    #expect(try record(b, "T-2") != nil)
    try b.sbd.advance(until: "the record of T-2 to go") { try record(b, "T-2") == nil }
    try expectEnded(b, tickets, "T-2", with: [])

    // No time makes up for a claim that sbd can't name or an item that it can't read.
    try b.passWaits()
    #expect(try Set(b.records().compactMap { $0["itemId"]?.string }) == ["T-9", "T-10", "T-11"])
    tickets.setUnreadable("T-11", false)
    try b.sbd.advance(until: "the end of T-11", by: 31 * minute) { try record(b, "T-11") == nil }
    try expectEnded(b, tickets, "T-11", with: ["C-1"])
  }

  // MARK: An extension that changes

  /// sbd settles the guarded link of T-2 while the extension is off. The link of T-1 isn't guarded, so it waits.
  @Test func onlyAGuardedLinkEndsWhileItsExtensionIsOff() throws {
    let (b, tickets) = try bench()
    try b.add(GuardedTickets.manifest(guarded: false))
    let plain = try b.started("T-1")
    #expect(try record(b, "T-1")?["guarded"] == nil)
    try b.add(GuardedTickets.manifest())
    let guarded = try b.started("T-2")
    _ = try b.ext(["off", ExtensionBench.id])

    try b.sbd.sb("rm", guarded.id)
    try expectEnded(b, tickets, "T-2", with: ["C-2"])
    #expect(tickets.claim("T-2") == nil)

    try b.sbd.sb("rm", plain.id)
    try b.waitForBlock()
    try b.passWaits()
    #expect(tickets.ends("T-1").isEmpty)
    #expect(try record(b, "T-1")?["state"] == "ending")
    _ = try b.ext(["on", ExtensionBench.id])
    try b.waitForNoRecord()
    #expect(tickets.ends("T-1") == ["C-1"])
  }

  /// The user approves each update. An end of a link without `guarded` first compares the item with how the start left
  /// it, and someone renamed the holder of both items.
  @Test func anUpdateBetweenTheStartAndTheEndDoesNotChangeWhetherALinkIsGuarded() throws {
    let (b, tickets) = try bench()
    let guarded = try b.started("T-1")
    try b.add(GuardedTickets.manifest(guarded: false))
    try tick(b.sbd)
    let plain = try b.started("T-2")
    for id in ["T-1", "T-2"] { tickets.rename(id, to: "Robin") }

    try b.sbd.sb("rm", guarded.id)
    try b.sbd.waitFor("the record of T-1 to go", timeout: 30) { try record(b, "T-1") == nil }
    try expectEnded(b, tickets, "T-1", with: ["C-1"])

    try b.add(GuardedTickets.manifest())
    #expect(try record(b, "T-2")?["guarded"] == nil)
    try b.sbd.sb("rm", plain.id)
    try b.sbd.waitFor("the record of T-2 to go", timeout: 30) { try record(b, "T-2") == nil }
    try expectEnded(b, tickets, "T-2", with: [])
    #expect(tickets.claim("T-2") != nil)
  }

  /// A guarded link needs all that any link needs, except that the extension is on.
  @Test func aGuardedLinkWaitsForTheKeyTheApprovalAndTheServerOfItsStart() throws {
    let (b, tickets) = try bench()
    let manifest = GuardedTickets.manifest().merging(b.withKey) { .array(($0.array ?? []) + ($1.array ?? [])) }
    try b.add(manifest)
    func setKey() throws {
      let r = try b.setKey()
      try #require(r.status == 0, "\(text(r))")
    }
    try setKey()

    func expectWait(_ id: String, _ block: () throws -> Void, undo: () throws -> Void) throws {
      let s = try b.started(id)
      try block()
      let (calls, blocks) = (tickets.log, b.waits(of: 300))

      try b.sbd.sb("rm", s.id)
      try b.sbd.waitFor("\(id) to be blocked", timeout: 30) { b.waits(of: 300) > blocks }
      try tick(b.sbd)

      #expect(tickets.log == calls, "\(id)")
      #expect(try record(b, id)?["state"] == "ending", "\(id)")
      try undo()
      try b.sbd.waitFor("the record of \(id) to go", timeout: 30) { try record(b, id) == nil }
      #expect(tickets.ends(id).count == 1, "\(id)")
      #expect(tickets.claim(id) == nil, "\(id)")
    }

    try expectWait("T-1") {
      _ = try b.ext(["set", ExtensionBench.id, "token="])
    } undo: {
      try setKey()
    }

    let other: [String: JSON] = ["actions": [["id": "bump", "title": "Bump", "tool": "bump_ticket"]]]
    try expectWait("T-2") {
      try #require(try !b.add(manifest.merging(other) { $1 }, approve: false).approved)
    } undo: {
      _ = try b.ext(["approve", ExtensionBench.id, "--yes"])
    }

    // Off, and the approval is missing too.
    try expectWait("T-3") {
      try b.add(manifest, approve: false)
      _ = try b.ext(["off", ExtensionBench.id])
    } undo: {
      _ = try b.ext(["approve", ExtensionBench.id, "--yes"])
    }
    _ = try b.ext(["on", ExtensionBench.id])

    let elsewhere = try FakeMCP()
    try expectWait("T-4") {
      var server = try #require(manifest["server"]?.object)
      server["url"] = .string(elsewhere.url.absoluteString)
      try b.add(manifest.merging(["server": .object(server)]) { $1 })
    } undo: {
      try b.add(manifest)
      try setKey()
    }
    #expect(elsewhere.toolCalls.isEmpty)
  }

  // MARK: The extension's removal

  @Test func aRemovalOfTheExtensionEndsItsGuardedLinksFirst() throws {
    let (b, tickets) = try bench()
    _ = try b.started("T-1")
    let s = try b.started("T-2")

    // T-1's claim is gone for another reason, so nothing of it remains.
    tickets.setClaim("T-1", ana)
    tickets.refuse("drop_ticket", "the tracker is read-only")
    let refused = try b.sbd.run("ext", "rm", ExtensionBench.id)

    #expect(refused.status != 0, "\(text(refused))")
    #expect(refused.stderr.contains("--force"), "\(text(refused))")
    #expect(refused.stderr.contains("1 "), "\(text(refused))")
    #expect(try b.infos().map(\.id) == [ExtensionBench.id])
    #expect(FileManager.default.fileExists(atPath: "\(b.folder)/manifest.json"))
    #expect(try b.records().map { $0["itemId"] } == ["T-2"])
    #expect(try ls(b.sbd).map(\.id).contains(s.id))

    let forced = try b.sbd.run("ext", "rm", ExtensionBench.id, "--force")
    #expect(forced.status == 0, "\(text(forced))")
    #expect(forced.stdout.contains("Removed \(ExtensionBench.id)"), "\(text(forced))")
    #expect(forced.stdout.contains("sbd's claim of 1 item can stay there."), "\(text(forced))")
    #expect(try b.infos().isEmpty)
    #expect(try b.records().isEmpty)
    #expect(tickets.claim("T-2") != nil)
    let ends = tickets.ends("T-2")
    try b.passWaits()
    #expect(tickets.ends("T-2") == ends)

    // Every claim ends, so the removal needs no force, also while the extension is off.
    tickets.refuse("drop_ticket", nil)
    try b.add(GuardedTickets.manifest())
    for id in ["T-3", "T-4"] { _ = try b.started(id) }
    _ = try b.ext(["off", ExtensionBench.id])
    let removed = try b.sbd.run("ext", "rm", ExtensionBench.id)
    #expect(removed.status == 0, "\(text(removed))")
    #expect(try b.infos().isEmpty)
    try expectEnded(b, tickets, "T-3", with: ["C-3"])
    try expectEnded(b, tickets, "T-4", with: ["C-4"])
  }

  /// The claims of a start in flight and of a start whose answer got lost can still land.
  @Test func aStartThatIsNotOverStopsTheRemovalOfTheExtension() throws {
    let (b, tickets) = try bench()
    tickets.next("T-1", .fails("the tracker is busy", lands: false))
    try waitForFailure(b) { #expect(b.startFailure("T-1") != "no error") }
    b.sbd.hold(ItemsBench.sessionGate)
    let start = try b.backgroundStart("T-2")
    try b.sbd.waitFor("the claim", timeout: 30) { try record(b, "T-2")?["token"] == "C-1" }

    let refused = try b.sbd.run("ext", "rm", ExtensionBench.id)

    #expect(refused.status != 0 && refused.stderr.contains("2 claims"), "\(text(refused))")
    #expect(try record(b, "T-1")?["state"] == "starting", "an end without a token would drop the record")
    #expect(tickets.log.filter { $0.hasPrefix("drop_ticket") }.isEmpty)
    try b.sbd.release(ItemsBench.sessionGate)
    let r = try start.finish(within: 60)
    #expect(r.status == 0, "\(text(r))")
    #expect(try record(b, "T-2")?["state"] == "held")
    // A refused removal doesn't stop later starts.
    _ = try b.started("T-3")
  }

  // MARK: Waiting for the ends

  /// A link without `guarded` takes nothing that stays taken by sbd's name, so its stalled server delays nobody.
  @Test func nothingWaitsForTheEndOfALinkThatIsNotGuarded() throws {
    let (b, tickets) = try bench()
    defer { tickets.releaseEnds() }
    try b.add(GuardedTickets.manifest(guarded: false))
    let s = try b.started("T-1")
    tickets.holdEnds()

    let rm = try BackgroundSb(b.sbd, ["rm", s.id])
    try b.sbd.waitFor("the end of T-1", timeout: 30) { !tickets.ends("T-1").isEmpty }
    let removed = try rm.finish(within: 15)
    _ = try b.sbd.client.call("items-wait", ["sessions": [.string(s.id)]], timeout: 5)

    #expect(removed.status == 0, "\(text(removed))")
    #expect(try record(b, "T-1") != nil)
    tickets.releaseEnds()
    try b.waitForNoRecord()
  }

  /// The sessions are gone before the server answers the end, and sb answers after it.
  @Test func theRemovalOfASessionWaitsForTheEndOfItsLink() throws {
    let (b, tickets) = try bench()
    defer { tickets.releaseEnds() }
    let first = try b.started("T-1")
    tickets.holdEnds()

    let rm = try BackgroundSb(b.sbd, ["rm", first.id])
    try b.sbd.waitFor("the end of T-1", timeout: 30) { !tickets.ends("T-1").isEmpty }
    #expect(!rm.exits(within: 2), "sb rm answered before the server answered the end")
    _ = try b.sbd.client.call("items-wait", ["sessions": ["swb_other"]], timeout: 5)
    tickets.releaseEnds()
    let removed = try rm.finish(within: 60)
    #expect(removed.status == 0, "\(text(removed))")
    try expectEnded(b, tickets, "T-1", with: ["C-1"])
    _ = try b.sbd.client.call("items-wait", ["sessions": [.string(first.id)]], timeout: 5)

    let second = try b.started("T-2")
    let done = try rmDoneInItsWait(b, tickets, second, "T-2")
    tickets.releaseEnds()
    let r = try done.finish(within: 60)
    #expect(r.status == 0, "\(text(r))")
    #expect(JSON.parse(r.stdout)?["removed"] == [.string(second.id)], "\(text(r))")
    #expect(r.stderr.isEmpty, "\(text(r))")
    try expectEnded(b, tickets, "T-2", with: ["C-2"])

    let third = try b.started("T-3")
    let cutOff = try rmDoneInItsWait(b, tickets, third, "T-3")
    b.sbd.killSbd()
    let warned = try cutOff.finish(within: 60)
    #expect(warned.status == 0, "\(text(warned))")
    #expect(JSON.parse(warned.stdout)?["removed"] == [.string(third.id)], "\(text(warned))")
    #expect(warned.stderr.contains("can't tell whether sbd"), "\(text(warned))")
  }

  /// Runs `sb rm --done` on the session, and returns it while it waits for the end that the server holds.
  private func rmDoneInItsWait(
    _ b: ExtensionBench, _ tickets: GuardedTickets, _ s: SessionSummary, _ id: String
  ) throws -> BackgroundSb {
    try b.sbd.sb("done", s.id)
    tickets.holdEnds()
    let rm = try BackgroundSb(b.sbd, ["rm", "--done", "--yes", "--json"])
    try b.sbd.waitFor("the end of \(id)", timeout: 30) { !tickets.ends(id).isEmpty }
    try b.sbd.waitFor("the session to go", timeout: 30) { try ls(b.sbd).isEmpty }
    // `sb rm --done` polls the list each second, so it sees the session gone within these 3 s.
    #expect(!rm.exits(within: 3), "rm --done answered before the server answered the end")
    return rm
  }

  // MARK: On a devbox

  @Test func aGuardedStartOnADevboxKeepsItsClaimOnlyForASession() throws {
    let b = try ExtensionBench(devbox: Instance.coderWorkspace("running"), rows: Self.rows, github: try FakeGitHub()) {
      try $0.installBoxTmuxGates()
    }
    let tickets = GuardedTickets()
    tickets.serve(on: b.fake)
    try b.add(GuardedTickets.manifest())

    let s = try b.started("T-1", onDevbox)
    let url = try b.givePR(s)
    try b.sbd.waitFor("the PR", timeout: 30) { tickets.pullRequests("T-1") == [url] }
    try b.sbd.sb("rm", s.id)
    try b.sbd.waitFor("the record of T-1 to go", timeout: 30) { try record(b, "T-1") == nil }
    try expectEnded(b, tickets, "T-1", with: ["C-1"])

    // The box answered that no pane started, so no claude works on the item.
    b.sbd.hold("refuse-claude")
    let refused = b.startFailure("T-2", onDevbox)
    #expect(refused != "no error")
    try expectEnded(b, tickets, "T-2", with: ["C-2"])

    // claude may run with the item's prompt, so sbd keeps the claim until the session goes.
    b.sbd.hold("lose-claude")
    let lost = b.startFailure("T-3", onDevbox)
    #expect(lost.contains("keeps the \(ExtensionBench.id) claim"), "\(lost)")
    try b.passWaits()
    #expect(tickets.ends("T-3").isEmpty)
    #expect(try record(b, "T-3")?["state"] == "held")
    let kept = try #require(try ls(b.sbd).first { $0.item?.value.id == "T-3" })
    try b.sbd.sb("rm", kept.id)
    try b.sbd.waitFor("the record of T-3 to go", timeout: 30) { try record(b, "T-3") == nil }
    try expectEnded(b, tickets, "T-3", with: ["C-3"])
  }

  /// sbd forgets a stopped session of a host that config.json no longer lists without a word to the host. It still ends
  /// the session's claim, and sb answers after the server answers the end.
  @Test func theRemovalOfASessionOnAnUnlistedHostWaitsForTheEndOfItsLink() throws {
    let b = try ExtensionBench(devbox: Instance.coderWorkspace("running"), rows: Self.rows)
    let tickets = GuardedTickets()
    defer { tickets.releaseEnds() }
    tickets.serve(on: b.fake)
    try b.add(GuardedTickets.manifest())
    let s = try b.started("T-1", onDevbox)
    try b.sbd.stop(s.id)
    try b.sbd.restart(setting: "hosts", to: [:])
    tickets.holdEnds()

    let rm = try BackgroundSb(b.sbd, ["rm", s.id])
    try b.sbd.waitFor("the end of T-1", timeout: 30) { !tickets.ends("T-1").isEmpty }
    #expect(!rm.exits(within: 2), "sb rm answered before the server answered the end")
    tickets.releaseEnds()
    let removed = try rm.finish(within: 60)
    #expect(removed.status == 0, "\(text(removed))")
    try expectEnded(b, tickets, "T-1", with: ["C-1"])
  }

  /// sbd forgets the session and queues the end of its claim in one step, and a later step of the removal fails. sb
  /// then fails, and still after the server answers the end. A removal that keeps the session waits for no end.
  @Test func aRemovalThatFailsWaitsForTheEndOnlyWhenTheSessionIsGone() throws {
    let (b, tickets) = try bench()
    defer { tickets.releaseEnds() }
    let gone = try b.started("T-1")
    let kept = try b.started("T-2")
    try b.sbd.waitFor(kept.id, "the first reply", timeout: 30) { $0.lastReply != nil }
    try b.sbd.writePlan(b.sbd.planFile, "# Plan\n")
    _ = try b.sbd.attachPlan(b.sbd.planFile, session: gone.id)
    try b.sbd.block("DELETE", on: "plans")
    tickets.holdEnds()

    let rm = try BackgroundSb(b.sbd, ["rm", gone.id])
    try b.sbd.waitFor("the end of T-1", timeout: 30) { !tickets.ends("T-1").isEmpty }
    #expect(try ls(b.sbd).map(\.id) == [kept.id])
    #expect(!rm.exits(within: 2), "sb rm answered before the server answered the end")

    // The server still holds the end of T-1, so the queue of the ends is busy.
    try b.sbd.block("INSERT", on: "item_links")
    let keeps = try BackgroundSb(b.sbd, ["rm", kept.id])
    #expect(keeps.exits(within: 10), "sb rm waited for an end, and its session stays")
    let refused = try keeps.finish(within: 60)
    #expect(refused.status != 0, "\(text(refused))")
    #expect(try b.sbd.get(kept.id).live)
    #expect(tickets.ends("T-2").isEmpty)
    let unblocked = try b.sbd.sqlite("DROP TRIGGER block_insert_item_links;")
    try #require(unblocked.status == 0, "\(text(unblocked))")

    tickets.releaseEnds()
    let failed = try rm.finish(within: 60)
    #expect(failed.status != 0 && failed.stderr.contains("store is read-only"), "\(text(failed))")
    try expectEnded(b, tickets, "T-1", with: ["C-1"])
  }
}
