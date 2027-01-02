import Foundation

/// The board's columns. Their order is the order the board shows them.
public enum AttentionState: String, Codable, CaseIterable, Comparable, Sendable {
  case needsYou = "needs_you"
  /// An idle session whose PR can merge now.
  case readyToMerge = "ready_to_merge"
  case canContinue = "can_continue"
  /// A session that the other rules put in Waiting and whose PR is open and not a draft.
  case readyForReview = "ready_for_review"
  case waiting
  case working
  case done
  case stale
  /// A follow-up that hasn't started.
  case notStarted = "not_started"

  public var title: String {
    switch self {
    case .needsYou: "Needs you"
    case .readyToMerge: "Ready to merge"
    case .canContinue: "Claude can continue"
    case .readyForReview: "Ready for review"
    case .waiting: "Waiting"
    case .working: "Working"
    case .done: "Done"
    case .stale: "Stale"
    case .notStarted: "Not started"
    }
  }

  /// Whether the session waits for the user: Needs you, or Ready to merge,
  /// which waits for the user's click on Merge.
  public var needsUser: Bool { self == .needsYou || self == .readyToMerge }

  /// The states whose sessions the Inbox lists, in its order.
  public static let inbox: [AttentionState] = [.needsYou, .readyToMerge, .canContinue]

  public static func < (a: AttentionState, b: AttentionState) -> Bool {
    allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
  }
}

