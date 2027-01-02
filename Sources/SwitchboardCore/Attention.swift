import Foundation

/// A tool call that the main session waits on: a running tool, a permission
/// prompt, or a question.
public struct ToolCall: Codable, Equatable, Sendable {
  public var tool: String
  public var summary: String
  /// Milliseconds since the epoch.
  public var since: Int64
  /// The call's tool_use_id. PermissionRequest carries none.
  public var id: String?
  /// The call's input, which pairs a PermissionRequest with its PostToolUse.
  public var input: JSON?
}

/// A tool call that started and has not finished, as `SessionFacts.openCalls` holds it.
public struct OpenCall: Codable, Equatable, Sendable {
  /// The subagent that made the call, or nil for the main session.
  public var agent: String?
  public var tool: String
  public var input: JSON?
}

/// Why sbd can't read a session's host, and what the session looked like when that began.
public struct UnreadHost: Codable, Equatable, Sendable {
  /// When the `link_down` was recorded.
  public var since: Int64
  public var host: String
  /// The link's error, or nil when the link gave none.
  public var why: String?
  /// The session's state when the link dropped, which the session keeps until `link_up`.
  public var state: AttentionState?
}

/// What a session's events say about it. sbd applies each event as it
/// arrives. At startup, sbd applies the whole event log again.
public struct SessionFacts: Codable, Equatable, Sendable {
  /// True from claude's SessionStart until claude ends or exits.
  public var live = false
  public var turnRunning = false
  /// True from the SessionEnd of a `/clear` or a `/resume` in a running claude until the SessionStart that follows, or
  /// until claude ends.
  public var switchingConversation = false
  public var turnStarted: Int64?
  /// When the last turn that ran ended. Each Stop moves it, and so does a StopFailure, an Escape, or claude's exit
  /// that ends a running turn. The idle prompt after a Stop does not move it.
  public var lastTurnEnd: Int64?
  public var runningTool: ToolCall?
  /// The tool calls of the main session and its subagents that started and have not finished, by `tool_use_id`.
  /// A turn's end closes the main session's calls, and claude's exit closes every call. A SessionEnd for `/clear` or
  /// `/resume` keeps the subagents' calls, because a background subagent outlives it.
  public var openCalls: [String: OpenCall] = [:]
  /// When the last main Stop listed a running background task that makes tool calls, such as a subagent. A later
  /// main Stop that lists none clears it, and so does claude's exit. A task that started while sbd was down sent
  /// PreToolUse hooks that sbd lost, so `openCalls` can miss its calls.
  public var callerListedAt: Int64?
  /// Whether a main-session PreToolUse without a `tool_use_id` came in the current turn. No PostToolUse can close
  /// such a call, so only the main session's turn end clears it.
  public var unpairedCall = false
  /// The subagents that sent a PreToolUse without a `tool_use_id`. A background subagent outlives the main turn, so
  /// only that subagent's SubagentStop or claude's exit clears it. A SessionEnd for `/clear` or `/resume` keeps it.
  public var unpairedAgents: Set<String> = []
  public var openPermission: ToolCall?
  public var openQuestion: ToolCall?
  /// The number of prompts that the user sent. A subagent's result also
  /// arrives as a prompt. This count leaves it out.
  public var prompts = 0
  /// The number of messages from other Claude sessions that started a turn. `prompts` leaves them out.
  public var peerPrompts = 0
  /// The prompts that the user or another session sent.
  public var outsidePrompts: Int { prompts + peerPrompts }
  public var lastReply: String?
  /// Whether a prompt arrived after `lastReply` was written. When that prompt's turn ended without a Stop, the
  /// session never answered the prompt, and an ask in the reply is still open.
  public var promptSinceReply = false
  /// True when a prompt that the user sent arrived after `lastReply` was written. Nil otherwise.
  public var userPromptSinceReply: Bool?
  public var lastActivity: Int64 = 0
  /// `lastActivity` without the `ack` and `unack` events. An acknowledgment says that the user saw the item, not that
  /// the user still wants what the session offered.
  public var lastActivityBesidesAck: Int64 = 0
  /// The number of replies that claude finished in the main session. Only a
  /// chat's or a Manager conversation's summary shows it.
  public var replies = 0
  /// The replies that the user read, from `chat-read` events. It is nil for a
  /// session that has no `chat-read` event, which sbd migrates at startup.
  public var repliesRead: Int?
  /// The time of the last reply or of the last prompt that the user sent.
  public var lastMessageAt: Int64?
  /// When claude last reported SessionStart.
  public var lastStart: Int64?
  /// The transcript that the last SessionStart named, in the account that
  /// claude runs under. Claude creates the file at the conversation's first
  /// prompt.
  public var transcriptPath: String?
  /// When sbd last started or resumed claude.
  public var lastLaunch: Int64?
  /// When claude last ended, stopped, or exited.
  public var lastExit: Int64?
  /// The prompt that the last launch passed to claude, if any.
  public var lastLaunchPrompt: String?
  /// The prompts that sbd put back in the queue since the last launch because claude never read them. The `sent` event
  /// of a pause's hold records one, and so do `trust_closed`, `account_closed`, `servers_closed`, and
  /// `code_mode_refused`. sbd puts a launch's prompt back once, so it skips a prompt that this holds. It holds an
  /// earlier launch's prompt only after a restart, when the store refused an event.
  public var putBackPrompts: Set<String> = []
  /// What caused the last launch, when it resumed a conversation.
  public var lastResumeTrigger: LaunchTrigger?
  /// The launch whose trust dialog opened a trust card. sbd opens no second card for it, unless `trust_closed` with
  /// `left` cleared this and the dialog shows again.
  public var trustLaunch: Int64?
  /// Whether claude exited at the workspace trust dialog since its last launch.
  public var exitedAtTrust = false
  /// What sbd recorded about the last new MCP servers dialog. A launch clears it.
  public var serversRecord: Box<ServersLaunch>?
  /// Whether claude exited or stopped at the account dialog since its last launch. sbd then starts it again only
  /// for a new message, because the next start shows the dialog again.
  public var exitedAtAccountDialog = false
  /// Whether the last launch resumed a conversation, and claude has since taken no prompt of the main session and
  /// forked no conversation.
  public var resumeUnprompted = false
  /// Whether an account card opened since the last resume.
  public var accountCardSinceResume = false
  /// The last launch whose claude refused to resume for Code Mode. sbd reads a launch's refusal once.
  public var codeModeRefusedLaunch: Int64?
  /// Where claude found Code Mode off when it refused a resume that already had Code Mode on, since the last launch.
  public var codeModeRefusal: CodeModeRefusal?
  /// Whether the last launch's agent took a prompt and reported no SessionStart, so it runs none of sbd's hooks, as
  /// `hooks-missing` records. The next launch and the next SessionStart clear it.
  public var hooksMissing = false
  /// Whether more than one Codex thread could be the session's, so sbd adopted none, as `thread-ambiguous`
  /// records. The next launch, the next SessionStart, and `thread-adopted` clear it.
  public var threadAmbiguous = false
  /// Whether the main session sent any hook since the last launch. Claude
  /// sends none while the trust dialog shows.
  public var hookSinceLaunch = false
  /// Whether sbd holds a message because the screen has shown no prompt box for `Service.promptBoxMs`, as `prompt_box`
  /// records. A turn's start, a launch, a SessionStart, and claude's exit clear it.
  public var promptBoxMissing = false
  /// Whether the last launch's claude stopped at a startup screen that sbd can't read, as `startup_screen` records.
  /// A launch and any hook of the main session clear it. A SessionEnd leaves `.exited` as it is.
  public var startupScreen: StartupScreen?
  /// Whether sbd recorded that the last launch's claude ended, and whether a message was sent since. `launch_ended`,
  /// `trust_closed`, `servers_closed`, and `account_closed` record an end too, when no earlier event did and they have
  /// no `left`. The SessionEnd of `/clear` or `/resume` is no end. A launch clears it. `running` clears a recorded end,
  /// and `launch_seen` clears `.sentUnread`.
  public var launchEnd: LaunchEnd?
  /// Set while a prompt that sbd launched claude with or started to paste has no UserPromptSubmit yet. It holds the
  /// launch's or the `pasting` event's time, or the time of a later SessionStart, as `Service` moves its in-flight
  /// window. A built-in command's paste does not set it, because Claude Code sends no UserPromptSubmit for one.
  /// `requeued` clears it, and so do `trust_closed` and `servers_closed` without `left`, because each moves the
  /// message to the queue.
  /// For a Codex session that runs none of sbd's hooks, `rollout-turn-ended` clears it once the rollout shows the
  /// prompt's turn ended.
  public var promptOnItsWaySince: Int64?

  /// How long a prompt that sbd passed at launch counts as pending when claude takes none. Past it, the session
  /// reads Needs you again, so a claude that hangs before it takes the prompt does not hide.
  public static let launchPromptWindowMs: Int64 = 5 * 60_000

  /// The trigger of the refused resume while sbd's retry with Code Mode on has not launched claude: the last launch is
  /// the refused one, and the refusal left no reason for the user. The tick launches the retry while it is due, so a
  /// retry whose launch failed runs again, also after sbd restarts. It reads only other facts, because each byte of
  /// `SessionFacts` adds to the stack frames of `Attention`.
  public var codeModeRetry: LaunchTrigger? {
    guard let refused = codeModeRefusedLaunch, refused == lastLaunch, codeModeRefusal == nil else { return nil }
    return lastResumeTrigger ?? .pending
  }

