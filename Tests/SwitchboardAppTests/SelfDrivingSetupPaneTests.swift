import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardApp

private let ada = "0193aaaa-0000-7000-8000-000000000001"
private let hopper = "0193aaaa-0000-7000-8000-000000000002"
private let gone = "0193aaaa-0000-7000-8000-0000000000ff"
private let pasted = "phx_PASTEDKEY_app_51c9e2"

/// A `SelfDrivingSetup` as sbd sends it. `status` is "ok" or a `SelfDrivingError.Code`. The members are Ada, the
/// key owner, and Grace Hopper.
private func setupFixture(
  status: String = "ok", message: String = "", missing: [String] = [], projects: [Int] = [2, 7],
  projectsError: String? = nil, members: [String] = [ada, hopper], membersError: String? = nil,
  membersLimited: Bool = false
) throws -> SelfDrivingSetup {
  let names = [ada: "Ada Lovelace", hopper: "Grace Hopper"]
  var keyError: SelfDrivingError?
  if status != "ok" {
    keyError = SelfDrivingError(
      code: try #require(SelfDrivingError.Code(rawValue: status)), message: message, scopes: missing)
  }
  var setup = SelfDrivingSetup(keyError: keyError, keyLabel: "Switchboard")
  setup.organizationId = "0190f3a2-6b1c-7d4e-8f00-1a2b3c4d5e6f"
  setup.projects = projects.map { PostHogProject(id: $0, name: "Project \($0)") }
  setup.projectsError = projectsError
  setup.members = members.map {
    PostHogMember(uuid: $0, name: names[$0] ?? "Someone", email: "\($0)@example.com", isKeyOwner: $0 == ada)
  }
  setup.membersError = membersError
  setup.membersLimited = membersLimited
  return setup
}

private func keyResult(saved: Bool, _ setup: SelfDrivingSetup) throws -> JSON {
  try JSON(encoding: SelfDrivingKeyResult(saved: saved, setup: setup))
}

/// The saved settings as the `selfdriving` op answers them.
private func saved(
  enabled: Bool = true, projectId: Int = 2, reviewers: [String] = [hopper], tags: [String] = ["feature-flags"]
) -> SelfDrivingList {
  var settings = SelfDrivingSettings()
  settings.enabled = enabled
  settings.projectId = projectId
  settings.reviewers = reviewers
  settings.tags = tags
  return SelfDrivingList(settings: settings, reports: [], polledAt: nil, reading: false, error: nil)
}

// MARK: - BoardModel

/// The answer that `checkSelfDrivingKey` hands to `done`.
@MainActor
private final class KeyAnswer {
  var value: SelfDrivingKeyResult?

  func check(_ model: BoardModel, save: Bool) {
    model.checkSelfDrivingKey(pasted, save: save) { self.value = $0 }
  }
}

@MainActor
@Suite struct BoardModelSelfDrivingSetupTests {
  @Test func loadSendsSetupAndPublishesTheAnswer() async throws {
    let sbd = FakeSelfDrivingSbd()
    let setup = try setupFixture()
    sbd.reply("selfdriving-setup", try JSON(encoding: setup))
    let model = offlineModel()
    model.send = sbd.send

    model.loadSelfDrivingSetup()
    await settle { model.selfDrivingSetup != nil }

    #expect(sbd.sent.value.filter { $0.op.hasPrefix("selfdriving") }.map(\.op) == ["selfdriving-setup"])
    #expect(sbd.sent.value.first { $0.op == "selfdriving-setup" }?.args == [:])
    #expect(model.selfDrivingSetup == setup)
    #expect(!model.selfDrivingSetupLoading)
  }

  /// The first load's answer arrives after the second load's answer, and the second answer stays.
  @Test func anOlderLoadsAnswerThatArrivesLastIsDropped() async throws {
    let older = try JSON(encoding: try setupFixture(projects: [1]))
    let newer = try setupFixture(projects: [9])
    let newerJSON = try JSON(encoding: newer)
    let calls = Counter()
    let olderAnswered = OSAllocatedUnfairLock(initialState: false)
    let gate = DispatchSemaphore(value: 0)
    let model = offlineModel()
    model.send = { op, _ in
      guard op == "selfdriving-setup" else { return .null }
      guard calls.increment() == 1 else { return newerJSON }
      gate.wait()
      olderAnswered.withLock { $0 = true }
      return older
    }

    model.loadSelfDrivingSetup()
    await settle { calls.value == 1 }
    model.loadSelfDrivingSetup()
    await settle { model.selfDrivingSetup == newer }
    gate.signal()
    await settle { olderAnswered.withLock { $0 } }
    try await Task.sleep(nanoseconds: 200_000_000)

    #expect(model.selfDrivingSetup == newer)
  }

  @Test func aLoadIsLoadingUntilSbdAnswers() {
    let model = offlineModel()
    model.send = { _, _ in
      Thread.sleep(forTimeInterval: 0.5)
      return .null
    }

    model.loadSelfDrivingSetup()

    #expect(model.selfDrivingSetupLoading)
  }

  /// sbd's refusal of the load shows as the key's error, so the pane says why it has no setup.
  @Test func aFailedLoadShowsTheRefusalAsTheKeyError() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-setup", "sbd's self-driving reader hasn't started")
    let model = offlineModel()
    model.send = sbd.send
    model.selfDrivingSetup = try setupFixture()

    model.loadSelfDrivingSetup()
    await settle { sbd.count("selfdriving-setup") == 1 && !model.selfDrivingSetupLoading }

    #expect(model.selfDrivingSetup?.keyError?.code == .other)
    #expect(model.selfDrivingSetup?.keyError?.message == "sbd's self-driving reader hasn't started")
    #expect(!model.selfDrivingSetupLoading)
  }

  @Test(arguments: [true, false])
  func checkSendsTheKeyAndTheSaveChoice(_ save: Bool) async {
    let sent = await firstRequest { $0.checkSelfDrivingKey(pasted, save: save) { _ in } }

    #expect(sent.op == "selfdriving-key")
    #expect(sent.args == ["key": .string(pasted), "save": .bool(save)])
  }

  /// The Keychain write can land before sbd's read-back fails, so the stored key is unknown until setup reads it.
  @Test(arguments: [true, false])
  func anUnsavedAnswerRereadsTheSetupOnlyForASave(_ save: Bool) async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-key", try keyResult(saved: false, try setupFixture(status: "other")))
    sbd.reply("selfdriving-setup", try JSON(encoding: try setupFixture()))
    let model = offlineModel()
    model.send = sbd.send
    let answer = KeyAnswer()

    answer.check(model, save: save)
    await settle { answer.value != nil && !model.selfDrivingSetupLoading }
    try await Task.sleep(for: .milliseconds(100))

    #expect(sbd.count("selfdriving-setup") == (save ? 1 : 0))
  }

  /// An outage during the save fails the reread too, and the stored key's lists stay on screen.
  @Test func aRereadThatFailsForAnOutageKeepsTheStoredSetup() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.reply("selfdriving-key", try keyResult(saved: false, try setupFixture(status: "other")))
    sbd.reply("selfdriving-setup", try JSON(encoding: try setupFixture(status: "other", projects: [], members: [])))
    let model = offlineModel()
    model.send = sbd.send
    let stored = try setupFixture()
    model.selfDrivingSetup = stored
    let answer = KeyAnswer()

    answer.check(model, save: true)
    await settle { answer.value != nil && sbd.count("selfdriving-setup") == 1 && !model.selfDrivingSetupLoading }

    #expect(model.selfDrivingSetup == stored)
  }

  @Test func aSavedAnswerReplacesTheSetup() async throws {
    let sbd = FakeSelfDrivingSbd()
    let after = try setupFixture(projects: [9])
    sbd.reply("selfdriving-key", try keyResult(saved: true, after))
    let model = offlineModel()
    model.send = sbd.send
    model.selfDrivingSetup = try setupFixture(status: "noKey", projects: [], members: [])
    let answer = KeyAnswer()

    answer.check(model, save: true)
    await settle { answer.value != nil }

    #expect(model.selfDrivingSetup == after)
    #expect(answer.value?.saved == true)
  }

  /// A refused paste leaves the stored key's status, projects, and members on screen. The paste's own answer carries
  /// the refusal.
  @Test(arguments: [true, false])
  func anUnsavedAnswerKeepsTheStoredSetup(_ save: Bool) async throws {
    let sbd = FakeSelfDrivingSbd()
    let refused = try setupFixture(
      status: "refused", message: "PostHog at us.posthog.com doesn't know this key.", projects: [], members: [])
    sbd.reply("selfdriving-key", try keyResult(saved: false, refused))
    let model = offlineModel()
    model.send = sbd.send
    let stored = try setupFixture()
    model.selfDrivingSetup = stored
    let answer = KeyAnswer()

    answer.check(model, save: save)
    await settle { answer.value != nil }

    #expect(model.selfDrivingSetup == stored)
    #expect(answer.value?.saved == false)
    #expect(answer.value?.setup.keyError?.code == .refused)
  }

  /// sbd's refusal of the op arrives as an unsaved answer whose key error holds sbd's text.
  @Test func aFailedKeyOpKeepsTheStoredSetupAndSaysWhy() async throws {
    let sbd = FakeSelfDrivingSbd()
    sbd.refuse("selfdriving-key", "sbd didn't answer within 90 s")
    let stored = try setupFixture()
    sbd.reply("selfdriving-setup", try JSON(encoding: stored))
    let model = offlineModel()
    model.send = sbd.send
    model.selfDrivingSetup = stored
    let answer = KeyAnswer()

    answer.check(model, save: true)
    await settle { answer.value != nil }

    #expect(model.selfDrivingSetup == stored)
    #expect(answer.value?.saved == false)
    #expect(answer.value?.setup.keyError?.code == .other)
    #expect(answer.value?.setup.keyError?.message == "sbd didn't answer within 90 s")
    #expect(model.actionError == nil)
  }
}

