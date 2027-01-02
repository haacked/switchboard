import AppKit
import Combine
import Foundation
import SwitchboardCore
import UserNotifications

/// The views that the window's rail shows.
enum MainView: Hashable, CaseIterable {
  case inbox
  /// The work sessions. Without a selected session, its detail is empty.
  case sessions
  case board
  /// The Operator chat, the Manager conversations, and the project chats.
  case chats
  case issues
  case loops
  /// PostHog's self-driving inbox reports. It shows only while sbd's `selfdriving` answer says so.
  case selfDriving
  /// The tab of the work item source with this id. It shows while sbd lists the source.
  case source(String)

  /// The built-in views in rail order. Sources are known only at run time, so they are not here.
  static let allCases: [MainView] = [.inbox, .sessions, .board, .chats, .issues, .loops, .selfDriving]

  private static let sourcePrefix = "source:".unicodeScalars

  /// The main view that `SB_HISTORY` names, or nil for any other name, which is a session id.
  init?(historyName name: String) {
    switch name {
    case "inbox": self = .inbox
    case "sessions": self = .sessions
    case "board": self = .board
    case "chats": self = .chats
    case "issues": self = .issues
    case "loops": self = .loops
    case "selfdriving": self = .selfDriving
    default:
      // A combining scalar after the colon joins the colon into one Character, so `hasPrefix` would miss the prefix.
      let id = name.unicodeScalars.dropFirst(Self.sourcePrefix.count)
      guard name.unicodeScalars.starts(with: Self.sourcePrefix), !id.isEmpty else { return nil }
      self = .source(String(id))
    }
  }

  var title: String {
    switch self {
    case .inbox: "Inbox"
    case .sessions: "Sessions"
    case .board: "Board"
    case .chats: "Chats"
    case .issues: Issues.sourceTitle
    case .loops: "Loops"
    case .selfDriving: "Self-driving"
    case .source(let id): id
    }
  }

  var symbol: String {
    switch self {
    case .inbox: "tray"
    case .sessions: "rectangle.stack"
    case .board: "square.grid.3x3"
    case .chats: "bubble.left.and.bubble.right"
    case .issues: Issues.sourceSymbol
    case .loops: "clock.arrow.circlepath"
    case .selfDriving: "sparkles"
    case .source: "puzzlepiece.extension"
    }
  }
}

/// The app's view of sbd. It polls `ls` once a second, because sbd keeps
/// state in memory and answers in a few milliseconds.
@MainActor
final class BoardModel: ObservableObject {
  /// The sessions that the filter shows and sbd's removal job does not hold. Every list, count, badge,
  /// and action target reads this. A lookup of a session that a shown session
  /// names, such as a card's asker or a parent, reads `allSessions` or
  /// `allBoard`, because that session may be hidden.
  var sessions: [SessionSummary] {
    let filter = filter
    return allSessions.filter { !$0.isBeingRemoved && filter.shows($0) }
  }
  /// Every session that sbd lists, whatever the filter says, including the sessions that the removal job holds.
  @Published private(set) var allSessions: [SessionSummary] = []
  /// What every list, count, and action target filters by. The installed app saves its org and group keys. Its
  /// `knownGroups` comes from sbd's last `group-ls` answer, so a local change such as a delete does not change
  /// it before sbd confirms the change.
  @Published var filter: SessionFilter {
    didSet {
      guard filter != oldValue else { return }
      if filter.org != oldValue.org { viewSettingsStore?.set(filter.org.keys.sorted(), forKey: Self.orgFilterKey) }
      if filter.group != oldValue.group {
        viewSettingsStore?.set(filter.group.keys.sorted(), forKey: Self.groupFilterKey)
      }
      clearHiddenSelectionAndUpdateBadge()
    }
  }
  /// The GitHub orgs whose sessions the app shows.
  var orgFilter: OrgFilter {
    get { filter.org }
    set { filter.org = newValue }
  }
  /// The groups whose sessions the app shows.
  var groupFilter: GroupFilter {
    get { filter.group }
    set { filter.group = newValue }
  }
  /// The groups that the user made while the group filter was on, with how many more `group-ls` answers may lack
  /// them before they leave the filter. An answer read before the creation lacks them, and it must not drop them.
  /// An answer that lists a group, or the last one allowed to lack it, ends its exemption.
  private var unlistedNewGroups: [String: Int] = [:]
  @Published var showingFilter = false
  /// Decides when a session tile's hover card shows. Tests replace it.
  var hoverCard: HoverCard<String>?
  /// Decides when a reference's hover card shows. Tests replace it.
  var referenceCard: HoverCard<ReferenceCardID>?
  let references: ReferenceStore
  let you = YouStore()
  /// Why sbd can't be reached, or nil while it answers.
  @Published var unreachable: String?
  /// The last failed action's error, shown until the user dismisses it or the same action succeeds. A plain write outside
  /// `perform` has no action, so no success clears it. `showError(_:from:)` names the action.
  @Published var actionError: String? {
    didSet { actionErrorSource = actionError == nil ? nil : answeredAction }
  }
  /// The action whose success clears `actionError`.
  var actionErrorSource: UserAction?
  /// The action whose answer `perform` is handling. It becomes the source of an error that a handler sets.
  private var answeredAction: UserAction?
  /// Selecting a session that the filter hides changes the filter to show it. The filter change runs inside
  /// the navigation, so it records nothing of its own. Every change ends a multi-selection.
  @Published var selection: String? {
    didSet {
      navigate {
        if !multiSelection.isEmpty { multiSelection = [] }
        if let selection, selection != oldValue { showHidden(selection) }
      }
    }
  }
  /// The sessions that Sessions or Chats selects with ⌘-click or ⇧-click, or the Board with a click or a rectangle:
  /// two or more ids, or none. While the Board shows, it can also hold one id. `selection` stays the one
  /// session that history records, and stays nil while the Board shows a selection. `selection(in:)` sets it.
  @Published var multiSelection: Set<String> = [] {
    didSet {
      if multiSelection.isEmpty { boardSelectionAnchor = nil }
      if !navigating { keepShownSelection() }
    }
  }
  /// The card that a Board ⇧-click extends the selection from: the last card clicked or ⌘-clicked.
  var boardSelectionAnchor: String?
  /// The New Session sheet's opening, or nil while it is closed.
  @Published var newSession: NewSessionRequest?
  @Published var showingImport = false
  /// The repositories that the New Session sheet offers, most recently used first. It is nil until sbd answers.
  @Published var knownRepos: [KnownRepo]?
  /// The hosts in config.json, as `sb host ls` lists them, for the New Session sheet's Run on picker and the
  /// Start menus of reports and items. It is empty until sbd answers.
  @Published var hosts: [HostStatus] = []
  @Published var showingSearch = false
  /// The text in the Sessions list's search field. The Sessions list lists only the work sessions that it matches.
  @Published var sidebarQuery = ""
  /// The Done session whose delete the confirmation dialog in ContentView asks about, as the
  /// board showed it when the user asked. The dialog's message and request both read this value.
  @Published var confirmingDelete: SessionSummary?
  /// The ids of the Done sessions whose delete is running.
  @Published var deleting: Set<String> = []
  /// The id of the session whose cleanup the confirmation dialog in ContentView asks about.
  @Published var confirmingCleanup: String?
  /// The ids of the sessions whose cleanup is running.
  @Published var cleaningUp: Set<String> = []
  /// The id of the session whose reclaim the alert in ContentView asks about.
  @Published var confirmingReclaim: String?
  /// The ids of the sessions whose reclaim request runs.
  @Published var reclaiming: Set<String> = []
  /// The ids of the sessions whose restore request runs.
  @Published var restoring: Set<String> = []
  /// The Delete All sheet's confirmation, or nil while the sheet doesn't ask.
  @Published var doneRemoval: DoneRemoval?
  /// The branches that sbd's removal job kept after it forgot their sessions, read with `removal-notices` in a
  /// refresh after an `ls` that listed a held session, while a notice shows, and every 5 s.
  @Published var removalNotices: [RemovalNotice] = []
  /// The failed removals whose Retry or Keep is on its way to sbd, and the queued ones whose Undo is.
  @Published var answeringRemovals: Set<String> = []
  var showingDoneRemoval: Bool { doneRemoval != nil }
  /// The quick-ask panel's state, or nil while it is closed.
  @Published var quickAsk: AskState?
  @Published var explain: ExplainState?
  /// The New Loop… or Edit… sheet's opening, or nil while it is closed. A save closes it once sbd accepts the loop.
  @Published var loopEditor: LoopEditorRequest? {
    didSet {
      loopEditorOpening += 1
      loopEditorError = nil
    }
  }
  /// sbd's refusal of the open loop editor's last save.
  @Published var loopEditorError: String?
  /// Changes on every open and close of the loop editor, so a late save answer can tell a reopened editor from its own.
  private(set) var loopEditorOpening = 0
  /// A loop editor's save is on its way to sbd, so a second Save would add a second loop.
  @Published var savingLoop = false
  /// The Output sheet's run log, or nil while the sheet is closed.
  @Published var loopOutput: LoopOutput?
  /// The open shortcuts overlay.
  @Published var shortcutsOverlay: ShortcutsOverlayRequest?
  @Published var mainWindowHasSheet = false
  var presentingSheet: Bool {
    newSession != nil || showingImport || showingSearch || showingDoneRemoval || quickAsk != nil
      || explain != nil
      || pickingPauseTime != nil || pickingReminderTime != nil || editingNotes != nil
      || pausingUntilReply != nil || loopEditor != nil
      || renaming != nil || shortcutsOverlay != nil || loopOutput != nil || switchingAccount != nil
  }
  func openNewSession(group: String? = nil, parent: String? = nil) {
    newSession = NewSessionRequest(group: group, parent: parent)
  }
  /// What each list showed last: the selected session, and the rows that the list highlighted.
  /// `keepShownSelection()` writes it, and a click on the list's rail item shows it again, as far as the list still
  /// draws the rows.
  var lastShown: [SessionList: (id: String?, rows: Set<String>)] = [:]
  /// The view that the window shows while no session is selected.
  @Published var mainView = MainView.inbox {
    didSet { navigate() }
  }
  /// The Inbox item that the user last moved to.
  @Published var inboxFocus: String? {
    didSet { navigate() }
  }
  /// Counts ⌘J presses in the Inbox. Each one scrolls to the current item,
  /// even when ⌘J lands on the item it reached last time.
  @Published var inboxJumps = 0
  /// The Inbox item that a Board double-click opened, until the window shows another place. An action on it
  /// doesn't move the Inbox on, because the user came from the Board.
  var inboxOpenedFromBoard: String?
  /// The Inbox item that an action answered when no other item was left, while the Inbox still shows it. The
  /// refresh that moves the Inbox off it records a new history entry, so Back returns to the item.
  var inboxAnsweredLast: String?
  /// The Board card that a click, the arrow keys, or Next and Previous Session last moved to.
  @Published var boardFocus: String?
  /// Counts the focus moves that scroll the Board to the focused card: the arrow keys and Next and Previous
  /// Session. A click moves the focus without a scroll, which would put another card under a double click's
  /// second click.
  @Published var boardJumps = 0
  /// Counts ⌘L presses and session steps. The list that the rail shows takes keyboard focus on each one.
  @Published var listFocusRequests = 0
  /// The session whose Claude terminal takes keyboard focus when it shows. The terminal clears it.
  @Published var terminalFocus: String?
  /// The session whose side panel is open over its content. A panel beside the content has a stored setting instead.
  @Published var openSidePanel: String?
  /// The Inbox session whose reply shows in the side panel, beside the content or over it.
  @Published var replyPanel: String?
  /// The view in the open panel that returns the keyboard focus when the panel closes.
  weak var sidePanelKeys: SidePanelKeys?
  /// The Board's open cards as it last drew them. BoardView keeps it current. The Go menu's ⌘T state and
  /// the Board's ring read it, so a change redraws them.
  @Published var boardGrid = BoardGrid(lanes: [])
  /// The right pane of the Inbox shows the session's terminals instead of its summary.
  @Published var showingTerminal = false {
    didSet { navigate() }
  }
  /// The places the user went, for Back, Forward, and Recent Places. Only `BoardModel+History` changes it.
  @Published var history = NavHistory(start: NavLocation(place: .inbox(nil), terminal: false))
  @Published var showingRecentPlaces = false
  var navigating = false
  var activity = ActivityState()
  /// The last reply of the sessions the Inbox showed, read from their
  /// transcripts, by session id. `hook` is the `lastReply` that the read was for.
  @Published var replies: [String: (hook: String?, text: String)] = [:]
  /// The newest events of the sessions whose card details the Inbox showed,
  /// oldest first, by session id.
  @Published var recentEvents: [String: [Event]] = [:]
  /// The transcript steps that lead up to each session's Inbox item, by session id.
  @Published var itemContexts: [String: ItemContext] = [:]
  /// The last messages of each Manager conversation and project chat, by session id, read while its session view shows.
  @Published var chatLogs: [String: [ChatMessage]] = [:]
  /// The `operator-tasks` read: whether one has not answered yet, and whether another was asked for meanwhile.
  var operatorTasksRead = (running: false, wantedAgain: false)
  /// The Operator chat's earlier tasks as `operator-tasks` last answered, newest first.
  @Published var operatorTasks: [OperatorTask] = []
  /// Whether the Operator chat's view shows its help message during a task, because the user pressed ?.
  @Published var showingOperatorHelp = false
  /// Text that a session's Claude terminal pastes without sending, by session id. The terminal pastes it once
  /// claude runs, then removes it.
  @Published var terminalInserts: [String: TerminalInsert] = [:]
  let held = HeldInputStore()
  /// Each session's `claudeSessionId` at the refresh that last listed it, which tells when a stored chat log belongs
  /// to an earlier conversation.
  private var listedConversations: [String: String] = [:]
  /// The transcripts that ⌘K read, by session id, with the `lastActivity` of the session when they were read.
  private var searchTranscripts: [String: (lastActivity: Int64, transcript: SessionSearch.Transcript)] = [:]
  /// The last ⌘K transcript read. The next read waits for it.
  private var transcriptReads: Task<[String: SessionSearch.Transcript], Never>?
  /// Each Manager conversation's last `manager-mcp` answer, by session id, read while its pane shows.
  @Published var mcpAnswers: [String: ManagerMCPAnswer] = [:]
  /// The commands that each session's claude takes after `/`, by session id, read when a message field's list opens.
  @Published var slashCommands: [String: [SlashCommand]] = [:]
  /// Options whose click is on its way to sbd, as "<session>/<number>".
  @Published var choosing: Set<String> = []
  /// The clicked item's ref for each option in `choosing`.
  private var choosingRefs: [String: String] = [:]
  /// Cards whose answer is on its way to sbd. Their views stay disabled
  /// until sbd replies, so a second click can't answer again.
  @Published var answering: Set<Int64> = []
  /// sbd's refusal of the last answer of each card, by card id. The card shows it.
  @Published var cardErrors: [Int64: String] = [:]
  /// Sessions whose merge is on its way to sbd. Their buttons stay disabled
  /// until sbd replies, so a second click can't merge again.
  @Published var merging: Set<String> = []
  /// Sessions whose acknowledgment or its undo is on its way to sbd.
  @Published var acknowledging: Set<String> = []
  /// Sessions whose pause is on its way to sbd.
  @Published var pausing: Set<String> = []
  /// The session whose pause end the Pick a Time… sheet of the Pause menu asks for.
  @Published var pickingPauseTime: String?
  /// The open Until a Slack Reply… sheet of the Pause menu. Closing it cancels its request.
  @Published var pausingUntilReply: PauseUntilReplyState? {
    didSet {
      guard pausingUntilReply == nil else { return }
      pauseUntilReplyCancel?.cancel()
      pauseUntilReplyCancel = nil
    }
  }
  /// Cancels the sheet's request in flight. Only the request that holds this token may change the sheet.
  var pauseUntilReplyCancel: CallCancel?
  /// The session whose next reminder the Pick a Time… sheet of the Remind Me Again menu asks for.
  @Published var pickingReminderTime: String?
  /// The session whose notes the Notes… sheet of a session row's context menu shows.
  @Published var editingNotes: String?
  /// The id of the conversation whose Rename sheet shows.
  @Published var renaming: String?
  /// Follow-ups whose start is on its way to sbd. Their Start buttons stay
  /// disabled until sbd replies, because making a worktree can take seconds.
  @Published var starting: Set<String> = []
  /// Sessions whose message is on its way to sbd. Their Send buttons stay
  /// disabled until sbd replies, so a second press can't send it again.
  @Published var sending: Set<String> = []
  /// Sessions whose Start Now is on its way to sbd. Their Start Now buttons
  /// stay disabled until sbd replies, so a second click can't report that
  /// the first one already started claude.
  @Published var startingNow: Set<String> = []
  /// Sessions whose Resume is on its way to sbd, which can first make the worktree again. A second `resume` would fail
  /// with "already running", and that error would replace the note about files that stayed saved.
  @Published var resuming: Set<String> = []
  /// Sessions whose wake is on its way to sbd, so a burst of keys sends one request at a time. No view reads it.
  private(set) var waking: Set<String> = []
  /// The sessions whose `open` that goes ahead of the queue is in flight.
  private(set) var wakingAhead: Set<String> = []
  /// Group suggestions whose Accept or Decline is on its way to sbd. Their
  /// rows stay disabled until sbd replies, so a second click can't answer again.
  @Published var answeringSuggestions: Set<String> = []
  /// The plan rows, as `<plan> <row>`, whose follow-up sbd is making.
  @Published var followingUp: Set<String> = []
  /// Artifact plans whose Apply or Reject is on its way to sbd. Their buttons
  /// stay disabled until sbd replies, so a second click can't answer again.
  @Published var answeringArtifacts: Set<String> = []
  /// The artifacts, as `<group> <url>`, that "Use as plan" is attaching. Their buttons stay disabled until sbd
  /// replies, so a second click can't ask the group's chat to read the artifact again.
  @Published var usingAsPlan: Set<String> = []
  /// The decision requests that wait for sbd: `<session>/<number>` for an
  /// answer, `<session>/ask` for a question, and `<session>/submit` and `<session>/discard`.
  @Published var deciding: Set<String> = []
  /// sbd's refusal of the last decision request, by session. The card shows it.
  @Published var decisionErrors: [String: String] = [:]
  /// The step that each session's step view shows, by session id, with the ref of the list that the step belongs
  /// to. Nil shows the first unanswered decision.
  @Published private(set) var decisionSteps: [String: DecisionStepEntry] = [:]
  /// sbd's refusal of the last Clear wait, by session. The wait panel shows it.
  @Published var waitErrors: [String: String] = [:]
  /// The waits whose Clear wait sbd has not answered. Their buttons stay disabled, so a
  /// second click can't send it again.
  @Published var clearingWaits: Set<WaitKey> = []
  /// The reply keys of the drafts whose `draft-post` sbd has not answered.
  @Published var postingDrafts: Set<String> = []
  /// The reply keys of the drafts whose `draft-check` sbd has not answered.
  @Published var checkingDrafts: Set<String> = []
  /// sbd's refusal of a draft's last post or check, by reply key.
  @Published var draftErrors: [String: String] = [:]
  /// Whether the Chats list shows its archived conversations.
  @Published var showingArchive = false
  /// The groups whose conversations column shows its Archive.
  @Published var shownChatArchives: Set<String> = []
  /// The sections of the Sessions list that the user collapsed. Follow-ups that haven't
  /// started can number in the hundreds, so their section starts collapsed.
  @Published var collapsed: Set<SidebarGroup.Key> = [.state(.notStarted)]
  /// Follow-ups that wait to start, from `followup-ls`. `ls` also lists the
  /// ones whose trigger fired. They change only through actions and
  /// triggers, so the app reads them every 5 s.
  var followups: [SessionSummary] { allFollowups.filter(filter.shows) }
  /// Every follow-up that waits to start, whatever the org filter says.
  @Published private(set) var allFollowups: [SessionSummary] = []
  /// The names of every session that `ls`, `followup-ls`, or `removed-ls`
  /// listed while the app runs, whatever the org filter says.
  @Published private(set) var sessionNames = SessionNames.empty
  /// Each id that `ls` or `followup-ls` listed, with its last name. An id
  /// that leaves both lists keeps its name, so its mentions do not flicker
  /// back to the id before `removed-ls` lists it.
  private var listedNames: [String: String] = [:]
  /// The names from `removed-ls`. A later read that leaves an id out does not remove it.
  private var tombstones: [String: String] = [:]
  /// The next refresh reads `removed-ls`. It starts true, and an id that
  /// leaves `ls` sets it. A read that fails sets it again. So does a read
  /// that `apply` drops because `ls` failed.
  private(set) var readRemovedNext = true
  /// The ids and names that `updateSessionNames` last built the directory from.
  private var lastListed: [(id: String, name: String)] = []
  /// The groups, read every 5 s with the follow-ups.
  @Published var groups: [GroupSummary] = []
  /// True while the Board's new group name field is open.
  @Published var namingGroup = false
  /// The group whose delete the Board's confirmation dialog asks about.
  @Published var confirmingGroupDelete: GroupSummary?
  /// The group suggestions, read with the follow-ups.
  @Published var suggestions: [GroupSuggestion] = []
  /// The plan updates and new plan rows that wait for the user, read with the follow-ups.
  @Published var planProposals: [PlanProposal] = []
  /// The open issues from the configured sources, read with the follow-ups. nil until the first read.
  @Published var issueList: IssueList?
  /// The issue that the user last moved to in the Issues view, by id.
  @Published var issueFocus: String?
  /// Counts moves in the Issues view. Each one scrolls to the current issue.
  @Published var issueJumps = 0
  @Published var issueScope = IssueScope.team
  @Published var issueSort = IssueSort.updated
  /// Whether the Issues list has a section per repository instead of a section per bucket.
  @Published var issuesByRepo = false
  /// Whether the Issues list leaves out the backlog issues and shows only their count. The installed app saves it.
  @Published var hidesBacklog: Bool {
    didSet { if hidesBacklog != oldValue { viewSettingsStore?.set(hidesBacklog, forKey: Self.hidesBacklogKey) } }
  }
  /// The Issues sections that the user collapsed, by section id.
  @Published var collapsedIssueSections: Set<String> = IssueSection.collapsedAtFirst
  /// sbd's last `selfdriving` answer, or nil before the first one. It decides whether the Self-driving view shows.
  @Published var selfDrivingList: SelfDrivingList? {
    didSet { filterReports() }
  }
  /// sbd's last `selfdriving-setup` answer for the stored key, or nil before the first one.
  @Published var selfDrivingSetup: SelfDrivingSetup?
  /// Whether a `selfdriving-setup` read has started and has not answered yet.
  @Published var selfDrivingSetupLoading = false
  /// Counts the requests that replace `selfDrivingSetup`, so the model drops the answer to an older request.
  var selfDrivingSetupRequests = 0
  /// Whether the Self-driving list keeps only the reports with one of the list's tags. The installed app saves it.
  @Published var selfDrivingFlagsOnly: Bool {
    didSet {
      if selfDrivingFlagsOnly != oldValue {
        viewSettingsStore?.set(selfDrivingFlagsOnly, forKey: Self.selfDrivingFlagsOnlyKey)
        filterReports()
      }
    }
  }
  /// The reports that the Self-driving list shows: with the flags filter on, only the reports with one of the list's
  /// tags. They keep sbd's `SelfDriving.sorted` order. A change to the list or to the filter sets them.
  private(set) var shownReports: [InboxReport] = []
  /// The report that the user last moved to in the Self-driving view, by id.
  @Published var reportFocus: String? {
    didSet { if let oldValue, oldValue != reportFocus { keptReports[oldValue] = nil } }
  }
  /// Counts moves in the Self-driving view. Each one scrolls to the current report.
  @Published var reportJumps = 0
  /// Each report's detail as `selfdriving-report` last answered it, or sbd's refusal, by report id.
  @Published var reportDetails: [String: Result<InboxReportDetail, APIError>] = [:]
  /// The reports whose detail read is on its way to sbd.
  var loadingReports: Set<String> = []
  /// The number of the last detail read that the app started for each report.
  var reportReads: [String: Int] = [:]
  /// Each report's action, by report id. A report with no entry has had no action since the app started. An entry
  /// outlives the focus, so focusing the report again keeps its action. A started session's entry goes once the app
  /// has listed the session and the session leaves the list.
  @Published var reportActions: [String: ReportAction] = [:]
  /// The report of each action that is on its way, done, or failed, by report id. The detail pane keeps showing it
  /// after a list refresh drops it, until the user focuses another report.
  var keptReports: [String: InboxReport] = [:]
  /// The project that the user picked for a report's Start, by report id. nil inside picks No Group. A report with no
  /// entry starts in `reportGroup`'s default.
  @Published var reportGroupPicks: [String: String?] = [:]
  /// Where the last start of each report went, by report id. A takeover goes there again. A start on this Mac that
  /// names no folder keeps an earlier folder and drops a devbox. A refused start on this Mac drops the folder.
  var reportTargets: [String: StartTarget] = [:]
  /// The report whose Take Over confirmation is on screen.
  @Published var confirmingTakeover: InboxReport?
  /// The work item sources, their lists, and what the user picked in their tabs.
  @Published var work = WorkItemsState()
  @Published var extensions = ExtensionsState()
  /// Counts the requests about the extensions. It isn't published, because no view reads it.
  var extensionRequests = ExtensionRequests()
  /// Counts moves in the work item lists. Each one scrolls to the current item.
  @Published var itemJumps = 0
  /// The issues whose Start is on its way to sbd.
  @Published var startingIssues: Set<String> = []
  /// sbd's refusal of the last Start, by issue id. The issue's pane shows it.
  @Published var issueErrors: [String: String] = [:]
  /// The session that the last Start made, while the Issues view's notice offers to open it.
  @Published var startedIssue: StartedIssue?
  /// The group that the user picked for an issue's Start, by issue id. nil inside picks No Group. An issue with no
  /// entry starts in `KnownRepos.preferredGroup`.
  @Published var issueGroupPicks: [String: String?] = [:]
  /// The offered repositories that the user unchecked. The Issues view's empty state and Settings ▸ Issues share it.
  @Published var uncheckedIssueRepos: Set<String> = []
  /// The tab that the Settings window shows.
  @Published var settingsTab: SettingsTab = .general
  /// Whether the Settings window is on screen.
  @Published var settingsShown = false {
    didSet { if oldValue, !settingsShown { closeSettingsReviews() } }
  }
  /// The extension that the user last chose in Settings ▸ Extensions, by id. nil before the first choice.
  @Published var extensionInSettings: String?
  /// This Mac's live cap, as sbd last answered it, or nil before the Settings window reads it.
  @Published var liveLimit: LiveLimit?
  /// Whether new sessions start in auto mode, as sbd last answered it, or nil before the Settings window reads it.
  @Published var defaultAutoMode: Bool?
  /// Whether new sessions open a shell, as sbd last answered it, or nil before the Settings window reads it.
  @Published var openShellByDefault: Bool?
  /// How many days a session stays Done before sbd removes it, and sbd's last sweep, as sbd last answered them, or
  /// nil before the Settings window reads them.
  @Published var autoRemove: AutoRemoveStatus?
  /// Whether sbd removes the worktree of a session that is marked Done, as sbd last answered it, or nil before the
  /// Settings window reads it and while sbd can't read it.
  @Published var doneWorktrees: DoneWorktreeStatus?
  /// Why sbd refused the last read of `doneWorktrees`, or nil when it answered.
  @Published var doneWorktreesError: String?
  /// sbd's refusal of the last change in Settings ▸ General. The tab shows it instead of the main window's banner.
  @Published var settingsError: String?
  /// Where sbd learns of PR changes, for the GitHub row of Settings ▸ General.
  @Published var prSources: PRUpdatesRow.Read = .loading
  /// Whether a read of sbd's sources runs.
  var prSourcesLoading = false
  /// `sources` waits for sbd's GitHub poll to finish, which can take seconds. Its reads therefore run apart from the
  /// session list and the Settings writes.
  let sourcesWork = DispatchQueue(label: "switchboard.sources")
  /// The Settings ▸ General writes that sbd hasn't answered yet, by op. A reply applies only when no newer write of
  /// its op is pending, so an older answer doesn't undo a newer click.
  var pendingSettingWrites: [String: Int] = [:]
  /// The loop that the user last moved to in the Loops view, by schedule id.
  @Published var loopFocus: String?
  /// Counts moves in the Loops view. Each one scrolls to the current loop.
  @Published var loopJumps = 0
  /// The Loops view's order. The installed app saves it in its view settings.
  @Published var loopSort: LoopSort {
    didSet { if loopSort != oldValue { viewSettingsStore?.set(loopSort.rawValue, forKey: Self.loopSortKey) } }
  }
  /// The session whose loops the Loops view lists, by id. Nil lists every shown session's loops.
  @Published var loopSessionFilter: String?
  /// The Operator's work, newest first, as the Loops view's Background Activity lists it.
  @Published var backgroundActivity: [BackgroundActivity.Entry] = []
  /// Plan proposals whose Apply or Reject is on its way to sbd. Applying
  /// writes to GitHub, so their buttons stay off until sbd replies.
  @Published var answeringProposals: Set<String> = []
  /// The Claude accounts, read with the follow-ups.
  @Published var accounts: [AccountInfo] = []
  /// Each account's last usage reading.
  @Published var usage: [AccountUsage] = []
  /// Whether sbd's GitHub poll keeps up. The window shows a banner for each of its lines.
  @Published var pollHealth = PollHealth()
  /// A switch of the active account that waits for the user to say whether
  /// the sessions on the other accounts move too.
  @Published var switchingAccount: AccountSwitch?
  /// A move of one session to another account that waits for the user to confirm it.
  @Published var confirmingAccountMove: SessionAccountMove?
  @Published var showingAccounts = false
  @Published var showingYou = false
  @Published var showingExtensions = false {
    didSet { if showingExtensions, extensions.hasUnseenProblem { extensions.markProblemsSeen() } }
  }
  /// The sessions that could move to the active account, read when the
  /// account menu opens.
  @Published var movable: AccountMove?
  /// What the user picked or typed on each open card, by card id. The Inbox
  /// and the session view show the same draft. `messageDrafts` holds the text.
  private var drafts: [Int64: CardView.Draft] = [:]
  /// What the user typed in each message field and has not sent.
  private let messageDrafts: MessageDrafts
  /// What the user typed in each session's "Add a note" field and has not added, by session id.
  private var noteDrafts: [String: NoteDraft] = [:]
  /// What the user typed and sbd hasn't accepted, in the fields that nothing shows now.
  @Published private(set) var keptDrafts: [KeptDraft] = []

