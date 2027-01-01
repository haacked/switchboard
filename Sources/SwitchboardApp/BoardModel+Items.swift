import AppKit
import SwitchboardCore

/// An item among every source's items. Two sources can have items with one id.
struct WorkItemKey: Hashable {
  var source: String
  var id: String
}

/// One heading of a source's list and its items. A nil title draws no heading.
struct WorkItemSection: Identifiable, Equatable {
  var title: String?
  var items: [WorkItem]

  var id: String? { title }
}

struct WorkItemState {
  /// The last detail that sbd answered. A failed read keeps it.
  var detail: WorkItemDetail?
  /// Why the last read of the detail failed.
  var detailError: String?
  /// Counts the reads of the detail, so the model drops the answer to an older one.
  var reads = 0
  /// The row that the read on its way to sbd is for.
  var reading: WorkItem?
  /// Whether the detail can be old although it fits the row: sbd read the source or the user refreshed it after the
  /// last read began, or that read failed.
  var isStale = false
  /// Whether a Start is on its way to sbd.
  var starting = false
  /// sbd's refusal of the last Start.
  var startError: String?
  /// The preset that the last Start sent, which a retry after a refusal sends again. nil when it sent none.
  var startPreset: IssuePreset?
  /// Where the last Start went, or nil before the first one. A takeover goes there again. A refused Start on this Mac
  /// forgets its folder, because sbd may have refused the folder itself.
  var startTarget: StartTarget?
  /// The holder that the last Start took the item over from. nil when it named none.
  var startTakeover: WorkItemHolder?
  /// Who holds the item, as a Start answered. A newer read of the detail replaces it.
  var heldBy: WorkItemHolder?
  /// The project that the user picked for Start. nil inside picks no project.
  var groupPick: String??
  /// The id of the action that is on its way to sbd.
  var runningAction: String?
  /// sbd's refusal of the last action.
  var actionError: String?
  /// Whether an action that needs the item's state failed after the last successful read of the detail. The action can
  /// have run, so the detail doesn't say what the state allows now.
  var isUnsure = false
  /// What each action with a result started, by the action's id. It stays until the app quits or `forgetItems(of:)`
  /// drops it.
  var actionResults: [String: WorkItemActionResult] = [:]
}

struct WorkItemsState {
  struct Page: Hashable {
    var source: String
    var view: String
  }

  /// The page that a poll reads, with `forgotten` of its source when the poll began.
  struct ShownItems {
    var source: String
    var view: String
    var forgotten: Int?
  }

  struct Refusal: Equatable {
    var text: String
    /// When the app asked for the refresh, in ms.
    var askedAt: Int64
  }

  /// The app's own requests about a source's browser sign-in.
  struct SignInRequest {
    struct Problem {
      let text: String
      /// Whether the sign-in went on: only the browser didn't open, or sbd refused the cancel.
      let isWaiting: Bool
      /// In ms.
      let answeredAt = nowMs()

      /// The text can quote what a server chose, so this cleans it as sbd cleans the errors in its list.
      init(_ text: String, isWaiting: Bool) {
        self.text = WorkItems.cleanedError(text)
        self.isWaiting = isWaiting
      }
    }

    /// Differs for each request, so the model drops the answer to a sign-in that a newer one or a cancel ended.
    let id = UUID()
    /// Whether the last sign-in is on its way to sbd, which answers once it opened the browser.
    var isSending: Bool
    /// Whether the user's last request was a cancel, and no newer sign-in has begun outside the app.
    var isCancel = false
    /// In ms.
    let askedAt = nowMs()
    var problem: Problem?
    /// What sbd asks the user about, as sbd gave it.
    var question: ApprovedSignIn?
    /// When the last question came, in ms. sbd ended the source's sign-in before it asked. A cancel of the question
    /// keeps this time.
    var askedAboutHostsAt: Int64?
  }

  /// The sources as sbd last listed them, each with a title and a symbol that the app can draw.
  var sources: [SourceDescriptor] = []
  /// How often the app forgot the `items` of each source. An answer that was on its way before the last time is about
  /// another sign-in, so it changes nothing.
  var forgotten: [String: Int] = [:]
  /// When sbd said yes to the app's own sign-out of each source, in ms. A descriptor that a poll asked for before that
  /// is about the sign-in that ended. The times don't order two events of one millisecond, so one from that
  /// millisecond counts as from before.
  var signedOutAt: [String: Int64] = [:]
  var lists: [Page: WorkItemList] = [:]
  /// Why the last poll of each list failed.
  var readErrors: [Page: String] = [:]
  /// When sbd last read each source, as its last answer said, in ms.
  var polledAt: [String: Int64] = [:]
  /// How many refreshes of each source are on their way.
  var refreshes: [String: Int] = [:]
  /// Why the last refresh of each source failed, by source.
  var refusals: [String: Refusal] = [:]
  /// By source.
  var signIns: [String: SignInRequest] = [:]
  /// The view that the user picked for each source.
  var viewPicks: [String: String] = [:]
  var queries: [String: String] = [:]
  /// The item that the user last moved to in each source's list, by id.
  var focus: [String: String] = [:]
  /// The item of each source's last start that needs a state, or last action that needs one or has a result. The detail
  /// pane shows it while it has the focus, also when the list drops it, because each of these can end what lists the
  /// item.
  var kept: [String: WorkItem] = [:]
  var items: [WorkItemKey: WorkItemState] = [:]
}