  /// Whether a prompt that sbd passed at launch or pasted is still waiting for claude to take it. It stops
  /// waiting when claude ends after the prompt was sent, and when `launchPromptWindowMs` passes.
  public func launchPromptPending(now: Int64) -> Bool {
    guard let since = promptOnItsWaySince, now - since < Self.launchPromptWindowMs else { return false }
    return lastExit.map { $0 < since } ?? true
  }

  /// Whether the last launch passed a prompt to an agent that has sent no hook and has not ended since.
  public var launchPromptUnread: Bool {
    guard lastLaunchPrompt?.isEmpty == false, !hookSinceLaunch else { return false }
    return lastExit.map { $0 < (lastLaunch ?? 0) } ?? true
  }

  /// Whether the session's first prompt is on its way. `launchPromptPending` leaves out a built-in command, because
  /// Claude Code sends no UserPromptSubmit for one. Here a launch with one counts until the same window passes.
  func firstPromptStarting(now: Int64) -> Bool {
    launchPromptPending(now: now) || (launchPromptUnread && now - (lastLaunch ?? 0) < Self.launchPromptWindowMs)
  }

  /// Background jobs that run under claude, as the last `job` event counted
  /// them. A job sends no hooks, so sbd's tick finds it in the process list.
  public var jobs = 0
  /// When the last background job exited, until the next turn starts or
  /// stops. An event records the exit, so it replays after a restart.
  public var jobsEndedAt: Int64?
  /// Subagents that started and have not stopped.
  public var subagents: Set<String> = []
  /// When a subagent last started, stopped, or sent a hook. Other activity
  /// does not move it, so a subagent that lost its SubagentStop stops holding
  /// the session `Attention.subagentQuietMs` after it.
  public var lastSubagentEvent: Int64?
  /// When the state last changed. `Attention.track` sets it.
  public var stateSince: Int64 = 0
  public var lastState: AttentionState?
  /// The reason line of a wait that resolved with `notify`. The next prompt,
  /// or a new wait, clears it.
  public var waitOutcome: String?
  /// The kind of the wait whose outcome `waitOutcome` holds.
  public var waitOutcomeKind: Wait.Kind?
  /// Open and deferred permission prompts and questions, oldest first.
  public var cards: [Card] = []
  /// Why the open prompt's card left while the prompt stayed open.
  public var cardGone: CardGone?
  /// Messages that sbd sent on its own, such as a wait's outcome, until
  /// claude reports each one as a prompt.
  public var sbdMessages: [String] = []
  /// The session's PR, as the GitHub poller last read it.
  public var pr: PullRequest?
  /// When the `pr` event that set `pr` was recorded.
  public var prRead: Int64?
  /// The id of the live session that owns the PR this session works on, when sbd refused to link it here. A `pr`
  /// event clears it.
  public var prOwner: String?
  /// The number of the PR on the folder's branch that sbd refused to show, because the session keeps its first PR.
  public var refusedPR: Int?
  /// The number of every PR that the session has had, including one that
  /// dropped out since.
  public var prNumbers: Set<Int> = []
  /// The PR's comments from `GitHub.bodyAuthors`, with their bodies.
  public var prComments: [PRComment] = []
  /// The branch that the session's folder has checked out, as the poller last
  /// read it. Nil until the folder's branch differs from `Session.branch`.
  public var branch: String?
  /// What the folder had checked out when sbd last read it. nil for a session whose worktree sbd doesn't recreate, and
  /// until the first read. The box keeps `SessionFacts` small enough for the server threads' stacks.
  public var worktreeHead: Box<WorktreeHead>?
  /// The uncommitted files in the folder, which the poller counts once the
  /// PR has merged or closed.
  public var dirty: Int?
  /// Whether the folder no longer exists, as the poller found when its count
  /// failed. A count that failed for another reason leaves this false.
  public var folderGone = false
  /// Whether the folder's HEAD is on a remote's default branch, as the poller last found it for a work session
  /// that never had a PR. A `worktree` event without the field reads false. A turn that starts resets it to false
  /// until the poller's next count.
  public var headOnDefault = false
  /// What the cleanup checks of the last `worktree` event found.
  public var cleanupChecked: CleanupStatus?
  /// The folder's commits ahead of and behind the branch that it pushes to, as the poller last counted them while
  /// the session's open PR conflicted. nil when git could not count them, as for a branch that was never pushed. The box
  /// keeps `SessionFacts` small enough for the server threads' stacks.
  public var remoteBranch: Box<BranchDivergence>?
  /// The removal that a `cleanup` event recorded.
  public var cleanedUp: CleanupStatus?
  /// Whether `sb cleanup` can remove the worktree, or whether it did. The
  /// poller records the count before the finished PR's `pr` event, so this
  /// returns the checks' result only once the PR reads merged and the count
  /// reads clean.
  public var cleanup: CleanupStatus? {
    if let cleanedUp { return cleanedUp }
    guard pr?.state == .merged, dirty == 0 else { return nil }
    return cleanupChecked
  }
  /// The id of the event that last wrote `lastReply`: a main Stop, or a `reconciled` or `imported` event that carried
  /// the reply. It names the reply's Inbox item. A prompt leaves it, so the item keeps its ref when the prompt's turn
  /// ends without a Stop.
  public internal(set) var lastReplyEvent: Int64 = 0
  /// True when a Stop carried `lastReply` and no turn started since. Nil otherwise.
  var replyEndedTurn: Bool?
  /// The id that a `triage` event must name to be the summary of the last reply: the last Stop's, or that of the
  /// `reconciled` event that carried the text of a Stop without text. It is 0 after a prompt, and after sbd reads any
  /// other new reply from the transcript, because neither gets a summary.
  public var lastStop: Int64 = 0
  /// The summary of the last reply, once a `triage` event that names `lastStop`
  /// recorded it. The box keeps `SessionFacts` small enough for the server threads' stacks.
  public var triage: Box<TriageSummary>?
  /// The card that the session wrote with `sb summary set` during its
  /// current turn, and the id of its event. The box keeps `SessionFacts` small enough for the server threads'
  /// stacks.
  public var sessionSummary: Box<TriageSummary>?
  public var sessionSummaryId: Int64 = 0
  /// Whether the turn of `sessionSummary` has ended at a main Stop. The next main Stop drops the card. So does a later
  /// turn's reply that sbd reads from the transcript.
  public var sessionSummaryStopped = false
  /// The messages that sbd still has to deliver, the ones that answered the current item, and the prompt of the last
  /// launch, or nil for none. A submit of a decision list answers no item here. `submittedDecisionsRef` names the last
  /// item whose list was submitted.
  /// The box keeps `SessionFacts` small enough for the server threads' stacks.
  var trackedMessages: Box<[TrackedMessage]>?
  /// What the session is for, which a model wrote from the session's first prompt. It is nil when the prompt didn't
  /// say, or when no model read the prompt. Later prompts, a `/clear`, and a `conversation-reset` keep it.
  /// The box keeps `SessionFacts` small enough for the server threads' stacks.
  public var goal: Box<String>?
  /// The model's brief of the PR, from the last `mergeBrief` event that has one. The box keeps `SessionFacts` small
  /// enough for the server threads' stacks.
  public var mergeBrief: Box<PRBrief>?
  /// The attempts to write a PR brief. The box keeps `SessionFacts` small enough for the server threads' stacks.
  public var briefAttempts: Box<PRBriefAttempts>?
  /// The model's TL;DR of a card's plan, from the last `planBrief` event that has one. The box keeps
  /// `SessionFacts` small enough for the server threads' stacks.
  public var planBrief: Box<PlanBrief>?
  /// When sbd called the model for a summary, within the last hour.
  public var summaryCalls: [Int64] = []
  /// When the user last sent the session a prompt or answered its card, or 0.
  public var lastTouched: Int64 = 0

