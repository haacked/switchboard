import AppKit
import Combine
import SwitchboardCore

/// Text that the user typed and sbd hasn't accepted, in a field that the app no longer shows.
struct KeptDraft: Equatable, Identifiable {
  enum Kind: Equatable {
    /// An edited draft reply that no shown item offers for posting.
    case reply
    /// The Other answer to a decision.
    case answer
    /// A question to the session about a decision.
    case question
    /// The message for Claude on a permission card.
    case cardMessage
    /// The typed answer to a question on a question card.
    case cardAnswer
    /// The answer to the Operator's question on a session.
    case operatorAnswer
    /// The text of a Reply option.
    case optionReply
    /// The Slack link of a Pause option.
    case pauseLink
    /// What the message field of a session that is gone held.
    case message
  }

  let key: String
  let kind: Kind
  let session: String
  let text: String
  var label: String?
  /// What the text is about: a decision's question, a question card's question, a permission card's tool call, or the
  /// title of an option's item.
  var question: String?
  var url: String?
  var mayBePosted = false
  /// True while the session's item lists a post of the reply as running.
  var posting = false
  /// Whether the session is no longer listed, so that no view of its own can show the draft.
  var sessionGone = false
  var images: [MessageField.Draft.Image] = []

  var id: String { key }
}

/// The message field's drafts, one per target, kept while the app runs and saved to `folder` so that they
/// survive a relaunch. `folder` holds `drafts.json` and one file per image, named by the image's id. A store
/// without a folder keeps its drafts in memory only.
@MainActor
final class MessageDrafts {
  private struct Saved: Codable {
    struct Image: Codable {
      var id: UUID
      var name: String
    }

    var text: String
    var images: [Image]
    /// Nil in a file that an older app saved.
    var source: MessageField.DraftSource?

    /// `reply` is the key in the files that users already have.
    private enum CodingKeys: String, CodingKey {
      case text, images
      case source = "reply"
    }
  }

  let folder: String?
  private var drafts: [String: MessageField.Draft] = [:]
  private var changes: [String: AnyCancellable] = [:]
  private var pendingSave: DispatchWorkItem?
  /// True while a draft may be under a group's key. `load` finds such a key in a file that an older app saved.
  private var hasGroupDrafts = false
  /// Writes run here in order, because an image file can be 20 MB.
  private let io = DispatchQueue(label: "switchboard.drafts")
  private let saveDelay: TimeInterval

