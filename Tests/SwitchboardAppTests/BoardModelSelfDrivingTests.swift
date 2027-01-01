import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

private func at(_ place: NavLocation.Place) -> NavLocation { NavLocation(place: place, terminal: false) }

/// Long enough for a request that the model queues to reach `send`.
private func grace() async { try? await Task.sleep(nanoseconds: 300_000_000) }

private let firstViews: [MainView] = [.inbox, .sessions, .board, .chats, .issues, .loops]

private let p0 = reportFixture("a0", priority: "P0", createdAt: "2026-11-20T10:00:00Z")
private let p1 = reportFixture("a1", priority: "P1", createdAt: "2026-11-21T10:00:00Z")
private let p2 = reportFixture("a2", priority: "P2", createdAt: "2026-11-22T10:00:00Z")
/// A P0 whose tags hold none of the configured tags.
private let p0Billing = reportFixture("b0", priority: "P0", tags: ["billing"])

/// A work session in `repository` that belongs to `group`.
private func repoSession(_ id: String, repository: String, group: String) -> SessionSummary {
  var s = needsItem(id)
  s.repository = repository
  s.group = group
  return s
}

@MainActor
@Suite struct BoardModelSelfDrivingTests {
  // MARK: The shown rule

  /// Before sbd's first `selfdriving` answer, the view is hidden.
  @Test func withNoListTheRailOffersTheOtherViews() {
    #expect(offlineModel().shownMainViews == firstViews)
  }

  @Test(arguments: SelfDrivingHiddenBy.allCases)
  func aListThatIsNotShownHidesTheView(_ hiddenBy: SelfDrivingHiddenBy) {
    let model = offlineModel()

    model.apply(selfDrivingList: selfDrivingListFixture(hiddenBy: hiddenBy))

    #expect(model.shownMainViews == firstViews)
  }

  @Test func aShownListAddsTheViewAfterLoops() {
    let model = offlineModel()

    model.apply(selfDrivingList: selfDrivingListFixture())

    #expect(model.shownMainViews == firstViews + [.selfDriving])
  }

  /// A key error does not hide the view, because the view shows how to add a key.
  @Test(arguments: [SelfDrivingError.Code.noKey, .refused, .scope, .other])
  func aReadErrorKeepsTheViewShown(_ code: SelfDrivingError.Code) {
    let model = offlineModel()

    model.apply(selfDrivingList: selfDrivingListFixture(error: SelfDrivingError(code: code, message: "no")))

    #expect(model.shownMainViews.contains(.selfDriving))
  }

  // MARK: Opening the view reads the list

  @Test(arguments: [60, 0])
  func refreshSendsTheMaxAgeAndAppliesTheReply(_ seconds: Int) async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-refresh", try JSON(encoding: selfDrivingListFixture([p2])))
    let model = offlineModel()
    model.send = sbd.send

    model.refreshSelfDriving(olderThan: seconds)
    await settle { model.shownMainViews.contains(.selfDriving) }

