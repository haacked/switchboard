import SwiftUI
import SwitchboardCore

/// A work item source's tab: its items in sections, with the current item's detail and Start on the right. The text
/// of an item comes from anyone who can write in its tracker, so every view here draws it as plain text or Markdown.
struct WorkItemsView: View {
  @EnvironmentObject var model: BoardModel
  let sourceID: String

  static let searchPrompt = "Search items"

  /// How many of the source's items sbd still has to update in its tracker, or nil for none.
  static func waitingLine(_ source: SourceDescriptor) -> String? {
    source.links?.waitingText.map { "\($0) in \(source.title)" }
  }

  var body: some View {
    // The tab closes a moment after sbd drops its source.
    if let source = model.itemSource(sourceID) {
      let content = model.itemsContent(of: source)
      let question = model.signInQuestion(of: sourceID, in: content)
      WorkItemsPane(source: source, content: content, question: question)
        .onAppear {
          model.refreshItems(sourceID, olderThan: 60)
          model.loadHosts()
        }
        // Settings reads a question that this tab doesn't show. Without the mute, the tab could say that the user is
        // signed in while the question waits.
        .announcesSignIn(
          model.signInProgress(of: source), question: question, of: sourceID, title: source.title, model: model,
          isMuted: question == nil && model.signInQuestion(of: sourceID) != nil)
    }
  }
}

extension View {
  /// Has VoiceOver say how the extension's sign-in goes on, unless `isMuted`. `question` is the one that the view shows.
  func announcesSignIn(
    _ progress: SignInProgress?, question: SignInQuestion?, of id: String, title: String, model: BoardModel,
    isMuted: Bool = false
  ) -> some View {
    onChange(of: AnnouncedSignIn(progress: progress, question: question)) { old, new in
      guard !isMuted else { return }
      let cancelled = model.work.signIns[id]?.isCancel == true
      if let text = new.announcement(after: old, source: title, cancelled: cancelled) {
        AccessibilityNotification.Announcement(text).post()
      }
    }
  }
}

/// What a view shows of a sign-in, for VoiceOver.
struct AnnouncedSignIn: Equatable {
  let progress: SignInProgress?
  let question: SignInQuestion?

  /// nil while the question that `old` had still shows, because VoiceOver reads each question once.
  func announcement(after old: Self, source: String, cancelled: Bool) -> String? {
    guard question == nil || question != old.question else { return nil }
    return SignInProgress.announcement(
      from: old.progress, to: progress, source: source, cancelled: cancelled, question: question?.asked)
  }
}

private struct WorkItemsPane: View {
  @EnvironmentObject var model: BoardModel
  let source: SourceDescriptor
  let content: WorkItemsContent
  let question: SignInQuestion?

  var body: some View {
    VStack(spacing: 0) {
      // A notice can say what these items wait for, so the banner shows above it too.
      if let waiting = WorkItemsView.waitingLine(source) {
        WarningBanner(waiting)
          .help(
            "sbd updates these items as soon as it can. If the extension needs your approval, a sign-in, its key, or a setting, they wait for that."
          )
      }
      list
    }
  }