  /// When the user last touched the session or, per `viewed`, looked at it.
  public func lastSeen(viewed: Int64) -> Int64 { max(lastTouched, viewed) }
  /// When sbd continued the session on its own, within the last hour.
  public var autoContinues: [Int64] = []
  /// The main session's last turn, when it ended in a StopFailure and no prompt or Stop came after it. The box
  /// keeps `SessionFacts` small enough for the server threads' stacks.
  public var turnFailure: Box<TurnFailure>?
  /// The session's last move to another account. The box keeps `SessionFacts` small enough for the server threads'
  /// stacks.
  public var accountMove: Box<AccountMoveFact>?
  /// When sbd tried to continue a turn that stopped on a failed login, within the last hour. A send that failed
  /// counts too.
  public var loginResumes: [Int64] = []
  /// When sbd last delivered the message that continues a turn that stopped on a failed login.
  public var loginResumeSent: Int64?
  /// The PRs that the session's open PR waits on, as the poller last found them.
  public var dependencies: [Dependency] = []
  /// What a docket row's `docket` events say.
  public var docket = DocketStatus()
  /// The last merge that sbd ran. The box keeps `SessionFacts` small enough for the server threads' stacks.
  public var merge: Box<MergeAttempt>?
  /// The last review request that sbd ran. The box keeps `SessionFacts` small enough for the server threads' stacks.
  public var reviewRequest: Box<ReviewRequestAttempt>?
  /// The Inbox item that the user acknowledged during this turn. The box keeps `SessionFacts` small enough for the
  /// server threads' stacks.
  public var acknowledgment: Box<Acknowledgment>?
  /// When sbd recorded the last `ack`. Unlike `acknowledgment`, it outlasts the turn.
  public var lastAcknowledged: Int64?
  /// The `lastAcknowledged` before the last `ack`, which an `unack` puts back. It holds only one earlier time.
  public var ackBeforeLast: Int64?
  /// The watch over the session while it is paused. The box keeps `SessionFacts` small enough for the server threads'
  /// stacks.
  public var pauseWatch: Box<PauseWatch>?
  /// The rule's Inbox item that the user last answered with a message.
  public var request: InboxRequest?
  /// Claude Code's permission mode, as the last main-session hook or launch
  /// reported it. SessionStart carries none, so a launch without a mode
  /// leaves it unknown until the next hook.
  public var permissionMode: String?
  /// When a `pr` event first showed the PR open and not a draft. An event
  /// with a draft, a merged or closed PR, or no PR clears it.
  public var readySince: Int64?
  /// The decisions that the user started to answer, from the first answer
  /// until a submit or a discard.
  public var decisionList: DecisionList?
  /// The ask whose turn has not ended, from its `decision_asked` until that turn's Stop.
  public var clarifying: Clarifying?
  /// The first ask about a decision of the open list, while that list is open and fresh. `Attention.rules`
  /// returns its verdict and `Triage.liveItem` its item, so the clarifying turns change neither.
  public var heldAsk: Box<DecisionAsk>?
  /// The newest reply that asked something, which `applyLastAsk` tracks. `keptAsk`, `openAsk`, and `askReply` read it.
  public var lastAsk: Box<LastAsk>?
  /// The newest main reply with text that sbd has read, which `applyLastAsk` tracks. A Stop without text leaves it.
  /// `mainReply` and the reducer's `reconciled` case read it through `hasRead`, which tells that a `reconciled` event
  /// carries it again.
  public var readReply: String?
  /// What sbd found for each draft's reply target.
  public var draftReplies = DraftReplyFacts()
  /// The `GroupContext.fingerprint` of the group context that the session last heard, from its launch or from a
  /// change notice. An empty string means the session was in no group. Nil before the first `group_context_heard`.
  public var groupContextHeard: String?
  /// The ref of the item whose decisions the last accepted submit sent.
  /// It matters only while that item is the session's item.
  public var submittedDecisionsRef: String?
  /// The message that the last accepted submit sent.
  public var submittedDecisionsMessage: String?
  /// Whether the last accepted submit's message reached claude, or nil before any submit.
  public var decisionsDelivery: DecisionsDelivery?
  /// Whether the last accepted submit's message is the prompt of a launch, and no prompt has reached claude since. Only
  /// then can a failed launch put that message back in the queue.
  var submitAwaitsLaunch = false
  /// When the PR entered its board column, or when the session's PR last
  /// changed. `noteBoard` sets it.
  public var boardSince: Int64?
  /// The PR's last move back on the board. It clears when the PR gets back to
  /// the column it left, or when the session's PR changes or goes away.
  /// `noteBoard` sets it.
  public var boardBack: Box<BoardMove>?
  /// Set from a `link_down` until the next `link_up`: sbd can't read the session's host, so the events that
  /// would update these facts are not arriving.
  public var unread: UnreadHost?
  /// What the last `box` event says about the devbox of the session's host, until `link_up` or the next `box`.
  public var box: Box<BoxFact>?
  /// The artifacts that the session published, in first-publish order.
  public var artifacts: [SessionArtifact] = []
  /// The links of known kinds that sbd found in the session's prompts and sent Slack messages, in first-sighting
  /// order.
  public var links: [ExternalLink] = []
  /// When the user last opened each page from Switchboard, keyed by `ExternalLink.pageKey` of its URL, from
  /// `link-opened` events.
  public var linkOpened: [String: Int64] = [:]
  /// The operator's `needsYou` reports that the user has not answered or acknowledged, oldest first.
  public var openReports: [OperatorReport] = []
  /// The reports that the latest `ack` closed, oldest first. An `unack` reopens them. It is empty while a report
  /// is open, because a new report clears it. A `conversation-reset` clears it too, because the new conversation
  /// never saw those reports.
  public var acknowledgedReports: [OperatorReport] = []
  /// The session that owns each routed report, by report id, from the operator's `report-routed` events.
  public var reportOwners: [Int64: String] = [:]
  /// The Manager conversation that handed off the wait message that the operator works on: the `handedFrom` of
  /// the last `sent` event, or nil when that event has none.
  public var workFrom: String?
  /// The operator's asks and waits that this session owns. sbd sets them with `OperatorItems.assign`, and no event
  /// folds them.
  public var operatorItems = OperatorItems()
  /// The input context of a Manager conversation's latest turn, from its `context` events. Nil since a `/clear`
  /// or a compaction until the next turn's read.
  public var contextTokens: Int?
  /// The sessions that the session created or that `sb parent` linked under it, less those it unlinked. A removed
  /// session stays in it.
  public var spawned: Set<String> = []
  /// The key of the end hint that the user dismissed last.
  public var endHintDismissed: String?
  /// The Operator chat's finished task, from its last `task-done`. The user's next message, a
  /// `conversation-reset`, and the user's `/clear` in the pane clear it. The box keeps `SessionFacts` small enough
  /// for the server threads' stacks.
  public var taskDone: Box<TaskDone>?
  /// The main session's `UserPromptSubmit` events in its current conversation, each of which starts a turn. The
  /// conversation started at the last `conversation-reset` or at the user's last `/clear` in the pane.
  public var turnsSinceReset = 0
  /// When the session's current conversation started, from its last `conversation-reset` or the user's last `/clear`
  /// in the pane.
  public var conversationStarted: Int64?
  /// The Claude session ids of the conversations that the session had before each `conversation-reset`.
  public var pastConversations: [String] = []
  /// The times that the user acted to move the session on, over all its conversations. The box keeps `SessionFacts`
  /// small enough for the server threads' stacks.
  public var interventions = Box(InterventionLog())

  /// The event that says in `shown` whether the screen of a session with a held message shows a prompt box.
  public static let promptBoxEvent = "prompt_box"

  /// The event that says in `known` whether sbd can read what claude shows before its first hook.
  public static let startupScreenEvent = "startup_screen"
  /// What sbd records when it finds a launch's claude stopped before its SessionStart and the log holds no end of
  /// it. Only `launchEnd` and `startupScreen` read it, so it ends no turn, card, or ask.
  public static let launchEndedEvent = "launch_ended"
  /// What sbd records when a read of the host shows claude running after a message that sbd stored while it couldn't
  /// read the host. That message then waited for this claude.
  public static let launchSeenEvent = "launch_seen"

  /// The hook events that sbd's settings file subscribes claude to.
  public static let hookKinds = [
    "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
    "PermissionRequest", "Notification", "Stop", "StopFailure", "SubagentStart", "SubagentStop",
  ]

  /// The kinds of the events that move `lastActivity`, which holds off the
  /// idle stop and the Stale state. They are claude's hooks, and the sbd
  /// events that the user, the session, or a launch caused. Every other kind,
  /// such as a poller's report, sbd's view of the process, or a kind that sbd
  /// starts to record later, does not count. `idle` stands in for a Stop that
  /// claude did not send. A refusal in the pane sends no hook, so
  /// `dialog_closed` and `card_closed` can be the only record of the answer.
  static let activityKinds = Set(hookKinds).union([
    "Interrupt",
    "created", "imported", "followup", "started", "resumed", "followup-started", "sent", "answered",
    "dialog_closed", "card_closed", "wait", "wait-cleared", "note", "note-removed", "note-resolved", "done", "undone",
    "account-moved", "account-move-skipped", "idle", "ack", "unack",
  ])

  public init() {}

  /// Whether claude reported its start and has not ended. Unlike `live`, it stays true through `/clear` and `/resume`.
  public var claudeRuns: Bool { live || switchingConversation }

  /// Whether the claude that the last launch started has reported its SessionStart.
  public var startedSinceLaunch: Bool { (lastStart ?? 0) >= (lastLaunch ?? 0) }

  /// Whether the agent runs none of sbd's hooks, or has sent none since its launch. `turnRunning` is then false during a
  /// turn too.
  public var hidesTurns: Bool { hooksMissing || !hookSinceLaunch }

  /// The id of the event that carried `lastReply`, while the reply ends the last turn that sbd saw. It is nil while a turn
  /// runs, after a turn that ended without a reply, such as one that the user interrupted, and after sbd read the reply
  /// from the transcript, which can be text from the middle of a turn. It is nil too while the agent hides its turns.
  public var finishedReply: Int64? { replyEndedTurn == true && !hidesTurns ? lastReplyEvent : nil }

  mutating func changeInterventions(_ change: (inout InterventionLog) -> Void) {
    var log = interventions.value
    change(&log)
    if log != interventions.value { interventions = Box(log) }
  }

