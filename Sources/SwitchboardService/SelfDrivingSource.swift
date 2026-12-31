import Foundation
import SwitchboardCore
import os

/// Self-driving's side of its item links: the checks before a session starts on a report, and the claim, attach, and
/// release calls to PostHog.
final class SelfDrivingSource: ItemLinkSource, @unchecked Sendable {
  private unowned let service: Service
  private let poller: SelfDrivingPoller
  /// The uuid of each key's owner by key and app URL. The cache keeps only reads that named an owner, because a key
  /// that PostHog lists no owner for can gain access to the organization's members later.
  private let owners = OSAllocatedUnfairLock<[OwnerKey: String]>(initialState: [:])

  private struct OwnerKey: Hashable {
    var key: String
    var appURL: String
  }

  /// How long a claim that sbd sent can take to land in PostHog. The client stops waiting after 30 s, but PostHog
  /// can still apply the claim after that, for example once a lock that it waits for frees.
  static let claimLandsMs: Int64 = 10 * 60_000

  init(service: Service, poller: SelfDrivingPoller) {
    self.service = service
    self.poller = poller
  }

  /// The engine for the source's links. A run and a start of one report share the poller's slot.
  func links() -> ItemLinks {
    ItemLinks(
      service: service,
      ItemLinks.Setup(
        source: SelfDriving.sourceId, current: { [unowned self] in self }, holdsSlot: poller.holdsActionSlot,
        session: { [unowned service] in service.sessionWorking(onReport: $0) },
        gates: "selfdriving", needsToken: true, waitsAfterFailedPR: false,
        words: ItemLinks.LinkWords(log: "self-driving", item: "report", tracker: "PostHog")))
  }

  // MARK: Start

  /// `selfdriving-start`: claims the report and starts a session on it in manual mode. It answers `heldBy` when
  /// someone else holds the report. `host` names the host that the session runs on, and without it the session runs on
  /// this Mac. Every check of this Mac or the host runs before the claim. A failure after the claim releases it, unless
  /// the host gave no answer once sbd had made the session, because claude may then run with the report's prompt.
  func start(_ args: JSON, _ links: ItemLinks) throws -> SelfDrivingStart {
    let id = args["id"]?.string ?? ""
    let target = try Target(args)
    let group = args["group"]?.string
    let takeover = args["takeoverClaimId"]?.string
    return try poller.withActionSlot(id) { s in
      try start(id: id.lowercased(), target, group: group, takeover: takeover, links, s)
    }
  }

