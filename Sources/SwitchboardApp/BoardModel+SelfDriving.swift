import AppKit
import SwitchboardCore

/// The action on a report, Run in PostHog or Start Session, as the detail pane's footer shows it.
enum ReportAction: Equatable {
  enum Kind: Equatable {
    case run
    case start
    /// A start that takes over the claim with this id.
    case takeover(String)
  }

  /// The run or the start is on its way to sbd. Both buttons ignore clicks until sbd answers.
  case starting(Kind)
  /// PostHog made the task. A set `runError` means its run did not start.
  case ran(SelfDrivingRun)
  /// sbd claimed the report and started the session.
  case sessionStarted(id: String, name: String)
  /// sbd claimed nothing, because someone holds the report.
  case held(ReportHolder)
  /// sbd or PostHog refused the action, with the reason. A failed run may still have made a task, so the app never
  /// sends it again on its own. Run shows again only after a fresh read of the report says that no one has claimed it.
  case failed(Kind, String)

  /// What the footer says under the buttons in red, or nil for an action that is on its way or went through.
  var message: String? {
    switch self {
    case .starting, .sessionStarted, .held: nil
    case .ran(let run): run.runError.map { "The task exists but its run did not start: \($0)" }
    case .failed(_, let reason): reason
    }
  }

  /// What VoiceOver announces when the action changes: the refusal, the started session, or the holder.
  func announcement(now: Int64) -> String? {
    switch self {
    case .sessionStarted(_, let name): "Started \(name)"
    case .held(let holder): SelfDrivingView.holderLine(holder, now: now)
    case .starting, .ran, .failed: message
    }
  }

  /// Whether the report has no action on its way or done, so Run and Start may send.
  var allowsAction: Bool {
    switch self {
    case .starting, .ran, .sessionStarted: false
    case .held, .failed: true
    }
  }
}

/// Where a report's session starts.
enum ReportTarget: Equatable {
  /// This Mac, in a worktree of the checkout in `folder`. Without a folder, sbd finds the repository's checkout.
  case mac(folder: String?)
  /// The devbox of the host with this name, in the checkout that the host's `repos` name.
  case devbox(host: String)
}

/// A devbox that a report's Start menu offers.
struct ReportDevbox: Equatable {
  let host: String
  let title: String
  /// Why the report can't start there, or nil when it can.
  let refusal: String?

  /// One choice for each hogli host that its sessions share. A perSession host makes the devbox during the start, so
  /// sbd can't check it before it claims the report.
  static func choices(for report: InboxReport, hosts: [HostStatus]) -> [ReportDevbox] {
    let shared = NewSessionView.Form.usable(hosts).filter {
      $0.kind == HostKind.hogli.rawValue && $0.layout == HostLayout.shared.rawValue
    }
    return shared.sorted { $0.name < $1.name }.map { host in
      ReportDevbox(
        host: host.name, title: shared.count == 1 ? "Start on Devbox" : "Start on \(host.name)",
        refusal: refusal(report, on: host))
    }
  }

  private static func refusal(_ report: InboxReport, on host: HostStatus) -> String? {
    guard let repository = report.validRepoSlug else { return "The report names no repository." }
    guard host.repos?.keys.contains(where: { Dependencies.sameRepo($0, repository) }) != true else { return nil }
    return "\(host.name) has no checkout of \(repository). Add it to its repos in config.json."
  }
}

extension BoardModel {
  /// The shown P0 and P1 reports, which the list header counts in red.
  var urgentReportCount: Int { shownReports.filter { $0.priority == "P0" || $0.priority == "P1" }.count }

  /// The focused report while the list shows it, else the first row. A report whose action started or failed stays
  /// current while it keeps the focus, even after a list refresh drops it.
  var currentReport: InboxReport? {
    if let id = reportFocus {
      if let report = shownReports.first(where: { $0.id == id }) { return report }
      if let kept = keptReports[id] { return kept }
    }
    return shownReports.first
  }

  func moveReport(by step: Int, wrap: Bool = true) {
    guard let next = ListStep.step(shownReports.map(\.id), from: currentReport?.id, by: step, wrap: wrap) else {
      return
    }
    reportFocus = next
    reportJumps += 1
  }