enum WorkItemsContent: Equatable {
  case loading
  case needsSignIn, needsSettings, needsApproval
  /// The source has no items to show, because no read ever worked.
  case failed(String)
  case empty
  /// The view has items, and the search matches none of them.
  case noMatch
  case sections([WorkItemSection])

  /// `list` is nil until sbd's first answer. `refusal` is why the app's last request for the list failed.
  static func of(_ state: SourceDescriptor.State, list: WorkItemList?, refusal: String?, query: String) -> Self {
    switch state {
    case .needsSignIn: return .needsSignIn
    case .needsSettings: return .needsSettings
    case .needsApproval: return .needsApproval
    case .failed, .ready: break
    }
    guard let list, list.polledAt != nil || !list.items.isEmpty else {
      return failure(state, list: list, refusal: refusal).map(Self.failed) ?? .loading
    }
    if list.items.isEmpty { return .empty }
    let sections = WorkItemSection.sections(list.items.filter { $0.matches(query) })
    return sections.isEmpty ? .noMatch : .sections(sections)
  }

  /// Why the last read failed, or nil when it worked. A source that sbd never read says why first, because the app's
  /// list and its requests are then about views that this sbd doesn't have. A failed request comes before the list's
  /// own error, because the list can come from sbd's cache.
  static func failure(_ state: SourceDescriptor.State, list: WorkItemList?, refusal: String?) -> String? {
    if case .failed(let message) = state { return message }
    return refusal ?? list?.error
  }

  /// Whether the user can sign in from the notice of this content. sbd refuses a sign-in to a source that needs an
  /// approval first.
  var offersSignIn: Bool {
    switch self {
    case .needsSignIn, .failed: true
    case .loading, .needsSettings, .needsApproval, .empty, .noMatch, .sections: false
    }
  }

  var sections: [WorkItemSection] {
    if case .sections(let sections) = self { return sections }
    return []
  }

  /// The items in the order that the list draws them.
  var items: [WorkItem] { sections.flatMap(\.items) }
}

extension WorkItemSection {
  /// The items by section, in the order of each section's first item. The items without a section come last, under
  /// "Other" when another section has a title. A second item with one id is left out, because the id names the row.
  static func sections(_ items: [WorkItem]) -> [WorkItemSection] {
    var seen: Set<String> = []
    var titles: [String?] = []
    var bySection: [String?: [WorkItem]] = [:]
    for item in items where seen.insert(item.id).inserted {
      let title = item.section.flatMap { $0.isEmpty ? nil : $0 }
      if bySection[title] == nil { titles.append(title) }
      bySection[title, default: []].append(item)
    }
    let named = titles.compactMap { $0 }
    var sections = named.map { WorkItemSection(title: $0, items: bySection[$0] ?? []) }
    if let rest = bySection[nil] {
      if named.isEmpty {
        sections.append(WorkItemSection(title: nil, items: rest))
      } else if let other = sections.firstIndex(where: { $0.title == "Other" }) {
        sections[other].items += rest
        sections.append(sections.remove(at: other))
      } else {
        sections.append(WorkItemSection(title: "Other", items: rest))
      }
    }
    return sections
  }
}

extension WorkItem {
  var key: WorkItemKey { WorkItemKey(source: source, id: id) }

  /// Whether each word of `query` occurs in the item's text, in any case and with or without accents.
  func matches(_ query: String) -> Bool {
    let words = query.split(whereSeparator: \.isWhitespace)
    guard !words.isEmpty else { return true }
    let text = ([id, title] + caption + badges.map(\.text) + [status, section, repo].compactMap { $0 })
      .joined(separator: "\n")
    return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
  }

  /// The item as its tracker has it. Only sbd's `session` differs between two reads of an unchanged item.
  fileprivate var asTracked: WorkItem {
    var item = self
    item.session = nil
    return item
  }
}

extension BoardModel {
  // MARK: The sources

  /// The tabs of the sources that the generic view shows. Issues has its own view, `MainView.issues`.
  var sourceTabs: [TabDescriptor] {
    work.sources.filter { $0.id != Issues.sourceId }
      .map { TabDescriptor(.source($0.id), title: $0.title, symbol: $0.symbol) }
  }

  func itemSource(_ id: String) -> SourceDescriptor? { work.sources.first { $0.id == id } }

  /// Publishes sbd's sources when they differ from the shown ones. When the shown source is gone, the main view moves
  /// to the Inbox. A source that sbd never read lists only its default views, so it keeps the views that the app last
  /// listed for it, and the tab keeps showing their items. `askedAt` is when the poll asked sbd, in ms.
  func apply(itemSources sources: [SourceDescriptor], askedAt: Int64 = nowMs()) {
    let drawable = sources.compactMap { source -> SourceDescriptor? in
      if let signedOutAt = work.signedOutAt[source.id], askedAt <= signedOutAt { return itemSource(source.id) }
      var source = source
      source.signIn = signIn(source.signIn, of: source.id, readAt: askedAt)
      // sbd keeps the count of its cached list until the next sign-in.
      if source.state == .needsSignIn { source.count = nil }
      if case .failed = source.state, let last = itemSource(source.id) { source.views = last.views }
      if source.title.isEmpty { source.title = source.id }
      let hasSymbol = NSImage(systemSymbolName: source.symbol, accessibilityDescription: nil) != nil
      if !hasSymbol { source.symbol = MainView.source(source.id).symbol }
      return source
    }
    forgetOldSignIns(drawable, askedAt: askedAt)
    forgetItemsWithoutASignIn(drawable)
    if work.sources != drawable { work.sources = drawable }
    leaveHiddenMainView()
  }

