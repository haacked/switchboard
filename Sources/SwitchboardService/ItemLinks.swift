import Foundation
import SwitchboardCore
import os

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
    /// The source as it is now, or nil when it can't run a step. The engine asks before each call, because an
    /// extension can change between two of them.
    var current: () -> (any ItemLinkSource)?
    /// The source also while the user turned it off. A guarded link's steps after its start use it, because the tracker
    /// keeps a claim until someone ends it. nil for a source that is gone, and for one that can't be off.
    var whileOff: () -> (any ItemLinkSource)? = { nil }
    /// Whether a start of the item is in flight.
    var holdsSlot: (String) -> Bool
    /// The live session that works on the item. It runs on the state queue.
    var session: (String) -> String?
    /// The part of the names of a start's gates that says which tests they are for.
    var gates: String
    /// Whether the tracker does nothing for a link without a token. A guarded link needs its token in any case.
    var needsToken: Bool
    /// Whether a PR that sbd couldn't send waits as a failed end does. Without it, each settle sends the PR again.
    var waitsAfterFailedPR: Bool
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
    /// The link is as sbd last saved it. Only an extension's link sets `took`. Self-driving's start always claims.
    case started(SessionSummary, link: ItemLink)
    case heldBy(WorkItemHolder)
    /// The start changed nothing in the tracker, and its record is gone.
    case refused(any Error)
  }

  let queue: DispatchQueue
  unowned let service: Service
  private let setup: Setup
  private var words: LinkWords { setup.words }
  /// Each item's wait after a failed call.
  private let backoffs = OSAllocatedUnfairLock<[String: Backoff]>(initialState: [:])
  /// Whether a kick is on `queue` and hasn't begun.
  private let kicked = OSAllocatedUnfairLock(initialState: false)
  private var timer: DispatchSourceTimer?
  /// How many removals of the source run now. No start begins meanwhile. The state queue guards it.
  private var removals = 0

  private struct Backoff {
    /// When the link may next call the tracker.
    var at: Int64
    /// The last wait after a failed call, which the next failure doubles. nil for a blocked link.
    var wait: Int64?
    /// Why the link waits.
    var failure: String
    /// Whether the failed call was for the link's end.
    var isOfEnd: Bool
  }

  static let firstWaitMs: Int64 = 30_000
  static let longestWaitMs: Int64 = 30 * 60_000
  /// How long a blocked link waits each time. A change of its extension ends the wait.
  static let blockedWaitMs: Int64 = 5 * 60_000
  /// How long a claim that sbd sent can take to land in the tracker. The client stops waiting after 30 s, but the
  /// tracker can still apply the claim after that, for example once a lock that it waits for frees.
  static let claimLandsMs: Int64 = 10 * 60_000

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

  /// Settles every record on `queue` without waiting. It does nothing while an earlier kick hasn't begun.
  func kick() {
    let isFirst = kicked.withLock { kicked in
      defer { kicked = true }
      return !kicked
    }
    guard isFirst else { return }
    queue.async { [self] in
      kicked.withLock { $0 = false }
      settleAll()
    }
  }

  /// Forgets every wait and settles every record on `queue` without waiting, after a change of the source. The waits go
  /// on `queue`, so a step that the change stopped leaves none.
  func retryAll() {
    queue.async { [self] in
      backoffs.withLock { $0 = [:] }
      settleAll()
    }
  }

  /// Waits for the work that `queue` holds, such as the release of a session that was just removed.
  func waitForQueue() {
    queue.sync {}
  }

  /// Waits for `queue` when sbd still has a link of one of `sessions` that needs its token. Another link's server can
  /// stall without keeping an item taken, so nothing waits for it. A session's deletion puts its release on
  /// `queue` before any client can see the session gone, so the wait covers that release. It doesn't wait for the
  /// retry of a release that failed. It runs off the state queue.
  func waitForReleases(of sessions: [String]) throws {
    let links = try service.queue.sync { try service.store.links(source: setup.source) }
    if links.contains(where: { needsToken($0) && $0.session.map(sessions.contains) == true }) { waitForQueue() }
  }

  /// Whether the tracker does nothing for this link without a token.
  private func needsToken(_ link: ItemLink) -> Bool { setup.needsToken || link.isGuarded }

  // MARK: Start

  /// Throws when sbd still has a record of an item whose id `isItem` takes, with the reason why the record stays.
  func requireNoRecord(where isItem: (_ id: String) -> Bool) throws {
    let links = try service.queue.sync { try service.store.links(source: setup.source) }
    guard let id = links.first(where: { isItem($0.itemId) })?.itemId else { return }
    let why = backoffs.withLock { $0[id]?.failure }.map { ": \($0)" } ?? ""
    throw APIError(
      "sbd still has to tell \(words.tracker) how its last session on this \(words.item) ended, and tries again on its own\(why)"
    )
  }

  /// Takes the link's item in the tracker and starts a session on it with `make`. The caller holds the item's slot. A
  /// failure after the tracker gave the item releases it. `failed` gives the error of a start whose `make` threw, from
  /// that error and what became of the release. When the source's records go during the start, the start goes on without
  /// a link and never writes its record again.
  func begin(
    _ link: ItemLink, takeover: WorkItemHolder?, pass: LinkPass, make: () throws -> SessionSummary,
    failed: (_ error: any Error, _ released: String) -> any Error
  ) throws -> Begun {
    var link = link
    let id = link.itemId
    try service.queue.sync {
      guard removals == 0 else { throw APIError("sbd is removing \(words.tracker), so it started nothing") }
      // The caller can have waited for a host since it made the link.
      link.createdMs = nowMs()
      guard try service.store.link(source: setup.source, item: id) == nil else {
        throw APIError("sbd still has to release its last claim of this \(words.item), so it didn't claim it again")
      }
      try service.store.save(link: link)
    }
    let outcome: LinkOutcome
    do {
      defer { if link.took == true { setup.current()?.refreshLater() } }
      outcome = try run(.start(takeover: takeover), &link, pass)
    } catch let error where link.took == true {
      throw APIError("\(error). \(releaseFailedStart(&link))")
    } catch let refusal as LinkRefused {
      // A stop of sbd during the renewal or the read would leave a record whose reconcile takes another Switchboard's
      // claim for its own. The record therefore goes first.
      try delete(link)
      refusal.renewSignIn?()
      if let holder = refusal.holderSource?.holder(afterRefusedStartOf: link, pass) { return .heldBy(holder) }
      return .refused(refusal.underlying)
    } catch let unknown as LinkUnknown where !link.isGuarded {
      // Only the item of a guarded link says later whether the call ran.
      try delete(link)
      throw unknown.underlying
    } catch {
      // The tracker may have given the item. The record stays `starting`, so the next settle finds out and releases
      // it.
      kick()
      throw error
    }
    switch outcome {
    case .done(let token):
      if let token { link.token = token }
    case .heldBy(let holder):
      try delete(link)
      return .heldBy(holder)
    case .gone, .left, .partly:
      try delete(link)
      return .refused(APIError("\(words.tracker) no longer has the \(words.item), so sbd started no session"))
    }
    try service.queue.sync { _ = try saveStored(link) }
    logLine("\(words.log): claimed \(words.item) \(id)\(link.token.map { " as \($0)" } ?? "")")
    service.waitAtGate("hold-\(setup.gates)-session")
    let session: SessionSummary
    do {
      session = try make()
    } catch {
      throw failed(error, releaseFailedStart(&link))
    }
    service.waitAtGate("hold-\(setup.gates)-record")
    let (removed, isLinked): (Bool, Bool)
    do {
      // One state-queue step checks the session and saves the record, so a removal lands before or after both.
      (removed, isLinked) = try service.queue.sync {
        let gone = service.entries[session.id] == nil
        link.session = session.id
        if gone { link.finish(with: nil) } else { link.state = .held }
        return (gone, try saveStored(link))
      }
    } catch {
      // The next settle finds the session that names the item and records it.
      kick()
      throw error
    }
    if removed {
      let released = isLinked ? releaseNote(settleNow(link)) : unlinkedNote
      let name = service.queue.sync { service.mention(session.id) }
      throw APIError("\(name) was removed before its start finished. \(released)")
    }
    return .started(session, link: link)
  }

  /// Ends the link of a start that failed after the tracker gave the item, and returns what became of the release.
  private func releaseFailedStart(_ link: inout ItemLink) -> String {
    link.finish(with: nil)
    let isLinked = (try? service.queue.sync { try saveStored(link) }) ?? true
    return isLinked ? releaseNote(settleNow(link)) : unlinkedNote
  }

  /// What a start that failed after its record went tells the user.
  private var unlinkedNote: String {
    "\(words.tracker) was removed during the start, so sbd left the \(words.item) as it is there."
  }

  /// What became of a release, for the user.
  private func releaseNote(_ settled: Settled) -> String {
    switch settled {
    case .released: "sbd released the \(words.tracker) claim."
    case .settledEarlier: "sbd already ended the \(words.tracker) claim, and its log says how."
    case .left(let why): "sbd left the \(words.item) as it is in \(words.tracker): \(why)."
    case .waits(let why): "sbd couldn't release the \(words.tracker) claim yet and tries again later: \(why)."
    }
  }

  // MARK: Release

  /// Ends the link of the session that the request names and keeps the session. It sends the session's PR first. A
  /// release that fails stays queued, and the error says so. The answer has a `note` when the item can still read as
  /// taken in the tracker.
  func release(_ args: JSON) throws -> JSON {
    let (session, link) = try service.queue.sync {
      let session = try service.lookup(["session": args["session"] ?? .null])
      guard var link = try service.store.link(session: session), link.source == setup.source, link.state == .held else {
        throw APIError("\(service.mention(session)) holds no \(words.tracker) claim")
      }
      link.finish(with: service.entries[session]?.facts.pr)
      try service.store.save(link: link)
      return (session, link)
    }
    var answer: [String: JSON] = ["released": .string(link.itemId), "session": .string(session)]
    let settled = settleNow(link)
    switch settled {
    case .released: break
    case .settledEarlier, .left: answer["note"] = .string(releaseNote(settled))
    case .waits(let failure):
      throw APIError("\(words.tracker) didn't release the claim yet, and sbd tries again later: \(failure)")
    }
    return .object(answer)
  }

  /// What became of a link that sbd tried to end.
  private enum Settled {
    case released
    /// Another settle ended the link first, and it either released the item or left it as it is.
    case settledEarlier
    /// The record is gone, and the item stays as it is in the tracker. The text says why.
    case left(String)
    /// The record stays for a later settle. The text says why.
    case waits(String)
  }

  /// Settles the link's record at once, whatever wait it had before its end. The caller marked it as ending, or removes
  /// the source.
  private func settleNow(_ link: ItemLink) -> Settled {
    let item = link.itemId
    func stays() -> Bool {
      (try? service.queue.sync { try service.store.link(source: setup.source, item: item) != nil }) ?? true
    }
    let (existed, why, failure) = queue.sync { () -> (Bool, String?, String?) in
      let existed = stays()
      clearWaitFromBeforeEnd(item)
      let why = settle(item, LinkPass())
      return (existed, why, backoffs.withLock { $0[item]?.failure })
    }
    if stays() { return .waits(failure ?? "sbd hasn't sent the release yet") }
    // Only a source that can leave an item as it is needs the difference.
    if !existed, !needsToken(link) { return .settledEarlier }
    return why.map(Settled.left) ?? .released
  }

  /// The link of a session that is about to be deleted, for the deletion's transaction to save. It marks the link as
  /// ending with the session's PR. The release sends that PR first. It answers nil when the link is already ending.
  func removalLink(_ link: ItemLink, pr: PullRequest?) -> ItemLink? {
    guard link.state != .ending else { return nil }
    var link = link
    link.finish(with: pr)
    return link
  }

  /// Queues the settle of the link that a session's deletion marked as ending, on `queue`. A PR that waits after a
  /// failure doesn't hold up the end.
  func releaseRemoved(_ link: ItemLink) {
    queue.async { [self] in
      if setup.waitsAfterFailedPR { clearWaitFromBeforeEnd(link.itemId) }
      settle(link.itemId, LinkPass())
    }
  }

  /// How many items sbd still has to release: each `ending` link, and each `starting` link whose item's slot is
  /// free, so no start is still writing it. It runs on the state queue.
  func waiting() -> Int {
    let links = (try? service.store.links(source: setup.source)) ?? []
    return links.filter {
      $0.state == .ending || ($0.state == .starting && !setup.holdsSlot($0.itemId))
    }.count
  }

  // MARK: The source's removal

  /// Runs `remove` while no start of the source begins. Before that, it tries once to end every guarded link, because
  /// the tracker keeps a claim until someone ends it. After `seconds`, it begins no other end. `remaining` is the number
  /// of guarded links that still have a record, the one of a start in flight included. It can't grow during `remove`,
  /// because `begin` saves no record meanwhile.
  func whileRemoving<T>(tryingFor seconds: Double, _ remove: (_ remaining: Int) throws -> T) throws -> T {
    service.queue.sync { removals += 1 }
    defer { service.queue.sync { removals -= 1 } }
    let links = try service.queue.sync {
      try guardedLinks().map { link in
        guard link.state == .held else { return link }
        var link = link
        link.finish(with: link.session.flatMap { service.entries[$0]?.facts.pr })
        try service.store.save(link: link)
        return link
      }
    }
    let deadline = DispatchTime.now() + seconds
    for link in links where DispatchTime.now() < deadline {
      queue.sync { clearBackoff(link.itemId) }
      _ = settleNow(link)
    }
    return try remove(service.queue.sync { try guardedLinks().count })
  }

  /// It runs on the state queue.
  private func guardedLinks() throws -> [ItemLink] {
    try service.store.links(source: setup.source).filter(\.isGuarded)
  }

  // MARK: Settling

  private enum Next {
    case none
    case reconcile(ItemLink)
    case sendPR(ItemLink, String)
    case release(ItemLink)
  }

  /// Settles each record that needs something, in one pass. One state-queue step finds them, because the tick calls
  /// this every second and most records need nothing. It runs on `queue`.
  private func settleAll() {
    let items = service.queue.sync {
      ((try? service.store.links(source: setup.source)) ?? []).filter {
        if case .none = next(for: $0, due: isDue($0.itemId)) { false } else { true }
      }.map(\.itemId)
    }
    guard !items.isEmpty else { return }
    let pass = LinkPass()
    for item in items {
      // A removal settles the guarded links itself within its time limit, and a later pass settles the rest.
      guard service.queue.sync(execute: { removals == 0 }) else { return }
      settle(item, pass)
    }
  }

  /// Moves the item's record one step toward its end. When that ends the link without a release, it returns why the item
  /// stays as it is in the tracker. It runs on `queue`.
  @discardableResult
  private func settle(_ item: String, _ pass: LinkPass) -> String? {
    let due = isDue(item)
    // One state-queue step reads the record, the item's slot, and the sessions, so a start that ends meanwhile is never
    // read half done.
    let step = service.queue.sync {
      (try? service.store.link(source: setup.source, item: item)).map { next(for: $0, due: due) } ?? .none
    }
    switch step {
    case .none: return nil
    case .reconcile(let link): return reconcile(link, pass)
    case .sendPR(let link, let url):
      sendPR(url, of: link, pass)
      return nil
    case .release(let link): return release(link, pass)
    }
  }

  private func isDue(_ item: String) -> Bool {
    backoffs.withLock { $0[item] }.map { nowMs() >= $0.at } ?? true
  }

  /// What the record needs next. It saves a record that the sessions show to be out of date. It runs on the state queue.
  private func next(for link: ItemLink, due: Bool) -> Next {
    var link = link
    switch link.state {
    case .starting:
      guard !setup.holdsSlot(link.itemId) else { return .none }
      // A start that made the session and stopped before it recorded the session leaves a session on the item.
      if let session = setup.session(link.itemId) {
        link.session = session
        link.state = .held
        logFailure("can't save \(claim(of: link))") { try service.store.save(link: link) }
        return .none
      }
      return due ? .reconcile(link) : .none
    case .held:
      guard let session = link.session, let entry = service.entries[session] else {
        link.finish(with: nil)
        logFailure("can't save \(claim(of: link))") { try service.store.save(link: link) }
        return due ? .release(link) : .none
      }
      guard let url = entry.facts.pr?.url, link.needsSending(url), due || !setup.waitsAfterFailedPR
      else { return .none }
      return .sendPR(link, url)
    case .ending:
      return due ? .release(link) : .none
    }
  }

  /// Settles a `starting` record whose item's slot is free, so no start is still writing it. sbd may have sent the
  /// start, so it asks the source, and it releases the item only when the source says that sbd's start holds it.
  private func reconcile(_ link: ItemLink, _ pass: LinkPass) -> String? {
    do {
      var ending = link
      switch try run(.reconcile, &ending, pass) {
      case .done(let token):
        ending.token = token
      case .left(let why):
        return leave(link, why)
      case .gone, .heldBy, .partly:
        logLine("\(words.log): \(words.item) \(link.itemId) holds no claim of sbd's, so sbd dropped its record")
        try drop(link)
        return nil
      }
      ending.finish(with: nil)
      guard try replace(link, with: ending) else { return nil }
      return release(ending, pass)
    } catch {
      failed(link, error)
      return nil
    }
  }

  /// Sends the PR of a held link's session.
  private func sendPR(_ url: String, of link: ItemLink, _ pass: LinkPass) {
    guard link.token != nil || !needsToken(link) else { return }
    var link = link
    do {
      guard try send(url, of: &link, pass) else { return gone(link) }
      if setup.waitsAfterFailedPR { clearBackoff(link.itemId) }
    } catch {
      if setup.waitsAfterFailedPR { return failed(link, error) }
      logLine("\(words.log): the attach of \(url) to \(words.item) \(link.itemId) failed: \(error)")
    }
  }

  /// Sends the link's final PR when sbd hasn't, then ends the link. A success, or the tracker's answer that the link
  /// is gone, deletes the record. Any other failure keeps it for a later settle. When sbd leaves the item as it is, it
  /// returns why.
  private func release(_ link: ItemLink, _ pass: LinkPass) -> String? {
    var link = link
    // A record without a token names nothing that the tracker can release.
    guard link.token != nil || !needsToken(link) else {
      logFailure("can't drop \(claim(of: link))") { try drop(link) }
      return nil
    }
    do {
      if let pr = link.finalPR, link.needsSending(pr) {
        do {
          guard try send(pr, of: &link, pass) else {
            gone(link)
            return nil
          }
        } catch let refusal as LinkRefused {
          // A refused PR must not keep the item taken, and a retry of the end must not send it again.
          logLine("\(words.log): \(words.tracker) refused \(pr) for \(claim(of: link)): \(refusal)")
          try setSent(pr, &link)
        }
      }
      switch try run(.end(link.end ?? .withoutPullRequest), &link, pass) {
      case .done:
        logLine("\(words.log): released \(claim(of: link))")
        setup.current()?.refreshLater()
        try drop(link)
      case .left(let why): return leave(link, why)
      case .gone, .heldBy, .partly: gone(link)
      }
    } catch {
      failed(link, error)
    }
    return nil
  }

  /// Sends the PR, or skips it when the source has no call for it, and records that sbd doesn't send it again. It
  /// returns false when the link is gone in the tracker.
  private func send(_ url: String, of link: inout ItemLink, _ pass: LinkPass) throws -> Bool {
    switch try run(.pullRequest(url: url), &link, pass) {
    case .done:
      logLine("\(words.log): attached \(url) to \(claim(of: link))")
      setup.current()?.refreshLater()
    case .left(let why): logLine("\(words.log): sbd skipped \(url) for \(claim(of: link)): \(why)")
    case .gone, .heldBy, .partly: return false
    }
    try setSent(url, &link)
    return true
  }

  private func setSent(_ url: String, _ link: inout ItemLink) throws {
    try update(&link) {
      $0.sentPRs.append(url)
      $0.progress = nil
    }
  }

  private func gone(_ link: ItemLink) {
    logLine("\(words.log): \(words.tracker) says \(claim(of: link)) is no longer active")
    logFailure("can't drop \(claim(of: link))") { try drop(link) }
  }

  /// Drops the record of an item that stays as it is in the tracker, and returns `why`.
  private func leave(_ link: ItemLink, _ why: String) -> String {
    logLine("\(words.log): sbd left \(words.item) \(link.itemId) as it is: \(why)")
    logFailure("can't drop \(claim(of: link))") { try drop(link) }
    return why
  }

  /// Waits before the link's next call. The wait is 30 s after the first failure. Each later failure doubles it, up
  /// to 30 minutes. A blocked link sent nothing, so it waits 5 minutes each time.
  private func failed(_ link: ItemLink, _ error: Error) {
    let wait = backoffs.withLock { backoffs in
      let isBlocked = error is LinkBlocked
      let next = backoffs[link.itemId]?.wait.map { min($0 * 2, Self.longestWaitMs) } ?? Self.firstWaitMs
      let wait = isBlocked ? Self.blockedWaitMs : next
      backoffs[link.itemId] = Backoff(
        at: nowMs() + wait, wait: isBlocked ? nil : wait, failure: "\(error)", isOfEnd: link.state == .ending)
      return wait
    }
    logLine("\(words.log): \(claim(of: link)) waits \(wait / 1000) s to be settled: \(error)")
  }

  private func clearBackoff(_ item: String) { backoffs.withLock { $0[item] = nil } }

  /// Forgets a wait that a call before the link's end set. A tick's settle can make the end's calls before the settle
  /// that the end queued runs. That wait stays, or the second settle would repeat a call that just failed.
  private func clearWaitFromBeforeEnd(_ item: String) {
    backoffs.withLock { if $0[item]?.isOfEnd == false { $0[item] = nil } }
  }

  // MARK: Steps

  /// Runs every call of the step that is left. It resolves the source before each one. The record says that the call's
  /// result is unknown before sbd sends it, so a crash during the call leaves that in the record. When the record is
  /// gone, sbd makes no further call for it.
  private func run(_ step: LinkStep, _ link: inout ItemLink, _ pass: LinkPass) throws -> LinkOutcome {
    while true {
      guard let source = source(for: step, link) else {
        let off = LinkBlocked(why: "\(words.tracker) is off or removed, or sbd can't load it")
        if case .start = step { throw stopped(link, off) }
        throw off
      }
      guard let at = source.progress(of: step, link) else { return try source.linkStep(step, link, pass) }
      let before = link.progress
      var sending = at
      sending.unsure = true
      // Only the stored record changes. The source reads `unsure` in `link` as the result of the try before this one.
      guard try modify(link, { $0.progress = sending }) else {
        let why = "\(words.tracker) was removed meanwhile"
        if case .start = step { throw stopped(link, LinkBlocked(why: why)) }
        return .left(why)
      }
      let outcome: LinkOutcome
      do {
        outcome = try source.linkStep(step, link, pass)
      } catch {
        if !(error is LinkUnknown) {
          logFailure("can't save \(claim(of: link))") { _ = try modify(link) { $0.progress = before } }
        }
        throw error
      }
      switch outcome {
      case .partly(let token):
        let mark = markAfterStart(step, link, pass)
        try update(&link) {
          $0.progress = at
          $0.progress?.done += 1
          $0.progress?.unsure = false
          $0.recordStart(step, token, mark)
        }
      case .done(let token):
        link.progress = nil
        link.recordStart(step, token, markAfterStart(step, link, pass))
        return outcome
      case .heldBy, .gone, .left: return outcome
      }
    }
  }

  private func source(for step: LinkStep, _ link: ItemLink) -> (any ItemLinkSource)? {
    if let source = setup.current() { return source }
    if case .start = step { return nil }
    return link.isGuarded ? setup.whileOff() : nil
  }

  /// The error of a start whose next call can't run. Without a call that worked, the start changed nothing.
  private func stopped(_ link: ItemLink, _ why: LinkBlocked) -> any Error {
    link.took == true ? APIError("only part of the start ran, because \(why)") : LinkRefused(underlying: why)
  }

  /// How the item reads after a call of a start. It resolves the source again, because the call took time.
  private func markAfterStart(_ step: LinkStep, _ link: ItemLink, _ pass: LinkPass) -> String? {
    guard case .start = step else { return nil }
    return setup.current()?.markAfterStart(link, pass)
  }

  /// The link as the log lines name it.
  private func claim(of link: ItemLink) -> String { "the claim of \(words.item) \(link.itemId)" }

  // MARK: Records

  /// The stored record of the link, or nil when it is gone. An extension that was removed and added again can have a new
  /// record of the item. It runs on the state queue.
  private func stored(_ link: ItemLink) throws -> ItemLink? {
    let stored = try service.store.link(source: setup.source, item: link.itemId)
    return stored?.createdMs == link.createdMs ? stored : nil
  }

  /// Saves the link over its stored record, and returns whether there was one. It runs on the state queue.
  private func saveStored(_ link: ItemLink) throws -> Bool {
    guard try stored(link) != nil else { return false }
    try service.store.save(link: link)
    return true
  }

  /// Deletes the link's record. `drop` also forgets the item's failures.
  private func delete(_ link: ItemLink) throws {
    try service.queue.sync {
      if try stored(link) != nil { try service.store.deleteLink(source: setup.source, item: link.itemId) }
    }
  }

  /// Deletes the item's record and forgets its failures.
  private func drop(_ link: ItemLink) throws {
    try delete(link)
    clearBackoff(link.itemId)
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

  /// Makes the change in `link` and in the item's stored record.
  private func update(_ link: inout ItemLink, _ change: (inout ItemLink) -> Void) throws {
    change(&link)
    _ = try modify(link, change)
  }

  /// Changes the link's stored record, and returns whether there is one.
  private func modify(_ link: ItemLink, _ change: (inout ItemLink) -> Void) throws -> Bool {
    try service.queue.sync {
      guard var link = try stored(link) else { return false }
      change(&link)
      try service.store.save(link: link)
      return true
    }
  }
}

extension ItemLink {
  /// Records a start call that worked. It changes nothing for another step.
  fileprivate mutating func recordStart(_ step: LinkStep, _ token: String?, _ mark: String?) {
    guard case .start = step else { return }
    took = true
    if let token { self.token = token }
    // An older mark can't stand in for one that sbd couldn't read, because this call can have changed the item.
    self.mark = mark
  }
}