  private func start(
    id: String, _ target: Target, group: String?, takeover: String?, _ links: ItemLinks, _ s: SelfDrivingSettings
  ) throws -> SelfDrivingStart {
    let (groupId, preset) = try service.queue.sync {
      if let session = service.sessionWorking(onReport: id) {
        throw APIError("\(service.mention(session)) already works on this report")
      }
      return (try group.map { try service.lookupGroup(["group": .string($0)]) }, service.issueSettings.startPreset)
    }
    let pass = LinkPass()
    let client = try SelfDrivingPoller.client(
      url: s.url, projectId: s.projectId, key: pass.key { try PostHogKey.read(security: s.security) })
    var detail = try SelfDrivingPoller.detail(client, id: id, s)
    guard detail.report.id.lowercased() == id else {
      throw APIError("PostHog answered report \(detail.report.id) for \(id), so sbd started nothing")
    }
    detail.report.posthogURL = SelfDriving.reportPage(detail.report, appURL: s.appURL, projectId: s.projectId)
    // The holder comes before the checkout, so a report that someone holds answers `heldBy` even without a checkout.
    let takenFrom: WorkItemHolder?
    switch try claimable(detail, takeover: takeover, client, s) {
    case .free: takenFrom = nil
    case .takeOver(let holder): takenFrom = holder
    case .held(let holder): return Self.heldBy(holder)
    }
    let branch = SelfDriving.branch(for: detail.report, prefix: service.config.branchPrefix)
    var request = NewSession(
      path: "", branch: branch, name: SelfDriving.sessionName(for: detail.report), worktree: true,
      prompt: SelfDriving.sessionPrompt(detail, preset: preset), group: groupId, manualMode: true)
    var use: SiteKey?
    defer { service.endSiteUse(use) }
    switch target {
    case .mac(let path):
      request.path = try service.worktreeCheckout(of: detail.report.validRepoSlug, path: path, branch: branch)
      // `newSession` makes the same check, but only after the claim, which a takeover takes from its holder.
      _ = try service.queue.sync { try service.codexFolderForNew(request) }
    case .host(let host):
      let site = try sharedSite(ofHost: host)
      // The use keeps sbd from closing the idle link between the checks and the start.
      use = service.beginSiteUse(site)
      request.host = host
      request.path = try worktreeCheckout(
        of: detail.report.validRepoSlug, branch: branch, group: groupId, onHost: host, at: site)
    }
    var link = ItemLink(
      source: SelfDriving.sourceId, itemId: id, server: s.url, state: .starting, createdMs: nowMs())
    link.project = s.projectId
    // The session's first saved record names the report, so a crash before the claim's record names the session
    // leaves a session that the next settle finds.
    let ref = SelfDrivingReportRef(reportId: id, url: detail.report.posthogURL)
    var unanswered: HostUnread?
    let begun = try links.begin(
      link, takeover: takenFrom, pass: pass,
      make: {
        let made = try makeSession(request, for: ref)
        unanswered = made.unanswered
        return made.session
      },
      failed: { error, released in
        // A failure after sbd saved the session's record, such as a pane that tmux didn't make, leaves the session.
        guard let left = service.queue.sync(execute: { service.sessionWorking(onReport: id).map(service.mention) })
        else { return error }
        return APIError(
          "sbd made \(left) for the report, but couldn't start it: \(error). \(released) Remove the session to start the report again"
        )
      })
    switch begun {
    case .started(let session):
      poller.refreshLater()
      if let unanswered {
        let name = service.queue.sync { service.mention(session.id) }
        throw APIError(
          "sbd made \(name) for the report and keeps the PostHog claim, but can't tell whether claude started: \(unanswered). Open the session to check that claude has its first prompt, or remove the session to release the claim"
        )
      }
      return SelfDrivingStart(started: session)
    case .heldBy(let holder):
      return Self.heldBy(holder)
    case .refused(let error):
      if (error as? SelfDrivingError)?.isClaimConflict == true,
        let holder = try SelfDrivingPoller.detail(client, id: id, s).holder
      {
        return Self.heldBy(Self.holder(holder, isYou: isKeyOwner(holder, client, s) == true))
      }
      throw error
    }
  }

  /// Makes the report's session. `unanswered` is set when the host gave no answer after sbd saved the session. Claude
  /// may then run with the report's prompt, so the claim has to stay.
  private func makeSession(
    _ request: NewSession, for ref: SelfDrivingReportRef
  ) throws -> (session: SessionSummary, unanswered: HostUnread?) {
    do {
      let session = try service.newSession(request) {
        $0.selfDrivingReport = ref
        _ = try? $0.addLink(url: ref.url, title: "PostHog report", by: .you, found: [], now: nowMs())
      }
      return (session, nil)
    } catch let unread as HostUnread {
      guard
        let made = service.queue.sync(execute: {
          service.sessionWorking(onReport: ref.reportId).map { service.summary($0) }
        })
      else { throw unread }
      return (made, unread)
    }
  }

  /// What a start may do with the report's claim.
  private enum Claimable {
    case free
    case takeOver(WorkItemHolder)
    case held(WorkItemHolder)
  }

  /// Decides from the report's holder whether the start may claim the report. `takeover` is the id of the claim that a
  /// takeover replaces, which must be the active claim of someone other than the key's owner.
  private func claimable(
    _ detail: InboxReportDetail, takeover: String?, _ client: PostHogClient, _ s: SelfDrivingSettings
  ) throws -> Claimable {
    func held(_ holder: ReportClaim) -> Claimable {
      .held(Self.holder(holder, isYou: isKeyOwner(holder, client, s) == true))
    }
    guard let takeover else {
      if detail.workState == "unclaimed" { return .free }
      if let holder = detail.holder { return held(holder) }
      throw SelfDrivingError(
        code: .other,
        message: "PostHog says the report is \(detail.workState ?? "in no known state"), so sbd didn't start a session")
    }
    guard let holder = detail.holder else {
      throw APIError("no one holds the report any more, so sbd took nothing over. Start it again")
    }
    guard holder.claimId == takeover else { return held(holder) }
    switch isKeyOwner(holder, client, s) {
    case true?:
      return .held(Self.holder(holder, isYou: true))
    case nil:
      throw APIError(
        "sbd can't tell whether you hold this report, because PostHog doesn't name the key's owner among the organization's members, so it took nothing over"
      )
    case false?:
      return .takeOver(Self.holder(holder, isYou: false))
    }
  }