  public mutating func apply(_ event: Event) {
    if let hook = event.late {
      applyLate(hook, ranAt: event.ranAt)
      return
    }
    let d = event.data
    changeInterventions { $0.apply(event) }
    if SessionFacts.activityKinds.contains(event.kind) {
      lastActivity = max(lastActivity, event.t)
      if event.kind != "ack", event.kind != "unack" {
        lastActivityBesidesAck = max(lastActivityBesidesAck, event.t)
      }
    }
    let userPrompt = isUserPrompt(event)
    let turnWasRunning = turnRunning
    let reply = mainReply(event)
    // Only an acknowledgment needs the snapshot. Startup replay applies every event, so most events skip it.
    let promptsBefore = acknowledgment == nil ? nil : openPrompts
    let pauseBefore = pauseWatch.flatMap { $0.woke == nil ? WakeTriggers(self) : nil }
    let touchedBefore = lastTouched
    applyWait(event, userPrompt: userPrompt)
    applyArtifact(event)
    applyLinks(event)
    applyConversation(event)
    applyOpenCalls(event)
    // A subagent's tool calls don't change what the main session waits on.
    let fromSubagent = event.fromSubagent
    let tool = d["tool_name"]?.string ?? ""
    if !fromSubagent, let mode = d["permission_mode"]?.string { permissionMode = mode }
    if !fromSubagent, event.kind == "SessionStart" {
      // In a claude that already sent a hook, `resume` is a `/resume` in the pane. sbd can miss the first hooks, and then
      // another transcript shows that the conversation changed. An account move keeps the transcript's file name.
      let file = { (path: String?) in path.map { ($0 as NSString).lastPathComponent } }
      let isOther = file(transcriptPath).map { $0 != file(d["transcript_path"]?.string) } ?? false
      switch d["source"]?.string {
      case "compact": break
      case "startup", "clear": replyEndedTurn = nil
      default:
        if hookSinceLaunch || isOther { replyEndedTurn = nil }
      }
    }
    if !fromSubagent, SessionFacts.hookKinds.contains(event.kind) {
      hookSinceLaunch = true
      // A stopped claude can send its SessionEnd after sbd recorded its end at the screen.
      if event.kind != "SessionEnd" || startupScreen != .exited { startupScreen = nil }
    }
    // SubagentStart and SubagentStop carry agent_id too, so this covers them.
    if fromSubagent { lastSubagentEvent = event.t }
    if let prompt = event.putBackPrompt { putBackPrompts.insert(prompt) }
    switch event.kind {
    case "SessionStart":
      live = true
      switchingConversation = false
      lastStart = event.t
      hooksMissing = false
      threadAmbiguous = false
      promptBoxMissing = false
      if promptOnItsWaySince != nil { promptOnItsWaySince = event.t }
      transcriptPath = d["transcript_path"]?.string
      if d["source"]?.string == "clear" {
        turnsSinceReset = 0
        conversationStarted = event.t
      }
    case "running":
      live = true
      // The read behind this event can have begun before the message. `launch_seen` says when one began after it.
      if launchEnd != .sentUnread { launchEnd = nil }
    case "account-moved":
      transcriptPath = nil
    case ConversationReset.event:
      transcriptPath = nil
      replyEndedTurn = nil
      turnsSinceReset = 0
      conversationStarted = event.t
      acknowledgedReports = []
      if let from = d["from"]?.string { pastConversations.append(from) }
    case "docket":
      docket.apply(d)
    case SessionNamer.event:
      goal = goal ?? d["goal"]?.string.map(Box.init)
    case "started", "resumed":
      // `started` launches a claude that resumes no conversation.
      if event.kind == "started" { replyEndedTurn = nil }
      lastLaunch = event.t
      hooksMissing = false
      threadAmbiguous = false
      promptBoxMissing = false
      lastLaunchPrompt = d["prompt"]?.string
      putBackPrompts = []
      lastResumeTrigger = event.kind == "resumed" ? d["trigger"]?.string.flatMap(LaunchTrigger.init) : nil
      exitedAtTrust = false
      serversRecord = nil
      exitedAtAccountDialog = false
      codeModeRefusal = nil
      hookSinceLaunch = false
      startupScreen = nil
      launchEnd = nil
      promptOnItsWaySince =
        lastLaunchPrompt.map { !$0.isEmpty && !SlashCommand.isBuiltIn(prompt: $0) } == true ? event.t : nil
      permissionMode = d["permission_mode"]?.string
    case "imported":
      // The transcript's last line, not the import, is the session's last activity.
      if let t = d["lastActivity"]?.int {
        lastActivity = Int64(t)
        lastActivityBesidesAck = lastActivity
      }
      setLastReply(d["lastReply"]?.string, from: event)
      // A reply means that the user sent a prompt before it.
      if d["hasReplies"]?.bool == true { prompts = max(prompts, 1) }
    case "code_mode_refused":
      codeModeRefusedLaunch = d["launch"]?.int.map(Int64.init)
      if d["retry"]?.bool == false { codeModeRefusal = d["cause"]?.string.flatMap { CodeModeRefusal(rawValue: $0) } }
    case "job":
      let count = d["count"]?.int ?? 0
      if count == 0, jobs > 0 { jobsEndedAt = event.t }
      jobs = count
    case "SessionEnd", "stopped", "exited":
      switchingConversation = event.keepsClaude && claudeRuns
      live = false
      lastExit = event.t
      promptBoxMissing = false
      if startupScreen == .unread { startupScreen = .exited }
      if !switchingConversation { noteLaunchEnd() }
      jobs = 0
      endTurn()
      subagents = []
    case "pasting":
      if !SlashCommand.isBuiltIn(prompt: d["text"]?.string ?? "") { promptOnItsWaySince = event.t }
    case "requeued", "rollout-turn-ended":
      promptOnItsWaySince = nil
    case "UserPromptSubmit" where !fromSubagent:
      promptOnItsWaySince = nil
      if userPrompt { prompts += 1 }
      if Attention.isPeerMessage(d["prompt"]?.string ?? "") { peerPrompts += 1 }
      turnsSinceReset += 1
      promptSinceReply = true
      if userPrompt { userPromptSinceReply = true }
      // The user's prompt reopens the Operator chat's task. A prompt typed in the terminal records no `sent`. A
      // message queued during the turn records its `sent` before that turn's `task-done`.
      if userPrompt { taskDone = nil }
      startTurn(event.t)
      jobsEndedAt = nil
      runningTool = nil
      openPermission = nil
      openQuestion = nil
    case "PreToolUse" where !fromSubagent:
      startTurn(event.t)
      let call = Attention.call(tool, d, event.t)
      if tool == "AskUserQuestion" {
        openQuestion = call
      } else if d["tool_input"]?["run_in_background"]?.bool != true {
        runningTool = call
      }
    case "pause-denied":
      // Claude sends no PostToolUse for a denied call.
      let denied = d["tool_use_id"]?.string
      if let open = openQuestion, open.id == denied { openQuestion = nil }
      if let running = runningTool, running.id == denied { runningTool = nil }
    case "PermissionRequest" where !fromSubagent && d[Card.releasedKey] == nil:
      let call = Attention.call(tool, d, event.t)
      if tool == "AskUserQuestion" {
        if openQuestion == nil { openQuestion = call }
      } else {
        openPermission = call
      }
    case "PostToolUse" where !fromSubagent, "PostToolUseFailure" where !fromSubagent:
      let id = d["tool_use_id"]?.string
      if tool == "AskUserQuestion" { openQuestion = nil }
      if let running = runningTool, Attention.same(running, tool, id) { runningTool = nil }
      // A PermissionRequest has no tool_use_id, so its tool and input pair it
      // with the call that finished. A prompt known only from a Notification
      // has no tool, so any finished call clears it.
      if let open = openPermission,
        open.tool == Attention.notificationPromptTool || (open.tool == tool && open.input == d["tool_input"])
      {
        openPermission = nil
      }
    case "Notification":
      switch d["notification_type"]?.string ?? "" {
      case "permission_prompt", "elicitation_dialog":
        // A prompt that no PermissionRequest reported, such as one from a hook
        // that failed.
        if openPermission == nil && openQuestion == nil && turnRunning {
          openPermission = ToolCall(
            tool: Attention.notificationPromptTool, summary: d["message"]?.string ?? "a prompt", since: event.t)
        }
      case "idle_prompt" where !fromSubagent:
        // Claude Code reports the idle prompt 60 s after a Stop. It sends none
        // after Escape.
        endTurn()
      default:
        break
      }
    // A subagent's Stop carries the subagent's text, and the main session's turn still runs.
    case "Stop" where !fromSubagent:
      endTurn()
      jobsEndedAt = nil
      setLastReply(d["last_assistant_message"]?.string, from: event)
      if lastReplyHasText { replyEndedTurn = true }
    case SessionFacts.promptBoxEvent:
      promptBoxMissing = d["shown"]?.bool == false
    case SessionFacts.launchEndedEvent:
      if startupScreen == .unread { startupScreen = .exited }
      noteLaunchEnd()
    case SessionFacts.launchSeenEvent:
      if launchEnd == .sentUnread { launchEnd = nil }
    case SessionFacts.startupScreenEvent:
      startupScreen = d["known"]?.bool == false ? .unread : nil
    case "hooks-missing":
      hooksMissing = true
    case "thread-ambiguous":
      threadAmbiguous = true
    case "thread-adopted":
      threadAmbiguous = false
      transcriptPath = d["transcript_path"]?.string
    case "action-required":
      // Codex's pane title shows its own approval dialog, which sends no hook.
      if d["shown"]?.bool == true {
        if openPermission == nil && openQuestion == nil {
          openPermission = ToolCall(tool: Attention.notificationPromptTool, summary: "a prompt", since: event.t)
        }
      } else if openPermission?.tool == Attention.notificationPromptTool {
        openPermission = nil
      }
    case "StopFailure" where !fromSubagent, "idle", "Interrupt":
      // Claude can go on after a Stop that a hook blocked, and then fail. sbd also records idle after a normal Stop.
      if event.kind != "idle" { replyEndedTurn = nil }
      // An API, login, or usage limit error ends the turn without a Stop. So
      // does Escape, which sbd finds out from `claude agents` and records as
      // idle, and which Codex reports with Interrupt. `applyTurnFailure` keeps the error.
      endTurn()
    case "skill_blocked":
      // Claude Code sends no Stop after it blocks a prompt. A subagent's blocked call leaves the main call running.
      if d["via"]?.string == "prompt" {
        endTurn()
      } else if let running = runningTool, SkillCommand.tools.contains(running.tool) {
        runningTool = nil
      }
    case "link_down":
      // A second `link_down` keeps the first one's time and state: the facts stopped updating at the first.
      if unread == nil {
        unread = UnreadHost(
          since: event.t, host: d["host"]?.string ?? "", why: d["error"]?.string, state: lastState)
      }
    case "link_up":
      unread = nil
      box = nil
    case "box":
      box = BoxFact(d).map(Box.init)
    case "reconciled":
      // Reconciliation also runs when only activity advanced, and then carries the reply the user already answered.
      if let reply = d["lastReply"]?.string, !hasRead(reply) {
        // A Stop without text left its own summary undone, so the text that follows it can get that one. After any
        // other reply the text can come from the middle of a turn whose hooks sbd missed. The key becomes 0, so the
        // text gets no summary, and a late summary of the earlier reply matches nothing.
        if lastStop != 0 { lastStop = lastReply?.nonBlank == nil ? event.id : 0 }
        triage = nil
        setLastReply(reply, from: event)
      }
      if let activity = d["lastActivity"]?.int {
        // `lastActivity` is the later of the transcript's time and the fact, which can be an `ack`. An event that an
        // older sbd recorded has only that time.
        let written = d["transcriptActivity"]?.int ?? (Int64(activity) > lastActivity ? activity : 0)
        lastActivityBesidesAck = max(lastActivityBesidesAck, Int64(written))
        lastActivity = max(lastActivity, Int64(activity))
      }
    case "SubagentStart":
      if let id = d["agent_id"]?.string { subagents.insert(id) }
    case "SubagentStop":
      if let id = d["agent_id"]?.string { subagents.remove(id) }
    case "pr-refused":
      refusedPR = d["number"]?.int
    case "pr-owned":
      prOwner = d["owner"]?.string
    case "pr":
      prOwner = nil
      let next = d["pr"].flatMap { try? JSONCoding.convert($0, to: PullRequest.self) }
      noteBoard(from: pr, to: next, at: event.t)
      pr = next
      prRead = event.t
      if let number = next?.number { prNumbers.insert(number) }
      if pr?.ready == true { readySince = readySince ?? event.t } else { readySince = nil }
      applyReviewListing()
      // A pr event carries the comments only when they changed. An event
      // without a PR clears them.
      if let comments = d["comments"] {
        prComments = (try? JSONCoding.convert(comments, to: [PRComment].self)) ?? []
      } else if pr == nil {
        prComments = []
      }
    case "branch":
      branch = d["branch"]?.string
    case WorktreeHead.event:
      worktreeHead = (try? JSONCoding.convert(d, to: WorktreeHead.self)).map(Box.init)
    case "remote-branch":
      remoteBranch = d["divergence"].flatMap { try? JSONCoding.convert($0, to: BranchDivergence.self) }.map(Box.init)
    case "worktree":
      dirty = d["dirty"]?.int
      folderGone = d["gone"]?.bool ?? false
      headOnDefault = d["onDefault"]?.bool ?? false
      cleanupChecked = d["cleanup"].map { CleanupStatus(blocker: $0.string) }
    case "cleanup":
      let kept = d["branch_removed"]?.bool == false ? d["branch"]?.string : nil
      cleanedUp = CleanupStatus(state: .removed, reason: kept.map { "kept \($0)" })
    case "dependencies":
      dependencies = d["dependencies"].flatMap { try? JSONCoding.convert($0, to: [Dependency].self) } ?? []
    case "merge":
      merge = (try? JSONCoding.convert(event.data, to: MergeAttempt.self)).map(Box.init)
    case ReviewRequestAttempt.event:
      reviewRequest = (try? JSONCoding.convert(event.data, to: ReviewRequestAttempt.self)).map(Box.init)
    case GroupContext.heardEvent:
      groupContextHeard = d["context"]?.string
    default:
      break
    }
    applyReplies(event, userPrompt: userPrompt)
    applyCards(event, userPrompt: userPrompt)
    applyLastAsk(event, reply: reply, turnEnded: turnWasRunning && !turnRunning, userPrompt: userPrompt)
    let missedPrompt = showsMissedPrompt(event)
    applyTriage(event)
    applyMergeBrief(event)
    applyPlanBrief(event)
    let turnEnded = turnWasRunning && !turnRunning
    // A Stop hook can continue a turn that already ended, and its last Stop ends it again.
    if turnEnded || (event.kind == "Stop" && !event.fromSubagent) { lastTurnEnd = event.t }
    applyDecisions(event, turnEnded: turnEnded, missedPrompt: missedPrompt)
    applyDraftReplies(event)
    applyAutoContinue(event, userPrompt: userPrompt)
    applyTurnFailure(event)
    applyAccountMove(event)
    applyAcknowledgment(event, promptsBefore: promptsBefore)
    applyPauseWake(event, before: pauseBefore, touchedBefore: touchedBefore)
    applyRequest(event, userPrompt: userPrompt, turnEnded: turnEnded)
    applyReports(event)
  }