  @ViewBuilder private var list: some View {
    if let question {
      SignInQuestionView(question: question, name: source.title) {
        model.signIn(to: source.id, answer: $0)
      } cancel: {
        model.dropSignInQuestion(of: source.id)
      }
      .frame(maxWidth: 520)
      .padding(Spacing.large)
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if let notice = model.itemsNotice(content, of: source) {
      VStack(alignment: .leading, spacing: 0) {
        if notice.offersViews, source.views.count > 1 {
          WorkItemViewPicker(source: source)
            .fixedSize()
            .padding(.horizontal, Design.listInset)
            .padding(.vertical, Spacing.small)
        }
        ContentUnavailableView {
          Label(notice.title, systemImage: notice.symbol)
        } description: {
          Text(verbatim: notice.text).lineLimit(8).textSelection(.enabled)
        } actions: {
          HStack(spacing: Spacing.small) {
            ForEach(notice.buttons, id: \.self) { button in
              Button(button.title) { model.press(button, of: source.id) }
                .clickAnchor("items-press-\(button)")
                .disabled(button == .tryAgain && model.isRefreshingItems(source.id))
            }
          }
          // The actions' own layout cuts "Open Again" to "Open A…".
          .fixedSize()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clickAnchor("items-notice")
      }
    } else {
      let items = content.items
      let current = model.currentItem(of: source.id, in: items)
      VStack(spacing: 0) {
        if content != .loading, let warning = model.itemsWarning(of: source) {
          WarningBanner(warning) {
            Button("Retry") { model.refreshItems(source.id, olderThan: 0) }
              .disabled(model.isRefreshingItems(source.id))
          }
        }
        ListDetailSplit(widthKey: "listWidth.source.\(source.id)") {
          VStack(spacing: 0) {
            WorkItemsHeader(source: source, shown: items.count)
            Divider()
            WorkItemRows(source: source, sections: content.sections, current: current?.id)
              .overlay { NoWorkItems(source: source, content: content) }
          }
          .clickAnchor("items-list")
        } detail: {
          Group {
            if let current {
              WorkItemDetailPane(source: source, item: current).id(current.key)
            } else {
              Text("Pick an item").foregroundStyle(.secondary)
            }
          }
          .clickAnchor("items-detail")
        }
      }
    }
  }
}

extension BoardModel {
  /// Does what a button of the tab's notice or of Settings ▸ Extensions says.
  func press(_ button: WorkItemsNotice.Action, of source: String) {
    switch button {
    case .tryAgain: refreshItems(source, olderThan: 0)
    case .signIn, .openAgain, .signInAgain: signIn(to: source)
    case .cancel: cancelSignIn(of: source)
    case .signOut: signOutExtension(source)
    case .review: reviewExtensionOfTab(source)
    case .openSettings: openExtensionSettings(source)
    }
  }
}

/// What the tab says in place of a list that it can't show.
struct WorkItemsNotice: Equatable {
  enum Action: Hashable {
    case tryAgain, signIn, openAgain, cancel, signInAgain, review, openSettings
    /// Only Settings ▸ Extensions offers it.
    case signOut

    var title: String {
      switch self {
      case .tryAgain: "Try Again"
      case .signIn: "Sign In"
      case .openAgain: "Open Again"
      case .cancel: "Cancel"
      case .signInAgain: "Sign In Again"
      case .review: "Review…"
      case .openSettings: "Open Settings…"
      case .signOut: "Sign Out"
      }
    }
  }

  var title: String
  var symbol: String
  var text: String
  /// Whether the notice is about one view of the source, so the tab still offers the other views.
  var offersViews = false
  var buttons: [Action] = [.tryAgain]

  /// `id` is the source's id, which the `sb ext` commands take. `signIn` is nil for a source without a sign-in in the
  /// browser.
  init?(_ content: WorkItemsContent, source: String, id: String, signIn: SignInProgress? = nil) {
    switch content {
    case .needsSignIn:
      title = "\(source) needs a sign-in"
      symbol = "person.crop.circle.badge.questionmark"
      text = signIn?.error ?? "Switchboard can't read its items until you sign in."
      if signIn != nil { buttons = [.signIn] }
    case .needsSettings:
      title = "\(source) needs settings"
      symbol = "gearshape"
      text =
        "Switchboard can't read its items until its settings are filled in. In a terminal, sb ext also lists them, and sb ext set \(id) sets one."
      buttons = [.openSettings, .tryAgain]
    case .needsApproval:
      title = "\(source) needs your approval"
      symbol = "checkmark.shield"
      text =
        "You haven't approved the permissions that it asks for now, so Switchboard doesn't read its items. Review them here, or run sb ext approve \(id) in a terminal."
      buttons = [.review, .tryAgain]
    case .failed(let why):
      title = "Couldn't read \(source)"
      symbol = "exclamationmark.triangle"
      text = [signIn?.error, why].compactMap { $0 }.joined(separator: "\n\n")
      offersViews = true
      if signIn != nil { buttons = [.tryAgain, .signInAgain] }
    case .loading, .empty, .noMatch, .sections: return nil
    }
    guard content.offersSignIn, let signIn, signIn.waiting else { return }
    title = SignInProgress.waitingText
    symbol = "safari"
    text = signIn.waitingDetail(source: source)
    buttons = [.openAgain, .cancel]
  }
}

extension SignInProgress {
  static let waitingText = "Waiting for your browser…"

  /// What the user does while the sign-in waits, or why the page didn't open.
  func waitingDetail(source: String) -> String {
    error ?? "Sign in to \(source) on the page that opens there."
  }

  /// What VoiceOver says when a source's sign-in goes from `old` to `new`, or nil for a change that needs no word, such
  /// as a cancel. `cancelled` tells a cancelled Sign In Again from one that worked, because both end signed in.
  /// `question` is a new question about the hosts, which comes before everything else.
  static func announcement(
    from old: Self?, to new: Self?, source: String, cancelled: Bool = false, question: ApprovedSignIn? = nil
  ) -> String? {
    if let question { return question.text(for: source) }
    guard let new else { return nil }
    let waited = old?.waiting == true
    if let error = new.error, error != old?.error { return error }
    if new.waiting { return waited ? nil : waitingText }
    return new.signedIn && (old?.signedIn == false || (waited && !cancelled)) ? "You're signed in to \(source)" : nil
  }
}

extension SourceDescriptor {
  /// What Start says about the source's MCP server, or nil when a session doesn't get it.
  var sessionServerCaption: String? {
    guard sessionMcp == true else { return nil }
    let signsIn = signIn == nil ? "" : " and signs in to it itself"
    return "The session gets \(title)'s MCP server\(signsIn)."
  }
}

private struct WorkItemViewPicker: View {
  @EnvironmentObject var model: BoardModel
  let source: SourceDescriptor

  var body: some View {
    Picker(
      "View",
      selection: Binding(get: { model.itemView(of: source.id) ?? "" }, set: { model.showItems($0, of: source.id) })
    ) {
      ForEach(source.views, id: \.id) { Text(verbatim: $0.title).tag($0.id) }
    }
    .labelsHidden()
    .help("Choose which items the list shows")
  }
}

/// The view picker, the count, Refresh, and the search field.
private struct WorkItemsHeader: View {
  @EnvironmentObject var model: BoardModel
  let source: SourceDescriptor
  /// How many items the list shows after the search.
  let shown: Int

  var body: some View {
    let list = model.itemList(of: source.id)
    let refreshing = model.isRefreshingItems(source.id)
    let query = model.work.queries[source.id] ?? ""
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        if source.views.count > 1 {
          WorkItemViewPicker(source: source)
        } else {
          Text(verbatim: source.title).font(.headline).lineLimit(1)
        }
        Spacer(minLength: Spacing.xSmall)
        if refreshing { ProgressView().controlSize(.small).accessibilityLabel("Reading the items") }
        if let count = Self.count(list, shown: shown, searching: !query.isEmpty) {
          Text(verbatim: count).monospacedDigit().foregroundStyle(.secondary).fixedSize()
        }
        ListRefreshButton(reading: refreshing, help: "Read the items again") {
          model.refreshItems(source.id, olderThan: 0)
        }
        .clickAnchor("items-refresh")
      }
      TextField(
        WorkItemsView.searchPrompt,
        text: Binding(get: { query }, set: { model.work.queries[source.id] = $0 })
      )
      .textFieldStyle(.roundedBorder)
      if let notice = list?.cutNotice { Text(verbatim: notice).secondaryCaption() }
    }
    .padding(.horizontal, Design.listInset)
    .padding(.vertical, Spacing.small)
  }

