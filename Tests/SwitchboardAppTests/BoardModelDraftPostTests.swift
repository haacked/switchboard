import AppKit
import Combine
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

/// A session whose Inbox item is its own card under `ref`, with one draft per state in `posts`, numbered from 1.
func withDrafts(_ id: String, ref: String = "summary:1", _ posts: [DraftPost]) -> SessionSummary {
  var s = needsItem(id)
  let drafts = posts.enumerated().map { i, post in targetedDraft(post, number: i + 1, text: "Draft \(i + 1)") }
  s.triage = TriageItem(
    title: "Reply to ann", kind: .review, summary: "", drafts: drafts, source: .session, ref: ref)
  return s
}

/// The session as sbd lists it once a prompt has started its next turn, which takes the Inbox item away.
func prompted(_ s: SessionSummary) -> SessionSummary {
  var s = s
  s.state = .working
  s.triage = nil
  return s
}

/// What sbd answers to a check of draft 1 of `summary:1`, whose field holds "Edited.".
enum CheckAnswer: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case draftPosted, draftPostedWithBlankLines, draftPostedOtherText, draftFailed
  case itemPosted, itemPostedOtherText, itemFailed, newerItemPosted
  case urlAlone, nothing

  var testDescription: String { rawValue }

  var clears: Bool {
    switch self {
    case .draftPosted, .draftPostedWithBlankLines, .itemPosted: true
    default: false
    }
  }

  func json() throws -> JSON {
    func posted(_ text: String) -> DraftPost {
      .posted(replyTarget, url: "https://github.com/o/r/pull/1#r2", text: text)
    }
    func item(_ post: DraftPost, ref: String = "summary:1") throws -> JSON {
      var item = try #require(withDrafts("a", [post]).triage)
      item.ref = ref
      return try JSON(encoding: item)
    }
    func draft(_ post: DraftPost) throws -> JSON {
      let draft = try #require(withDrafts("a", [post]).triage?.drafts.first)
      return .object(["draft": try JSON(encoding: draft)])
    }
    return switch self {
    case .draftPosted: try draft(posted("Edited."))
    case .draftPostedWithBlankLines: try draft(posted("\nEdited.\n"))
    case .draftPostedOtherText: try draft(posted("Draft 1"))
    case .draftFailed: try draft(.failed(replyTarget, error: "no such reply"))
    case .itemPosted: try item(posted("Edited."))
    case .itemPostedOtherText: try item(posted("Draft 1"))
    case .itemFailed: try item(.failed(replyTarget, error: "no such reply"))
    case .newerItemPosted: try item(posted("Edited."), ref: "summary:2")
    case .urlAlone: .object(["url": .string("https://github.com/o/r/pull/1#r2")])
    case .nothing: .null
    }
  }
}

/// The items of a failed check and of an Operator question, which take the place of a session's own item.
let failedCIItem = TriageItem(title: "CI failed", kind: .review, summary: "", source: .rule, ref: "rule:CI failed")
let operatorQuestionItem = TriageItem(
  title: "Operator: Merge #7?", kind: .question, summary: "", source: .report, ref: "report:7")

/// Every way for sbd to stop offering draft 2 of session `a`'s `summary:1` while the session stays listed.
enum LostDraft: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case prompt, newRef, numberGone, copyOnly, copyOnlyWithReason, permissionCard, questionCard, rule, duePause
  case operatorQuestion

  func session() throws -> SessionSummary {
    let ready = DraftPost.ready(replyTarget)
    let before = withDrafts("a", [ready, ready])
    switch self {
    case .prompt: return prompted(before)
    case .newRef: return withDrafts("a", ref: "summary:2", [ready, ready])
    case .numberGone: return withDrafts("a", [ready])
    case .copyOnly: return withDrafts("a", [ready, .copyOnly(reason: nil)])
    case .copyOnlyWithReason: return withDrafts("a", [ready, .copyOnly(reason: "the session has another PR now")])
    case .permissionCard: return try carded(before, kind: .permission)
    case .questionCard: return try carded(before, kind: .question)
    case .rule:
      var s = before
      s.triage = failedCIItem
      return s
    case .duePause: return pausedItem("a", state: .needsYou, due: .reminder)
    case .operatorQuestion:
      var s = before
      s.triage = operatorQuestionItem
      return s
    }
  }
}

/// What the Inbox draws in place of session `a`'s item, which still lists its draft of `summary:1`. sbd sends a due
/// pause's item without drafts, so `duePause` checks that the app doesn't depend on that.
enum HiddenItem: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case failedRemoval, duePause

  func session(_ post: DraftPost = .ready(replyTarget)) -> SessionSummary {
    var s = withDrafts("a", [post])
    switch self {
    case .failedRemoval: s.removal = removalSession("a", .failed).removal
    case .duePause: s.pauseDue = .reminder
    }
    return s
  }

  var testDescription: String { rawValue }
}

private let sessionText = "Good catch, fixed in the next commit."

@MainActor
@Suite struct BoardModelDraftPostTests {
  let key = MessageDrafts.replyKey(session: "a", ref: "summary:1", number: 1)