  /// A reply is a main-session Stop with a message. A `chat-read` event marks
  /// replies read up to its count. The count read never exceeds the replies
  /// and never goes down.
  private mutating func applyReplies(_ event: Event, userPrompt: Bool) {
    switch event.kind {
    case "Stop" where !event.fromSubagent:
      guard let message = event.data["last_assistant_message"]?.string, !message.isEmpty else { return }
      replies += 1
      lastMessageAt = event.t
    case "UserPromptSubmit" where userPrompt:
      lastMessageAt = event.t
    case ChatActivity.readEvent:
      let read = min(event.data["replies"]?.int ?? replies, replies)
      repliesRead = max(repliesRead ?? 0, read)
    default:
      break
    }
  }

  private mutating func setLastReply(_ reply: String?, from event: Event) {
    lastReply = reply
    lastReplyEvent = event.id
    replyEndedTurn = nil
    promptSinceReply = false
    userPromptSinceReply = nil
  }

  private mutating func startTurn(_ t: Int64) {
    promptBoxMissing = false
    replyEndedTurn = nil
    if !turnRunning {
      turnRunning = true
      turnStarted = t
      acknowledgment = nil
      // The turn can commit, so a session without a PR waits for the poller's next count before it reads Done.
      headOnDefault = false
    }
  }

  mutating func endTurn() {
    turnRunning = false
    turnStarted = nil
    runningTool = nil
    openPermission = nil
    openQuestion = nil
    openCalls = openCalls.filter { $0.value.agent != nil }
    unpairedCall = false
  }

  /// A PreToolUse opens a call, and its PostToolUse, PostToolUseFailure, `pause-denied`, or `skill_blocked` closes it.
  /// A subagent's SubagentStop closes that subagent's calls, those without an id included. Claude's exit closes every
  /// call. A denied card's call closes in `applyCards`. A main Stop sets or clears `callerListedAt`.
  mutating func applyOpenCalls(_ event: Event) {
    let d = event.data
    let id = d["tool_use_id"]?.string
    switch event.kind {
    case "PreToolUse":
      let agent = d["agent_id"]?.string
      guard let id else {
        if let agent { unpairedAgents.insert(agent) } else { unpairedCall = true }
        return
      }
      openCalls[id] = OpenCall(agent: agent, tool: d["tool_name"]?.string ?? "", input: d["tool_input"])
    case "PostToolUse", "PostToolUseFailure", "pause-denied", "skill_blocked":
      if let id { openCalls[id] = nil }
    case "SubagentStop":
      if let agent = d["agent_id"]?.string {
        openCalls = openCalls.filter { $0.value.agent != agent }
        unpairedAgents.remove(agent)
      }
    case "Stop" where !event.fromSubagent:
      if let listed = event.listsRunningCaller { callerListedAt = listed ? event.t : nil }
    case "SessionEnd" where event.keepsClaude:
      // Claude keeps running across `/clear` and `/resume`, and so do its background subagents. `endTurn` drops the
      // main session's calls.
      break
    case "SessionEnd", "stopped", "exited":
      openCalls = [:]
      unpairedAgents = []
      callerListedAt = nil
    default:
      break
    }
  }
}

extension Event {
  /// Whether a main Stop's `background_tasks` lists a running task that makes tool calls, or nil when the Stop
  /// carries no list. A shell or monitor task makes none. A task of any other type, or of no type, can.
  public var listsRunningCaller: Bool? {
    guard let tasks = data["background_tasks"]?.array else { return nil }
    return tasks.contains { $0["status"]?.string == "running" && !Event.jobTypes.contains($0["type"]?.string) }
  }

  /// How many running background jobs the `background_tasks` of a Stop's payload lists, or nil when the payload has no
  /// list. A subagent is no job.
  public static func listedJobs(_ payload: JSON) -> Int? {
    payload["background_tasks"]?.array?.count {
      $0["status"]?.string == "running" && jobTypes.contains($0["type"]?.string)
    }
  }

  /// The types of the tasks that run a command and make no tool calls.
  private static let jobTypes: Set<String?> = ["shell", "monitor"]
}

extension SessionFacts {
  /// Whether claude may still report a background job that exited after the
  /// last turn ended.
  public func mayReportJob(now: Int64) -> Bool {
    guard let ended = jobsEndedAt else { return false }
    return now - ended < Attention.jobReportMs
  }

  /// Whether a background job runs, or claude may still report one that exited.
  public func jobsRunning(now: Int64) -> Bool { jobs > 0 || mayReportJob(now: now) }

  /// Whether a turn runs or a background job that claude reported has not exited. It leaves out a job that claude
  /// may still report.
  public var inTurnOrJob: Bool { turnRunning || jobs > 0 }

  /// Whether a subagent runs that sent an event within `Attention.subagentQuietMs`.
  public func subagentsRunning(now: Int64) -> Bool {
    !subagents.isEmpty && now - (lastSubagentEvent ?? 0) <= Attention.subagentQuietMs
  }
}

/// What decided a verdict.
public enum VerdictSource: Equatable, Sendable {
  /// The session's last reply.
  case reply
  /// Any other rule.
  case rule
}