  private let client: Client
  /// Sends one request to sbd. Tests replace it.
  lazy var send: @Sendable (String, [String: JSON]) throws -> JSON = { [client = self.client] op, args in
    try client.call(op, args, timeout: 300)
  }
  /// Reads the list of sessions from sbd. Tests replace it.
  lazy var readSessions: @Sendable () throws -> [SessionSummary] = { [client = self.client] in try client.sessions() }
  /// Sends one request to sbd that a cancel can end. Tests replace it.
  lazy var sendCancellable: @Sendable (String, [String: JSON], CallCancel) throws -> JSON = {
    [client = self.client] op, args, cancel in
    try client.call(op, args, timeout: 300, cancel: cancel)
  }
  /// Sends one request to sbd as the app quits. It gives up after 1 s, so a busy sbd can't hold the quit. Tests
  /// replace it.
  lazy var sendAtQuit: @Sendable (String, [String: JSON]) throws -> JSON = { [client = self.client] op, args in
    try client.call(op, args, timeout: 1)
  }
  /// The undo manager that Edit > Undo reads for the session menu's actions. Tests replace it.
  var actionUndoManager: () -> UndoManager? = { NSApp.keyWindow?.undoManager ?? NSApp.mainWindow?.undoManager }
  /// Posts the notification that a session needs the user. Tests replace it.
  lazy var notifier: @MainActor (SessionSummary) -> Void = { [weak self] s in self?.notify(s) }
  /// Removes the delivered notifications of the sessions with these ids. Tests replace it.
  var unnotifier: @MainActor (Set<String>) -> Void = { ids in BoardModel.removeNotifications(of: ids) }
  /// Sends a quick ask to sbd. Tests replace it.
  lazy var ask: @Sendable (String, CallCancel) throws -> JSON = { [client = self.client] question, cancel in
    try client.call("quick-ask", ["question": .string(question)], timeout: QuickAsk.clientTimeout, cancel: cancel)
  }
  let quickAskRunner = AskRunner(label: "switchboard.quick-ask")
  /// Sends an `explain` request to sbd. Tests replace it.
  lazy var explainCall: @Sendable ([String: JSON], CallCancel) throws -> JSON = { [client = self.client] args, cancel in
    try client.call("explain", args, timeout: Explain.clientTimeout, cancel: cancel)
  }
  /// The clipboard's text. Tests replace it.
  var clipboardText: () -> String? = { NSPasteboard.general.string(forType: .string) }
  let explainRunner = AskRunner(label: "switchboard.explain")
  /// Polls run apart from actions, because an action such as `open` or `new`
  /// can take seconds.
  private let poller = DispatchQueue(label: "switchboard.poll")
  /// Issue reads and Starts, which wait on GitHub, gh, or git. They run here so the session list and other
  /// actions do not wait behind them.
  let issueWork = DispatchQueue(label: "switchboard.issues", attributes: .concurrent)
  /// Work item reads, actions, and Starts, which wait on a source's tracker or on git.
  let itemWork = DispatchQueue(label: "switchboard.items", attributes: .concurrent)
  /// Reads, previews, and installs of extensions, which wait on GitHub.
  let extensionWork = DispatchQueue(label: "switchboard.extensions", attributes: .concurrent)
  /// Every change of an installed extension except an install. The queue is serial, so the user's last change is also
  /// sbd's last one.
  lazy var extensionChanges = DispatchQueue(label: "switchboard.extensions.changes", target: extensionWork)
  /// Self-driving list reads and Runs, which wait on PostHog. A Run can take about 70 s, so they run apart from
  /// `worker` and from each other.
  let selfDrivingWork = DispatchQueue(label: "switchboard.selfdriving", attributes: .concurrent)
  /// Report detail reads. The queue is serial, so two reads of one report answer in the order the user asked for them.
  let reportWork = DispatchQueue(label: "switchboard.selfdriving-report")
  /// Item-context and reply reads, which can take seconds for a long or remote transcript. They run apart from the
  /// poll. The queue is serial, so two reads for one session answer in the order the user asked for them.
  private let contextWork = DispatchQueue(label: "switchboard.context")
  let worker = DispatchQueue(label: "switchboard.actions")
  /// Keeps the order of the actions on `worker` while a slow one, such as a Resume, runs apart from it.
  private lazy var actionOrder = ActionOrder(worker: worker)
  /// Host reads run apart from `worker`, so a slow action doesn't delay the New Session sheet's hosts.
  private let hostsWork = DispatchQueue(label: "switchboard.hosts")
  /// The You panel's stats reads. A stats read waits on GitHub for seconds, so it runs apart from `worker`.
  let youWork = DispatchQueue(label: "switchboard.you")
  /// The profile's reads and saves. sbd answers them at once, so they don't wait behind a stats read on `youWork`.
  let profileWork = DispatchQueue(label: "switchboard.you.profile")
  /// Undo's `rm-cancel` must reach sbd before the removals' `notBefore`, so it does not wait behind an action
  /// on `worker`.
  let undos = DispatchQueue(label: "switchboard.undo")
  /// Actions that can wait minutes on another service, such as a merge, which waits on gh for up to 120 s.
  /// They run apart from other actions and from each other.
  let slowWork = DispatchQueue(label: "switchboard.slow", attributes: .concurrent)
  /// A plan apply waits for sbd's GitHub poll and then writes to GitHub, so
  /// it runs apart from other actions too. An artifact attach runs here because
  /// it can wait for the group's chat to start.
  private let planWrites = DispatchQueue(label: "switchboard.plan-writes", attributes: .concurrent)
  /// `type-held` requests. Each can wait seconds for claude's screen, so they run apart from `worker` and from each
  /// other.
  let heldWork = DispatchQueue(label: "switchboard.held-input", attributes: .concurrent)
  private var timer: Timer?
  /// Whether Switchboard is the active app. A chat's replies count as read only while it is. Tests replace it.
  var isAppActive: () -> Bool = { NSApp?.isActive ?? false }
  /// Whether the main window is open. The app can be active with only its Settings window open.
  var showsMainWindow: () -> Bool = { NSApp?.switchboardWindow != nil }
  /// The last `chat-read` sent, so each refresh doesn't send it again.
  var lastChatRead: (session: String, replies: Int)?
  /// The session that the user looks at now. Only `BoardModel+Brief` changes it.
  var look: SessionLook?
  /// Each session as the last refresh listed it.
  private var lastSeen: [String: SessionSummary] = [:]
  /// The session that `create` or `openManager` selected before a refresh
  /// listed it.
  private(set) var pendingSelection: String?
  /// The link target that `focus` named before a refresh listed its session,
  /// the successful refreshes that have not listed it, and the selection when
  /// it started. It waits for `focusRefreshLimit` refreshes. Selecting another
  /// session ends it.
  private var focusWait: (target: SessionLink.Target, misses: Int, selection: String?)?
  var pendingFocus: SessionLink.Target? { focusWait?.target }
  private static let focusRefreshLimit = 3
  private var loaded = false
  private(set) var followupsRead = Date.distantPast
  /// Whether the next refresh reads `followup-ls` and the other lists that it reads every 5 s.
  var followupsDue: Bool { Date().timeIntervalSince(followupsRead) >= 5 }
  /// sbd reads the usage every few minutes, so the app asks once a minute.
  private var usageRead = Date.distantPast
  private var pollHealthRead = Date.distantPast