/// A session as sbd stores it. The attention state comes from its events.
/// A field added later needs a default or an optional type, because sbd
/// decodes the sessions that an older sbd stored.
public struct Session: Codable, Equatable, Sendable {
  public var id: String
  public var name: String
  public var cwd: String
  /// The folder that `new` made the worktree from, or nil when the session
  /// runs in a folder that sbd didn't create.
  public var repo: String?
  public var branch: String?
  /// The conversation that a resume opens. It follows `/clear` and `/resume`
  /// in the pane, because each SessionStart reports the current one. A Codex session holds its Codex thread id
  /// here. Codex makes the thread at the first prompt, so the id is empty until the first SessionStart, and a
  /// launch with an empty id starts a new thread.
  public var claudeSessionId: String
  public var model: String?
  /// Milliseconds since the epoch.
  public var created: Int64
  /// True once sbd has started claude for the session, or imported it. Until
  /// then the conversation has no transcript. A transcript may still not
  /// exist after that, because claude writes none before the first prompt.
  public var started: Bool
  public var done: Bool
  /// v0.1's free-text wait. `Service.load` turns it into a manual wait.
  public var waitNote: String?
  /// The open waits, oldest first. Nil in a session that an older sbd stored.
  public var waits: [Wait]?
  /// Nil in a session that an older sbd stored.
  public var notes: [Note]?
  /// The schedules that send their prompt into the session. Nil when the session has none, and in a session that an
  /// older sbd stored. Read and change them through `allSchedules` and the other `Session` schedule accessors.
  public var schedules: [Schedule]?
  /// The headless and script schedules, which an older sbd ignores. Nil when the session has none.
  public var jobs: [Schedule]?
  /// The session that added this one, such as the session that captured a follow-up.
  public var parent: String?
  /// True for a Manager conversation, of which several can exist, and for the operator.
  public var manager: Bool?
  /// Set on a follow-up. Until it starts, `cwd` is empty and claude never runs.
  public var followup: Followup?
  /// The Claude account that the session's claude runs under. Every session
  /// that sbd creates or imports has one. It is nil in a session that an
  /// older sbd stored, which uses the account of sbd and config.env.
  public var claudeConfigDir: String?
  /// The id of the session's group, or nil for Ungrouped.
  public var group: String?
  /// True once the user chose the session's group, or chose Ungrouped. A
  /// session that took its parent's group has it false.
  public var placedByHand: Bool?
  /// Set on a docket row, which tracks one docket review. Its `cwd` is empty
  /// and claude never runs.
  public var docket: DocketSession?
  /// The id of the group whose chat this session is. A chat belongs to no group.
  public var chat: String?
  /// True for a Manager conversation that the user pinned to the top of the Chats list.
  public var pinned: Bool?
  /// True while the user or a session highlighted it. sbd clears it when the session reaches Done.
  public var highlighted: Bool?
  /// The links that the user or Claude added by hand, oldest first, or nil when there are none.
  public var addedLinks: [ExternalLink]?
  /// The URLs of the found links that the user hid, or nil when there are none. A found link stays hidden while
  /// its page matches one of them, so replay doesn't bring it back.
  public var hiddenLinks: [String]?
  /// True when every launch starts claude in auto mode, so a resumed session
  /// keeps it. Otherwise sbd passes no permission mode, and Claude's settings
  /// choose one. Nil in a session that an older sbd stored.
  public var autoMode: Bool?
  /// True when the session started in plan mode. `PermissionMode.forLaunch`
  /// reads it on every launch. It stays set after the plan is approved.
  public var planMode: Bool?
  /// True when the session must start in manual mode, as for an issue that someone outside the team wrote.
  /// `PermissionMode.forLaunch` then passes manual mode, which wins over Claude's own settings, until claude
  /// reports another mode. Every launch leaves out `claudeArgs`, and sbd refuses to run the session on Codex.
  public var manualMode: Bool?
  /// True after the shell pane's shell exited or the user closed the pane.
  /// sbd then starts no shell for the session until the user opens one.
  public var shellClosed: Bool?
  /// Set by `sb issue`. It replaces the issues that sbd finds in the PR body
  /// and the branch name.
  public var issue: IssueRef?
  /// The PostHog self-driving report that `selfdriving-start` started the session on.
  public var selfDrivingReport: SelfDrivingReportRef?
  /// The work item that `items-start` started the session on.
  public var item: Box<WorkItemRef>?
  /// The name of the remote host that the session runs on, as config.json lists it. Nil means this Mac.
  public var host: String?
  /// The devbox that the session's perSession host made for it, or nil for a session on any other site.
  public var box: Box<BoxRecord>?
  /// The repositories that a shared host's `repos` gave the folder of the `new` request. Nil when they gave it to none,
  /// for a session on any other site, and in a session that an older sbd stored.
  public var startRepositories: Box<StartRepositories>?
  /// The MCP servers that a Manager conversation or the operator loads besides switchboard,
  /// by name. Nil launches claude with the full setup, as for every other
  /// session. An empty list loads only switchboard.
  public var mcp: [String]?
  /// True once sbd gave a Manager conversation its first `mcp` list. A
  /// conversation that the user later set to the full setup keeps nil.
  public var mcpScoped: Bool?
  /// Set while the session is paused.
  public var pause: Pause?
  /// Set while sbd's removal job holds the session, and after it failed.
  public var removal: Removal?
  /// Set from the moment a reclaim deletes the session's rebuildable files until a restore puts them back.
  public var reclaim: Box<Reclaim>?
  /// The pause or the removal that the session asked for and that sbd applies when its turn ends.
  public var atTurnEnd: Box<TurnEndAction>?
  /// What sbd did with the worktree since the session was marked Done. Nil when sbd has nothing to say about it, and
  /// in a session that an older sbd stored.
  public var doneWorktree: Box<DoneWorktree>?
  /// True once sbd put back every saved file of the worktree that it could, while some stay saved. Without it, saved
  /// files keep claude from starting. `doneWorktree` can't hold it, because `done` and `undone` replace that record.
  public var savedFilesSettled: Bool?
  /// True from when a resume starts to recreate a worktree whose folder's mode and group a removal by sbd stored, until
  /// the new folder is as private as the old one was. `doneWorktree` can't hold it either.
  public var worktreeResuming: Bool?
  /// When the session last entered Done, in ms since the epoch, or nil while it is not Done. A restart replays every
  /// event under the current session, so the replayed `stateSince` can't give this time.
  public var doneSince: Int64?
  /// The `doneSince` that the session had when the user cancelled a removal of it. While the session stays in that
  /// Done state, the `removeDoneAfterDays` sweep skips it.
  public var keptDoneSince: Int64?
  /// True for the operator, the one background Manager session. It also has
  /// `manager` set, so an older sbd treats it as a conversation.
  public var isOperator: Bool?
  /// True for the Operator chat, the one conversation that the user always has. It also has `manager` set, so an
  /// older sbd treats it as a conversation.
  public var operatorChat: Bool?
  /// config.json's `env` and `claudeArgs` when the session's conversation started. Every launch uses them with
  /// `LaunchSettings.merged(env:)` and `args(current:)`, so a key deleted from config.json stays with the sessions
  /// that started with it. Nil for a host session, whose panes get neither, and until a local session first starts.
  public var launchSettings: LaunchSettings?
  /// True once claude refused to resume the conversation because it started in Code Mode. Every later resume turns
  /// Code Mode on. A new conversation clears it, whether a launch or the pane starts it.
  public var codeMode: Bool?
  /// The agent that runs the session, set once when sbd creates the session from its account's kind and never
  /// changed. Nil means Claude, as in a session that an older sbd stored.
  public var agent: Agent?
  /// The `new` request that made the session, or nil when that request had no `requestId`.
  public var startRequest: Box<StartRequest>?
  public var runningAgent: Agent { agent ?? .claude }

  public var kind: SessionKind {
    SessionKind(isOperator: isOperator, operatorChat: operatorChat, manager: manager, chat: chat)
  }

  public init(
    id: String, name: String, cwd: String, repo: String? = nil, branch: String? = nil,
    claudeSessionId: String, model: String? = nil, created: Int64
  ) {
    self.id = id
    self.name = name
    self.cwd = cwd
    self.repo = repo
    self.branch = branch
    self.claudeSessionId = claudeSessionId
    self.model = model
    self.created = created
    self.started = false
    self.done = false
    self.waitNote = nil
  }
}