/// The state and its reason line. `kind` is the triage kind of the item that
/// a rule verdict becomes, and `source` tells a reply verdict from a rule
/// verdict. Two verdicts are equal when their state and reason are.
public struct Verdict: Equatable, Sendable {
  public var state: AttentionState
  public var reason: String
  public var kind: TriageKind = .action
  public var source: VerdictSource = .rule
  /// True when `Attention.shown` moved an acknowledged Inbox verdict to Waiting, or when an `unack` would reopen
  /// the operator's reports. In the second case the state stays as it was. Either way, an undo is possible.
  public var acknowledged = false
  /// True when `Attention.shown` put the turn's ask in place of a verdict that the user acknowledged. An undo then
  /// brings that verdict back.
  public var replacesAcknowledged = false
  /// True when `Attention.requested` holds a rule verdict in Waiting while
  /// the session works on the user's request.
  public var requested = false
  /// Why a paused session woke, which `Attention.shown` adds to the unpaused verdict that it shows for the session.
  public var pauseWake: String?
  /// True for a verdict of the rules that apply only while no turn runs. The session's next turn replaces it.
  public var replacedByTurn = false
  /// True when `Attention.shown` moved an Inbox verdict to Waiting because a queued message will start the
  /// session's next turn.
  public var queuedTurn = false
  /// What the session's card offers for a rule that knows the next step.
  public var options: [TriageOption] = []
  /// What the user should read before deciding.
  public var callouts: [Callout] = []
  /// The card's summary for a rule that has more to say than its reason.
  public var summary: String?
  /// True for the Ready to merge verdict, the only one that asks the user to
  /// merge or enqueue the PR. Its summary says what the PR does.
  public var summarizesPR = false
  /// The "Before you merge" panel. Only the Ready to merge verdict has one.
  public var review: MergeReview?
  /// True for the wait rule's Needs you: an overdue wait or a `notify` outcome. The operator's Inbox admits it
  /// only for a `notify` outcome.
  public var byWaitRule = false
  /// The ids of the overdue waits that the wait rule's reason names, in the session's order. A `notify` outcome
  /// has no wait left, so it names none.
  public var overdueWaits: [String] = []
  /// True when `workingVerdict` took the reason from the running tool.
  public var namesTool = false
  /// True for the failed removal's Needs you. Its item offers Retry and Keep, so it takes no reply question.
  public var removalFailed = false
  /// Why a paused session needs you. Its item is about the pause, so it takes no reply question.
  public var pauseDue: PauseDue?
  /// True for the verdict that the session had when the user first asked about a decision of the open list.
  /// No later layer of `evaluate` changes it.
  public var savedAtAsk = false
  /// True for a verdict that the operator's routed asks or waits gave. Its item has source `.report`.
  public var fromOperator = false
  /// True for the Needs you of a turn that a failed login stopped. An acknowledgment does not move it to Waiting.
  public var loginFailed = false
  /// True for the Needs you of a turn that the account's usage limit stopped.
  public var usageLimited = false
  /// True for the Needs you of a claude that can't go on until the user fixes something outside the conversation: an
  /// exit at a startup dialog, a startup screen that sbd can't read, a resume that claude refused for Code Mode, a
  /// terminal that shows no prompt box for a held message, or a turn that a failed login stopped.
  public var claudeBlocked = false
  /// The verdicts of the rules that a reply which asks something leads, in the order of `Attention.holds`. Each adds
  /// a callout and its button to the reply's item.
  public var also: [Verdict] = []
  /// The kinds of the holds that the item shows: the lead's, then those in `also`. nil for a verdict that no hold
  /// gave. An acknowledgment matches them in place of the reason.
  public var holdKinds: [Hold.Kind]?
  /// Whether a running background job or subagent holds back the PR rule of this verdict or runs past its hold. Nil
  /// when no job or subagent runs beside a rule that only sends or beside Ready to merge.
  public var busyHold: BusyHold?

  public static func == (a: Verdict, b: Verdict) -> Bool { a.state == b.state && a.reason == b.reason }
}

/// How a session's running background job or subagent holds back a PR rule whose only buttons send it a message, or
/// Ready to merge, which the session may still push to.
public enum BusyHold: Equatable, Sendable {
  /// The job or subagent leads, so the session is Waiting.
  case holds
  /// The rule leads while the work still runs, because `requestedMs` passed since the turn ended or because a request
  /// of the user's on the rule decides.
  case ended
}

public enum ReplyKind: Equatable, Sendable {
  /// A question that only the user can answer.
  case question(String)
  /// A next step that needs no decision, such as "Want me to push?".
  case offer(String)
  case other

  var isQuestion: Bool {
    if case .question = self { return true }
    return false
  }

  var holdKind: Hold.Kind { isQuestion ? .question : .offer }

  /// The question or the offer, or nil for `other`.
  var ask: String? {
    switch self {
    case .question(let ask), .offer(let ask): ask
    case .other: nil
    }
  }
}

/// The attention rules. They follow the `/sessions` skill
/// (`~/.dotfiles/ai/skills/sessions/SKILL.md`) for the facts that hooks, sb,
/// and the GitHub poller provide. Their only CI rule is a failed Depot job, and
/// they have no rule for a PR that Trunk's queue holds.
public enum Attention {
  public static let notificationPromptTool = "prompt"
  public static let dayMs: Int64 = 24 * 3600 * 1000
  public static let staleAfterMs: Int64 = 2 * dayMs
  /// A subagent with no event for this long is taken to have lost its
  /// SubagentStop, as when sbd was down.
  public static let subagentQuietMs: Int64 = 30 * 60 * 1000
  /// claude reports a background job in a turn of its own up to 1.3 s after
  /// the job exits. The session waits this long for that turn, whose reply
  /// replaces the last one.
  public static let jobReportMs: Int64 = 2_000

  /// `stateOf` gives another session's last state, which the dependency
  /// rules read for the session of a stack base. `requestedMs` is `recheckSeconds.requested`, which also limits how
  /// long a running background job or subagent keeps a PR rule behind it after the turn ends.
  public static func evaluate(
    _ session: Session, _ facts: SessionFacts, now: Int64, stateOf: (String) -> AttentionState? = { _ in nil },
    requestedMs: Int64 = RecheckSettings().requestedMs
  ) -> Verdict {
    pausedVerdict(session, now: now)
      ?? unpaused(session, facts, now: now, stateOf: stateOf, requestedMs: requestedMs)
  }

  /// The verdict that `evaluate` gives the session when it isn't paused.
  public static func unpaused(
    _ session: Session, _ facts: SessionFacts, now: Int64, stateOf: (String) -> AttentionState? = { _ in nil },
    requestedMs: Int64 = RecheckSettings().requestedMs
  ) -> Verdict {
    let verdict = unpausedUnheld(session, facts, now: now, stateOf: stateOf, requestedMs: requestedMs)
    // A held verdict is Waiting. The hold comes after `readyForReview`, which would turn it into Ready for review.
    // While sbd can't read the host, the hold must not move the kept state either.
    if facts.unread != nil || verdict.savedAtAsk { return verdict }
    return unpostedDrafts(session, requested(verdict, facts, now: now), facts)
  }

  /// Needs you while an idle session that the other rules leave out of the Inbox has a draft reply in its own
  /// summary that can post and that GitHub doesn't have yet. Only the Inbox item shows the draft's Post button, and
  /// a reviewer can wait on the reply. Done and Working keep their state. It returns `verdict` otherwise.
  static func unpostedDrafts(_ session: Session, _ verdict: Verdict, _ facts: SessionFacts) -> Verdict {
    guard Triage.summarizes(session.kind), [.waiting, .readyForReview, .stale].contains(verdict.state) else {
      return verdict
    }
    let count = Triage.unpostedDrafts(facts, verdict)
    guard count > 0 else { return verdict }
    let drafts = count == 1 ? "a drafted reply" : "\(count) drafted replies"
    var out = Verdict(state: .needsYou, reason: oneLine("post \(drafts); \(verdict.reason)", max: 200))
    out.replacedByTurn = true
    // `sb ack --undo` reads the flag to end a request hold.
    out.requested = verdict.requested
    return out
  }

  /// The verdict without the hold of the user's request, which a new
  /// request records.
  public static func unheld(
    _ session: Session, _ facts: SessionFacts, now: Int64, stateOf: (String) -> AttentionState? = { _ in nil },
    requestedMs: Int64 = RecheckSettings().requestedMs
  ) -> Verdict {
    pausedVerdict(session, now: now)
      ?? unpausedUnheld(session, facts, now: now, stateOf: stateOf, requestedMs: requestedMs)
  }

  /// `unheld` without the pause check.
  static func unpausedUnheld(
    _ session: Session, _ facts: SessionFacts, now: Int64, stateOf: (String) -> AttentionState?, requestedMs: Int64
  ) -> Verdict {
    var facts = facts
    // Only a work session has a PR. A pr event recorded for a Manager or a chat must not fire a PR rule.
    if session.kind != .work { facts.pr = nil }
    let verdict = rules(session, facts, now: now, stateOf: stateOf, requestedMs: requestedMs)
    // A PR that became ready while sbd can't read the host must not move the kept state.
    if facts.unread != nil || verdict.savedAtAsk { return verdict }
    return readyForReview(verdict, facts) ?? verdict
  }

  /// The verdict of a paused session that isn't marked done: Needs you once the pause is due, with an answer or a
  /// reminder, else Waiting. Only Done outranks it, so no other rule, the user's request hold, or `readyForReview`
  /// changes it.
  static func pausedVerdict(_ session: Session, now: Int64) -> Verdict? {
    guard !session.done, let pause = session.pause else { return nil }
    let due = pause.due(now: now)
    var v = Verdict(state: due == nil ? .waiting : .needsYou, reason: pause.line(now: now), kind: .info)
    v.pauseDue = due
    return v
  }