  /// The number of items in the view, or of the ones that the search matches out of all of them.
  static func count(_ list: WorkItemList?, shown: Int, searching: Bool) -> String? {
    guard let list else { return nil }
    let total = list.total ?? list.items.count
    return searching ? "\(shown) of \(total)" : "\(total)"
  }
}

/// The rows. j and k move around the ends, ↓ and ↑ stop at them, and Return opens the item's session or starts one.
struct WorkItemRows: View {
  /// The first word of the list's click anchor. The ids of the list's items follow it.
  static let anchor = "item-rows"

  /// The line under an item's title. It leaves out an id that is a UUID, which would push the rest out of the row.
  static func caption(_ item: WorkItem, now: Int64 = nowMs()) -> String {
    let id = UUID(uuidString: item.id) == nil ? item.id : nil
    let age = item.createdAt.flatMap(Transcript.milliseconds).map { ago($0, now: now) }
    return ([id] + item.caption + [age]).compactMap { $0 }.joined(separator: " · ")
  }

  @EnvironmentObject var model: BoardModel
  let source: SourceDescriptor
  let sections: [WorkItemSection]
  let current: String?

  var body: some View {
    let worked = model.workedItems(of: source.id)
    ListRows(list: .source(source.id), jumps: model.itemJumps, current: { current }) {
      model.moveItem(of: source.id, by: $0, wrap: $1)
    } open: {
      guard let item = model.currentItem(of: source.id) else { return }
      if model.itemSession(item) != nil {
        model.openItemSession(item)
      } else {
        model.startItem(item, chooseFolder: chooseCheckout)
      }
    } content: { focus in
      ForEach(sections) { section in
        if let title = section.title { ListSectionHeader(title: title, count: section.items.count) }
        ForEach(section.items) { item in
          WorkItemRow(
            model: model, item: item, current: item.id == current,
            working: item.session != nil || worked.contains(item.id)
          )
          .id(item.id).rowTaps(focus)
        }
      }
    }
    .clickAnchor(([Self.anchor] + sections.flatMap(\.items).map(\.id)).joined(separator: " "))
  }
}