/// The repositories that a host's `repos` gave a session's folder when sbd created the session. A later config.json can
/// give the folder to another repository before claude first starts there.
public struct StartRepositories: Codable, Equatable, Sendable {
  /// The folder of the `new` request, absolute on the host. A session with a worktree runs in another folder.
  public var folder: String
  /// The `owner/name` of each repository.
  public var names: [String]

  public init(folder: String, names: [String]) {
    self.folder = folder
    self.names = names
  }
}

/// What a session is for. Only a work session belongs to a group, gets a
/// triage item for each turn, or has a worktree and a PR.
public enum SessionKind: String, Codable, Sendable, CaseIterable {
  case work
  case manager
  case chat
  /// The background Manager session that follows through on the waits that
  /// conversations hand it. Only one exists.
  case `operator`
  /// The Operator chat, which the user asks to start and manage sessions. Only one exists. sbd never removes it.
  case operatorChat = "operator-chat"

  public init(isOperator: Bool? = nil, operatorChat: Bool? = nil, manager: Bool?, chat: String?) {
    self =
      isOperator == true
      ? .operator
      : operatorChat == true ? .operatorChat : manager == true ? .manager : chat != nil ? .chat : .work
  }

  /// Whether sbd counts the session's unread replies, starts it with its shell
  /// closed, and lets `chat-log` read its transcript. `chat-log` reads only
  /// these kinds, because a work session's transcript can hold what its user
  /// never meant to share.
  public var isConversation: Bool {
    switch self {
    case .work: false
    case .manager, .chat, .operator, .operatorChat: true
    }
  }

  /// Whether the session is a conversation that the user starts and talks to: a Manager conversation or a group
  /// chat. The operator is not one, because it runs in the background. The Operator chat is not one, because the user
  /// can't start, rename, end, or remove it.
  public var isUserConversation: Bool {
    switch self {
    case .work, .operator, .operatorChat: false
    case .manager, .chat: true
    }
  }

  /// Whether sbd starts a session of this kind in the Manager folder: a Manager conversation, the operator, or the
  /// Operator chat.
  public var runsInManagerFolder: Bool {
    switch self {
    case .work, .chat: false
    case .manager, .operator, .operatorChat: true
    }
  }

  /// How a message names a session of this kind, or nil for a work session.
  public var label: String? {
    switch self {
    case .work: nil
    case .manager: "the Manager"
    case .chat: "a project chat"
    case .operator: "the operator"
    case .operatorChat: "the Operator"
    }
  }

  /// Which of the session's items may reach the Inbox, the badge, the menu
  /// bar, a notification, or Next Needing You. A due pause's item reaches them
  /// on every kind.
  public var inboxItems: InboxItems {
    switch self {
    case .work: .all
    case .manager, .chat, .operatorChat: .blockingPrompts
    case .operator: .operatorItems
    }
  }

  /// Whether sbd stores a resuming wait that the session sets on the operator instead, so that the wait survives the
  /// end of the conversation.
  public var handsWaitsToOperator: Bool {
    switch self {
    case .work, .chat, .operator: false
    case .manager, .operatorChat: true
    }
  }

  /// Whether the session may arm a wait's action, such as a merge or a cleanup, or add a headless schedule.
  public var mayArmActions: Bool {
    switch self {
    case .work, .chat: false
    case .manager, .operator, .operatorChat: true
    }
  }

  /// Whether the session's prompts carry a digest of the children that changed. The operator's turns come from
  /// schedules and waits that carry their own status. The sessions that the Operator chat started over weeks are not
  /// its current task.
  public var getsChildDigest: Bool {
    switch self {
    case .work, .manager, .chat: true
    case .operator, .operatorChat: false
    }
  }

  /// Whether sbd records the size of the session's context after each turn, for the hint to start fresh.
  public var tracksContextSize: Bool {
    switch self {
    case .work, .chat, .operator: false
    case .manager, .operatorChat: true
    }
  }

  /// Whether sbd records a `child` event on the session when it starts a session.
  public var recordsSpawnedChildren: Bool {
    switch self {
    case .work, .chat, .operator: false
    case .manager, .operatorChat: true
    }
  }

  /// Whether the session's summary carries the conversation fields: pinned, context size, end hint, handed waits,
  /// and archived. A kind can carry these fields without being a conversation that the user starts and ends, so this
  /// is separate from `isUserConversation`.
  public var hasConversationFields: Bool {
    switch self {
    case .work, .operator: false
    case .manager, .chat, .operatorChat: true
    }
  }

  /// Whether a script schedule that the session adds outside a project takes effect without the user's approval.
  public var addsScriptSchedulesDirectly: Bool {
    switch self {
    case .work, .chat, .operator, .operatorChat: false
    case .manager: true
    }
  }