  // MARK: The request

  @Test func aPostSendsDraftPostWithTheSessionRefNumberAndEditedText() async {
    let sent = await firstRequest { $0.postDraft("a", ref: "summary:1", number: 2, text: "Thanks, fixed in abc123.") }

    #expect(sent.op == "draft-post")
    #expect(sent.args == ["session": "a", "ref": "summary:1", "draft": 2, "text": "Thanks, fixed in abc123."])
  }

  /// `sb draft post` sends the item's ref, the draft's number, and the text as given, and sbd trims it. The app
  /// must send the same arguments for the same draft, so it passes the text through unchanged too.
  @Test(arguments: [
    "Thanks, fixed.",
    "@path/to/file reads as a file under -F",
    "a=b and body=c",
    "line one\nline two\n\nline four",
    "CRLF line\r\nnext line",
    "Unicode 👋🏽 é ü",
    "\n\n  surrounded by blank lines  \n\n",
  ])
  func thePostsArgumentsEqualTheDraftPostContractThatSbSends(_ text: String) async {
    let item = withDrafts("s1", ref: "summary:3", [.ready(replyTarget), .ready(replyTarget)]).triage!
    let draft = item.drafts[1]
    let expected: [String: JSON] = [
      "session": .string("s1"), "ref": .string(item.ref), "draft": .number(Double(draft.number)),
      "text": .string(text),
    ]

    let sent = await firstRequest { $0.postDraft("s1", ref: item.ref, number: draft.number, text: text) }

    #expect(sent.op == "draft-post")
    #expect(sent.args == expected)
  }

  @Test func checkAgainSendsDraftCheckWithTheSessionRefAndNumber() async {
    let sent = await firstRequest { $0.checkDraft("s1", ref: "summary:3", number: 2) }

    #expect(sent.op == "draft-check")
    #expect(sent.args == ["session": "s1", "ref": "summary:3", "draft": 2])
  }

  // MARK: A refusal

  @Test func aRefusalKeepsTheEditedText() async {
    let model = offlineModel()
    model.send = { _, _ in throw APIError("a has a new item since you looked. Look again") }
    let field = model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText)
    field.text = "Thanks, fixed in abc123."

    model.postDraft("a", ref: "summary:1", number: 1, text: field.text)
    await settle { model.draftErrors[key] != nil && model.postingDrafts.isEmpty }