  // MARK: The sign-in

  /// How far the source's sign-in is: what sbd last said, with the app's own request over it. nil for a source without
  /// a sign-in in the browser.
  func signInProgress(of source: SourceDescriptor) -> SignInProgress? { signInProgress(source.signIn, of: source.id) }

  /// The same progress that the extension's tab shows. An extension that is off has no tab.
  func signInProgress(of info: ExtensionInfo) -> SignInProgress? {
    itemSource(info.id).map(signInProgress(of:)) ?? signInProgress(info.signIn, of: info.id)
  }

  private func signInProgress(_ known: SignInProgress?, of id: String) -> SignInProgress? {
    guard var progress = known, let request = work.signIns[id] else { return known }
    if request.isSending { progress = .init(signedIn: progress.signedIn, waiting: true) }
    if let problem = request.problem, problem.isWaiting == progress.waiting { progress.error = problem.text }
    return progress
  }

  /// What the user has to answer before the source's sign-in goes on, or nil.
  func signInQuestion(of source: String) -> SignInQuestion? {
    work.signIns[source].flatMap { request in request.question.map { .init(id: request.id, asked: $0) } }
  }

  /// The question that the source's tab shows with this content, or nil. A tab whose source needs something else first
  /// shows none.
  func signInQuestion(of source: String, in content: WorkItemsContent) -> SignInQuestion? {
    content.offersSignIn ? signInQuestion(of: source) : nil
  }

  /// Whether the source's tab is in view and tells VoiceOver how the sign-in goes on, so Settings stays silent.
  /// `question` is the one that Settings shows.
  func tabAnnouncesSignIn(of id: String, question: SignInQuestion?) -> Bool {
    guard visibleView == .source(id) else { return false }
    guard question != nil else { return true }
    return itemSource(id).flatMap { signInQuestion(of: id, in: itemsContent(of: $0)) } != nil
  }

  /// Drops the question without an answer. sbd hears nothing, because no sign-in waits there.
  func dropSignInQuestion(of source: String) { work.signIns[source]?.question = nil }

  /// Opens the source's sign-in page, or gets the question about its hosts. `answer` is the user's yes, which is the
  /// value that a question showed. sbd ends an earlier sign-in that still waits. The polls show how this one ends.
  func signIn(to source: String, answer: ApprovedSignIn? = nil) {
    let request = WorkItemsState.SignInRequest(isSending: true)
    var args: [String: JSON] = ["id": .string(source)]
    if let answer { args["answer"] = try? JSON(encoding: answer) }
    work.signIns[source] = request
    perform(
      "extension-signin", args, on: itemWork,
      then: { reply in
        guard self.work.signIns[source]?.id == request.id else { return }
        self.work.signIns[source]?.isSending = false
        if reply["question"] != nil { return self.ask(reply, about: source) }
        self.changeSignIn(of: source) {
          $0.waiting = true
          $0.error = nil
        }
        let start = try? JSONCoding.convert(reply, to: SignInStart.self)
        if let error = start?.openError {
          self.work.signIns[source]?.problem = .init("The browser didn't open: \(error)", isWaiting: true)
        }
      },
      failed: { error in
        guard self.work.signIns[source]?.id == request.id else { return }
        self.work.signIns[source]?.isSending = false
        self.work.signIns[source]?.problem = .init("\(error)", isWaiting: false)
      })
  }

  /// Keeps the reply's question for the user. sbd has ended any earlier sign-in that waited.
  private func ask(_ reply: JSON, about source: String) {
    work.signIns[source]?.askedAboutHostsAt = nowMs()
    changeSignIn(of: source) { $0.waiting = false }
    guard case .question(let asked)? = try? JSONCoding.convert(reply, to: SignInAnswer.self) else {
      work.signIns[source]?.problem = .init(
        "sbd asked about the sign-in in a way that this app can't read", isWaiting: false)
      return
    }
    work.signIns[source]?.question = asked
  }

  /// Changes the source's sign-in in the tab's list and in the Settings list, because each of them can be the one that
  /// the app shows.
  private func changeSignIn(of source: String, _ change: (inout SignInProgress) -> Void) {
    if let i = work.sources.firstIndex(where: { $0.id == source }), var signIn = work.sources[i].signIn {
      change(&signIn)
      work.sources[i].signIn = signIn
    }
    if let i = extensions.listed.firstIndex(where: { $0.id == source }), var signIn = extensions.listed[i].signIn {
      change(&signIn)
      extensions.listed[i].signIn = signIn
    }
  }

  /// `signIn` as a read of sbd that began at `askedAt` gave it. A read that isn't newer than the source's last question
  /// can still say that the sign-in waits, which sbd ended before it asked.
  func signIn(_ signIn: SignInProgress?, of source: String, readAt askedAt: Int64) -> SignInProgress? {
    guard let asked = work.signIns[source]?.askedAboutHostsAt, askedAt <= asked else { return signIn }
    var signIn = signIn
    signIn?.waiting = false
    return signIn
  }

