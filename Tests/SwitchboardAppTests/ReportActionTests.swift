import Foundation
import Testing
import os

@testable import SwitchboardApp
@testable import SwitchboardCore

/// Long enough for a request that the model queues to reach `send`.
private func grace() async { try? await Task.sleep(nanoseconds: 300_000_000) }

private let first = reportFixture("0f1e2d3c-0000-4000-8000-00000000000a", priority: "P0")
private let second = reportFixture("0f1e2d3c-0000-4000-8000-00000000000b", priority: "P1")

private let started = SelfDrivingRun(taskURL: "https://us.posthog.com/project/2/tasks/t1", runError: nil)

/// What sbd answers when PostHog says the key lacks a scope. It reaches the app as plain text.
private let scopeRefusal = PostHogMCP.classify(
  status: 403, text: "API key missing the required scope(s): task:write. Add it to the key."
).message

/// The session that `selfdriving-start` starts on `first`.
private let session = reportSessionFixture("swb_r1abc", on: first)
private let sessionStarted = SelfDrivingStart(started: session)

/// A teammate who holds the report.
private let teammate = ReportHolder(
  name: "Robin Lee", since: "2026-12-03T09:00:00Z", claimId: "c1a1m000-0000-4000-8000-00000000000r", isYou: false)
/// The user holds the report through their own Run or another of their agents.
private let you = ReportHolder(
  name: "Phil Haack", since: "2026-12-03T09:00:00Z", claimId: "c1a1m000-0000-4000-8000-00000000000p", isYou: true)
/// A teammate whose claim PostHog sent without an id, so nothing can name it in a takeover.
private let noClaimId = ReportHolder(name: "Robin Lee", since: nil, claimId: nil, isYou: false)

/// What sbd says when the checkout of the report's repository is missing. The footer then offers Clone and Choose
/// Folder.
private let missingCheckout = "\(Followup.missingCheckout) PostHog/posthog. Clone it or choose its folder"

/// The shared devbox, which has a checkout of the reports' repository.
private let devboxHost = HostStatus(
  name: "devbox", kind: "hogli", layout: "shared", repos: ["PostHog/posthog": "~/posthog"])

/// What sbd says when a start found the devbox stopped. sbd starts the box and refuses the request.
private let boxStarting =
  "devbox-tester is starting. Run the command again once `sb host ls` shows devbox connected"

/// The holder's claim, as PostHog's `assignee` names it. Without `named`, the claim names the person by uuid alone.
private func assignee(_ holder: ReportHolder, named: Bool = true) -> JSON {
  let names = holder.name.split(separator: " ").map(String.init)
  var user: [String: JSON] = ["uuid": .string("u-\(names[0].lowercased())")]
  if named {
    user["first_name"] = .string(names[0])
    user["last_name"] = .string(names[1])
  }
  return [
    "kind": "user", "claim_id": holder.claimId.map(JSON.string) ?? .null,
    "claimed_at": holder.since.map(JSON.string) ?? .null, "user": .object(user),
  ]
}

/// Another teammate, who holds the report under another claim.
private let otherTeammate = ReportHolder(
  name: "Sam Park", since: "2026-12-03T10:00:00Z", claimId: "c1a1m000-0000-4000-8000-00000000000s", isYou: false)

/// Answers each `selfdriving-report` request in turn with the next detail, once `release` lets it. The model reads
/// one report at a time, so the second request starts when the first has its answer.
private final class HeldReads: Sendable {
  private let gates: [DispatchSemaphore]
  private let details: [JSON]
  private let asked = OSAllocatedUnfairLock(initialState: 0)

  init(_ details: [JSON]) {
    self.details = details
    gates = details.map { _ in DispatchSemaphore(value: 0) }
  }

  /// The number of reads that reached sbd.
  var count: Int { asked.withLock { $0 } }

  func release(_ read: Int) { gates[read].signal() }

  func releaseAll() { gates.forEach { $0.signal() } }

  /// `sbd`'s `send`, with the reads of a report held.
  func send(over sbd: FakeSelfDrivingSbd) -> @Sendable (String, [String: JSON]) throws -> JSON {
    { [self] op, args in
      guard op == "selfdriving-report" else { return try sbd.send(op, args) }
      let read = asked.withLock { (count: inout Int) -> Int in
        count += 1
        return count - 1
      }
      gates[read].wait()
      return details[read]
    }
  }
}

/// A report with no usable repository, so Start needs a folder.
private func slugless(_ slug: String?) -> InboxReport {
  reportFixture("0f1e2d3c-0000-4000-8000-00000000000c", priority: "P1", repoSlug: slug)
}

/// The `repo_slug` values that sbd's `Issues.validRepo` refuses, so sbd treats each as missing.
private let unusableSlugs: [String?] = [
  nil, "", " ", "PostHog", "../../etc", "owner/name/..", "a/b/c", "/posthog", "PostHog/", " PostHog/posthog",
  "PostHog/posthog ", "PostHog/./", "../posthog", "PostHog/pöst",
]

/// The args of the requests of `op` that reached sbd, in order.
private func args(_ sbd: FakeSelfDrivingSbd, _ op: String) -> [[String: JSON]] {
  sbd.sent.value.filter { $0.op == op }.map(\.args)
}

/// Loads `report`'s detail with `workState` through `selfdriving-report` and waits until it lands. With `again`, it
/// reads a detail that has loaded again, as the run's failure does.
@MainActor
private func load(
  _ model: BoardModel, _ sbd: FakeSelfDrivingSbd, _ report: InboxReport, workState: String?, assignee: JSON = .null,
  again: Bool = false
) async throws {
  let loads = sbd.count("selfdriving-report")
  sbd.reply(
    "selfdriving-report", try JSON(encoding: reportDetailFixture(report, workState: workState, assignee: assignee)))
  if again { model.reloadReport(report.id) } else { model.loadReport(report.id) }
  await settle { sbd.count("selfdriving-report") > loads && model.reportDetails[report.id] != nil }
  await grace()
}

/// A model on `sbd` whose list holds `report` and `second`, focused on `report`, whose detail is unclaimed.
@MainActor
private func runnable(_ sbd: FakeSelfDrivingSbd, _ report: InboxReport = first) async throws -> BoardModel {
  let model = selfDrivingModel([report, second])
  model.send = sbd.send
  model.show(.selfDriving)
  model.reportFocus = report.id
  try await load(model, sbd, report, workState: "unclaimed")
  try #require(model.showsRun(for: report.id))
  return model
}

@MainActor
@Suite struct ReportActionTests {
  // MARK: The run state machine

  @Test func aReportWithNoRunIsIdle() async throws {
    let model = try await runnable(FakeSelfDrivingSbd())

    #expect(model.reportActions[first.id] == nil)
  }

  @Test func runSendsOneRunRequestWithTheReportsId() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    let model = try await runnable(sbd)

    model.runReport(first)
    await settle { model.reportActions[first.id] == .ran(started) }
    await grace()