private struct WorkItemRow: View {
  /// Not observed, so a change that leaves the row alone doesn't draw it again.
  let model: BoardModel
  let item: WorkItem
  let current: Bool
  let working: Bool

  /// A row has room for a few badges. The detail shows them all.
  static let maxBadges = 3

  var body: some View {
    HStack(alignment: .top, spacing: Spacing.small) {
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: item.title).fontWeight(.medium).lineLimit(2)
        Text(verbatim: WorkItemRows.caption(item)).secondaryCaption().lineLimit(1)
        if !item.badges.isEmpty {
          HStack(spacing: Spacing.xSmall) {
            ForEach(Array(item.badges.prefix(Self.maxBadges).enumerated()), id: \.offset) {
              WorkItemBadge(badge: $0.element)
            }
          }
        }
      }
      Spacer(minLength: 0)
      if working {
        Image(systemName: "terminal")
          .foregroundStyle(.secondary)
          .help("A session works on this item")
          .accessibilityLabel("A session works on this item")
      }
    }
    .listRowChrome(current: current)
    .onTapGesture { model.work.focus[item.source] = item.id }
    .accessibilityElement(children: .combine)
    .accessibilityAddTraits(current ? .isSelected : [])
    .clickAnchor("item-row-\(item.id)")
  }
}

private struct WorkItemBadge: View {
  let badge: WorkItem.Badge

  var body: some View {
    Text(verbatim: badge.text).lineLimit(1).pill(badge.tone.color, plainText: true)
  }
}

extension WorkItem.Badge.Tone {
  var color: Color {
    switch self {
    case .neutral: .secondary
    case .info: .blue
    case .warning: .orange
    case .critical: .red
    case .good: .green
    }
  }
}