// MARK: - Problems

/// The lines under the pane that say why the view stays hidden or what to fix.
@MainActor
@Suite struct SelfDrivingSetupProblemsTests {
  @Test func anEnabledShownSetupWithAWorkingKeyHasNoProblems() throws {
    #expect(SelfDrivingSetupView.problems(saved: saved(), setup: try setupFixture()).isEmpty)
  }

  /// The reported bug: the toggle is on, no reviewer is picked, and the view never shows.
  @Test func enabledWithNoReviewersSaysToPickOne() throws {
    let lines = SelfDrivingSetupView.problems(saved: saved(reviewers: []), setup: try setupFixture())

    #expect(lines.contains { $0.contains("Pick at least one reviewer") })
    #expect(!lines.contains { $0.contains("Pick a project and save") })
  }

  @Test func enabledWithNoProjectSaysToPickOne() throws {
    let lines = SelfDrivingSetupView.problems(saved: saved(projectId: 0), setup: try setupFixture())

    #expect(lines.contains { $0.contains("Pick a project and save") })
    #expect(!lines.contains { $0.contains("Pick at least one reviewer") })
  }

  @Test func enabledWithNeitherNamesBoth() throws {
    let lines = SelfDrivingSetupView.problems(saved: saved(projectId: 0, reviewers: []), setup: try setupFixture())

    #expect(lines.contains { $0.contains("Pick a project and save") })
    #expect(lines.contains { $0.contains("Pick at least one reviewer") })
  }