  /// The verdict of a Claude Code permission or question dialog that waits
  /// on the user without a card.
  public static func openPromptVerdict(_ facts: SessionFacts) -> Verdict? {
    if let p = facts.openPermission {
      return Verdict(
        state: .needsYou, reason: oneLine("approve \(p.summary)"), summary: facts.cardlessPromptReason)
    }
    if let q = facts.openQuestion {
      return Verdict(state: .needsYou, reason: oneLine("answer: \(q.summary)"), summary: facts.cardlessPromptReason)
    }
    return nil
  }

  static func rules(
    _ session: Session, _ facts: SessionFacts, now: Int64, stateOf: (String) -> AttentionState?,
    requestedMs: Int64 = RecheckSettings().requestedMs
  ) -> Verdict {
    // A failed removal comes first, because the sessions that Delete All takes are Done.
    if let removal = session.removal, removal.state == .failed {
      return Verdict(state: .needsYou, reason: oneLine("Delete failed: \(removal.error ?? "")"), removalFailed: true)
    }
    // A restore runs or failed only because something asked for claude, so it outranks Done too.
    if let reclaim = session.reclaim?.value, let verdict = restoreVerdict(reclaim, now: now) { return verdict }
    if session.done { return Verdict(state: .done, reason: "marked done") }
    if session.kind == .operator { return operatorRules(session, facts, now: now) }
    if let verdict = followupVerdict(session) { return verdict }
    if let verdict = docketVerdict(session, facts) { return verdict }
    if let box = facts.box, let host = session.host {
      return boxVerdict(session, facts, box.value, host: host, now: now, stateOf: stateOf, requestedMs: requestedMs)
    }
    if let unread = facts.unread {
      return unreadVerdict(session, facts, unread, stateOf: stateOf, requestedMs: requestedMs)
    }
    let ask = askVerdict(facts.operatorItems)
    let stuck = stuckClaudeVerdict(session, facts)
    let loginFailure = facts.turnRunning ? nil : loginFailureVerdict(facts)
    // An ask and a blocked claude outrank a card that doesn't block, which a conversation's Inbox would not show
    // (Decision 55 in the notes repo's `plans/410-invisible-operator.md`, and #647).
    if let card = facts.cards.first,
      facts.hasBlockingPrompt || (ask == nil && stuck == nil && loginFailure == nil)
    {
      return Verdict(state: .needsYou, reason: oneLine(card.reason))
    }
    if let stuck { return stuck }
    if let v = openPromptVerdict(facts) { return v }
    if facts.threadAmbiguous {
      return Verdict(state: .needsYou, reason: "can't tell which Codex thread is this session's")
    }
    if facts.hooksMissing { return Verdict(state: .needsYou, reason: "codex runs none of Switchboard's hooks") }
    if let held = facts.heldAsk {
      // A clarifying turn would read Working and then take its reply's state, which would drop the Inbox item,
      // fire a banner, and notify the parent.
      var v = Verdict(state: held.verdict.state, reason: held.verdict.reason)
      v.savedAtAsk = true
      return v
    }
    if let ask { return ask }
    // No wait, PR rule, or held wait may hide a turn that a failed login or a usage limit stopped.
    if let loginFailure { return loginFailure }
    if !facts.turnRunning, let v = usageLimitVerdict(session, facts) { return v }
    if let v = finishedPR(session, facts, now: now) { return v }
    if facts.turnRunning { return workingVerdict(facts, now: now) }
    var idle = idleRules(session, facts, now: now, stateOf: stateOf, requestedMs: requestedMs)
    idle.replacedByTurn = true
    // A merge wait watches for Ready to merge, which `openPR` gives below the session's own waits, and a `session` wait
    // settles on Stale and on its wanted state, so a routed held wait must hide none of them. It comes before every
    // other idle verdict, the session's own waits included.
    let watched = Set(
      facts.operatorItems.heldWaits.filter { $0.kind == .session && $0.session?.id == session.id }
        .map { $0.state ?? .done })
    if idle.state != .readyToMerge, idle.state != .stale, !watched.contains(idle.state),
      var held = heldWaitVerdict(facts.operatorItems, now: now)
    {
      held.replacedByTurn = true
      return held
    }
    return idle
  }

  /// The verdict of the first hold that the Inbox shows, or the last reply's verdict when none does.
  private static func idleRules(
    _ session: Session, _ facts: SessionFacts, now: Int64, stateOf: (String) -> AttentionState?, requestedMs: Int64
  ) -> Verdict {
    holds(session, facts, now: now, stateOf: stateOf, requestedMs: requestedMs).lazy.compactMap(\.verdict).first
      ?? replyVerdict(facts.askReply ?? "")
  }

  /// Needs you for a claude that refused to start, that stopped at a startup screen that sbd can't read, or that can't
  /// take a message. An open permission prompt or question also hides the prompt box, and its own verdict says what to
  /// do.
  static func stuckClaudeVerdict(_ session: Session, _ facts: SessionFacts) -> Verdict? {
    if let refusal = launchRefusalVerdict(session, facts) { return refusal }
    if let screen = facts.startupScreen { return screen == .exited ? startupExitVerdict : startupScreenVerdict }
    return facts.promptBoxMissing && openPromptVerdict(facts) == nil ? promptBoxMissingVerdict : nil
  }

  /// Needs you for a claude that exited at the trust dialog or the new MCP servers dialog, or refused a resume for
  /// Code Mode.
  static func launchRefusalVerdict(_ session: Session, _ facts: SessionFacts) -> Verdict? {
    if facts.exitedAtTrust { return trustExitVerdict }
    return facts.exitedAtServers ? serversExitVerdict : codeModeRefusalVerdict(session, facts)
  }

  /// Needs you with the reason when claude refused a resume that already had Code Mode on. A host session's claude
  /// uses `~/.claude` there.
  static func codeModeRefusalVerdict(_ session: Session, _ facts: SessionFacts) -> Verdict? {
    guard let refusal = facts.codeModeRefusal else { return nil }
    let folder = (session.host == nil ? session.claudeConfigDir : nil) ?? ClaudeAccount.defaultFolder
    let reason = refusal.reason(account: ClaudeAccount(folder: folder))
    // The Inbox item shows only a short title of the reason above the last reply, so the summary carries all of it.
    return Verdict(state: .needsYou, reason: reason, summary: reason + ".", claudeBlocked: true)
  }

  /// Working while the restore of a reclaimed session runs or waits for a slot, and Needs you once it failed. Nil
  /// while sbd deletes the files and while nothing has asked for claude since the reclaim.
  static func restoreVerdict(_ reclaim: Reclaim, now: Int64) -> Verdict? {
    switch reclaim.state {
    case .restoring:
      guard let since = reclaim.restoreSince else {
        return Verdict(state: .working, reason: "waiting for a restore slot")
      }
      return Verdict(state: .working, reason: "restoring dependencies (\(minutes(now - since)))")
    case .failed:
      return Verdict(state: .needsYou, reason: oneLine("Restore failed: \(reclaim.failure ?? "")"))
    case .reclaiming, .reclaimed:
      return nil
    }
  }

  static let trustExitVerdict = Verdict(
    state: .needsYou, reason: "claude exited at the folder trust prompt. Open the session to answer it again",
    claudeBlocked: true)

  static let serversExitVerdict = Verdict(
    state: .needsYou, reason: "claude exited at the new MCP servers prompt. Open the session to answer it again",
    claudeBlocked: true)

  static let startupScreenVerdict = Verdict(
    state: .needsYou, reason: "claude is waiting in the terminal",
    summary: "Claude hasn't started, and its terminal shows something that Switchboard can't read, such as a new "
      + "prompt. Open the session and answer it there.",
    claudeBlocked: true)

  static let startupExitVerdict = Verdict(
    state: .needsYou,
    reason: "claude exited at a startup screen that Switchboard can't read. Open the session to see it again",
    claudeBlocked: true)

  static let promptBoxMissingVerdict = Verdict(
    state: .needsYou, reason: "can't take messages: its terminal shows no prompt box",
    summary: "A message has waited over a minute, because the terminal shows no prompt box to paste it into. "
      + "Open the session and close what it shows. The message then goes in on its own.",
    claudeBlocked: true)

  /// Working, with the running tool or the turn's age.
  static func workingVerdict(_ facts: SessionFacts, now: Int64) -> Verdict {
    if let tool = facts.runningTool {
      return Verdict(
        state: .working, reason: oneLine("\(tool.summary) (\(minutes(now - tool.since)))"), namesTool: true)
    }
    return Verdict(state: .working, reason: "working (\(minutes(now - (facts.turnStarted ?? now))))")
  }

  /// The verdict while the session's host's devbox keeps it from its host. A box that sbd gave up on is Needs you.
  /// Otherwise the session keeps the state that the rules give without the box, and the box gives the reason.
  private static func boxVerdict(
    _ session: Session, _ facts: SessionFacts, _ box: BoxFact, host: String, now: Int64,
    stateOf: (String) -> AttentionState?, requestedMs: Int64
  ) -> Verdict {
    let reason = box.reason(host: host, now: now, perSession: session.box != nil)
    if box.state == .failed { return Verdict(state: .needsYou, reason: reason) }
    // The creation of a per-session box runs before the session's first claude, so nothing waits on the user yet.
    if session.box != nil, !session.started { return Verdict(state: .working, reason: reason) }
    var rest = facts
    rest.box = nil
    return Verdict(
      state: rules(session, rest, now: now, stateOf: stateOf, requestedMs: requestedMs).state, reason: reason)
  }