  /// Ends the sign-in that waits for the browser. An earlier sign-in stays.
  func cancelSignIn(of source: String) {
    let request = WorkItemsState.SignInRequest(isSending: false, isCancel: true)
    work.signIns[source] = request
    perform(
      "extension-signin-cancel", ["id": .string(source)], on: itemWork,
      failed: { error in
        guard self.work.signIns[source]?.id == request.id else { return }
        self.work.signIns[source]?.isCancel = false
        self.work.signIns[source]?.problem = .init("\(error)", isWaiting: true)
      })
  }

  /// Forgets the request of each source that left the list or lost its sign-in in the browser, and each problem that
  /// sbd's newer answer replaces. The app then drops the reply to a forgotten request that is still on its way. sbd
  /// keeps the error of a sign-in that it began, so the app keeps only the ones that sbd doesn't list, until the source
  /// changes. A poll that began at `askedAt` says something about a request only when that is a later millisecond than
  /// the request's, because the times don't order two events of one millisecond. One from before the answer that gave
  /// the problem says nothing about the problem. No poll ends a question for a sign-in from outside the app, because
  /// sbd checks each yes.
  private func forgetOldSignIns(_ sources: [SourceDescriptor], askedAt: Int64) {
    for (id, request) in work.signIns where askedAt > request.askedAt {
      guard let source = sources.first(where: { $0.id == id }), source.signIn != nil else {
        work.signIns[id] = nil
        continue
      }
      // `sb ext signin` began another sign-in after the cancel.
      if source.signIn?.waiting == true, itemSource(id)?.signIn?.waiting != true {
        work.signIns[id]?.isCancel = false
      }
      guard let problem = request.problem, askedAt >= problem.answeredAt else { continue }
      let isOver =
        if problem.isWaiting {
          source.signIn?.waiting != true
        } else {
          source.signIn?.error != nil || source.state == .ready || source.signIn != itemSource(id)?.signIn
            || source.state != itemSource(id)?.state
        }
      if isOver { work.signIns[id]?.problem = nil }
    }
  }

  /// Forgets the items of each source that now needs a sign-in, as `forgetItems(of:)` does. Without this,
  /// `apply(itemList:)` would show the items again until the first read of the new sign-in.
  private func forgetItemsWithoutASignIn(_ sources: [SourceDescriptor]) {
    for source in sources where source.state == .needsSignIn {
      let id = source.id
      let isNew = itemSource(id)?.state != .needsSignIn
      let hasItems = work.items.keys.contains { $0.source == id }
      let hasList = work.lists.contains { $0.key.source == id && $0.value.polledAt != nil }
      // A request that is on its way has nothing stored yet, so the change of the state counts too. Each poll of a
      // source without a sign-in stores why its read failed, which is about no person, so that alone forgets nothing.
      if isNew || hasItems || hasList || work.kept[id] != nil { forgetItems(of: id) }
    }
  }

  /// Drops what sbd answered about the source's items and lists, because the next sign-in can be another person's: the
  /// items, what sbd said about each of them, why a read or a refresh failed, and the count, the failure, and the
  /// sign-in of its descriptor. An answer that is still on its way then changes nothing.
  func forgetItems(of source: String) {
    if let i = work.sources.firstIndex(where: { $0.id == source }) {
      var shown = work.sources[i]
      shown.count = nil
      switch shown.state {
      case .ready, .failed: shown.state = .needsSignIn
      case .needsSignIn, .needsSettings, .needsApproval: break
      }
      if shown.signIn != nil { shown.signIn = SignInProgress(signedIn: false, waiting: false) }
      if work.sources[i] != shown { work.sources[i] = shown }
    }
    work.kept[source] = nil
    work.refusals[source] = nil
    if work.items.keys.contains(where: { $0.source == source }) {
      work.items = work.items.filter { $0.key.source != source }
    }
    for page in work.lists.keys where page.source == source { work.lists[page] = nil }
    for page in work.readErrors.keys where page.source == source { work.readErrors[page] = nil }
    work.forgotten[source, default: 0] += 1
  }

  /// A check that the app hasn't forgotten the source's items since this call. An answer that fails it is about an
  /// earlier sign-in.
  private func remembersItems(of source: String) -> () -> Bool {
    let forgotten = work.forgotten[source]
    return { self.work.forgotten[source] == forgotten }
  }

  // MARK: The list

  /// The view that the source's list shows: the user's pick while the source has it, else the first one.
  func itemView(of source: String) -> String? {
    let views = itemSource(source)?.views.map(\.id) ?? []
    return work.viewPicks[source].flatMap { views.contains($0) ? $0 : nil } ?? views.first
  }

  func itemList(of source: String) -> WorkItemList? {
    itemView(of: source).flatMap { work.lists[.init(source: source, view: $0)] }
  }

  func itemsContent(of source: SourceDescriptor) -> WorkItemsContent {
    .of(
      source.state, list: itemList(of: source.id), refusal: itemsRefusal(of: source.id),
      query: work.queries[source.id] ?? "")
  }

  func itemsNotice(_ content: WorkItemsContent, of source: SourceDescriptor) -> WorkItemsNotice? {
    WorkItemsNotice(content, source: source.title, id: source.id, signIn: signInProgress(of: source))
  }

  /// Why the items on screen can be out of date: the last read failed after an earlier one worked.
  func itemsWarning(of source: SourceDescriptor) -> String? {
    WorkItemsContent.failure(source.state, list: itemList(of: source.id), refusal: itemsRefusal(of: source.id))
  }