  /// The machine that a start names.
  private enum Target {
    /// This Mac, in the checkout at `path`, or in the one that sbd finds for the report's repository.
    case mac(path: String?)
    /// A host of config.json, in the checkout that its `repos` name.
    case host(String)

    init(_ args: JSON) throws {
      let path = args["path"]?.string
      if let value = args["host"], value != .null, value.string == nil {
        throw APIError("host is the name of a host, not \(value.text)")
      }
      guard let host = try SessionHost.choose(named: args["host"]?.string, parent: nil, origin: .mac) else {
        self = .mac(path: path)
        return
      }
      guard path == nil else {
        throw APIError(
          "a report on \(host) starts in the checkout that the repos of \(host) name, so it takes no folder")
      }
      self = .host(host)
    }
  }

  /// The site of a host that its sessions share. A perSession host has no devbox to check before the claim.
  private func sharedSite(ofHost host: String) throws -> RemoteSite {
    guard try !service.isPerSession(host) else {
      throw APIError(
        "\(host) makes a new devbox for each session, so sbd can't check the devbox before it claims the report")
    }
    return try service.hostSite(host)
  }

  /// The host's checkout that a new worktree on `branch` starts from. It returns only when the host answered every
  /// command on one connection, and the answers show a checkout of `repository` that has neither the branch nor its
  /// worktree folder. The checks that need no answer from the host come first, because the wait for the site can start
  /// a stopped devbox.
  private func worktreeCheckout(
    of repository: String?, branch: String, group: String?, onHost host: String, at site: RemoteSite
  ) throws -> String {
    guard let repository else {
      throw APIError("the report names no repository, so sbd can't find its checkout on \(host)")
    }
    let configured = try service.configuredCheckout(
      of: repository, in: service.hostConfig(host).repos, onHost: host, hint: "Add it to those repos")
    try service.queue.sync {
      try service.refuseGroup(of: service.probeSession(parent: nil, group: group), onHost: host)
    }
    try service.awaitSiteToStart(site)
    return try site.scoped("the checkout of \(repository)") { scope in
      let folder = try service.hostCheckout(configured, of: repository, onHost: host, at: scope.site)
      guard try !service.branchOrFolderTaken(folder, branch, at: scope.site) else {
        throw APIError("branch \(branch) or its worktree exists in \(folder) on \(host)")
      }
      return folder
    }
  }

  private static func holder(_ holder: ReportClaim, isYou: Bool) -> WorkItemHolder {
    WorkItemHolder(
      name: holder.person ?? ReportHolder.unnamed, since: holder.claimedAt, isYou: isYou, claimId: holder.claimId)
  }

