import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

/// How the engine treats one guarded link. The engine serves every version of a manifest, so each link's own record
/// says whether it is guarded.
@Suite struct GuardedItemLinkTests {
  private static let tickets = "acme.tickets"
  private static let pr = samplePR(headSha: "abc")

  /// A source that records each step and answers it with `answer`.
  private final class ScriptedSource: ItemLinkSource {
    let answer: @Sendable (_ step: LinkStep, _ count: Int) throws -> LinkOutcome
    private let log = OSAllocatedUnfairLock<[String]>(initialState: [])

    init(_ answer: @escaping @Sendable (LinkStep, Int) throws -> LinkOutcome) { self.answer = answer }

    /// The steps, each with the link's token.
    var steps: [String] { log.withLock { $0 } }

    func linkStep(_ step: LinkStep, _ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome {
      let name =
        switch step {
        case .start: "start"
        case .reconcile: "reconcile"
        case .pullRequest: "pr"
        case .end: "end"
        }
      let count = log.withLock {
        $0.append("\(name) \(link.token ?? "none")")
        return $0.count
      }
      do {
        return try answer(step, count)
      } catch let refusal as LinkRefused {
        guard let call = afterRefusal.withLock({ $0 }) else { throw refusal }
        try pass.claimRefused?()
        return try call(refusal)
      }
    }

    /// The call that the source makes after the tracker definitely refused its claim, as a manifest's source reads the
    /// holder or renews the sign-in. Without one, the source makes no call and leaves the record to the engine.
    let afterRefusal = OSAllocatedUnfairLock<(@Sendable (LinkRefused) throws -> LinkOutcome)?>(initialState: nil)
  }

  private struct Bench {
    let service: Service
    let source: ScriptedSource
    /// The source that the engine resolves now, which an update of the extension replaces.
    let current: OSAllocatedUnfairLock<ScriptedSource>
    let links: ItemLinks

    func stored() throws -> ItemLink? {
      try service.queue.sync { try service.store.link(source: GuardedItemLinkTests.tickets, item: "T-1") }
    }

    func settle() {
      links.kick()
      links.waitForQueue()
    }

    /// Ends the link as the deletion of its session does.
    func remove() throws {
      let link = try #require(try stored())
      let ending = try #require(links.removalLink(link, pr: GuardedItemLinkTests.pr))
      try service.queue.sync {
        try service.store.save(link: ending)
        links.releaseRemoved(ending)
      }
      links.waitForQueue()
    }
  }

  private static func link(_ state: String, guarded: Bool, token: String?, session: String? = nil) throws -> ItemLink {
    var row: [String: JSON] = [
      "source": .string(tickets), "itemId": "T-1", "server": "https://mcp.example.com/mcp", "state": .string(state),
      "sentPRs": [], "createdMs": 1, "took": true,
    ]
    if guarded { row["guarded"] = true }
    row["token"] = token.map(JSON.string)
    row["session"] = session.map(JSON.string)
    if state == "ending" { row["end"] = "withoutPullRequest" }
    return try JSONCoding.decode(ItemLink.self, from: JSON.object(row).text)
  }

  /// A service with the link in its store and the session `w1`, which has a PR.
  private func withLink(
    _ link: ItemLink, working: String? = nil, answer: @escaping @Sendable (LinkStep, Int) throws -> LinkOutcome,
    _ body: (Bench) throws -> Void
  ) throws {
    try withItemsService(
      hosts: [:],
      prepare: { service in
        var session = Session(id: "w1", name: "worker", cwd: "/srv/repo", claudeSessionId: "u-w1", created: 5)
        session.started = true
        service.entries["w1"] = Service.Entry(session: session)
        service.entries["w1"]?.facts.pr = Self.pr
      }
    ) { service in
      try service.queue.sync { try service.store.save(link: link) }
      let source = ScriptedSource(answer)
      let current = OSAllocatedUnfairLock(initialState: source)
      let links = ItemLinks(
        service: service,
        ItemLinks.Setup(
          source: Self.tickets, current: { current.withLock { $0 } }, holdsSlot: { _ in false },
          session: { _ in working },
          gates: "items", needsToken: false, waitsAfterFailedPR: true,
          words: ItemLinks.LinkWords(log: Self.tickets, item: "item", tracker: Self.tickets)))
      try body(Bench(service: service, source: source, current: current, links: links))
    }
  }