  /// Whether `seconds` have passed since `last`. When they have, `last` becomes now.
  private static func due(_ last: inout Date, every seconds: TimeInterval) -> Bool {
    guard Date().timeIntervalSince(last) >= seconds else { return false }
    last = Date()
    return true
  }

  static let orgFilterKey = "orgFilter"
  static let groupFilterKey = "groupFilter"
  static let hidesBacklogKey = "issuesHideBacklog"
  static let loopSortKey = "loopsSort"
  static let selfDrivingFlagsOnlyKey = "selfDrivingFlagsOnly"
  /// Where the org filter, the group filter, and the other saved view settings are saved. It is nil outside the
  /// installed app, so a debug or test run never saves a setting that changes a later run.
  private let viewSettingsStore: UserDefaults?

  /// Takes the client so that tests can't reach the user's sbd by default.
  /// Without `draftsFolder`, the message drafts last only while the model does.
  /// Each filter starts from `viewSettingsStore` when it holds one, else from `orgFilter` or `groupFilter`.
  init(
    client: Client, draftsFolder: String? = nil, viewSettingsStore: UserDefaults? = nil,
    orgFilter: OrgFilter = OrgFilter(), groupFilter: GroupFilter = GroupFilter()
  ) {
    self.client = client
    references = ReferenceStore()
    messageDrafts = MessageDrafts(folder: draftsFolder)
    self.viewSettingsStore = viewSettingsStore
    filter = SessionFilter(
      org: viewSettingsStore?.stringArray(forKey: Self.orgFilterKey).map { OrgFilter(keys: $0) } ?? orgFilter,
      group: viewSettingsStore?.stringArray(forKey: Self.groupFilterKey).map { GroupFilter(keys: $0) } ?? groupFilter)
    hidesBacklog = viewSettingsStore?.bool(forKey: Self.hidesBacklogKey) ?? false
    // `bool(forKey:)` reads a missing key as false, and the filter starts on.
    selfDrivingFlagsOnly = viewSettingsStore?.object(forKey: Self.selfDrivingFlagsOnlyKey) as? Bool ?? true
    loopSort = viewSettingsStore?.string(forKey: Self.loopSortKey).flatMap(LoopSort.init) ?? .status
    makeHoverCards()
  }

  /// Clears a selection that the filter hides or the removal job holds, drops those sessions from the
  /// multi-selection, closes the hover card of a session that is no longer shown, and counts the shown sessions
  /// in the Dock badge. The current history entry follows what the window shows, because a refresh can change
  /// the Inbox's first item.
  private func clearHiddenSelectionAndUpdateBadge() {
    let listed = shownIDs
    // A refresh that moves the Inbox off the item that an action answered last adds an entry, so Back returns to
    // the item. The app made the move, so activity logs it as its own.
    let leftAnswered = inboxAnsweredLast.map { $0 != currentInboxItem } ?? false
    withNavVia(leftAnswered ? "auto" : nil) {
      navigate(leftAnswered ? .push : .replace) {
        // Clearing `selection` ends the multi-selection and can show the Board, so both are read first.
        var multi = multiSelection.intersection(listed)
        let onBoard = visibleView == .board
        if let id = selection, id != pendingSelection, !listed.contains(id) { selection = nil }
        // The refresh can list a new conversation, which moves the window from Sessions to Chats and
        // leaves the highlighted rows behind.
        if let selected { multi = multi.filter { summary($0).map(SessionList.init) == SessionList(selected) } }
        keepMultiSelection(multi, onBoard: onBoard)
      }
    }
    hoverCard?.sessionsChanged(shown: listed)
    if NSApp != nil { NSApp.dockTile.badgeLabel = needsUser.isEmpty ? nil : "\(needsUser.count)" }
  }

  /// Changes the session before sbd lists the change.
  func update(_ id: String, _ change: (inout SessionSummary) -> Void) {
    for i in allSessions.indices where allSessions[i].id == id { change(&allSessions[i]) }
    for i in allFollowups.indices where allFollowups[i].id == id { change(&allFollowups[i]) }
  }

  /// The sessions and the follow-ups that wait to start, whatever the org
  /// filter says. A follow-up whose trigger fired is in both lists until it
  /// starts. A follow-up that started since the last read of follow-ups is in
  /// both lists for up to 5 s. The board shows the copy from `ls`.
  var allBoard: [SessionSummary] {
    let ids = Set(allSessions.map(\.id))
    return allSessions + allFollowups.filter { !ids.contains($0.id) }
  }

  /// `allBoard` without the sessions that sbd's removal job holds.
  var listedBoard: [SessionSummary] { allBoard.filter { !$0.isBeingRemoved } }

  /// The ids of the sessions and follow-ups that the filter shows.
  var shownIDs: Set<String> { Set(board.map(\.id)) }

  /// The ids that Delete All may remove. Under an org filter, a session whose org sbd hasn't read yet shows but
  /// isn't removable, because its org may be one that the filter hides. Under a group filter, no session is
  /// removable before sbd's first `group-ls` answer, because a session's group may be one that sbd deleted.
  var removableIDs: Set<String> {
    let filter = filter
    return Set(listedBoard.filter(filter.surelyShows).map(\.id))
  }

  /// The org filter's menu rows, counted over the sessions that the group filter shows and the removal job does
  /// not hold. A row's count is then how many sessions checking it adds.
  var orgEntries: [FilterEntry] {
    orgFilter.entries(listedBoard.filter(filter.groupShows))
  }

  /// The group filter's menu rows, counted over the sessions that the org filter shows and the removal job does
  /// not hold.
  var groupEntries: [FilterEntry] {
    groupFilter.entries(listedBoard.filter(orgFilter.shows), groups: groups, known: filter.knownGroups)
  }

  /// The groups that the Board shows: the ones that the group filter selects, and under an org filter, only
  /// those that are empty or have a member that the filter shows.
  var shownGroups: [GroupSummary] {
    let filter = filter
    guard !filter.isAll else { return groups }
    let shown = filter.org.isAll ? [] : shownIDs
    return groups.filter { g in
      (filter.group.isAll || filter.group.keys.contains(g.id))
        && (filter.org.isAll || g.sessions.isEmpty || g.sessions.contains(where: shown.contains))
    }
  }

  /// True when the filters hide every work session that sbd lists. The Manager always shows, so only work
  /// sessions count.
  var filterHidesAllWork: Bool {
    !filter.isAll && workBoard.isEmpty && listedBoard.contains { $0.kind == .work }
  }

  /// Sets both filters to show every session.
  func showAll() {
    filter = SessionFilter(knownGroups: filter.knownGroups)
  }

  /// Takes sbd's `group-ls` answer. A selected group that the answer lacks leaves the filter, unless the user
  /// just made it and no answer has listed it yet. The filter widens to keep the selected session in sight when
  /// the answer moves it out of the selected groups, as a merge or a delete does.
  func applyGroups(_ listed: [GroupSummary]) {
    if groups != listed { groups = listed }
    let next = filter(after: listed, sessions: allBoard)
    let ids = Set(listed.map(\.id))
    unlistedNewGroups = unlistedNewGroups.filter { !ids.contains($0.key) && $0.value > 1 }.mapValues { $0 - 1 }
    if next != filter { filter = next }
  }

  /// The filter once it takes sbd's `group-ls` answer `listed`, widened to keep the selected session in sight
  /// as `sessions` lists it. A session that the removal job holds never widens it.
  func filter(after listed: [GroupSummary], sessions: [SessionSummary]) -> SessionFilter {
    let ids = Set(listed.map(\.id))
    var next = filter
    next.knownGroups = ids
    next.group = filter.group.pruned(known: ids.union(unlistedNewGroups.keys))
    if let id = selection, let s = sessions.first(where: { $0.id == id && !$0.isBeingRemoved }) {
      next = widened(next, toShow: s)
    }
    return next
  }

  /// Adds the group that sbd's answer names to a group filter that is on, so the group that the user just made
  /// stays in sight.
  func showAnsweredGroup(_ answer: JSON) {
    guard !groupFilter.isAll, let id = answer["id"]?.string else { return }
    if filter.knownGroups?.contains(id) != true { unlistedNewGroups[id] = 2 }
    groupFilter.insert(id)
  }

  /// The group suggestions whose sessions the filter all shows, so accepting
  /// one never moves a hidden session.
  var shownSuggestions: [GroupSuggestion] {
    guard !filter.isAll else { return suggestions }
    let shown = shownIDs
    return suggestions.filter { $0.sessions.allSatisfy(shown.contains) }
  }

  /// How many sessions and follow-ups the filter hides.
  var hiddenCount: Int { listedBoard.count - board.count }
  /// How many hidden sessions would be in the Inbox.
  var hiddenNeedingYou: Int { listedBoard.filter(Triage.needsYou).count - board.filter(Triage.needsYou).count }

  /// Changes the filter to show the session when it hides it, so a session
  /// that the app opens never stays out of sight.
  func showHidden(_ id: String) {
    // An insert of a key that the filter already holds still publishes. `apply` calls this every second.
    guard let s = listedBoard.first(where: { $0.id == id }) else { return }
    let next = widened(filter, toShow: s)
    if next != filter { filter = next }
  }

  /// `filter` with the keys added that it needs to show the listed session `id`.
  private func widened(_ filter: SessionFilter, toShow s: SessionSummary) -> SessionFilter {
    guard !filter.isAll, !filter.shows(s) else { return filter }
    var next = filter
    if !filter.org.shows(s), let key = OrgFilter.key(of: s) { next.org.insert(key) }
    if !filter.groupShows(s), let key = filter.groupKey(of: s) { next.group.insert(key) }
    return next
  }

  /// The Manager and a group chat count only while a prompt blocks them. The rail marks Chats while one waits.
  var needsUser: [SessionSummary] { sessions.filter(Triage.needsYou) }

  /// The Manager conversations and group chats that the Chats list lists, newest activity first.
  /// The group filter hides the chats of a hidden group.
  var sidebarConversations: [SessionSummary] {
    sessions.filter(\.kind.isUserConversation).sorted(by: Manager.newestFirst)
  }

  /// The operator. It reads every listed session, because the filter can hide the operator.
  var operatorSession: SessionSummary? { Self.keptSession(.operator, in: allSessions) }

  /// The session of `kind`, a kind that sbd keeps one of, among `sessions`, or nil before sbd first creates it. With
  /// more than one, it is the oldest, as in sbd.
  static func keptSession(_ kind: SessionKind, in sessions: [SessionSummary]) -> SessionSummary? {
    sessions.filter { !$0.isBeingRemoved && $0.kind == kind }.min {
      ($0.created ?? 0, $0.id) < ($1.created ?? 0, $1.id)
    }
  }

  /// A section of sessions in the Sessions list, each one followed by its children.
  struct SidebarGroup: Identifiable {
    enum Key: Hashable {
      case state(AttentionState)
      /// The paused sessions that show no state of their own, as `SessionSummary.inPausedGroup` says.
      case paused

      var title: String {
        switch self {
        case .state(let state): state.title
        case .paused: "Paused"
        }
      }

      /// The section that lists the work session.
      init(_ session: SessionSummary) { self = session.inPausedGroup ? .paused : .state(session.state) }

      /// Every section in the Sessions list's order: the states, with Paused before Done.
      static let ordered: [Key] = AttentionState.allCases.flatMap { state -> [Key] in
        state == .done ? [.paused, .state(state)] : [.state(state)]
      }
    }

    var key: Key
    var rows: [SessionTree.Row]
    var id: Key { key }
  }

  /// The board without the Manager and the group chats, which belong to no
  /// group. The Manager has its own row in Chats. A group's Board row opens its chat.
  var workBoard: [SessionSummary] { board.filter { $0.kind == .work } }

  /// The group's most recent conversation, or nil before its first start.
  func chat(of group: String) -> SessionSummary? { Self.chat(of: group, in: allSessions) }

  /// The group's conversations in sbd's order. It reads every listed session, because the group filter can hide a
  /// chat.
  func chats(of group: String) -> [SessionSummary] { Self.chats(of: group, in: allSessions) }

  /// The group's chats in `sessions` in `Chat.Order`, as sbd orders them. It leaves out a chat that sbd is removing.
  static func chats(of group: String, in sessions: [SessionSummary]) -> [SessionSummary] {
    sessions.filter { isChat($0, of: group) }.sorted { Chat.Order($0) < Chat.Order($1) }
  }

  /// The first chat of `chats(of:in:)`.
  static func chat(of group: String, in sessions: [SessionSummary]) -> SessionSummary? {
    sessions.lazy.filter { isChat($0, of: group) }.min { Chat.Order($0) < Chat.Order($1) }
  }

  private static func isChat(_ s: SessionSummary, of group: String) -> Bool {
    !s.isBeingRemoved && s.kind == .chat && s.chat == group
  }

  /// The current name of the group that the chat manages, or nil for any other session.
  private func groupName(of s: SessionSummary) -> String? {
    guard let group = s.chat else { return nil }
    return groups.first { $0.id == group }?.name
  }

  /// The title of the session's row in the Chats list: the chat's group and name for a group
  /// chat, else the session's name.
  func conversationTitle(_ s: SessionSummary) -> String { s.kind == .chat ? inboxName(s) : s.name }

  /// How the Inbox, the menu bar, and a notification name the session.
  func inboxName(_ s: SessionSummary) -> String { Triage.inboxName(s, groupName: groupName(of: s)) }

  /// The Sessions list's groups, in the order of `SidebarGroup.Key.ordered`, without empty ones. The Manager is in
  /// Chats, so a session it started is top level, like one with no parent. A session whose parent is another session nests under
  /// that parent while both are in the same group. It lists only the work sessions that `sidebarQuery` matches.
  var sidebarGroups: [SidebarGroup] { Self.sidebarGroups(sidebarSessions) }

  /// `listed` grouped as the Sessions list groups its rows.
  static func sidebarGroups(_ listed: [SessionSummary]) -> [SidebarGroup] {
    let groups = Dictionary(grouping: listed, by: SidebarGroup.Key.init)
    return SidebarGroup.Key.ordered.compactMap { key in
      groups[key].map { SidebarGroup(key: key, rows: SessionTree.rows($0)) }
    }
  }