  /// Publishes sbd's answer when it differs from the one shown. An answer that hides the main view moves it to the
  /// Inbox, and a selected session stays selected.
  func apply(selfDrivingList list: SelfDrivingList) {
    if selfDrivingList != list {
      selfDrivingList = list
      rereadClaimedDetails(of: list.reports)
    }
    leaveHiddenMainView()
  }

  /// Reads the list off the main thread. sbd reads PostHog first when its last read is older than `seconds`.
  func refreshSelfDriving(olderThan seconds: Int) {
    let send = send
    selfDrivingWork.async {
      let reply = try? send("selfdriving-refresh", ["maxAgeSeconds": .number(Double(seconds))])
      let list = reply.flatMap { try? JSONCoding.convert($0, to: SelfDrivingList.self) }
      Task { @MainActor in if let list { self.apply(selfDrivingList: list) } }
    }
  }

  /// Reads the report's detail from PostHog through sbd into `reportDetails`, unless the detail has loaded or a read
  /// of it is on its way. A refused read is tried again on the next call.
  func loadReport(_ id: String) {
    if case .success = reportDetails[id] { return }
    guard loadingReports.insert(id).inserted else { return }
    readReport(id)
  }

  /// Reads the report's detail again, even when it has loaded or a read of it is on its way. Run hides until this
  /// read's answer lands, and the answer of an earlier read is dropped. A refusal replaces the earlier detail, so Run
  /// stays hidden when the read fails.
  func reloadReport(_ id: String) {
    loadingReports.insert(id)
    readReport(id)
  }

  /// Reads again each listed report whose loaded detail says that someone holds it, or whose last read failed. The
  /// list holds only the reports that PostHog says no one holds, so such a detail is older than the list. A report
  /// whose read is on its way waits for the answer, which is older than the list too.
  private func rereadClaimedDetails(of reports: [InboxReport]) {
    for report in reports {
      if loadingReports.contains(report.id) {
        listedDuringRead.insert(report.id)
      } else {
        rereadClaimedDetail(of: report.id)
      }
    }
  }

  private func rereadClaimedDetail(of id: String) {
    switch reportDetails[id] {
    case .success(let detail) where detail.workState == "unclaimed": break
    case nil: break
    default: reloadReport(id)
    }
  }

  private func readReport(_ id: String) {
    let read = (reportReads[id] ?? 0) + 1
    reportReads[id] = read
    let send = send
    reportWork.async {
      let result: Result<InboxReportDetail, APIError>
      do {
        let reply = try send("selfdriving-report", ["id": .string(id)])
        result = .success(try JSONCoding.convert(reply, to: InboxReportDetail.self))
      } catch {
        result = .failure(APIError("\(error)"))
      }
      Task { @MainActor in
        // A later read is on its way, and this answer is older than the request that started it.
        guard self.reportReads[id] == read else { return }
        self.loadingReports.remove(id)
        self.reportDetails[id] = result
        if case .success(let detail) = result, detail.workState == "unclaimed" { self.forgetHolder(of: id) }
        if self.listedDuringRead.remove(id) != nil { self.rereadClaimedDetail(of: id) }
      }
    }
  }

  /// A read that says no one holds the report ends sbd's `heldBy` answer and a takeover's refusal, so the footer
  /// names no former holder. A takeover refused for a missing checkout becomes a refused start, so Clone and Choose
  /// Folder start the report without a takeover.
  private func forgetHolder(of id: String) {
    switch reportActions[id] {
    case .held: reportActions[id] = nil
    case .failed(.takeover, let reason): reportActions[id] = .failed(.start, reason)
    default: break
    }
  }

  /// Whether the report's detail has loaded, no read of it is on its way, and PostHog says that no one has claimed it.
  /// It answers false when `work_state` is missing or unknown. `showsStart` adds the action checks and decides
  /// whether the footer offers Start and Run.
  func showsRun(for id: String) -> Bool {
    guard !loadingReports.contains(id), case .success(let detail) = reportDetails[id] else { return false }
    return detail.workState == "unclaimed"
  }