  /// Without the claim's id, the server can't refuse an end that comes too late.
  @Test(arguments: [(true, []), (false, ["end none"])] as [(Bool, [String])])
  func anEndingLinkWithoutATokenMakesACallOnlyWhenItIsNotGuarded(_ guarded: Bool, _ steps: [String]) throws {
    try withLink(Self.link("ending", guarded: guarded, token: nil), answer: { _, _ in .done() }) { b in
      b.settle()

      #expect(b.source.steps == steps)
      let stored = try b.stored()
      #expect(stored == nil)
    }
  }

  @Test(arguments: [(true, []), (false, ["pr none"])] as [(Bool, [String])])
  func aHeldLinkWithoutATokenSendsItsPullRequestOnlyWhenItIsNotGuarded(_ guarded: Bool, _ steps: [String]) throws {
    try withLink(Self.link("held", guarded: guarded, token: nil, session: "w1"), answer: { _, _ in .done() }) { b in
      b.settle()

      #expect(b.source.steps == steps)
      let stored = try b.stored()
      #expect(stored?.state == .held)
    }
  }

  /// sbd settles the links of extensions every second, so a failed PR has to wait. Its wait doesn't hold up the end.
  @Test(arguments: [true, false])
  func aFailedPullRequestWaitsAndTheRemovalDoesNotWaitForIt(_ guarded: Bool) throws {
    let link = try Self.link("held", guarded: guarded, token: "C-1", session: "w1")
    try withLink(
      link,
      answer: { _, count in
        if count == 1 { throw APIError("busy") }
        return .done()
      }
    ) { b in
      for _ in 0..<3 { b.settle() }
      #expect(b.source.steps == ["pr C-1"])

      try b.remove()

      #expect(b.source.steps == ["pr C-1", "pr C-1", "end C-1"])
      let stored = try b.stored()
      #expect(stored == nil)
    }
  }

  @Test func aPullRequestThatIsRefusedAtTheEndDoesNotHoldUpTheEndOfAGuardedLink() throws {
    let link = try Self.link("held", guarded: true, token: "C-1", session: "w1")
    try withLink(
      link,
      answer: { step, _ in
        if case .pullRequest = step { throw LinkRefused(underlying: APIError("no such PR")) }
        return .done()
      }
    ) { b in
      try b.remove()

      #expect(b.source.steps == ["pr C-1", "end C-1"])
      let stored = try b.stored()
      #expect(stored == nil)
    }
  }

  /// A start can wait minutes for a host after it made the link, and the claim can land for 10 minutes after its call.
  @Test func theRecordsAgeCountsFromWhenSbdWroteIt() throws {
    let other = try Self.link("ending", guarded: true, token: nil)
    try withLink(other, answer: { _, _ in throw LinkUnknown(underlying: APIError("busy")) }) { b in
      b.settle()
      var link = try Self.link("starting", guarded: true, token: nil)
      link.took = nil
      let before = nowMs()

      #expect(throws: LinkUnknown.self) {
        _ = try b.links.begin(
          link, takeover: nil, pass: LinkPass(), make: { throw APIError("no session") }, failed: { error, _ in error })
      }

      let created = try #require(try b.stored()?.createdMs)
      #expect(created >= before)
    }
  }

  /// What the source does after the tracker definitely refused its claim.
  enum AfterRefusal: String, CaseIterable, Sendable {
    /// It makes no other call.
    case nothing
    /// Its read of the item names the holder, or shows none.
    case readsAHolder, readsNoHolder
    /// Its renewal of the sign-in works, so the start can run again, or fails.
    case renews, failsToRenew

    var error: String? {
      switch self {
      case .nothing, .readsNoHolder: "taken"
      case .readsAHolder: nil
      case .renews: "sbd renewed the sign-in, so try again"
      case .failsToRenew: "sbd couldn't renew the sign-in: 503"
      }
    }
  }