  /// Why the app's last request for the source's items failed: the refresh that failed, else the poll of the shown
  /// view.
  private func itemsRefusal(of source: String) -> String? {
    work.refusals[source]?.text ?? itemView(of: source).flatMap { work.readErrors[.init(source: source, view: $0)] }
  }

  /// The source and the view whose list the window shows, which each poll reads.
  var shownItems: WorkItemsState.ShownItems? {
    guard case .source(let source)? = visibleView, let view = itemView(of: source) else { return nil }
    return .init(source: source, view: view, forgotten: work.forgotten[source])
  }

  /// Stores the poll's answer, unless the app forgot the source's items after the poll began.
  func apply(itemRead read: Result<WorkItemList, Error>, for shown: WorkItemsState.ShownItems) {
    guard work.forgotten[shown.source] == shown.forgotten else { return }
    apply(itemRead: read, for: .init(source: shown.source, view: shown.view))
  }

  /// Stores the poll's answer for the page. A failed poll keeps the page's list, and the tab shows why it failed until
  /// sbd answers a list for the page.
  func apply(itemRead read: Result<WorkItemList, Error>, for page: WorkItemsState.Page) {
    switch read {
    case .success(let list): apply(itemList: list, for: page)
    case .failure(let error): if work.readErrors[page] != "\(error)" { work.readErrors[page] = "\(error)" }
    }
  }

  /// Stores the list. A list that sbd read after a refused refresh clears the refusal. An older one keeps it, even
  /// with a new error, because sbd answers from its cache and gives no time for a failed read. An sbd that has not
  /// read the source since it started answers no items, so the items of the app's last read stay, with that answer's
  /// error.
  func apply(itemList list: WorkItemList, for page: WorkItemsState.Page) {
    if work.readErrors[page] != nil { work.readErrors[page] = nil }
    if let refusal = work.refusals[page.source], let polledAt = list.polledAt, polledAt > refusal.askedAt {
      work.refusals[page.source] = nil
    }
    let reread = noteRead(of: page.source, at: list.polledAt)
    var list = list
    if list.polledAt == nil, var last = work.lists[page], last.polledAt != nil {
      last.error = list.error
      list = last
    }
    if work.lists[page] != list { work.lists[page] = list }
    if reread, let item = currentItem(of: page.source) { loadItem(item) }
  }

  /// Records when sbd last read the source. A time that differs from the last one the app saw makes the source's
  /// details stale, and the function then returns true. A read after sbd's clock went back has an earlier time.
  private func noteRead(of source: String, at polledAt: Int64?) -> Bool {
    guard let polledAt else { return false }
    let last = work.polledAt[source]
    guard polledAt != last else { return false }
    work.polledAt[source] = polledAt
    guard last != nil else { return false }
    markDetailsStale(of: source)
    return true
  }

  private func markDetailsStale(of source: String) {
    var items = work.items
    for key in items.keys where key.source == source { items[key]?.isStale = true }
    work.items = items
  }

  /// Shows another view of the source. sbd answers from its cache, so this reads no tracker.
  func showItems(_ view: String, of source: String) {
    guard work.viewPicks[source] != view else { return }
    work.viewPicks[source] = view
    work.kept[source] = nil
    refresh(followups: true)
  }

  /// Asks sbd to read the source when its last read is older than `seconds`. The refresh that follows every request
  /// reads the shown list and the sources, because the read can also change the source's views, actions, and state.
  /// The request names no view, because sbd refuses a view that its new read removed. sbd answers the list of the
  /// source's first view, which the app stores as it stores a poll's answer. An answer that is no list is a failed
  /// refresh.
  func refreshItems(_ source: String, olderThan seconds: Int) {
    let args: [String: JSON] = ["source": .string(source), "maxAgeSeconds": .number(Double(seconds))]
    let askedAt = nowMs()
    let isRemembered = remembersItems(of: source)
    let refused = { (why: String) in
      if isRemembered() { self.work.refusals[source] = .init(text: why, askedAt: askedAt) }
    }
    work.refreshes[source, default: 0] += 1
    perform(
      "items-refresh", args, on: itemWork,
      then: { reply in
        guard isRemembered() else { return }
        guard let list = try? JSONCoding.convert(reply, to: WorkItemList.self) else {
          return refused("sbd's answer to the refresh is not a list of items")
        }
        self.work.refusals[source] = nil
        if seconds == 0 { self.markDetailsStale(of: source) }
        self.apply(itemList: list, for: .init(source: source, view: list.view))
        if let item = self.currentItem(of: source) { self.loadItem(item) }
      },
      failed: { refused("\($0)") },
      finally: { self.work.refreshes[source, default: 1] -= 1 })
  }

  func isRefreshingItems(_ source: String) -> Bool { work.refreshes[source, default: 0] > 0 }

  func shownItems(of source: String) -> [WorkItem] {
    itemSource(source).map { itemsContent(of: $0).items } ?? []
  }

  /// The source's focused item while the list shows it or the last action keeps it, else the first row. A search shows
  /// only what it matches.
  func currentItem(of source: String) -> WorkItem? {
    currentItem(of: source, in: shownItems(of: source))
  }

  func currentItem(of source: String, in items: [WorkItem]) -> WorkItem? {
    guard let id = work.focus[source] else { return items.first }
    if let listed = items.first(where: { $0.id == id }) { return listed }
    let isSearching = work.queries[source]?.contains { !$0.isWhitespace } == true
    if !isSearching, let kept = work.kept[source], kept.id == id { return kept }
    return items.first
  }