  /// Starts PostHog's cloud agent run on the report. It sends one `selfdriving-run` and never sends it again: a
  /// click while the run is on its way, or after it started, does nothing. The footer's Open run button opens the
  /// task.
  func runReport(_ report: InboxReport) {
    let id = report.id
    guard showsStart(for: id) else { return }
    begin(.run, on: report)
    perform(
      "selfdriving-run", ["id": .string(id)], on: selfDrivingWork,
      then: { reply in
        guard let run = try? JSONCoding.convert(reply, to: SelfDrivingRun.self) else {
          self.failRun(
            id, "sbd's answer to the run isn't a run, so the run may have started. Check the report in PostHog")
          return
        }
        self.reportActions[id] = .ran(run)
        self.refreshSelfDriving(olderThan: 0)
      },
      failed: { self.failRun(id, "\($0)") })
  }

  /// Whether the footer offers Start and Run: the detail says unclaimed, no action is on its way or done, and no
  /// session works on the report.
  func showsStart(for id: String) -> Bool { showsRun(for: id) && mayAct(on: id) }

  /// Whether neither Run nor Start of the report is on its way or done, and no session works on it.
  private func mayAct(on id: String) -> Bool {
    reportSession(for: id) == nil && (reportActions[id]?.allowsAction ?? true)
  }

  /// Keeps the report in the pane and marks its action as on its way.
  private func begin(_ kind: ReportAction.Kind, on report: InboxReport) {
    reportFocus = report.id
    keptReports[report.id] = report
    reportActions[report.id] = .starting(kind)
  }

  /// The session that Open Session selects: one that the app lists, else the one that this app's start made.
  func openSession(for id: String) -> String? {
    if let listed = reportSession(for: id) { return listed.id }
    if case .sessionStarted(let session, _) = reportActions[id] { return session }
    return nil
  }

  /// The sessions that this app's starts made, which the next `ls` must list unless sbd removed them.
  var startedReportSessions: Set<String> {
    Set(
      reportActions.values.compactMap { action -> String? in
        guard case .sessionStarted(let session, _) = action else { return nil }
        return session
      })
  }

  /// Drops the action of each report whose started session sbd removed, and reads the report again, so Start shows
  /// only once a fresh read says that no one holds the report. A session is removed when the app listed it and
  /// `list` no longer holds it, or when `removed`, the answer of `removed-ls`, names it. A started session that
  /// neither says is gone keeps its action, because the app can't tell it from one that sbd has not listed yet.
  func forgetStartsOfRemovedSessions(keeping list: [SessionSummary], removed: [RemovedSession]?) {
    let gone = Set(allSessions.map(\.id)).subtracting(list.map(\.id)).union((removed ?? []).map(\.id))
    for (id, action) in reportActions {
      guard case .sessionStarted(let session, _) = action, gone.contains(session) else { continue }
      reportActions[id] = nil
      reloadReport(id)
    }
  }

  /// The session that works on the report, live or stopped, by the report's id in any case, as sbd's
  /// `sessionWorking(onReport:)` finds it.
  func reportSession(for id: String) -> SessionSummary? {
    allSessions.first { $0.selfDrivingReport?.matches(id) == true }
  }

  /// Whether Start needs a folder from the user: the report has no `validRepoSlug`, as sbd reads it.
  func reportNeedsFolder(_ report: InboxReport) -> Bool { report.validRepoSlug == nil }

  /// The project that Start uses for the report: the user's pick, else the group that holds the most sessions in the
  /// report's repository. A report without a usable slug has no default.
  func reportGroup(_ report: InboxReport) -> String? {
    reportGroupPicks[report.id]
      ?? report.validRepoSlug.flatMap { KnownRepos.preferredGroup(repository: $0, sessions: allSessions) }
  }

  /// The holder line under the footer's buttons: sbd's `heldBy` answer, else the person whose claim the loaded detail
  /// names when the detail says that someone works on the report, else the holder of a refused takeover. The Take Over
  /// button sits in this line, so every holder that `takeoverHolder` answers has a line.
  func reportHolderLine(for id: String, now: Int64) -> String? {
    if case .held(let holder) = reportActions[id] { return SelfDrivingView.holderLine(holder, now: now) }
    return (detailHolder(of: id) ?? takeoverHolder(for: id)).map { SelfDrivingView.holderLine($0, now: now) }
  }