  @Test func disabledNamesNoMissingPick() throws {
    let lines = SelfDrivingSetupView.problems(
      saved: saved(enabled: false, projectId: 0, reviewers: []), setup: try setupFixture())

    #expect(!lines.contains { $0.contains("Pick a project and save") })
    #expect(!lines.contains { $0.contains("Pick at least one reviewer") })
  }

  @Test(arguments: ["noKey", "refused", "scope", "other"])
  func aKeyThatIsNotOKAsksForAWorkingKey(_ status: String) throws {
    let lines = SelfDrivingSetupView.problems(saved: saved(), setup: try setupFixture(status: status))

    #expect(lines.contains("Add a working key above."))
  }

  /// `projectId` defaults to 2, so a fresh config always names a project, often one the key can't see.
  @Test func theDefaultProjectMissingFromTheLoadedListSaysToPickOne() throws {
    let lines = SelfDrivingSetupView.problems(saved: saved(projectId: 2), setup: try setupFixture(projects: [7, 9]))

    #expect(lines.contains("The saved project 2 isn't one of this key's projects. Pick a project."))
  }

  @Test func aLoadedEmptyProjectListDoesNotHoldTheSavedProject() throws {
    let lines = SelfDrivingSetupView.problems(saved: saved(projectId: 2), setup: try setupFixture(projects: []))

    #expect(lines.contains("The saved project 2 isn't one of this key's projects. Pick a project."))
  }