    #expect(field.text == "Thanks, fixed in abc123.")
    #expect(model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText).text == field.text)
  }

  @Test func aRefusalSetsThatDraftsErrorAndNotTheWindowsBanner() async {
    let model = offlineModel()
    model.send = { _, _ in throw APIError("a has a new item since you looked. Look again") }
    let other = MessageDrafts.replyKey(session: "a", ref: "summary:1", number: 2)

    model.postDraft("a", ref: "summary:1", number: 1, text: "Thanks.")
    await settle { model.draftErrors[key] != nil }

    let error = model.draftErrors[key] ?? ""
    #expect(error.contains("a has a new item since you looked"))
    #expect(model.draftErrors[other] == nil)
    #expect(model.actionError == nil)
  }

  @Test func anAcceptedPostClearsThatDraftsError() async {
    let model = offlineModel()
    model.send = { _, _ in throw Boom() }
    model.postDraft("a", ref: "summary:1", number: 1, text: "Thanks.")
    await settle { model.draftErrors[key] != nil && model.postingDrafts.isEmpty }
    model.send = { _, _ in .null }

    model.postDraft("a", ref: "summary:1", number: 1, text: "Thanks.")
    await settle { model.draftErrors[key] == nil && model.postingDrafts.isEmpty }

    #expect(model.draftErrors[key] == nil)
  }

  // MARK: A success

  /// Once the draft is posted, its edited text has nothing left to post. A later appearance shows the session's
  /// text again, whether the model empties the field or forgets it.
  @Test func aSuccessClearsTheStoredText() async {
    let model = offlineModel()
    model.send = { _, _ in .null }
    model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText).text = "Thanks, fixed."

    model.postDraft("a", ref: "summary:1", number: 1, text: "Thanks, fixed.")
    await settle {
      model.postingDrafts.isEmpty
        && model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "").text != "Thanks, fixed."
    }

    #expect(model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "").text != "Thanks, fixed.")
  }

  @Test func aSuccessLeavesOtherDraftsTextAlone() async {
    let model = offlineModel()
    model.send = { _, _ in .null }
    model.replyDraft(session: "a", ref: "summary:1", number: 2, initial: sessionText).text = "Second, edited."

    model.postDraft("a", ref: "summary:1", number: 1, text: "Thanks.")
    await settle { model.postingDrafts.isEmpty }

    #expect(model.replyDraft(session: "a", ref: "summary:1", number: 2, initial: sessionText).text == "Second, edited.")
  }

  // MARK: A double press

  @Test func thePostingSetHoldsTheDraftWhileSbdPosts() async {
    let (model, release, requests) = heldModel()

    model.postDraft("a", ref: "summary:1", number: 1, text: "Thanks.")
    await settle { requests.value == 1 }
    let held = model.postingDrafts.contains(key)
    release.signal()
    await settle { model.postingDrafts.isEmpty }

    #expect(held)
    #expect(model.postingDrafts.isEmpty)
  }

  @Test func aSecondCheckAgainWaitsForTheFirstAnswer() async {
    let (model, release, requests) = heldModel()

    model.checkDraft("a", ref: "summary:1", number: 1)
    model.checkDraft("a", ref: "summary:1", number: 1)
    await settle { requests.value >= 1 }
    let held = model.checkingDrafts.contains(key)
    release.signal()
    release.signal()
    await settle { model.checkingDrafts.isEmpty }
    try? await Task.sleep(nanoseconds: 50_000_000)

    #expect(held)
    #expect(requests.value == 1)
  }

  @Test func aDoublePressSendsOneRequest() async {
    let (model, release, requests) = heldModel()

    model.postDraft("a", ref: "summary:1", number: 1, text: "Thanks.")
    model.postDraft("a", ref: "summary:1", number: 1, text: "Thanks.")
    // A second signal keeps a second request from holding its thread forever if the guard fails.
    release.signal()
    release.signal()
    await settle { model.postingDrafts.isEmpty }
    try? await Task.sleep(nanoseconds: 50_000_000)

    #expect(requests.value == 1)
  }

  @Test func postsOfTwoDraftsEachGoOut() async {
    let (model, release, requests) = heldModel()

    model.postDraft("a", ref: "summary:1", number: 1, text: "First.")
    model.postDraft("a", ref: "summary:1", number: 2, text: "Second.")
    release.signal()
    release.signal()
    await settle { model.postingDrafts.isEmpty && requests.value == 2 }

    #expect(requests.value == 2)
  }

  // MARK: replyDraft(session:ref:number:initial:)

  @Test func theReplyKeyNamesTheSessionTheRefAndTheNumber() {
    #expect(MessageDrafts.replyKey(session: "s1", ref: "summary:3", number: 2) == "reply:s1/summary:3/2")
  }

  @Test func aNewReplyDraftStartsWithTheSessionsText() {
    let model = offlineModel()

    let field = model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText)

    #expect(field.text == sessionText)
  }

  @Test func anEditedReplyDraftKeepsTheEditOverTheSessionsText() {
    let model = offlineModel()
    model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText).text = "Edited."

    let field = model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText)

    #expect(field.text == "Edited.")
  }

  /// An empty field is filled again on its next appearance, so Post never sends an empty reply by accident.
  @Test func anEmptiedReplyDraftStartsAgainWithTheSessionsText() {
    let model = offlineModel()
    model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText).text = ""

    let field = model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText)

    #expect(field.text == sessionText)
  }

  /// SwiftUI rebuilds the view on each refresh, so the field must find the same object each time.
  @Test func theSameDraftReturnsTheSameObject() {
    let model = offlineModel()

    let first = model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText)
    let second = model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText)

    #expect(first === second)
  }

  @Test func aReplyDraftOfAnotherRefStartsWithItsOwnText() {
    let model = offlineModel()
    model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText).text = "Edited."

    let field = model.replyDraft(session: "a", ref: "summary:2", number: 1, initial: "The new card's draft.")

    #expect(field.text == "The new card's draft.")
  }

  @Test func anEditedReplyDraftSurvivesARelaunch() async {
    let folder = "\(NSTemporaryDirectory())reply-drafts-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(atPath: folder) }
    _ = NSApplication.shared
    let client = Client(home: Home(path: NSTemporaryDirectory() + "no-sbd-" + UUID().uuidString))
    let first = BoardModel(client: client, draftsFolder: folder)
    first.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText).text = "Edited before quit."
    await settle {
      (try? String(contentsOfFile: "\(folder)/drafts.json", encoding: .utf8))?.contains("Edited before quit") == true
    }

    let relaunched = BoardModel(client: client, draftsFolder: folder)

    let field = relaunched.replyDraft(session: "a", ref: "summary:1", number: 1, initial: sessionText)
    #expect(field.text == "Edited before quit.")
  }

  // MARK: Pruning on refresh

  /// Every state that can still post, or that shows the user's text, keeps the field.
  @Test(arguments: [
    DraftPost.checking, .unresolved(error: "gh timed out"), .ready(replyTarget), .posting(replyTarget),
    .unknown(replyTarget, error: "HTTP 502"), .failed(replyTarget, error: "HTTP 422"),
  ])
  func aRefreshKeepsTheTextOfADraftThatStillShows(_ post: DraftPost) {
    let model = appliedModel([withDrafts("a", [post])])
    let field = model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1")
    field.text = "Edited."

    model.apply(.success([withDrafts("a", [post])]), followups: nil)

    #expect(model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1") === field)
    #expect(field.text == "Edited.")
  }

  @Test func aRefreshDropsTheTextOfAPostedDraft() {
    let model = appliedModel([withDrafts("a", [.ready(replyTarget)])])
    let field = model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1")
    field.text = "Edited."
    let posted = DraftPost.posted(
      replyTarget, url: "https://github.com/PostHog/charts/pull/18303#discussion_r2002", text: "Edited.")

    model.apply(.success([withDrafts("a", [posted])]), followups: nil)

    let after = model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1")
    #expect(after !== field)
    #expect(after.text == "Draft 1")
  }

  @Test func aRefreshDropsTheTextOfADraftWhoseSessionLeft() {
    let model = appliedModel([withDrafts("a", [.ready(replyTarget)]), withDrafts("b", [.ready(replyTarget)])])
    model.replyDraft(session: "b", ref: "summary:1", number: 1, initial: "Draft 1").text = "Edited."

    model.apply(.success([withDrafts("a", [.ready(replyTarget)])]), followups: nil)

    #expect(model.replyDraft(session: "b", ref: "summary:1", number: 1, initial: "Draft 1").text == "Draft 1")
  }

  /// A new card is a new ref, so its draft 1 may answer another comment.
  @Test func aRefreshKeepsTheEditOfADraftWhoseItemHasANewRefApartFromTheNewCardsDraft() {
    let model = appliedModel([withDrafts("a", ref: "summary:1", [.ready(replyTarget)])])
    model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1").text = "Edited."

    model.apply(.success([withDrafts("a", ref: "summary:2", [.ready(replyTarget)])]), followups: nil)

    #expect(model.keptDrafts.map(\.key) == [key])
    #expect(model.keptDrafts.map(\.text) == ["Edited."])
    #expect(model.replyDraft(session: "a", ref: "summary:2", number: 1, initial: "New draft").text == "New draft")
  }

  /// The reply keys join the message and Other answer keys, so a prune keeps all three kinds.
  @Test func aRefreshKeepsTheSessionsMessageDraftAndOtherAnswerBesideItsReplyDraft() {
    var s = withDrafts("a", [.ready(replyTarget)])
    s.triage?.decisions = [1, 2].map(yesNoDecision)
    let model = appliedModel([s])
    model.messageDraft(for: s).text = "message"
    model.otherAnswerDraft(session: "a", ref: "summary:1", decision: 2).text = "other"
    model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1").text = "Edited."

    model.apply(.success([s]), followups: nil)

    #expect(model.messageDraft(for: s).text == "message")
    #expect(model.otherAnswerDraft(session: "a", ref: "summary:1", decision: 2).text == "other")
    #expect(model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1").text == "Edited.")
  }

  // MARK: Edited replies that the item no longer offers

  /// A model whose session `a` offers one ready draft, which the user edited to `text`.
  private func editedModel(_ text: String = "Edited.") -> (BoardModel, MessageField.Draft) {
    let model = appliedModel([withDrafts("a", [.ready(replyTarget)])])
    let field = edit(model, to: text)
    return (model, field)
  }

  @discardableResult
  private func edit(_ model: BoardModel, number: Int = 1, to text: String) -> MessageField.Draft {
    let field = model.replyDraft(session: "a", ref: "summary:1", number: number, initial: "Draft \(number)")
    field.text = text
    return field
  }

  private func apply(_ s: SessionSummary, to model: BoardModel) { model.apply(.success([s]), followups: nil) }

  @Test func aPromptThatDropsTheItemKeepsTheEditedReply() throws {
    let s = withDrafts("a", [.ready(replyTarget)])
    let model = appliedModel([s])
    model.replyDraft(
      session: "a", ref: "summary:1", number: 1, initial: "Draft 1", label: "Reply to ann", url: replyTarget.url
    ).text = "Edited."

    apply(prompted(s), to: model)

    try #require(model.keptDrafts.count == 1)
    let kept = model.keptDrafts[0]
    #expect(kept.key == key)
    #expect(kept.id == key)
    #expect(kept.session == "a")
    #expect(kept.text == "Edited.")
    #expect(kept.label == "Reply to ann")
    #expect(kept.url == replyTarget.url)
    #expect(!kept.mayBePosted)
  }

  @Test(arguments: LostDraft.allCases)
  func anEditedReplyStaysHoweverItsItemStopsOfferingIt(_ loss: LostDraft) throws {
    let model = appliedModel([withDrafts("a", [.ready(replyTarget), .ready(replyTarget)])])
    let field = edit(model, number: 2, to: "Edited.")

    apply(try loss.session(), to: model)

    #expect(model.keptDrafts.map(\.key) == [MessageDrafts.replyKey(session: "a", ref: "summary:1", number: 2)])
    #expect(model.keptDrafts.map(\.text) == ["Edited."])
    #expect(model.replyField(session: "a", ref: "summary:1", number: 2) === field)
  }

  @Test(arguments: HiddenItem.allCases)
  func anEditedReplyWhoseItemIsHiddenIsKeptUntilTheItemComesBack(_ hidden: HiddenItem) {
    let (model, field) = editedModel()

    apply(hidden.session(), to: model)
    #expect(model.keptDrafts.map(\.key) == [key])
    #expect(model.keptDrafts.map(\.text) == ["Edited."])

    apply(withDrafts("a", [.ready(replyTarget)]), to: model)
    #expect(model.keptDrafts.isEmpty)
    #expect(model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1") === field)
    #expect(field.text == "Edited.")
  }

  /// Keep brings the reply's field back before the next refresh.
  @Test func keepOfAFailedRemovalTakesTheKeptReplyAwayAtOnce() async throws {
    let (model, field) = editedModel()
    apply(HiddenItem.failedRemoval.session(), to: model)
    try #require(model.keptDrafts.count == 1)
    model.send = { _, _ in .null }

    model.keepRemoval("a")
    await settle { model.allSessions.first?.removal == nil }

    #expect(model.keptDrafts.isEmpty)
    #expect(model.replyField(session: "a", ref: "summary:1", number: 1) === field)
    #expect(field.text == "Edited.")
  }

  @Test(arguments: HiddenItem.allCases)
  func aReplyDiscardedWhileItsItemIsHiddenStartsAgainWithTheSessionsText(_ hidden: HiddenItem) throws {
    let (model, _) = editedModel()
    apply(hidden.session(), to: model)

    model.discardKeptDraft(try #require(model.keptDrafts.first))
    apply(withDrafts("a", [.ready(replyTarget)]), to: model)

    #expect(model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1").text == "Draft 1")
  }

  @Test(arguments: HiddenItem.allCases)
  func aHiddenItemKeepsNothingForAReplyThatIsPostedAsEdited(_ hidden: HiddenItem) {
    let (model, _) = editedModel()

    apply(hidden.session(.posted(replyTarget, url: replyTarget.url, text: "Edited.")), to: model)

    #expect(model.keptDrafts.isEmpty)
  }

  @Test(arguments: HiddenItem.allCases)
  func aHiddenItemWhosePostIsUnknownKeepsTheReplyWithItsWarning(_ hidden: HiddenItem) {
    let (model, _) = editedModel()

    apply(hidden.session(.unknown(replyTarget, error: "HTTP 502")), to: model)

    #expect(model.keptDrafts.map(\.text) == ["Edited."])
    #expect(model.keptDrafts.map(\.mayBePosted) == [true])
  }

  /// A refresh fills in the label and the link of a draft that has none. sbd's own resolved link comes first, and an
  /// agent's `replyTo` counts only when it names a GitHub comment.
  @Test(
    arguments: [
      (
        .ready(replyTarget), "https://github.com/PostHog/charts/pull/18303/files#r1001", replyTarget.url
      ),
      (
        .checking, "https://github.com/PostHog/charts/pull/18303/files#r1001",
        "https://github.com/PostHog/charts/pull/18303/files#r1001"
      ),
      (.copyOnly(reason: "replyTo is not an https://github.com URL"), "https://example.com/comment", nil),
    ] as [(DraftPost, String, String?)])
  func aRefreshNotesTheLabelAndTheLinkOfAnEditedReply(_ post: DraftPost, _ replyTo: String, _ url: String?) {
    var s = withDrafts("a", [post])
    s.triage?.drafts = [targetedDraft(post, text: "Draft 1", replyTo: replyTo)]
    let model = appliedModel([s])
    edit(model, to: "Edited.")

    apply(s, to: model)
    apply(prompted(s), to: model)

    #expect(model.keptDrafts.map(\.label) == ["Reply to ann"])
    #expect(model.keptDrafts.map(\.url) == [url])
  }

  @Test func aRefreshWithoutALabelOrALinkKeepsTheKnownOnes() {
    var s = withDrafts("a", [.copyOnly(reason: "its URL names no comment")])
    let model = appliedModel([s])
    model.replyDraft(
      session: "a", ref: "summary:1", number: 1, initial: "Draft 1", label: "Reply to ann", url: replyTarget.url
    ).text = "Edited."
    s.triage?.drafts = [
      InboxDraft(
        TriageDraft(label: nil, text: "Draft 1", replyTo: "https://example.com/comment"), number: 1,
        post: .copyOnly(reason: "its URL names no comment"))
    ]

    apply(s, to: model)
    apply(prompted(s), to: model)

    #expect(model.keptDrafts.map(\.label) == ["Reply to ann"])
    #expect(model.keptDrafts.map(\.url) == [replyTarget.url])
  }

  @Test(arguments: [Card.Kind.permission, .question])
  func aCardThatLeadsTheItemKeepsTheEditedReplyForItsReturn(_ kind: Card.Kind) throws {
    let s = withDrafts("a", [.ready(replyTarget)])
    let (model, field) = editedModel()
    apply(try carded(s, kind: kind), to: model)
    try #require(model.keptDrafts.map(\.key) == [key])

    apply(s, to: model)

    #expect(model.keptDrafts.isEmpty)
    #expect(model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1") === field)
    #expect(field.text == "Edited.")
  }

  @Test func aCopyOnlyDraftThatIsReadyAgainShowsTheEditOnlyInItsField() throws {
    let (model, field) = editedModel()
    apply(withDrafts("a", [.copyOnly(reason: "sbd hasn't read this session's PR yet")]), to: model)
    try #require(model.keptDrafts.map(\.text) == ["Edited."])

    apply(withDrafts("a", [.ready(replyTarget)]), to: model)

    #expect(model.keptDrafts.isEmpty)
    #expect(model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1") === field)
    #expect(field.text == "Edited.")
  }

  /// Nil leaves the text that the field starts with. "Draft 1" after an edit is what "Use the session's text" sets.
  @Test(arguments: [nil, "Draft 1", "\nDraft 1\n\n", "", "\n  \n\r\n"] as [String?])
  func aReplyWithoutAnEditGoesWithItsItem(_ text: String?) {
    let s = withDrafts("a", [.ready(replyTarget)])
    let model = appliedModel([s])
    let field = model.replyDraft(session: "a", ref: "summary:1", number: 1, initial: "Draft 1")
    if let text {
      field.text = "Edited."
      apply(s, to: model)
      field.text = text
    }

    apply(prompted(s), to: model)

    #expect(model.keptDrafts.isEmpty)
    #expect(model.replyField(session: "a", ref: "summary:1", number: 1).text.isEmpty)
  }

  /// sbd posts a reply without its outer blank lines. The spaces that start a line are part of the reply.
  @Test(
    arguments: [
      ("Edited.", "Edited.", false),
      ("\n\nEdited.\n", "Edited.", false),
      ("Edited.", "\nEdited.\n\n", false),
      ("Edited again.", "Edited.", true),
      ("  Edited.", "Edited.", true),
    ] as [(String, String, Bool)])
  func aPostedDraftKeepsTheFieldOnlyWhenItHoldsOtherText(_ text: String, _ posted: String, _ kept: Bool) {
    let (model, _) = editedModel(text)

    apply(withDrafts("a", [.posted(replyTarget, url: replyTarget.url, text: posted)]), to: model)

    #expect(model.keptDrafts.map(\.text) == (kept ? [text] : []))
    #expect(model.replyField(session: "a", ref: "summary:1", number: 1).text == (kept ? text : ""))
  }

  @Test func aSessionThatLeavesDropsItsKeptReply() throws {
    let (model, _) = editedModel()
    apply(prompted(withDrafts("a", [])), to: model)
    try #require(model.keptDrafts.count == 1)

    model.apply(.success([needsItem("b")]), followups: nil)

    #expect(model.keptDrafts.isEmpty)
    #expect(model.replyField(session: "a", ref: "summary:1", number: 1).text.isEmpty)
  }

  @Test func aFailedRefreshKeepsTheKeptReply() {
    let (model, field) = editedModel()
    apply(prompted(withDrafts("a", [])), to: model)

    model.apply(.failure(Boom()), followups: nil)

    #expect(model.keptDrafts.map(\.text) == ["Edited."])
    #expect(model.replyField(session: "a", ref: "summary:1", number: 1) === field)
  }

  /// A published value redraws every view that observes the model, and a refresh runs each second.
  @Test func anEqualRefreshPublishesTheKeptRepliesOnceInTheOrderOfTheirNumbers() {
    let s = withDrafts("a", Array(repeating: .ready(replyTarget), count: 10))
    let model = appliedModel([s])
    for number in [10, 2, 1] { edit(model, number: number, to: "Edited \(number).") }
    var published = 0
    let subscription = model.$keptDrafts.dropFirst().sink { _ in published += 1 }
    defer { subscription.cancel() }

    for _ in 0..<3 { apply(prompted(s), to: model) }

    #expect(model.keptDrafts.map(\.text) == ["Edited 1.", "Edited 2.", "Edited 10."])
    #expect(published == 1)
  }

  @Test func aDiscardDropsOnlyThatKeptReply() throws {
    let s = withDrafts("a", [.ready(replyTarget), .ready(replyTarget)])
    let model = appliedModel([s])
    edit(model, number: 1, to: "Edited 1.")
    edit(model, number: 2, to: "Edited 2.")
    apply(prompted(s), to: model)
    try #require(model.keptDrafts.count == 2)
    model.draftErrors[key] = "HTTP 502"

    model.discardKeptDraft(try #require(model.keptDrafts.first { $0.key == key }))
    let discarded = model.keptDrafts.map(\.text)
    apply(prompted(s), to: model)

    #expect(model.draftErrors[key] == nil)
    #expect(discarded == ["Edited 2."])
    #expect(model.keptDrafts.map(\.text) == ["Edited 2."])
    #expect(model.replyField(session: "a", ref: "summary:1", number: 1).text.isEmpty)
  }

  // MARK: A post whose item goes

  /// Presses Post on an edited reply and holds sbd's answer, then takes the item away. A refresh that still lists the
  /// draft as ready comes first when `refreshed` is true.
  private func heldPost(refreshed: Bool, answer: @escaping @Sendable () throws -> JSON) async -> (
    BoardModel, DispatchSemaphore
  ) {
    let (model, _) = editedModel()
    let release = DispatchSemaphore(value: 0)
    let requests = Counter()
    model.send = { _, _ in
      requests.increment()
      release.wait()
      return try answer()
    }
    model.postDraft("a", ref: "summary:1", number: 1, text: "Edited.")
    await settle { requests.value == 1 }
    let s = withDrafts("a", [.ready(replyTarget)])
    if refreshed { apply(s, to: model) }
    apply(prompted(s), to: model)
    return (model, release)
  }

  @Test(arguments: [false, true])
  func aPostThatSucceedsAfterItsItemWentClearsTheKeptReply(refreshed: Bool) async {
    let (model, release) = await heldPost(refreshed: refreshed) { .null }
    let held = model.keptDrafts

    release.signal()
    await settle { model.postingDrafts.isEmpty }

    #expect(held.map(\.text) == ["Edited."])
    #expect(held.map(\.mayBePosted) == [true])
    #expect(model.keptDrafts.isEmpty)
    #expect(model.replyField(session: "a", ref: "summary:1", number: 1).text.isEmpty)
  }

  /// The request can fail after GitHub took the reply, so the warning stays.
  @Test(arguments: [false, true])
  func aPostThatFailsAfterItsItemWentKeepsTheReplyAndItsWarning(refreshed: Bool) async {
    let (model, release) = await heldPost(refreshed: refreshed) { throw Boom() }
    let held = model.keptDrafts

    release.signal()
    await settle { model.postingDrafts.isEmpty && model.draftErrors[key] != nil }
    apply(prompted(withDrafts("a", [])), to: model)

    #expect(held.map(\.mayBePosted) == [true])
    #expect(model.keptDrafts.map(\.text) == ["Edited."])
    #expect(model.keptDrafts.map(\.mayBePosted) == [true])
    #expect(model.draftErrors[key] != nil)
  }

  /// sbd answers with the item while the session has one, and with the draft alone once the check took the item away.
  @Test(arguments: CheckAnswer.allCases, [false, true])
  func aCheckClearsTheEditOnlyWhenGitHubHasItsText(_ answer: CheckAnswer, itemGoesFirst: Bool) async throws {
    let (model, _) = editedModel()
    let unknown = withDrafts("a", [.unknown(replyTarget, error: "HTTP 502")])
    apply(unknown, to: model)
    let json = try answer.json()
    let release = DispatchSemaphore(value: 0)
    model.send = { _, _ in
      release.wait()
      return json
    }

    model.checkDraft("a", ref: "summary:1", number: 1)
    if itemGoesFirst { apply(prompted(unknown), to: model) }
    release.signal()
    await settle { model.checkingDrafts.isEmpty }
    apply(prompted(unknown), to: model)

    #expect(model.keptDrafts.map(\.text) == (answer.clears ? [] : ["Edited."]))
    #expect(model.replyField(session: "a", ref: "summary:1", number: 1).text == (answer.clears ? "" : "Edited."))
  }

  @Test(arguments: [DraftPost.unknown(replyTarget, error: "HTTP 502"), .posting(replyTarget)])
  func anUnknownPostKeepsItsWarningAfterTheItemGoes(_ post: DraftPost) {
    let (model, _) = editedModel()
    apply(withDrafts("a", [post]), to: model)

    apply(prompted(withDrafts("a", [])), to: model)

    #expect(model.keptDrafts.map(\.text) == ["Edited."])
    #expect(model.keptDrafts.map(\.mayBePosted) == [true])
  }

  /// sbd lists a draft as failed or ready only once it knows that GitHub has no reply.
  @Test(arguments: [
    [DraftPost.failed(replyTarget, error: "HTTP 422")],
    [.unknown(replyTarget, error: "HTTP 502"), .failed(replyTarget, error: "HTTP 422")],
    [.posting(replyTarget), .ready(replyTarget)],
  ])
  func aPostThatSbdKnowsFailedLeavesNoWarning(_ posts: [DraftPost]) {
    let (model, _) = editedModel()
    for post in posts { apply(withDrafts("a", [post]), to: model) }

    apply(prompted(withDrafts("a", [])), to: model)

    #expect(model.keptDrafts.map(\.text) == ["Edited."])
    #expect(model.keptDrafts.map(\.mayBePosted) == [false])
  }
}

extension BoardModelDraftPostTests {
  /// The first refresh after a relaunch can list the session without its item.
  @MainActor
  @Suite final class KeptAcrossARelaunch {
    let folder = "\(NSTemporaryDirectory())kept-replies-\(UUID().uuidString)"
    let key = MessageDrafts.replyKey(session: "a", ref: "summary:1", number: 1)
    let item = withDrafts("a", [.ready(replyTarget)])
    /// A model that goes away drops the save that it scheduled, so each one stays for the whole test.
    var models: [BoardModel] = []

    deinit { try? FileManager.default.removeItem(atPath: folder) }

    /// A model on the drafts folder that has applied `s`, as the app after a launch.
    func launched(_ s: SessionSummary) -> BoardModel {
      _ = NSApplication.shared
      let model = BoardModel(client: offlineClient(), draftsFolder: folder)
      models.append(model)
      model.apply(.success([s]), followups: nil)
      return model
    }

    func start(_ model: BoardModel) -> MessageField.Draft {
      model.replyDraft(
        session: "a", ref: "summary:1", number: 1, initial: "Draft 1", label: "Reply to ann", url: replyTarget.url)
    }

    /// Waits until drafts.json holds `text`, or no longer holds it when `holds` is false.
    func requireSaved(_ text: String, holds: Bool = true) async throws {
      let saved = { try? String(contentsOfFile: "\(self.folder)/drafts.json", encoding: .utf8) }
      await settle { saved()?.contains(text) == holds }
      try #require(saved()?.contains(text) == holds)
    }

    /// Writes drafts.json as an app that saved no source of a reply did, with the session's message draft beside it.
    func saveOldFile(_ text: String) throws {
      try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
      let json = #"{"\#(key)":{"text":"\#(text)","images":[]},"a":{"text":"message","images":[]}}"#
      try json.write(toFile: "\(folder)/drafts.json", atomically: true, encoding: .utf8)
    }

    @Test func anEditedReplyKeepsItsLabelAndLink() async throws {
      start(launched(item)).text = "Edited."
      try await requireSaved("Edited.")

      let relaunched = launched(prompted(item))

      #expect(relaunched.keptDrafts.map(\.key) == [key])
      #expect(relaunched.keptDrafts.map(\.text) == ["Edited."])
      #expect(relaunched.keptDrafts.map(\.label) == ["Reply to ann"])
      #expect(relaunched.keptDrafts.map(\.url) == [replyTarget.url])
    }

    @Test func anUntouchedReplyGoes() async throws {
      _ = start(launched(item))
      try await requireSaved("Draft 1")

      let relaunched = launched(prompted(item))

      #expect(relaunched.keptDrafts.isEmpty)
      #expect(relaunched.replyField(session: "a", ref: "summary:1", number: 1).text.isEmpty)
    }

    @Test(arguments: [DraftPost.unknown(replyTarget, error: "HTTP 502"), .posting(replyTarget)])
    func anUnknownPostKeepsItsWarning(_ post: DraftPost) async throws {
      let model = launched(item)
      start(model).text = "Edited."
      // No await comes before this refresh, so one save holds both the text and the warning.
      model.apply(.success([withDrafts("a", [post])]), followups: nil)
      try await requireSaved("Edited.")

      let relaunched = launched(prompted(item))

      #expect(relaunched.keptDrafts.map(\.text) == ["Edited."])
      #expect(relaunched.keptDrafts.map(\.mayBePosted) == [true])
    }

    /// The text stays the same, so only the change of the warning can start the save.
    @Test func aWarningThatComesAfterTheLastEditIsSaved() async throws {
      let model = launched(item)
      start(model).text = "Edited."
      try await requireSaved("Edited.")
      let before = try String(contentsOfFile: "\(folder)/drafts.json", encoding: .utf8)

      model.apply(.success([withDrafts("a", [.unknown(replyTarget, error: "HTTP 502")])]), followups: nil)
      await settle { (try? String(contentsOfFile: "\(self.folder)/drafts.json", encoding: .utf8)) != before }
      let relaunched = launched(prompted(item))

      #expect(relaunched.keptDrafts.map(\.mayBePosted) == [true])
    }

    @Test func aDiscardedReplyStaysGone() async throws {
      let model = launched(item)
      start(model).text = "Edited."
      model.apply(.success([prompted(item)]), followups: nil)
      try await requireSaved("Edited.")

      model.discardKeptDraft(try #require(model.keptDrafts.first { $0.key == key }))
      try await requireSaved("Edited.", holds: false)
      let relaunched = launched(prompted(item))

      #expect(relaunched.keptDrafts.isEmpty)
    }

    /// The app can't show that the user left this text as it was, so it keeps it.
    @Test func anOldFilesReplyWithoutAnItemStays() throws {
      try saveOldFile("Draft 1")

      let model = launched(prompted(item))

      #expect(model.keptDrafts.map(\.key) == [key])
      #expect(model.keptDrafts.map(\.session) == ["a"])
      #expect(model.keptDrafts.map(\.text) == ["Draft 1"])
      #expect(model.messageDraft(for: item).text == "message")
    }

    @Test(arguments: [("Draft 1", false), ("Edited.", true)])
    func anOldFilesReplyLearnsItsOriginalFromItsItem(_ text: String, _ kept: Bool) throws {
      try saveOldFile(text)
      let model = launched(item)
      let field = model.replyField(session: "a", ref: "summary:1", number: 1).text

      model.apply(.success([prompted(item)]), followups: nil)

      #expect(field == text)
      #expect(model.keptDrafts.map(\.text) == (kept ? [text] : []))
    }

    /// The text stays the same, so only the change of the source can start the save.
    @Test func theOriginalThatAnOldFilesReplyLearnsIsSaved() async throws {
      try saveOldFile("Draft 1")
      _ = launched(item)
      try await requireSaved("Reply to ann")

      let relaunched = launched(prompted(item))

      #expect(relaunched.keptDrafts.isEmpty)
    }
  }
}