  /// The claim that the loaded detail names when the detail says that someone works on the report.
  private func detailClaim(of id: String) -> ReportClaim? {
    guard case .success(let detail) = reportDetails[id], detail.workState != "unclaimed" else { return nil }
    return detail.holder
  }

  /// The person whose claim the loaded detail names when the detail says that someone works on the report.
  private func detailHolder(of id: String) -> ReportHolder? {
    guard let claim = detailClaim(of: id), let name = claim.person else { return nil }
    return ReportHolder(name: name, since: claim.claimedAt, claimId: claim.claimId, isYou: false)
  }

  /// The confirmation's Take Over button: takes the report over from the holder that the pane shows. It goes
  /// where the report's last start went. A report that names no repository asks `chooseFolder` for the folder when no
  /// earlier start of it named a target, because sbd needs it for every start on this Mac.
  func confirmTakeover(of report: InboxReport, chooseFolder: () -> String?) {
    confirmingTakeover = nil
    guard let claim = takeoverHolder(for: report.id)?.claimId else { return }
    var target: ReportTarget?
    if reportNeedsFolder(report), reportTargets[report.id] == nil {
      guard let chosen = chooseFolder() else { return }
      target = .mac(folder: chosen)
    }
    startReportSession(report, on: target, takeoverClaimId: claim)
  }

  /// The confirmation's Cancel button, which sends nothing.
  func cancelTakeover() { confirmingTakeover = nil }

  /// The person that Take Over takes the report from, or nil when the pane doesn't offer it. sbd answered that this
  /// person holds the report, and PostHog named the claim, which a takeover must send. After a refused takeover, a
  /// fresh read must still name the same claim. Its holder gets the name that sbd gives a claim without a person,
  /// because sbd offers that claim's takeover too. A missing checkout offers Clone and Choose Folder instead.
  func takeoverHolder(for id: String) -> ReportHolder? {
    switch reportActions[id] {
    case .held(let holder):
      return !holder.isYou && holder.claimId?.isEmpty == false ? holder : nil
    case .failed(.takeover(let refused), _):
      guard failedTakeover(of: id) == nil, reportSession(for: id) == nil, !loadingReports.contains(id),
        let claim = detailClaim(of: id), claim.claimId == refused
      else { return nil }
      return ReportHolder(
        name: claim.person ?? ReportHolder.unnamed, since: claim.claimedAt, claimId: claim.claimId, isYou: false)
    default:
      return nil
    }
  }

  /// The claim id of a takeover that sbd refused for a missing checkout, which Clone and Choose Folder send again
  /// with the folder. A read that says no one holds the report turns the refusal into a refused start.
  func failedTakeover(of id: String) -> String? {
    guard reportSession(for: id) == nil, startsOnMac(id),
      case .failed(.takeover(let claim), let reason) = reportActions[id], reason.contains(Followup.missingCheckout)
    else { return nil }
    return claim
  }

  /// Whether the footer offers Clone and Choose Folder: sbd refused a start that the pane still offers, or a
  /// takeover, because the repository's checkout is missing.
  func offersCheckout(for id: String) -> Bool {
    if failedTakeover(of: id) != nil { return true }
    guard startsOnMac(id), case .failed(.start, let reason) = reportActions[id] else { return false }
    return reason.contains(Followup.missingCheckout) && showsStart(for: id)
  }

  /// Whether the report's last start went to this Mac, where Clone and Choose Folder can help.
  private func startsOnMac(_ id: String) -> Bool {
    if case .devbox = reportTargets[id] { false } else { true }
  }