  /// The rule holds only when the project list loaded. A failed list, a key without `project:read`, a key PostHog
  /// refused, and no setup yet all leave the list unloaded.
  @Test(arguments: [
    (status: "ok", missing: [String](), projectsError: "PostHog answered 500" as String?),
    (status: "scope", missing: ["project:read"], projectsError: nil),
    (status: "refused", missing: [], projectsError: nil),
    (status: "noKey", missing: [], projectsError: nil),
    (status: "other", missing: [], projectsError: nil),
  ])
  func anUnloadedProjectListNamesNoSavedProject(_ c: (status: String, missing: [String], projectsError: String?))
    throws
  {
    let setup = try setupFixture(status: c.status, missing: c.missing, projects: [], projectsError: c.projectsError)

    let lines = SelfDrivingSetupView.problems(saved: saved(projectId: 2), setup: setup)

    #expect(!lines.contains { $0.contains("isn't one of this key's projects") }, "\(lines)")
  }

  @Test func noSetupYetNamesNoSavedProject() {
    let lines = SelfDrivingSetupView.problems(saved: saved(projectId: 2), setup: nil)

    #expect(!lines.contains { $0.contains("isn't one of this key's projects") })
  }

  @Test func aSavedProjectInTheListIsNoProblem() throws {
    let lines = SelfDrivingSetupView.problems(saved: saved(projectId: 7), setup: try setupFixture(projects: [2, 7]))

    #expect(!lines.contains { $0.contains("isn't one of this key's projects") })
  }
}

// MARK: - The paste's save choice

/// A debounced paste saves only when no working key is stored, so a paste never replaces a working key unasked.
@MainActor
@Suite struct SelfDrivingSetupPasteTests {
  @Test func aPasteOverAWorkingKeyOnlyChecks() throws {
    #expect(!SelfDrivingKeyField.savesPaste(stored: try setupFixture(status: "ok")))
  }

  @Test(arguments: ["noKey", "refused", "scope"])
  func aPasteOverNoKeyOrABrokenKeySaves(_ status: String) throws {
    #expect(SelfDrivingKeyField.savesPaste(stored: try setupFixture(status: status)))
  }

  /// A check that failed for another reason, such as an outage, doesn't show that the stored key is broken.
  @Test func aPasteOverAKeyWhoseCheckFailedOnlyChecks() throws {
    #expect(!SelfDrivingKeyField.savesPaste(stored: try setupFixture(status: "other")))
  }

  /// Before the setup loads, the pane can't show that no working key is stored.
  @Test func aPasteBeforeTheSetupLoadsOnlyChecks() {
    #expect(!SelfDrivingKeyField.savesPaste(stored: nil))
  }

  /// sbd runs overlapping checks at once, so a second paste waits, and the first answer then sends it.
  @Test func aSecondPasteWaitsForTheRunningCheck() {
    var checks = SelfDrivingKeyChecks()

    let first = checks.start("phx_first_key_1")
    let second = checks.start("phx_second_key_2")
    let firstAnswerApplies = checks.end(current: "phx_second_key_2").current
    let resent = checks.start("phx_second_key_2")
    let secondAnswerApplies = checks.end(current: "phx_second_key_2").current

    #expect(first && !second && !firstAnswerApplies && resent && secondAnswerApplies)
    #expect(checks.running == nil)
  }

  /// Return or Save Key during the paste's check saves once that check ends.
  @Test func aSaveDuringACheckWaitsForIt() {
    var checks = SelfDrivingKeyChecks()

    let started = checks.start(pasted)
    let saveStarted = checks.start(pasted, save: true)
    let end = checks.end(current: pasted)
    let next = checks.end(current: pasted)

    #expect(started && !saveStarted)
    #expect(end.current && end.saveQueued == pasted)
    #expect(next.saveQueued == nil)
  }

  @Test func aCheckThatOverlapsNoSaveQueuesNone() {
    var checks = SelfDrivingKeyChecks()

    _ = checks.start(pasted)
    _ = checks.start("phx_second_key_2")

    #expect(checks.end(current: pasted).saveQueued == nil)
  }

  /// A save queued for a second key names that key, so the first key's answer can't save the first key in its place.
  @Test func aSaveQueuedForAnotherKeyNamesIt() {
    var checks = SelfDrivingKeyChecks()

    _ = checks.start(pasted)
    _ = checks.start("phx_second_key_2", save: true)
    let end = checks.end(current: "phx_second_key_2")

    #expect(!end.current)
    #expect(end.saveQueued == "phx_second_key_2")
  }
}

// MARK: - Risk 5: the save path