  /// The work sessions that `sidebarQuery` matches, in `workBoard` order. A blank query matches every one.
  private var sidebarSessions: [SessionSummary] {
    let listed = workBoard
    guard !sidebarQuery.allSatisfy(\.isWhitespace) else { return listed }
    let matched = Set(SessionSearch.rank(listed, query: sidebarQuery).map(\.id))
    return listed.filter { matched.contains($0.id) }
  }

  /// True when the Sessions list's search field hides every work session that the filters show.
  var sidebarQueryHidesAll: Bool { !workBoard.isEmpty && sidebarSessions.isEmpty }

  /// True when the filters show `session` but the Sessions list's search field hides its row.
  func sidebarQueryHides(_ session: SessionSummary) -> Bool {
    workBoard.contains { $0.id == session.id } && !sidebarSessions.contains { $0.id == session.id }
  }

  var triage: [SessionSummary] { Triage.order(sessions) }

  /// The count that the rail shows on `view`'s item.
  func viewCount(_ view: MainView, now: Int64) -> Int {
    switch view {
    case .inbox: triage.count
    case .sessions, .board, .chats: 0
    case .issues: issueCount
    case .loops: loopAttentionCount(now: now)
    case .selfDriving: shownReports.count
    case .source(let id): itemSource(id)?.count ?? 0
    }
  }

  private func filterReports() {
    if let list = selfDrivingList, selfDrivingFlagsOnly {
      shownReports = list.reports.filter { SelfDriving.matches($0.tags, tags: list.tags) }
    } else {
      shownReports = selfDrivingList?.reports ?? []
    }
  }

  /// The tabs that the rail and the View menu offer, in rail order. Self-driving shows only while sbd's last
  /// `selfdriving` answer shows it. The sources come last, so the built-in views keep their number keys.
  var tabs: [TabDescriptor] {
    let showsSelfDriving = selfDrivingList?.shown == true
    return TabDescriptor.withShortcuts(
      MainView.allCases.filter { $0 != .selfDriving || showsSelfDriving }.map { TabDescriptor($0) } + sourceTabs)
  }

  /// The tab of `view`. A view that the rail doesn't offer gets a tab without a shortcut.
  func tab(_ view: MainView) -> TabDescriptor {
    tabs.first { $0.view == view } ?? TabDescriptor(view)
  }

  /// The main views of `tabs`.
  var shownMainViews: [MainView] { tabs.map(\.view) }

  /// The repo label of each session in the Sessions list. The Inbox uses the same
  /// labels. A session therefore shows the same repo in both lists.
  var repoLabels: [String: String] { RepoLabels.labels(board) }

  /// The sessions and the follow-ups that wait to start, as the filter shows them.
  var board: [SessionSummary] { listedBoard.filter(filter.shows) }

  /// The selected session or follow-up while `board` holds it. Many views read it on each refresh, so it doesn't build
  /// the board.
  var selected: SessionSummary? {
    summary(selection).flatMap { !$0.isBeingRemoved && filter.shows($0) ? $0 : nil }
  }

  /// True while there are no work sessions and sbd answers. It is false when the filters or the search field hide
  /// every work session, because the Sessions list then says so instead.
  var sessionsListIsEmpty: Bool { workBoard.isEmpty && unreachable == nil && !filterHidesAllWork }

  /// The main view while no session is selected, else nil.
  var visibleView: MainView? { selection == nil ? mainView : nil }