  private static func heldBy(_ holder: WorkItemHolder) -> SelfDrivingStart {
    SelfDrivingStart(
      heldBy: ReportHolder(name: holder.name, since: holder.since, claimId: holder.claimId, isYou: holder.isYou))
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

  // MARK: Steps

  func linkStep(_ step: LinkStep, _ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome {
    switch step {
    case .start(let takeover):
      return try claim(link, takeover: takeover, pass)
    case .reconcile:
      return try reconcile(link, pass)
    case .pullRequest(let url):
      return try underClaim(link, pass) { try $0.attach(id: link.itemId, claimId: $1, prs: [url]) }
    case .end:
      return try underClaim(link, pass) { try $0.release(id: link.itemId, claimId: $1) }
    }
  }

  /// Claims the report at the endpoint that the start read from the settings.
  private func claim(_ link: ItemLink, takeover: WorkItemHolder?, _ pass: LinkPass) throws -> LinkOutcome {
    let client = try client(link, pass)
    let answer: JSON
    do {
      answer =
        try (takeover?.claimId).map { try client.takeOver(id: link.itemId, claimId: $0) }
        ?? client.claim(id: link.itemId)
    } catch let error as SelfDrivingError where [.claimConflict, .refused, .scope].contains(error.code) {
      // PostHog refused the claim, the key, or its scopes before it wrote anything, so no claim can land later.
      throw LinkRefused(underlying: error)
    } catch {
      logLine("self-driving: the claim of report \(link.itemId) failed: \(error)")
      throw error
    }
    guard let claimed = try? holder(in: answer, client) else {
      throw APIError("PostHog's answer to the claim names no holder, so sbd started no session")
    }
    // A claim under sbd's client name without its id may be sbd's claim. The record stays for the next settle to read.
    guard claimed.claimId != nil || !claimed.isSwitchboardAgent else {
      throw APIError("PostHog's answer to the claim names sbd's claim without its id, so sbd started no session")
    }
    // PostHog can resume a claim that another actor of the key's owner made, which isn't sbd's to release.
    guard claimed.isSwitchboards else { return .heldBy(Self.holder(claimed, isYou: true)) }
    return .done(token: claimed.claimId)
  }

  /// Reads the report. Only an agent claim under sbd's client name is sbd's, and it must be the recorded claim when
  /// the record has one. Any other holder isn't sbd's. While the report shows no claim of sbd's, a record whose claim
  /// sbd never saw land stays until `claimLandsMs` after sbd wrote it, because PostHog can apply a claim or a
  /// takeover after sbd stopped waiting.
  private func reconcile(_ link: ItemLink, _ pass: LinkPass) throws -> LinkOutcome {
    let client = try checkedClient(link, pass)
    let holder = try holder(in: client.report(id: link.itemId), client)
    if link.token == nil, holder?.isSwitchboards != true, let created = link.createdMs,
      nowMs() - created < Self.claimLandsMs
    {
      throw APIError("PostHog shows no claim of sbd's on the report yet, and sbd's claim may still land")
    }
    // A claim under sbd's client name without its id may be the claim that sbd sent.
    // sbd can release that claim only by its id.
    if let holder, holder.isSwitchboardAgent, holder.claimId == nil {
      throw APIError("PostHog names sbd's claim of the report without its id")
    }
    guard let holder, holder.isSwitchboards, link.token == nil || holder.claimId == link.token else { return .gone }
    return .done(token: holder.claimId)
  }

  /// Makes a call that names the link's claim.
  private func underClaim(_ link: ItemLink, _ pass: LinkPass, _ call: (PostHogClient, String) throws -> JSON) throws
    -> LinkOutcome
  {
    guard let claimId = link.token else { throw APIError("sbd has no id of its claim of report \(link.itemId)") }
    do {
      _ = try call(checkedClient(link, pass), claimId)
      return .done()
    } catch let error as SelfDrivingError where error.isClaimGone {
      return .gone
    }
  }

  private func holder(in report: JSON, _ client: PostHogClient) throws -> ReportClaim? {
    try InboxReportDetail.parse(
      report, appURL: poller.currentSettings.appURL, projectId: client.projectId
    ).holder
  }

  /// A client for the link's endpoint. The key belongs to the configured endpoint, so a link made at another endpoint
  /// gets no client and waits.
  private func checkedClient(_ link: ItemLink, _ pass: LinkPass) throws -> PostHogClient {
    let configured = poller.currentSettings.url
    guard SelfDriving.sameEndpoint(link.server, configured) else {
      throw SelfDrivingError(
        code: .other,
        message:
          "sbd made the claim at \(link.server), and selfDriving.url is now \(configured), so it doesn't send the key there. Set selfDriving.url back to release the claim"
      )
    }
    return try client(link, pass)
  }

  /// A client for the link's endpoint and project, with the pass's key.
  private func client(_ link: ItemLink, _ pass: LinkPass) throws -> PostHogClient {
    guard let project = link.project else { throw APIError("the link of report \(link.itemId) names no project") }
    return try SelfDrivingPoller.client(
      url: link.server, projectId: project,
      key: pass.key { try PostHogKey.read(security: poller.currentSettings.security) })
  }
}