  /// Whether the session can be the fallback owner of the operator's asks and overdue waits that no other session
  /// shows.
  public var receivesOperatorItems: Bool {
    switch self {
    case .work, .chat, .operator, .operatorChat: false
    case .manager: true
    }
  }

  /// Whether the session may ask the user for an MCP server and lists the tool that asks.
  public var mayRequestMCPServers: Bool {
    switch self {
    case .work, .chat, .operator: false
    case .manager, .operatorChat: true
    }
  }

  /// Whether the session shows under every project filter.
  public var spansAllProjects: Bool {
    switch self {
    case .work, .chat: false
    case .manager, .operator, .operatorChat: true
    }
  }

  /// Whether the text forms of `sb ls` list the session. They leave out the operator and the Operator chat,
  /// because neither is work or a conversation that the user lists. The JSON lists every kind for scripts.
  public var listedBySbLs: Bool {
    switch self {
    case .work, .manager, .chat: true
    case .operator, .operatorChat: false
    }
  }

  /// Whether the session's view lets the user move it to another account and, in the Manager folder, pick its MCP
  /// servers. The Operator chat runs on the active account with the switchboard server only.
  public var offersAccountAndServers: Bool {
    switch self {
    case .work, .manager, .chat, .operator: true
    case .operatorChat: false
    }
  }

  /// Whether sbd keeps the session for good and refuses to pause it, mark it done, rename it, end it, or remove it.
  /// The app then offers none of those actions. Only the Operator chat is kept for good.
  public var isPermanent: Bool {
    switch self {
    case .work, .manager, .chat, .operator: false
    case .operatorChat: true
    }
  }
}

public enum InboxItems: Sendable {
  case all
  /// Only a prompt that stops the conversation until the user answers it, or a claude that can't go on until the user
  /// fixes something: an exit at the trust dialog, a resume that claude refused for Code Mode, or a turn that a failed
  /// login stopped. The conversation's replies and group messages repeat or name the sessions it manages, and those
  /// sessions have their own items. A reply waits on the user's next message in the conversation's own view.
  case blockingPrompts
  /// A blocking prompt, then an exit at the trust dialog, then an open permission or question dialog, then the
  /// asks that no other session owns, then a `notify` outcome, then the overdue waits that no other session owns.
  /// The operator's replies and `sb summary set` cards never reach the Inbox, because nobody sees its chat.
  case operatorItems
}

/// One entry in the event log: a hook payload, or something sbd did.
public struct Event: Codable, Equatable, Sendable {
  public var id: Int64
  public var session: String
  /// Milliseconds since the epoch.
  public var t: Int64
  public var kind: String
  public var data: JSON

  /// The number of events that the `events` request lists when it names no `limit`.
  public static let defaultLimit = 200

  public init(id: Int64 = 0, session: String, t: Int64, kind: String, data: JSON = [:]) {
    self.id = id
    self.session = session
    self.t = t
    self.kind = kind
    self.data = data
  }

  /// Hooks fire for a subagent's tool calls too, with its agent_id.
  public var fromSubagent: Bool { data["agent_id"]?.string != nil }

  /// Whether the main session's turn, or its claude, ended. As in `SessionFacts`, an Interrupt with an agent_id ends
  /// the main turn too.
  public var endsTurn: Bool {
    switch kind {
    case "Interrupt": true
    case "Stop", "StopFailure", "idle", "SessionEnd", "stopped", "exited": !fromSubagent
    default: false
    }
  }

  /// Whether the main session's claude ended.
  public var endsClaude: Bool { ["SessionEnd", "stopped", "exited"].contains(kind) && !fromSubagent && !keepsClaude }

  /// Whether the event is the SessionEnd of `/clear` or `/resume`. claude keeps running across both.
  public var keepsClaude: Bool { kind == "SessionEnd" && ["clear", "resume"].contains(data["reason"]?.string) }

  /// Whether the event is the SessionEnd of a claude that the user ended in claude, such as with `/exit`. Claude
  /// Code gives every other end, a crash that still runs the hook included, the reason `other` or a newer one.
  public var leavesOnPurpose: Bool {
    kind == "SessionEnd" && !fromSubagent && ["prompt_input_exit", "logout"].contains(data["reason"]?.string)
  }
}