  /// `saveDelay` is how long after the last change a save waits.
  init(folder: String?, saveDelay: TimeInterval = 0.5) {
    self.folder = folder
    self.saveDelay = saveDelay
    load()
    NotificationCenter.default.addObserver(
      forName: NSApplication.willTerminateNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.saveNow() }
    }
  }

  /// Each session keeps its own draft, so each conversation of a group chat has its own.
  static func key(for session: SessionSummary) -> String { session.id }

  /// The prefix of the key under which an app from before several conversations per group kept a group chat's
  /// draft, with the group's id after it.
  private static let groupKeyPrefix = "group:"

  /// The key of the unsent Other answer to one decision of a session's list. The list's ref is part of the key,
  /// so a later list's decision with the same number starts empty.
  static func otherAnswerKey(session: String, ref: String, decision: Int) -> String {
    "\(decisionKeyPrefix)\(session)/\(ref)/\(decision)/other"
  }

  /// The key of the unsent question in one decision's thread, keyed like `otherAnswerKey`.
  static func askKey(session: String, ref: String, decision: Int) -> String {
    "\(decisionKeyPrefix)\(session)/\(ref)/\(decision)/ask"
  }

  private static let decisionKeyPrefix = "decision:"

  /// The draft keys of every decision that the sessions show.
  static func decisionKeys(_ sessions: [SessionSummary]) -> Set<String> {
    Set(
      sessions.flatMap { s in
        s.shownDecisions.map { list in
          list.decisions.flatMap { d in
            [
              otherAnswerKey(session: s.id, ref: list.ref, decision: d.number),
              askKey(session: s.id, ref: list.ref, decision: d.number),
            ]
          }
        } ?? []
      })
  }

  /// The key of the unsent message for Claude on a card. The card's id is part of the key, so a later card starts
  /// empty.
  static func cardMessageKey(_ card: Card) -> String { "\(cardKeyPrefix)\(card.session)/\(card.id)/message" }

  /// The key of the unsent typed answer to the card's question at `index`.
  static func cardAnswerKey(_ card: Card, question index: Int) -> String {
    "\(cardKeyPrefix)\(card.session)/\(card.id)/answer/\(index)"
  }

  private static let cardKeyPrefix = "card:"

  /// The keys of every text field on the sessions' open cards.
  static func cardKeys(_ sessions: [SessionSummary]) -> Set<String> {
    Set(
      sessions.flatMap(\.cards).flatMap { card in
        [cardMessageKey(card)] + card.questions.indices.map { cardAnswerKey(card, question: $0) }
      })
  }

  /// The key of the unsent answer to the Operator's question on a session. It is apart from the session's own draft,
  /// so text typed for the Operator never sends to the session's claude, and the reverse. The question's ref is part
  /// of the key, so a later question starts empty.
  static func operatorAnswerKey(session: String, ref: String) -> String {
    "\(operatorAnswerKeyPrefix)\(session)/\(ref)"
  }

  private static let operatorAnswerKeyPrefix = "operator-answer:"

  /// The Operator answer keys of every session whose item is an Operator question.
  static func operatorAnswerKeys(_ sessions: [SessionSummary]) -> Set<String> {
    Set(
      sessions.compactMap { s in
        guard let ref = s.triage?.ref, MessageField.Draft.answersOperator(ref: ref) else { return nil }
        return operatorAnswerKey(session: s.id, ref: ref)
      })
  }

  /// The key of the unsent text of the item's option at `index`. A refresh can change an item's options and keep its
  /// ref. The action and the label are part of the key, so another option at `index` starts empty. A ref and a label
  /// can hold a "/". The key holds each without one, so two options have the same key only when every part is equal.
  static func optionKey(session: String, item: TriageItem, index: Int) -> String {
    let option = item.options[index]
    func part(_ text: String) -> String {
      text.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "/", with: "%2F")
    }
    return "\(optionKeyPrefix)\(session)/\(part(item.ref))/\(index)/\(part(option.label))/\(option.action.rawValue)"
  }

  private static let optionKeyPrefix = "option:"

  /// The keys of every option of the sessions' items that shows a text field.
  static func optionKeys(_ sessions: [SessionSummary]) -> Set<String> {
    Set(
      sessions.flatMap { s in
        guard let item = s.triage else { return [String]() }
        return DecisionCard.actionOptionIndices(item).filter { item.options[$0].takesText }
          .map { optionKey(session: s.id, item: item, index: $0) }
      })
  }

  /// The key of the user's edit of a draft reply. A new card is a new ref, so its draft of the same number starts
  /// from the session's text. `keptDrafts` still finds the edit of the earlier card by its key.
  static func replyKey(session: String, ref: String, number: Int) -> String {
    "\(replyKeyPrefix)\(session)/\(ref)/\(number)"
  }

  private static let replyKeyPrefix = "reply:"

  /// The kind and the session of a key whose draft `keptDrafts` can return, or nil for a group's key. A session id
  /// holds no "/".
  private static func keptTarget(_ key: String) -> (kind: KeptDraft.Kind, session: String)? {
    let kind: KeptDraft.Kind
    let prefix: String
    if key.hasPrefix(replyKeyPrefix) {
      (kind, prefix) = (.reply, replyKeyPrefix)
    } else if key.hasPrefix(decisionKeyPrefix) {
      (kind, prefix) = (key.hasSuffix("/ask") ? .question : .answer, decisionKeyPrefix)
    } else if key.hasPrefix(cardKeyPrefix) {
      (kind, prefix) = (key.hasSuffix("/message") ? .cardMessage : .cardAnswer, cardKeyPrefix)
    } else if key.hasPrefix(operatorAnswerKeyPrefix) {
      (kind, prefix) = (.operatorAnswer, operatorAnswerKeyPrefix)
    } else if key.hasPrefix(optionKeyPrefix) {
      (kind, prefix) = (
        key.hasSuffix("/\(TriageAction.pause.rawValue)") ? .pauseLink : .optionReply, optionKeyPrefix
      )
    } else if key.hasPrefix(groupKeyPrefix) {
      return nil
    } else {
      (kind, prefix) = (.message, "")
    }
    return (kind, String(key.dropFirst(prefix.count).prefix { $0 != "/" }))
  }

  /// The label of a decision draft that has no source. The number is the part of the key before its last one.
  private static func decisionLabel(_ key: String) -> String? {
    key.split(separator: "/").dropLast().last.map { "Decision \($0)" }
  }

  /// The drafts that the sessions' items list, with their reply keys.
  private static func listedDrafts(_ sessions: [SessionSummary]) -> [(key: String, item: TriageItem, draft: InboxDraft)]
  {
    sessions.flatMap { s in
      guard let item = s.triage else { return [(key: String, item: TriageItem, draft: InboxDraft)]() }
      return item.drafts.map { (replyKey(session: s.id, ref: item.draftRef, number: $0.number), item, $0) }
    }
  }

  /// The reply keys of every draft that shows an editable reply. A posted draft has nothing left to post.
  static func replyKeys(_ sessions: [SessionSummary]) -> Set<String> {
    Set(
      listedDrafts(sessions).filter { listed in
        switch listed.draft.post {
        case .copyOnly, .posted: false
        default: DraftsSection.usesReplyView(listed.draft, in: listed.item)
        }
      }.map(\.key))
  }

  /// The draft of a reply, with `source` merged into what it knows. An empty field starts with the original. The
  /// source is set first, so a save never holds that text without its original.
  func startReply(for key: String, from source: MessageField.DraftSource) -> MessageField.Draft {
    let draft = draft(for: key, noting: source)
    if draft.text.isEmpty, let original = source.original { draft.text = original }
    return draft
  }

  /// The draft with `key` of a field on `decision`. A nil `decision` leaves what the draft knows about it.
  func decisionDraft(for key: String, about decision: PendingDecision?) -> MessageField.Draft {
    guard let decision else { return draft(for: key) }
    return draft(
      for: key,
      noting: MessageField.DraftSource(
        label: "Decision \(decision.number): \(decision.header)", question: decision.question))
  }

  /// The draft of the answer to `question`, the Operator's question on the session.
  func operatorAnswerDraft(session: String, to question: TriageItem) -> MessageField.Draft {
    draft(
      for: Self.operatorAnswerKey(session: session, ref: question.ref),
      noting: MessageField.DraftSource(question: question.title))
  }

  /// The draft of the text field of the item's option at `index`. The option's label and the item's title name the text
  /// once the item is gone.
  func optionDraft(session: String, item: TriageItem, index: Int) -> MessageField.Draft {
    draft(
      for: Self.optionKey(session: session, item: item, index: index),
      noting: MessageField.DraftSource(label: item.options[index].label, question: item.title))
  }

  /// The fields of `card`, backed by this store's drafts. The card names what each text is about once it closes.
  func cardDraft(for card: Card) -> CardView.Draft {
    CardView.Draft(
      message: draft(
        for: Self.cardMessageKey(card),
        noting: MessageField.DraftSource(label: "Claude wanted to use \(card.tool)", question: Self.asked(card))),
      typed: card.questions.enumerated().map { i, question in
        draft(
          for: Self.cardAnswerKey(card, question: i),
          noting: MessageField.DraftSource(label: question.header, question: question.question))
      })
  }

  /// What a permission card asked, on one line: the start of its command, or its summary and the start of its plan or
  /// input. The summary alone can name only the tool, as ExitPlanMode's does. The input alone can miss the file,
  /// because a Write's `content` comes before its `file_path`.
  private static func asked(_ card: Card) -> String {
    let shown = oneLine(card.markdown ?? card.details, max: 200)
    if shown.isEmpty { return card.summary }
    return card.input["command"]?.string == nil ? "\(card.summary): \(shown)" : shown
  }

  /// The draft with `key`, with `source` merged into what it knows.
  private func draft(for key: String, noting source: MessageField.DraftSource) -> MessageField.Draft {
    let draft = draft(for: key)
    note(source, on: draft)
    return draft
  }

  /// Records what the sessions' items say about each draft reply that the store already holds, while the items
  /// still list it. `posting` holds the keys of the app's own posts that sbd hasn't answered.
  func noteReplies(_ sessions: [SessionSummary], posting: Set<String>) {
    for (key, item, draft) in Self.listedDrafts(sessions) where DraftsSection.usesReplyView(draft, in: item) {
      guard let held = drafts[key] else { continue }
      let mayBePosted =
        switch draft.post {
        case .posting, .unknown: true
        default: posting.contains(key)
        }
      note(
        MessageField.DraftSource(
          original: draft.text, label: draft.label, url: Self.link(of: draft), mayBePosted: mayBePosted), on: held)
    }
  }

  /// The GitHub comment that a draft answers. A comment that sbd hasn't read has only `replyTo`, which the agent
  /// wrote, so that counts only when it names a GitHub comment.
  static func link(of draft: InboxDraft) -> String? {
    draft.post.target?.url ?? draft.replyTo.flatMap { (try? ReplyTarget.parse($0)) == nil ? nil : $0 }
  }

  /// Records that a post of the reply is on its way. The item can go before a refresh lists the draft as posting.
  func notePosting(_ key: String) {
    guard let draft = drafts[key] else { return }
    note(MessageField.DraftSource(mayBePosted: true), on: draft)
  }

  /// Merges `new` into the draft's source. The first `original` stays. Any other value in `new` replaces the stored
  /// one, and a nil leaves it.
  private func note(_ new: MessageField.DraftSource, on draft: MessageField.Draft) {
    var source = new
    source.original = draft.source?.original ?? new.original
    source.label = new.label ?? draft.source?.label
    source.question = new.question ?? draft.source?.question
    source.url = new.url ?? draft.source?.url
    source.mayBePosted = new.mayBePosted ?? draft.source?.mayBePosted
    guard source != draft.source else { return }
    draft.source = source
    // An empty draft is not saved. The first text or image schedules its own save.
    if !draft.isEmpty { scheduleSave() }
  }

  /// The edited replies that no shown item of `sessions` offers for posting, the text typed on decisions that no step
  /// view shows, the text typed on cards that closed, the answers to Operator questions that closed, and the text of
  /// options that no item shows, in a fixed order. The session's next prompt, a newer card, or a prompt card can take
  /// the item away. A failed removal or a due pause can hide it. So this looks at the draft and never at the cause. It
  /// leaves out a reply that the item lists as posted with the same text. For a session that is not listed, it also
  /// returns what the message field holds.
  func keptDrafts(_ sessions: [SessionSummary]) -> [KeptDraft] {
    let listed = Set(sessions.map(\.id))
    let showingItem = sessions.filter { $0.shownItem != nil }
    let shown = Self.replyKeys(showingItem).union(Self.optionKeys(showingItem))
      .union(Self.decisionKeys(sessions.filter { $0.stepList != nil }))
      .union(Self.cardKeys(sessions)).union(Self.operatorAnswerKeys(sessions))
      .union(sessions.map(Self.key))
    let posted = Self.postedTexts(sessions)
    let posting = Self.postingKeys(sessions)
    return drafts.compactMap { key, draft in
      guard let (kind, session) = Self.keptTarget(key), !shown.contains(key), draft.isEdited,
        posted[key] != TriageDrafts.trimBlankLines(draft.text)
      else { return nil }
      return KeptDraft(
        key: key, kind: kind, session: session, text: draft.text,
        label: draft.source?.label ?? (kind == .answer || kind == .question ? Self.decisionLabel(key) : nil),
        question: draft.source?.question, url: draft.source?.url,
        mayBePosted: draft.source?.mayBePosted == true, posting: posting.contains(key),
        sessionGone: !listed.contains(session), images: draft.images)
    }.sorted { $0.key.compare($1.key, options: .numeric) == .orderedAscending }
  }

  /// The text that GitHub got for each posted draft that an item lists, without its outer blank lines, by reply key.
  private static func postedTexts(_ sessions: [SessionSummary]) -> [String: String] {
    var texts: [String: String] = [:]
    for (key, _, draft) in listedDrafts(sessions) {
      if case .posted(_, _, let text) = draft.post { texts[key] = TriageDrafts.trimBlankLines(text) }
    }
    return texts
  }

  /// The reply key of each draft that an item lists with a running post. The app's own `postingDrafts` lacks a post
  /// that `sb draft post` or an earlier run of the app started.
  private static func postingKeys(_ sessions: [SessionSummary]) -> Set<String> {
    Set(
      listedDrafts(sessions).filter {
        if case .posting = $0.draft.post { true } else { false }
      }.map(\.key))
  }

  func draft(for key: String) -> MessageField.Draft {
    if let draft = drafts[key] { return draft }
    let draft = MessageField.Draft()
    add(draft, for: key)
    return draft
  }

  /// Moves each draft kept under a group's key to the session that `chat` returns for the group, which is the
  /// group's most recent conversation. A session that already holds a draft gets the group's text after its own,
  /// and the group's images after its own. The group's key then goes away. It does nothing once no group's key
  /// remains.
  func moveGroupDrafts(to chat: (String) -> String?) {
    guard hasGroupDrafts else { return }
    var moved = false
    for (key, legacy) in drafts where key.hasPrefix(Self.groupKeyPrefix) {
      guard let id = chat(String(key.dropFirst(Self.groupKeyPrefix.count))) else { continue }
      forget(key)
      if let target = drafts[id], !target.isEmpty {
        target.text = [target.text, legacy.text].filter { !$0.isEmpty }.joined(separator: "\n\n")
        target.images += legacy.images
      } else {
        add(legacy, for: id)
      }
      moved = true
    }
    hasGroupDrafts = drafts.keys.contains { $0.hasPrefix(Self.groupKeyPrefix) }
    if moved { scheduleSave() }
  }

  /// Drops the drafts of targets that no longer exist.
  func prune(keeping keys: Set<String>) {
    let gone = drafts.keys.filter { !keys.contains($0) }
    guard !gone.isEmpty else { return }
    for key in gone { forget(key) }
    scheduleSave()
  }

  /// Removes the draft that `kept` shows, unless the user changed it since. Returns whether it did.
  func discard(_ kept: KeptDraft) -> Bool {
    guard let draft = drafts[kept.key], draft.text == kept.text, draft.images == kept.images else { return false }
    forget(kept.key)
    scheduleSave()
    return true
  }

  private func forget(_ key: String) {
    drafts[key] = nil
    changes[key] = nil
  }

  /// Saves the drafts and returns once the files are written.
  func saveNow() {
    save()
    io.sync {}
  }

  /// Writes the drafts that hold something, and deletes the image files that none of them names.
  private func save() {
    pendingSave?.cancel()
    pendingSave = nil
    guard let folder else { return }
    let kept = drafts.filter { !$0.value.isEmpty }
    let saved = kept.mapValues { draft in
      Saved(text: draft.text, images: draft.images.map { Saved.Image(id: $0.id, name: $0.name) }, source: draft.source)
    }
    let images = Dictionary(
      kept.values.flatMap(\.images).map { ($0.id.uuidString, $0.data) }, uniquingKeysWith: { first, _ in first })
    io.async { Self.write(saved, images: images, to: folder) }
  }

  private nonisolated static func write(_ saved: [String: Saved], images: [String: Data], to folder: String) {
    let files = FileManager.default
    func url(_ name: String) -> URL { Self.url(name, in: folder) }
    do {
      // The drafts hold text that the user has not sent, so only the user can read them.
      try files.createDirectory(
        atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      for (name, data) in images where !files.fileExists(atPath: url(name).path) {
        try data.write(to: url(name), options: .atomic)
      }
      try JSONCoding.encoder.encode(saved).write(to: url(index), options: .atomic)
      for name in try files.contentsOfDirectory(atPath: folder) where name != index && images[name] == nil {
        try? files.removeItem(at: url(name))
      }
    } catch {
      NSLog("Switchboard could not save the message drafts in \(folder): \(error)")
    }
  }

  private nonisolated static let index = "drafts.json"

  private nonisolated static func url(_ name: String, in folder: String) -> URL {
    URL(fileURLWithPath: "\(folder)/\(name)")
  }

  /// Only a change to the text or the images schedules a save. The Esc hint and the error are not saved.
  private func add(_ draft: MessageField.Draft, for key: String) {
    drafts[key] = draft
    changes[key] = draft.$text.dropFirst().map { _ in }.merge(with: draft.$images.dropFirst().map { _ in })
      .sink { [weak self] in self?.scheduleSave() }
  }

  private func scheduleSave() {
    guard folder != nil else { return }
    pendingSave?.cancel()
    let save = DispatchWorkItem { [weak self] in self?.save() }
    pendingSave = save
    DispatchQueue.main.asyncAfter(deadline: .now() + saveDelay, execute: save)
  }

  private func load() {
    guard let folder, let data = FileManager.default.contents(atPath: Self.url(Self.index, in: folder).path),
      let saved = try? JSONCoding.decoder.decode([String: Saved].self, from: data)
    else { return }
    for (key, entry) in saved {
      let draft = MessageField.Draft()
      draft.text = entry.text
      draft.source = entry.source
      for image in entry.images {
        guard let bytes = FileManager.default.contents(atPath: Self.url(image.id.uuidString, in: folder).path)
        else { continue }
        draft.append(id: image.id, name: image.name, data: bytes)
      }
      add(draft, for: key)
    }
    hasGroupDrafts = saved.keys.contains { $0.hasPrefix(Self.groupKeyPrefix) }
  }
}
