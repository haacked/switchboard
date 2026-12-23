import Foundation
import SwitchboardCore
import os

/// The PostHog claims that sbd makes for local sessions on self-driving reports. PostHog's claims never expire, so
/// sbd keeps a record of each claim in the store until a release succeeds or PostHog says the claim is gone. Every
/// attach and release runs on `queue`, so no two of them act on one record at once. Every read and write of a record
/// runs on the state queue. A start runs on the caller's thread and writes the report's record only while it holds
/// the report's action slot, and a settle skips a `claiming` record whose slot is held. Each other change reads the
/// record again on the state queue.
final class SelfDrivingClaims: @unchecked Sendable {
  let queue = DispatchQueue(label: "sbd.selfdriving-claims")
  unowned let service: Service
  let poller: SelfDrivingPoller
  /// Each report's wait after a failed call. Only `queue` reads and writes it.
  private var backoffs: [String: Backoff] = [:]
  private var timer: DispatchSourceTimer?
  /// The uuid of each key's owner by key and app URL. The cache keeps only reads that named an owner, because a key
  /// that PostHog lists no owner for can gain access to the organization's members later.
  private let owners = OSAllocatedUnfairLock<[OwnerKey: String]>(initialState: [:])

  private struct OwnerKey: Hashable {
    var key: String
    var appURL: String
  }

  private struct Backoff {
    /// When the record may next call PostHog.
    var at: Int64
    /// The last wait. The next failure doubles it.
    var wait: Int64
    /// Why the last call failed.
    var failure: String
  }

  /// Reads the PostHog key for the calls of one settle pass.
  private typealias Key = () throws -> String

  static let firstWaitMs: Int64 = 30_000
  static let longestWaitMs: Int64 = 30 * 60_000
  /// How long a claim that sbd sent can take to land in PostHog. The client stops waiting after 30 s, but PostHog
  /// can still apply the claim after that, for example once a lock that it waits for frees.
  static let claimLandsMs: Int64 = 10 * 60_000

  init(service: Service, poller: SelfDrivingPoller) {
    self.service = service
    self.poller = poller
  }

