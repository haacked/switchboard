import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@MainActor
@Suite final class MessageDraftsTests {
  /// A valid 1×1 GIF, so that a test can tell two attached images apart by their data.
  static let gif = Data([
    0x47, 0x49, 0x46, 0x38, 0x39, 0x61, 0x01, 0x00, 0x01, 0x00, 0x80, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0x00, 0x00, 0x00,
    0x21, 0xF9, 0x04, 0x01, 0x00, 0x00, 0x00, 0x00, 0x2C, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x02,
    0x02, 0x44, 0x01, 0x00, 0x3B,
  ])
  static let png = MessageAttachmentTests.png

  /// Holds the source image files and the store's folder.
  let root: String
  /// The folder that the store saves to.
  let folder: String

  init() throws {
    root = "\(NSTemporaryDirectory())message-drafts-\(UUID().uuidString)"
    folder = "\(root)/drafts"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
  }

  deinit { try? FileManager.default.removeItem(atPath: root) }

  /// Writes the data, or a 1×1 PNG when there is none, to a file outside the store's folder and returns its path.
  func file(_ name: String, _ data: Data? = nil) throws -> String {
    let path = "\(root)/\(name)"
    try (data ?? Self.png).write(to: URL(fileURLWithPath: path))
    return path
  }

  /// The files in the store's folder other than drafts.json.
  func imageFiles() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0 != "drafts.json" }.sorted()
  }

  /// The text of drafts.json, or an empty string when the store did not write one.
  func draftsJSON() -> String {
    (try? String(contentsOfFile: "\(folder)/drafts.json", encoding: .utf8)) ?? ""
  }

  /// A time far from now, so that no test depends on the clock.
  let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

  // MARK: draft(for:)

  @Test func draftForTheSameKeyReturnsTheSameObject() {
    let drafts = MessageDrafts(folder: folder)

    let first = drafts.draft(for: "a")
    let second = drafts.draft(for: "a")

    #expect(first === second)
  }

  @Test func draftForDifferentKeysReturnsDifferentObjects() {
    let drafts = MessageDrafts(folder: folder)

    let a = drafts.draft(for: "a")
    let b = drafts.draft(for: "b")

    #expect(a !== b)
  }

  @Test func textSetOnOneKeyStaysOnThatKey() {
    let drafts = MessageDrafts(folder: folder)

    drafts.draft(for: "a").text = "for a"
    drafts.draft(for: "b").text = "for b"

    #expect(drafts.draft(for: "a").text == "for a")
    #expect(drafts.draft(for: "b").text == "for b")
  }

  @Test func imagesAddedOnOneKeyStayOnThatKey() throws {
    let drafts = MessageDrafts(folder: folder)

    drafts.draft(for: "a").add(paths: [try file("shot.png")])

    #expect(drafts.draft(for: "a").images.map(\.name) == ["shot.png"])
    #expect(drafts.draft(for: "b").images.isEmpty)
  }

  @Test func aNewKeyStartsWithAnEmptyDraft() {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = "for a"

    let draft = drafts.draft(for: "b")

    #expect(draft.isEmpty)
  }

  // MARK: submit(_:to:) through the store

  @Test func successfulSendClearsTheStoredDraft() async {
    let model = offlineModel()
    model.send = { _, _ in .null }
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = "hello"

    drafts.draft(for: "a").submit("a", to: model)
    await settle { drafts.draft(for: "a").text.isEmpty }

    #expect(drafts.draft(for: "a").text.isEmpty)
  }

  @Test func failedSendKeepsTheStoredDraft() async {
    let model = offlineModel()
    model.send = { _, _ in throw Boom() }
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = "hello"

    drafts.draft(for: "a").submit("a", to: model)
    await settle { model.actionError != nil }

    #expect(model.actionError != nil)
    #expect(drafts.draft(for: "a").text == "hello")
  }

  @Test func successfulSendLeavesOtherKeysAlone() async {
    let model = offlineModel()
    model.send = { _, _ in .null }
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = "hello"
    drafts.draft(for: "b").text = "hello"

    drafts.draft(for: "a").submit("a", to: model)
    await settle { drafts.draft(for: "a").text.isEmpty }

    #expect(drafts.draft(for: "b").text == "hello")
  }

  // MARK: escape(at:) and disarmEscape()

  @Test func firstEscapeOnADraftKeepsItAndPassesTheKeyOn() {
    let draft = MessageField.Draft()
    draft.text = "hello"

    let handled = draft.escape(at: t0)

    #expect(!handled)
    #expect(draft.text == "hello")
  }

  @Test func firstEscapeOnADraftShowsTheHint() {
    let draft = MessageField.Draft()
    draft.text = "hello"

    _ = draft.escape(at: t0)

    #expect(draft.escapeHint)
  }

  @Test func secondEscapeInsideTheWindowClearsTheText() {
    let draft = MessageField.Draft()
    draft.text = "hello"
    _ = draft.escape(at: t0)

    let handled = draft.escape(at: t0.addingTimeInterval(0.5))

    #expect(handled)
    #expect(draft.text.isEmpty)
    #expect(!draft.escapeHint)
  }

  @Test func secondEscapeInsideTheWindowClearsTheImagesAndTheError() throws {
    let draft = MessageField.Draft()
    draft.text = "look"
    draft.add(paths: [try file("a.png"), try file("b.gif", Self.gif)])
    draft.error = "notes.png isn't an image."
    _ = draft.escape(at: t0)

    _ = draft.escape(at: t0.addingTimeInterval(0.5))

    #expect(draft.images.isEmpty)
    #expect(draft.error == nil)
  }

  @Test func doubleEscapeClearsADraftThatHasOnlyImages() throws {
    let draft = MessageField.Draft()
    draft.add(paths: [try file("a.png")])

    let first = draft.escape(at: t0)
    let second = draft.escape(at: t0.addingTimeInterval(0.5))

    #expect(!first)
    #expect(second)
    #expect(draft.images.isEmpty)
  }

  @Test func singleEscapeKeepsTheImages() throws {
    let draft = MessageField.Draft()
    draft.add(paths: [try file("a.png")])

    _ = draft.escape(at: t0)

    #expect(draft.images.map(\.name) == ["a.png"])
  }

  @Test func lateSecondEscapeKeepsTheDraft() {
    let draft = MessageField.Draft()
    draft.text = "hello"
    _ = draft.escape(at: t0)

    let handled = draft.escape(at: t0.addingTimeInterval(1.5))

    #expect(!handled)
    #expect(draft.text == "hello")
    #expect(draft.escapeHint)
  }

  @Test func lateSecondEscapeRearmsSoAThirdEscapeClears() {
    let draft = MessageField.Draft()
    draft.text = "hello"
    _ = draft.escape(at: t0)
    _ = draft.escape(at: t0.addingTimeInterval(1.5))

    let handled = draft.escape(at: t0.addingTimeInterval(2.0))

    #expect(handled)
    #expect(draft.text.isEmpty)
  }

  @Test func disarmEscapeHidesTheHint() {
    let draft = MessageField.Draft()
    draft.text = "hello"
    _ = draft.escape(at: t0)

    draft.disarmEscape()

    #expect(!draft.escapeHint)
  }

  @Test func disarmEscapeBetweenTwoEscapesKeepsTheDraft() {
    let draft = MessageField.Draft()
    draft.text = "hello"
    _ = draft.escape(at: t0)
    draft.disarmEscape()

    let handled = draft.escape(at: t0.addingTimeInterval(0.5))

    #expect(!handled)
    #expect(draft.text == "hello")
    #expect(draft.escapeHint)
  }

  @Test func disarmEscapeBetweenEscapesRequiresTwoMoreEscapesToClear() {
    let draft = MessageField.Draft()
    draft.text = "hello"
    _ = draft.escape(at: t0)
    draft.disarmEscape()
    _ = draft.escape(at: t0.addingTimeInterval(0.2))

    let handled = draft.escape(at: t0.addingTimeInterval(0.4))

    #expect(handled)
    #expect(draft.text.isEmpty)
  }

  @Test(arguments: ["", "  \n\t"])
  func escapeOnAnEmptyDraftDoesNotArm(text: String) {
    let draft = MessageField.Draft()
    draft.text = text

    let first = draft.escape(at: t0)
    let second = draft.escape(at: t0.addingTimeInterval(0.5))

    #expect(!first)
    #expect(!second)
    #expect(!draft.escapeHint)
  }

  @Test func escapeOnAnEmptyDraftDoesNotArmForTextTypedLater() {
    let draft = MessageField.Draft()
    _ = draft.escape(at: t0)
    draft.text = "hello"

    let handled = draft.escape(at: t0.addingTimeInterval(0.5))

    #expect(!handled)
    #expect(draft.text == "hello")
  }

  @Test func escapeAfterAClearDoesNotArm() {
    let draft = MessageField.Draft()
    draft.text = "hello"
    _ = draft.escape(at: t0)
    _ = draft.escape(at: t0.addingTimeInterval(0.5))

    let handled = draft.escape(at: t0.addingTimeInterval(0.7))

    #expect(!handled)
    #expect(!draft.escapeHint)
  }

  // MARK: key(for:)

  @Test func keyForAWorkSessionIsItsId() {
    #expect(MessageDrafts.key(for: needsItem("s1")) == "s1")
  }

  @Test func keyForTheManagerIsItsId() {
    #expect(MessageDrafts.key(for: needsItem("m", manager: true)) == "m")
  }

  /// Decision 12: each conversation of a group chat keeps its own draft.
  @Test func keyForAGroupChatIsItsId() {
    #expect(MessageDrafts.key(for: chatItem("c1", group: "g1")) == "c1")
  }

  @Test func keyForASessionWithChatSetIsItsIdWhateverItsKind() {
    var session = needsItem("c1")
    session.chat = "g1"

    #expect(MessageDrafts.key(for: session) == "c1")
  }

  @Test func keysForTwoChatsOfTheSameGroupDiffer() {
    let first = MessageDrafts.key(for: chatItem("c1", group: "g1"))
    let second = MessageDrafts.key(for: chatItem("c2", group: "g1"))

    #expect(first != second)
  }

  @Test func keysForChatsOfDifferentGroupsDiffer() {
    let first = MessageDrafts.key(for: chatItem("c1", group: "g1"))
    let second = MessageDrafts.key(for: chatItem("c2", group: "g2"))

    #expect(first != second)
  }

  // MARK: The group draft that an older app saved (Decision 12)

  /// The key under which an app from before several conversations per group saved a group chat's draft.
  static func legacyKey(_ group: String) -> String { "group:\(group)" }

  /// A chat of `group` whose last activity is `lastActivity`, so that the newest one is the group's most recent.
  func conversation(_ id: String, group: String = "g1", lastActivity: Int64, done: Bool = false) -> SessionSummary {
    var s = chatItem(id, group: group)
    s.lastActivity = lastActivity
    s.created = lastActivity
    s.markedDone = done
    if done { s.state = .done }
    return s
  }

  /// Saves `text` under the group's old key in the store's folder, as an older app left it.
  func saveLegacyDraft(_ text: String, group: String = "g1") {
    let old = MessageDrafts(folder: folder)
    old.draft(for: Self.legacyKey(group)).text = text
    old.saveNow()
  }

  /// A model on the store's folder that has applied `list`.
  func relaunchedModel(_ list: [SessionSummary]) -> BoardModel {
    _ = NSApplication.shared
    let model = BoardModel(client: offlineClient(), draftsFolder: folder)
    model.apply(.success(list), followups: nil)
    return model
  }

  @Test func aLegacyGroupDraftLoadsForTheGroupsMostRecentConversation() {
    saveLegacyDraft("rebase first")

    let model = relaunchedModel([conversation("old", lastActivity: 10), conversation("new", lastActivity: 20)])

    #expect(model.messageDraft(for: conversation("new", lastActivity: 20)).text == "rebase first")
  }

  @Test func aLegacyGroupDraftDoesNotLoadForAnOlderConversation() {
    saveLegacyDraft("rebase first")

    let model = relaunchedModel([conversation("old", lastActivity: 10), conversation("new", lastActivity: 20)])

    #expect(model.messageDraft(for: conversation("old", lastActivity: 10)).text.isEmpty)
  }

  /// Decision 3: the group's most recent conversation is the newest one that is not done.
  @Test func aLegacyGroupDraftSkipsAConversationThatIsDone() {
    saveLegacyDraft("rebase first")

    let model = relaunchedModel([
      conversation("finished", lastActivity: 20, done: true), conversation("live", lastActivity: 10),
    ])

    #expect(model.messageDraft(for: conversation("live", lastActivity: 10)).text == "rebase first")
    #expect(model.messageDraft(for: conversation("finished", lastActivity: 20, done: true)).text.isEmpty)
  }

  @Test func aLegacyGroupDraftLoadsOnlyForItsOwnGroup() {
    saveLegacyDraft("rebase first", group: "g1")

    let model = relaunchedModel([conversation("other", group: "g2", lastActivity: 30)])

    #expect(model.messageDraft(for: conversation("other", group: "g2", lastActivity: 30)).text.isEmpty)
  }

  /// The legacy draft moves once. A later refresh in which another conversation is the most recent leaves it where
  /// it moved.
  @Test func aLegacyGroupDraftMovesOnce() throws {
    saveLegacyDraft("rebase first")
    let model = relaunchedModel([conversation("old", lastActivity: 10), conversation("new", lastActivity: 20)])
    try #require(model.messageDraft(for: conversation("new", lastActivity: 20)).text == "rebase first")

    model.apply(
      .success([conversation("old", lastActivity: 30), conversation("new", lastActivity: 20)]), followups: nil)

    #expect(model.messageDraft(for: conversation("old", lastActivity: 30)).text.isEmpty)
    #expect(model.messageDraft(for: conversation("new", lastActivity: 20)).text == "rebase first")
  }

  /// After the move, the draft saves under the conversation's key and the group's old key is gone.
  @Test func aMovedLegacyDraftSavesUnderTheSessionKey() async {
    saveLegacyDraft("rebase first")
    let model = relaunchedModel([conversation("old", lastActivity: 10), conversation("new", lastActivity: 20)])
    _ = model.messageDraft(for: conversation("new", lastActivity: 20))

    await settle {
      let reloaded = MessageDrafts(folder: self.folder)
      return reloaded.draft(for: "new").text == "rebase first" && reloaded.draft(for: Self.legacyKey("g1")).isEmpty
    }

    let reloaded = MessageDrafts(folder: folder)
    #expect(reloaded.draft(for: "new").text == "rebase first")
    #expect(reloaded.draft(for: Self.legacyKey("g1")).isEmpty)
  }

  /// A conversation that already holds a draft keeps it, and gets the group's text after its own.
  @Test func aLegacyGroupDraftJoinsTheDraftThatTheConversationAlreadyHolds() async {
    let old = MessageDrafts(folder: folder)
    old.draft(for: Self.legacyKey("g1")).text = "rebase first"
    old.draft(for: "new").text = "keep me"
    old.saveNow()

    let model = relaunchedModel([conversation("old", lastActivity: 10), conversation("new", lastActivity: 20)])

    #expect(model.messageDraft(for: conversation("new", lastActivity: 20)).text == "keep me\n\nrebase first")
    await settle {
      let reloaded = MessageDrafts(folder: self.folder)
      return reloaded.draft(for: "new").text == "keep me\n\nrebase first"
        && reloaded.draft(for: Self.legacyKey("g1")).isEmpty
    }
    let reloaded = MessageDrafts(folder: folder)
    #expect(reloaded.draft(for: "new").text == "keep me\n\nrebase first")
    #expect(reloaded.draft(for: Self.legacyKey("g1")).isEmpty)
  }

  // MARK: prune(keeping:)

  @Test func pruneDropsTheDraftOfARemovedSession() {
    let drafts = MessageDrafts(folder: folder)
    let removed = drafts.draft(for: "a")
    removed.text = "for a"

    drafts.prune(keeping: ["b"])

    #expect(drafts.draft(for: "a") !== removed)
    #expect(drafts.draft(for: "a").isEmpty)
  }

  @Test func pruneKeepsTheDraftsOfTheKeptKeys() {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = "for a"
    let kept = drafts.draft(for: "b")
    kept.text = "for b"
    let group = drafts.draft(for: "group:g1")
    group.text = "for the group"

    drafts.prune(keeping: ["b", "group:g1"])

    #expect(drafts.draft(for: "b") === kept)
    #expect(drafts.draft(for: "b").text == "for b")
    #expect(drafts.draft(for: "group:g1") === group)
  }

  @Test func pruneWithAnEmptySetDropsEveryDraft() {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = "for a"
    drafts.draft(for: "b").text = "for b"

    drafts.prune(keeping: [])

    #expect(drafts.draft(for: "a").isEmpty)
    #expect(drafts.draft(for: "b").isEmpty)
  }

  @Test func pruneThenSaveDeletesThePrunedDraftsImages() throws {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").add(paths: [try file("a.png")])
    drafts.draft(for: "b").add(paths: [try file("b.gif", Self.gif)])
    drafts.saveNow()

    drafts.prune(keeping: ["b"])
    drafts.saveNow()

    let kept = try #require(drafts.draft(for: "b").images.first)
    #expect(try imageFiles().count == 1)
    #expect(try imageFiles().first?.hasPrefix(kept.id.uuidString) == true)
  }

  @Test func pruneThenSaveLeavesNoDraftToReload() throws {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "removed-session").text = "for a"
    drafts.draft(for: "b").text = "for b"
    drafts.saveNow()

    drafts.prune(keeping: ["b"])
    drafts.saveNow()
    let reloaded = MessageDrafts(folder: folder)

    #expect(reloaded.draft(for: "removed-session").isEmpty)
    #expect(reloaded.draft(for: "b").text == "for b")
  }

  // MARK: replyKey(session:ref:number:) and replyKeys(_:)

  /// A session whose item has one draft per state in `posts`, numbered from 1.
  func replying(_ id: String, ref: String = "summary:1", source: TriageSource = .session, _ posts: [DraftPost])
    -> SessionSummary
  {
    var s = needsItem(id)
    let drafts = posts.enumerated().map { i, post in targetedDraft(post, number: i + 1) }
    s.triage = TriageItem(title: "Reply", kind: .review, summary: "", drafts: drafts, source: source, ref: ref)
    return s
  }

  @Test func aReplyKeySurvivesSaveAndLoad() {
    let key = MessageDrafts.replyKey(session: "s1", ref: "summary:3", number: 2)
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: key).text = "Thanks, fixed in abc123.\n\n@ann does this read better?"

    drafts.saveNow()
    let reloaded = MessageDrafts(folder: folder)

    #expect(reloaded.draft(for: key).text == "Thanks, fixed in abc123.\n\n@ann does this read better?")
  }

  @Test func replyKeysForDifferentNumbersRefsAndSessionsDiffer() {
    let keys = [
      MessageDrafts.replyKey(session: "s1", ref: "summary:3", number: 1),
      MessageDrafts.replyKey(session: "s1", ref: "summary:3", number: 2),
      MessageDrafts.replyKey(session: "s1", ref: "summary:4", number: 1),
      MessageDrafts.replyKey(session: "s2", ref: "summary:3", number: 1),
    ]

    #expect(Set(keys).count == keys.count)
  }

  /// A reply key never equals the session's message key or an Other answer key.
  @Test func aReplyKeyDiffersFromTheOtherKindsOfKey() {
    let reply = MessageDrafts.replyKey(session: "s1", ref: "summary:3", number: 2)

    #expect(reply != MessageDrafts.key(for: needsItem("s1")))
    #expect(reply != MessageDrafts.otherAnswerKey(session: "s1", ref: "summary:3", decision: 2))
  }

  @Test(arguments: [
    DraftPost.checking, .unresolved(error: "gh timed out"), .ready(replyTarget), .posting(replyTarget),
    .unknown(replyTarget, error: "HTTP 502"), .failed(replyTarget, error: "HTTP 422"),
  ])
  func replyKeysCoverADraftThatCanStillShowTheField(_ post: DraftPost) {
    let keys = MessageDrafts.replyKeys([replying("s1", [post])])

    #expect(keys == [MessageDrafts.replyKey(session: "s1", ref: "summary:1", number: 1)])
  }

  @Test(arguments: [
    DraftPost.copyOnly(reason: nil), .copyOnly(reason: "it has no fragment"),
    .posted(replyTarget, url: "https://github.com/PostHog/charts/pull/18303#discussion_r2002", text: "Thanks."),
  ])
  func replyKeysLeaveOutACopyOnlyOrPostedDraft(_ post: DraftPost) {
    #expect(MessageDrafts.replyKeys([replying("s1", [post])]).isEmpty)
  }

  @Test(arguments: [TriageSource.card, .rule, .summary, .fallback])
  func replyKeysLeaveOutTheDraftsOfAnItemThatIsNotTheSessionsCard(_ source: TriageSource) {
    #expect(MessageDrafts.replyKeys([replying("s1", source: source, [.ready(replyTarget)])]).isEmpty)
  }

  @Test func replyKeysCoverEachDraftOfEachSessionUnderItsItemsRef() {
    let sessions = [
      replying("s1", ref: "summary:3", [.ready(replyTarget), .posted(replyTarget, url: "u", text: "t"), .checking]),
      replying("s2", ref: "stop:9", [.failed(replyTarget, error: "HTTP 422")]),
    ]

    let keys = MessageDrafts.replyKeys(sessions)

    #expect(
      keys == [
        MessageDrafts.replyKey(session: "s1", ref: "summary:3", number: 1),
        MessageDrafts.replyKey(session: "s1", ref: "summary:3", number: 3),
        MessageDrafts.replyKey(session: "s2", ref: "stop:9", number: 1),
      ])
  }

  @Test func replyKeysOfASessionWithoutAnItemAreEmpty() {
    var s = needsItem("s1")
    s.triage = nil

    #expect(MessageDrafts.replyKeys([s]).isEmpty)
  }

  // MARK: decisionKeys(_:)

  /// A session whose item carries yes-or-no decisions with `numbers` under `ref`. sbd has opened no list for it.
  func deciding(_ id: String, ref: String = "summary:1", _ numbers: [Int]) -> SessionSummary {
    var s = needsItem(id)
    s.triage?.ref = ref
    s.triage?.decisions = numbers.map(yesNoDecision)
    return s
  }

  /// The Other answer key and the ask key of each decision in `numbers`.
  func keys(_ session: String, _ ref: String, _ numbers: [Int]) -> Set<String> {
    Set(numbers.flatMap { ["decision:\(session)/\(ref)/\($0)/other", "decision:\(session)/\(ref)/\($0)/ask"] })
  }

  @Test func decisionKeysNameEachDecisionOfTheItemsList() {
    #expect(MessageDrafts.decisionKeys([deciding("s1", [1, 2, 3])]) == keys("s1", "summary:1", [1, 2, 3]))
  }

  /// The reply's numbers need not run 1, 2, 3.
  @Test func decisionKeysUseTheDecisionsOwnNumbers() {
    #expect(MessageDrafts.decisionKeys([deciding("s1", [3, 7, 9])]) == keys("s1", "summary:1", [3, 7, 9]))
  }

  /// Once the first answer opens the list, the open list's ref and decisions name the keys, not the item's.
  @Test func decisionKeysFollowTheOpenListOverTheItem() {
    var s = deciding("s1", ref: "summary:2", [1, 2, 3])
    s.decisions = DecisionList(
      decisions: deciding("s1", [4, 5]).triage!.decisions, ref: "summary:1",
      answers: [DecisionAnswer(number: 4, labels: ["Yes"])])

    #expect(MessageDrafts.decisionKeys([s]) == keys("s1", "summary:1", [4, 5]))
  }

  /// Each decision's step has a thread field, so each decision keeps an unsent question as well as an unsent
  /// Other answer.
  @Test func decisionKeysIncludeTheAskKeyOfEachDecision() {
    let found = MessageDrafts.decisionKeys([deciding("s1", [1, 2])])

    #expect(
      Set(found.filter { $0.hasSuffix("/ask") }) == ["decision:s1/summary:1/1/ask", "decision:s1/summary:1/2/ask"])
  }

  /// An exchange on the list doesn't add or remove a key. The ask key belongs to the decision, not to the question.
  @Test func decisionKeysOfAListWithExchangesAreTheSameKeys() throws {
    var s = deciding("s1", [1, 2])
    s.decisions = DecisionList(
      decisions: s.triage!.decisions, ref: "summary:1",
      exchanges: [decisionExchange("q-1", about: 2, pending: true)])

    #expect(MessageDrafts.decisionKeys([s]) == keys("s1", "summary:1", [1, 2]))
  }

  @Test func decisionKeysLeaveOutAnItemWhoseAnswersSbdSent() {
    var s = deciding("s1", [1, 2, 3])
    s.decisionsSent = true

    #expect(MessageDrafts.decisionKeys([s]).isEmpty)
  }

  /// One decision shows no step view, so it has no Other answer field and no thread field.
  @Test func decisionKeysLeaveOutAnItemWithASingleDecision() {
    #expect(MessageDrafts.decisionKeys([deciding("s1", [1])]).isEmpty)
  }

  @Test func decisionKeysOfASessionWithoutAnItemAreEmpty() {
    var s = needsItem("s1")
    s.triage = nil

    #expect(MessageDrafts.decisionKeys([s]).isEmpty)
  }

  /// A group chat's decision keys name the session, not the group.
  @Test func decisionKeysOfAGroupChatNameTheSessionNotTheGroup() {
    var s = deciding("c1", [1, 2])
    s.chat = "g1"
    s.kind = .chat

    #expect(MessageDrafts.decisionKeys([s]) == keys("c1", "summary:1", [1, 2]))
  }

  @Test func decisionKeysCoverEverySession() {
    let found = MessageDrafts.decisionKeys([deciding("s1", [1, 2]), deciding("s2", ref: "stop:9", [1, 2])])

    #expect(found == keys("s1", "summary:1", [1, 2]).union(keys("s2", "stop:9", [1, 2])))
  }

  @Test func decisionKeysOfNoSessionsAreEmpty() {
    #expect(MessageDrafts.decisionKeys([]).isEmpty)
  }

  // MARK: saveNow() and loading

  @Test(arguments: [
    "hello",
    "line one\nline two\n",
    "quote \" backslash \\ slash / tab \t",
    "{\"text\": \"not a draft\"}",
    "null",
    "42",
    "emoji 👋 and accents ü é",
    "  padded  ",
  ])
  func saveThenReloadKeepsTheText(text: String) {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = text

    drafts.saveNow()
    let reloaded = MessageDrafts(folder: folder)

    #expect(reloaded.draft(for: "a").text == text)
  }

  @Test(arguments: ["a", "group:g1", "3F2504E0-4F89-11D3-9A0C-0305E82C3301", "group:with spaces/and slash"])
  func saveThenReloadKeepsTheKey(key: String) {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: key).text = "hello"

    drafts.saveNow()
    let reloaded = MessageDrafts(folder: folder)

    #expect(reloaded.draft(for: key).text == "hello")
  }

  @Test func saveThenReloadKeepsTheImagesNamesAndData() throws {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = "look"
    drafts.draft(for: "a").add(paths: [try file("a.png"), try file("b.gif", Self.gif)])

    drafts.saveNow()
    let reloaded = MessageDrafts(folder: folder)

    let images = reloaded.draft(for: "a").images
    #expect(images.map(\.name) == ["a.png", "b.gif"])
    #expect(images.map(\.data) == [Self.png, Self.gif])
  }

  @Test func saveThenReloadKeepsADraftThatHasOnlyImages() throws {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").add(paths: [try file("a.png")])

    drafts.saveNow()
    let reloaded = MessageDrafts(folder: folder)

    #expect(reloaded.draft(for: "a").text.isEmpty)
    #expect(reloaded.draft(for: "a").images.map(\.data) == [Self.png])
  }

  @Test func saveThenReloadKeepsEachKeysImagesApart() throws {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").add(paths: [try file("a.png")])
    drafts.draft(for: "group:g1").add(paths: [try file("b.gif", Self.gif)])

    drafts.saveNow()
    let reloaded = MessageDrafts(folder: folder)

    #expect(reloaded.draft(for: "a").images.map(\.name) == ["a.png"])
    #expect(reloaded.draft(for: "group:g1").images.map(\.name) == ["b.gif"])
  }

  @Test func saveWritesOneFilePerImageNamedByItsId() throws {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").add(paths: [try file("a.png"), try file("b.gif", Self.gif)])

    drafts.saveNow()

    let ids = drafts.draft(for: "a").images.map(\.id.uuidString)
    let files = try imageFiles()
    #expect(files.count == 2)
    for id in ids { #expect(files.contains { $0.hasPrefix(id) }) }
  }

  @Test func saveWritesTheImageDataIntoItsFile() throws {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").add(paths: [try file("b.gif", Self.gif)])

    drafts.saveNow()

    let name = try #require(try imageFiles().first)
    #expect(FileManager.default.contents(atPath: "\(folder)/\(name)") == Self.gif)
  }

  @Test func saveTwiceThenReloadKeepsTheImages() throws {
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").add(paths: [try file("a.png")])
    let ids = drafts.draft(for: "a").images.map(\.id)
    drafts.saveNow()
    let second = MessageDrafts(folder: folder)

    second.saveNow()
    let third = MessageDrafts(folder: folder)

    #expect(third.draft(for: "a").images.map(\.name) == ["a.png"])
    #expect(third.draft(for: "a").images.map(\.data) == [Self.png])
    #expect(third.draft(for: "a").images.map(\.id) == ids)
    #expect(try imageFiles().count == 1)
  }

  @Test func saveDoesNotWriteAnEmptyDraft() throws {
    let drafts = MessageDrafts(folder: folder)
    _ = drafts.draft(for: "never-typed-in")
    drafts.draft(for: "b").text = "for b"

    drafts.saveNow()

    #expect(!draftsJSON().contains("never-typed-in"))
    #expect(draftsJSON().contains("for b"))
    #expect(try imageFiles().isEmpty)
  }

  @Test func clearedDraftThenSaveLeavesNoImageFileAndNoEntry() throws {
    let drafts = MessageDrafts(folder: folder)
    let draft = drafts.draft(for: "session-cleared")
    draft.text = "look"
    draft.add(paths: [try file("a.png")])
    drafts.saveNow()
    _ = draft.escape(at: t0)
    _ = draft.escape(at: t0.addingTimeInterval(0.5))

    drafts.saveNow()

    #expect(try imageFiles().isEmpty)
    #expect(!draftsJSON().contains("session-cleared"))
    #expect(MessageDrafts(folder: folder).draft(for: "session-cleared").isEmpty)
  }

  @Test func removedImageThenSaveDeletesOnlyThatImagesFile() throws {
    let drafts = MessageDrafts(folder: folder)
    let draft = drafts.draft(for: "a")
    draft.text = "look"
    draft.add(paths: [try file("a.png"), try file("b.gif", Self.gif)])
    drafts.saveNow()
    let removed = try #require(draft.images.first { $0.name == "a.png" })

    draft.remove(removed.id)
    drafts.saveNow()

    let files = try imageFiles()
    #expect(files.count == 1)
    #expect(!files.contains { $0.hasPrefix(removed.id.uuidString) })
    #expect(MessageDrafts(folder: folder).draft(for: "a").images.map(\.name) == ["b.gif"])
  }

  @Test func saveDeletesAnImageFileThatNoDraftNames() throws {
    let stray = "\(folder)/\(UUID().uuidString)"
    try Self.png.write(to: URL(fileURLWithPath: stray))
    let drafts = MessageDrafts(folder: folder)
    drafts.draft(for: "a").text = "hello"

    drafts.saveNow()

    #expect(!FileManager.default.fileExists(atPath: stray))
  }

  @Test func saveAfterASuccessfulSendLeavesNoDraftToReload() async throws {
    let model = offlineModel()
    model.send = { _, _ in .null }
    let drafts = MessageDrafts(folder: folder)
    let draft = drafts.draft(for: "a")
    draft.text = "look"
    draft.add(paths: [try file("a.png")])
    drafts.saveNow()

    draft.submit("a", to: model)
    await settle { draft.isEmpty }
    drafts.saveNow()

    #expect(try imageFiles().isEmpty)
    #expect(MessageDrafts(folder: folder).draft(for: "a").isEmpty)
  }

  @Test func anEditSavesWithoutSaveNow() async {
    let drafts = MessageDrafts(folder: folder, saveDelay: 0.01)

    drafts.draft(for: "a").text = "typed"
    await settle { self.draftsJSON().contains("typed") }

    #expect(draftsJSON().contains("typed"))
  }

  @Test func anEditToALoadedDraftSavesWithoutSaveNow() async {
    let first = MessageDrafts(folder: folder)
    first.draft(for: "a").text = "saved"
    first.saveNow()
    let drafts = MessageDrafts(folder: folder, saveDelay: 0.01)

    drafts.draft(for: "a").text = "edited"
    await settle { self.draftsJSON().contains("edited") }

    #expect(draftsJSON().contains("edited"))
  }

  @Test func aPruneSavesWithoutSaveNow() async {
    let drafts = MessageDrafts(folder: folder, saveDelay: 0.01)
    drafts.draft(for: "a").text = "for a"
    drafts.draft(for: "b").text = "for b"
    drafts.saveNow()

    drafts.prune(keeping: ["b"])
    await settle { !self.draftsJSON().contains("for a") }

    #expect(!draftsJSON().contains("for a"))
    #expect(draftsJSON().contains("for b"))
  }

  @Test func loadSkipsAMissingImageFileAndKeepsTheRest() throws {
    let drafts = MessageDrafts(folder: folder)
    let draft = drafts.draft(for: "a")
    draft.text = "look"
    draft.add(paths: [try file("a.png"), try file("b.gif", Self.gif)])
    drafts.saveNow()
    try FileManager.default.removeItem(atPath: "\(folder)/\(draft.images[0].id.uuidString)")

    let reloaded = MessageDrafts(folder: folder).draft(for: "a")

    #expect(reloaded.text == "look")
    #expect(reloaded.images.map(\.name) == ["b.gif"])
  }

  @Test func loadOfAnUndecodableIndexLoadsNoDrafts() throws {
    try Data("not json".utf8).write(to: URL(fileURLWithPath: "\(folder)/drafts.json"))

    let drafts = MessageDrafts(folder: folder)

    #expect(drafts.draft(for: "a").isEmpty)
  }

  @Test func storeOnAMissingFolderLoadsNoDrafts() {
    let drafts = MessageDrafts(folder: "\(root)/missing")

    #expect(drafts.draft(for: "a").isEmpty)
  }

  @Test func saveCreatesTheFolderAndItsParentForTheUserOnly() throws {
    let home = "\(root)/home"
    let drafts = MessageDrafts(folder: "\(home)/drafts")
    drafts.draft(for: "a").text = "secret"

    drafts.saveNow()

    for path in [home, "\(home)/drafts"] {
      let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
      #expect(mode == 0o700)
    }
  }

  @Test func storeOnAnEmptyFolderLoadsNoDrafts() {
    let drafts = MessageDrafts(folder: folder)

    #expect(drafts.draft(for: "a").isEmpty)
    #expect(drafts.draft(for: "group:g1").isEmpty)
  }

  @Test func saveOfAnEmptyStoreThenReloadLoadsNoDrafts() throws {
    MessageDrafts(folder: folder).saveNow()

    let reloaded = MessageDrafts(folder: folder)

    #expect(reloaded.draft(for: "a").isEmpty)
    #expect(try imageFiles().isEmpty)
  }
}