    #expect(sbd.sent.value.first?.op == "selfdriving-refresh")
    #expect(sbd.sent.value.first?.args == ["maxAgeSeconds": .number(Double(seconds))])
    #expect(model.shownReports.map(\.id) == [p2.id])
  }

  // MARK: Falling back when the view hides (Risk 6)

  @Test(arguments: SelfDrivingHiddenBy.allCases)
  func onTheViewAReplyThatHidesItMovesToTheInbox(_ hiddenBy: SelfDrivingHiddenBy) throws {
    let model = selfDrivingModel([p2])
    model.show(.selfDriving)
    try #require(model.mainView == .selfDriving)

    model.apply(selfDrivingList: selfDrivingListFixture([p2], hiddenBy: hiddenBy))

    #expect(model.mainView == .inbox)
    #expect(model.shownMainViews.contains(model.mainView))
    #expect(model.history.current == model.location)
  }

  /// The view under a selected session is still the main view. Clearing the selection later must not land on it.
  @Test func aReplyThatHidesTheViewUnderASelectedSessionMovesTheMainViewAndKeepsTheSelection() throws {
    let model = selfDrivingModel([p2], sessions: [needsItem("a")])
    model.show(.selfDriving)
    model.selection = "a"
    try #require(model.mainView == .selfDriving)

    model.apply(selfDrivingList: selfDrivingListFixture([p2], hiddenBy: .disabled))

    #expect(model.mainView == .inbox)
    #expect(model.selection == "a")
  }

  @Test(arguments: [MainView.inbox, .board, .issues, .loops])
  func aReplyThatHidesTheViewLeavesAnotherMainViewAlone(_ view: MainView) {
    let model = selfDrivingModel([p2])
    model.show(view)

    model.apply(selfDrivingList: selfDrivingListFixture([p2], hiddenBy: .disabled))

    #expect(model.mainView == view)
  }

  /// Settings ▸ Self-driving turns the feature off while the main window shows it.
  @Test func savingTheFeatureOffWhileOnTheViewMovesToTheInbox() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-settings", try JSON(encoding: selfDrivingListFixture([p2], hiddenBy: .disabled)))
    let model = selfDrivingModel([p2])
    model.send = sbd.send
    model.show(.selfDriving)

    model.saveSelfDrivingSettings(enabled: false, projectId: 2, reviewers: [reviewerTeam], tags: [flagsTag]) { _ in }
    await settle { model.mainView != .selfDriving }

    #expect(model.mainView == .inbox)
  }

  /// ⌘5 and the View menu call `show`. While the view is hidden they do nothing.
  @Test(arguments: [MainView.inbox, .board, .issues, .loops])
  func showingTheHiddenViewStaysPut(_ view: MainView) {
    let model = offlineModel()
    model.show(view)
    let entries = model.history.entries.count

    model.show(.selfDriving)

    #expect(model.mainView == view)
    #expect(model.history.entries.count == entries)
  }

  /// `show` clears the selection before it sets the main view. While hidden it must change neither.
  @Test func showingTheHiddenViewFromASelectedSessionKeepsTheSelection() {
    let model = appliedModel([needsItem("a")])
    model.selection = "a"
    let entries = model.history.entries.count

    model.show(.selfDriving)

    #expect(model.selection == "a")
    #expect(model.history.entries.count == entries)
  }

  @Test(arguments: SelfDrivingHiddenBy.allCases)
  func showingTheViewThatAReplyHidStaysPut(_ hiddenBy: SelfDrivingHiddenBy) {
    let model = selfDrivingModel()
    model.apply(selfDrivingList: selfDrivingListFixture(hiddenBy: hiddenBy))
    model.show(.board)

    model.show(.selfDriving)

    #expect(model.mainView == .board)
  }

  @Test func showingTheShownViewGoesThere() {
    let model = selfDrivingModel([p2])

    model.show(.selfDriving)

    #expect(model.mainView == .selfDriving)
    #expect(model.location == at(.selfDriving))
    #expect(model.history.current == model.location)
  }

  // MARK: History

  @Test func theHistoryLabelIsTheViewTitle() {
    #expect(selfDrivingModel().label(for: at(.selfDriving)) == "Self-driving")
  }

  @Test func theResolverKeepsTheShownPlace() {
    let model = selfDrivingModel()

    #expect(model.resolver()(at(.selfDriving)) == at(.selfDriving))
  }

  @Test(arguments: [nil, .disabled, .noReviewers, .noProject] as [SelfDrivingHiddenBy?])
  func theResolverDropsTheHiddenPlace(_ hiddenBy: SelfDrivingHiddenBy?) {
    let model = offlineModel()
    if let hiddenBy { model.apply(selfDrivingList: selfDrivingListFixture(hiddenBy: hiddenBy)) }

    #expect(model.resolver()(at(.selfDriving)) == nil)
  }

  @Test func backSkipsTheViewOnceItHides() throws {
    let model = selfDrivingModel([p2])
    model.show(.selfDriving)
    model.show(.board)

    model.apply(selfDrivingList: selfDrivingListFixture([p2], hiddenBy: .disabled))
    model.goBack()

    #expect(model.mainView == .inbox)
    #expect(model.history.current == model.location)
  }

  @Test func forwardSkipsTheViewOnceItHides() throws {
    let model = selfDrivingModel([p2])
    model.show(.board)
    model.show(.selfDriving)
    model.show(.issues)
    model.goBack()
    model.goBack()
    try #require(model.mainView == .board)

    model.apply(selfDrivingList: selfDrivingListFixture([p2], hiddenBy: .disabled))
    model.goForward()

    #expect(model.mainView == .issues)
    #expect(model.history.current == model.location)
  }

  @Test func recentPlacesLeaveOutTheHiddenView() {
    let model = selfDrivingModel([p2])
    model.show(.selfDriving)
    model.show(.board)
    #expect(model.recentPlaces.contains(at(.selfDriving)))

    model.apply(selfDrivingList: selfDrivingListFixture([p2], hiddenBy: .disabled))

    #expect(!model.recentPlaces.contains(at(.selfDriving)))
  }

  /// `SB_HISTORY` names each main view. Any other name is a session id.
  @Test(
    arguments: zip(
      ["inbox", "board", "issues", "loops", "selfdriving", "swb_ab12c"],
      [MainView.inbox, .board, .issues, .loops, .selfDriving, nil] as [MainView?]))
  func theHistoryHookNamesEachMainView(_ name: String, _ view: MainView?) {
    #expect(MainView(historyName: name) == view)
  }

  // MARK: The flags chip

  @Test func theChipIsOnWithAnEmptyStore() throws {
    let name = "selfdriving-chip-tests-" + UUID().uuidString
    let store = try #require(UserDefaults(suiteName: name))
    defer { store.removePersistentDomain(forName: name) }

    #expect(orgFilterModel(store: store).selfDrivingFlagsOnly)
  }

  @Test func theChipIsOnWithoutAStore() {
    #expect(orgFilterModel(store: nil).selfDrivingFlagsOnly)
  }

  @Test func turningTheChipOffIsSavedAndReadByTheNextModel() throws {
    let name = "selfdriving-chip-tests-" + UUID().uuidString
    let store = try #require(UserDefaults(suiteName: name))
    defer { store.removePersistentDomain(forName: name) }
    let first = orgFilterModel(store: store)

    first.selfDrivingFlagsOnly = false

    #expect(store.object(forKey: "selfDrivingFlagsOnly") as? Bool == false)
    #expect(!orgFilterModel(store: store).selfDrivingFlagsOnly)
    first.selfDrivingFlagsOnly = true
    #expect(orgFilterModel(store: store).selfDrivingFlagsOnly)
  }

  @Test func withoutAStoreTurningTheChipOffSavesNothing() {
    let before = UserDefaults.standard.object(forKey: "selfDrivingFlagsOnly") as? Bool
    let model = orgFilterModel(store: nil)

    model.selfDrivingFlagsOnly = false

    #expect(UserDefaults.standard.object(forKey: "selfDrivingFlagsOnly") as? Bool == before)
    #expect(orgFilterModel(store: nil).selfDrivingFlagsOnly)
  }

  /// A report's tag matches a configured tag when the two are equal ignoring case. A prefix, a longer tag, or
  /// padding does not match.
  @Test(
    arguments: zip(
      [
        [flagsTag], ["FLAGS-X"], ["Cohorts-X"], ["billing", flagsTag], ["billing"], ["flags"], ["flags-x-extra"],
        [" flags-x"], [""], [],
      ] as [[String]],
      [true, true, true, true, false, false, false, false, false, false]))
  func theChipKeepsOnlyReportsWithAConfiguredTag(_ tags: [String], _ kept: Bool) {
    let report = reportFixture("c1", tags: tags)
    let model = selfDrivingModel([report], tags: [flagsTag, "cohorts-x"])

    #expect(model.shownReports.map(\.id) == (kept ? ["c1"] : []))
    model.selfDrivingFlagsOnly = false
    #expect(model.shownReports.map(\.id) == ["c1"])
  }

  /// The chip filters by the tags in sbd's reply, not by the default tags.
  @Test func theChipReadsTheRepliesTags() {
    let model = selfDrivingModel([reportFixture("c1", tags: ["feature-flags"])], tags: [flagsTag])

    #expect(model.shownReports.isEmpty)
  }

  /// sbd sorts the list, so the app keeps the order of sbd's answer.
  @Test func shownReportsKeepTheOrderOfSbdsAnswer() {
    let model = selfDrivingModel()
    var list = selfDrivingListFixture()
    list.reports = [p2, reportFixture("e9", priority: nil), p1, p0]

    model.apply(selfDrivingList: list)

    #expect(model.shownReports.map(\.id) == [p2.id, "e9", p1.id, p0.id])
  }

  // MARK: Counts

  @Test func thePickerCountAndTheRedBadgeFollowTheChip() {
    let model = selfDrivingModel([p0, p1, p2, p0Billing])

    #expect(model.viewCount(.selfDriving, now: 0) == 3)
    #expect(model.urgentReportCount == 2)

    model.selfDrivingFlagsOnly = false

    #expect(model.viewCount(.selfDriving, now: 0) == 4)
    #expect(model.urgentReportCount == 3)
  }

  @Test func aP0OutsideTheTagsDoesNotCountWhileTheChipIsOn() {
    let model = selfDrivingModel([p0Billing])

    #expect(model.viewCount(.selfDriving, now: 0) == 0)
    #expect(model.urgentReportCount == 0)
  }

  @Test func withNoListTheCountsAreZero() {
    let model = offlineModel()

    #expect(model.viewCount(.selfDriving, now: 0) == 0)
    #expect(model.urgentReportCount == 0)
  }

  // MARK: Focus and keys

  @Test func theCurrentReportIsTheFirstShownReportWithNoFocus() {
    #expect(selfDrivingModel([p2, p0]).currentReport?.id == p0.id)
  }

  @Test func aFocusOnAReportTheChipHidesFallsBackToTheFirstRow() {
    let model = selfDrivingModel([p2, p0Billing])
    model.selfDrivingFlagsOnly = false
    model.reportFocus = p0Billing.id
    #expect(model.currentReport?.id == p0Billing.id)

    model.selfDrivingFlagsOnly = true

    #expect(model.currentReport?.id == p2.id)
  }

  @Test func moveReportStepsThroughTheShownOrderAndWraps() {
    let model = selfDrivingModel([p2, p1, p0])

    model.moveReport(by: 1)
    #expect(model.currentReport?.id == p1.id)
    model.moveReport(by: 1)
    model.moveReport(by: 1)
    #expect(model.currentReport?.id == p0.id)
  }

  @Test func nextSessionOnTheViewMovesTheReport() {
    let model = selfDrivingModel([p0, p1])
    model.show(.selfDriving)

    model.selectAdjacentSession(by: 1)

    #expect(model.currentReport?.id == p1.id)
    #expect(model.selection == nil)
  }

  @Test func theViewTargetsItsOwnListForFocusAndHasNoTerminal() {
    let model = selfDrivingModel([p0])
    model.show(.selfDriving)

    #expect(model.listFocusTarget == .selfDriving)
    #expect(model.terminalTarget == nil)
  }

  // MARK: Settings ▸ Self-driving

  @Test func saveSendsTheFourSettings() async {
    let sent = await firstRequest { model in
      model.saveSelfDrivingSettings(enabled: true, projectId: 7, reviewers: [reviewerTeam], tags: [flagsTag]) { _ in }
    }

    #expect(sent.op == "selfdriving-settings")
    #expect(
      sent.args == [
        "enabled": true, "projectId": 7, "reviewers": .array([.string(reviewerTeam)]),
        "tags": .array([.string(flagsTag)]),
      ])
  }

  @Test func aSavedListIsAppliedAndDoneGetsNoRefusal() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-settings", try JSON(encoding: selfDrivingListFixture([p2])))
    let model = offlineModel()
    model.send = sbd.send
    var refusal: String?? = nil

    model.saveSelfDrivingSettings(enabled: true, projectId: 2, reviewers: [reviewerTeam], tags: [flagsTag]) {
      refusal = .some($0)
    }
    await settle { refusal != nil }

    #expect(refusal == .some(nil))
    #expect(model.shownMainViews.contains(.selfDriving))
  }

  /// Settings is its own window, so sbd's refusal reaches the pane and not the main window's banner.
  @Test func aRefusedSaveReachesDoneAndNotTheBanner() async {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-settings", "team-a isn't a PostHog user UUID")
    let model = offlineModel()
    model.send = sbd.send
    var refusal: String?? = nil

    model.saveSelfDrivingSettings(enabled: true, projectId: 2, reviewers: ["team-a"], tags: [flagsTag]) {
      refusal = .some($0)
    }
    await settle { refusal != nil }
    await grace()

    #expect(refusal == .some("team-a isn't a PostHog user UUID"))
    #expect(model.actionError == nil)
    #expect(model.selfDrivingList == nil)
  }

  // MARK: A session that works on the report

  /// After a restart the app has no action for the report, so the session's report link shows Open Session.
  @Test func aSessionForTheReportIsTheReportsSessionOnAFreshModel() {
    let model = selfDrivingModel([p0, p1], sessions: [needsItem("a"), reportSessionFixture("swb_r1abc", on: p0)])

    #expect(model.reportSession(for: p0.id)?.id == "swb_r1abc")
    #expect(model.reportSession(for: p1.id) == nil)
  }

  /// sbd's live-session check compares the ids ignoring case, so the app finds the same session sbd would name.
  @Test(arguments: ["a0", "A0"])
  func theReportsSessionMatchesTheIdIgnoringCase(_ linked: String) {
    let model = selfDrivingModel([p0], sessions: [reportSessionFixture("swb_r1abc", on: p0, reportId: linked)])

    #expect(model.reportSession(for: p0.id)?.id == "swb_r1abc")
  }

  /// A stopped session still holds the claim until it is removed, and sbd refuses a second Start for it.
  @Test func aStoppedSessionIsStillTheReportsSession() {
    var stopped = reportSessionFixture("swb_r1abc", on: p0)
    stopped.live = false
    let model = selfDrivingModel([p0], sessions: [stopped])

    #expect(model.reportSession(for: p0.id)?.id == "swb_r1abc")
  }

  /// With a session on the report, the footer shows Open Session, so neither Start nor Run sends anything.
  @Test func aReportWithASessionSendsNoStartOrRun() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-report", try JSON(encoding: reportDetailFixture(p0, workState: "unclaimed")))
    let model = selfDrivingModel([p0], sessions: [reportSessionFixture("swb_r1abc", on: p0)])
    model.send = sbd.send
    model.reportFocus = p0.id
    model.loadReport(p0.id)
    await settle { model.reportDetails[p0.id] != nil }

    model.startReportSession(p0)
    model.cloneAndStartReport(p0)
    model.runReport(p0)
    await grace()

    #expect(sbd.count("selfdriving-start") == 0)
    #expect(sbd.count("issues-clone") == 0)
    #expect(sbd.count("selfdriving-run") == 0)
  }

  // MARK: The project picker

  /// The picker starts on the project that holds the most sessions in the report's repository, as Issues does.
  @Test func theReportsProjectDefaultsToTheGroupWithTheMostSessionsInItsRepository() {
    let sessions = [
      repoSession("s1", repository: "posthog/posthog", group: "g1"),
      repoSession("s2", repository: "PostHog/posthog", group: "g2"),
      repoSession("s3", repository: "PostHog/posthog", group: "g2"),
      repoSession("s4", repository: "haacked/switchboard", group: "g3"),
    ]
    let model = selfDrivingModel([p0], sessions: sessions)

    #expect(model.reportGroup(p0) == "g2")
  }

  @Test func aPickedProjectWinsOverTheDefault() {
    let model = selfDrivingModel([p0], sessions: [repoSession("s1", repository: "PostHog/posthog", group: "g1")])

    model.reportGroupPicks[p0.id] = "g9"

    #expect(model.reportGroup(p0) == "g9")
  }

  /// Picking no project is a pick, so the default does not come back.
  @Test func pickingNoProjectWinsOverTheDefault() {
    let model = selfDrivingModel([p0], sessions: [repoSession("s1", repository: "PostHog/posthog", group: "g1")])

    model.reportGroupPicks[p0.id] = .some(nil)

    #expect(model.reportGroup(p0) == nil)
  }

  @Test func aPickForOneReportLeavesAnotherOnItsDefault() {
    let model = selfDrivingModel([p0, p1], sessions: [repoSession("s1", repository: "PostHog/posthog", group: "g1")])

    model.reportGroupPicks[p0.id] = "g9"

    #expect(model.reportGroup(p1) == "g1")
  }

  @Test(arguments: [nil, "", "../../etc"] as [String?])
  func aReportWithNoUsableSlugHasNoDefaultProject(_ slug: String?) {
    let report = reportFixture("c0", repoSlug: slug)
    let model = selfDrivingModel(
      [report],
      sessions: [
        repoSession("s1", repository: "../../etc", group: "g1"), repoSession("s2", repository: "", group: "g2"),
      ])

    #expect(model.reportGroup(report) == nil)
  }

  // MARK: Release

  /// The session menu's release gives up the claim and keeps the session.
  @Test func releaseSendsTheSession() async {
    let sbd = FakeSelfDrivingSbd()
    let model = offlineModel()
    model.send = sbd.send

    model.releaseReport(session: "swb_r1abc")
    await sbd.sent.wait(for: "selfdriving-release")

    #expect(sbd.count("selfdriving-release") == 1)
    #expect(sbd.sent.value.first { $0.op == "selfdriving-release" }?.args == ["session": "swb_r1abc"])
  }

  // MARK: What the footer and the header say

  @Test(
    arguments: zip(
      [nil, 0, 1, 2, 12] as [Int?],
      [nil, nil, "1 claim waits to be released", "2 claims wait to be released", "12 claims wait to be released"]
        as [String?]))
  func theHeaderCountsTheClaimsThatWaitToBeReleased(_ count: Int?, _ line: String?) {
    #expect(SelfDrivingView.claimsToReleaseLine(count) == line)
  }

  @Test func theHolderLineNamesTheHolderAndHowLongTheyHaveWorked() throws {
    let holder = ReportHolder(name: "Robin Lee", since: "2026-12-03T09:00:00Z", claimId: "c1", isYou: false)
    let since = try #require(holder.sinceMs)
    let now = since + 2 * 3_600_000

    let line = SelfDrivingView.holderLine(holder, now: now)

    #expect(line.hasPrefix("Robin Lee has worked on this report since"))
    #expect(line.contains(ago(since, now: now)))
  }

  /// VoiceOver announces a refusal, a started session, and a holder, and nothing for an action on its way.
  @Test func theAnnouncementFollowsTheAction() {
    let holder = ReportHolder(name: "Robin Lee", since: "2026-12-03T09:00:00Z", claimId: "c1", isYou: false)
    let now: Int64 = 1_800_000_000_000

    #expect(ReportAction.failed(.start, "No checkout").announcement(now: now) == "No checkout")
    #expect(ReportAction.sessionStarted(id: "s1", name: "Fix flags").announcement(now: now) == "Started Fix flags")
    #expect(ReportAction.held(holder).announcement(now: now) == SelfDrivingView.holderLine(holder, now: now))
    #expect(ReportAction.starting(.run).announcement(now: now) == nil)
  }

  /// A claim without a time still names the holder.
  @Test(arguments: [nil, "", "yesterday"] as [String?])
  func theHolderLineWithoutATimeNamesTheHolder(_ since: String?) {
    let holder = ReportHolder(name: "Robin Lee", since: since, claimId: "c1", isYou: false)

    let line = SelfDrivingView.holderLine(holder, now: 1_000_000)

    #expect(line.contains("Robin Lee"))
    #expect(!line.contains("since"))
  }

  /// The confirmation names the holder and the time and says that PostHog tells them.
  @Test func theTakeOverQuestionNamesTheHolderTheTimeAndTheNotice() throws {
    let holder = ReportHolder(name: "Robin Lee", since: "2026-12-03T09:00:00Z", claimId: "c1", isYou: false)
    let since = try #require(holder.sinceMs)
    let now = since + 2 * 3_600_000

    let question = SelfDrivingView.takeOverQuestion(holder, now: now)

    #expect(question.contains("Robin Lee"))
    #expect(question.contains(ago(since, now: now)))
    #expect(question.contains("PostHog notifies"))
  }
}