/// What the list shows when it has no rows. The rows stay under it, because a list that comes back takes the focus
/// from the search field.
private struct NoWorkItems: View {
  @EnvironmentObject var model: BoardModel
  let source: SourceDescriptor
  let content: WorkItemsContent

  var body: some View {
    if content == .loading {
      ListSkeleton(title: "A work item's title", caption: "ITEM-1234 · 2d", label: "Loading items")
    } else if content == .empty || content == .noMatch {
      VStack(spacing: Spacing.small) {
        Text(content == .empty ? "No items." : "No items match.").font(.headline)
        if content == .noMatch {
          Button("Clear Search") { model.work.queries[source.id] = nil }
        } else if let polled = model.itemList(of: source.id)?.polledAt {
          Text("Read \(ago(polled)) ago.").foregroundStyle(.secondary)
        }
      }
      .multilineTextAlignment(.center)
      .padding()
    }
  }
}

/// The current item: its title, badges, facts, link, actions, and Start, then its fields and its body.
struct WorkItemDetailPane: View {
  @EnvironmentObject var model: BoardModel
  let source: SourceDescriptor
  let item: WorkItem

  var body: some View {
    let state = model.itemState(item)
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        Text(verbatim: state.detail?.heading ?? item.title).font(.title3.bold()).lineLimit(4).textSelection(.enabled)
        if !item.badges.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.xSmall) {
              ForEach(Array(item.badges.enumerated()), id: \.offset) { WorkItemBadge(badge: $0.element) }
            }
          }
        }
        HStack(spacing: Spacing.small) {
          if let url = item.url.flatMap({ URL(httpsOnly: $0) }) {
            Link(destination: url) { Text(verbatim: item.id).lineLimit(1).truncationMode(.middle) }
              .help("Open the item in \(source.title)")
          } else {
            Text(verbatim: item.id).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
          }
          Text(verbatim: Self.facts(item).joined(separator: " · ")).foregroundStyle(.secondary).lineLimit(2)
        }
        .font(.caption)
        if let holder = model.itemHolder(item) {
          WorkItemHolderRow(source: source, item: item, holder: holder)
        }
        WorkItemStart(source: source, item: item)
        if !source.actions.isEmpty { WorkItemActions(source: source, item: item) }
      }
      .padding(Spacing.medium)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: Spacing.small) {
          if let error = state.detailError {
            Text(verbatim: error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
          }
          if let detail = state.detail {
            WorkItemFields(fields: detail.fields)
            if let body = detail.body, !body.isEmpty {
              // A bare #N names nothing on GitHub here, so the text gets no repository to link it to.
              MarkdownView(text: body).environment(\.referenceRepo, nil).outsideTextLinks()
            } else {
              Text("No description").foregroundStyle(.secondary)
            }
          } else if state.detailError == nil {
            ProgressView().controlSize(.small).accessibilityLabel("Loading the item")
          }
        }
        .padding(Spacing.medium)
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .onAppear { model.loadItem(item) }
    .onChange(of: item) { model.loadItem(item) }
  }

  static func facts(_ item: WorkItem, now: Int64 = nowMs()) -> [String] {
    let named = [item.status, item.repo].compactMap { $0 }
    return named + ages(opened: item.createdAt, updated: item.updatedAt, now: now)
      + item.caption.filter { !named.contains($0) }
  }

  static func holderLine(_ holder: WorkItemHolder, now: Int64) -> String {
    SelfDrivingView.holderLine(
      name: holder.name, isYou: holder.isYou, of: "item", sinceMs: holder.since.flatMap(Transcript.milliseconds),
      now: now)
  }

  static func takeOverQuestion(_ holder: WorkItemHolder, source: String, now: Int64) -> String {
    "\(holderLine(holder, now: now)). Switchboard starts a session on it in manual mode and tells \(source) that you work on it now."
  }
}