@MainActor
@Suite struct BoardModelMessageDrafts {
  @Test func aRefreshKeepsTheDraftOfARemovedSession() {
    let model = appliedModel([needsItem("a"), needsItem("b"), chatItem("c", group: "g")])
    model.messageDraft(for: needsItem("a")).text = "kept"
    model.messageDraft(for: needsItem("b")).text = "removed"
    model.messageDraft(for: chatItem("c", group: "g")).text = "chat"
    model.apply(.success([needsItem("a"), chatItem("c", group: "g")]), followups: nil)
    #expect(model.messageDraft(for: needsItem("a")).text == "kept")
    #expect(model.messageDraft(for: needsItem("b")).text == "removed")
    #expect(model.messageDraft(for: chatItem("c", group: "g")).text == "chat")
  }

  @Test func aFailedRefreshKeepsEveryDraft() {
    let model = appliedModel([needsItem("a")])
    model.messageDraft(for: needsItem("a")).text = "kept"
    model.apply(.failure(Boom()), followups: nil)
    #expect(model.messageDraft(for: needsItem("a")).text == "kept")
  }

  @Test func twoChatSessionsOfOneGroupHaveTheirOwnDrafts() {
    let model = appliedModel([chatItem("c", group: "g"), chatItem("d", group: "g")])
    model.messageDraft(for: chatItem("c", group: "g")).text = "for c"

    #expect(model.messageDraft(for: chatItem("c", group: "g")) !== model.messageDraft(for: chatItem("d", group: "g")))
    #expect(model.messageDraft(for: chatItem("d", group: "g")).text.isEmpty)
  }
}