/// What `sb ls` and the GUI show for a session.
public struct SessionSummary: Codable, Equatable, Sendable, Identifiable {
  public var id: String
  public var name: String
  public var cwd: String
  /// The folder that `new` made the worktree from. Only a session with one
  /// can remove its worktree.
  public var repo: String?
  /// The main checkout of the git repo that holds `cwd`, with symlinks
  /// resolved, or nil when `cwd` is in no git repo. Unlike `repo`, it does
  /// not mean that sbd made the worktree.
  public var checkout: String?
  /// The GitHub owner/name that the `origin` remote of `checkout` names, or
  /// nil when that remote is missing or is not on GitHub. An sbd that
  /// predates it sends nil. A GitLab project is `gitlabProject`, so a bare
  /// `#123`, an overdue wait, and Settings' issue sources keep reading a
  /// GitHub repository.
  public var repository: String?
  /// The GitLab project path that the `origin` remote names, such as
  /// `acme/widgets`, or nil when origin is not a GitLab project.
  public var gitlabProject: String? = nil
  /// True once sbd has read `checkout` and its origin remote. While it is
  /// nil, a nil `repository` means sbd hasn't looked yet, not that the
  /// folder has no GitHub remote.
  public var repositoryRead: Bool?
  /// The folder that names the session's repo. An sbd that predates
  /// `checkout` sends only `repo`.
  public var repoFolder: String? { checkout ?? repo }
  /// The branch that the session's folder has checked out.
  public var branch: String?
  /// The branch that the session started on, set only when `BranchSwitch.startBranch` finds that the folder
  /// moved off it. Only this Mac gets it.
  public var startBranch: String?
  /// The numbers of every PR that the session has had except its current one, in ascending order. Nil when it
  /// had none. Only this Mac gets them.
  public var earlierPRs: [Int]?
  /// The session's conversation, or for a Codex session its thread, which is empty until the thread starts.
  public var claudeSessionId: String
  /// The agent that runs the session. An sbd that predates Codex sessions sends nil.
  public var agent: Agent?
  public var runningAgent: Agent { agent ?? .claude }
  public var state: AttentionState
  public var reason: String
  /// The shell command that `reason` names, or nil when the reason is something else. Only this Mac gets it.
  public var runningCommand: RunningCommand?
  /// When the session entered its state, in ms since the epoch.
  public var since: Int64
  public var lastActivity: Int64
  /// True from claude's SessionStart until claude ends or exits.
  public var live: Bool
  public var claudePid: Int?
  /// When sbd last started or resumed the agent. It names that launch, as `HeldText.Reply.launch` does. It is nil
  /// before the first launch, and an sbd that predates it sends nil.
  public var launch: Int64?
  /// The earliest time from which the Claude pane can have dropped the user's keys, because the session's last claude
  /// ended. It is the start of sbd's last read that showed that claude running, less 3 s for an end that sbd did not
  /// cause, and never before the claude's launch. So claude may have read some of what the user typed from then on.
  /// It changes only when a claude that sbd saw running ends, and not when the user ended it in claude, such as
  /// with `/exit`. It is on sbd's clock, also for a session on a host. It is nil until this run of sbd saw such an
  /// end, and an sbd that predates it sends nil.
  public var keysLostSince: Int64?
  /// Names the end of claude that last set `keysLostSince`. Two ends can give the same time, and they never share this
  /// id, also across restarts of sbd. It is nil when `keysLostSince` is.
  public var keysLostEnd: UUID?
  /// True while a terminal shows the session's Claude pane.
  public var attached: Bool
  public var lastReply: String?
  /// Names `lastReply` while it ends the session's last turn, as `SessionFacts.finishedReply` does. An sbd that predates
  /// it sends nil.
  public var finishedReply: Int64?
  public var waits: [Wait]
  public var notes: [Note]
  /// Nil when the session has none.
  public var schedules: [Schedule]?
  /// Open and deferred permission prompts and questions, oldest first.
  public var cards: [Card]
  /// True while Claude Code shows a permission or question dialog, with or
  /// without a card. Without a card, only the terminal can answer it.
  public var openPrompt: Bool
  public var parent: String?
  /// True for a Manager conversation.
  public var manager: Bool?
  /// A Manager conversation's MCP servers besides switchboard, or nil for the full setup.
  public var mcp: [String]?
  /// The field to read for what the session is. `manager` and `chat` stay
  /// in the JSON for the tools that read them.
  public var kind: SessionKind = .work
  /// The id of the group whose chat this session is.
  public var chat: String?
  /// A chat's or a Manager conversation's replies and unread count. It is nil for a work session.
  public var activity: ChatActivity?
  /// True for a pinned Manager conversation.
  public var pinned: Bool?
  /// True while the session is highlighted. Nil otherwise.
  public var highlighted: Bool?
  public var followup: Followup?
  /// When the session was added, in ms since the epoch. An imported
  /// follow-up was added on the date of its line.
  public var created: Int64?
  /// What the session is for, in one sentence that a model wrote from the session's first prompt. It is nil when the
  /// prompt didn't say, or when no model read the prompt. It doesn't change when the session gets a PR.
  public var goal: String?
  public var pr: PRSummary?
  /// The model's last brief of `pr`, or nil when it has none.
  public var prBrief: Box<PRBriefSummary>?
  /// True when `sb done` or the app marked the session done. A merged or
  /// closed PR can put a session in Done without it.
  public var markedDone: Bool
  /// What the session needs from the user, or nil when it needs nothing.
  public var triage: TriageItem?
  /// The decisions that the user started to answer, or nil when no list is open.
  public var decisions: DecisionList?
  /// True when sbd sent the answers to the item's decisions and the item
  /// waits for the session's next prompt to replace it.
  public var decisionsSent: Bool?
  /// Whether the last decisions submit reached the session, or nil before any submit.
  public var decisionsDelivery: DecisionsDelivery?
  /// The account's folder, or nil when the session never recorded one.
  public var account: String?
  /// Whether `sb cleanup` can remove the worktree of a finished PR, or did.
  public var cleanup: CleanupStatus?
  /// The id of the session's group, or nil for Ungrouped.
  public var group: String?
  /// The name and description of the session's group.
  public var groupName: String?
  public var groupDescription: String?
  /// The PRs that the session's open PR waits on, or nil when it waits on none.
  public var dependencies: [Dependency]?
  /// The stack of PRs that the session's PR belongs to, or nil when no other PR builds on it or under it. Only
  /// `sb get` and the app show it.
  public var stack: PRStack?
  /// How far the folder's HEAD is from the open PR's base, or from the remote's default branch without a PR. Nil for a
  /// session that is not work, has a finished PR, or whose folder has no such remote-tracking branch. Only the app and
  /// `sb get --json` show it.
  public var divergence: BranchDivergence?
  /// The plans attached to the session and to its group, or nil when there are none.
  public var plans: [PlanSummary]?
  /// The artifacts that the session published, in first-publish order, or nil when there are none.
  public var artifacts: [SessionArtifact]?
  /// The session's links, oldest first, or nil when there are none: the links of known kinds that sbd found in the
  /// session's prompts and sent Slack messages, less the hidden ones, and the links that the user or Claude added.
  public var links: [ExternalLink]?
  /// When sbd last started a fresh conversation for the operator, or nil before the first one and for other kinds.
  public var conversationStarted: Int64?
  /// The review that a docket row tracks, or nil for any other session.
  public var docket: DocketSummary?
  /// gh's error from the last failed merge of the PR's head commit.
  public var mergeError: String?
  /// The name of the session that owns the PR this session works on. sbd shows no PR on this session while that
  /// session owns it.
  public var prOwnedBy: String?
  /// True when the user acknowledged the session's Inbox item, which moves
  /// it to Waiting until something new holds it or a new turn starts.
  /// For the operator it is also true while an undo would reopen the reports that the acknowledgment closed.
  /// It lasts until the user writes to the operator or a new report arrives. The state doesn't change.
  public var acknowledged: Bool?
  /// True while the session works on a message that the user sent to answer
  /// its rule's Inbox item, which holds it in Waiting.
  public var requested: Bool?
  /// True while the session's claude can't go on until the user fixes something outside the conversation, as
  /// `Verdict.claudeBlocked` lists, and the user hasn't set the session aside. A Manager conversation or a chat then
  /// gets the item and the Needs you mark that a blocking prompt gives.
  public var claudeBlocked: Bool?
  /// True while the session's start of claude waits behind the live cap.
  public var queued: Bool?
  /// When that start queued. It names the start, so that text held for it reaches no other one.
  public var queuedSince: Int64?
  /// Claude Code's permission mode, such as `default` or `auto`, or nil when
  /// no hook has reported it since claude started.
  public var permissionMode: String?
  /// True when the session has no shell pane, because its shell exited or
  /// the user closed it.
  public var shellClosed: Bool?
  /// The session's place on the board. Nil for the Manager, a group chat,
  /// and a docket row.
  public var board: BoardPlacement?
  /// The GitHub issues that the session works on, first the one the tile
  /// shows. nil when no source names one, for every session that has no
  /// `board`, and for a follow-up that hasn't started.
  public var issues: [SessionIssue]?
  /// The PostHog self-driving report that the session works on.
  public var selfDrivingReport: SelfDrivingReportRef?
  /// The work item that the session works on.
  public var item: Box<WorkItemRef>?
  /// The remote host that the session runs on, or nil for this Mac.
  public var host: String?
  /// The state of the host's link, or nil for a session on this Mac and for a host that has no link.
  public var link: LinkState?
  /// The workspace of the session's own devbox on a perSession host, or nil.
  public var box: String?
  /// True while sbd prepares the session's host and refuses the session's terminals until it is done: it creates the
  /// session's own devbox or checks out its branch there, hogli runs to start the host's stopped devbox, or the
  /// host's link has connected and sbd's reconcile has not finished on that connection. sbd ends each of these
  /// without another request. Nil otherwise.
  public var preparing: Bool?
  /// The session's link, `switchboard://session/<id>`, which agents copy into
  /// their replies. An sbd that predates it sends nil.
  public var url: String?
  /// The session's pause, or nil when it isn't paused.
  public var pause: Pause?
  /// Why the paused session needs you, from sbd's verdict, or nil while its pause waits.
  public var pauseDue: PauseDue?
  /// Why the paused session shows its own state again, such as "CI failed", or nil while the pause hides it. The
  /// session stays paused. Never set together with `pauseDue`.
  public var pauseWake: String?
  /// How many messages wait in sbd's queue for the session: for a paused session's resume, for the end of the
  /// turn, or for claude's next start. It is nil when the session isn't paused and its queue is empty.
  public var heldMessages: Int?
  /// True when a prompt that the user sent arrived after `lastReply` was written. Nil otherwise. When that prompt's
  /// turn ended without a Stop, an ask in the reply is still open.
  public var replyAnswered: Bool?
  /// The background jobs that run under the session's claude, or nil when none runs.
  public var backgroundJobs: Int?
  /// The session's subagents that run, or nil when none runs.
  public var subagents: Int?
  /// True when a PR rule leads although the session's background job or subagent runs, because
  /// `recheckSeconds.requested` passed since its turn ended or because your request on the rule decides. Nil otherwise.
  public var busyHoldEnded: Bool?
  /// The session's place in sbd's removal job, or nil when no removal is
  /// queued, running, or failed.
  public var removal: Removal?
  /// The session's reclaim, or nil when its rebuildable files are in place.
  public var reclaim: Box<Reclaim>?
  /// The pause or the removal that the session asked for and that sbd applies when its turn ends.
  public var atTurnEnd: Box<TurnEndAction>?
  /// What sbd did with the worktree since the session was marked Done, or nil when it has nothing to say about it.
  public var doneWorktree: Box<DoneWorktree>?
  /// True when sbd starts claude only after a resume, because the worktree's folder is back, or files that sbd saved
  /// from it wait, and no resume finished with them. Nil otherwise, also while the folder of a removed worktree is gone.
  public var resumeUnfinished: Bool?
  /// The folder in sbd's home that holds files that sbd saved from the session's worktree, or nil when it holds none. A
  /// removal of the session with its worktree deletes them, whether or not the worktree is back.
  public var savedFilesFolder: String?
  /// Where the worktree's folder is while sbd neither deleted it nor could put it back, or nil. sbd starts nothing in
  /// the session until the user moves it away.
  public var worktreeSetAside: String?
  /// The input context of a Manager conversation's latest turn, or nil for every other session and while no turn
  /// has reported one since the last `/clear` or compaction.
  public var contextTokens: Int?
  /// The suggestion in a Manager conversation's header to end it, or nil when there is none.
  public var endHint: EndHint?
  /// Why the Operator chat can't start a new task now, as `operator-clear` would refuse it, or nil when it can. It is
  /// nil for every other session.
  public var clearBlocker: String?
  /// The operator's waits that a Manager conversation handed off, or nil when there are none.
  public var handedWaits: [Wait]?

