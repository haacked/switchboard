import Foundation
import SwitchboardCore

/// The links between local sessions and the items of one source that they work on. A tracker can keep an item taken
/// forever, so sbd keeps a record of each link in the store until the tracker takes its end or says that the link is
/// gone. Every pull request and end that sbd sends runs on `queue`, so no two of them act on one record at once.
/// Every read and write of a record runs on the state queue. A start runs on the caller's thread and writes the
/// item's record only while it holds the item's slot, and a settle skips a `starting` record whose slot is held. Each
/// other change reads the record again on the state queue.
final class ItemLinks: @unchecked Sendable {
  struct Setup {
    /// The id that the links' records have as their source.
    var source: String
    var steps: any ItemLinkSource
    /// Whether a start of the item is in flight.
    var holdsSlot: (String) -> Bool
    /// The live session that works on the item. It runs on the state queue.
    var session: (String) -> String?
    var words: LinkWords
  }

  /// What the log lines and the error texts call the source's things.
  struct LinkWords {
    /// How each log line starts, such as `self-driving`.
    var log: String
    /// What the source calls an item, such as `report`.
    var item: String
    var tracker: String
  }

  enum Begun {
    case started(SessionSummary)
    case heldBy(WorkItemHolder)
    /// The start changed nothing in the tracker, and its record is gone.
    case refused(any Error)
  }

  let queue: DispatchQueue
  unowned let service: Service
  private let setup: Setup
  private var words: LinkWords { setup.words }
  /// Each item's wait after a failed call. Only `queue` reads and writes it.
  private var backoffs: [String: Backoff] = [:]
  private var timer: DispatchSourceTimer?

  private struct Backoff {
    /// When the link may next call the tracker.
    var at: Int64
    /// The last wait. The next failure doubles it.
    var wait: Int64
    /// Why the last call failed.
    var failure: String
  }

  static let firstWaitMs: Int64 = 30_000
  static let longestWaitMs: Int64 = 30 * 60_000

  init(service: Service, _ setup: Setup) {
    self.service = service
    self.setup = setup
    queue = DispatchQueue(label: "sbd.links.\(setup.source)")
  }