/// Who holds the item, with Take Over… when the source can take it from them.
private struct WorkItemHolderRow: View {
  @EnvironmentObject var model: BoardModel
  /// The holder that the open question names.
  @State private var asking: WorkItemHolder?
  let source: SourceDescriptor
  let item: WorkItem
  let holder: WorkItemHolder

  var body: some View {
    HStack(spacing: Spacing.small) {
      Text(verbatim: WorkItemDetailPane.holderLine(holder, now: nowMs())).font(.caption).textSelection(.enabled)
      if model.showsTakeOver(for: item) {
        Button("Take Over…") { asking = holder }.help("Ask before taking the item over from \(holder.name)")
      }
      if model.itemState(item).starting { ProgressView().controlSize(.small) }
    }
    // The question is about the holder that it names, so another holder closes it.
    .onChange(of: holder) { asking = nil }
    .confirmationDialog(
      "Take over this item?", isPresented: Binding(isPresent: $asking), titleVisibility: .visible, presenting: asking
    ) { asked in
      let devbox: String? = if case .devbox(let host) = model.itemState(item).startTarget { host } else { nil }
      Button(devbox.map { "Take Over on \($0)" } ?? "Take Over") {
        model.startItem(item, takeover: asked, chooseFolder: chooseCheckout)
      }
      if devbox != nil {
        Button("Take Over on This Mac") {
          model.startItem(item, on: .mac(folder: nil), takeover: asked, chooseFolder: chooseCheckout)
        }
      }
    } message: { asked in
      Text(verbatim: WorkItemDetailPane.takeOverQuestion(asked, source: source.title, now: nowMs()))
    }
  }
}

private struct WorkItemFields: View {
  let fields: [WorkItemDetail.Field]

  var body: some View {
    if !fields.isEmpty {
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: Spacing.medium, verticalSpacing: Spacing.xSmall) {
        ForEach(Array(fields.enumerated()), id: \.offset) { field in
          GridRow {
            Text(verbatim: field.element.label).foregroundStyle(.secondary)
            Text(verbatim: field.element.value).textSelection(.enabled)
          }
        }
      }
      .font(.callout)
      Divider()
    }
  }
}

/// The source's actions as buttons, or in one menu when the buttons don't fit. An action with a `confirm` text asks
/// first. An action that answered a URL shows Open in its place, and the problem that the tracker named with it.
private struct WorkItemActions: View {
  @EnvironmentObject var model: BoardModel
  @State private var confirming: SourceDescriptor.Action?
  let source: SourceDescriptor
  let item: WorkItem

  var body: some View {
    let state = model.itemState(item)
    let shown = source.actions.filter { state.actionResults[$0.id] != nil || model.offersItemAction($0, on: item) }
    let problems = Self.problems(source.actions, state.actionResults)
    VStack(alignment: .leading, spacing: Spacing.xSmall) {
      HStack(spacing: Spacing.small) {
        if !shown.isEmpty {
          ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.small) { buttons(shown, state) }
            Menu("Actions") { buttons(shown, state) }.fixedSize()
          }
        }
        if state.runningAction != nil { ProgressView().controlSize(.small) }
      }
      ForEach([problems, state.actionError].compactMap { $0 }, id: \.self) {
        Text(verbatim: $0).foregroundStyle(.red).font(.caption).textSelection(.enabled)
      }
    }
    .announcesRefusal(state.actionError)
    .announcesRefusal(problems)
    .onChange(of: state.actionResults) { old, new in announceResults(new, since: old) }
    .confirmationDialog(
      confirming?.title ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
      titleVisibility: .visible, presenting: confirming
    ) { action in
      Button(action.title) { model.runItemAction(action, on: item) }
    } message: { action in
      Text(verbatim: action.confirm ?? "")
    }
  }

  /// Tells VoiceOver that an action went through. `problems` announces a result with a problem.
  private func announceResults(_ new: [String: WorkItemActionResult], since old: [String: WorkItemActionResult]) {
    for action in source.actions {
      guard old[action.id] == nil, let result = new[action.id], result.problem == nil else { continue }
      AccessibilityNotification.Announcement("\(action.title) went through. Open shows what it started").post()
    }
  }

  /// The problems that the tracker named with the results, a line for each action, or nil without one.
  private static func problems(
    _ actions: [SourceDescriptor.Action], _ results: [String: WorkItemActionResult]
  ) -> String? {
    let lines = actions.compactMap { action in results[action.id]?.problem.map { "\(action.title): \($0)" } }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
  }

  private func buttons(_ actions: [SourceDescriptor.Action], _ state: WorkItemState) -> some View {
    ForEach(actions, id: \.id) { action in
      if let url = state.actionResults[action.id].flatMap({ URL(httpsOnly: $0.url) }) {
        Button("Open") { NSWorkspace.shared.open(url) }
          .help("Open what \(action.title) started")
          .accessibilityLabel("Open what \(action.title) started")
      } else {
        Button(action.title) {
          if action.confirm == nil { model.runItemAction(action, on: item) } else { confirming = action }
        }
        .disabled(state.runningAction != nil || (action.needsDetail == true && state.starting))
        .clickAnchor("item-action-\(action.id)")
      }
    }
  }
}