  public init(
    id: String, name: String, cwd: String, repo: String?, branch: String?, claudeSessionId: String,
    state: AttentionState, reason: String, since: Int64, lastActivity: Int64, live: Bool,
    claudePid: Int?, attached: Bool, lastReply: String?, waits: [Wait], notes: [Note], cards: [Card] = [],
    openPrompt: Bool = false, pr: PRSummary? = nil, markedDone: Bool = false
  ) {
    self.id = id
    self.name = name
    self.cwd = cwd
    self.repo = repo
    self.branch = branch
    self.claudeSessionId = claudeSessionId
    self.state = state
    self.reason = reason
    self.since = since
    self.lastActivity = lastActivity
    self.live = live
    self.claudePid = claudePid
    self.attached = attached
    self.lastReply = lastReply
    self.waits = waits
    self.notes = notes
    self.cards = cards
    self.openPrompt = openPrompt
    self.pr = pr
    self.markedDone = markedDone
  }
}

/// The tmux targets of a session's two terminals.
public struct Terminals: Codable, Hashable, Sendable {
  public var tmux: String
  public var socket: String
  public var claude: String
  public var shell: String
  /// The remote host that holds the tmux server and its socket. Nil means this Mac.
  public var host: String?
  /// How a terminal reaches the host's tmux. sbd sets it whenever it sets `host`. `tmux` and `socket` are then
  /// paths on the host.
  public var route: SSHRoute?