/// Risk 5: the saved reviewers are the stored ones plus the user's checks minus the user's unchecks. The project
/// changes only when the user picks one. The pane's Save sends the fields through `saveSelfDrivingSettings` and the
/// tags through `IssueSetupView.list`. The reviewer checkboxes change the fields through
/// `SelfDrivingReviewerPicker.toggled`.
@MainActor
@Suite struct SelfDrivingSetupSaveArgsTests {
  typealias Fields = SelfDrivingSetupView.Fields

  /// The args that Save sends for the fields.
  static func args(_ fields: Fields) async -> [String: JSON] {
    let sent = await firstRequest {
      $0.saveSelfDrivingSettings(
        enabled: fields.enabled, projectId: fields.projectId, reviewers: fields.reviewers,
        tags: IssueSetupView.list(fields.tags, loaded: ["feature-flags"])
      ) { _ in }
    }
    #expect(sent.op == "selfdriving-settings")
    return sent.args
  }

  static func toggle(_ fields: inout Fields, _ uuid: String, on: Bool) {
    fields.reviewers = SelfDrivingReviewerPicker.toggled(fields.reviewers, uuid, on: on)
  }

  /// The args equal what `sb self-driving settings --enable --project 7 --reviewer …  --tag feature-flags` sends.
  @Test func theArgsAreTheFourSettingsAsTheCLISendsThem() async {
    let fields = Fields(saved(projectId: 7, reviewers: [gone, hopper]))

    #expect(
      await Self.args(fields) == [
        "enabled": true, "projectId": 7, "reviewers": [.string(gone), .string(hopper)], "tags": ["feature-flags"],
      ])
  }

  @Test func checkingOneMemberSendsTheStoredReviewersUnknownOnesIncludedPlusThatMember() async {
    var fields = Fields(saved(reviewers: [gone, hopper]))

    Self.toggle(&fields, ada, on: true)

    #expect(await Self.args(fields)["reviewers"] == [.string(gone), .string(hopper), .string(ada)])
  }

  @Test func uncheckingAStoredReviewerRemovesOnlyThatOne() async {
    var fields = Fields(saved(reviewers: [gone, hopper]))

    Self.toggle(&fields, hopper, on: false)

    #expect(await Self.args(fields)["reviewers"] == [.string(gone)])
  }

  @Test func uncheckingAnUnknownReviewerRemovesIt() async {
    var fields = Fields(saved(reviewers: [gone, hopper]))

    Self.toggle(&fields, gone, on: false)

    #expect(await Self.args(fields)["reviewers"] == [.string(hopper)])
  }

  /// The pane's rows come from `reviewerRows`, so a stored reviewer in capitals is one row with its stored spelling,
  /// and unchecking it removes it.
  @Test func aStoredReviewerInCapitalsIsOneRowAndUncheckingItRemovesIt() async throws {
    let stored = hopper.uppercased()
    var fields = Fields(saved(reviewers: [stored]))
    let rows = SelfDrivingSetup.reviewerRows(stored: fields.reviewers, members: try setupFixture().members)
    let row = try #require(rows.first { $0.uuid.lowercased() == hopper })

    Self.toggle(&fields, row.uuid, on: false)

    #expect(rows.filter { $0.uuid.lowercased() == hopper }.count == 1)
    #expect(await Self.args(fields)["reviewers"] == [])
  }

  /// A selected reviewer that the new member list lacks keeps its row, so the user can see it and uncheck it.
  @Test func aSelectedReviewerMissingFromTheMembersKeepsARow() throws {
    let rows = SelfDrivingSetupView.reviewerRows(loaded: [], selected: [gone], members: [])

    #expect(rows.map(\.uuid) == [gone])
    #expect(rows.first?.unknown == true)
  }

  /// Checking a member doesn't move its row.
  @Test func checkingAMemberKeepsTheMembersOrder() throws {
    let members = try setupFixture().members

    let rows = SelfDrivingSetupView.reviewerRows(loaded: [], selected: [hopper], members: members)

    #expect(rows.map(\.uuid) == members.map(\.uuid))
  }

  /// The key's owner comes first among the members, so the owner that the draft selects is in view in a long list.
  @Test func theKeyOwnerIsTheFirstMemberRow() {
    let rows = SelfDrivingSetupView.reviewerRows(
      loaded: [ada], selected: [ada], members: SelfDrivingSetupOwnerTests.otherKeyMembers)

    #expect(rows.map(\.uuid) == [ada, hopper, gone])
  }

  /// Checking a member whose UUID differs from a stored one only in case leaves one entry.
  @Test func checkingAStoredReviewerInOtherCaseAddsNoDuplicate() async {
    var fields = Fields(saved(reviewers: [hopper.uppercased()]))

    Self.toggle(&fields, hopper, on: true)

    let reviewers = await Self.args(fields)["reviewers"]?.strings ?? []
    #expect(reviewers.filter { $0.lowercased() == hopper }.count == 1)
  }

  /// The fields hold the stored values, not PostHog's lists. So with an unknown reviewer, a project PostHog doesn't
  /// list, a failed list, or a limited member list, a save with no picks sends the stored project and reviewers.
  @Test func aSaveWithNoPicksSendsTheStoredProjectAndReviewers() async {
    let fields = Fields(saved(projectId: 5, reviewers: [gone, hopper]))

    let args = await Self.args(fields)

    #expect(args["projectId"] == 5)
    #expect(args["reviewers"] == [.string(gone), .string(hopper)])
  }
}