/// Start with its presets and its project, or Open Session once a session works on the item. Neither shows while
/// someone holds the item in its tracker.
private struct WorkItemStart: View {
  @EnvironmentObject var model: BoardModel
  let source: SourceDescriptor
  let item: WorkItem

  var body: some View {
    let state = model.itemState(item)
    let session = model.itemSession(item)
    VStack(alignment: .leading, spacing: 6) {
      if session != nil {
        Button("Open Session") { model.openItemSession(item) }.clickAnchor("item-open-session")
      } else if model.showsItemStart(item) {
        let devboxes = model.devboxes(for: item)
        HStack(spacing: Spacing.small) {
          PresetStartButton(
            noun: "item", ownPrompt: model.hasOwnPrompt(item), alsoOffers: devboxes.isEmpty ? nil : "your devbox"
          ) {
            model.startItem(item, preset: $0, chooseFolder: chooseCheckout)
          } more: { _ in
            StartDevboxItems(devboxes: devboxes) { model.startItem(item, on: $0) }
          }
          .disabled(model.isItemBusy(item))
          .clickAnchor("item-start")
          ProjectPicker(
            selection: Binding(get: { model.itemGroup(item) }, set: { model.pickItemGroup($0, for: item) })
          )
          .fixedSize()
          if state.starting { ProgressView().controlSize(.small) }
        }
        Text(
          item.repo == nil
            ? "Starts in a folder that you choose, in manual mode, because the item's text comes from outside."
            : "Starts in manual mode, because the item's text comes from outside."
        )
        .secondaryCaption()
        if let caption = source.sessionServerCaption { Text(verbatim: caption).secondaryCaption() }
      } else if let why = state.detail?.startRefusal, model.itemHolder(item) == nil, state.startError == nil {
        Text(verbatim: why).secondaryCaption().textSelection(.enabled)
      }
      if let error = state.startError {
        let takeover = model.failedTakeover(of: item)
        // Without a repository, the refusal offers no Clone and no Choose Folder, which can't start an item that someone
        // new holds.
        StartRefusal(error: error, repo: model.offersCheckout(for: item) ? item.repo : nil) {
          model.cloneAndStartItem(item, takeover: takeover)
        } start: { path in
          model.startItem(item, preset: state.startPreset, on: .mac(folder: path), takeover: takeover)
        }
      }
    }
    .announcesRefusal(state.startError)
    .onChange(of: state.heldBy) { _, holder in
      guard let holder else { return }
      AccessibilityNotification.Announcement(WorkItemDetailPane.holderLine(holder, now: nowMs())).post()
    }
    .onChange(of: session) { old, new in
      if old == nil, new != nil { AccessibilityNotification.Announcement("A session works on this item").post() }
    }
  }
}