  public init(
    tmux: String, socket: String, claude: String, shell: String, host: String? = nil, route: SSHRoute? = nil
  ) {
    self.tmux = tmux
    self.socket = socket
    self.claude = claude
    self.shell = shell
    self.host = host
    self.route = route
  }

  /// The command that attaches a terminal to one of the two panes. On a host, ssh's terminal carries no locale, so
  /// `-u` tells tmux that the terminal takes UTF-8.
  ///
  /// tmux copies SSH_AUTH_SOCK from each terminal that attaches into the pane's tmux session, and a claude or a
  /// window that starts there later gets it. The ssh login's value names a socket that ends with the link's
  /// connection, and a terminal without the variable makes tmux remove it from the session. So the terminal gets
  /// the host's `agent.sock`, which sbd keeps beside the tmux socket and points at each connection.
  public func attachCommand(_ pane: Pane) -> [String] {
    let target = "=\(pane == .claude ? claude : shell)"
    guard let route else { return [tmux, "-S", socket, "attach-session", "-t", target] }
    let agent = "\((socket as NSString).deletingLastPathComponent)/agent.sock"
    return route.command(["env", "SSH_AUTH_SOCK=\(agent)", tmux, "-u", "-S", socket, "attach-session", "-t", target])
  }

  /// Why this Mac can't attach to the terminals, or nil when it can. An sbd from before `route` answers a session on
  /// a host with the host's tmux paths alone, which this Mac can't run.
  public var routeProblem: String? {
    guard let host, route == nil else { return nil }
    return "sbd gave no ssh route to \(host). Restart sbd with: sb service install"
  }
}