  /// The verdict of a session whose host sbd can't read: the state that the session had when the link
  /// dropped, with the host and the cause as the reason. No rule below this one runs, so neither time nor an
  /// event that arrives late changes the state until `link_up`. A session with no kept state, one that was
  /// Done when the link dropped and no longer is, or a paused one gets the state that the rules give at the time of
  /// the drop.
  /// `track` then keeps that state.
  private static func unreadVerdict(
    _ session: Session, _ facts: SessionFacts, _ unread: UnreadHost, stateOf: (String) -> AttentionState?,
    requestedMs: Int64
  ) -> Verdict {
    let cause = unread.why.map { ": \($0)" } ?? ""
    let reason = oneLine("\(unread.host) is not connected\(cause)", max: 200)
    // sbd refuses a pause while it can't read the host, so a paused session's kept state is the pause's.
    if session.pause == nil, let state = unread.state, state != .done { return Verdict(state: state, reason: reason) }
    var read = facts
    read.unread = nil
    let state = rules(session, read, now: unread.since, stateOf: stateOf, requestedMs: requestedMs).state
    return Verdict(state: state, reason: reason)
  }

  /// Evaluates the session at `now`, and records in `facts` when its state
  /// changed. sbd calls it after each event, with the event's time, and on
  /// each tick, for the states that time alone changes.
  @discardableResult
  public static func track(
    _ session: Session, _ facts: inout SessionFacts, now: Int64, stateOf: (String) -> AttentionState? = { _ in nil },
    requestedMs: Int64 = RecheckSettings().requestedMs
  ) -> Verdict {
    let verdict = evaluate(session, facts, now: now, stateOf: stateOf, requestedMs: requestedMs)
    if verdict.state != facts.lastState {
      facts.lastState = verdict.state
      facts.stateSince = now
    }
    // Only a session with no kept state gets one here. A rule above the unread rule must not replace a kept one.
    if let unread = facts.unread, unread.state == nil || unread.state == .done, verdict.state != .done {
      facts.unread?.state = verdict.state
    }
    return verdict
  }

  static let offerStarts = [
    "want me to", "should i", "shall i", "would you like me to", "do you want me to", "should we",
    "shall we", "ready for me to", "ok to", "okay to", "want to",
  ]
  static let nextStepPhrases = ["next, i'll", "next i'll", "i'll now", "the next step is", "next step:"]

  /// Classifies a reply by the last question in its last paragraph, or by a
  /// next step that the paragraph announces.
  public static func classify(_ reply: String) -> ReplyKind {
    if let q = lastQuestion(reply)?.question {
      return offerPrefix(q) != nil ? .offer(q) : .question(q)
    }
    let parts = lastParagraph(reply).map { sentences($0) } ?? []
    if let s = parts.first(where: { s in nextStepPhrases.contains { s.lowercased().contains($0) } }) {
      return .offer(s)
    }
    return .other
  }

  /// The longest entry of `offerStarts` that the sentence starts with,
  /// matched without regard to case and followed by whitespace. "Should it be
  /// renamed?" has none, because "should i" ends inside a word there.
  public static func offerPrefix(_ sentence: String) -> String? {
    let lower = sentence.lowercased()
    return offerStarts.filter { start in
      lower.hasPrefix(start) && lower.dropFirst(start.count).first?.isWhitespace == true
    }.max { $0.count < $1.count }
  }

  /// The last question in the reply's last paragraph, and the sentence before
  /// it in that paragraph. The question is trimmed as `sentences` trims. The
  /// previous sentence keeps its Markdown, so its code spans survive.
  public static func lastQuestion(_ reply: String) -> (question: String, previous: String?)? {
    guard let last = lastParagraph(reply) else { return nil }
    let parts = sentences(last, trimming: .whitespaces).filter { !$0.trimmingCharacters(in: sentenceTrim).isEmpty }
    guard let i = parts.lastIndex(where: { $0.trimmingCharacters(in: sentenceTrim).hasSuffix("?") }) else { return nil }
    return (parts[i].trimmingCharacters(in: sentenceTrim), i > 0 ? parts[i - 1] : nil)
  }

  static func lastParagraph(_ reply: String) -> String? {
    reply.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .last { !$0.isEmpty }
  }

  static let sentenceClosers: Set<Character> = ["*", "_", "`", "\"", "'", "\u{201D}", "\u{2019}", ")", "]"]

  static let sentenceTrim = CharacterSet(charactersIn: "*_` -").union(.whitespaces)

  static func sentences(_ text: String, trimming: CharacterSet = sentenceTrim) -> [String] {
    var out: [String] = []
    var current = ""
    let chars = Array(text)
    for (i, ch) in chars.enumerated() {
      current.append(ch == "\n" ? " " : ch)
      guard ch == "?" || ch == "." || ch == "!" else { continue }
      // A mark inside a name such as README.md or v1.2.3 does not end a sentence.
      // Closing markdown and quotes after the mark stay with the sentence.
      var j = i + 1
      while j < chars.count, sentenceClosers.contains(chars[j]) || (ch == "?" && chars[j] == "!") { j += 1 }
      if j == chars.count || chars[j].isWhitespace {
        out.append(current)
        current = ""
      }
    }
    out.append(current)
    return out.map { $0.trimmingCharacters(in: trimming) }.filter {
      !$0.isEmpty
    }
  }

  /// A subagent's result arrives as a prompt. On Claude Code 2.1.308 it is a
  /// <task-notification> block. On 2.1.310 it is an <agent-message> block.
  public static func isSubagentResult(_ prompt: String) -> Bool {
    prompt.hasPrefix("<task-notification>") || prompt.hasPrefix("<agent-message ")
  }

  /// A message from another Claude session arrives as a prompt. On Claude Code
  /// 2.1.319 the prompt is one <cross-session-message from="…"> block. Only the
  /// transcript's `origin.kind` names the sender for certain. Claude writes
  /// the prompt's transcript line only after UserPromptSubmit fires. A prompt
  /// that is not exactly one such block, with one closing tag, counts as the
  /// user's. On 2.1.310 a peer message had no block, so it counts as the
  /// user's.
  static func isPeerMessage(_ prompt: String) -> Bool {
    guard prompt.hasPrefix("<cross-session-message from=\"") else { return false }
    let close = "</cross-session-message>"
    let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.hasSuffix(close)
      && trimmed.components(separatedBy: close).count == 2
  }

  /// Claude Code sends this prompt when a session that claude asked to hear about goes idle.
  static func isIdleNotice(_ prompt: String) -> Bool { prompt.hasPrefix("[Cross-session idle notice] ") }

  static func call(_ tool: String, _ d: JSON, _ t: Int64) -> ToolCall {
    let input = d["tool_input"]
    return ToolCall(
      tool: tool, summary: callSummary(tool, input), since: t, id: d["tool_use_id"]?.string, input: input)
  }

  /// The one-line summary of a call. A question's is its first question.
  static func callSummary(_ tool: String, _ input: JSON?) -> String {
    tool == "AskUserQuestion"
      ? (input?["questions"]?.array?.first?["question"]?.string ?? "a question") : toolSummary(tool, input)
  }

  /// A call on one line that names its tool once. The summaries of these
  /// tools leave out the tool's name.
  static func callLine(_ tool: String, _ input: JSON?) -> String {
    switch tool {
    case "Bash", "Agent", "Task", "AskUserQuestion": "\(tool) \(callSummary(tool, input))"
    default: callSummary(tool, input)
    }
  }

  /// Whether a finished call is this one: by tool_use_id, or by tool name
  /// when either side has no id.
  static func same(_ call: ToolCall, _ tool: String, _ id: String?) -> Bool {
    if let a = call.id, let b = id { return a == b }
    return call.tool == tool
  }

  public static func toolSummary(_ tool: String, _ input: JSON?) -> String {
    switch tool {
    case "Bash":
      return "`\(oneLine(input?["command"]?.string ?? "a command", max: 50))`"
    case "Edit", "Write", "Read", "NotebookEdit":
      let path = input?["file_path"]?.string ?? input?["notebook_path"]?.string ?? ""
      return "\(tool) \((path as NSString).lastPathComponent)"
    case "Agent", "Task":
      return "a subagent: \(oneLine(input?["description"]?.string ?? "", max: 40))"
    default:
      if tool.hasPrefix("mcp__") {
        return tool.split(separator: "_", omittingEmptySubsequences: true).dropFirst().joined(separator: " ")
      }
      return tool
    }
  }

  static func minutes(_ ms: Int64) -> String {
    let m = max(0, ms) / 60_000
    return m < 1 ? "<1 min" : "\(m) min"
  }
}

extension SessionFacts {
  /// Folds the facts that only a Manager conversation shows.
  mutating func applyConversation(_ event: Event) {
    switch event.kind {
    case "context":
      contextTokens = event.data["tokens"]?.int
    case "SessionStart" where ["clear", "compact"].contains(event.data["source"]?.string):
      contextTokens = nil
      // The user's `/clear` in the pane starts an empty conversation, as a `conversation-reset` does.
      if event.data["source"]?.string == "clear" { taskDone = nil }
    // The new conversation starts empty and holds no task.
    case ConversationReset.event:
      contextTokens = nil
      taskDone = nil
    case TaskDone.event:
      taskDone = TaskDone(event).map(Box.init)
    // The user's message reopens the task.
    case "sent" where event.data["by"]?.string == MessageAuthor.you.rawValue:
      taskDone = nil
    // The child's own `linked` and `unlinked` events name its parent and no child.
    case "child", "linked":
      if let child = event.data["child"]?.string { spawned.insert(child) }
    case "unlinked":
      if let child = event.data["child"]?.string { spawned.remove(child) }
    case "end-hint-dismissed":
      endHintDismissed = event.data["key"]?.string
    default:
      break
    }
  }
}