  /// Settles the records that a crash or a failed call left, now and on a timer. The timer ticks every
  /// `pollSeconds`, at most a minute, whether or not the view shows, and 0 turns it off.
  func start() {
    kick()
    let seconds = min(poller.currentSettings.pollSeconds, 60)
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

  /// `selfdriving-wait`: waits for `queue` when sbd still has a claim of one of `sessions`. A session's deletion puts
  /// its release on `queue` before any client can see the session gone, so the wait covers that release. It doesn't
  /// wait for the retry of a release that failed. It runs off the state queue.
  func waitForReleases(of sessions: [String]) throws {
    let claims = try service.queue.sync { try service.store.selfDrivingClaims() }
    if claims.contains(where: { $0.session.map(sessions.contains) == true }) { waitForQueue() }
  }

  // MARK: Start

  /// `selfdriving-start`: claims the report and starts a session on it in manual mode. It answers `heldBy` when
  /// someone else holds the report. Every check that can fail without PostHog runs before the claim. A failure after
  /// the claim releases it.
  func start(_ args: JSON) throws -> SelfDrivingStart {
    let id = args["id"]?.string ?? ""
    let path = args["path"]?.string
    let group = args["group"]?.string
    let takeover = args["takeoverClaimId"]?.string
    return try poller.withActionSlot(id) { s in
      try start(id: id.lowercased(), path: path, group: group, takeover: takeover, s)
    }
  }

  private func start(id: String, path: String?, group: String?, takeover: String?, _ s: SelfDrivingSettings)
    throws -> SelfDrivingStart
  {
    let (groupId, preset) = try service.queue.sync {
      if let session = service.sessionWorking(onReport: id) {
        throw APIError("\(service.mention(session)) already works on this report")
      }
      return (try group.map { try service.lookupGroup(["group": .string($0)]) }, service.issueSettings.startPreset)
    }
    let client = try SelfDrivingPoller.client(s)
    func held(_ holder: ReportClaim) -> SelfDrivingStart {
      SelfDrivingStart(heldBy: Self.holder(holder, isYou: isKeyOwner(holder, client, s) == true))
    }
    var detail = try SelfDrivingPoller.detail(client, id: id, s)
    guard detail.report.id.lowercased() == id else {
      throw APIError("PostHog answered report \(detail.report.id) for \(id), so sbd started nothing")
    }
    detail.report.posthogURL = SelfDriving.reportPage(detail.report, appURL: s.appURL, projectId: s.projectId)
    // The holder comes before the checkout, so a report that someone holds answers `heldBy` even without a checkout.
    if let takeover {
      guard let holder = detail.holder else {
        throw APIError("no one holds the report any more, so sbd took nothing over. Start it again")
      }
      guard holder.claimId == takeover else { return held(holder) }
      switch isKeyOwner(holder, client, s) {
      case true?:
        return SelfDrivingStart(heldBy: Self.holder(holder, isYou: true))
      case nil:
        throw APIError(
          "sbd can't tell whether you hold this report, because PostHog doesn't name the key's owner among the organization's members, so it took nothing over"
        )
      case false?:
        break
      }
    } else if detail.workState != "unclaimed" {
      if let holder = detail.holder { return held(holder) }
      throw SelfDrivingError(
        code: .other,
        message: "PostHog says the report is \(detail.workState ?? "in no known state"), so sbd didn't start a session")
    }
    let branch = SelfDriving.branch(for: detail.report, prefix: service.config.branchPrefix)
    let repo = try service.worktreeCheckout(of: detail.report.validRepoSlug, path: path, branch: branch)
    let request = NewSession(
      path: repo, branch: branch, name: SelfDriving.sessionName(for: detail.report), worktree: true,
      prompt: SelfDriving.sessionPrompt(detail, preset: preset), group: groupId, manualMode: true)
    // `newSession` makes the same check, but only after the claim, which a takeover takes from its holder.
    _ = try service.queue.sync { try service.codexFolderForNew(request) }
    var record = SelfDrivingClaim(
      reportId: id, projectId: s.projectId, url: s.url, state: .claiming, createdMs: nowMs())
    try service.queue.sync {
      guard try service.store.selfDrivingClaim(report: id) == nil else {
        throw APIError("sbd still has to release its last claim of this report, so it didn't claim it again")
      }
      try service.store.save(claim: record)
    }
    let answer: JSON
    do {
      answer = try takeover.map { try client.takeOver(id: id, claimId: $0) } ?? client.claim(id: id)
    } catch let error as SelfDrivingError where error.isClaimConflict {
      try delete(record)
      if let holder = try SelfDrivingPoller.detail(client, id: id, s).holder { return held(holder) }
      throw error
    } catch let error as SelfDrivingError where error.code == .refused || error.code == .scope {
      // PostHog refused the key or its scopes before it wrote anything, so no claim can land later.
      try delete(record)
      throw error
    } catch {
      // PostHog may have made the claim. The record stays `claiming`, so the next settle finds out and releases it.
      logLine("self-driving: the claim of report \(id) failed: \(error)")
      kick()
      throw error
    }
    guard let claimed = (try? InboxReportDetail.parse(answer, appURL: s.appURL, projectId: s.projectId))?.holder
    else {
      kick()
      throw APIError("PostHog's answer to the claim names no holder, so sbd started no session")
    }
    // A claim under sbd's client name without its id may be sbd's claim. The record stays for the next settle to read.
    guard claimed.claimId != nil || !claimed.isSwitchboardAgent else {
      kick()
      throw APIError("PostHog's answer to the claim names sbd's claim without its id, so sbd started no session")
    }
    guard claimed.isSwitchboards else {
      // PostHog resumed a claim that another actor of the key's owner made, which isn't sbd's to release.
      try delete(record)
      return SelfDrivingStart(heldBy: Self.holder(claimed, isYou: true))
    }
    record.claimId = claimed.claimId
    try service.queue.sync { try service.store.save(claim: record) }
    logLine("self-driving: claimed report \(id) as \(claimed.claimId ?? "")")
    service.waitAtGate("hold-selfdriving-session")
    // The session's first saved record names the report, so a crash before the claim's record names the session
    // leaves a session that the next settle finds.
    let ref = SelfDrivingReportRef(reportId: id, url: detail.report.posthogURL)
    let session: SessionSummary
    do {
      session = try service.newSession(request) {
        $0.selfDrivingReport = ref
        _ = try? $0.addLink(url: ref.url, title: "PostHog report", by: .you, found: [], now: nowMs())
      }
    } catch {
      record.state = .releasing
      try? service.queue.sync { try service.store.save(claim: record) }
      let released = Self.releaseNote(settleNow(id))
      // A failure after sbd saved the session's record, such as a pane that tmux didn't make, leaves the session.
      if let left = service.queue.sync(execute: { service.sessionWorking(onReport: id).map(service.mention) }) {
        throw APIError(
          "sbd made \(left) for the report, but couldn't start it: \(error). \(released) Remove the session to start the report again"
        )
      }
      throw error
    }
    service.waitAtGate("hold-selfdriving-record")
    let removed: Bool
    do {
      // One state-queue step checks the session and saves the record, so a removal lands before or after both.
      removed = try service.queue.sync {
        let gone = service.entries[session.id] == nil
        record.session = session.id
        record.state = gone ? .releasing : .held
        try service.store.save(claim: record)
        return gone
      }
    } catch {
      // The next settle finds the session that names the report and records it.
      kick()
      throw error
    }
    if removed {
      let released = Self.releaseNote(settleNow(id))
      let name = service.queue.sync { service.mention(session.id) }
      throw APIError("\(name) was removed before its start finished. \(released)")
    }
    poller.refreshLater()
    return SelfDrivingStart(started: session)
  }

  /// What a start that failed after its claim tells the user about the release, given `settleNow`'s answer.
  private static func releaseNote(_ failure: String?) -> String {
    guard let failure else { return "sbd released the PostHog claim." }
    return "sbd couldn't release the PostHog claim yet and tries again later: \(failure)."
  }

  /// The holder as `heldBy` answers it.
  private static func holder(_ holder: ReportClaim, isYou: Bool) -> ReportHolder {
    ReportHolder(name: holder.person ?? "Someone", since: holder.claimedAt, claimId: holder.claimId, isYou: isYou)
  }

  /// Whether the holder's uuid is the uuid of the key's owner among the organization's members, or nil when sbd
  /// can't tell. PostHog's claim names a person by uuid and not by distinct id. A holder without a uuid, a failed read
  /// of the owner, and a key that PostHog lists no owner for, such as a key limited to projects, answer nil.
  private func isKeyOwner(_ holder: ReportClaim, _ client: PostHogClient, _ s: SelfDrivingSettings) -> Bool? {
    guard let person = holder.personUUID, let owner = try? keyOwnerUUID(key: client.key, appURL: s.appURL) else {
      return nil
    }
    return owner.lowercased() == person.lowercased()
  }

  /// The uuid of the key's owner, from the cache or else from PostHog.
  private func keyOwnerUUID(key: String, appURL: String) throws -> String? {
    let id = OwnerKey(key: key, appURL: appURL)
    if let cached = owners.withLock({ $0[id] }) { return cached }
    let owner = try SelfDrivingPoller.restClient(appURL: appURL, key: key).keyOwnerUUID()
    if let owner { owners.withLock { $0[id] = owner } }
    return owner
  }

  // MARK: Release

  /// `selfdriving-release`: releases the claim of the session and keeps the session. It attaches the session's PR
  /// first. A release that fails stays queued, and the error says so.
  func release(_ args: JSON) throws -> JSON {
    let (session, report) = try service.queue.sync {
      let session = try service.lookup(["session": args["session"] ?? .null])
      guard var record = try service.store.selfDrivingClaim(session: session), record.state == .held else {
        throw APIError("\(service.mention(session)) holds no PostHog claim")
      }
      record.state = .releasing
      record.finalPR = service.entries[session]?.facts.pr?.url
      try service.store.save(claim: record)
      return (session, record.reportId)
    }
    if let failure = settleNow(report) {
      throw APIError("PostHog didn't release the claim yet, and sbd tries again later: \(failure)")
    }
    return ["released": .string(report), "session": .string(session)]
  }

  /// Settles the report's record at once, whatever its backoff says. It answers nil once the record is gone, else
  /// why it stays.
  private func settleNow(_ report: String) -> String? {
    let failure = queue.sync { () -> String? in
      backoffs[report] = nil
      settle(report)
      return backoffs[report]?.failure
    }
    let left = (try? service.queue.sync { try service.store.selfDrivingClaim(report: report) != nil }) ?? true
    return left ? failure ?? "sbd hasn't sent the release yet" : nil
  }

  /// The record of the claim of a session that is about to be deleted, for the deletion's transaction to save. It
  /// marks the record for release with the session's PR. The release attaches that PR first. It answers nil when the
  /// session holds no claim or its claim is already marked for release. It runs on the state queue.
  func removalClaim(_ session: String, pr: String?) throws -> SelfDrivingClaim? {
    guard var record = try service.store.selfDrivingClaim(session: session), record.state != .releasing else {
      return nil
    }
    record.state = .releasing
    record.finalPR = pr
    return record
  }

  /// Queues the settle of the claim that a session's deletion marked for release, on `queue`.
  func releaseRemoved(_ claim: SelfDrivingClaim) {
    queue.async { [self] in settle(claim.reportId) }
  }

  /// How many claims sbd still has to release: each `releasing` record, and each `claiming` record whose report's
  /// action slot is free, so no start is still writing it. It runs on the state queue.
  func waiting() -> Int {
    let records = (try? service.store.selfDrivingClaims()) ?? []
    return records.filter {
      $0.state == .releasing || ($0.state == .claiming && !poller.holdsActionSlot($0.reportId))
    }.count
  }

  // MARK: Settling

  private enum Step {
    case none
    case reconcile(SelfDrivingClaim)
    case attach(SelfDrivingClaim, String)
    case release(SelfDrivingClaim)
  }

  /// Settles each record. The pass reads the key at most once. It runs on `queue`.
  private func settleAll() {
    let reports = service.queue.sync { ((try? service.store.selfDrivingClaims()) ?? []).map(\.reportId) }
    let key = keyOnce()
    for report in reports { settle(report, key: key) }
  }

  /// Moves the report's record one step toward its end. Without `key`, it reads the key when a call needs it. It
  /// runs on `queue`.
  private func settle(_ report: String, key: Key? = nil) {
    let due = backoffs[report].map { nowMs() >= $0.at } ?? true
    let key = key ?? keyOnce()
    switch nextStep(report, due: due) {
    case .none: break
    case .reconcile(let record): reconcile(record, key)
    case .attach(let record, let url): attach(record, url, key)
    case .release(let record): release(record, key)
    }
  }

  /// A reader that reads the key from the login Keychain on its first call, and answers each later call with the
  /// first call's key or error. A pass whose records make no call reads no key.
  private func keyOnce() -> Key {
    let security = poller.currentSettings.security
    var read: Result<String, Error>?
    return {
      let key = read ?? Result { try PostHogKey.read(security: security) }
      read = key
      return try key.get()
    }
  }

  /// What the record needs next. One state-queue step reads the record, the report's action slot, and the
  /// sessions, so a start that ends meanwhile is never read half done.
  private func nextStep(_ report: String, due: Bool) -> Step {
    service.queue.sync {
      guard var record = try? service.store.selfDrivingClaim(report: report) else { return .none }
      switch record.state {
      case .claiming:
        guard !poller.holdsActionSlot(report) else { return .none }
        // A start that made the session and stopped before it recorded the session leaves a session on the report.
        if let session = service.sessionWorking(onReport: report) {
          record.session = session
          record.state = .held
          logFailure("can't save the claim of report \(report)") { try service.store.save(claim: record) }
          return .none
        }
        return due ? .reconcile(record) : .none
      case .held:
        guard let session = record.session, let entry = service.entries[session] else {
          record.state = .releasing
          logFailure("can't save the claim of report \(report)") { try service.store.save(claim: record) }
          return due ? .release(record) : .none
        }
        guard let url = entry.facts.pr?.url, SelfDriving.isAttachablePR(url), !record.attachedPRs.contains(url) else {
          return .none
        }
        return .attach(record, url)
      case .releasing:
        return due ? .release(record) : .none
      }
    }
  }

  /// Settles a `claiming` record whose report's action slot is free, so no start is still writing it. sbd may have
  /// sent the claim, so it reads the report and releases only an agent claim under sbd's client name, which must be
  /// the recorded claim when the record has one.
  /// Any other holder isn't sbd's, so sbd drops the record without a release. A record whose claim sbd never saw land
  /// stays until `claimLandsMs` after sbd wrote it while the report shows no claim of sbd's, because PostHog can apply
  /// a claim or a takeover after sbd stopped waiting.
  private func reconcile(_ record: SelfDrivingClaim, _ key: Key) {
    do {
      let client = try client(for: record, key)
      let s = poller.currentSettings
      let holder = try InboxReportDetail.parse(
        try client.report(id: record.reportId), appURL: s.appURL, projectId: record.projectId
      ).holder
      if record.claimId == nil, holder?.isSwitchboards != true, let created = record.createdMs,
        nowMs() - created < Self.claimLandsMs
      {
        return failed(
          record, APIError("PostHog shows no claim of sbd's on the report yet, and sbd's claim may still land"))
      }
      // A claim under sbd's client name without its id may be the claim that sbd sent.
      // sbd can release that claim only by its id.
      if let holder, holder.isSwitchboardAgent, holder.claimId == nil {
        return failed(record, APIError("PostHog names sbd's claim of the report without its id"))
      }
      guard let holder, holder.isSwitchboards, record.claimId == nil || holder.claimId == record.claimId else {
        logLine("self-driving: report \(record.reportId) holds no claim of sbd's, so sbd dropped its record")
        try drop(record)
        return
      }
      var releasing = record
      releasing.claimId = holder.claimId
      releasing.state = .releasing
      guard try replace(record, with: releasing) else { return }
      release(releasing, key)
    } catch {
      failed(record, error)
    }
  }

  /// Attaches the PR of a held record's session. A failed attach waits for the next settle.
  private func attach(_ record: SelfDrivingClaim, _ url: String, _ key: Key) {
    guard let claimId = record.claimId else { return }
    do {
      try attachPR(url, record, claimId: claimId, client(for: record, key))
    } catch let error as SelfDrivingError where error.isClaimGone {
      gone(record)
    } catch {
      logLine("self-driving: the attach of \(url) to report \(record.reportId) failed: \(error)")
    }
  }

  /// Attaches the record's final PR when sbd hasn't, then releases the claim. A success, or PostHog's answer that
  /// the claim is gone, deletes the record. Any other failure keeps it for a later settle.
  private func release(_ record: SelfDrivingClaim, _ key: Key) {
    guard let claimId = record.claimId else {
      logFailure("can't drop the claim of report \(record.reportId)") { try drop(record) }
      return
    }
    do {
      let client = try client(for: record, key)
      if let pr = record.finalPR { try attachPR(pr, record, claimId: claimId, client) }
      _ = try client.release(id: record.reportId, claimId: claimId)
      logLine("self-driving: released the claim of report \(record.reportId)")
      try drop(record)
    } catch let error as SelfDrivingError where error.isClaimGone {
      gone(record)
    } catch {
      failed(record, error)
    }
  }

  /// Attaches the PR to the record's claim when PostHog takes its URL and sbd hasn't attached it yet.
  private func attachPR(_ url: String, _ record: SelfDrivingClaim, claimId: String, _ client: PostHogClient) throws {
    guard SelfDriving.isAttachablePR(url), !record.attachedPRs.contains(url) else { return }
    _ = try client.attach(id: record.reportId, claimId: claimId, prs: [url])
    logLine("self-driving: attached \(url) to the claim of report \(record.reportId)")
    try modify(record.reportId) { $0.attachedPRs.append(url) }
  }

  private func gone(_ record: SelfDrivingClaim) {
    logLine("self-driving: PostHog says the claim of report \(record.reportId) is no longer active")
    logFailure("can't drop the claim of report \(record.reportId)") { try drop(record) }
  }

  /// Waits before the record's next call. The wait is 30 s after the first failure. Each later failure doubles it,
  /// up to 30 minutes.
  private func failed(_ record: SelfDrivingClaim, _ error: Error) {
    let wait = backoffs[record.reportId].map { min($0.wait * 2, Self.longestWaitMs) } ?? Self.firstWaitMs
    backoffs[record.reportId] = Backoff(at: nowMs() + wait, wait: wait, failure: "\(error)")
    logLine("self-driving: the claim of report \(record.reportId) waits \(wait / 1000) s to be settled: \(error)")
  }

  /// A client for the record's endpoint and project, with the pass's key. The key belongs to the configured
  /// endpoint, so a record made at another endpoint gets no client and waits.
  private func client(for record: SelfDrivingClaim, _ key: Key) throws -> PostHogClient {
    let configured = poller.currentSettings.url
    guard SelfDriving.sameEndpoint(record.url, configured) else {
      throw SelfDrivingError(
        code: .other,
        message:
          "sbd made the claim at \(record.url), and selfDriving.url is now \(configured), so it doesn't send the key there. Set selfDriving.url back to release the claim"
      )
    }
    return try SelfDrivingPoller.client(url: record.url, projectId: record.projectId, key: key())
  }

  // MARK: Records

  /// Deletes the report's record. On `queue`, `drop` also forgets the report's failures.
  private func delete(_ record: SelfDrivingClaim) throws {
    try service.queue.sync { try service.store.deleteClaim(report: record.reportId) }
  }

  /// Deletes the report's record and forgets its failures. It runs on `queue`.
  private func drop(_ record: SelfDrivingClaim) throws {
    try delete(record)
    backoffs[record.reportId] = nil
  }

  /// Saves `new` when the stored record is still `old`, and returns whether it did.
  private func replace(_ old: SelfDrivingClaim, with new: SelfDrivingClaim) throws -> Bool {
    try service.queue.sync {
      guard try service.store.selfDrivingClaim(report: old.reportId) == old else {
        return false
      }
      try service.store.save(claim: new)
      return true
    }
  }

  /// Changes the report's stored record, when there is one.
  private func modify(_ report: String, _ change: (inout SelfDrivingClaim) -> Void) throws {
    try service.queue.sync {
      guard var record = try service.store.selfDrivingClaim(report: report) else { return }
      change(&record)
      try service.store.save(claim: record)
    }
  }
}