public enum Pane: String, Sendable {
  case claude
  case shell
}

public func nowMs() -> Int64 {
  Clock.now()
}

/// The first line of the text that has more than spaces, trimmed. It reads no further than that line.
public func firstLine(_ text: String) -> String? {
  var rest = text[...]
  while !rest.isEmpty {
    let end = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
    let line = rest[..<end].trimmingCharacters(in: .whitespaces)
    if !line.isEmpty { return line }
    rest = end == rest.endIndex ? "" : rest[rest.index(after: end)...]
  }
  return nil
}

/// The text on one line, with each whitespace run, line breaks included, as one space.
func collapsingWhitespace(_ text: String) -> String {
  text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

extension NSRegularExpression {
  /// Whether the pattern matches anywhere in `text`.
  func hasMatch(_ text: String) -> Bool { firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
}

/// The text on one line, cut to `max` characters with an ellipsis.
public func oneLine(_ text: String, max: Int = 70) -> String {
  let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    .filter { !$0.isEmpty }.joined(separator: " ")
  return truncated(line, max: max)
}

/// The start of `text` on one line of at most `max` characters. Each run of whitespace and line breaks becomes one
/// space, and none starts the line, so whitespace never takes the room of the text after it. It reads `text` only
/// until the line is full.
func startOnOneLine(_ text: String, max: Int) -> String {
  var line = ""
  // At least `line.count`. A combining mark after a whitespace run joins the space into one character.
  var count = 0
  var gap = false
  for character in text {
    if character.isWhitespace {
      gap = count > 0
      continue
    }
    if gap {
      line.append(" ")
      count += 1
      gap = false
    }
    line.append(character)
    count += 1
    if count > max {
      count = line.count
      if count > max { break }
    }
  }
  return truncated(line, max: max)
}

/// The text without terminal escape sequences and without control characters other than line breaks, with each tab as
/// a space. A terminal would act on them where `sb` prints the text.
func stripTerminalCodes(_ text: String) -> String {
  let unescaped = text.replacingOccurrences(of: "\u{1B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
  var stripped = ""
  stripped.unicodeScalars.append(
    contentsOf: unescaped.unicodeScalars.lazy.map { $0 == "\t" ? " " : $0 }
      .filter { $0.properties.generalCategory != .control || Character($0).isNewline })
  return stripped
}

/// The text cut to `max` characters, the last of which is an ellipsis.
public func truncated(_ text: String, max: Int) -> String {
  text.count <= max ? text : String(text.prefix(max - 1)) + "…"
}

/// The text cut to `max` Unicode scalars, the last of which is an ellipsis. One `Character` can hold any number of
/// scalars, so a count of characters doesn't limit the size.
public func cappedScalars(_ text: String, max: Int) -> String {
  let scalars = text.unicodeScalars
  guard scalars.count > max else { return text }
  return String(String.UnicodeScalarView(scalars.prefix(max - 1))) + "…"
}

/// The parts joined as an English list: "a", "a and b", or "a, b, and c".
public func englishList(_ parts: [String]) -> String {
  switch parts.count {
  case 0, 1: parts.joined()
  case 2: parts.joined(separator: " and ")
  default: parts.dropLast().joined(separator: ", ") + ", and " + parts.last!
  }
}

private let timestamp = ISO8601DateFormatter()

/// Writes a timestamped line to stderr, which launchd sends to sbd.log.
public func logLine(_ message: String) {
  // `write(_:)` would end the process when the write fails, such as on a full disk.
  try? FileHandle.standardError.write(contentsOf: Data("\(timestamp.string(from: Date())) \(message)\n".utf8))
}

public enum Version {
  public static let text = "0.1.0"
}