// MARK: - The key owner's check

/// With no reviewer stored, the draft checks the key owner once the member list loads, and Save sends it. The settings
/// list and the setup answer arrive separately, in either order.
@MainActor
@Suite struct SelfDrivingSetupOwnerTests {
  static func members() throws -> [PostHogMember] { try setupFixture().members }

  /// Members of another organization, whose key Grace Hopper owns.
  static let otherKeyMembers = [
    PostHogMember(uuid: gone, name: "Someone", email: "s@example.com"),
    PostHogMember(uuid: hopper, name: "Grace Hopper", email: "g@example.com", isKeyOwner: true),
  ]

  /// A draft that loaded no reviewers and then checked Ada, the key owner.
  static func offered() throws -> SelfDrivingSetupDraft {
    var draft = SelfDrivingSetupDraft()
    draft.load(saved(reviewers: []), members: [])
    draft.offerOwner(try members())
    return draft
  }

  @Test func theOwnerIsCheckedWhenTheMembersArriveAfterTheSettings() throws {
    let draft = try Self.offered()

    #expect(draft.fields.reviewers == [ada])
    #expect(draft.canSave(loading: false))
  }

  @Test func theOwnerIsCheckedWhenTheMembersArriveBeforeTheSettings() throws {
    var draft = SelfDrivingSetupDraft()

    draft.offerOwner(try Self.members())
    #expect(draft.fields.reviewers.isEmpty)
    draft.load(saved(reviewers: []), members: try Self.members())

    #expect(draft.fields.reviewers == [ada])
    #expect(draft.canSave(loading: false))
  }

  /// A non-admin's member list holds only the owner.
  @Test func aMemberListOfOnlyTheOwnerChecksTheOwner() throws {
    var draft = SelfDrivingSetupDraft()
    draft.load(saved(reviewers: []), members: [])

    draft.offerOwner(try setupFixture(members: [ada], membersLimited: true).members)

    #expect(draft.fields.reviewers == [ada])
  }

  @Test func aStoredSelectionStays() throws {
    var draft = SelfDrivingSetupDraft()
    draft.load(saved(reviewers: [hopper]), members: try Self.members())

    draft.offerOwner(try Self.members())

    #expect(draft.fields.reviewers == [hopper])
    #expect(!draft.canSave(loading: false))
  }

  /// PostHog lists no members for a key that is limited to projects.
  @Test func aProjectLimitedKeyChecksNoOne() throws {
    var draft = SelfDrivingSetupDraft()
    draft.load(saved(reviewers: []), members: [])

    draft.offerOwner(try setupFixture(members: [], membersError: "This key is limited to projects").members)

    #expect(draft.fields.reviewers.isEmpty)
    #expect(!draft.canSave(loading: false))
  }

  @Test func anEditToAnotherFieldBeforeTheMembersArriveStillChecksTheOwner() throws {
    var draft = SelfDrivingSetupDraft()
    draft.load(saved(reviewers: []), members: [])
    draft.fields.projectId = 7

    draft.offerOwner(try Self.members())

    #expect(draft.fields.reviewers == [ada])
    #expect(draft.fields.projectId == 7)
  }

  /// "Check Again" reads the same members again after the user unchecked the owner.
  @Test func anUncheckedOwnerStaysUnchecked() throws {
    var draft = try Self.offered()

    draft.reviewers = SelfDrivingReviewerPicker.toggled(draft.reviewers, ada, on: false)
    draft.offerOwner(try Self.members())
    draft.load(saved(reviewers: [], tags: ["inbox"]), members: try Self.members())

    #expect(draft.fields.reviewers.isEmpty)
    #expect(draft.fields.tags == "inbox")
  }