  /// Settles the records that a crash or a failed call left, now and every `seconds`. 0 turns the timer off.
  func start(every seconds: Double) {
    kick()
    guard seconds > 0 else { return }
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now() + seconds, repeating: seconds)
    t.setEventHandler { [self] in settleAll() }
    t.resume()
    timer = t
  }

  /// Settles every record on `queue` without waiting.
  func kick() {
    queue.async { [self] in settleAll() }
  }

  /// Waits for the work that `queue` holds, such as the release of a session that was just removed.
  func waitForQueue() {
    queue.sync {}
  }

  /// Waits for `queue` when sbd still has a link of one of `sessions`. A session's deletion puts its release on
  /// `queue` before any client can see the session gone, so the wait covers that release. It doesn't wait for the
  /// retry of a release that failed. It runs off the state queue.
  func waitForReleases(of sessions: [String]) throws {
    let links = try service.queue.sync { try service.store.links(source: setup.source) }
    if links.contains(where: { $0.session.map(sessions.contains) == true }) { waitForQueue() }
  }

  // MARK: Start

  /// Takes the link's item in the tracker and starts a session on it with `make`. The caller holds the item's slot. A
  /// failure after the tracker gave the item releases it.
  func begin(_ link: ItemLink, takeover: WorkItemHolder?, pass: LinkPass, make: () throws -> SessionSummary) throws
    -> Begun
  {
    var link = link
    let id = link.itemId
    try service.queue.sync {
      guard try service.store.link(source: setup.source, item: id) == nil else {
        throw APIError("sbd still has to release its last claim of this \(words.item), so it didn't claim it again")
      }
      try service.store.save(link: link)
    }
    let outcome: LinkOutcome
    do {
      outcome = try setup.steps.linkStep(.start(takeover: takeover), link, pass)
    } catch let refusal as LinkRefused {
      try delete(link)
      return .refused(refusal.underlying)
    } catch {
      // The tracker may have given the item. The record stays `starting`, so the next settle finds out and releases
      // it.
      kick()
      throw error
    }
    switch outcome {
    case .done(let token):
      link.token = token
    case .heldBy(let holder):
      try delete(link)
      return .heldBy(holder)
    case .gone:
      try delete(link)
      return .refused(APIError("\(words.tracker) no longer has the \(words.item), so sbd started no session"))
    }
    try service.queue.sync { try service.store.save(link: link) }
    logLine("\(words.log): claimed \(words.item) \(id) as \(link.token ?? "")")
    service.waitAtGate("hold-\(setup.source)-session")
    let session: SessionSummary
    do {
      session = try make()
    } catch {
      link.state = .ending
      try? service.queue.sync { try service.store.save(link: link) }
      let released = releaseNote(settleNow(id))
      // A failure after sbd saved the session's record, such as a pane that tmux didn't make, leaves the session.
      if let left = service.queue.sync(execute: { setup.session(id).map(service.mention) }) {
        throw APIError(
          "sbd made \(left) for the \(words.item), but couldn't start it: \(error). \(released) Remove the session to start the \(words.item) again"
        )
      }
      throw error
    }
    service.waitAtGate("hold-\(setup.source)-record")
    let removed: Bool
    do {
      // One state-queue step checks the session and saves the record, so a removal lands before or after both.
      removed = try service.queue.sync {
        let gone = service.entries[session.id] == nil
        link.session = session.id
        link.state = gone ? .ending : .held
        try service.store.save(link: link)
        return gone
      }
    } catch {
      // The next settle finds the session that names the item and records it.
      kick()
      throw error
    }
    if removed {
      let released = releaseNote(settleNow(id))
      let name = service.queue.sync { service.mention(session.id) }
      throw APIError("\(name) was removed before its start finished. \(released)")
    }
    return .started(session)
  }

  /// What a start that failed after the tracker gave the item tells the user about the release, given `settleNow`'s
  /// answer.
  private func releaseNote(_ failure: String?) -> String {
    guard let failure else { return "sbd released the \(words.tracker) claim." }
    return "sbd couldn't release the \(words.tracker) claim yet and tries again later: \(failure)."
  }

  // MARK: Release

  /// Ends the link of the session that the request names and keeps the session. It sends the session's PR first. A
  /// release that fails stays queued, and the error says so.
  func release(_ args: JSON) throws -> JSON {
    let (session, item) = try service.queue.sync {
      let session = try service.lookup(["session": args["session"] ?? .null])
      guard var link = try service.store.link(session: session), link.state == .held else {
        throw APIError("\(service.mention(session)) holds no \(words.tracker) claim")
      }
      link.state = .ending
      link.finalPR = service.entries[session]?.facts.pr?.url
      try service.store.save(link: link)
      return (session, link.itemId)
    }
    if let failure = settleNow(item) {
      throw APIError("\(words.tracker) didn't release the claim yet, and sbd tries again later: \(failure)")
    }
    return ["released": .string(item), "session": .string(session)]
  }

  /// Settles the item's record at once, whatever its backoff says. It answers nil once the record is gone, else why
  /// it stays.
  private func settleNow(_ item: String) -> String? {
    let failure = queue.sync { () -> String? in
      backoffs[item] = nil
      settle(item, LinkPass())
      return backoffs[item]?.failure
    }
    let left = (try? service.queue.sync { try service.store.link(source: setup.source, item: item) != nil }) ?? true
    return left ? failure ?? "sbd hasn't sent the release yet" : nil
  }

  /// The link of a session that is about to be deleted, for the deletion's transaction to save. It marks the link as
  /// ending with the session's PR. The release sends that PR first. It answers nil when the session has no link or
  /// its link is already ending. It runs on the state queue.
  func removalLink(_ session: String, pr: String?) throws -> ItemLink? {
    guard var link = try service.store.link(session: session), link.state != .ending else { return nil }
    link.state = .ending
    link.finalPR = pr
    return link
  }

  /// Queues the settle of the link that a session's deletion marked as ending, on `queue`.
  func releaseRemoved(_ link: ItemLink) {
    queue.async { [self] in settle(link.itemId, LinkPass()) }
  }

  /// How many items sbd still has to release: each `ending` link, and each `starting` link whose item's slot is
  /// free, so no start is still writing it. It runs on the state queue.
  func waiting() -> Int {
    let links = (try? service.store.links(source: setup.source)) ?? []
    return links.filter {
      $0.state == .ending || ($0.state == .starting && !setup.holdsSlot($0.itemId))
    }.count
  }

  // MARK: Settling

  private enum Next {
    case none
    case reconcile(ItemLink)
    case sendPR(ItemLink, String)
    case release(ItemLink)
  }

  /// Settles each record in one pass. It runs on `queue`.
  private func settleAll() {
    let items = service.queue.sync { ((try? service.store.links(source: setup.source)) ?? []).map(\.itemId) }
    let pass = LinkPass()
    for item in items { settle(item, pass) }
  }

  /// Moves the item's record one step toward its end. It runs on `queue`.
  private func settle(_ item: String, _ pass: LinkPass) {
    let due = backoffs[item].map { nowMs() >= $0.at } ?? true
    switch next(item, due: due) {
    case .none: break
    case .reconcile(let link): reconcile(link, pass)
    case .sendPR(let link, let url): sendPR(url, of: link, pass)
    case .release(let link): release(link, pass)
    }
  }

  /// What the record needs next. One state-queue step reads the record, the item's slot, and the sessions, so a
  /// start that ends meanwhile is never read half done.
  private func next(_ item: String, due: Bool) -> Next {
    service.queue.sync {
      guard var link = try? service.store.link(source: setup.source, item: item) else { return .none }
      switch link.state {
      case .starting:
        guard !setup.holdsSlot(item) else { return .none }
        // A start that made the session and stopped before it recorded the session leaves a session on the item.
        if let session = setup.session(item) {
          link.session = session
          link.state = .held
          logFailure("can't save \(claim(of: link))") { try service.store.save(link: link) }
          return .none
        }
        return due ? .reconcile(link) : .none
      case .held:
        guard let session = link.session, let entry = service.entries[session] else {
          link.state = .ending
          logFailure("can't save \(claim(of: link))") { try service.store.save(link: link) }
          return due ? .release(link) : .none
        }
        guard let url = entry.facts.pr?.url, link.needsSending(url) else { return .none }
        return .sendPR(link, url)
      case .ending:
        return due ? .release(link) : .none
      }
    }
  }

  /// Settles a `starting` record whose item's slot is free, so no start is still writing it. sbd may have sent the
  /// start, so it asks the source, and it releases the item only when the source says that sbd's start holds it.
  private func reconcile(_ link: ItemLink, _ pass: LinkPass) {
    do {
      guard case .done(let token) = try setup.steps.linkStep(.reconcile, link, pass) else {
        logLine("\(words.log): \(words.item) \(link.itemId) holds no claim of sbd's, so sbd dropped its record")
        try drop(link)
        return
      }
      var ending = link
      ending.token = token
      ending.state = .ending
      guard try replace(link, with: ending) else { return }
      release(ending, pass)
    } catch {
      failed(link, error)
    }
  }

  /// Sends the PR of a held link's session. A failure waits for the next settle and not for a backoff.
  private func sendPR(_ url: String, of link: ItemLink, _ pass: LinkPass) {
    guard link.token != nil else { return }
    do {
      if try !send(url, of: link, pass) { gone(link) }
    } catch {
      logLine("\(words.log): the attach of \(url) to \(words.item) \(link.itemId) failed: \(error)")
    }
  }

  /// Sends the link's final PR when sbd hasn't, then ends the link. A success, or the tracker's answer that the link
  /// is gone, deletes the record. Any other failure keeps it for a later settle.
  private func release(_ link: ItemLink, _ pass: LinkPass) {
    // A record without a token names nothing that the tracker can release.
    guard link.token != nil else {
      logFailure("can't drop \(claim(of: link))") { try drop(link) }
      return
    }
    do {
      if let pr = link.finalPR, link.needsSending(pr), try !send(pr, of: link, pass) { return gone(link) }
      guard case .done = try setup.steps.linkStep(.end, link, pass) else { return gone(link) }
      logLine("\(words.log): released \(claim(of: link))")
      try drop(link)
    } catch {
      failed(link, error)
    }
  }

  /// Sends the PR and records that the tracker has it. It returns false when the link is gone in the tracker.
  private func send(_ url: String, of link: ItemLink, _ pass: LinkPass) throws -> Bool {
    guard case .done = try setup.steps.linkStep(.pullRequest(url: url), link, pass) else { return false }
    logLine("\(words.log): attached \(url) to \(claim(of: link))")
    try modify(link.itemId) { $0.sentPRs.append(url) }
    return true
  }

  private func gone(_ link: ItemLink) {
    logLine("\(words.log): \(words.tracker) says \(claim(of: link)) is no longer active")
    logFailure("can't drop \(claim(of: link))") { try drop(link) }
  }

  /// Waits before the link's next call. The wait is 30 s after the first failure. Each later failure doubles it, up
  /// to 30 minutes.
  private func failed(_ link: ItemLink, _ error: Error) {
    let wait = backoffs[link.itemId].map { min($0.wait * 2, Self.longestWaitMs) } ?? Self.firstWaitMs
    backoffs[link.itemId] = Backoff(at: nowMs() + wait, wait: wait, failure: "\(error)")
    logLine("\(words.log): \(claim(of: link)) waits \(wait / 1000) s to be settled: \(error)")
  }

  /// The link as the log lines name it.
  private func claim(of link: ItemLink) -> String { "the claim of \(words.item) \(link.itemId)" }

  // MARK: Records

  /// Deletes the item's record. On `queue`, `drop` also forgets the item's failures.
  private func delete(_ link: ItemLink) throws {
    try service.queue.sync { try service.store.deleteLink(source: setup.source, item: link.itemId) }
  }

  /// Deletes the item's record and forgets its failures. It runs on `queue`.
  private func drop(_ link: ItemLink) throws {
    try delete(link)
    backoffs[link.itemId] = nil
  }

  /// Saves `new` when the stored record is still `old`, and returns whether it did.
  private func replace(_ old: ItemLink, with new: ItemLink) throws -> Bool {
    try service.queue.sync {
      guard try service.store.link(source: setup.source, item: old.itemId) == old else {
        return false
      }
      try service.store.save(link: new)
      return true
    }
  }

  /// Changes the item's stored record, when there is one.
  private func modify(_ item: String, _ change: (inout ItemLink) -> Void) throws {
    try service.queue.sync {
      guard var link = try service.store.link(source: setup.source, item: item) else { return }
      change(&link)
      try service.store.save(link: link)
    }
  }
}