  func moveItem(of source: String, by step: Int, wrap: Bool = true) {
    let items = shownItems(of: source)
    let current = currentItem(of: source, in: items)?.id
    guard let next = ListStep.step(items.map(\.id), from: current, by: step, wrap: wrap) else { return }
    work.focus[source] = next
    itemJumps += 1
  }

  // MARK: The detail

  func itemState(_ item: WorkItem) -> WorkItemState { work.items[item.key] ?? WorkItemState() }

  /// Reads the item's detail unless the last one still fits the item's row and isn't stale. A source whose detail
  /// words the item differently than its list gets a read each time the item is shown.
  func loadItem(_ item: WorkItem) {
    let state = itemState(item)
    let known = state.isStale ? nil : state.reading ?? state.detail?.item
    guard known?.asTracked != item.asTracked else { return }
    readItem(item)
  }

  private func readItem(_ item: WorkItem) {
    let key = item.key
    let read = itemState(item).reads + 1
    work.items[key, default: WorkItemState()].reads = read
    work.items[key]?.reading = item
    work.items[key]?.isStale = false
    let forgotten = work.forgotten[key.source]
    let send = send
    itemWork.async {
      let result = Result {
        try JSONCoding.convert(
          try send("item", ["source": .string(key.source), "id": .string(key.id)]), to: WorkItemDetail.self)
      }
      Task { @MainActor in
        guard self.work.forgotten[key.source] == forgotten, var state = self.work.items[key], state.reads == read
        else { return }
        state.reading = nil
        switch result {
        case .success(let detail):
          state.detail = detail
          state.detailError = nil
          state.heldBy = nil
          state.isUnsure = false
        case .failure(let error):
          state.detailError = "\(error)"
          state.isStale = true
        }
        self.work.items[key] = state
      }
    }
  }

  /// Who holds the item in its tracker, as the last answer about it says.
  func itemHolder(_ item: WorkItem) -> WorkItemHolder? {
    let state = itemState(item)
    return state.heldBy ?? state.detail?.holder
  }

  /// The id of the session that works on the item. The session list is newer than the row, which sbd's next list
  /// replaces.
  func itemSession(_ item: WorkItem) -> String? {
    allSessions.first { $0.item?.value.names(item.source, item.id) == true }?.id ?? item.session
  }

  /// The ids of the source's items that a listed session works on. The rows share one set, so that each of them
  /// doesn't search every session.
  func workedItems(of source: String) -> Set<String> {
    Set(allSessions.compactMap { $0.item?.value }.filter { $0.source == source }.map(\.id))
  }

  /// Selects the item's session. A session that Start just made waits for the refresh that lists it. A listed one
  /// doesn't, so the refresh that drops it clears the selection.
  func openItemSession(_ item: WorkItem) {
    guard let session = itemSession(item) else { return }
    if allBoard.contains(where: { $0.id == session }) { selection = session } else { selectUnlisted(session) }
  }

  /// Clears the session of each cached row that names a session that `list` drops. sbd's next list of the items
  /// clears it too. Until then Open Session would select a session that no refresh lists.
  func forgetItemSessions(keeping list: [SessionSummary]) {
    let gone = Set(allSessions.map(\.id)).subtracting(list.map(\.id))
    guard !gone.isEmpty else { return }
    for (page, cached) in work.lists {
      for i in cached.items.indices where cached.items[i].session.map(gone.contains) == true {
        work.lists[page]?.items[i].session = nil
      }
    }
    for (source, item) in work.kept where item.session.map(gone.contains) == true { work.kept[source]?.session = nil }
  }

  // MARK: Actions

  /// Whether the tab offers the action: it hasn't answered a result, and a loaded detail allows it when it needs the
  /// item's state. After a failure of such an action, only a newer read counts.
  func offersItemAction(_ action: SourceDescriptor.Action, on item: WorkItem) -> Bool {
    let state = itemState(item)
    guard state.actionResults[action.id] == nil else { return false }
    guard action.needsDetail == true else { return true }
    guard let detail = state.detail, !state.isUnsure else { return false }
    // A state that allows a start means that the action does the work in place of a session.
    let isInPlaceOfAStart = itemSource(item.source)?.startNeedsDetail == true && detail.startRefusal == nil
    if isInPlaceOfAStart, itemSession(item) != nil { return false }
    return detail.actionRefusals?[action.id] == nil
  }

  /// Whether a start of the item is on its way to sbd, or an action that sbd doesn't run beside a start.
  func isItemBusy(_ item: WorkItem) -> Bool {
    let state = itemState(item)
    return state.starting || conditionalActions(item).contains { $0.id == state.runningAction }
  }

  /// The source's actions that need a state of the item.
  private func conditionalActions(_ item: WorkItem) -> [SourceDescriptor.Action] {
    itemSource(item.source)?.actions.filter { $0.needsDetail == true } ?? []
  }