  @Test func editedReviewersStayWhenTheKeyChanges() throws {
    var draft = try Self.offered()

    draft.reviewers = SelfDrivingReviewerPicker.toggled(draft.reviewers, gone, on: true)
    draft.offerOwner(Self.otherKeyMembers)

    #expect(draft.fields.reviewers == [ada, gone])
  }

  /// Unchecking and checking the owner again is an edit. A new key's owner doesn't replace it.
  @Test func anOwnerTheUserCheckedAgainStaysWhenTheKeyChanges() throws {
    var draft = try Self.offered()

    draft.reviewers = SelfDrivingReviewerPicker.toggled(draft.reviewers, ada, on: false)
    draft.reviewers = SelfDrivingReviewerPicker.toggled(draft.reviewers, ada, on: true)
    draft.offerOwner(Self.otherKeyMembers)

    #expect(draft.fields.reviewers == [ada])
  }

  /// A replaced key can belong to another person. The check moves to the new key's owner.
  @Test func aKeyOfAnotherOwnerMovesTheCheck() throws {
    var draft = try Self.offered()

    draft.offerOwner(Self.otherKeyMembers)

    #expect(draft.fields.reviewers == [hopper])
  }

  /// The old owner would show as an unknown person, because the new member list lacks them.
  @Test func aKeyWithNoMemberListClearsTheCheck() throws {
    var draft = try Self.offered()

    draft.offerOwner([])

    #expect(draft.fields.reviewers.isEmpty)
    let rows = SelfDrivingSetupView.reviewerRows(
      loaded: draft.loaded?.reviewers ?? [], selected: draft.fields.reviewers, members: [])
    #expect(rows.isEmpty)
  }

  /// `sb self-driving settings` changes the stored settings while the pane shows the owner's check.
  @Test func aStoredChangeStillLoadsWhileTheOwnerIsChecked() throws {
    var draft = try Self.offered()

    draft.load(saved(reviewers: [], tags: ["inbox"]), members: try Self.members())
    #expect(draft.fields.tags == "inbox")
    #expect(draft.fields.reviewers == [ada])

    draft.load(saved(reviewers: [hopper]), members: try Self.members())
    #expect(draft.fields.reviewers == [hopper])
    #expect(!draft.canSave(loading: false))
  }

  /// An edit to another field keeps both that edit and the owner's check when the stored settings change.
  @Test func anEditToAnotherFieldBlocksAStoredChange() throws {
    var draft = try Self.offered()

    draft.fields.tags = "x"
    draft.load(saved(reviewers: [], tags: ["inbox"]), members: try Self.members())

    #expect(draft.fields.tags == "x")
    #expect(draft.fields.reviewers == [ada])
  }

  /// The user's own check of the owner is an edit. A stored change keeps it and updates the fields the user didn't edit.
  @Test func anOwnerTheUserCheckedAgainSurvivesAStoredChange() throws {
    var draft = try Self.offered()

    draft.reviewers = SelfDrivingReviewerPicker.toggled(draft.reviewers, ada, on: false)
    draft.reviewers = SelfDrivingReviewerPicker.toggled(draft.reviewers, ada, on: true)
    draft.load(saved(reviewers: [], tags: ["inbox"]), members: try Self.members())

    #expect(draft.fields.reviewers == [ada])
    #expect(draft.fields.tags == "inbox")
  }

  @Test func aSavedOwnerStaysWhenTheKeyChanges() throws {
    var draft = try Self.offered()

    let sent = draft.save()
    draft.load(saved(reviewers: [ada]), members: try Self.members())
    draft.offerOwner(Self.otherKeyMembers)

    #expect(sent?.reviewers == [ada])
    #expect(draft.fields.reviewers == [ada])
    #expect(!draft.canSave(loading: false))
  }

  @Test func theOwnerCheckWithNoProjectPickedDoesNotSave() throws {
    var draft = SelfDrivingSetupDraft()
    draft.load(saved(projectId: 0, reviewers: []), members: try Self.members())

    #expect(draft.fields.reviewers == [ada])
    #expect(!draft.canSave(loading: false))
    #expect(draft.save() == nil)

    draft.fields.projectId = 2
    #expect(draft.canSave(loading: false))
  }