  /// Starts a session on the report through sbd, on this Mac unless the target is a devbox. sbd claims the report in
  /// PostHog first. The app sends only the id, the target's folder or host, the project (`group`, else `reportGroup`),
  /// and `takeoverClaimId`, because sbd builds the prompt from its own read. Without `takeoverClaimId`, it sends only
  /// when the pane offers Start. With it, it sends only when the pane shows another person's claim with that id, or
  /// when sbd refused the takeover of that claim for a missing checkout. A takeover without `target` goes where the
  /// report's last start went, because sbd resolves the checkout again. On this Mac, a report that needs a folder sends
  /// nothing without one.
  func startReportSession(
    _ report: InboxReport, on target: ReportTarget? = nil, group: String? = nil, takeoverClaimId: String? = nil
  ) {
    let id = report.id
    let target = target ?? (takeoverClaimId == nil ? nil : reportTargets[id]) ?? .mac(folder: nil)
    guard reportSession(for: id) == nil, canStart(report, on: target) else { return }
    if let takeoverClaimId {
      guard [takeoverHolder(for: id)?.claimId, failedTakeover(of: id)].contains(takeoverClaimId) else { return }
    } else {
      guard showsStart(for: id) else { return }
    }
    begin(Self.startKind(takeoverClaimId), on: report)
    sendStart(report, on: target, group: group, takeoverClaimId: takeoverClaimId)
  }

  /// Whether the target names all that sbd needs to find the report's checkout.
  private func canStart(_ report: InboxReport, on target: ReportTarget) -> Bool {
    switch target {
    case .mac(let folder): folder?.isEmpty == false || !reportNeedsFolder(report)
    // sbd finds the checkout in the host's `repos`, and says why when it can't.
    case .devbox: true
    }
  }

  /// Clones the report's repository with `issues-clone` into the first repo root, then starts the report there in
  /// `reportGroup`. With `takeoverClaimId`, it sends only when sbd refused the takeover of that claim for a missing
  /// checkout, and the start takes that claim over.
  func cloneAndStartReport(_ report: InboxReport, takeoverClaimId: String? = nil) {
    let id = report.id
    guard let slug = report.validRepoSlug else { return }
    if let takeoverClaimId {
      guard failedTakeover(of: id) == takeoverClaimId else { return }
    } else {
      guard showsStart(for: id) else { return }
    }
    let kind = Self.startKind(takeoverClaimId)
    begin(kind, on: report)
    perform(
      "issues-clone", ["repo": .string(slug)], on: selfDrivingWork,
      then: { result in
        guard let path = result["path"]?.string else {
          self.reportActions[id] = .failed(kind, "sbd's answer to the clone names no folder")
          return
        }
        self.sendStart(report, on: .mac(folder: path), group: nil, takeoverClaimId: takeoverClaimId)
      },
      failed: { self.reportActions[id] = .failed(kind, "\($0)") })
  }

  private static func startKind(_ takeoverClaimId: String?) -> ReportAction.Kind {
    takeoverClaimId.map(ReportAction.Kind.takeover) ?? .start
  }

  private func sendStart(_ report: InboxReport, on target: ReportTarget, group: String?, takeoverClaimId: String?) {
    let id = report.id
    let kind = Self.startKind(takeoverClaimId)
    var args: [String: JSON] = ["id": .string(id)]
    switch target {
    case .mac(let folder?):
      args["path"] = .string(folder)
      reportTargets[id] = target
    case .mac(nil):
      if !startsOnMac(id) { reportTargets[id] = nil }
    case .devbox(let host):
      args["host"] = .string(host)
      reportTargets[id] = target
    }
    if let group = group ?? reportGroup(report) { args["group"] = .string(group) }
    if let takeoverClaimId { args["takeoverClaimId"] = .string(takeoverClaimId) }
    perform(
      "selfdriving-start", args, on: selfDrivingWork,
      then: { reply in
        let answer = try? JSONCoding.convert(reply, to: SelfDrivingStart.self)
        if let session = answer?.started {
          self.reportActions[id] = .sessionStarted(id: session.id, name: session.name)
          self.refreshSelfDriving(olderThan: 0)
        } else if let holder = answer?.heldBy {
          self.reportActions[id] = .held(holder)
          self.reloadReport(id)
        } else {
          self.failStart(
            id, kind, "sbd's answer to the start names no session and no holder. Check the report in PostHog")
        }
      },
      failed: { self.failStart(id, kind, "\($0)") })
  }

  /// A refused start reads the report again, because a takeover that sbd refused can leave the report unclaimed or
  /// held by someone new. The shown detail stays until the new read lands. sbd may have refused the folder itself, so
  /// no later takeover sends that folder again.
  private func failStart(_ id: String, _ kind: ReportAction.Kind, _ reason: String) {
    reportActions[id] = .failed(kind, reason)
    if startsOnMac(id) { reportTargets[id] = nil }
    reloadReport(id)
  }