  /// Sends the action once. An action that needs the item's state can have run although it failed, so the app then
  /// reads the item before it offers the action again.
  func runItemAction(_ action: SourceDescriptor.Action, on item: WorkItem) {
    let key = item.key
    guard itemState(item).runningAction == nil, offersItemAction(action, on: item),
      action.needsDetail != true || !itemState(item).starting
    else { return }
    if action.needsDetail == true || action.hasResult == true {
      work.focus[key.source] = key.id
      work.kept[key.source] = item.asTracked
    }
    let isRemembered = remembersItems(of: key.source)
    let failed = { (why: String) in
      guard isRemembered() else { return }
      self.work.items[key]?.actionError = why
      guard action.needsDetail == true else { return }
      self.work.items[key]?.isUnsure = true
      self.readItem(item)
    }
    work.items[key, default: WorkItemState()].runningAction = action.id
    work.items[key]?.actionError = nil
    perform(
      "items-do", ["source": .string(key.source), "id": .string(key.id), "action": .string(action.id)], on: itemWork,
      then: { reply in
        guard isRemembered() else { return }
        if action.hasResult == true {
          guard let result = try? JSONCoding.convert(reply, to: WorkItemActionResult.self),
            URL(httpsOnly: result.url) != nil
          else { return failed("sbd's answer to \(action.title) names no URL, so the action may have run") }
          self.work.items[key]?.actionResults[action.id] = result
        }
        // The refresh reads the current item's detail again.
        self.refreshItems(key.source, olderThan: 0)
        if self.currentItem(of: key.source)?.key != key { self.readItem(item) }
      },
      failed: { failed("\($0)") },
      finally: { if isRemembered() { self.work.items[key]?.runningAction = nil } })
  }

  // MARK: Start

  /// Whether the tab offers Start: no session works on the item, and no one holds it. For a source whose items need a
  /// state for a start, a loaded detail also has to allow it.
  func showsItemStart(_ item: WorkItem) -> Bool {
    guard itemSession(item) == nil, itemHolder(item) == nil else { return false }
    guard itemSource(item.source)?.startNeedsDetail == true else { return true }
    let state = itemState(item)
    guard let detail = state.detail, detail.startRefusal == nil, !state.isUnsure else { return false }
    // While the state still allows an action that already ran, the tracker doesn't show that work on the item began.
    return !conditionalActions(item).contains {
      state.actionResults[$0.id] != nil && detail.actionRefusals?[$0.id] == nil
    }
  }

  /// The project that Start uses for the item: the user's pick, else the one that holds the most sessions in the
  /// item's repository.
  func itemGroup(_ item: WorkItem) -> String? {
    itemState(item).groupPick
      ?? item.repo.flatMap { KnownRepos.preferredGroup(repository: $0, sessions: allSessions) }
  }

  func pickItemGroup(_ group: String?, for item: WorkItem) {
    work.items[item.key, default: WorkItemState()].groupPick = .some(group)
  }

  /// Whether the tab offers Take Over: another person holds the item, its source can take it from them, no session works
  /// on it, and neither a start nor an action that excludes one is on its way.
  func showsTakeOver(for item: WorkItem) -> Bool {
    guard let holder = itemHolder(item), !holder.isYou, itemSession(item) == nil else { return false }
    return itemSource(item.source)?.links?.takesOver == true && !isItemBusy(item)
  }

  /// Whether the item's last start went to this Mac, where Clone and Choose Folder can help.
  private func startedOnMac(_ item: WorkItem) -> Bool { itemState(item).startTarget?.isDevbox != true }

  /// Whether the tab offers Clone and Choose Folder under a refusal: they can redo a takeover, or a start on this Mac
  /// that the tab still offers.
  func offersCheckout(for item: WorkItem) -> Bool {
    failedTakeover(of: item) != nil || (showsItemStart(item) && startedOnMac(item))
  }

  /// The holder of a takeover that sbd refused for a missing checkout, which Clone and Choose Folder name again. It is
  /// nil once the tab shows no holder or another one, because the user agreed to take the item from this one only.
  func failedTakeover(of item: WorkItem) -> WorkItemHolder? {
    let state = itemState(item)
    guard startedOnMac(item), let takeover = state.startTakeover,
      state.startError?.contains(Followup.missingCheckout) == true,
      canStart(item, from: takeover)
    else { return nil }
    return takeover
  }

  /// Whether a start can go to sbd: a takeover only from the holder that the tab shows, and a plain start only while no
  /// one holds the item.
  private func canStart(_ item: WorkItem, from takeover: WorkItemHolder?) -> Bool {
    guard let takeover else { return showsItemStart(item) && !isItemBusy(item) }
    return showsTakeOver(for: item) && itemHolder(item) == takeover
  }

  /// The devboxes that the item's Start menu offers. sbd starts the item in the repository of its detail, which is
  /// the row's when the detail's answer names none. The row can be newer than a detail that the app reads again.
  func devboxes(for item: WorkItem) -> [StartDevbox] {
    let refusal = itemSource(item.source).flatMap { source in
      source.sessionMcp == true ? "A session on a devbox can't get \(source.title)'s MCP server." : nil
    }
    let state = itemState(item)
    let read = state.detail?.item.repo
    let repository = state.isStale || state.reading != nil ? item.repo ?? read : read ?? item.repo
    return StartDevbox.choices(
      repository: repository, noun: "item", refusal: refusal, hosts: hosts)
  }

  /// Whether the item's source has its own first message, which Start uses unless the user picks a preset.
  func hasOwnPrompt(_ item: WorkItem) -> Bool { itemSource(item.source)?.ownPrompt == true }

  /// The preset of a Start that names none, or nil when the source's own prompt or sbd's default applies.
  private func startPreset(for item: WorkItem) -> IssuePreset? { hasOwnPrompt(item) ? nil : issuePreset }