  /// A stop of sbd during the call after the refusal would leave a record. Its reconcile would take the claim of the
  /// user's other Switchboard for its own and end it. The source that made the refused call makes that call itself,
  /// because an update that lands meanwhile gives the engine a source whose manifest can read another place. The start
  /// answers what that call said.
  @Test(arguments: AfterRefusal.allCases, [false, true])
  func aRefusedStartDeletesItsRecordBeforeTheSourceOfTheCallGoesOn(_ after: AfterRefusal, _ isReplaced: Bool) throws {
    let other = try Self.link("ending", guarded: true, token: nil)
    let ana = WorkItemHolder(name: "Ana Reed", claimId: "C-ANA")
    let update = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    try withLink(
      other,
      answer: { _, _ in
        update.withLock { $0 }?()
        throw LinkRefused(underlying: APIError("taken"))
      }
    ) { b in
      b.settle()
      var link = try Self.link("starting", guarded: true, token: nil)
      link.took = nil
      let recordsAtTheCall = OSAllocatedUnfairLock<[Bool]>(initialState: [])
      if after != .nothing {
        b.source.afterRefusal.withLock {
          $0 = { [unowned service = b.service] refusal in
            let stored = try? service.queue.sync { try service.store.link(source: Self.tickets, item: "T-1") }
            recordsAtTheCall.withLock { $0.append(stored != nil) }
            if after == .readsAHolder { return .heldBy(ana) }
            throw LinkRefused(underlying: after.error.map { APIError($0) } ?? refusal.underlying)
          }
        }
      }
      let newer = ScriptedSource { _, _ in .done() }
      if isReplaced { update.withLock { $0 = { [current = b.current] in current.withLock { $0 = newer } } } }

      let begun = try b.links.begin(
        link, takeover: nil, pass: LinkPass(), make: { throw APIError("no session") }, failed: { error, _ in error })

      switch begun {
      case .started: Issue.record("the refused start made a session")
      case .heldBy(let holder): #expect(after == .readsAHolder && holder == ana)
      case .refused(let error): #expect("\(error)" == after.error)
      }
      #expect(recordsAtTheCall.withLock { $0 } == (after == .nothing ? [] : [false]))
      #expect(newer.steps.isEmpty)
      let stored = try b.stored()
      #expect(stored == nil)
    }
  }

  /// The removal of an extension ends only the links that sbd started as guarded, whatever their state, and makes no
  /// call for another link, also one that holds a claim with a token or waits for its end. The app's question before
  /// the removal says so.
  @Test(arguments: [true, false], ["held", "ending"])
  func theRemovalOfTheSourceEndsOnlyItsGuardedLinks(_ guarded: Bool, _ state: String) throws {
    let link = try Self.link(state, guarded: guarded, token: "C-1", session: state == "held" ? "w1" : nil)
    try withLink(link, answer: { _, _ in .done() }) { b in
      try b.links.whileRemoving(tryingFor: 60) { remaining in
        #expect(remaining == 0)
      }

      let ends = b.source.steps.filter { $0.hasPrefix("end") }
      #expect(ends == (guarded ? ["end C-1"] : []))
      #expect(guarded || b.source.steps.isEmpty)
      let stored = try b.stored()
      #expect((stored == nil) == guarded)
    }
  }

  /// The removal drops every record after it counted them, so a start in between would leave a claim without one.
  @Test func aStartDuringTheRemovalOfItsSourceIsRefused() throws {
    let other = try Self.link("ending", guarded: true, token: nil)
    try withLink(other, answer: { _, _ in .done() }) { b in
      var link = try Self.link("starting", guarded: true, token: nil)
      link.took = nil

      try b.links.whileRemoving(tryingFor: 0) { _ in
        let error = #expect(throws: APIError.self) {
          _ = try b.links.begin(
            link, takeover: nil, pass: LinkPass(), make: { throw APIError("no session") }, failed: { error, _ in error }
          )
        }
        #expect(error?.description.contains("is removing") == true, "\(error?.description ?? "started")")
      }

      #expect(b.source.steps.isEmpty)
    }
  }

  /// The background pass could otherwise wait for a stalled server long after the limit.
  @Test func noEndBeginsAfterTheTimeLimitOfTheRemoval() throws {
    try withLink(Self.link("held", guarded: true, token: "C-1", session: "w1"), answer: { _, _ in .done() }) { b in
      try b.links.whileRemoving(tryingFor: 0) { remaining in
        b.settle()

        #expect(remaining == 1)
        #expect(b.source.steps.isEmpty)
      }
    }
  }

  @Test func aStartThatACrashCutOffEndsWithTheTokenThatTheReadFound() throws {
    try withLink(Self.link("starting", guarded: true, token: nil), answer: { _, _ in .done(token: "C-9") }) { b in
      b.settle()

      #expect(b.source.steps == ["reconcile none", "end C-9"])
      let stored = try b.stored()
      #expect(stored == nil)
    }
  }

  @Test func aStartThatACrashCutOffKeepsTheClaimOfASessionThatWorksOnTheItem() throws {
    let link = try Self.link("starting", guarded: true, token: "C-1")
    try withLink(link, working: "w1", answer: { _, _ in .done() }) { b in
      b.settle()

      #expect(!b.source.steps.contains { $0.hasPrefix("end") || $0.hasPrefix("reconcile") }, "\(b.source.steps)")
      let stored = try #require(try b.stored())
      #expect(stored.state == .held)
      #expect(stored.session == "w1")
    }
  }
}