  /// Releases the PostHog claim of the session's report and keeps the session. sbd's refusal shows in the banner.
  func releaseReport(session: String) {
    perform("selfdriving-release", ["session": .string(session)], on: selfDrivingWork)
  }

  /// The report of a failed run stays in `keptReports`, so the detail pane shows the failure until the user focuses
  /// another report. A run that timed out may have made a task, so the report's detail is read again, and Run stays hidden
  /// until that read says unclaimed.
  private func failRun(_ id: String, _ reason: String) {
    reportActions[id] = .failed(.run, reason)
    reloadReport(id)
  }

  /// Reads what the stored key can see into `selfDrivingSetup`. A refusal from sbd shows as the key's error. With
  /// `keepingOnFailure`, an `other` error, such as an outage, leaves the loaded setup on screen.
  func loadSelfDrivingSetup(keepingOnFailure keep: Bool = false) {
    selfDrivingSetupRequests += 1
    let request = selfDrivingSetupRequests
    selfDrivingSetupLoading = true
    let send = send
    selfDrivingWork.async {
      let setup = Self.decode(SelfDrivingSetup.self, Result { try send("selfdriving-setup", [:]) }) {
        SelfDrivingSetup(keyError: $0)
      }
      Task { @MainActor in
        guard request == self.selfDrivingSetupRequests else { return }
        if keep, setup.keyError?.code == .other {
          self.selfDrivingSetupLoading = false
        } else {
          self.replaceSelfDrivingSetup(setup)
        }
      }
    }
  }

  /// Sends a pasted key to sbd, which checks it and saves it when `save` is true. A saved key's answer replaces
  /// `selfDrivingSetup`. A save that failed for a reason other than a refused key rereads the setup, because the
  /// write can land before its read-back fails.
  /// `done` gets the answer, or sbd's refusal as an unsaved answer.
  func checkSelfDrivingKey(_ key: String, save: Bool, done: @escaping (SelfDrivingKeyResult) -> Void) {
    let send = send
    selfDrivingWork.async {
      let reply = Result { try send("selfdriving-key", ["key": .string(key), "save": .bool(save)]) }
      let answer = Self.decode(SelfDrivingKeyResult.self, reply) {
        SelfDrivingKeyResult(saved: false, setup: SelfDrivingSetup(keyError: $0))
      }
      Task { @MainActor in
        if answer.saved {
          self.replaceSelfDrivingSetup(answer.setup)
        } else if save, answer.setup.keyError?.code != .refused {
          self.loadSelfDrivingSetup(keepingOnFailure: true)
        }
        done(answer)
      }
    }
  }

  /// Shows a setup answer and drops the answers of the reads that started before it.
  private func replaceSelfDrivingSetup(_ setup: SelfDrivingSetup) {
    selfDrivingSetupRequests += 1
    selfDrivingSetupLoading = false
    selfDrivingSetup = setup
  }

  /// sbd's reply as `T`, or `failure` of an `other` error for a refusal or a reply that isn't a `T`.
  private nonisolated static func decode<T: Decodable>(
    _ type: T.Type, _ reply: Result<JSON, Error>, failure: (SelfDrivingError) -> T
  ) -> T {
    do {
      return try JSONCoding.convert(try reply.get(), to: T.self)
    } catch {
      return failure(SelfDrivingError(code: .other, message: "\(error)"))
    }
  }

  /// Saves Settings ▸ Self-driving. `done` gets sbd's refusal, or nil, so the pane can show it.
  func saveSelfDrivingSettings(
    enabled: Bool, projectId: Int, reviewers: [String], tags: [String], done: @escaping (String?) -> Void
  ) {
    let args: [String: JSON] = [
      "enabled": .bool(enabled), "projectId": .number(Double(projectId)),
      "reviewers": .array(reviewers.map(JSON.string)), "tags": .array(tags.map(JSON.string)),
    ]
    perform(
      "selfdriving-settings", args,
      then: { reply in
        if let list = try? JSONCoding.convert(reply, to: SelfDrivingList.self) { self.apply(selfDrivingList: list) }
        done(nil)
      },
      failed: { done("\($0)") })
  }
}