    #expect(sbd.count("selfdriving-run") == 1)
    #expect(sbd.sent.value.first { $0.op == "selfdriving-run" }?.args == ["id": .string(first.id)])
  }

  /// A double click, or Return pressed twice, while the first run is on its way sends no second run.
  @Test func aSecondRunWhileStartingSendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd(holdsRun: true)
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    defer { for _ in 0..<3 { sbd.runGate?.signal() } }
    let model = try await runnable(sbd)

    model.runReport(first)
    await sbd.sent.wait(for: "selfdriving-run")
    #expect(model.reportActions[first.id] == .starting(.run))
    model.runReport(first)
    model.runReport(first)
    await grace()
    sbd.runGate?.signal()
    await settle { model.reportActions[first.id] == .ran(started) }
    await grace()

    #expect(sbd.count("selfdriving-run") == 1)
    #expect(model.reportActions[first.id] == .ran(started))
  }

  @Test func aSuccessHoldsTheTaskURLAndRefreshesTheList() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    sbd.reply("selfdriving-refresh", try JSON(encoding: selfDrivingListFixture([first, second])))
    let model = try await runnable(sbd)

    model.runReport(first)
    await sbd.sent.wait(for: "selfdriving-refresh")
    await settle { model.reportActions[first.id] == .ran(started) }

    #expect(model.reportActions[first.id] == .ran(started))
    #expect(model.reportActions[first.id]?.message == nil)
    #expect(sbd.count("selfdriving-run") == 1)
  }

  @Test func aScopeRefusalSaysWhichScopesToAdd() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-run", scopeRefusal)
    let model = try await runnable(sbd)

    model.runReport(first)
    await settle { model.reportActions[first.id]?.message != nil }

    let message = try #require(model.reportActions[first.id]?.message)
    #expect(message.contains("Task: Write"), "\(message)")
    #expect(message.contains("Inbox: Write") || message.contains(SelfDriving.keyScopes), "\(message)")
  }

  /// The footer shows the refusal, so the window's banner stays clear.
  @Test func aRefusalShowsInTheFooterAndNotTheBanner() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-run", PostHogMCP.classify(status: 409, text: "report_action_run_active").message)
    let model = try await runnable(sbd)

    model.runReport(first)
    await settle { model.reportActions[first.id]?.message != nil }

    #expect(model.reportActions[first.id]?.message?.contains("report_action_run_active") == true)
    #expect(model.actionError == nil)
  }

  /// A failed run may have made a task, so nothing sends it again.
  @Test(arguments: [
    "PostHog answered HTTP 502: bad gateway", "sbd closed the connection",
    "PostHog didn't answer within 30 s, so the run may have started. Check the report in PostHog",
  ])
  func aFailedRunIsNotSentAgain(_ refusal: String) async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-run", refusal)
    let model = try await runnable(sbd)

    model.runReport(first)
    await settle { model.reportActions[first.id]?.message != nil }
    await grace()

    #expect(sbd.count("selfdriving-run") == 1)
  }

  @Test func aRunErrorSaysTheTaskExistsAndKeepsTheTaskURL() async throws {
    let sbd = FakeSelfDrivingSbd()
    let failedRun = SelfDrivingRun(taskURL: started.taskURL, runError: "no sandbox capacity")
    sbd.reply("selfdriving-run", try JSON(encoding: failedRun))
    let model = try await runnable(sbd)

    model.runReport(first)
    await settle { model.reportActions[first.id] == .ran(failedRun) }

    #expect(model.reportActions[first.id] == .ran(failedRun))
    let message = try #require(model.reportActions[first.id]?.message)
    #expect(message.lowercased().contains("the task exists but its run did not start"), "\(message)")
  }

  /// Run is the footer's button, but the model refuses a run that the button would not offer.
  @Test(arguments: ["working", "in_review", "done"])
  func aClaimedReportSendsNoRun(_ workState: String) async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    let model = selfDrivingModel([first])
    model.send = sbd.send
    try await load(model, sbd, first, workState: workState)

    model.runReport(first)
    await grace()

    #expect(sbd.count("selfdriving-run") == 0)
    #expect(model.reportActions[first.id] == nil)
  }

  /// A run that timed out may have made a task. Run stays hidden until a fresh read of the report says unclaimed.
  @Test func aFailedRunReadsTheReportAgainBeforeRunShows() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse(
      "selfdriving-run", "PostHog didn't answer within 30 s, so the run may have started. Check the report in PostHog")
    let model = try await runnable(sbd)
    let loads = sbd.count("selfdriving-report")
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "working")))

    model.runReport(first)
    await settle { sbd.count("selfdriving-report") > loads && model.reportDetails[first.id] != nil }
    await grace()

    #expect(model.reportActions[first.id]?.message != nil)
    #expect(!model.showsRun(for: first.id))
    model.runReport(first)
    await grace()
    #expect(sbd.count("selfdriving-run") == 1)
  }

  /// Once the task exists, Run turns into Open run, so another call makes no second task.
  @Test func aRunAfterTheTaskExistsSendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    let model = try await runnable(sbd)
    model.runReport(first)
    await settle { model.reportActions[first.id] == .ran(started) }

    model.runReport(first)
    await grace()

    #expect(sbd.count("selfdriving-run") == 1)
  }

  /// A refused re-read replaces the unclaimed detail, so Run hides until a read says unclaimed again.
  @Test func aRefusedReReadHidesRun() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = try await runnable(sbd)
    sbd.refuse("selfdriving-report", "PostHog answered HTTP 502: bad gateway")

    model.reloadReport(first.id)
    await settle { !model.showsRun(for: first.id) }

    #expect(!model.showsRun(for: first.id))
  }

  // MARK: The report stays in view after its run

  /// The list asks PostHog for unclaimed reports, so the refresh after a run drops the report.
  @MainActor
  private func ranAndDropped() async throws -> (BoardModel, FakeSelfDrivingSbd) {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    sbd.reply("selfdriving-refresh", try JSON(encoding: selfDrivingListFixture([second])))
    let model = try await runnable(sbd)
    model.runReport(first)
    await sbd.sent.wait(for: "selfdriving-refresh")
    await settle {
      model.reportActions[first.id] == .ran(started)
        && model.selfDrivingList?.reports.contains { $0.id == first.id } == false
    }
    try #require(model.selfDrivingList?.reports.map(\.id) == [second.id])
    return (model, sbd)
  }

  @Test func afterARunTheDroppedReportStaysCurrentWithItsRun() async throws {
    let (model, _) = try await ranAndDropped()

    #expect(model.currentReport?.id == first.id)
    #expect(model.reportActions[first.id] == .ran(started))
  }

  /// A plain refresh of the list must not take the report out of the detail pane either.
  @Test func aLaterListReplyKeepsTheReportCurrent() async throws {
    let (model, _) = try await ranAndDropped()

    model.apply(selfDrivingList: selfDrivingListFixture([second]))

    #expect(model.currentReport?.id == first.id)
  }

  /// Open run comes from the run state, so a claimed re-read hides only the Run button.
  @Test(arguments: ["working", "in_review", "done"])
  func aClaimedReReadKeepsOpenRun(_ workState: String) async throws {
    let (model, sbd) = try await ranAndDropped()

    try await load(model, sbd, first, workState: workState, again: true)

    #expect(!model.showsRun(for: first.id))
    #expect(model.reportActions[first.id] == .ran(started))
    #expect(model.currentReport?.id == first.id)
  }

  /// A run that fails after a list refresh dropped its report keeps the report and the failure in the detail pane.
  /// A refusal and an answer that isn't a run both fail the run.
  @Test(arguments: [
    "PostHog answered HTTP 502: bad gateway",
    "sbd's answer to the run isn't a run, so the run may have started. Check the report in PostHog",
  ])
  func aFailedRunKeepsTheDroppedReportCurrentUntilAnotherIsFocused(_ reason: String) async throws {
    let sbd = FakeSelfDrivingSbd(holdsRun: true)
    if reason.hasPrefix("PostHog") { sbd.refuse("selfdriving-run", reason) }
    defer { sbd.runGate?.signal() }
    let model = try await runnable(sbd)

    model.runReport(first)
    await sbd.sent.wait(for: "selfdriving-run")
    model.apply(selfDrivingList: selfDrivingListFixture([second]))
    sbd.runGate?.signal()
    await settle { model.reportActions[first.id] == .failed(.run, reason) }

    #expect(model.currentReport?.id == first.id)
    #expect(model.reportActions[first.id] == .failed(.run, reason))
    model.reportFocus = second.id
    model.reportFocus = first.id
    #expect(model.keptReports[first.id] == nil)
    #expect(model.currentReport?.id == second.id)
  }

  @Test func focusingAnotherReportDropsTheKeptCopy() async throws {
    let (model, _) = try await ranAndDropped()

    model.reportFocus = second.id
    #expect(model.currentReport?.id == second.id)
    model.reportFocus = first.id

    #expect(model.currentReport?.id == second.id)
  }

  // MARK: When Run shows

  @Test func runIsHiddenBeforeTheDetailLoads() {
    let model = selfDrivingModel([first])
    model.reportFocus = first.id

    #expect(!model.showsRun(for: first.id))
  }

  @Test func runIsHiddenWhenTheDetailFailsToLoad() async {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-report", "PostHog answered HTTP 404: not found")
    let model = selfDrivingModel([first])
    model.send = sbd.send
    model.reportFocus = first.id

    model.loadReport(first.id)
    await settle { model.reportDetails[first.id] != nil }
    await grace()

    #expect(!model.showsRun(for: first.id))
  }

  /// Only exactly `unclaimed` shows Run. A missing state, a null assignee with `in_review`, and any other text
  /// hide it.
  @Test(
    arguments: zip(
      [
        nil, "in_review", "working", "done", "in_progress", "claimed", "", "Unclaimed", "UNCLAIMED", " unclaimed",
        "unclaimed ", "unclaimed",
      ] as [String?],
      [false, false, false, false, false, false, false, false, false, false, false, true]))
  func runShowsOnlyForAnUnclaimedDetail(_ workState: String?, _ shows: Bool) async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = selfDrivingModel([first])
    model.send = sbd.send
    model.reportFocus = first.id

    try await load(model, sbd, first, workState: workState)

    #expect(model.showsRun(for: first.id) == shows)
  }

  /// A detail loaded for one report says nothing about another.
  @Test func anUnclaimedDetailShowsRunOnlyForItsReport() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = selfDrivingModel([first, second])
    model.send = sbd.send

    try await load(model, sbd, first, workState: "unclaimed")

    #expect(model.showsRun(for: first.id))
    #expect(!model.showsRun(for: second.id))
  }

  // MARK: Detail reads

  /// The pane asks for the detail each time it shows the report. A loaded detail stays, so sbd reads PostHog once.
  @Test func aLoadedDetailIsNotReadAgain() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = try await runnable(sbd)
    let loads = sbd.count("selfdriving-report")

    model.loadReport(first.id)
    await grace()

    #expect(sbd.count("selfdriving-report") == loads)
  }

  @Test func aSecondLoadWhileTheFirstIsOnItsWaySendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "unclaimed")))
    let model = selfDrivingModel([first])
    model.send = sbd.send

    model.loadReport(first.id)
    model.loadReport(first.id)
    await settle { model.reportDetails[first.id] != nil }
    await grace()

    #expect(sbd.count("selfdriving-report") == 1)
  }

  @Test func aRefusedLoadIsReadAgain() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-report", "PostHog answered HTTP 502: bad gateway")
    let model = selfDrivingModel([first])
    model.send = sbd.send
    model.loadReport(first.id)
    await settle { model.reportDetails[first.id] != nil }
    await grace()

    try await load(model, sbd, first, workState: "unclaimed")

    #expect(sbd.count("selfdriving-report") == 2)
    #expect(model.showsRun(for: first.id))
  }

  // MARK: Start Session

  /// The app sends only the report's id. sbd builds the prompt from its own read of the report.
  @Test func startSendsOnlyTheReportsId() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let model = try await runnable(sbd)

    model.startReportSession(first)
    await sbd.sent.wait(for: "selfdriving-start")

    #expect(args(sbd, "selfdriving-start") == [["id": .string(first.id)]])
  }

  @Test func startSendsTheGivenPathAndProject() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let model = try await runnable(sbd)

    model.startReportSession(first, on: .mac(folder: "/tmp/posthog"), group: "g1")
    await sbd.sent.wait(for: "selfdriving-start")

    #expect(args(sbd, "selfdriving-start") == [["id": .string(first.id), "path": "/tmp/posthog", "group": "g1"]])
  }

  @Test func aStartedSessionBecomesTheReportsAction() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let model = try await runnable(sbd)

    model.startReportSession(first)
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }

    #expect(model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name))
    #expect(model.reportActions[first.id]?.message == nil)
  }

  /// A double click, or Return pressed twice, while the start is on its way sends no second start.
  @Test func aSecondStartWhileStartingSendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd(holdsStart: true)
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    defer { for _ in 0..<3 { sbd.startGate?.signal() } }
    let model = try await runnable(sbd)

    model.startReportSession(first)
    await sbd.sent.wait(for: "selfdriving-start")
    #expect(model.reportActions[first.id] == .starting(.start))
    model.startReportSession(first)
    model.startReportSession(first, on: .mac(folder: "/tmp/posthog"))
    await grace()
    sbd.startGate?.signal()
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }
    await grace()

    #expect(sbd.count("selfdriving-start") == 1)
  }

  /// Start and Run share the report's one action, so a click on either while the other is on its way sends
  /// nothing.
  @Test func runWhileAStartIsOnItsWaySendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd(holdsStart: true)
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    defer { sbd.startGate?.signal() }
    let model = try await runnable(sbd)

    model.startReportSession(first)
    await sbd.sent.wait(for: "selfdriving-start")
    model.runReport(first)
    await grace()

    #expect(sbd.count("selfdriving-run") == 0)
    #expect(model.reportActions[first.id] == .starting(.start))
  }

  @Test func startWhileARunIsOnItsWaySendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd(holdsRun: true)
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    defer { sbd.runGate?.signal() }
    let model = try await runnable(sbd)

    model.runReport(first)
    await sbd.sent.wait(for: "selfdriving-run")
    model.startReportSession(first)
    model.cloneAndStartReport(first)
    await grace()

    #expect(sbd.count("selfdriving-start") == 0)
    #expect(sbd.count("issues-clone") == 0)
    #expect(model.reportActions[first.id] == .starting(.run))
  }

  /// Once a cloud task works on the report, Start makes no local session beside it.
  @Test func startAfterARunSendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    let model = try await runnable(sbd)
    model.runReport(first)
    await settle { model.reportActions[first.id] == .ran(started) }

    model.startReportSession(first)
    model.cloneAndStartReport(first)
    await grace()

    #expect(sbd.count("selfdriving-start") == 0)
    #expect(sbd.count("issues-clone") == 0)
  }

  /// Once a session works on the report, the footer shows Open Session, and neither action sends again.
  @Test func runAndStartAfterASessionStartedSendNothing() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    sbd.reply("selfdriving-run", try JSON(encoding: started))
    let model = try await runnable(sbd)
    model.startReportSession(first)
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }

    model.startReportSession(first)
    model.runReport(first)
    await grace()

    #expect(sbd.count("selfdriving-start") == 1)
    #expect(sbd.count("selfdriving-run") == 0)
  }

  /// Start, like Run, needs a loaded detail that says unclaimed.
  @Test(arguments: ["working", "in_review", "done"])
  func aClaimedReportSendsNoStart(_ workState: String) async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let model = selfDrivingModel([first])
    model.send = sbd.send
    try await load(model, sbd, first, workState: workState)

    model.startReportSession(first)
    await grace()

    #expect(sbd.count("selfdriving-start") == 0)
    #expect(model.reportActions[first.id] == nil)
  }

  @Test func startBeforeTheDetailLoadsSendsNothing() async {
    let sbd = FakeSelfDrivingSbd()
    let model = selfDrivingModel([first])
    model.send = sbd.send
    model.reportFocus = first.id

    model.startReportSession(first)
    await grace()

    #expect(sbd.count("selfdriving-start") == 0)
  }

  // MARK: The report stays in view after its start

  /// The list asks PostHog for unclaimed reports, so the refresh after a start drops the report.
  @MainActor
  private func startedAndDropped() async throws -> (BoardModel, FakeSelfDrivingSbd) {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    sbd.reply("selfdriving-refresh", try JSON(encoding: selfDrivingListFixture([second])))
    let model = try await runnable(sbd)
    model.startReportSession(first)
    await sbd.sent.wait(for: "selfdriving-refresh")
    await settle {
      model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name)
        && model.selfDrivingList?.reports.contains { $0.id == first.id } == false
    }
    try #require(model.selfDrivingList?.reports.map(\.id) == [second.id])
    return (model, sbd)
  }

  @Test func afterAStartTheDroppedReportStaysCurrentWithOpenSession() async throws {
    let (model, _) = try await startedAndDropped()

    #expect(model.currentReport?.id == first.id)
    #expect(model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name))
  }

  @Test func aLaterListReplyKeepsTheStartedReportCurrent() async throws {
    let (model, _) = try await startedAndDropped()

    model.apply(selfDrivingList: selfDrivingListFixture([second]))

    #expect(model.currentReport?.id == first.id)
  }

  /// The user opens the session with Open Session. The start itself leaves the view and the selection alone.
  @Test func aStartKeepsTheViewAndTheSelection() async throws {
    let (model, _) = try await startedAndDropped()

    #expect(model.mainView == .selfDriving)
    #expect(model.selection == nil)
  }

  @Test func focusingAnotherReportDropsTheStartedReportsKeptCopy() async throws {
    let (model, _) = try await startedAndDropped()

    model.reportFocus = second.id
    model.reportFocus = first.id

    #expect(model.currentReport?.id == second.id)
  }

  // MARK: The started session goes away

  /// The user removed the started session. A fresh read decides whether Start shows, because the cached detail
  /// still says unclaimed from before the start.
  @Test func aRemovedStartedSessionShowsStartOnceAFreshReadSaysUnclaimed() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let model = try await runnable(sbd)
    model.startReportSession(first)
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }
    model.apply(.success([session]), followups: nil)
    try #require(model.openSession(for: first.id) == session.id)
    let loads = sbd.count("selfdriving-report")

    model.apply(.success([]), followups: nil)

    #expect(model.reportActions[first.id] == nil)
    #expect(model.openSession(for: first.id) == nil)
    #expect(!model.showsStart(for: first.id))
    await settle { sbd.count("selfdriving-report") > loads && model.showsStart(for: first.id) }
    #expect(model.showsStart(for: first.id))
  }

  /// sbd removed the session before PostHog took the release, so the read after the removal still names the user's
  /// claim. The next list that holds the report reads it again.
  @Test func aRemovedSessionWhoseReleaseLandsLaterShowsStartOnTheNextList() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let model = try await runnable(sbd)
    model.startReportSession(first)
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }
    model.apply(.success([session]), followups: nil)
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "working")))
    model.apply(.success([]), followups: nil)
    await settle { !model.loadingReports.contains(first.id) }
    await grace()
    try #require(!model.showsStart(for: first.id))
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "unclaimed")))

    model.apply(selfDrivingList: selfDrivingListFixture([first]))
    await settle { model.showsStart(for: first.id) }

    #expect(model.showsStart(for: first.id))
  }

  /// A list that holds the report says that no one holds it, so the model reads again a loaded detail that names a
  /// holder. A list that leaves the report out reads nothing.
  @Test func aListThatHoldsAClaimedReportReadsItsDetailAgain() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = selfDrivingModel([first, second])
    model.send = sbd.send
    model.reportFocus = first.id
    try await load(model, sbd, first, workState: "working")
    let loads = sbd.count("selfdriving-report")
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "unclaimed")))

    model.apply(selfDrivingList: selfDrivingListFixture([second]))
    await grace()
    #expect(sbd.count("selfdriving-report") == loads)

    model.apply(selfDrivingList: selfDrivingListFixture([first, second]))
    await settle { model.showsStart(for: first.id) }

    #expect(sbd.count("selfdriving-report") == loads + 1)
    #expect(model.showsStart(for: first.id))
  }

  /// A session that the app has not listed yet may still appear, so its report keeps Open Session.
  @Test func aStartedSessionThatTheAppNeverListedKeepsOpenSession() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let model = try await runnable(sbd)
    model.startReportSession(first)
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }
    let loads = sbd.count("selfdriving-report")

    model.apply(.success([needsItem("a")]), followups: nil)
    model.apply(.success([]), followups: nil)
    await grace()

    #expect(model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name))
    #expect(model.openSession(for: first.id) == session.id)
    #expect(sbd.count("selfdriving-report") == loads)
  }

  /// sbd removed the started session before `ls` listed it. The `ls` that leaves it out reads `removed-ls` next, and
  /// the removal that `removed-ls` names drops the action.
  @Test func aStartedSessionRemovedBeforeTheAppListedItDropsItsAction() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let model = try await runnable(sbd)
    model.startReportSession(first)
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }
    _ = model.takeRemovedRead()
    let loads = sbd.count("selfdriving-report")

    model.apply(.success([]), followups: nil)
    #expect(model.readRemovedNext)
    let tombstone = RemovedSession(id: session.id, name: session.name, removed: 1_794_377_400_000)
    model.apply(.success([]), followups: nil, removed: [tombstone], readRemoved: true)

    #expect(model.reportActions[first.id] == nil)
    #expect(model.openSession(for: first.id) == nil)
    await settle { sbd.count("selfdriving-report") > loads }
    #expect(sbd.count("selfdriving-report") > loads)
  }

  /// The next list that holds the report reads a failed detail again, as it does a detail that names a holder.
  @Test func aListThatHoldsAReportWhoseReadFailedReadsItAgain() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = selfDrivingModel([second])
    model.send = sbd.send
    model.reportFocus = first.id
    sbd.refuse("selfdriving-report", "PostHog didn't answer")
    model.loadReport(first.id)
    await settle { model.reportDetails[first.id] != nil && !model.loadingReports.contains(first.id) }
    try #require((try? model.reportDetails[first.id]?.get()) == nil)
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "unclaimed")))

    model.apply(selfDrivingList: selfDrivingListFixture([first, second]))
    await settle { model.showsStart(for: first.id) }

    #expect(model.showsStart(for: first.id))
  }

  // MARK: A refused start

  /// The footer shows sbd's text under the button, so the window's banner stays clear.
  @Test(arguments: [
    "a run or a start of this report is already in flight",
    "sbd still has to release its last claim of this report. Try again in a minute",
    "swb_other already works on this report",
    missingCheckout,
  ])
  func aRefusedStartShowsInTheFooterAndNotTheBanner(_ refusal: String) async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-start", refusal)
    let model = try await runnable(sbd)

    model.startReportSession(first)
    await settle { model.reportActions[first.id] == .failed(.start, refusal) }

    #expect(model.reportActions[first.id] == .failed(.start, refusal))
    #expect(model.reportActions[first.id]?.message == refusal)
    #expect(model.actionError == nil)
  }

  /// A missing checkout fails before sbd claims, so Choose Folder starts the report again with the chosen path.
  @Test func aMissingCheckoutLetsChooseFolderStartAgainWithItsPath() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-start", missingCheckout)
    let model = try await runnable(sbd)
    model.startReportSession(first)
    await settle { model.reportActions[first.id] == .failed(.start, missingCheckout) }
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))

    model.startReportSession(first, on: .mac(folder: "/Users/me/dev/posthog"))
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }

    #expect(
      args(sbd, "selfdriving-start") == [
        ["id": .string(first.id)], ["id": .string(first.id), "path": "/Users/me/dev/posthog"],
      ])
  }

  /// Clone uses the existing `issues-clone` op, then starts the report in the clone.
  @Test func cloneClonesTheReportsRepositoryThenStartsInTheClone() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("issues-clone", ["path": "/Users/me/dev/posthog"])
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let model = try await runnable(sbd)

    model.cloneAndStartReport(first)
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }

    #expect(args(sbd, "issues-clone") == [["repo": "PostHog/posthog"]])
    #expect(args(sbd, "selfdriving-start") == [["id": .string(first.id), "path": "/Users/me/dev/posthog"]])
  }

  @Test func aFailedCloneSendsNoStartAndShowsTheRefusal() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("issues-clone", "git clone failed: repository not found")
    let model = try await runnable(sbd)

    model.cloneAndStartReport(first)
    await settle { model.reportActions[first.id]?.message != nil }
    await grace()

    #expect(sbd.count("selfdriving-start") == 0)
    #expect(model.reportActions[first.id]?.message?.contains("repository not found") == true)
    #expect(model.actionError == nil)
  }

  /// A double click on Clone sends one clone.
  @Test func aSecondCloneWhileTheFirstIsOnItsWaySendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd(holdsStart: true)
    sbd.reply("issues-clone", ["path": "/Users/me/dev/posthog"])
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    defer { for _ in 0..<3 { sbd.startGate?.signal() } }
    let model = try await runnable(sbd)

    model.cloneAndStartReport(first)
    model.cloneAndStartReport(first)
    await sbd.sent.wait(for: "selfdriving-start")
    model.cloneAndStartReport(first)
    await grace()

    #expect(sbd.count("issues-clone") == 1)
    #expect(sbd.count("selfdriving-start") == 1)
  }

  // MARK: A report with no usable repository

  /// sbd treats a `repo_slug` that `Issues.validRepo` refuses as missing, so the button that opens the folder
  /// chooser follows the same check.
  @Test(arguments: unusableSlugs + ["PostHog/posthog", "haacked/switchboard", "a/b", "Post-Hog_1/pos.thog"])
  func theFolderRuleMatchesSbdsSlugCheck(_ slug: String?) {
    let model = selfDrivingModel()

    #expect(model.reportNeedsFolder(slugless(slug)) == !(slug.map(Issues.validRepo) ?? false))
  }

  @Test(arguments: unusableSlugs)
  func aReportWithNoUsableSlugSendsTheChosenPath(_ slug: String?) async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let report = slugless(slug)
    let model = try await runnable(sbd, report)

    model.startReportSession(report, on: .mac(folder: "/Users/me/dev/chosen"))
    await sbd.sent.wait(for: "selfdriving-start")

    #expect(args(sbd, "selfdriving-start") == [["id": .string(report.id), "path": "/Users/me/dev/chosen"]])
  }

  /// sbd needs a path for a report without a slug, so the app sends no start without one.
  @Test(arguments: unusableSlugs)
  func aReportWithNoUsableSlugAndNoPathSendsNothing(_ slug: String?) async throws {
    let sbd = FakeSelfDrivingSbd()
    let report = slugless(slug)
    let model = try await runnable(sbd, report)

    model.startReportSession(report)
    await grace()

    #expect(sbd.count("selfdriving-start") == 0)
    #expect(model.reportActions[report.id] == nil)
  }

  /// An untrusted slug never reaches `issues-clone`.
  @Test(arguments: unusableSlugs)
  func cloneSendsNothingForAReportWithNoUsableSlug(_ slug: String?) async throws {
    let sbd = FakeSelfDrivingSbd()
    let report = slugless(slug)
    let model = try await runnable(sbd, report)

    model.cloneAndStartReport(report)
    await grace()

    #expect(sbd.count("issues-clone") == 0)
    #expect(sbd.count("selfdriving-start") == 0)
  }

  // MARK: Someone else holds the report

  /// sbd answers `heldBy` when it claimed nothing, and `heldBy` comes back as the report's action.
  @MainActor
  private func held(by holder: ReportHolder, _ sbd: FakeSelfDrivingSbd = FakeSelfDrivingSbd()) async throws
    -> (BoardModel, FakeSelfDrivingSbd)
  {
    sbd.reply("selfdriving-start", try JSON(encoding: SelfDrivingStart(heldBy: holder)))
    let model = try await runnable(sbd)
    // PostHog names a holder, so the read after the answer says that someone works on the report.
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "working")))
    model.startReportSession(first)
    await settle { model.reportActions[first.id] == .held(holder) }
    try #require(model.reportActions[first.id] == .held(holder))
    return (model, sbd)
  }

  @Test(arguments: [teammate, you, noClaimId])
  func aHeldByAnswerShowsTheHolderAndNotAFailure(_ holder: ReportHolder) async throws {
    let (model, _) = try await held(by: holder)

    #expect(model.reportActions[first.id] == .held(holder))
    #expect(model.actionError == nil)
  }

  /// Take Over shows only for another person's claim that PostHog named, because a takeover needs its claim id.
  @Test(arguments: zip([teammate, you, noClaimId], [true, false, false]))
  func takeOverShowsOnlyForAnotherPersonsNamedClaim(_ holder: ReportHolder, _ shows: Bool) async throws {
    let (model, _) = try await held(by: holder)

    #expect((model.takeoverHolder(for: first.id) != nil) == shows)
  }

  @Test func takeOverIsHiddenForAReportNoOneHolds() async throws {
    let model = try await runnable(FakeSelfDrivingSbd())

    #expect(model.takeoverHolder(for: first.id) == nil)
  }

  /// The confirmation's Take Over sends the holder's claim id, which sbd compares with the active claim. A report
  /// with a repository needs no folder.
  @Test func confirmingTheTakeoverSendsTheHoldersClaimId() async throws {
    let (model, sbd) = try await held(by: teammate)
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    model.confirmingTakeover = first
    var asked = false

    model.confirmTakeover(of: first) {
      asked = true
      return nil
    }
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }

    let takeover = try #require(args(sbd, "selfdriving-start").last)
    #expect(takeover["id"] == .string(first.id))
    #expect(takeover["takeoverClaimId"] == teammate.claimId.map(JSON.string))
    #expect(args(sbd, "selfdriving-start").first?["takeoverClaimId"] == nil)
    #expect(model.confirmingTakeover == nil)
    #expect(!asked)
  }

  /// The Take Over… button only asks. The confirmation's Cancel leaves the holder shown and sends nothing.
  @Test func askingAndCancellingTheTakeoverSendsNothing() async throws {
    let (model, sbd) = try await held(by: teammate)
    model.confirmingTakeover = first

    model.cancelTakeover()
    await grace()

    #expect(model.confirmingTakeover == nil)
    #expect(sbd.count("selfdriving-start") == 1)
    #expect(model.reportActions[first.id] == .held(teammate))
  }

  /// A report with no usable slug and no folder from an earlier start asks for one. A closed chooser sends nothing.
  @Test(arguments: ["/Users/me/dev/chosen", nil] as [String?])
  func confirmingATakeoverWithNoFolderSendsTheChosenOne(_ chosen: String?) async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: SelfDrivingStart(heldBy: teammate)))
    let report = slugless(nil)
    let model = try await runnable(sbd, report)
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(report, workState: "working")))
    model.startReportSession(report, on: .mac(folder: "/Users/me/dev/earlier"))
    await settle { model.reportActions[report.id] == .held(teammate) }
    model.reportTargets[report.id] = nil
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))

    model.confirmTakeover(of: report) { chosen }
    await grace()

    let starts = args(sbd, "selfdriving-start")
    if let chosen {
      #expect(starts.count == 2)
      #expect(starts.last?["path"] == .string(chosen))
      #expect(starts.last?["takeoverClaimId"] == teammate.claimId.map(JSON.string))
    } else {
      #expect(starts.count == 1)
      #expect(model.reportActions[report.id] == .held(teammate))
    }
  }

  // MARK: A holder that the detail names

  /// The detail's claim names the holder and the time before any start, so the footer shows the holder line.
  @Test func aDetailThatNamesAHolderShowsTheHolderLine() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = selfDrivingModel([first, second])
    model.send = sbd.send
    model.reportFocus = first.id

    try await load(model, sbd, first, workState: "working", assignee: assignee(teammate))

    let now = try #require(teammate.sinceMs) + 2 * 3_600_000
    #expect(model.reportHolderLine(for: first.id, now: now) == SelfDrivingView.holderLine(teammate, now: now))
  }

  @Test func anUnclaimedDetailShowsNoHolderLine() async throws {
    let model = try await runnable(FakeSelfDrivingSbd())

    #expect(model.reportHolderLine(for: first.id, now: nowMs()) == nil)
  }

  /// sbd's `heldBy` answer names the holder that the footer shows, even after the detail read lands.
  @Test func aHeldByAnswerNamesTheHolderLine() async throws {
    let (model, _) = try await held(by: teammate)
    let now = try #require(teammate.sinceMs) + 60_000

    #expect(model.reportHolderLine(for: first.id, now: now) == SelfDrivingView.holderLine(teammate, now: now))
  }

  @Test func aSecondConfirmWhileTheTakeoverIsOnItsWaySendsNothing() async throws {
    let sbd = FakeSelfDrivingSbd(holdsStart: true)
    sbd.reply("selfdriving-start", try JSON(encoding: SelfDrivingStart(heldBy: teammate)))
    defer { for _ in 0..<4 { sbd.startGate?.signal() } }
    let model = try await runnable(sbd)
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "working")))
    model.startReportSession(first)
    await sbd.sent.wait(for: "selfdriving-start")
    sbd.startGate?.signal()
    await settle { model.reportActions[first.id] == .held(teammate) }
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))

    model.startReportSession(first, takeoverClaimId: teammate.claimId)
    await settle { sbd.count("selfdriving-start") == 2 }
    model.startReportSession(first, takeoverClaimId: teammate.claimId)
    await grace()

    #expect(sbd.count("selfdriving-start") == 2)
    #expect(model.reportActions[first.id] == .starting(.takeover(try #require(teammate.claimId))))
  }

  /// A claim that changed after the confirmation comes back as a new holder, and the pane shows that holder.
  @Test func aStaleTakeoverShowsTheNewHolder() async throws {
    let (model, sbd) = try await held(by: teammate)
    let newHolder = ReportHolder(
      name: "Sam Park", since: "2026-12-03T10:00:00Z", claimId: "c1a1m000-0000-4000-8000-00000000000s", isYou: false)
    sbd.reply("selfdriving-start", try JSON(encoding: SelfDrivingStart(heldBy: newHolder)))

    model.startReportSession(first, takeoverClaimId: teammate.claimId)
    await settle { model.reportActions[first.id] == .held(newHolder) }

    #expect(model.reportActions[first.id] == .held(newHolder))
    #expect(model.takeoverHolder(for: first.id) != nil)
  }

  /// sbd took nothing over because no one holds the report any more. The footer says so.
  @Test func aTakeoverOfAReleasedClaimShowsSbdsText() async throws {
    let (model, sbd) = try await held(by: teammate)
    let refusal = "no one holds the report any more, so sbd took nothing over. Start it again"
    sbd.refuse("selfdriving-start", refusal)

    model.startReportSession(first, takeoverClaimId: teammate.claimId)
    await settle { model.reportActions[first.id] == .failed(.takeover(teammate.claimId!), refusal) }

    #expect(model.reportActions[first.id]?.message == refusal)
  }

  /// Nothing takes over on its own: a takeover goes out only for the claim id of another person's claim that the
  /// pane shows.
  @Test(
    arguments: [
      (nil, teammate.claimId!),
      (you, you.claimId!),
      (teammate, "c1a1m000-0000-4000-8000-0000000000ff"),
      (teammate, ""),
      (noClaimId, "c1a1m000-0000-4000-8000-00000000000r"),
    ] as [(ReportHolder?, String)])
  func aTakeoverThatThePaneDoesNotOfferSendsNothing(_ holder: ReportHolder?, _ claimId: String) async throws {
    let sbd = FakeSelfDrivingSbd()
    let model: BoardModel
    if let holder {
      model = try await held(by: holder, sbd).0
    } else {
      model = try await runnable(sbd)
    }
    let starts = sbd.count("selfdriving-start")
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))

    model.startReportSession(first, takeoverClaimId: claimId)
    await grace()

    #expect(sbd.count("selfdriving-start") == starts)
    #expect(args(sbd, "selfdriving-start").allSatisfy { $0["takeoverClaimId"] == nil })
  }

  // MARK: A takeover after the first start

  /// sbd resolves the checkout again for the takeover, so the takeover sends the folder that the first start sent.
  @Test func aTakeoverSendsTheFolderThatTheStartSent() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: SelfDrivingStart(heldBy: teammate)))
    let model = try await runnable(sbd)
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "working")))
    model.startReportSession(first, on: .mac(folder: "/Users/me/dev/posthog"))
    await settle { model.reportActions[first.id] == .held(teammate) }
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))

    model.startReportSession(first, takeoverClaimId: teammate.claimId)
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }

    let takeover = try #require(args(sbd, "selfdriving-start").last)
    #expect(takeover["path"] == "/Users/me/dev/posthog")
    #expect(takeover["host"] == nil)
    #expect(takeover["takeoverClaimId"] == teammate.claimId.map(JSON.string))
  }

  /// A report with no usable slug needs a folder for the takeover too, and the one that its start sent counts.
  @Test func aTakeoverOfAReportWithNoUsableSlugSendsTheChosenFolder() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: SelfDrivingStart(heldBy: teammate)))
    let report = slugless(nil)
    let model = try await runnable(sbd, report)
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(report, workState: "working")))
    model.startReportSession(report, on: .mac(folder: "/Users/me/dev/chosen"))
    await settle { model.reportActions[report.id] == .held(teammate) }

    model.startReportSession(report, takeoverClaimId: teammate.claimId)
    await settle { sbd.count("selfdriving-start") == 2 }

    #expect(args(sbd, "selfdriving-start").last?["path"] == "/Users/me/dev/chosen")
  }

  /// A plain start never reuses an earlier folder on its own.
  @Test func aStartWithoutAPathSendsNoEarlierFolder() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-start", missingCheckout)
    let model = try await runnable(sbd)
    model.startReportSession(first, on: .mac(folder: "/Users/me/dev/posthog"))
    await settle { model.reportActions[first.id] == .failed(.start, missingCheckout) }

    model.startReportSession(first)
    await settle { sbd.count("selfdriving-start") == 2 }

    #expect(args(sbd, "selfdriving-start").last == ["id": .string(first.id)])
  }

  /// sbd refused the takeover because no one holds the report any more. The fresh read says unclaimed, so Start
  /// shows again.
  @Test func aRefusedTakeoverReadsTheReportAgainSoStartShows() async throws {
    let (model, sbd) = try await held(by: teammate)
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "working")))
    let loads = sbd.count("selfdriving-report")
    model.reloadReport(first.id)
    await settle { sbd.count("selfdriving-report") > loads && !model.showsRun(for: first.id) }
    await grace()
    try #require(!model.showsStart(for: first.id))
    sbd.refuse("selfdriving-start", "no one holds the report any more, so sbd took nothing over. Start it again")
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(first, workState: "unclaimed")))

    model.startReportSession(first, takeoverClaimId: teammate.claimId)
    await settle { model.showsStart(for: first.id) }

    #expect(model.showsStart(for: first.id))
  }

  /// A takeover refused for a missing checkout while the fresh read still names a holder.
  @MainActor
  private func takeoverMissingCheckout() async throws -> (BoardModel, FakeSelfDrivingSbd, claim: String) {
    let (model, sbd) = try await held(by: teammate)
    let claim = try #require(teammate.claimId)
    sbd.refuse("selfdriving-start", missingCheckout)
    model.startReportSession(first, takeoverClaimId: claim)
    await settle {
      model.reportActions[first.id] == .failed(.takeover(claim), missingCheckout)
        && !model.loadingReports.contains(first.id)
    }
    await grace()
    try #require(model.reportActions[first.id] == .failed(.takeover(claim), missingCheckout))
    return (model, sbd, claim)
  }

  /// The footer offers Clone and Choose Folder for the takeover, and they send the takeover again. A plain Start,
  /// Clone, or Choose Folder sends nothing, because the report still has a holder.
  @Test func aTakeoverRefusedForAMissingCheckoutOffersOnlyTheTakeoverAgain() async throws {
    let (model, sbd, claim) = try await takeoverMissingCheckout()

    model.cloneAndStartReport(first)
    model.startReportSession(first, on: .mac(folder: "/Users/me/dev/posthog"))
    await grace()

    #expect(!model.showsStart(for: first.id))
    #expect(model.offersCheckout(for: first.id))
    #expect(model.failedTakeover(of: first.id) == claim)
    #expect(sbd.count("issues-clone") == 0)
    #expect(sbd.count("selfdriving-start") == 2)
  }

  @Test func chooseFolderAfterATakeoverRefusedForAMissingCheckoutTakesTheReportOverThere() async throws {
    let (model, sbd, claim) = try await takeoverMissingCheckout()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))

    model.startReportSession(
      first, on: .mac(folder: "/Users/me/dev/posthog"), takeoverClaimId: model.failedTakeover(of: first.id))
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }

    let retry = try #require(args(sbd, "selfdriving-start").last)
    #expect(retry["path"] == "/Users/me/dev/posthog")
    #expect(retry["takeoverClaimId"] == .string(claim))
  }

  @Test func cloneAfterATakeoverRefusedForAMissingCheckoutTakesTheReportOverInTheClone() async throws {
    let (model, sbd, claim) = try await takeoverMissingCheckout()
    sbd.reply("issues-clone", ["path": "/Users/me/dev/clones/posthog"])
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))

    model.cloneAndStartReport(first, takeoverClaimId: model.failedTakeover(of: first.id))
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }

    #expect(args(sbd, "issues-clone") == [["repo": "PostHog/posthog"]])
    let retry = try #require(args(sbd, "selfdriving-start").last)
    #expect(retry["path"] == "/Users/me/dev/clones/posthog")
    #expect(retry["takeoverClaimId"] == .string(claim))
  }

  /// A read that says no one holds the report ends sbd's `heldBy` answer, so the footer names no former holder and
  /// offers Start.
  @Test func aHolderWhoReleasedTheReportLeavesTheFooter() async throws {
    let (model, sbd) = try await held(by: teammate)
    await settle { !model.loadingReports.contains(first.id) }

    try await load(model, sbd, first, workState: "unclaimed", again: true)

    #expect(model.reportActions[first.id] == nil)
    #expect(model.reportHolderLine(for: first.id, now: nowMs()) == nil)
    #expect(model.takeoverHolder(for: first.id) == nil)
    #expect(model.showsStart(for: first.id))
  }

  // MARK: A start on the devbox

  /// sbd finds the checkout in the devbox's `repos`, so the app sends no folder.
  @Test func aDevboxStartSendsTheHostAndTheProjectAndNoPath() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let model = try await runnable(sbd)
    model.hosts = [devboxHost]
    model.reportGroupPicks[first.id] = "g1"

    model.startReportSession(first, on: .devbox(host: "devbox"))
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }

    #expect(args(sbd, "selfdriving-start") == [["id": .string(first.id), "host": "devbox", "group": "g1"]])
    #expect(model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name))
  }

  /// sbd reads config.json again for each start, so its answer decides, and the footer shows the reason.
  @Test func aStartOnADevboxThatTheAppNoLongerListsShowsSbdsReason() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-start", "no host named devbox")
    let model = try await runnable(sbd)

    model.startReportSession(first, on: .devbox(host: "devbox"))
    await settle { model.reportActions[first.id] == .failed(.start, "no host named devbox") }

    #expect(model.reportActions[first.id] == .failed(.start, "no host named devbox"))
    #expect(args(sbd, "selfdriving-start") == [["id": .string(first.id), "host": "devbox"]])
  }

  /// A devbox start that sbd answered with `teammate` as the holder, whose claim the loaded detail names too.
  /// `before` runs before that start.
  @MainActor
  private func heldOnDevbox(
    _ before: @MainActor (BoardModel, FakeSelfDrivingSbd) async throws -> Void = { _, _ in }
  ) async throws -> (BoardModel, FakeSelfDrivingSbd) {
    let sbd = FakeSelfDrivingSbd()
    let model = try await runnable(sbd)
    model.hosts = [devboxHost]
    try await before(model, sbd)
    try await holdStart(model, sbd, on: .devbox(host: "devbox"))
    return (model, sbd)
  }

  /// Starts the report on the target, and waits for the `heldBy` answer and the read after it.
  @MainActor
  private func holdStart(
    _ model: BoardModel, _ sbd: FakeSelfDrivingSbd, _ report: InboxReport = first, on target: ReportTarget?
  ) async throws {
    sbd.reply("selfdriving-start", try JSON(encoding: SelfDrivingStart(heldBy: teammate)))
    sbd.reply(
      "selfdriving-report",
      try JSON(encoding: reportDetailFixture(report, workState: "working", assignee: assignee(teammate))))
    model.startReportSession(report, on: target)
    await settle { model.reportActions[report.id] == .held(teammate) && !model.loadingReports.contains(report.id) }
    try #require(model.reportActions[report.id] == .held(teammate))
  }

  /// A start on the target that sbd refused, while no one holds the report.
  @MainActor
  private func refuseStart(
    _ model: BoardModel, _ sbd: FakeSelfDrivingSbd, on target: ReportTarget?, _ reason: String
  ) async throws {
    sbd.refuse("selfdriving-start", reason)
    model.startReportSession(first, on: target)
    await settle { model.reportActions[first.id] == .failed(.start, reason) && model.showsStart(for: first.id) }
    try #require(model.reportActions[first.id] == .failed(.start, reason))
    try #require(model.showsStart(for: first.id))
  }

  /// Presses the confirmation's Take Over and returns what it sent. The report has a repository, so nothing asks for a
  /// folder.
  @MainActor
  private func confirmedTakeover(_ model: BoardModel, _ sbd: FakeSelfDrivingSbd) async throws -> [String: JSON] {
    let starts = sbd.count("selfdriving-start")
    var asked = false
    model.confirmTakeover(of: first) {
      asked = true
      return "/Users/me/dev/chosen"
    }
    await settle { sbd.count("selfdriving-start") > starts }
    #expect(!asked)
    #expect(sbd.count("selfdriving-start") == starts + 1)
    return try #require(args(sbd, "selfdriving-start").last)
  }

  @Test func aTakeoverAfterADevboxStartGoesToTheSameDevbox() async throws {
    let (model, sbd) = try await heldOnDevbox()

    let takeover = try await confirmedTakeover(model, sbd)

    #expect(takeover["host"] == "devbox")
    #expect(takeover["path"] == nil)
    #expect(takeover["takeoverClaimId"] == teammate.claimId.map(JSON.string))
  }

  /// The devbox replaces the folder of an earlier start, because sbd refuses a request with both.
  @Test func aTakeoverAfterAFolderAndThenTheDevboxSendsOnlyTheDevbox() async throws {
    let (model, sbd) = try await heldOnDevbox { model, sbd in
      try await self.refuseStart(model, sbd, on: .mac(folder: "/Users/me/dev/posthog"), "git failed")
    }

    let takeover = try await confirmedTakeover(model, sbd)

    #expect(takeover["host"] == "devbox")
    #expect(takeover["path"] == nil)
  }

  /// The last start went to this Mac, so its takeover does too.
  @Test func aTakeoverAfterTheDevboxAndThenAPlainStartStaysOnThisMac() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = try await runnable(sbd)
    model.hosts = [devboxHost]
    try await refuseStart(model, sbd, on: .devbox(host: "devbox"), boxStarting)
    try await holdStart(model, sbd, on: nil)

    let takeover = try await confirmedTakeover(model, sbd)

    #expect(args(sbd, "selfdriving-start").map { $0["host"] } == ["devbox", nil, nil])
    #expect(takeover["path"] == nil)
    #expect(takeover["takeoverClaimId"] == teammate.claimId.map(JSON.string))
  }

  // MARK: A refused takeover

  /// A takeover on the devbox that sbd refused with `reason`, after which the read of the report answers `detail`.
  @MainActor
  private func refusedTakeover(
    _ reason: String = boxStarting, detail: (workState: String, holder: ReportHolder?) = ("working", teammate),
    named: Bool = true
  ) async throws -> (BoardModel, FakeSelfDrivingSbd) {
    let (model, sbd) = try await heldOnDevbox()
    sbd.refuse("selfdriving-start", reason)
    sbd.reply(
      "selfdriving-report",
      try JSON(
        encoding: reportDetailFixture(
          first, workState: detail.workState, assignee: detail.holder.map { assignee($0, named: named) } ?? .null)))
    let loads = sbd.count("selfdriving-report")
    _ = try await confirmedTakeover(model, sbd)
    await settle { sbd.count("selfdriving-report") > loads && !model.loadingReports.contains(first.id) }
    try #require(model.reportActions[first.id]?.message == reason)
    return (model, sbd)
  }

  /// A stopped devbox refuses the first takeover while it starts, so the pane offers the same takeover again.
  @Test func aTakeoverRefusedWhileTheDevboxStartsIsOfferedAgain() async throws {
    let (model, sbd) = try await refusedTakeover()

    #expect(model.takeoverHolder(for: first.id) != nil)
    let line = try #require(model.reportHolderLine(for: first.id, now: nowMs()))
    #expect(line.contains(teammate.name), "\(line)")
    sbd.reply("selfdriving-start", try JSON(encoding: sessionStarted))
    let again = try await confirmedTakeover(model, sbd)
    await settle { model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name) }

    #expect(again["host"] == "devbox")
    #expect(again["path"] == nil)
    #expect(again["takeoverClaimId"] == teammate.claimId.map(JSON.string))
    #expect(model.reportActions[first.id] == .sessionStarted(id: session.id, name: session.name))
  }

  /// sbd offers the takeover of a claim that names its person by uuid alone, and calls that person Someone. The pane
  /// offers the same takeover again, under the same name.
  @Test func aTakeoverRefusedForAHolderWithoutANameIsOfferedAgain() async throws {
    let (model, sbd) = try await refusedTakeover(named: false)

    let holder = try #require(model.takeoverHolder(for: first.id))
    #expect(holder.name == ReportHolder.unnamed)
    let line = try #require(model.reportHolderLine(for: first.id, now: nowMs()))
    #expect(line.contains(ReportHolder.unnamed), "\(line)")
    let again = try await confirmedTakeover(model, sbd)

    #expect(again["host"] == "devbox")
    #expect(again["takeoverClaimId"] == teammate.claimId.map(JSON.string))
  }

  /// Without a refused takeover, the pane names no holder whose claim names no person.
  @Test func aHolderWithoutANameShowsNoLineWithoutARefusedTakeover() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = try await runnable(sbd)

    try await load(model, sbd, first, workState: "working", assignee: assignee(teammate, named: false), again: true)

    #expect(model.reportHolderLine(for: first.id, now: nowMs()) == nil)
    #expect(model.takeoverHolder(for: first.id) == nil)
  }

  /// The user confirmed the takeover of one claim, so only that claim can be taken over again.
  @Test(
    arguments: [
      Named("another claim", ("working", otherTeammate, true)),
      Named("another claim without a name", ("working", otherTeammate, false)),
      Named("a claim without an id", ("working", noClaimId, true)), Named("no claim", ("working", nil, true)),
      Named("an unclaimed report", ("unclaimed", nil, true)),
      Named("an unclaimed report that names the claim", ("unclaimed", teammate, false)),
    ] as [Named<(workState: String, holder: ReportHolder?, named: Bool)>])
  func aRefusedTakeoverIsNotOfferedAgainOnceTheClaimChanged(
    _ detail: Named<(workState: String, holder: ReportHolder?, named: Bool)>
  ) async throws {
    let (model, sbd) = try await refusedTakeover(
      detail: (detail.value.workState, detail.value.holder), named: detail.value.named)

    #expect(model.takeoverHolder(for: first.id) == nil)
    model.startReportSession(first, takeoverClaimId: teammate.claimId)
    model.confirmTakeover(of: first) { nil }
    await grace()

    #expect(sbd.count("selfdriving-start") == 2)
  }

  /// The loaded detail may name a holder who is gone, so the offer waits for the read.
  @Test func aRefusedTakeoverIsNotOfferedWhileTheReportIsRead() async throws {
    let (model, sbd) = try await refusedTakeover()
    model.loadingReports.insert(first.id)

    #expect(model.takeoverHolder(for: first.id) == nil)
    model.startReportSession(first, takeoverClaimId: teammate.claimId)
    await grace()
    #expect(sbd.count("selfdriving-start") == 2)

    model.loadingReports.remove(first.id)
    #expect(model.takeoverHolder(for: first.id) != nil)
  }

  /// The answer of a read that started before the refusal can name a holder who is gone, so the offer waits for the
  /// answer of the last read. `landed` is the number of answers that came, and the second names `holder`.
  @Test(
    arguments: [
      Named("the earlier answer alone", (1, teammate, false)),
      Named("both answers, the same claim", (2, teammate, true)),
      Named("both answers, another claim", (2, otherTeammate, false)),
    ] as [Named<(landed: Int, holder: ReportHolder, offered: Bool)>])
  func aRefusedTakeoverWaitsForTheLastReadOfTheReport(
    _ row: Named<(landed: Int, holder: ReportHolder, offered: Bool)>
  ) async throws {
    let (model, sbd) = try await heldOnDevbox()
    let reads = HeldReads(
      try [teammate, row.value.holder].map {
        try JSON(encoding: reportDetailFixture(first, workState: "working", assignee: assignee($0)))
      })
    defer { reads.releaseAll() }
    model.send = reads.send(over: sbd)
    model.reloadReport(first.id)
    sbd.refuse("selfdriving-start", boxStarting)
    _ = try await confirmedTakeover(model, sbd)
    await settle { model.reportActions[first.id]?.message == boxStarting }
    try #require(model.reportActions[first.id]?.message == boxStarting)

    reads.release(0)
    await settle { reads.count == 2 }
    if row.value.landed == 2 {
      reads.release(1)
      await settle { !model.loadingReports.contains(first.id) }
    }
    await grace()

    #expect((model.takeoverHolder(for: first.id) != nil) == row.value.offered)
    #expect(model.loadingReports.contains(first.id) == (row.value.landed == 1))
  }

  /// Run and Start hide until the answer of the last read lands, whatever an earlier read's answer says.
  @Test(
    arguments: [
      Named("unclaimed, then claimed", (["unclaimed", "working"], 1, false)),
      Named("unclaimed, then claimed, both landed", (["unclaimed", "working"], 2, false)),
      Named("claimed, then unclaimed", (["working", "unclaimed"], 1, false)),
      Named("claimed, then unclaimed, both landed", (["working", "unclaimed"], 2, true)),
    ] as [Named<(states: [String], landed: Int, shows: Bool)>])
  func runWaitsForTheLastReadOfTheReport(_ row: Named<(states: [String], landed: Int, shows: Bool)>) async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = try await runnable(sbd)
    let reads = HeldReads(
      try row.value.states.map {
        try JSON(
          encoding: reportDetailFixture(first, workState: $0, assignee: $0 == "working" ? assignee(teammate) : .null))
      })
    defer { reads.releaseAll() }
    model.send = reads.send(over: sbd)
    model.reloadReport(first.id)
    model.reloadReport(first.id)

    reads.release(0)
    await settle { reads.count == 2 }
    if row.value.landed == 2 {
      reads.release(1)
      await settle { !model.loadingReports.contains(first.id) }
    }
    await grace()

    #expect(model.showsRun(for: first.id) == row.value.shows)
    #expect(model.loadingReports.contains(first.id) == (row.value.landed == 1))
  }

  /// A changed list starts no read of a report whose read is on its way, so the answer of the read after the refusal
  /// brings the offer back. `duringRead` is the read that was on its way when the list came.
  @Test(arguments: [0, 1])
  func aListDuringAReadLeavesTheOfferToTheLastRead(duringRead: Int) async throws {
    let (model, sbd) = try await heldOnDevbox()
    let claimed = try JSON(encoding: reportDetailFixture(first, workState: "working", assignee: assignee(teammate)))
    let reads = HeldReads([claimed, claimed, claimed])
    defer { reads.releaseAll() }
    model.send = reads.send(over: sbd)
    model.reloadReport(first.id)
    let list = selfDrivingListFixture([first])
    try #require(model.selfDrivingList != list)
    if duringRead == 0 { model.apply(selfDrivingList: list) }
    sbd.refuse("selfdriving-start", boxStarting)
    _ = try await confirmedTakeover(model, sbd)
    await settle { model.reportActions[first.id]?.message == boxStarting }
    try #require(model.reportActions[first.id]?.message == boxStarting)
    reads.release(0)
    await settle { reads.count == 2 }
    if duringRead == 1 { model.apply(selfDrivingList: list) }

    reads.release(1)
    await settle { model.takeoverHolder(for: first.id) != nil }
    await grace()

    #expect(model.takeoverHolder(for: first.id) != nil)
    #expect(reads.count == 2)
  }

  /// sbd may have refused the folder itself, so the next takeover on this Mac doesn't send it again. A report without a
  /// repository asks for another folder, and sbd finds the checkout of the others.
  @Test(arguments: ["PostHog/posthog", nil] as [String?])
  func aTakeoverRefusedOnThisMacForgetsItsFolder(_ slug: String?) async throws {
    let sbd = FakeSelfDrivingSbd()
    let report = slugless(slug)
    let model = try await runnable(sbd, report)
    try await holdStart(model, sbd, report, on: .mac(folder: "/Users/me/dev/wrong"))
    sbd.refuse("selfdriving-start", "/Users/me/dev/wrong isn't in a git repository")
    model.confirmTakeover(of: report) { nil }
    await settle { model.reportActions[report.id]?.message != nil && !model.loadingReports.contains(report.id) }
    try #require(args(sbd, "selfdriving-start").last?["path"] == "/Users/me/dev/wrong")
    try #require(model.takeoverHolder(for: report.id) != nil)

    model.confirmTakeover(of: report) { "/Users/me/dev/right" }
    await settle { sbd.count("selfdriving-start") == 3 }

    try #require(sbd.count("selfdriving-start") == 3)
    let again = try #require(args(sbd, "selfdriving-start").last)
    #expect(again["path"] == (slug == nil ? "/Users/me/dev/right" : nil))
    #expect(again["takeoverClaimId"] == teammate.claimId.map(JSON.string))
  }

  /// The plain start names no folder, and sbd answers its holder before it looks for a checkout.
  @Test func aStartRefusedOnThisMacForgetsItsFolderForALaterTakeover() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = try await runnable(sbd)
    try await refuseStart(
      model, sbd, on: .mac(folder: "/Users/me/dev/wrong"), "/Users/me/dev/wrong isn't in a git repository")
    try await holdStart(model, sbd, on: nil)

    model.confirmTakeover(of: first) { nil }
    await settle { sbd.count("selfdriving-start") == 3 }

    try #require(sbd.count("selfdriving-start") == 3)
    let takeover = try #require(args(sbd, "selfdriving-start").last)
    #expect(takeover["path"] == nil)
    #expect(takeover["takeoverClaimId"] == teammate.claimId.map(JSON.string))
  }

  // MARK: Clone and Choose Folder after a devbox refusal

  /// Clone and Choose Folder start on this Mac, so a refusal of a devbox start offers neither, whatever its text says.
  /// The same refusal of a start on this Mac offers both.
  @Test func aDevboxStartRefusedForAMissingCheckoutOffersNoClone() async throws {
    let sbd = FakeSelfDrivingSbd()
    let model = try await runnable(sbd)
    model.hosts = [devboxHost]

    try await refuseStart(model, sbd, on: .devbox(host: "devbox"), missingCheckout)
    #expect(!model.offersCheckout(for: first.id))
    #expect(model.failedTakeover(of: first.id) == nil)

    try await refuseStart(model, sbd, on: nil, missingCheckout)
    await settle { sbd.count("selfdriving-start") == 2 && model.offersCheckout(for: first.id) }
    #expect(model.offersCheckout(for: first.id))
  }

  /// The footer offers the takeover on the devbox again instead.
  @Test func aDevboxTakeoverRefusedForAMissingCheckoutOffersNoClone() async throws {
    let (model, _) = try await refusedTakeover(missingCheckout)

    #expect(!model.offersCheckout(for: first.id))
    #expect(model.failedTakeover(of: first.id) == nil)
    #expect(model.takeoverHolder(for: first.id) != nil)
  }
}