  func start() {
    guard timer == nil else { return }
    hoverCard?.closeOnEvents()
    referenceCard?.closeOnEvents()
    if Bundle.main.bundleIdentifier != nil {
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }
    observeActivity()
    refresh()
    timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.refresh() }
    }
  }

  func refresh(followups: Bool = false) {
    let client = client
    let readFollowups = followups || followupsDue
    if readFollowups { followupsRead = Date() }
    let readUsage = Self.due(&usageRead, every: 60)
    let readPollHealth = Self.due(&pollHealthRead, every: 10)
    let readNotices = readFollowups || !removalNotices.isEmpty || allSessions.contains(where: \.isBeingRemoved)
    let readRemoved = takeRemovedRead()
    let page = readFollowups ? shownItems : nil
    let began = beginRefresh()
    let readSessions = readSessions
    poller.async {
      let (result, more) = Self.read(
        sessions: readSessions,
        followups: readFollowups ? { try client.call("followup-ls", as: [SessionSummary].self) } : nil)
      let accounts = readFollowups ? try? client.accounts() : nil
      let groups = try? client.call("group-ls", as: GroupList.self).groups
      let notices = readNotices ? try? client.call("removal-notices", as: [RemovalNotice].self) : nil
      let suggestions = readFollowups ? try? client.call("group-suggest", as: [GroupSuggestion].self) : nil
      let proposals = readFollowups ? try? client.call("plan-proposals", as: [PlanProposal].self) : nil
      let issues = readFollowups ? try? client.call("issues", as: IssueList.self) : nil
      let selfDriving = readFollowups ? try? client.call("selfdriving", as: SelfDrivingList.self) : nil
      let sourcesAskedAt = nowMs()
      let itemSources = readFollowups ? try? client.call("items-sources", as: [SourceDescriptor].self) : nil
      let itemRead = page.map { page in
        Result {
          try client.call("items", ["source": .string(page.source), "view": .string(page.view)], as: WorkItemList.self)
        }
      }
      let usage = readUsage ? try? client.usage() : nil
      let pollHealth = readPollHealth ? try? client.call("poll-health", as: PollHealth.self) : nil
      let removed = readRemoved ? try? client.call("removed-ls", as: [RemovedSession].self) : nil
      let activity = readFollowups ? try? client.call("activity", ["counts": false], as: ActivityStatus.self) : nil
      Task { @MainActor in
        if let activity { self.activityEnabled(activity.enabled) }
        self.flushActivity()
        if let accounts, self.accounts != accounts { self.accounts = accounts }
        if let suggestions, self.suggestions != suggestions { self.suggestions = suggestions }
        if let proposals, self.planProposals != proposals { self.planProposals = proposals }
        if let issues, self.issueList != issues { self.issueList = issues }
        if let selfDriving { self.apply(selfDrivingList: selfDriving) }
        if let itemSources { self.apply(itemSources: itemSources, askedAt: sourcesAskedAt) }
        if let page, let itemRead { self.apply(itemRead: itemRead, for: page) }
        if let usage, self.usage != usage { self.usage = usage }
        if let pollHealth, self.pollHealth != pollHealth { self.pollHealth = pollHealth }
        if let notices, self.removalNotices != notices { self.removalNotices = notices }
        self.apply(result, followups: more, groups: groups, removed: removed, readRemoved: readRemoved, began: began)
        self.noteFront()
      }
    }
  }

  /// Reads the follow-ups, then the sessions. sbd moves a follow-up from
  /// `followup-ls` to `ls` in one step, so this order lists it in at least one
  /// of the two.
  nonisolated static func read(
    sessions: () throws -> [SessionSummary], followups: (() throws -> [SessionSummary])?
  ) -> (Result<[SessionSummary], Error>, [SessionSummary]?) {
    let more = followups.flatMap { try? $0() }
    return (Result { try sessions() }, more)
  }

  /// Whether two lists differ only in the `lastActivity` of sessions other than Manager conversations and group
  /// chats. sbd bumps `lastActivity` on every hook event, and publishing for it would redraw every view each second.
  /// The hover card shows `lastActivity`, so a work session's "active" time can lag until another shown field
  /// changes. A conversation's `lastActivity` orders its group's chats and the Chats list, so a change to it
  /// counts.
  private func sameShown(_ a: [SessionSummary], _ b: [SessionSummary]) -> Bool {
    a.count == b.count
      && zip(a, b).allSatisfy { old, new in
        var old = old
        if !new.kind.isUserConversation { old.lastActivity = new.lastActivity }
        return old == new
      }
  }

  /// Drops the stored chat log of each session that has another conversation in `list` than at the refresh that last
  /// listed it. A `/clear` or a `/resume` gives the session another transcript, and a failed read of it would keep
  /// the previous transcript's messages. A session that one refresh leaves out keeps its conversation here while it
  /// holds a log.
  private func dropLogsOfReplacedConversations(_ list: [SessionSummary]) {
    var conversations = listedConversations.filter { chatLogs[$0.key] != nil }
    for s in list {
      if chatLogs[s.id] != nil, let old = conversations[s.id], old != s.claudeSessionId { chatLogs[s.id] = nil }
      conversations[s.id] = s.claudeSessionId
    }
    listedConversations = conversations
  }

  /// Returns whether this refresh reads `removed-ls`, and clears `readRemovedNext`.
  func takeRemovedRead() -> Bool {
    defer { readRemovedNext = false }
    return readRemovedNext
  }

  /// A nil `followups`, `groups`, or `removed` means the refresh did not read that list.
  /// `readRemoved` says whether it tried to read `removed-ls`. `began` is the number that `beginRefresh` gave the
  /// refresh, or nil for a refresh that begins now.
  func apply(
    _ result: Result<[SessionSummary], Error>, followups more: [SessionSummary]?, groups: [GroupSummary]? = nil,
    removed: [RemovedSession]? = nil, readRemoved: Bool = false, began: Int? = nil
  ) {
    if readRemoved, removed == nil || (try? result.get()) == nil { readRemovedNext = true }
    pruneTypedTails()
    switch result {
    case .success(let list):
      // Assigning a @Published property republishes even an equal value. A
      // refresh every second would redraw the views each time.
      if unreachable != nil {
        unreachable = nil
        // A New Session sheet that opened while sbd didn't answer gave up on its hosts.
        loadHosts()
      }
      if let more, allFollowups != more { allFollowups = more }
      // A session that this app's start made and `ls` doesn't list may be one that sbd removed before `ls` listed it.
      if !Set(allSessions.map(\.id)).union(startedReportSessions).isSubset(of: list.map(\.id)) {
        readRemovedNext = true
      }
      // Before the notifications, so that a body naming a session from this refresh resolves.
      updateSessionNames(list + allFollowups, removed: removed)
      // Only shown sessions notify. The last seen sessions cover every session.
      // Widening the filter later therefore sends nothing for a change that happened while the session was hidden.
      let filterAfter = groups.map { filter(after: $0, sessions: list) } ?? filter
      if loaded { sessionsToNotify(list, filter: filterAfter).forEach(notifier) }
      // A hidden session keeps its drafts.
      let open = Set(list.flatMap { $0.cards.map(\.id) })
      drafts = drafts.filter { open.contains($0.key) }
      // Before the prune, which drops the group keys.
      messageDrafts.moveGroupDrafts { BoardModel.chat(of: $0, in: list)?.id }
      messageDrafts.noteReplies(list, posting: postingDrafts)
      updateKeptDrafts(list)
      messageDrafts.prune(
        keeping: Set(list.map(MessageDrafts.key)).union(MessageDrafts.decisionKeys(list))
          .union(MessageDrafts.replyKeys(list)).union(MessageDrafts.operatorAnswerKeys(list))
          .union(MessageDrafts.cardKeys(list)).union(MessageDrafts.optionKeys(list))
          .union(keptDrafts.map(\.key)))
      let ids = Set(list.map(\.id))
      if decisionSteps.keys.contains(where: { !ids.contains($0) }) {
        decisionSteps = decisionSteps.filter { ids.contains($0.key) }
      }
      forgetStartsOfRemovedSessions(keeping: list, removed: removed)
      forgetItemSessions(keeping: list)
      dropStaleTerminalInserts(list)
      keepLostInput(list)
      dropStaleHeldInput(list, began: began ?? beginRefresh())
      dropLogsOfReplacedConversations(list)
      if !sameShown(allSessions, list) { allSessions = list }
      // After the new list, so that the filter change reads each session's group from the same poll as the groups.
      if let groups { applyGroups(groups) }
      // A filter change that hides the selection clears it in `filter.didSet`.
      // A selected session that is hidden here therefore had no known org until this refresh.
      if let id = selection { showHidden(id) }
      if let id = pendingSelection, allBoard.contains(where: { $0.id == id }) { pendingSelection = nil }
      resolvePendingFocus()
      clearHiddenSelectionAndUpdateBadge()
      // A follow-up that fires appears in `ls` as Needs you. The last seen sessions
      // include the follow-ups, so that change from Not started notifies.
      let seen = Dictionary(uniqueKeysWithValues: allBoard.map { ($0.id, $0) })
      let left = sessionsThatLeft(seen)
      if !left.isEmpty { unnotifier(left) }
      lastSeen = seen
      loaded = true
      markSelectedChatRead()
    case .failure(let error):
      let problem = "\(error)"
      if unreachable != problem { unreachable = problem }
    }
  }

  private func updateSessionNames(_ listed: [SessionSummary], removed: [RemovedSession]?) {
    let unchanged =
      removed == nil && listed.count == lastListed.count
      && zip(listed, lastListed).allSatisfy { $0.id == $1.id && $0.name == $1.name }
    if unchanged { return }
    lastListed = listed.map { ($0.id, $0.name) }
    let live = Dictionary(listed.map { ($0.id, $0.name) }) { first, _ in first }
    listedNames.merge(live) { _, new in new }
    for r in removed ?? [] { tombstones[r.id] = r.name }
    let names = SessionNames(live: live, removed: listedNames.merging(tombstones) { _, tombstone in tombstone })
    if sessionNames != names { sessionNames = names }
  }

  /// The shown sessions that just entered the Inbox. A chat can need the user
  /// before its item reaches the Inbox. This therefore compares each session
  /// with its place in the last refresh's Inbox, not with its last state.
  /// `filter` is the filter as it will be after this refresh, and defaults to the current one.
  func sessionsToNotify(_ list: [SessionSummary], filter: SessionFilter? = nil) -> [SessionSummary] {
    let filter = filter ?? self.filter
    return list.filter { s in
      guard Triage.needsYou(s), !s.isBeingRemoved, let last = lastSeen[s.id], !Triage.needsYou(last),
        filter.shows(s)
      else { return false }
      // A follow-up that starts passes through Needs you until its first
      // prompt. Only a follow-up that fired and is still unstarted notifies.
      return last.state != .notStarted || s.waitsToStart
    }
  }

  /// The sessions that needed the user in the last refresh and don't in `seen`. `seen` holds this refresh's sessions
  /// by id. Each of the sessions may have a notification that says it needs the user.
  func sessionsThatLeft(_ seen: [String: SessionSummary]) -> Set<String> {
    Set(
      lastSeen.values.filter { last in
        let stillNeedsYou = seen[last.id].map(Triage.needsYou) ?? false
        return Triage.needsYou(last) && !stillNeedsYou
      }.map(\.id))
  }

  /// The session's Inbox line, with names in place of ids. The menu bar and the notification both show it.
  func inboxLine(_ s: SessionSummary) -> String { sessionNames.replacingIDs(in: s.inboxTitle) }

  private func notify(_ s: SessionSummary) {
    guard Bundle.main.bundleIdentifier != nil else { return }
    let content = UNMutableNotificationContent()
    content.title = "\(inboxName(s)) needs you"
    content.body = inboxLine(s)
    content.userInfo = ["session": s.id]
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: s.id, content: content, trigger: nil))
  }

  private static func removeNotifications(of ids: Set<String>) {
    guard Bundle.main.bundleIdentifier != nil else { return }
    UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Array(ids))
  }

  /// The time that a request sends for `date`. The formatter writes whole seconds, the only form that
  /// `Wait.parseTime` reads.
  static func requestTime(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

  /// Runs a request off the main thread, then refreshes. Without `queue`, `ActionOrder` says which
  /// earlier actions it waits for. `finally` runs whether the request succeeds or fails. `failed` takes sbd's refusal in
  /// place of the window's error banner. An error that the request leaves in the banner goes away when the
  /// same action succeeds. `advance` moves the Inbox on after `then` when sbd accepts. A request that
  /// changes nothing the app lists passes false for `refreshes`.
  func perform(
    _ op: String, _ args: [String: JSON], on queue: DispatchQueue? = nil, then: ((JSON) -> Void)? = nil,
    failed: ((Error) -> Void)? = nil, finally: (() -> Void)? = nil, advance: InboxAdvance? = nil,
    place: ActionPlace? = nil, refreshes: Bool = true
  ) {
    let send = send
    let action = UserAction(op, args)
    let args = addingPlace(op, args, place)
    let request: @Sendable () -> Void = {
      let result = Result { try send(op, args) }
      Task { @MainActor in
        self.answeredAction = action
        defer { self.answeredAction = nil }
        switch result {
        case .success(let value):
          self.clearError(from: action)
          let advance = advance.flatMap { self.inboxAdvanceHolds($0) ? $0 : nil }
          then?(value)
          // `then` can empty the field that a kept draft shows, or change the item that shows a field.
          self.updateKeptDrafts()
          if let advance { self.advanceInbox(advance, record: .push) }
        case .failure(let error):
          self.recordError(op, error, session: args["session"]?.string)
          if let failed { failed(error) } else { self.actionError = "\(op): \(error)" }
        }
        finally?()
        if refreshes { self.refresh(followups: true) }
      }
    }
    if let queue { return queue.async(execute: request) }
    actionOrder.run(ActionOrder.Reach(op, args, sessions: allBoard), request)
  }

  /// Registers `handler` as the undo of an action named `name` on `actionUndoManager`. An answer from sbd arrives
  /// outside any event, so no undo group is open then. This opens one, because an undo manager that doesn't group
  /// by event refuses a registration outside a group. An undo or a redo has its own group open. The undo manager
  /// holds the model weakly.
  func registerUndo(named name: String, _ handler: @escaping @MainActor (BoardModel) -> Void) {
    guard let undo = actionUndoManager() else { return }
    let opens = undo.groupingLevel == 0
    if opens { undo.beginUndoGrouping() }
    undo.registerUndo(withTarget: self) { model in MainActor.assumeIsolated { handler(model) } }
    undo.setActionName(name)
    if opens { undo.endUndoGrouping() }
  }

  /// The account that new sessions without a parent use.
  var activeAccount: AccountInfo? { accounts.first(where: \.active) }

  /// The accounts that Settings offers as the account for new sessions. sbd's `account-use` takes only a Claude
  /// account, because its own claude calls run under the active account.
  var activeAccountChoices: [AccountInfo] { accounts.filter { $0.agent == .claude } }

  /// The active account's folder. It is the default folder until the accounts load.
  var activeAccountFolder: String { activeAccount?.folder ?? ClaudeAccount.defaultFolder }

  /// Closes the account menu and makes new sessions run under the account.
  /// When sessions on other accounts could move to it, this asks first.
  func useAccount(_ folder: String) {
    showingAccounts = false
    planMove(to: folder, afterSlowActions: true) { plan in
      if let plan, !plan.moved.isEmpty {
        self.switchingAccount = AccountSwitch(folder: folder, plan: plan, switches: true)
      } else {
        self.perform("account-use", ["account": .string(folder)])
      }
    }
  }

  /// The account that the account menu offers to move sessions to: the active
  /// one, when a session runs under another account. A signed-out account
  /// gets no offer, because a moved session's next resume would ask for /login.
  var moveTarget: AccountInfo? {
    guard let active = activeAccount, usage.first(where: { $0.folder == active.folder })?.signedOut != true,
      activeAccountChoices.contains(where: { !$0.active && $0.sessions > 0 })
    else { return nil }
    return active
  }

  /// Reads which stopped sessions on other accounts could move to `moveTarget`.
  func readMovable() {
    movable = nil
    guard let target = moveTarget else { return }
    planMove(to: target.folder) { self.movable = $0 }
  }

  /// sbd lists no session that a slow action holds, such as one that Clean Up keeps. With `afterSlowActions`, the read
  /// waits for every slow action and holds the actions after it, as the switch that follows it does. The account
  /// menu's read doesn't wait, so opening the menu holds no action.
  private func planMove(
    to folder: String, afterSlowActions: Bool = false, then: @escaping @MainActor (AccountMove?) -> Void
  ) {
    let send = send
    let read: @Sendable () -> Void = {
      let plan = try? JSONCoding.convert(
        send("account-move", ["account": .string(folder), "dryRun": .bool(true)]), to: AccountMove.self)
      Task { @MainActor in then(plan) }
    }
    if afterSlowActions { actionOrder.run(.any, read) } else { worker.async(execute: read) }
  }

  /// Asks sbd to read every account's usage now, so an account that has just
  /// signed in can be chosen without waiting for the next timed read.
  func rereadUsage() {
    let client = client
    DispatchQueue.global(qos: .userInitiated).async {
      guard let usage = try? client.usage(refresh: true) else { return }
      Task { @MainActor in if self.usage != usage { self.usage = usage } }
    }
  }

  /// Closes the account menu and asks whether to move the sessions in `plan`
  /// to the active account.
  func offerMove(_ plan: AccountMove) {
    showingAccounts = false
    switchingAccount = AccountSwitch(folder: plan.account, plan: plan, switches: false)
  }

  /// Makes the account the one for new sessions when the change switches,
  /// and with `move` moves the sessions whose claude is stopped to it.
  func confirmAccountSwitch(_ change: AccountSwitch, move: Bool) {
    switchingAccount = nil
    let moveSessions = { if move { self.perform("account-move", ["account": .string(change.folder)]) } }
    if change.switches {
      perform("account-use", ["account": .string(change.folder)]) { _ in moveSessions() }
    } else {
      moveSessions()
    }
  }

  /// Opens the most recent Manager conversation, or starts the first one, and
  /// selects it. With `new`, it starts a conversation, which its first prompt names.
  func openManager(new: Bool = false) {
    performAndSelect("manager", new ? ["new": true] : [:])
  }

  /// Selects Follow-through, the background session, to show its transcript. sbd creates it when none exists, and
  /// resumes a stopped one.
  func openFollowThrough() {
    performAndSelect("operator", [:])
  }

  /// Starts another conversation in the group and selects it.
  func newChat(_ group: String) {
    performAndSelect("chat", ["group": .string(group), "new": true])
  }

  /// Renames the session. sbd refuses an empty name, so a name of only white space sends nothing.
  func rename(_ id: String, to name: String) {
    let name = name.trimmed
    guard !name.isEmpty else { return }
    perform("rename", ["session": .string(id), "name": .string(name)])
  }

  /// Selects the group's most recent conversation. The first time, it starts the chat. A chat
  /// that exists resumes only when the user sends it a message or shows its terminal.
  func openChat(_ group: String) {
    if let chat = chat(of: group) {
      clearError(from: UserAction("chat", ["group": .string(group)]))
      openArchive(of: chat)
      selection = chat.id
      return
    }
    performAndSelect("chat", ["group": .string(group)])
  }

  /// Selects a session that sbd just made, which the next refresh lists.
  func selectUnlisted(_ id: String) {
    navigate {
      pendingSelection = id
      selection = id
    }
  }

  /// Sends `op` and selects the session whose id its answer holds.
  /// `then` runs with the id after the selection.
  func performAndSelect(_ op: String, _ args: [String: JSON], then: ((String) -> Void)? = nil) {
    // The selection lands after sbd answers, when the command that started the navigation has returned.
    let via = activity.navVia
    perform(op, args) { value in
      guard let id = value["id"]?.string else { return }
      self.withNavVia(via) { self.selectUnlisted(id) }
      then?(id)
    }
  }

  /// Starts the session's shell pane, or ends it. sbd keeps a closed shell closed until this opens it.
  func setShellOpen(_ id: String, _ open: Bool) {
    perform("shell", ["session": .string(id), "open": .bool(open)])
  }
  func stop(_ id: String) { perform("stop", ["session": .string(id)]) }
  /// Resuming a pause whose reminder is due answers its Inbox item. A Resume of a stopped session doesn't. The end of
  /// a pause can put the session's item back in the Inbox at once, so sbd's reply counts as seen. A saved file that
  /// sbd couldn't put back shows as an error, because claude starts without it.
  func resume(_ id: String) {
    let due = sessions.first { $0.id == id }?.pauseDue != nil
    performOnce(
      id, in: \.resuming, "resume", ["session": .string(id)],
      then: { reply in
        self.storeLastSeen(id, reply: reply)
        guard let files = try? JSONCoding.convert(reply["returned_files"] ?? .null, to: ReturnedFiles.self),
          !files.kept.isEmpty
        else { return }
        var left = ReturnedFiles()
        left.kept = files.kept
        self.actionError = left.note
      },
      advance: inboxAdvance(for: id, finishes: due))
  }
  /// Starts claude in a stopped session after a key, a paste, or a click in its terminal. It sends `open`, not
  /// `resume`. sbd launches on `open` only while claude is stopped, so a wake before the summary shows claude starting
  /// does nothing. A second `resume` would fail with "already running". A hold that waits for `open` gets the answer,
  /// also when a click sent the request before the hold began. It gets a failure only when no other `open` of the
  /// session is in flight. `keepsQueue` leaves a start that already waits behind the live cap in its place. An `open`
  /// that goes ahead of the queue is sent while one that keeps the queue is in flight, because sbd does nothing for
  /// that one when the start already waits.
  func wake(_ id: String, keepsQueue: Bool = true) {
    guard !keepsQueue || !wakingAhead.contains(id) else { return }
    performOnce(
      id, in: keepsQueue ? \.waking : \.wakingAhead, "open",
      ["session": .string(id), "keepsQueue": .bool(keepsQueue)],
      then: { summary in
        self.actionError = nil
        self.heldOpened(queued: summary["queuedSince"]?.int.map(Int64.init), id)
      },
      failed: { error in
        guard self.held.inputs[id]?.isOpening == true else {
          self.actionError = "open: \(error)"
          return
        }
        // The hold waits for the answer of the other `open` while that one is in flight.
        guard !(keepsQueue ? self.wakingAhead : self.waking).contains(id) else { return }
        self.handleHeld(.openFailed("\(error)"), id)
      })
  }
  /// Starts a queued session now. When the live cap is full, sbd stops the
  /// lowest-priority idle session to make room. When the start still waits,
  /// the error banner shows why.
  func startNow(_ id: String) {
    performOnce(
      id, in: \.startingNow, "live-next", ["session": .string(id)],
      then: { result in
        guard let status = try? JSONCoding.convert(result, to: LiveStatus.self),
          let start = status.queued.first(where: { $0.session == id })
        else { return }
        self.actionError = "Start Now: \(start.reason ?? "the start still waits for a slot")"
      })
  }
  static let stopHelp =
    "Stop claude now. It resumes when you click or type in its terminal, send it a message, or open the session again."
  static let startNowHelp =
    "Start claude now. When the live cap is full, sbd stops the lowest-priority idle session to make room."
  func setDone(_ id: String, _ done: Bool) { perform("done", ["session": .string(id), "done": .bool(done)]) }
  /// Saves the description field's draft as the group's description, or clears it when the draft is blank. `opened`
  /// is the text that the field opened with. A draft that still matches it sends nothing, even when sbd's text
  /// changed while the field was open. The Board shows the new text before sbd answers. It returns false when it
  /// refuses the text, such as text over the length limit.
  @discardableResult
  func describeGroup(_ id: String, _ text: String, opened: String?) -> Bool {
    guard let index = groups.firstIndex(where: { $0.id == id }) else { return true }
    // An accepted draft that sends nothing must not clear sbd's refusal of an earlier one, so this check is its own
    // action.
    let check = UserAction("group-describe-check", ["group": .string(id)])
    let clean: String?
    do {
      clean = try SessionGroup.cleanDescription(text)
    } catch {
      showError("\(error)", from: check)
      return false
    }
    clearError(from: check)
    guard clean != opened else { return true }
    // sbd stores the app's text as approved.
    groups[index].describe(clean, by: .you, approved: true)
    if let clean {
      perform("group-describe", ["group": .string(id), "text": .string(clean), "by": .string(Author.you.rawValue)])
    } else {
      perform("group-describe", ["group": .string(id), "clear": true])
    }
    return true
  }

  /// The ids, in the given order, that `moveToGroup` would move to `group`: each names a work session on the
  /// Board that is not already in that lane. None qualify when sbd didn't list `group`.
  func movableIDs(_ ids: [String], to group: String?) -> [String] {
    let known = Set(groups.map(\.id))
    guard group.map(known.contains) ?? true else { return [] }
    let work = Dictionary(workBoard.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var seen = Set<String>()
    return ids.filter { id in
      guard let session = work[id], seen.insert(id).inserted else { return false }
      return BoardRows.group(of: session, known: known) != group
    }
  }

  /// Moves work sessions to a group, or to no group when `group` is nil, in one request. The Board shows the
  /// cards in their new lane before sbd answers. Only the ids that `movableIDs` returns move. It returns whether
  /// it sent the move.
  @discardableResult
  func moveToGroup(_ ids: [String], _ group: String?) -> Bool {
    let moving = movableIDs(ids, to: group)
    guard !moving.isEmpty else { return false }
    for id in moving { update(id) { $0.group = group } }
    for id in moving { showHidden(id) }
    var args: [String: JSON] = ["sessions": .array(moving.map { .string($0) })]
    if let group { args["group"] = .string(group) } else { args["ungrouped"] = true }
    perform("group-move", args)
    return true
  }
  /// Sets the account that the group's sessions run under, or clears it when
  /// `folder` is nil.
  func setGroupAccount(_ id: String, _ folder: String?) {
    if let folder {
      perform("group-account", ["group": .string(id), "account": .string(folder)])
    } else {
      perform("group-account", ["group": .string(id), "clear": true])
    }
  }

  /// Sets the group's account the way its lane menu does. When sessions would move to the account, it sets
  /// nothing and returns them, so the caller asks first.
  @discardableResult
  func requestGroupAccount(_ id: String, _ folder: String) -> [SessionSummary] {
    let moves = groupAccountMoves(group: id, folder: folder)
    if moves.isEmpty { setGroupAccount(id, folder) }
    return moves
  }

  /// The group's work sessions that move to the account at their next launch.
  /// No session moves between agents, so sbd answers a change to another agent's account with a refusal and moves
  /// nobody. sbd moves every member that can move, so this lists the ones that the org filter hides too.
  func groupAccountMoves(group: String, folder: String) -> [SessionSummary] {
    guard AccountInfo.agent(ofFolder: folder, in: accounts) == .claude else { return [] }
    return allSessions.filter {
      $0.group == group && $0.kind == .work && $0.account != folder && SessionAccountMenu.canMove($0)
    }
  }
  func acceptSuggestion(_ id: String) { answerSuggestion(id, "accept") }
  func declineSuggestion(_ id: String) { answerSuggestion(id, "decline") }

  /// `then` removes the row when sbd accepts the answer. `finally` runs
  /// before the refresh lists the suggestions again. The removal keeps the
  /// row's buttons from turning back on for a suggestion that sbd no longer has.
  private func answerSuggestion(_ id: String, _ key: String) {
    answer(id, in: \.answeringSuggestions, "group-suggest", [key: .string(id)], answered: showAnsweredGroup) {
      $0.suggestions.removeAll { $0.id == id }
    }
  }

  /// Sends an answer to an item once. `answering` holds the item's id until
  /// sbd replies. `remove` takes the item out of its list when sbd takes the
  /// answer. `answered` then gets sbd's answer.
  func answer(
    _ id: String, in answering: ReferenceWritableKeyPath<BoardModel, Set<String>>, _ op: String,
    _ args: [String: JSON], on queue: DispatchQueue? = nil, answered: ((JSON) -> Void)? = nil,
    advance: InboxAdvance? = nil, remove: @escaping (BoardModel) -> Void
  ) {
    performOnce(
      id, in: answering, op, args, on: queue,
      then: { result in
        remove(self)
        answered?(result)
      }, advance: advance)
  }

  /// Sends `op` unless a request for `key` is still in flight. `pending` holds `key` until sbd answers. A second
  /// press does nothing until then.
  /// Pass `then:` and `failed:` by label. An unlabeled trailing closure binds to `failed:`.
  func performOnce<Key: Hashable>(
    _ key: Key, in pending: ReferenceWritableKeyPath<BoardModel, Set<Key>>, _ op: String, _ args: [String: JSON],
    on queue: DispatchQueue? = nil, then: ((JSON) -> Void)? = nil, failed: ((Error) -> Void)? = nil,
    advance: InboxAdvance? = nil, place: ActionPlace? = nil
  ) {
    guard self[keyPath: pending].insert(key).inserted else { return }
    perform(
      op, args, on: queue, then: then, failed: failed, finally: { self[keyPath: pending].remove(key) },
      advance: advance, place: place)
  }
  func applyProposal(_ id: String) { answerProposal(id, "plan-apply", on: planWrites) }
  func rejectProposal(_ id: String) { answerProposal(id, "plan-reject") }

  private func answerProposal(_ id: String, _ op: String, on queue: DispatchQueue? = nil) {
    answer(id, in: \.answeringProposals, op, ["proposal": .string(id)], on: queue) {
      $0.planProposals.removeAll { $0.id == id }
    }
  }

  /// Makes a follow-up from a plan row that reads Not started. The row's
  /// button stays off until sbd answers. `then` removes the row when sbd
  /// makes the follow-up, so its button does not turn back on before the
  /// refresh lists the plan again. sbd refuses the request when `row`, the row's ref, no longer names `item`. The item
  /// also keeps two rows that had the same ref apart for the error banner.
  func followUp(plan: String, row: PlanRow) {
    let ref = row.ref ?? row.text
    var args: [String: JSON] = ["plan": .string(plan), "row": .string(ref)]
    if let item = row.item { args["item"] = .string(item) }
    performOnce(
      followUpKey(plan: plan, row: ref), in: \.followingUp, "plan-followup", args,
      then: { _ in self.changePlan(plan) { $0.canFollowUp.removeAll { ($0.ref ?? $0.text) == ref } } })
  }

  /// Changes the plan's summary in each group that lists it, before the
  /// next refresh lists the plan again.
  private func changePlan(_ id: String, _ change: (inout PlanSummary) -> Void) {
    for g in groups.indices {
      guard let p = groups[g].plans?.firstIndex(where: { $0.id == id }) else { continue }
      change(&groups[g].plans![p])
    }
  }

  func isFollowingUp(plan: String, row: String) -> Bool { followingUp.contains(followUpKey(plan: plan, row: row)) }

  /// Applies or rejects an artifact plan's pending update. Apply asks the
  /// group's chat to publish it.
  func answerArtifact(plan: String, apply: Bool) {
    let op = apply ? "plan-artifact-apply" : "plan-artifact-reject"
    performOnce(
      plan, in: \.answeringArtifacts, op, ["plan": .string(plan)],
      then: { result in
        guard let doc = try? JSONCoding.convert(result, to: PlanDocument.self) else { return }
        self.changePlan(plan) { $0 = PlanSummary(doc) }
      })
  }

  /// Attaches the artifact as a plan of the group. The group's chat reads it, which may start the chat. The
  /// request can wait on that start, so it runs on `planWrites`. `then` lists the plan on the group unless a
  /// refresh already did, so the row shows "Plan" as soon as its button turns back on.
  func useArtifactAsPlan(url: String, group: String) {
    let key = usingAsPlanKey(url: url, group: group)
    performOnce(
      key, in: \.usingAsPlan, "plan-attach", ["doc": .string(url), "group": .string(group)], on: planWrites,
      then: { result in
        guard let doc = try? JSONCoding.convert(result, to: PlanDocument.self),
          let g = self.groups.firstIndex(where: { $0.id == group }),
          self.groups[g].plans?.contains(where: { $0.id == doc.id }) != true
        else { return }
        self.groups[g].plans = (self.groups[g].plans ?? []) + [PlanSummary(doc)]
      })
  }

  func isUsingAsPlan(url: String, group: String) -> Bool {
    usingAsPlan.contains(usingAsPlanKey(url: url, group: group))
  }

  private func usingAsPlanKey(url: String, group: String) -> String { "\(group) \(url)" }

  private func followUpKey(plan: String, row: String) -> String { "\(plan) \(row)" }

  /// `sent` runs only when sbd accepted the message. A second send to the
  /// same session does nothing until sbd answers the first. Each image is a
  /// file name and the image's bytes. `ref` names the Inbox item that the
  /// message answers.
  func send(
    _ id: String, _ text: String, images: [(name: String, data: Data)] = [], ref: String? = nil,
    sent: (() -> Void)? = nil
  ) {
    // The images' base64 text is large. A repeat press returns before the send builds it.
    guard !sending.contains(id) else { return }
    var args: [String: JSON] = [
      "session": .string(id), "text": .string(text), "via": .string(actionPlace(id).isInbox ? "inbox" : "field"),
    ]
    if let ref { args["ref"] = .string(ref) }
    if !images.isEmpty { args["images"] = .array(images.map { Attachments.json(name: $0.name, data: $0.data) }) }
    // A slash command runs a Claude Code command, such as /compact, and doesn't answer the item.
    let answers = ref != nil && text.drop(while: \.isWhitespace).first != "/"
    performOnce(
      id, in: \.sending, "send", args, then: { _ in sent?() },
      advance: inboxAdvance(for: id, finishes: answers && inboxItemFinishes(id, message: true)))
  }

  /// Opens the window when the user has closed it. The always-present menu bar item sets this.
  var showWindow: (() -> Void)?
  /// Opens the Settings window and brings it forward. The always-present menu bar item sets this.
  var showSettings: (() -> Void)?

  /// Selects the listed session as a click in a list does and brings its window forward. A closed window opens
  /// first. A session that the app does not list is left alone.
  func reveal(_ id: String) {
    guard let session = summary(id) else { return }
    withNavVia("notification") { showInSidebar(session) }
    showWindow?()
  }

  /// Reveals the session that an in-app session link names. It returns
  /// whether the URL has the app's scheme. A link that names no listed
  /// session sets the error banner at once, without a wait for a refresh.
  /// Every `switchboard:` URL counts as handled, so that Launch Services never
  /// hands the app's own link to another copy of the app.
  func openSessionLink(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == SessionLink.scheme else { return false }
    guard let target = SessionLink.target(from: url) else {
      actionError = Self.cantOpen(url)
      return true
    }
    openInAppLink(target)
    return true
  }

  /// Reveals the session that `target` names. A target that names no listed session sets the error banner at once.
  func openInAppLink(_ target: SessionLink.Target) {
    let outcome = linkOutcome(target)
    if case .reveal(let s) = outcome {
      clearError(from: UserAction(opening: target))
      reveal(s.id)
    } else if let error = outcome.error(for: target) {
      showError(error, from: UserAction(opening: target))
    }
  }

  /// Focuses the session that a URL from another app or from `sb focus` names.
  func openExternalLink(_ url: URL) {
    guard let target = SessionLink.target(from: url) else {
      actionError = Self.cantOpen(url)
      // The error banner shows only in the window.
      showWindow?()
      return
    }
    focus(target)
  }

  /// Closes the search, quick-ask, and Explain panels and Recent Places, then shows the session as a
  /// click in a list does. A session that no refresh has listed yet, such as one
  /// that `sb new` just made or any session at a cold launch, is focused when
  /// a refresh lists it.
  func focus(_ target: SessionLink.Target) {
    showingSearch = false
    closeQuickAsk()
    closeExplain()
    showingRecentPlaces = false
    focusWait = nil
    if !settleFocus(target) {
      focusWait = (target, 0, selection)
      // An unstarted follow-up shows only in `followup-ls`. A refresh reads
      // that list every 5 s, which can be after the wait gives up.
      followupsRead = .distantPast
      // A closed window has not started the refreshes that list the session.
      showWindow?()
    }
  }

  /// Reveals the session when a refresh lists it, or reports a removed one or
  /// a name that more than one session has. It returns false while the
  /// session can still appear.
  private func settleFocus(_ target: SessionLink.Target) -> Bool {
    switch linkOutcome(target) {
    case .reveal(let s):
      clearError(from: UserAction(opening: target))
      reveal(s.id)
    case .error(let text):
      showError(text, from: UserAction(opening: target))
      showWindow?()
    case .notListed:
      return false
    }
    return true
  }

  enum LinkOutcome {
    case reveal(SessionSummary)
    case error(String)
    /// No listed session matches, and a later refresh could list one.
    case notListed

    /// The error banner for `target`, or nil when the link reveals a session.
    func error(for target: SessionLink.Target) -> String? {
      switch self {
      case .reveal: nil
      case .error(let text): text
      case .notListed: BoardModel.unknownLinkError(target)
      }
    }
  }

  /// What a link target comes to against every listed session and follow-up,
  /// whatever the org filter says.
  func linkOutcome(_ target: SessionLink.Target) -> LinkOutcome {
    let sessions = allBoard
    switch SessionLink.resolve(target, in: sessions.lazy.map { (id: $0.id, name: $0.name) }) {
    case .session(let id):
      return sessions.first { $0.id == id }.map(LinkOutcome.reveal) ?? .notListed
    case .ambiguous(let count):
      return .error("\"\(Self.shown(target.text))\" names \(count) sessions. Use the session's id link.")
    case .unknown:
      guard case .id(let id) = target, sessionNames.entry(id)?.removed == true else { return .notListed }
      return .error("Session \(id) was removed")
    }
  }

  private func resolvePendingFocus() {
    guard let wait = focusWait else { return }
    focusWait = nil
    // The user picked another session while the focus waited.
    if selection != nil && selection != wait.selection { return }
    if settleFocus(wait.target) { return }
    if wait.misses + 1 >= Self.focusRefreshLimit {
      showError(Self.unknownLinkError(wait.target), from: UserAction(opening: wait.target))
    } else {
      focusWait = (wait.target, wait.misses + 1, wait.selection)
    }
  }

  private static func cantOpen(_ url: URL) -> String { "Switchboard can't open \(url.absoluteString)" }

  nonisolated static func unknownLinkError(_ target: SessionLink.Target) -> String {
    switch target {
    case .id: "Switchboard has no session \(target.text)"
    case .name: "Switchboard has no session named \"\(shown(target.text))\""
    }
  }

  /// A link's name with each format character, such as a bidi override or a
  /// zero-width space, written as its code point. The raw character would
  /// make the banner show text other than the name that the link holds.
  nonisolated static func shown(_ name: String) -> String {
    var text = ""
    for scalar in name.unicodeScalars {
      if scalar.properties.generalCategory == .format {
        text += String(format: "<U+%04X>", scalar.value)
      } else {
        text.unicodeScalars.append(scalar)
      }
    }
    return text
  }

  /// Answers a card: allow, deny with an optional message, or one answer per
  /// question. `extra` with allow also applies that extra, such as auto mode.
  func answer(
    _ card: Card, behavior: String? = nil, message: String = "", answers: [String]? = nil, extra: AllowExtra? = nil,
    batch: [Int64] = []
  ) {
    guard answering.insert(card.id).inserted else { return }
    // A second refusal with the same text then still announces itself.
    cardErrors[card.id] = nil
    // A group message shows on the item of each session that has one, so the item can be another session's.
    let shown = currentInboxItem.flatMap { id in sessions.first { $0.id == id } }
    let item = shown.flatMap { s in Card.inbox(s, all: sessions).contains { $0.id == card.id } ? s.id : nil }
    let owner = item ?? card.session
    // The item can be another session's, so `perform` could not tell that the Inbox shows the card.
    let place = actionPlace(owner)
    // A batch moves the Inbox on once, from its last card. sbd answers in order, so a refusal of an earlier card
    // lands first and keeps the Inbox on the item.
    let own = (sessions.first { $0.id == owner }?.cards ?? []).map(\.id)
    let advance =
      batch.last.map { $0 == card.id } ?? true
      ? inboxAdvance(for: owner, finishes: inboxItemFinishes(owner), cards: Set(own + batch).subtracting([card.id]))
      : nil
    var args: [String: JSON] = ["session": .string(card.session), "card": .number(Double(card.id))]
    if let behavior { args["behavior"] = .string(behavior) }
    if let extra { args[extra.argument] = true }
    if !message.isEmpty { args["message"] = .string(message) }
    if let answers { args["answers"] = .array(answers.map(JSON.string)) }
    // Read at the click, because a refresh can drop the card before sbd answers.
    let draft = draft(for: card)
    // A sent group message succeeds even when some targets fail, so the
    // failures come back in its deliveries.
    perform(
      "answer", args,
      then: { result in
        draft.clear(sentMessage: message, sentAnswers: answers ?? [])
        // sbd lists an answered card until the next refresh. A listed card counts as open, so the answer to the
        // session's last card would not move the Inbox to the next item.
        self.update(card.session) { $0.cards.removeAll { $0.id == card.id } }
        guard card.kind == .send, let sent = try? JSONCoding.convert(result, to: GroupSend.self) else { return }
        let failed = (sent.deliveries ?? []).compactMap { d in
          d.error.map { "\(self.sessionNames.name(d.session)): \($0)" }
        }
        if !failed.isEmpty { self.actionError = "send: \(failed.joined(separator: "; "))" }
      },
      failed: {
        self.cardErrors[card.id] = "\($0)"
        // A start that fails closes its card, and the card's own error goes with it.
        if card.kind == .localStart, behavior == "allow" { self.actionError = "Start a session on this Mac: \($0)" }
      },
      finally: { self.answering.remove(card.id) }, advance: advance, place: place)
  }

  /// `place` is for a batch, whose other sessions are not on screen.
  func merge(_ id: String, place: ActionPlace? = nil) {
    performOnce(
      id, in: \.merging, "merge", ["session": .string(id)], on: slowWork, advance: inboxAdvance(for: id), place: place)
  }

  /// Takes the session's item out of the Inbox, or with `undo` puts it back.
  /// The Inbox moves its focus from an acknowledged item to the next one.
  func acknowledge(_ id: String, undo: Bool = false) {
    guard acknowledging.insert(id).inserted else { return }
    var args: [String: JSON] = ["session": .string(id)]
    if undo { args["undo"] = true }
    perform(
      "ack", args,
      then: { if undo { self.storeLastSeen(id, reply: $0) } },
      finally: { self.acknowledging.remove(id) })
    if !undo { stepInboxPast(id) }
  }

  /// Stores sbd's reply to a request by which the user put the session's item
  /// back in the Inbox. The next refresh then doesn't notify about the item.
  func storeLastSeen(_ id: String, reply: JSON) {
    if let s = try? JSONCoding.convert(reply, to: SessionSummary.self) { lastSeen[id] = s }
  }

  /// Clicks `option`, which the user saw under the number. sbd refuses the click when the option's label, action, or
  /// message changed since then.
  func choose(_ session: String, ref: String, option number: Int, _ option: TriageOption) {
    choose(
      session, ref: ref, option: number, action: option.action, label: option.label, message: option.sentText)
  }

  /// Clicks the item's option. sbd refuses the click when the option no longer has `label` or no longer sends
  /// `message`, the texts that the user saw. `text` is what the user typed for a reply
  /// option, or the reviewers, separated by commas, for a review request.
  /// `threads` are the root ids of the review threads to fix. sbd fixes the
  /// legit threads when it is nil. `seen` are the root ids of the covered
  /// threads that the card showed. sbd refuses Address when another thread is
  /// covered now. `sent` runs once sbd accepts the choice.
  func choose(
    _ session: String, ref: String, option number: Int, action: TriageAction, label: String? = nil,
    message: String? = nil, text: String? = nil, threads: Set<Int64>? = nil, seen: Set<Int64>? = nil,
    sent: (() -> Void)? = nil
  ) {
    let key = "\(session)/\(number)"
    // The Board's merge buttons read `merging`, so a merge from the card shows there too.
    let merge = action.isMerge
    if merge, merging.contains(session) { return }
    guard choosing.insert(key).inserted else { return }
    choosingRefs[key] = ref
    var args: [String: JSON] = [
      "session": .string(session), "option": .string(String(number)), "ref": .string(ref),
      "action": .string(action.rawValue),
    ]
    if let label { args["label"] = .string(label) }
    if let message { args["message"] = .string(message) }
    if let text { args["text"] = .string(text) }
    if let threads { args["threads"] = Self.threadIDs(threads) }
    if let seen { args["seen"] = Self.threadIDs(seen) }
    if merge { merging.insert(session) }
    perform(
      "choose", args, on: action.isSlow ? slowWork : nil, then: { _ in sent?() },
      finally: {
        self.choosing.remove(key)
        self.choosingRefs[key] = nil
        if merge { self.merging.remove(session) }
      }, advance: inboxAdvance(for: session))
  }

  /// Whether the session's option with the number runs. With `ref`, it counts only when the user clicked it on that
  /// item. Without `ref`, a later item's option with the same number counts too.
  func isChoosing(_ session: String, option number: Int, on ref: String? = nil) -> Bool {
    let key = "\(session)/\(number)"
    return choosing.contains(key) && (ref == nil || choosingRefs[key] == ref)
  }

  /// Review thread root ids as sbd reads them: sorted strings, because event JSON can't hold every Int64 exactly.
  private static func threadIDs(_ ids: Set<Int64>) -> JSON { .array(ids.sorted().map { .string(String($0)) }) }

  /// The reviewers that sbd suggests for the session's PR. sbd asks GitHub
  /// with gh, which can take seconds. The request runs off the action queue.
  func reviewSuggestions(_ session: String) async throws -> [ReviewerSuggestion] {
    let send = send
    return try await withCheckedThrowingContinuation { done in
      DispatchQueue.global(qos: .userInitiated).async {
        done.resume(
          with: Result {
            let result = try send("review", ["session": .string(session)])
            return try JSONCoding.convert(result["suggestions"] ?? [], to: [ReviewerSuggestion].self)
          })
      }
    }
  }

  /// Submits a multi-select card's ticked options, by number, as one reply. sbd refuses the submit when a number no
  /// longer names the option with its label and message. `labels` and `messages` also make a submit of another option
  /// under the same number a different action for the error banner.
  func choose(_ session: String, picks: OptionPicks) {
    let key = "\(session)/picks"
    guard picks.canSubmit else { return }
    let args: [String: JSON] = [
      "session": .string(session), "options": .array(picks.keys.map(JSON.string)),
      "labels": .array(picks.labels.map(JSON.string)), "messages": .array(picks.messages.map(JSON.string)),
      "ref": .string(picks.ref),
    ]
    performOnce(key, in: \.choosing, "choose", args, advance: inboxAdvance(for: session))
  }

  /// The step set for the list with `ref`. A list with another ref has no step, so a new list starts on its first
  /// unanswered decision.
  func decisionStep(session: String, ref: String) -> DecisionStep? {
    decisionSteps[session].flatMap { $0.ref == ref ? $0.step : nil }
  }

  /// Sets the step for the list with `ref`. A write for a list that the session no longer shows is dropped, because
  /// `DecisionStepView` sets the step after sbd accepts an answer, and the list can change in the meantime.
  func setDecisionStep(_ step: DecisionStep?, session: String, ref: String) {
    updateDecisionEntry(session: session, ref: ref) { $0.step = step }
  }

  /// Whether the field that asks the session about the decision is open.
  func asksDecision(session: String, ref: String, decision: Int) -> Bool {
    if let entry = decisionSteps[session], entry.ref == ref, let asking = entry.asking[decision] { return asking }
    return !askDraft(session: session, ref: ref, decision: decision).text.isBlank
  }

  func setAsksDecision(_ asking: Bool, session: String, ref: String, decision: Int) {
    updateDecisionEntry(session: session, ref: ref) { $0.asking[decision] = asking }
  }

  /// Changes the entry of the list with `ref`. An entry of another list is dropped.
  private func updateDecisionEntry(session: String, ref: String, _ change: (inout DecisionStepEntry) -> Void) {
    guard allSessions.first(where: { $0.id == session })?.stepList?.ref == ref else { return }
    var entry = decisionSteps[session].flatMap { $0.ref == ref ? $0 : nil } ?? DecisionStepEntry(ref: ref)
    change(&entry)
    let kept = entry == DecisionStepEntry(ref: ref) ? nil : entry
    if decisionSteps[session] != kept { decisionSteps[session] = kept }
  }

  /// Answers one decision of the list whose ref the user saw. `answered`
  /// runs once sbd accepts the answer.
  func answerDecision(
    _ session: String, ref: String, number: Int, _ reply: DecisionReply, answered: (() -> Void)? = nil
  ) {
    var args: [String: JSON] = ["session": .string(session), "ref": .string(ref), "number": .number(Double(number))]
    switch reply {
    case .options(let picks): args["options"] = .array(picks.map { .string(String($0)) })
    case .text(let text): args["text"] = .string(text)
    case .skip: args["skip"] = true
    }
    decide(session, "decision-answer", args, key: "\(session)/\(number)", then: answered)
  }

  /// Sends the answers. `stale` sends a list that a turn made stale, which the card asks about first.
  func submitDecisions(_ session: String, stale: Bool = false) {
    var args: [String: JSON] = ["session": .string(session)]
    if stale { args["stale"] = true }
    decide(session, "decision-submit", args, key: "\(session)/submit", advance: inboxAdvance(for: session))
  }

  /// Sends the submitted answers again, which sbd allows only while it can't tell whether they arrived.
  func resendDecisions(_ session: String) {
    decide(
      session, "decision-resend", ["session": .string(session)], key: "\(session)/resend",
      advance: inboxAdvance(for: session))
  }

  func discardDecisions(_ session: String) {
    decide(session, "decision-discard", ["session": .string(session)], key: "\(session)/discard")
  }

  /// Asks the session about one decision of the list whose ref the user saw. `asked` runs once sbd accepts the
  /// question. sbd takes one question per session at a time, so a second ask waits for the first whatever its decision.
  func askDecision(_ session: String, ref: String, number: Int, text: String, asked: (() -> Void)? = nil) {
    let args: [String: JSON] = [
      "session": .string(session), "ref": .string(ref), "number": .number(Double(number)), "text": .string(text),
    ]
    decide(session, "decision-ask", args, key: "\(session)/ask", then: asked)
  }

  /// A second request with the same key does nothing until sbd answers the first.
  private func decide(
    _ session: String, _ op: String, _ args: [String: JSON], key: String, then: (() -> Void)? = nil,
    advance: InboxAdvance? = nil
  ) {
    performOnce(
      key, in: \.deciding, op, args,
      then: { value in
        self.decisionErrors[session] = nil
        // sbd answers with the updated list. A pick made before the next refresh lands builds on it.
        if op == "decision-answer", let list = try? JSONCoding.convert(value, to: DecisionList.self) {
          self.update(session) { $0.decisions = list }
        }
        then?()
      },
      failed: { self.decisionErrors[session] = "\($0)" }, advance: advance)
  }

  /// Reads the session's newest events for its card's details.
  func loadEvents(_ session: String) {
    let client = client
    poller.async {
      let events = try? client.call(
        "events", ["session": .string(session), "limit": .number(Double(Self.recentEventCount))], as: [Event].self)
      Task { @MainActor in
        if let events, self.recentEvents[session] != events { self.recentEvents[session] = events }
      }
    }
  }

  nonisolated static let recentEventCount = 10

  /// Reads the transcript steps that lead up to the session's Inbox item, with `steps` steps before it. A failed
  /// read stores nothing, so the card's details show the last reply.
  func loadItemContext(_ session: String, steps: Int) {
    let send = send
    contextWork.async {
      let context = try? JSONCoding.convert(
        send("item-context", ["session": .string(session), "steps": .number(Double(steps))]), to: ItemContext.self)
      Task { @MainActor in
        if let context, self.itemContexts[session] != context { self.itemContexts[session] = context }
      }
    }
  }

  /// Reads the session's newest events of `kind`, with their whole payloads, off the main thread.
  func events(_ session: String, kind: String) async -> [Event] {
    let client = client
    return await Task.detached {
      (try? client.call(
        "events", ["session": .string(session), "kinds": [.string(kind)], "full": true], as: [Event].self)) ?? []
    }.value
  }

  /// Reads the session's chat messages from its transcript, which can be large, so off the main thread.
  func loadChatLog(_ session: String) {
    let send = send
    poller.async {
      let messages = Self.chatMessages(send, ["session": .string(session)])
      Task { @MainActor in
        if let messages, self.chatLogs[session] != messages {
          self.chatLogs[session] = messages
        }
      }
    }
  }

  /// Reads the Operator chat's earlier tasks into `operatorTasks`. At most one read is outstanding. A call during a
  /// read starts one more read when that read answers, because sbd can have answered it before the change that the
  /// call is for.
  func loadOperatorTasks() {
    guard !operatorTasksRead.running else {
      operatorTasksRead.wantedAgain = true
      return
    }
    operatorTasksRead.running = true
    let send = send
    poller.async {
      let tasks = try? JSONCoding.convert(
        send("operator-tasks", ["limit": .number(Double(OperatorTaskHistory.limit))]), to: [OperatorTask].self)
      Task { @MainActor in
        self.operatorTasksRead.running = false
        if let tasks, self.operatorTasks != tasks { self.operatorTasks = tasks }
        if self.operatorTasksRead.wantedAgain {
          self.operatorTasksRead.wantedAgain = false
          self.loadOperatorTasks()
        }
      }
    }
  }

  /// The recent messages of the archived Manager conversations among `sessions`, for ⌘K, by session id. It reads
  /// the `searchedTranscriptCount` most recent ones. It reads a transcript again only when its session's
  /// `lastActivity` changed. A failed or empty read leaves that conversation out. The reads run off the main thread and off
  /// `poller`, so they never delay a refresh. Each call starts after the previous call finishes, so two opens never
  /// read at once and the second one reuses what the first one read.
  func archivedTranscripts(for sessions: [SessionSummary]) async -> [String: SessionSearch.Transcript] {
    let previous = transcriptReads
    let call = Task {
      _ = await previous?.value
      return await self.readArchivedTranscripts(for: sessions)
    }
    transcriptReads = call
    return await call.value
  }

  private func readArchivedTranscripts(for sessions: [SessionSummary]) async -> [String: SessionSearch.Transcript] {
    let archived = sessions.filter { $0.kind == .manager && $0.activity?.archived == true }
      .sorted(by: Manager.newestFirst).prefix(Self.searchedTranscriptCount)
    let current = Dictionary(uniqueKeysWithValues: archived.map { ($0.id, $0.lastActivity) })
    searchTranscripts = searchTranscripts.filter { current[$0.key] == $0.value.lastActivity }
    let stale = archived.filter { searchTranscripts[$0.id] == nil }.map { ($0.id, $0.lastActivity) }
    if !stale.isEmpty {
      let send = send
      let read = await Task.detached {
        var read: [String: (lastActivity: Int64, transcript: SessionSearch.Transcript)] = [:]
        for (id, lastActivity) in stale {
          let args: [String: JSON] = ["session": .string(id), "limit": .number(Double(Self.searchedMessageCount))]
          // `chat-log` answers an empty list when it finds no transcript or can't read a file on this Mac. An archived
          // conversation always has messages, so an empty answer counts as a failed read and the next open tries again.
          guard let messages = Self.chatMessages(send, args), !messages.isEmpty else { continue }
          read[id] = (lastActivity, SessionSearch.Transcript(messages.map(\.text)))
        }
        return read
      }.value
      searchTranscripts.merge(read) { $1 }
    }
    return searchTranscripts.mapValues(\.transcript)
  }

  /// The messages that `chat-log` answers for `args`, or nil when the read fails.
  nonisolated static func chatMessages(
    _ send: @Sendable (String, [String: JSON]) throws -> JSON, _ args: [String: JSON]
  ) -> [ChatMessage]? {
    try? JSONCoding.convert(send("chat-log", args), to: [ChatMessage].self)
  }

  /// How many archived conversations ⌘K searches the transcripts of.
  nonisolated static let searchedTranscriptCount = 100
  /// How many of a conversation's last messages ⌘K searches. `chat-log` reads from the end of the transcript.
  nonisolated static let searchedMessageCount = 50

  /// Reads the commands that the session's claude takes after `/`. A failed read keeps the stored rows, which the
  /// message field shows while sbd answers.
  func loadSlashCommands(_ session: String) {
    let send = send
    poller.async {
      let commands = try? JSONCoding.convert(
        send("slash-commands", ["session": .string(session)])["commands"], to: [SlashCommand].self)
      Task { @MainActor in
        if let commands, self.slashCommands[session] != commands { self.slashCommands[session] = commands }
      }
    }
  }

  /// Reads which MCP servers the conversation can load. A failed read keeps the last answer and shows no error.
  func loadMCPServers(_ session: String) {
    let send = send
    poller.async {
      guard let answer = try? send("manager-mcp", ["session": .string(session)]) else { return }
      Task { @MainActor in self.storeMCPAnswer(answer, for: session) }
    }
  }

  enum MCPChange {
    case add(String)
    case remove(String)
    case all, none

    var args: [String: JSON] {
      switch self {
      case .add(let name): ["add": [.string(name)]]
      case .remove(let name): ["rm": [.string(name)]]
      case .all: ["all": true]
      case .none: ["none": true]
      }
    }
  }

  func changeMCPServers(_ session: String, _ change: MCPChange) {
    perform("manager-mcp", change.args.merging(["session": .string(session)]) { $1 }) {
      self.storeMCPAnswer($0, for: session)
    }
  }

  private func storeMCPAnswer(_ value: JSON, for session: String) {
    if let answer = try? JSONCoding.convert(value, to: ManagerMCPAnswer.self), mcpAnswers[session] != answer {
      mcpAnswers[session] = answer
    }
  }

  /// Reads the session's last reply from its transcript, which can be large,
  /// so off the main thread. The text belongs to the session's `lastReply` at the time of the call.
  func loadReply(_ session: SessionSummary) {
    let send = send
    let (id, hook) = (session.id, session.lastReply)
    contextWork.async {
      let text = try? send("reply", ["session": .string(id)])["reply"]?.string
      Task { @MainActor in
        guard let text, self.replies[id].map({ $0.hook != hook || $0.text != text }) ?? true else { return }
        self.replies[id] = (hook, text)
      }
    }
  }

  /// The session's last reply: the transcript's text when it was read for the current `lastReply`, and
  /// `lastReply` otherwise.
  func reply(for session: SessionSummary) -> String? {
    guard let read = replies[session.id], read.hook == session.lastReply else { return session.lastReply }
    return read.text
  }

  /// Asks sbd to drop one wait of the session. A refusal shows in the wait panel, not in the error banner. `item`
  /// is the Inbox item's session, which differs from `session` when the Operator holds the wait for it.
  func clearWait(_ session: String, wait: String, item: String) {
    let key = WaitKey(session: session, wait: wait)
    guard clearingWaits.insert(key).inserted else { return }
    performWaitRequest(
      "clear-wait", ["session": .string(session), "wait": .string(wait)], session: session,
      // sbd lists the wait as overdue until the next refresh. A listed wait keeps the next Clear wait from moving on.
      cleared: {
        // A refresh can have replaced the item, and the new one can name another session's wait with this id.
        guard self.inboxItem(item, names: key) else { return }
        self.update(item) { $0.triage?.details.overdueWaits.removeAll { $0 == wait } }
      },
      finally: { self.clearingWaits.remove(key) },
      // The header's popover clears any overdue wait of the session, also one that the item does not name.
      advance: inboxAdvance(for: item, finishes: inboxItem(item, names: key) && inboxItemFinishes(item)),
      place: actionPlace(item))
  }

  /// Asks sbd to read a reply wait's thread first at its next Slack poll. A refusal shows in the wait panel, not in
  /// the error banner.
  func checkWait(session: String, wait: String) {
    performWaitRequest(
      "wait-check", ["session": .string(session), "wait": .string(wait), "by": .string(Author.you.rawValue)],
      session: session)
  }

  /// Sends a request about one of the session's waits. Its refusal goes to the session's wait panel.
  private func performWaitRequest(
    _ op: String, _ args: [String: JSON], session: String, cleared: (() -> Void)? = nil,
    finally: (() -> Void)? = nil, advance: InboxAdvance? = nil, place: ActionPlace? = nil
  ) {
    perform(
      op, args,
      then: { _ in
        self.waitErrors[session] = nil
        cleared?()
      }, failed: { self.waitErrors[session] = "\($0)" }, finally: finally, advance: advance, place: place)
  }

  /// Whether sbd has not yet answered the Clear wait of this wait.
  func isClearingWait(_ session: String, _ wait: String) -> Bool {
    clearingWaits.contains(WaitKey(session: session, wait: wait))
  }

  /// A wait and the session that holds it.
  struct WaitKey: Hashable {
    var session: String
    var wait: String
  }

  /// Reads the blocks of the session's recent assistant messages for the buttons over blocks in its Claude terminal.
  /// A failed read gives nil. So does an answer without messages, because sbd also gives that when it finds no
  /// transcript or can't read a file on this Mac.
  func loadBlockSources(
    _ session: String, kind: SessionKind, then done: @escaping @MainActor @Sendable (BlockSources?) -> Void
  ) {
    let send = send
    let limit = Self.blockSourceMessageCount(kind)
    poller.async {
      let messages = Self.chatMessages(
        send,
        [
          "session": .string(session), "role": .string(ChatMessage.Role.assistant.rawValue),
          "limit": .number(Double(limit)),
        ])
      let sources = messages.flatMap { messages in
        messages.isEmpty ? nil : BlockSources(messages: messages.reversed().map(\.text))
      }
      Task { @MainActor in done(sources) }
    }
  }

  /// The transcript messages that the buttons over blocks match against. The count includes user messages, so fewer
  /// assistant messages come back. A conversation reaches as far back as its chat log. In other sessions 50 messages
  /// can span 20 MB of transcript, and a hover can read them every `BlockSourcesFeed.fetchInterval`.
  nonisolated static func blockSourceMessageCount(_ kind: SessionKind) -> Int {
    kind.isUserConversation ? ChatMessage.defaultLogLimit : 20
  }

  /// The side panel, the note popover, and the notes sheet of a session show the same draft.
  func noteDraft(for session: String) -> NoteDraft {
    if let draft = noteDrafts[session] { return draft }
    let draft = NoteDraft()
    noteDrafts[session] = draft
    return draft
  }

  func messageDraft(for session: SessionSummary) -> MessageField.Draft {
    messageDrafts.draft(for: MessageDrafts.key(for: session))
  }

  /// The draft of the Inbox field on `session`. On an Operator question it is the answer's own draft, which the
  /// session view and the chat pane never show. Once the question closes, the answer is kept text and never sent to
  /// claude.
  func inboxDraft(for session: SessionSummary) -> MessageField.Draft {
    guard let item = session.triage, MessageField.Draft.answersOperator(ref: item.ref) else {
      return messageDraft(for: session)
    }
    return messageDrafts.operatorAnswerDraft(session: session.id, to: item)
  }

  /// What the user typed in the text field of the item's option at `index` and has not sent.
  func optionDraft(session: String, item: TriageItem, index: Int) -> MessageField.Draft {
    messageDrafts.optionDraft(session: session, item: item, index: index)
  }

  /// What the user typed as an answer to one decision and has not sent. `about` names the decision once its
  /// item is gone.
  func otherAnswerDraft(session: String, ref: String, decision: Int, about: PendingDecision? = nil)
    -> MessageField.Draft
  {
    messageDrafts.decisionDraft(
      for: MessageDrafts.otherAnswerKey(session: session, ref: ref, decision: decision), about: about)
  }

  /// What the user typed as a question about one decision and has not asked. `about` is as in `otherAnswerDraft`.
  func askDraft(session: String, ref: String, decision: Int, about: PendingDecision? = nil) -> MessageField.Draft {
    messageDrafts.decisionDraft(
      for: MessageDrafts.askKey(session: session, ref: ref, decision: decision), about: about)
  }

  /// The user's edit of a draft reply. An empty field starts again with `initial`, the session's text. `label` and
  /// `url` name the reply once its item is gone.
  func replyDraft(
    session: String, ref: String, number: Int, initial: String, label: String? = nil, url: String? = nil
  ) -> MessageField.Draft {
    messageDrafts.startReply(
      for: MessageDrafts.replyKey(session: session, ref: ref, number: number),
      from: MessageField.DraftSource(original: initial, label: label, url: url))
  }

  /// Does nothing before the first list of sessions, when every session would count as gone.
  private func updateKeptDrafts() {
    if loaded { updateKeptDrafts(allSessions) }
  }

  /// Assigns only a change, because each assignment draws every view that observes the model again.
  private func updateKeptDrafts(_ sessions: [SessionSummary]) {
    let kept = messageDrafts.keptDrafts(sessions)
    if keptDrafts != kept { keptDrafts = kept }
  }

  /// Leaves a draft that no longer holds what `kept` shows, because its field can be back in the item.
  /// The Inbox moves on when the discard takes its current session's row away.
  func discardKeptDraft(_ kept: KeptDraft) {
    if messageDrafts.discard(kept) { draftErrors[kept.key] = nil }
    updateKeptDrafts()
    if leftInboxItem?.id == kept.session {
      stepInboxPast(kept.session)
    } else {
      // Without a focus, the Inbox already shows its next row, which the history must name.
      navigate(.replace)
    }
  }

  /// The user's edit of a draft reply, as it is. A view reads it here and fills an empty one on appearance, so
  /// that emptying the field doesn't refill it on the next refresh.
  func replyField(session: String, ref: String, number: Int) -> MessageField.Draft {
    messageDrafts.draft(for: MessageDrafts.replyKey(session: session, ref: ref, number: number))
  }

  /// Posts `text` as the reply of the item's draft `number`. sbd trims it, so the app sends the same text that
  /// `sb draft post` would. A second press does nothing until sbd answers the first.
  func postDraft(_ session: String, ref: String, number: Int, text: String) {
    let key = MessageDrafts.replyKey(session: session, ref: ref, number: number)
    let args: [String: JSON] = [
      "session": .string(session), "ref": .string(ref), "draft": .number(Double(number)), "text": .string(text),
    ]
    let drafts = sessions.first { $0.id == session }?.triage?.drafts ?? []
    let posting = Set(drafts.map { MessageDrafts.replyKey(session: session, ref: ref, number: $0.number) })
      .subtracting([key]).intersection(postingDrafts)
    let advance = inboxAdvance(for: session, finishes: inboxItemFinishes(session, posting: number), drafts: posting)
    messageDrafts.notePosting(key)
    performOnce(
      key, in: \.postingDrafts, "draft-post", args, on: slowWork,
      then: { _ in
        self.draftErrors[key] = nil
        let field = self.replyField(session: session, ref: ref, number: number)
        if field.text == text { field.text = "" }
        // sbd lists the draft as ready until the next refresh. A ready draft keeps the next post from moving on.
        self.update(session) { s in
          guard s.triage?.draftRef == ref, let i = s.triage?.drafts.firstIndex(where: { $0.number == number }),
            let target = s.triage?.drafts[i].post.target
          else { return }
          s.triage?.drafts[i].post = .posting(target)
        }
      },
      failed: { self.draftErrors[key] = "\($0)" },
      advance: advance)
  }

  /// Asks sbd to read the draft's GitHub comment again, or to look for the reply of a post whose outcome it
  /// doesn't know. A second press does nothing until sbd answers the first.
  func checkDraft(_ session: String, ref: String, number: Int) {
    let key = MessageDrafts.replyKey(session: session, ref: ref, number: number)
    let args: [String: JSON] = [
      "session": .string(session), "ref": .string(ref), "draft": .number(Double(number)),
    ]
    performOnce(
      key, in: \.checkingDrafts, "draft-check", args, on: slowWork,
      then: { answer in
        self.draftErrors[key] = nil
        self.clearPostedReply(session, ref: ref, number: number, answer)
      },
      failed: { self.draftErrors[key] = "\($0)" })
  }

  /// Clears the reply's field when sbd answers that GitHub has its text. The answer is the session's item, or
  /// `draft` alone when the check took the item away, so that no later refresh lists the draft as posted.
  private func clearPostedReply(_ session: String, ref: String, number: Int, _ answer: JSON) {
    let item = try? JSONCoding.convert(answer, to: TriageItem.self)
    let settled =
      if let item {
        item.draftRef == ref ? item.drafts.first { $0.number == number } : nil
      } else {
        try? JSONCoding.convert(answer["draft"] ?? .null, to: InboxDraft.self)
      }
    guard let settled, settled.number == number, case .posted(_, _, let text) = settled.post else { return }
    let field = replyField(session: session, ref: ref, number: number)
    guard TriageDrafts.trimBlankLines(field.text) == TriageDrafts.trimBlankLines(text) else { return }
    field.text = ""
    // The item lists the draft as unknown until the next refresh, and that state shows the field.
    update(session) { s in
      guard s.triage?.draftRef == ref, let i = s.triage?.drafts.firstIndex(where: { $0.number == number }) else {
        return
      }
      s.triage?.drafts[i].post = settled.post
    }
  }

  func draft(for card: Card) -> CardView.Draft {
    if let draft = drafts[card.id] { return draft }
    let draft = messageDrafts.cardDraft(for: card)
    drafts[card.id] = draft
    return draft
  }
  /// A follow-up that hasn't started goes through `followup-rm`, which
  /// refuses it if it started since the board last read it. `resolve` holds the
  /// ids of the open to-dos that the confirmation showed.
  func remove(_ id: String, resolve: [String] = []) {
    let followup = board.first { $0.id == id }?.waitsToStart == true
    deselect([id])
    perform(followup ? "followup-rm" : "rm", Self.resolving(["session": .string(id)], resolve))
  }

  /// `args` with `resolve` set to `ids`. An empty `ids` adds no key.
  nonisolated static func resolving(_ args: [String: JSON], _ ids: [String]) -> [String: JSON] {
    var args = args
    if !ids.isEmpty { args["resolve"] = .array(ids.map(JSON.string)) }
    return args
  }

  func addNote(_ id: String, text: String, todo: Bool, added: (() -> Void)? = nil) {
    perform(
      "note",
      [
        "session": .string(id), "text": .string(text), "kind": .string((todo ? Note.Kind.todo : .note).rawValue),
        "by": .string(Author.you.rawValue),
      ],
      then: { _ in added?() })
  }

  func resolveNote(_ id: String, note: String) {
    perform("resolve-note", ["session": .string(id), "note": .string(note), "by": .string(Author.you.rawValue)])
  }

  /// Sends `link-rm` for a session's link and `group-link-rm` for a group's. sbd deletes a link that someone added
  /// and hides a link that it found. When it deletes a session's added link, it also hides a found link to the same
  /// page.
  func removeLink(_ row: LinkRows.Row) { removeLink(row.link.id, of: row.owner) }

  /// Approves the row's link when a group owns it, as `approveLink(_:of:)` does.
  func approveLink(_ row: LinkRows.Row) {
    guard case .group(let id) = row.owner else { return }
    approveLink(row.link, of: id)
  }

  /// Approves the group's link as the app shows it. sbd approves only a link whose stored URL and title match the
  /// request, so the request carries the stored title and not the shorter title that a row shows. Only a click on
  /// Approve may call it.
  func approveLink(_ link: ExternalLink, of group: String) {
    guard link.waitsForApproval else { return }
    perform(
      "group-link-approve",
      ["group": .string(group), "link": .string(link.id), "url": .string(link.url), "title": .string(link.title)])
  }

  /// Removes the link with the id `link` from its session or group, as `removeLink(_:)` does for a row.
  func removeLink(_ link: String, of owner: LinkRows.Owner) {
    let by = JSON.string(Author.you.rawValue)
    switch owner {
    case .session(let id): perform("link-rm", ["session": .string(id), "link": .string(link), "by": by])
    case .group(let id): perform("group-link-rm", ["group": .string(id), "link": .string(link), "by": by])
    }
  }

  /// Records an Open of a session's link, which clears a Slack link's new-reply mark. The Open button opens the URL
  /// itself. sbd keeps no Open time for a group's own link, so that Open sends nothing. `at` is the time of the click,
  /// because the request waits on the model's queue and a reply can arrive before sbd records it.
  func openLink(_ row: LinkRows.Row) {
    guard case .session(let id) = row.owner else { return }
    perform(
      "link-open",
      [
        "session": .string(id), "link": .string(row.link.id), "by": .string(Author.you.rawValue),
        "at": .number(Double(nowMs())),
      ])
  }

  /// Every listed session by id, whatever the Sessions list's filters hide.
  var sessionsByID: [String: SessionSummary] { Dictionary(allSessions.map { ($0.id, $0) }) { first, _ in first } }

  /// What the Done column's delete icon removes, for the confirmation.
  struct DeletePlan {
    var name: String
    /// The worktree's path, or nil when sbd made no worktree for the session.
    var worktree: String?
    /// The local branch, or nil when sbd made no worktree for the session or its PR is not merged.
    var branch: String?
    /// Whether sbd holds files that it saved from the worktree.
    var savedFiles = false

    /// What the delete icon's label and tooltip say it removes.
    var summary: String {
      var parts = ["the session"]
      if worktree != nil { parts.append("its worktree") }
      if savedFiles { parts.append("its saved files") }
      if branch != nil { parts.append("its branch") }
      return englishList(parts)
    }

    var message: String {
      var parts = ["the session \(name)"]
      if let worktree { parts.append("its worktree \(worktree) (if it is still there)") }
      if savedFiles { parts.append("the files that sbd saved from the worktree") }
      if let branch {
        parts.append("its local branch \(branch)")
        parts.append("the remote branch \(branch), only if it is still at the merged PR's head")
      }
      var text = "This stops claude, closes both terminals, and deletes " + englishList(parts) + "."
      if worktree != nil && branch == nil { text += " The branch stays, because its PR is not merged." }
      text +=
        " The conversation's transcript stays. sbd refuses a worktree with uncommitted files or commits on no remote branch, a worktree that a tool other than Supacode locked, a branch that is not at the merged PR's head, and a branch checked out in another worktree. A refusal before anything stops deletes nothing. A branch that fails its check after the worktree is gone stays, and the session and worktree are deleted anyway."
      return text
    }
  }

  nonisolated static func deletePlan(_ s: SessionSummary) -> DeletePlan {
    let merged = s.pr?.state == .merged
    let branch = s.repo != nil && merged ? s.branch : nil
    return DeletePlan(
      name: s.name, worktree: s.repo == nil ? nil : s.cwd, branch: branch,
      savedFiles: s.savedFilesFolder != nil)
  }

  /// The scope of a one-session delete. A Done session keeps the `done` scope, so sbd refuses it when it left
  /// Done after the dialog opened. Any other work session, such as an Inbox item, takes the `work` scope.
  nonisolated static func deleteScope(_ s: SessionSummary) -> RemovalScope { s.isRemovableDone ? .done : .work }

  /// Hands a session to sbd's removal job, which deletes everything `deletePlan` names after the
  /// safety checks of `rm`. The request runs in order with the other actions.
  func deleteSession(_ s: SessionSummary, resolve: [String] = []) {
    guard deleting.insert(s.id).inserted else { return }
    queueRemovals([s.id], scope: Self.deleteScope(s), resolve: resolve, finally: { self.deleting.remove(s.id) })
  }

  /// Removes the worktree and the local branch of a session whose PR merged.
  /// The session stays, so the selection stays too. sbd reruns every check
  /// first. A refusal shows in the banner.
  func cleanup(_ s: SessionSummary) {
    performOnce(s.id, in: \.cleaningUp, "cleanup", ["session": .string(s.id)])
  }

  /// Deletes the rebuildable files of a stopped session's worktree. sbd checks first. A refusal shows in the banner.
  func reclaim(_ id: String) {
    performOnce(id, in: \.reclaiming, "reclaim", ["session": .string(id)])
  }

  /// Starts a reclaimed session's restore, or with `skipCommand` ends the reclaim without it. Claude starts after.
  func restore(_ id: String, skipCommand: Bool) {
    performOnce(id, in: \.restoring, "restore", ["session": .string(id), "skipCommand": .bool(skipCommand)])
  }

  /// Removes the session and its worktree. sbd refuses, and removes nothing,
  /// when the worktree has uncommitted files, has commits that are on no remote
  /// branch, or isn't one that sbd made. With `branch`, it also deletes the
  /// local branch, and sbd refuses unless the session's PR is merged. When the
  /// branch fails its check after the worktree is gone, sbd removes the session
  /// and keeps the branch. With `onlySavedFiles`, sbd refuses when the
  /// worktree is back. The error shows in the banner.
  func delete(_ id: String, branch: Bool = false, onlySavedFiles: Bool = false, resolve: [String] = []) {
    var args: [String: JSON] = ["session": .string(id), "worktree": .bool(true), "branch": .bool(branch)]
    if onlySavedFiles { args["only_saved_files"] = true }
    perform("rm", Self.resolving(args, resolve)) { _ in
      self.deselect([id])
    }
  }

  /// `path` is the checkout to start in, for a follow-up whose checkout sbd
  /// can't find.
  func startFollowup(_ id: String, path: String? = nil) {
    var args: [String: JSON] = ["session": .string(id)]
    if let path { args["path"] = .string(path) }
    performOnce(id, in: \.starting, "followup-start", args, advance: inboxAdvance(for: id))
  }

  /// Puts the repository of a session on this Mac first in `knownRepos` at once. A New Session sheet opened before
  /// `new` returns preselects it, because the sheet's `repos` request waits for `new`. `done` takes
  /// whether sbd made the session, which an answer without the session's id doesn't show. The window's error banner
  /// shows a refusal either way.
  func create(_ args: NewSession, done: ((Bool) -> Void)? = nil) {
    guard let json = try? JSON(encoding: args).object else { return }
    // A checkout on a host can have the path of a repository on this Mac.
    if !SessionHost.namesRemote(args.host), let repo = knownRepos?.first(where: { $0.path == args.path }) {
      moveToFront(repo)
    }
    var made = false
    perform(
      "new", json,
      then: { value in
        guard let id = value["id"]?.string, !id.isEmpty else {
          self.actionError = "new: sbd's answer names no session"
          return
        }
        made = true
        self.selectUnlisted(id)
      }, finally: { done?(made) })
  }

  func loadRepos() {
    perform(
      "repos", [:],
      then: { self.knownRepos = (try? JSONCoding.convert($0, to: [KnownRepo].self)) ?? [] },
      failed: { _ in self.knownRepos = self.knownRepos ?? [] })
  }

  /// Keeps the old list when the read fails. The read can fail while sbd restarts, so it tries again each second,
  /// `tries` times in all.
  func loadHosts(tries: Int = 10) {
    let send = send
    hostsWork.async {
      let hosts = try? JSONCoding.convert(send("hosts", [:]), to: [HostStatus].self)
      Task { @MainActor in
        if let hosts {
          if self.hosts != hosts { self.hosts = hosts }
        } else if tries > 1 {
          try? await Task.sleep(for: .seconds(1))
          self.loadHosts(tries: tries - 1)
        }
      }
    }
  }

  /// Asks sbd to add the repository that holds `path` and puts it first in `knownRepos`.
  func addRepo(_ path: String, then: @escaping (Result<KnownRepo, Error>) -> Void) {
    perform(
      "repo-add", ["path": .string(path.expandingTilde)],
      then: { value in
        let result = Result { try JSONCoding.convert(value, to: KnownRepo.self) }
        if let repo = try? result.get() { self.moveToFront(repo) }
        then(result)
      },
      failed: { then(.failure($0)) })
  }

  /// Puts `repo` first in `knownRepos` and drops any other row with its path.
  private func moveToFront(_ repo: KnownRepo) {
    knownRepos = [repo] + (knownRepos ?? []).filter { $0.path != repo.path }
  }

  /// The Claude sessions that the import sheet offers. It blocks, so it runs
  /// off the main thread.
  nonisolated func importable(all: Bool, repo: String?) -> Result<ImportList, Error> {
    Result { try client.importable(all: all, repo: repo) }
  }

  nonisolated func importSessions(_ refs: [String], stop: [String]) -> Result<ImportResult, Error> {
    Result { try client.importSessions(refs, stop: stop) }
  }

  /// Clears the selected session and shows a main view. A view that the rail doesn't offer changes nothing. Sessions
  /// and Chats then come back with nothing selected.
  func show(_ view: MainView) {
    guard shownMainViews.contains(view) else { return }
    navigate {
      selection = nil
      mainView = view
    }
  }

  /// Starts sbd as a launchd agent with the `sb` that ships next to the app.
  func installService() {
    guard let sb = Self.sbPath else {
      showError("can't find sb next to the app", from: .installService)
      return
    }
    worker.async {
      let p = Process()
      p.executableURL = URL(fileURLWithPath: sb)
      p.arguments = ["service", "install"]
      let err = Pipe()
      p.standardError = err
      let result = Result { try p.run() }
      p.waitUntilExit()
      let message = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
      Task { @MainActor in
        if case .failure(let e) = result {
          self.showError("\(e)", from: .installService)
        } else if p.terminationStatus != 0 {
          self.showError(message, from: .installService)
        } else {
          self.clearError(from: .installService)
        }
        self.refresh()
      }
    }
  }

  /// The sb binary in the app bundle, or next to the app's executable in a
  /// build folder.
  static var sbPath: String? {
    let path = siblingExecutable("sb")
    return FileManager.default.isExecutableFile(atPath: path) ? path : nil
  }
}

/// An account switch that the user has not confirmed, with the sessions that
/// moving would and would not move.
struct AccountSwitch: Identifiable {
  var folder: String
  var plan: AccountMove
  /// False when the change only moves sessions to the active account.
  var switches: Bool
  var id: String { folder }
  var name: String { Account.name(ofFolder: folder) }
  var title: String { switches ? "Switch to \(name)?" : "Move sessions to \(name)?" }
  /// Whether confirming can move sessions.
  var moves: Bool { !plan.moved.isEmpty }

  /// The names of the sessions that stay on their account for one reason.
  struct StayGroup: Identifiable, Equatable {
    var reason: String
    var names: [String]
    var id: String { reason }
    /// The session's name, or the count of sessions, then the reason. sbd writes a reason as a clause that can start
    /// with a lowercase word or an identifier. The reason follows a colon and keeps its case.
    var summary: String {
      let label = names.count == 1 ? names[0] : "\(names.count) sessions"
      return "\(label): \(Wait.sentence(reason))"
    }
  }

  /// The sessions that stay on their account, one group for each reason, in the order that the plan first gives
  /// each reason. A reason names its project and account, so sessions of different projects fall in separate groups.
  var stays: [StayGroup] {
    var groups: [StayGroup] = []
    for blocked in plan.blocked {
      if let i = groups.firstIndex(where: { $0.reason == blocked.reason }) {
        groups[i].names.append(blocked.name)
      } else {
        groups.append(StayGroup(reason: blocked.reason, names: [blocked.name]))
      }
    }
    return groups
  }
}