  /// A stored change updates the fields that the user didn't edit, so undoing the edit leaves nothing to save.
  @Test func aStoredChangeDuringAnEditReplacesTheOwnerCheck() throws {
    var draft = try Self.offered()

    draft.fields.enabled = false
    draft.load(saved(reviewers: [hopper]), members: try Self.members())
    #expect(draft.fields.reviewers == [hopper])
    #expect(!draft.fields.enabled)
    draft.fields.enabled = true

    #expect(!draft.canSave(loading: false))
  }

  /// A stored value that matches the user's edit doesn't come back after the user changes the field again.
  @Test func aStoredChangeThatMatchesAnEditDoesNotRevertTheNextChange() throws {
    var draft = SelfDrivingSetupDraft()
    draft.load(saved(enabled: false, reviewers: []), members: try Self.members())

    draft.fields.enabled = true
    draft.load(saved(enabled: true, reviewers: []), members: try Self.members())
    draft.fields.enabled = false

    #expect(!draft.fields.enabled)
    #expect(draft.save()?.enabled == false)
  }

  /// A refusal restores the stored reviewers that arrived during the user's edit.
  @Test func aRefusedSaveKeepsAStoredChangeThatArrivedDuringAnEdit() throws {
    var draft = try Self.offered()

    draft.fields.tags = ""
    draft.load(saved(reviewers: [hopper]), members: try Self.members())
    _ = draft.save()
    draft.refused(saved(reviewers: [hopper]))
    draft.fields.tags = "feature-flags"

    #expect(draft.fields.reviewers == [hopper])
    #expect(!draft.canSave(loading: false))
  }

  /// Members that arrive while a save is on its way count after sbd refuses the save.
  @Test(arguments: [false, true])
  func aRefusedSaveSelectsTheOwnerOfTheMembersThatArrivedDuringIt(_ otherOwner: Bool) throws {
    var draft = try Self.offered()

    _ = draft.save()
    draft.offerOwner(otherOwner ? Self.otherKeyMembers : [])
    draft.refused(saved(reviewers: []))

    #expect(draft.fields.reviewers == (otherOwner ? [hopper] : []))
  }

  /// A read of the setup can follow a key change, so the previous key's members are not news until it answers.
  @Test func noMembersArriveWhileTheSetupLoads() throws {
    let setup = try setupFixture()

    #expect(SelfDrivingSetupView.ownerCandidates(setup, loading: true) == nil)
    #expect(SelfDrivingSetupView.ownerCandidates(setup, loading: false) == setup.members)
    #expect(SelfDrivingSetupView.ownerCandidates(nil, loading: false) == [])
  }

  /// Reopening the pane loads with the last members while the setup loads. The owner among them can be the previous
  /// key's, so Save waits, even with an edit to another field.
  @Test func anOwnerCheckCannotSaveWhileTheSetupLoads() throws {
    var draft = try Self.offered()
    draft.load(saved(reviewers: []), members: nil)
    draft.fields.enabled = false

    #expect(draft.fields.reviewers == [ada])
    #expect(!draft.canSave(loading: true))
    #expect(draft.canSave(loading: false))
  }

  /// A new answer replaces the owner that the draft selected from the last members.
  @Test func theSetupsAnswerReplacesTheLastMembersOwner() throws {
    var draft = try Self.offered()
    draft.load(saved(reviewers: []), members: nil)

    draft.offerOwner(Self.otherKeyMembers)

    #expect(draft.fields.reviewers == [hopper])
  }

  /// The user's own pick is not the previous key's owner, so it can save while the setup loads.
  @Test func aUserPickCanSaveWhileTheSetupLoads() throws {
    var draft = try Self.offered()

    draft.reviewers = SelfDrivingReviewerPicker.toggled(draft.reviewers, hopper, on: true)

    #expect(draft.canSave(loading: true))
  }

  @Test func aRefusedSaveKeepsTheOwnerCheckedAndSaveEnabled() throws {
    var draft = try Self.offered()

    _ = draft.save()
    draft.refused(saved(reviewers: []))

    #expect(draft.fields.reviewers == [ada])
    #expect(draft.canSave(loading: false))
  }

  /// After a refusal, the fields still follow the stored settings.
  @Test func aStoredChangeAfterARefusedSaveStillLoads() throws {
    var draft = try Self.offered()

    _ = draft.save()
    draft.refused(saved(reviewers: []))
    draft.load(saved(reviewers: [hopper]), members: try Self.members())

    #expect(draft.fields.reviewers == [hopper])
  }
}