  /// Starts a session on the item with `preset`, and remembers it for the next Start. Without one, it starts with the
  /// source's own prompt, else with the preset that Issues would use. sbd picks the preset when the app has read none.
  /// The session starts on this Mac unless `target` says otherwise, and a takeover without a target goes where the
  /// item's last start went. On this Mac, an item that names no repository starts in the folder that `chooseFolder`
  /// returns. `takeover` is the holder that the user agreed to take the item from.
  func startItem(
    _ item: WorkItem, preset: IssuePreset? = nil, on target: StartTarget? = nil, takeover: WorkItemHolder? = nil,
    chooseFolder: () -> String? = { nil }
  ) {
    guard canStart(item, from: takeover) else { return }
    let preset = preset ?? startPreset(for: item)
    var target = target ?? (takeover == nil ? nil : itemState(item).startTarget) ?? .mac(folder: nil)
    if target == .mac(folder: nil), item.repo == nil {
      guard let folder = chooseFolder() else { return }
      target = .mac(folder: folder)
    }
    beginStart(item, preset, takeover)
    sendStart(item, preset, on: target, takeover: takeover)
  }

  /// Clones the item's repository into the first repo root, then starts the item there with the preset of the Start
  /// that sbd refused.
  func cloneAndStartItem(_ item: WorkItem, takeover: WorkItemHolder? = nil) {
    guard canStart(item, from: takeover), let repo = item.repo else { return }
    let preset = itemState(item).startPreset ?? startPreset(for: item)
    beginStart(item, preset, takeover)
    let isRemembered = remembersItems(of: item.source)
    perform(
      "issues-clone", ["repo": .string(repo)], on: itemWork,
      then: {
        if isRemembered() { self.sendStart(item, preset, on: .mac(folder: $0["path"]?.string), takeover: takeover) }
      },
      failed: { if isRemembered() { self.endStart(item, error: "\($0)") } })
  }

  /// Marks the item as starting and keeps it current.
  private func beginStart(_ item: WorkItem, _ preset: IssuePreset?, _ takeover: WorkItemHolder?) {
    if let preset { rememberPreset(preset) }
    work.focus[item.source] = item.id
    if itemSource(item.source)?.startNeedsDetail == true { work.kept[item.source] = item.asTracked }
    work.items[item.key, default: WorkItemState()].starting = true
    work.items[item.key]?.startError = nil
    work.items[item.key]?.startPreset = preset
    work.items[item.key]?.startTakeover = takeover
  }

  private func endStart(_ item: WorkItem, error: String?) {
    work.items[item.key]?.starting = false
    work.items[item.key]?.startError = error
  }

  private func sendStart(_ item: WorkItem, _ preset: IssuePreset?, on target: StartTarget, takeover: WorkItemHolder?) {
    let key = item.key
    work.items[key]?.startTarget = target
    let isRemembered = remembersItems(of: key.source)
    // The start can have changed the item before it failed.
    let failed = { (why: String) in
      guard isRemembered() else { return }
      if !target.isDevbox { self.work.items[key]?.startTarget = nil }
      self.endStart(item, error: why)
      self.readItem(item)
    }
    var args = target.args
    args["source"] = .string(key.source)
    args["id"] = .string(key.id)
    if let preset { args["preset"] = .string(preset.name) }
    if let group = itemGroup(item) { args["group"] = .string(group) }
    if let takeover {
      var seen: [String: JSON] = ["name": .string(takeover.name)]
      seen["since"] = takeover.since.map(JSON.string)
      seen["claimId"] = takeover.claimId.map(JSON.string)
      args["takeover"] = .object(seen)
    }
    perform(
      "items-start", args, on: itemWork,
      then: { reply in
        guard isRemembered() else { return }
        let answer = try? JSONCoding.convert(reply, to: ItemStart.self)
        if let session = answer?.started {
          self.markWorked(key, by: session.id)
          self.endStart(item, error: nil)
        } else if let holder = answer?.heldBy {
          self.work.items[key]?.heldBy = holder
          self.endStart(item, error: nil)
          // A read that began before this answer knows no holder, so a new read takes its place.
          self.readItem(item)
        } else {
          failed("sbd's answer to the start names no session and no holder")
        }
      },
      failed: { failed("\($0)") })
  }

  /// Whether the item's source has link steps. It is also true after a release, which sbd then refuses to repeat.
  func releasesItem(_ session: SessionSummary) -> Bool {
    (session.item?.value.source).flatMap(itemSource)?.links != nil
  }

  /// Ends the link of the session with its item and keeps the session. sbd's refusal shows in the banner, and so does
  /// its note that the item stays as it is in the tracker.
  func releaseItem(session: String) {
    perform(
      "items-release", ["session": .string(session)], on: itemWork,
      then: { reply in
        guard let note = reply["note"]?.string else { return }
        self.actionError = "Released \(reply["released"]?.string ?? "the item"). \(note)"
      })
  }

  /// Names the session in the item's rows until sbd's next list does, so the tab offers no second Start.
  private func markWorked(_ key: WorkItemKey, by session: String) {
    if work.kept[key.source]?.id == key.id { work.kept[key.source]?.session = session }
    for page in work.lists.keys where page.source == key.source {
      guard let i = work.lists[page]?.items.firstIndex(where: { $0.id == key.id }) else { continue }
      work.lists[page]?.items[i].session = session
    }
  }
}
