import CryptoKit
import Foundation
import SwitchboardCore
import os

private func jobQueue(_ name: String, width: Int) -> OperationQueue {
  let jobs = OperationQueue()
  jobs.name = name
  jobs.maxConcurrentOperationCount = width
  return jobs
}

/// Runs `body` and logs "`what`: <the error>" when it throws. It returns whether `body` finished.
@discardableResult func logFailure(_ what: @autoclosure () -> String, _ body: () throws -> Void) -> Bool {
  do {
    try body()
    return true
  } catch {
    logLine("\(what()): \(error)")
    return false
  }
}

/// sbd's state and operations. Every change runs on `queue`, so requests,
/// hooks, and the stop rule see one consistent state. Work that takes long,
/// such as git, a process snapshot, or a paste, runs off that queue, because
/// claude waits on each hook that sbd handles there.
public final class Service {
  public let home: Home
  let config: Config
  let store: Store
  let work: any WorkScheduler
  /// This Mac's site. Sessionless work, such as the shared MCP servers and import, runs here.
  let mac: MacSite
  let sbPath: String
  let queue = DispatchQueue(label: "sbd.state")
  /// Each paste waits 300 ms before its Enter, so pastes run here, in order.
  let pasteQueue = DispatchQueue(label: "sbd.paste")
  /// The removal job runs here, one session at a time.
  let removalQueue = DispatchQueue(label: "sbd.removal")
  /// The sweep of `removeDoneAfterDays` runs `rm`'s checks here, off the state queue.
  let autoRemovalQueue = DispatchQueue(label: "sbd.auto-remove")
  let gitStalls = GitStalls()
  /// Deletes the trash folders, one at a time. A reclaim on another volume than the trash ends only after its deletes
  /// here, and macOS can keep `.background` work from running for minutes on a busy Mac.
  let trashQueue = DispatchQueue(label: "sbd.trash", qos: .utility)

  struct Entry {
    var session: Session
    var facts = SessionFacts()
    /// Messages that wait for a paste: for a turn to end, for claude to start, or for a paused session's resume.
    /// Each end of a turn, each SessionStart, and sbd's start pastes the oldest one. A stopped claude's
    /// messages wait for its next launch. A message whose last paste has no known outcome waits for the check of
    /// that paste first.
    var pending: [QueuedMessage] = []
    /// When the tick first saw a running claude that no SessionStart reported.
    var unreportedSince: Int64?
    /// The message that sbd last pasted or launched claude with. Until
    /// that prompt's UserPromptSubmit arrives, the session counts as busy, so
    /// a second message waits instead of landing in the first one's turn.
    /// A built-in command such as `/compact` sends no UserPromptSubmit. Its paste clears this once it lands.
    /// `load` sets it from `SessionFacts.promptOnItsWaySince`, which the log keeps for a launch prompt and a paste.
    var inFlight: InFlight?
    /// Whether a message is queued for the session, or sbd pasted or launched one that claude has not confirmed.
    var hasMessageOnItsWay: Bool { !pending.isEmpty || unconfirmedMessages > 0 }
    /// How many messages sbd pasted or launched that claude has not confirmed. Another prompt clears `inFlight`, so this
    /// also reads the pastes. A paste that claude never confirms counts as `UnconfirmedPastes` says.
    var unconfirmedMessages: Int {
      let now = nowMs()
      // `pastesOpen` already counts a paste that started and has not ended, so the list adds only the ended ones.
      // `inFlight` can mark one of these same messages, so it counts only when nothing else does.
      // `pending` already holds a message whose paste has no known outcome.
      let onItsWay = !awaitsPasteOutcome && (inFlight != nil || unconfirmedPastes.waits(now: now))
      return max(pastesOpen + unconfirmedPastes.endedCount(now: now), onItsWay ? 1 : 0)
    }
    /// The conversation that the user asked to clear, while the clear waits for claude to exit. A restart of sbd
    /// drops it.
    var clearRequest: ConversationMark?
    /// Whether the store refused the session's latest prompt, so the log does not hold the start of its turn. A
    /// restart of sbd drops it.
    var promptUnstored = false
    /// Why a removal that the session asked for must not start, or nil. Only the session's next request clears it.
    /// `selfRemovalDropReason` and `dropSelfRemoval` set it, whether or not a request is stored. It starts with a
    /// reason, because claude's hooks from while sbd was down are lost.
    var selfRemovalDropped: String? = Service.restartDropReason
    /// The messages that left `pending` for a paste that has not ended. `inFlight` can't count them, because any
    /// UserPromptSubmit clears it.
    var pastesOpen = 0
    /// The pastes whose UserPromptSubmit sbd has not seen. Another prompt clears `inFlight`, but it takes none of these
    /// from the list.
    var unconfirmedPastes = UnconfirmedPastes()
    /// The session's conversation now.
    var conversationMark: ConversationMark {
      ConversationMark(
        conversation: session.claudeSessionId, started: facts.conversationStarted, turns: facts.turnsSinceReset)
    }
    /// The text of the last message that waited for claude's empty prompt box. The log names each held message once.
    var heldText: String?
    /// Text that `type-held` pasted and that claude's prompt box has not shown. See `awaitsHeldText`.
    var unseenHeldText: UnseenHeldText?
    /// When a check for a held message first found no prompt box on the screen, until a check finds one.
    var noPromptBoxSince: Int64?
    /// The launch whose startup screen sbd couldn't read, and when a check first found that. A check that reads the
    /// screen clears it.
    var unreadStartup: (launch: Int64?, since: Int64)?
    /// Counts the calls to `deliverPending`. Only the newest call's timer
    /// pastes, so a held message keeps one retry timer however many messages
    /// queue behind it.
    var deliveryGeneration = 0
    /// The fallback name while the call that names the session has not answered. A rename clears it. An answer
    /// applies only while the session still has this name, so a late answer can't replace a name that someone chose.
    var pendingName: String?
    /// When the tick last saw a background job under claude. A job sends no
    /// hooks while it runs, so the idle wait counts from here too.
    var lastJobSeen: Int64 = 0
    /// When sbd last handled an event after which claude of a session on a host could have started a job outside a
    /// running turn, or loaded the session, until the tick counts the jobs of a read that began later. An older read
    /// can miss that job. It is set only while claude may run, as `mayRunClaude` says. sbd refuses a merge and stops no
    /// idle claude while it is set.
    var jobsUnreadSince: Int64?
    /// When sbd last took a SessionStart of a session on a host. A read that began earlier can show the pane from before
    /// that claude started.
    var startReportedAt: Int64?
    /// What sbd read of a hookless Codex session's rollouts.
    var codexFollow: CodexFollow?
    /// The branch that sbd shows: the folder's checked-out branch once the poller reads one.
    /// Cleanup and branch deletion read the folder's checked-out branch from git instead.
    var branch: String? { facts.branch ?? session.branch }
    /// How many events `facts` includes.
    var events = 0
    /// The events of replies that the store rejected, oldest first. See `storeUnstoredReplies`.
    var unstoredReplies: [Event] = []
    /// The stored ids of the replies that the store rejected at first, by the negative ids that they had. A caller can
    /// hold an item's old ref while sbd stores the reply, and then record several events that name the ref.
    var renamedReplies: [Int64: Int64] = [:]
    /// How many replies with text sbd recorded since it started. A Stop without text doesn't count, because the
    /// transcript holds its turn's text.
    var replies = 0
    /// When the newest reply that `replies` counts happened. A late host hook's event has a later time than its turn.
    var lastReplyAt: Int64?
    var turnProbe = TurnProbe()
    /// When the tick last saw a terminal on the Claude pane, or the user last opened the session.
    var lastViewed: Int64 = 0
    /// When the user last opened the session, with `open` or `live-next`. The
    /// live cap never stops the session that the user opened last.
    var lastOpened: Int64 = 0
    /// The `lastStop` of the last reply whose summary this sbd started or
    /// skipped. A reply gets one attempt per run of sbd, so a restart retries
    /// a summary that failed.
    var summaryAttempt: Int64 = 0
    var prBrief: PRBriefAttempt?
    var planBrief = PlanBriefAttempt()
    /// When a start of claude queued behind the live cap.
    var queuedSince: Int64?
    /// What caused the queued start. It is set and cleared with `queuedSince`.
    var queuedTrigger: LaunchTrigger?
    /// The `queuedSince` of the start that ran the current claude from the live cap's queue, or nil when claude
    /// started another way. While that start's message waits for its paste, the session stays in Waiting.
    var startedFromQueue: Int64?
    /// When the user opened the stopped session, which starts it ahead of
    /// every queued start. A start of claude clears it.
    var jumpedAt: Int64?
    /// The last try of the queued start that was not sent to the host or got no answer. It is cleared with
    /// `queuedSince`.
    var unansweredStart: StartRetry?
    /// The prompt of the last command that started a Claude pane, when that launch had a prompt and the host gave no
    /// answer to the command. Claude may run with that prompt. A launch that sends no command, or whose command fails with
    /// an answer, keeps the value. It is nil after a restart of sbd, and after a repeat of a start tried to make the folder
    /// of the first prompt, unless the host answered that the folder existed.
    var unansweredLaunchPrompt: String?
    /// Set when a running claude's MCP servers changed. `applyMCPChanges`
    /// relaunches claude once it can take the change.
    var mcpRelaunch: MCPRelaunch?
    /// Whether sbd stopped the claude of the paused session. A stop that failed leaves it false.
    var pauseStopIssued = false
    /// When sbd's last try to stop the claude of the paused session ended, whether or not the stop failed.
    var pauseStopTriedAt: Int64?
    /// Whether `facts` hold every call of the running claude, as `Service.showsEveryCall` decides. This run of sbd
    /// launched it, or it reported a `startup` SessionStart since this run started, or a main Stop that listed no
    /// running subagent while the facts held none. A claude that ran while sbd was down sent hooks that sbd
    /// lost, so its facts can miss a call that runs.
    var callsConfirmed = false
    /// When the session's claude last sent a hook, by sbd's clock.
    var lastHook: Int64?
    /// When sbd began the last read of the processes that showed the session's claude running.
    var seenRunning: Int64?
    /// When this run of sbd last stored a message for the session while it couldn't read the session's host. The time
    /// of a `sent` event from an earlier run can be later than a read of this run, because the Mac's clock can move
    /// back.
    var unreadSendAt: Int64?
    /// See `SessionSummary.keysLostSince`.
    var keysLostSince: Int64?
    /// See `SessionSummary.keysLostEnd`.
    var keysLostEnd: UUID?
    /// When a tool call last left `facts.openCalls`, by sbd's clock. Claude saves the call's result only after sbd
    /// answers the hook that ended it.
    var lastCallEnd: Int64?
    /// The trigger of a resume that came while the paused claude still ran, or whose start failed or waits for a slot
    /// of the live cap, or of a message that `queueForStart` queued. `noteEarlyExit` sets it too. The tick launches
    /// claude for the queued message once claude is stopped, even when it exited before its SessionStart. It stays set
    /// until a launch starts claude, or the running claude reports SessionStart. A paste drops
    /// `.pending`.
    var resumeLaunch: LaunchTrigger?
    /// Whether a paste failed since the last launch. The store can refuse the `requeued` event that says so.
    var pasteFailed = false
    /// The last failed start for a waiting message. It is nil once sbd pasted a message into the claude of the last
    /// launch, once a paste delivered the only message, or once claude reported SessionStart with no message waiting in
    /// `pending` or for a paste to end.
    var relaunchFailure: RelaunchFailure?
    /// Whether a message waited when claude launched, and sbd has pasted none since.
    var launchedForMessage = false
    /// Whether sbd stored `pasting` since the last launch. tmux can return from a paste after the next launch.
    var pasteBeganSinceLaunch = false
    /// The judge of the session's Slack pause condition.
    var slackJudge: SlackJudgeState?
    /// The user's `sb send --run-here` for a work skill in a manager-kind session.
    var skillBypass: SkillBypass?
    /// The last launch whose dead Claude pane `noteCodeModeRefusals` read.
    var codeModeChecked: Int64?
    /// The id of the `sent` event of the message that the last launch passed to claude as its prompt. A prompt that
    /// claude never read goes back to the queue with that event's send details. After a restart of sbd,
    /// `lastLaunchSent` finds it.
    var launchSent: Int64?

    var dialogs = DialogWatch()
    var startupDialogs = StartupDialogWatch()
    /// sbd keeps it in memory only, so a restart reads each moved session's pane again.
    var accountDialogPassed = AccountDialogPassed()
  }

  /// A failed start of claude for a waiting message. A claude that exited before it got the message counts as one.
  struct RelaunchFailure {
    var at: Int64
    /// The session's last launch when the start failed.
    var launch: Int64?
    var error: String
    /// How long the tick waits before it tries again.
    var delayMs: Int64
  }

  /// A try of a start that was not sent to the host or got no answer, after which sbd waits before it tries again.
  struct StartRetry {
    var at: Int64
    /// The connection of the host's link at the try. A new connection tries again without the delay.
    var connection: Int?
    /// How long sbd waits before it tries again on the same connection.
    var delayMs: Int64
    /// Whether the host never got the start, so no claude can run since `at`.
    var unsent = false
  }

  /// A message on its way to claude.
  struct QueuedMessage {
    var text: String
    /// The message's `sent` event, or nil for a message that has none. A paste checks that the log still holds it.
    var sent: Event?
    /// The `sent` field of the events about the message. Null says that the message has no `sent` event, which a
    /// missing field from an older sbd does not say.
    var sentField: JSON { Self.sentField(sent?.id) }
    /// The data of an event about the message.
    var eventData: [String: JSON] { ["text": .string(text), "sent": sentField] }
    static func sentField(_ id: Int64?) -> JSON { id.map { .number(Double($0)) } ?? .null }
    /// Whether the user sent it with `sb send --run-here`.
    var runHere: Bool { sent?.data["runHere"]?.bool == true }
    /// The message's last paste, when the session's host did not say whether it ran. sbd pastes the message again only
    /// after the checks in `Service+UnansweredPaste.swift`.
    var unanswered: UnansweredPaste?
  }

  /// Whether a message is queued for the session or on its way, so a prompt sent now could land in its turn.
  /// A launch's prompt stays on its way until SessionStart, for up to `startingMs`. A paste stays on its way until it
  /// ends, however long it waits in the paste queue, and then for `inFlightMs`, even after claude exits. When claude
  /// exited after the paste started, that time counts from the paste's start. That time starts again as
  /// `UnconfirmedPastes` says. The queue of a stopped claude in a session that is neither paused nor reclaimed does
  /// not count. A send launches that claude, and the launch takes the queued messages in order before
  /// the new one. A claude that exits before its SessionStart leaves its queue for that next launch or for the tick's.
  /// A start that waits behind the live cap does count, because a send then only adds to the queue that the start
  /// delivers.
  func messageWaiting(_ e: Entry, now: Int64) -> Bool {
    if e.pastesOpen > 0 || promptInFlight(e, now: now) { return true }
    guard !e.pending.isEmpty else { return false }
    return e.queuedSince != nil || e.session.startHold != nil || claudeState(e.session.id) != .stopped
  }

  /// Whether a launch's prompt or a paste is inside its in-flight window. Unlike `messageWaiting`, it leaves out a
  /// paste that waits in the paste queue past that window.
  func promptInFlight(_ e: Entry, now: Int64) -> Bool {
    if e.unconfirmedPastes.waits(now: now) { return true }
    guard let sent = e.inFlight?.since else { return false }
    let starting = !e.facts.startedSinceLaunch && now - (e.facts.lastLaunch ?? 0) < Service.startingMs
    return starting || now - sent < Service.inFlightMs
  }

  /// The trigger of the launch that the tick starts for the session's stopped claude, or nil for none. A message
  /// sent while claude exited waits in `pending` for a launch. A claude that died before its SessionStart isn't
  /// launched again for it until `noteEarlyExit` or another caller sets `resumeLaunch`. A Code Mode retry that hasn't
  /// started claude launches with or without a message. These launches come at most every 5 s. After
  /// a launch that failed, the next one waits for the failure's `delayMs`. A paused session's messages wait for the
  /// resume, and so do those of a session that pauses when its turn ends. A reclaimed session's wait for the restore,
  /// and a start that the live cap queued waits for its slot. A claude that exited at the account dialog waits for a
  /// new message.
  static func relaunchTrigger(_ e: Entry, now: Int64) -> LaunchTrigger? {
    guard tickMayLaunch(e, now: now), e.relaunchFailure.map({ now - $0.at >= $0.delayMs }) ?? true else { return nil }
    if let retry = e.facts.codeModeRetry { return retry }
    guard !e.pending.isEmpty, e.facts.startedSinceLaunch || e.resumeLaunch != nil else { return nil }
    return e.resumeLaunch ?? .pending
  }

  /// Whether nothing holds the stopped session back from a launch by the tick, apart from the delay after a failure.
  private static func tickMayLaunch(_ e: Entry, now: Int64) -> Bool {
    e.session.startHold == nil && e.session.pendingPause == nil && e.queuedSince == nil
      && now - (e.facts.lastLaunch ?? 0) >= relaunchGapMs && !e.facts.exitedAtAccountDialog
  }

  /// Launches the stopped claude of the session `id` when `relaunchTrigger` names a trigger. The tick calls it and
  /// answers no request, whatever trigger the launch has. So a fresh conversation that the user asked for and the
  /// store can't keep is dropped before the launch, which would otherwise throw for a user's trigger on every tick.
  /// It runs on the state queue.
  func relaunchIfDue(_ id: String, now: Int64) {
    guard let e = entries[id], let trigger = Self.relaunchTrigger(e, now: now), !mcpStarting(now: now),
      !siteHoldsStarts(e, now: now)
    else { return }
    applyRequestedResetOrDrop(id)
    do { try launch(id, prompt: nil, trigger: trigger) } catch { noteFailedRelaunch(id, error, now: now) }
  }

  /// Records a failed start when the last launch's claude exited before it got a waiting message. The caller checks that
  /// claude is stopped.
  ///
  /// After a SessionStart, it only adds the delay, because `relaunchTrigger` starts that claude again anyway. It adds
  /// none for a claude that launched with no message waiting or that got one, so a message sent while such a claude
  /// exits doesn't wait.
  ///
  /// Before a SessionStart, it also makes the tick start claude again. `resumeLaunch` stays set until the next launch,
  /// so later ticks don't count the same exit again. It adds nothing for an exit at a dialog, which the user has to act
  /// on. That includes a dialog that sbd couldn't read. A message sent after such an exit ends that hold. It also adds
  /// nothing for a Code Mode refusal, which `codeModeRetry` or the user handles. It waits until the tick has read the
  /// dead pane for such a refusal. No tick reads the pane of a launch older than `CodeModeRefusal.windowMs`, so it
  /// reads that pane itself, on the state queue. sbd does not send a launch's own prompt again, because claude may have
  /// read it. For the same reason, it adds nothing once sbd began a paste during the launch. The messages then
  /// wait for the next start.
  func noteEarlyExit(_ id: String, now: Int64) {
    guard let e = entries[id], !e.pending.isEmpty, e.resumeLaunch == nil, Self.tickMayLaunch(e, now: now) else {
      return
    }
    if e.facts.startedSinceLaunch {
      if e.launchedForMessage { noteExitWithoutMessage(id, now: now) }
      return
    }
    guard !e.facts.startupExitHoldsLaunch, e.facts.startupScreen != .unread, e.pastesOpen == 0,
      codeModeReadDue(id, now: now) == nil
    else { return }
    noteCodeModeRefusalBeforeLaunch(id)
    // The read is still due when the session's host didn't answer it.
    guard let read = entries[id],
      !CodeModeRefusal.shouldRead(
        read.facts, session: read.session, checked: read.codeModeChecked, now: now, window: false),
      read.facts.codeModeRefusedLaunch != read.facts.lastLaunch, !pastedSinceLaunch(id)
    else { return }
    entries[id]?.resumeLaunch = .pending
    noteExitWithoutMessage(id, now: now)
  }

  /// Sets the delay for the last launch's exit, once per launch.
  private func noteExitWithoutMessage(_ id: String, now: Int64) {
    // A start that failed since the launch already set the delay. A later failure with the same error doubles it.
    if let failed = entries[id]?.relaunchFailure, failed.launch == entries[id]?.facts.lastLaunch { return }
    noteFailedRelaunch(id, APIError("claude exited before it got the message"), now: now)
  }

  /// Whether a paste began or failed since the session's last launch. A paste can begin before a launch and reach the
  /// agent that the launch started. An error from tmux does not show that the agent missed the message, and the log
  /// does not say which of two waiting copies was pasted. It compares the order of the events, because the clock can go
  /// back. It returns true when the store can't tell.
  private func pastedSinceLaunch(_ id: String) -> Bool {
    guard entries[id]?.pasteFailed == false,
      let last = try? store.events(
        session: id, kinds: ["started", "resumed", "pasting", "requeued"], limit: 1, newest: true)
    else { return true }
    return last.contains { $0.kind == "pasting" || $0.kind == "requeued" }
  }

  /// Records a failed start for a waiting message, and logs it when its error differs from the last one.
  func noteFailedRelaunch(_ id: String, _ error: any Error, now: Int64) {
    let text = "\(error)"
    var delay = Self.relaunchRetryMs
    if let last = entries[id]?.relaunchFailure, sameError(last.error, text) {
      // Two waits can fail together, before any retry.
      let early = now - last.at < last.delayMs
      delay = early ? last.delayMs : min(last.delayMs * 2, Self.relaunchRetryMaxMs)
    } else {
      logLine("can't start \(id) for its waiting message: \(text)")
    }
    let launch = entries[id]?.facts.lastLaunch
    entries[id]?.relaunchFailure = RelaunchFailure(at: now, launch: launch, error: text, delayMs: delay)
  }

  /// Foundation prints the address of an underlying error, which differs each time.
  private func sameError(_ a: String, _ b: String) -> Bool {
    func plain(_ text: String) -> String { text.replacing(#/NSUnderlyingError=0x[0-9a-fA-F]+/#, with: "") }
    return plain(a) == plain(b)
  }

  /// How long a message counts as in flight without its UserPromptSubmit.
  static let inFlightMs = UnconfirmedPastes.windowMs

  /// A session's conversation at one moment: its Claude session id, when sbd last saw it start fresh, and its turns
  /// since.
  struct ConversationMark: Equatable {
    var conversation: String
    var started: Int64?
    var turns: Int

    /// Whether `later` is this conversation with no turn started since. A `/clear` or a `/resume` in the pane gives
    /// another conversation.
    func stillHolds(at later: ConversationMark) -> Bool {
      conversation == later.conversation && started == later.started && later.turns <= turns
    }
  }

  /// A message that sbd pasted or launched claude with, which claude has not confirmed.
  struct InFlight: Equatable {
    /// When sbd started the paste or the launch. A paste's callback finds its own message by it.
    let sent: Int64
    /// When the message's in-flight window started. SessionStart moves it, because claude reads a launch's prompt
    /// after SessionStart.
    var since: Int64
    /// False for a built-in command such as `/compact`, which starts no turn.
    let startsTurn: Bool

    init(_ t: Int64, startsTurn: Bool = true) {
      sent = t
      since = t
      self.startsTurn = startsTurn
    }
  }

  /// How long a running claude with no SessionStart may run before the tick
  /// counts it as live, because its hook may have failed.
  static let unreportedMs: Int64 = 10_000
  /// How long after its launch a claude with no SessionStart may still be
  /// starting. The tick counts it as live after `unreportedMs`, but a slow
  /// start has not read its launch's prompt yet.
  static let startingMs: Int64 = 60_000
  /// How long after a launch the tick waits before it launches again or counts the claude as exited early. A process
  /// snapshot from before the launch can still show the old dead pane.
  static let relaunchGapMs: Int64 = 5_000
  /// The longest that a claude stays in the process table after it stops reading keys. Over 1,428 stops, the
  /// SessionEnd hook followed `stopped` by 2.8 s at most.
  static let shutdownMs: Int64 = 3_000
  /// How long after a failed launch the tick tries it again. The wait doubles while the error stays the same. A folder
  /// that is gone can stay gone, and each try on a host reads the host on the state queue.
  static let relaunchRetryMs: Int64 = 10_000
  /// The longest wait of the tick between two failed launches with the same error.
  static let relaunchRetryMaxMs: Int64 = 300_000
  /// How long sbd keeps a lookup that found no repo before it reads the folder again.
  static let checkoutRetryMs: Int64 = 60_000

  var entries: [String: Entry] = [:]
  /// The name of each session that sbd removed, by id, as `removed_sessions` records it.
  var removedNames: [String: String] = [:]
  /// The follow-ups that `followup start` is starting and the sessions in `recreating`.
  var starting: Set<String> = []
  /// The `new` requests with a `requestId`, and the approved starts of `localStart` cards, that run now. A repeat waits
  /// on the group. Only the state queue reads and writes it.
  var startsRunning: [StartKey: DispatchGroup] = [:]
  /// The hosts whose `local-start-ask` runs git now. Only the state queue reads and writes it.
  var localStartAsks: Set<SiteKey> = []
  /// The `local_start_decided` data of a claimed `localStart` card that the store refused, by the card's id, with the
  /// session that asked. The card stays open until the store takes it. Only the state queue reads and writes it.
  var unstoredLocalStartDecisions: [Int64: (session: String, data: JSON)] = [:]
  /// The `localStart` cards whose expiry the store refused at least once. Only the state queue reads and writes it.
  var unstoredExpiries: Set<Int64> = []
  /// The sessions whose PR `merge` or a merge action is merging.
  var merging: Set<String> = []
  /// The merge waits, as `holder wait`, whose CI reader runs on `ciReaderQueue`. Only the state queue reads and
  /// writes it.
  var ciReads: Set<String> = []
  /// Runs wait actions, one at a time, off the state queue.
  let followThroughQueue = DispatchQueue(label: "sbd.follow-through")
  /// Runs top-ups, one at a time, off the state queue.
  let topupQueue = DispatchQueue(label: "sbd.topup")
  /// The schedules whose top-up runs on `topupQueue`. The tick skips them, so they stay due until the top-up ends.
  var topupsInFlight: Set<String> = []
  /// Runs headless and script schedules off the state queue, up to `Schedule.maxRunning` at once.
  let scheduleRunQueue = DispatchQueue(label: "sbd.schedule-run", attributes: .concurrent)
  /// Each headless or script run in flight, keyed by the schedule's id. Only the state queue reads and writes it.
  var runsInFlight: [String: RunInFlight] = [:]
  /// The ids of the reclaimed sessions whose restore runs. Only the state queue reads and writes it.
  var restoresInFlight: Set<String> = []
  /// The reclaimed sessions whose restore waits for a slot, oldest first. Only the state queue reads and writes it.
  var restoreQueue: [String] = []
  /// The sessions whose restore in flight sbd cancels. The lock guards it, because each restore reads it on
  /// `scheduleRunQueue`.
  let cancelledRestores = OSAllocatedUnfairLock(initialState: Set<String>())
  /// The sessions whose restore ran when sbd last exited and whose processes sbd still stops. Only the state queue
  /// reads and writes it.
  var orphanedRestores: Set<String> = []
  /// The schedules whose run in flight sbd cancels. The lock guards it, because each run reads it on
  /// `scheduleRunQueue`.
  let cancelledRuns = OSAllocatedUnfairLock(initialState: Set<String>())
  /// config.json as `currentConfig` last decoded it, with its modification date at that read. The config is nil when
  /// config.json didn't decode.
  /// The lock guards it, because the follow-through and top-up queues read the settings too.
  let configRead = OSAllocatedUnfairLock<(stamp: Date?, config: Config?)?>(initialState: nil)
  /// Whether this sbd ever found config.json. The lock guards it, because `doneWorktreeSettings` runs on any queue.
  let configSeen = OSAllocatedUnfairLock(initialState: false)
  /// Runs the CI reader, one read at a time, off the state queue. A judge call there never delays a due merge on
  /// `followThroughQueue`.
  let ciReaderQueue = DispatchQueue(label: "sbd.ci-reader")
  /// The last PR that a merge action merged in each repository, keyed by the lowercased owner/name.
  /// `loadSbdMerges` rebuilds it at startup.
  var lastSbdMerges: [String: SbdMergeRecord] = [:]
  /// The changed files that a merge action read for each PR, keyed by the lowercased owner/name and the number, with
  /// the head they were read at. Only `followThroughQueue` reads and writes it.
  var changedFilesRead: [String: (head: String, files: Set<String>)] = [:]
  /// The sessions whose worktree `resume` is recreating. `requireFolder`, `startRefusal`, and `create` refuse their
  /// folders, `fireDue` runs no schedule there, and `startQueuedRestores` starts no restore there, so nothing starts
  /// in one before the resume starts claude. They are in `starting` too, so no removal takes the folder.
  var recreating: Set<String> = []
  let worktreeHeadQueue = DispatchQueue(label: "sbd.worktree-head")
  /// The sessions whose files `rm` or `cleanup` is removing. `requireStartable` and `livePlan` refuse them, so
  /// nothing launches one while its files go. `rm-queue` skips them.
  var removing: Set<String> = []
  /// The sessions that a running `rm` deletes unless one of its checks fails, so they take no message. The user's `rm`
  /// adds the session before its checks. An `rm` with a `stopRefusal` adds it as its stop begins, because a message
  /// that sbd takes earlier keeps the session.
  var forgetting: Set<String> = []
  /// The sessions whose worktree sbd removes because they were marked Done. None of them is in `removing`, and
  /// the same requests refuse or skip them.
  var doneWorktreeHeld: Set<String> = []
  /// Removes the worktrees of the sessions that were marked Done, one at a time, off the state queue.
  let doneWorktreeQueue = DispatchQueue(label: "sbd.done-worktree")
  /// Whether a pass over the due records is queued or runs. Only the state queue reads and writes it.
  var doneWorktreesRun = false
  /// Starts a pass at the earliest `notBefore` of a waiting record.
  var doneWorktreeWake: DispatchWorkItem?
  /// The session that the removal job removes now without a move of its folder to the trash. Nothing can cancel
  /// that removal any more.
  var deletingInPlace: String?
  /// The wait and schedule ids that `manager-end` lets the removal of each conversation drop, as
  /// `refuseConversationRemoval` reads them.
  var endingDrops: [String: Set<String>] = [:]
  /// The sessions whose PR `review` is asking gh to request a review of.
  var requestingReview: Set<String> = []
  /// The drafts whose reply target a gh read is resolving, or whose unknown
  /// post a gh read is looking for, each as its session id and its
  /// `DraftReplies.key`.
  var resolvingDrafts: Set<String> = []
  /// The drafts that `draft-post` is posting, keyed as `resolvingDrafts` is.
  var postingDrafts: Set<String> = []
  /// The unknown posts that the tick doesn't look for, keyed as
  /// `resolvingDrafts` is: those that it already looked for in this run,
  /// and those that this run posted.
  var checkedUnknown: Set<String> = []
  /// gh's login, which the look for an unknown post's reply reads.
  var ghLogin: String?
  /// The sessions to which sbd is sending a decisions submit, resend, or question.
  var sendingAboutDecisions: Set<String> = []
  /// The sessions that the removal job takes next, in order.
  var removalOrder: [String] = []
  /// The processes that queued each removal, as `Caller.sweepAncestry` reads them, by session id. A removal that has
  /// none here, as after a restart of sbd, sweeps nothing when it keeps the worktree.
  var removalCallers: [String: Set<Int>] = [:]
  /// Stops the leftover processes of sessions that the user marked done, one session at a time, off the state queue.
  let sweepQueue = DispatchQueue(label: "sbd.sweep")
  /// The timer that starts a pass of the removal job at the earliest `notBefore` of the queued removals.
  var removalWake: DispatchWorkItem?
  /// The main checkout of each session folder that a lookup read, or nil for
  /// a folder in no git repo, with the time of the lookup. A folder stays in
  /// its repo, and sbd keeps a checkout that it found. A folder outside git
  /// can become a repo. sbd reads such a folder again after `checkoutRetryMs`.
  /// `failed` marks a lookup that couldn't read the folder, such as a folder
  /// that is gone, which also stores a nil path.
  var checkouts: [SitePath: (path: String?, readMs: Int64, failed: Bool)] = [:]
  /// The folders whose checkout a lookup off the queue is reading.
  var checkoutLookups: Set<SitePath> = []
  /// The main checkout that names the auto-memory folder of each local session folder in a git repo, or nil
  /// for a folder in a bare repo. A folder stays in its repo, so sbd keeps the answer. A folder outside git can
  /// become a repo, so sbd doesn't keep it.
  var memoryCheckouts: [String: String?] = [:]
  /// The GitHub owner/name and GitLab project path that a checkout's origin names.
  struct CheckoutOrigin {
    var github: String?
    var gitlab: String?
    var readMs: Int64
    var failed: Bool
  }
  /// What the origin remote of each checkout names, with the time of the lookup. sbd reads a checkout whose origin
  /// names neither forge again after `checkoutRetryMs`. `failed` marks a lookup where git couldn't read the checkout.
  var repositories: [SitePath: CheckoutOrigin] = [:]
  /// The checkouts whose origin a lookup off the queue is reading.
  var repositoryLookups: Set<SitePath> = []
  /// Each session's folded skill listing and the transcript it was read
  /// from, so that a later `slash-commands` request reads only new lines.
  var slashListings: [String: (path: String, state: SkillListing.State)] = [:]
  /// What the failed `slash-commands` reads of each session on a host got. A read that succeeds removes it, so the
  /// next one sees each file as it is then.
  var slashProgress: [String: SlashReadProgress] = [:]
  /// The PermissionRequest hooks that wait for an answer, by card id.
  var held: [Int64: HeldRequest] = [:]
  /// The hook events of each session on a host that wait for their turn in id order, by session id.
  var hostEvents: [String: HostEventBuffer] = [:]
  /// The hooks that wait for an answer and arrived while sbd recorded their site's spool, by session and event id. Each one
  /// leaves when its event is applied or the recording ends.
  var hostAsks: [HostAsk.Key: HostAsk] = [:]
  /// The cards that events from a host's spool opened before their hooks arrived, by session and event id. A restart of
  /// sbd adds every card of a host's event that was open before it, because the store doesn't tell whether the hook
  /// arrived. Each one leaves when its hook arrives or when its session is removed. One that the restart did not remove
  /// also leaves when sbd keeps another after it closed. One that the restart removed also leaves when the store
  /// rejects an event of its session.
  var spooledCards: [HostAsk.Key: SpooledCard] = [:]
  /// The order window of each new buffer in `hostEvents`. Only tests change it.
  var hostEventWindowMs = HostEventOrder.windowMs
  /// Runs after `handleHostRequest` authorizes a request and before the request runs, off the state queue. Only
  /// tests set it.
  var afterHostAuthorize: (() -> Void)?
  /// Runs this Mac's `sb` for the hosts' `cli` requests. Only tests replace it.
  var hostCLIRunner: HostCLIRunner
  /// Finds the program behind a client's audit token for `runsApp`. Only tests replace it.
  var appCode: any AppCodeLookup = SecAppCodeLookup()
  /// How long a write of an answer on a host's socket may wait for the client to read before sbd drops the
  /// connection. Only tests change it.
  var hostSendTimeoutSeconds: Double = 30
  /// How long `slash-commands` waits for its reads. A host with many skills needs one command for each skill's file,
  /// so this is longer than `Config.hostReadSeconds`. It stays below the 60 s that `sb slash` waits. Only tests
  /// change it.
  var slashReadSeconds: Double = 50
  /// When sbd last pruned the recorded ids of the hosts' events.
  var hostEventsPruned: Int64 = 0
  let triageJobs = jobQueue("sbd.triage", width: 2)
  /// Runs the PR briefs one at a time, apart from `triageJobs`. The first start after an upgrade queues one for each
  /// idle session with an open PR, and Inbox summaries don't wait for them. A brief that the user looks at goes first.
  let prBriefJobs = jobQueue("sbd.pr-briefs", width: 1)
  /// The skills that each account's Manager conversations and operator can load, by account folder and name.
  var skillIndex: [String: [String: CatalogEntry]] = [:]
  /// The classifier's labels, as `Home.skillLabels` holds them.
  var skillLabels = SkillLabelCache()
  /// The last failed run of each cache key, by account folder. A refresh retries one only after `skillRetryMs`.
  var skillFailures: [String: [String: SkillFailure]] = [:]
  /// The last run of each account whose claude call failed, timed out, or didn't start. Every skill of the account
  /// would fail the same way. So a run in the next `skillRetryMs` records this failure for its own key and starts
  /// no claude.
  var skillAccountFailures: [String: SkillFailure] = [:]
  /// When sbd last scanned each account's skills.
  var skillRefreshed: [String: Int64] = [:]
  /// The cache keys whose run waits on `skillJobs` or runs.
  var skillQueued: Set<String> = []
  /// The reason, account folder, and cache key of each `skill_unchecked` event that this run of sbd recorded.
  var skillUnchecked: Set<String> = []
  /// Runs the skill classifier, one run at a time, because a first scan can queue dozens.
  let skillJobs = jobQueue("sbd.skills", width: 1)
  /// Runs the calls that write new sessions' names and goals, apart from `triageJobs`, so names and turn summaries
  /// don't wait on each other.
  let nameJobs = jobQueue("sbd.session-names", width: 2)
  /// Runs the scans of the accounts' skill folders, one at a time.
  let skillScanQueue = DispatchQueue(label: "sbd.skill-scan")
  /// Runs the gh reads of draft reply targets.
  let ghJobs = jobQueue("sbd.gh", width: 2)
  var mcp: [SharedServer] = []
  /// The remote sites: each one's link, site, reconcile queue, and listener, by site key.
  let sites: SiteRegistry
  /// The coder and hogli commands that read and start the hogli hosts' devboxes.
  let boxTools: BoxTools
  /// The last read of `coder list`, which every hogli site shares.
  let coderList = CoderList()
  /// The creation of each per-session box, by session id, from `sb new` until the box's branch is checked out.
  var boxCreations: [String: BoxCreation] = [:]
  /// The user name of Coder's login, which sbd reads once per run.
  var coderUser: String?
  /// What sbd holds in memory for each remote site.
  var siteStates: [SiteKey: SiteState] = [:]
  /// The messages of each session on a host whose paste may have reached claude before sbd stopped. The
  /// reconcile settles them from the transcript on the host.
  var unsettled: [String: [WaitingMessage]] = [:]
  /// The Claude sessions that `claude agents` listed, by Claude session id.
  var remembered: [String: ClaudeSession] = [:]
  var github: GitHubPoller?
  var usageReader: UsageReader?
  var selfDriving: SelfDrivingPoller?
  var selfDrivingSource: SelfDrivingSource?
  var selfDrivingLinks: ItemLinks?
  /// The sources of work items that aren't extensions, by id. sbd sets it once, before it takes requests.
  var itemSources: [String: any WorkItemSource] = [:]
  let extensions: ExtensionLibrary
  /// Only a test sets it after `init`.
  var marketplaces: Marketplaces
  /// The items that a start is in flight on.
  let itemSlots = ActionSlots()
  /// The links of the sources that aren't Self-driving, by the source's id. `links(of:)` fills it.
  let itemLinks = OSAllocatedUnfairLock<[String: ItemLinks]>(initialState: [:])
  var argoCD: ArgoCDAuth?
  /// Why the Trunk poller couldn't read trunk, such as a missing login.
  var trunkProblem: String?
  /// The account that `sb account use` chose, or nil before the first use.
  var chosenAccount: ClaudeAccount?
  var parentNotices = ParentNotices()
  /// Whether `sb autocontinue on` is in force.
  var autoContinueOn = false
  /// Whether `sb activity on` is in force.
  var activityOn = false
  /// When sbd last ran `countActivity`, or 0 before the first tick.
  var activityCounted: Int64 = 0
  /// The open Inbox items, for `inbox_items`. `observeInbox` makes it while the activity log is on.
  var inboxTracker: InboxTracker?
  /// Whether an `observeInbox` waits for the state queue.
  var inboxObserving = false
  /// When the log turned off, while `stopInbox` has not saved the end of the items that were open then.
  var inboxOff: Int64?
  let build = BuildInfo.current
  /// When the last audit ran, or nil before the first tick.
  var audited: Int64?
  /// The session id and check of each finding that the last audit found.
  var auditLogged: Set<String> = []
  /// True once a SessionStart showed that claude names its project folders in a way `ClaudeFolder.name` doesn't
  /// reproduce. Launches then leave out `autoMemoryDirectory` until sbd restarts.
  var memoryPinOff = false
  /// The key that hashes message text for the activity log. sbd reads or makes it at the first hash.
  var activityKey: SymmetricKey?
  /// True from the start of `load` until its trailing state-queue block runs. Events that `load` records off the
  /// state queue start no turn summary, because that block starts the summaries itself.
  var loading = false
  /// The sessions whose snooze from an older sbd still runs and that sbd couldn't pause yet. See `migrateSnoozes`.
  var pendingSnoozes: Set<String> = []
  /// The most claude processes that may run at once on this Mac, or nil for no limit. `sb live --set` and
  /// `sb live --unlimited` change it.
  var liveCap: Int?
  /// Whether new sessions start in auto mode. `sb auto-mode` changes it.
  var defaultAutoMode: Bool
  /// Whether new work sessions open their shell pane. `sb open-shell` changes it.
  var openShellByDefault: Bool
  /// How many days a work session stays Done before sbd removes it, or 0 for never. `sb auto-remove` changes it.
  var removeDoneAfterDays: Int
  /// When this sbd started, in ms since the epoch.
  let startedAt = nowMs()
  var autoRemoval = AutoRemoval()
  /// The `operator` settings that the tick last read, with config.json's modification time then.
  var cachedOperatorSettings: (modified: Date?, settings: OperatorSettings)?
  /// The model of a Manager conversation or a group chat without its own. `sb manager model` changes it.
  var managerModel: String
  /// config.json's `issues`. `sb issues source` and `sb issues team` change it.
  var issueSettings: IssueSettings
  /// The open issues from `issueSettings.sources`, as issues.json holds them.
  var issueCache = IssueCache()
  let references = ReferenceFetches()
  let userStatsReads = UserStatsReads()
  var quota: any QuotaBudget = UnlimitedBudget()
  var groups: [String: SessionGroup] = [:]
  var plans: [String: PlanDocument] = [:]
  /// The plans whose update turn is running.
  var planUpdatesRunning: Set<String> = []
  /// Runs the update turns that the poller starts, one at a time.
  let planJobs = jobQueue("sbd.plans", width: 1)
  var docketPoll = DocketPoll()
  /// The stored Slack threads by `LinkTarget.key`.
  var slackThreads: [String: SlackThread] = [:]
  var slackPoll = SlackPollState()
  /// Slack calls read and write it from more than one thread. No call holds the lock while claude runs.
  let slackAccounts = OSAllocatedUnfairLock(initialState: [String: SlackAccountState]())
  let keeper: SnapshotKeeper
  let tokenReader: TokenReader

  /// The panes and processes from one tmux and ps pass.
  struct Snapshot {
    var panes: [String: PaneRow] = [:]
    /// The claude process in each session's Claude pane, by session id.
    var claudePids: [String: Int] = [:]
    var processes = ProcessTable()
    var taken: Int64 = 0
    /// When the read began. `taken` can be later, because `markStarting` and `markKilled` move it.
    var readAt: Int64 = 0
    /// The connection of the host's link that answered the read. Nil for this Mac.
    var connection: Int?

    /// Shows the session's Claude pane as alive with no claude found yet when the read shows it dead or missing.
    mutating func showStarted(_ id: String) {
      let name = Service.paneName(id, .claude)
      guard panes[name]?.dead != false else { return }
      panes[name] = PaneRow(pid: 0, dead: false, clients: panes[name]?.clients ?? 0)
      claudePids[id] = nil
    }
  }

  /// Where a session's claude is, from the snapshot.
  enum ClaudeState: Equatable {
    case running(Int)
    /// The pane's login shell is loading, before it starts claude. claude
    /// also stays in this state for a moment while it exits.
    case starting
    /// The Claude pane is dead or missing.
    case stopped
    /// A session on a remote host whose host has answered no snapshot on the link's current connection.
    /// It equals no other state, so nothing launches, stops, or records an exit from it.
    case unknown
  }

  /// `boxTools` makes the coder and hogli tools from the config. Only sbd's main passes the real ones.
  public convenience init(home: Home, sbPath: String, boxTools: (Config) -> BoxTools = { _ in .refusing }) throws {
    try self.init(home: home, sbPath: sbPath, boxTools: boxTools, runtime: ServiceRuntime())
  }

  init(
    home: Home, sbPath: String, boxTools: (Config) -> BoxTools = { _ in .refusing }, runtime: ServiceRuntime
  ) throws {
    self.home = home
    self.config = home.loadConfig()
    self.boxTools = boxTools(config)
    self.store = try Store(path: home.database)
    self.work = runtime.work
    self.mac = try MacSite(home: home, config: config, runtime: runtime)
    self.extensions = ExtensionLibrary(root: home.extensions, settings: config.extensions)
    self.marketplaces = Marketplaces(config.extensions.marketplaces) { [gh = config.github.gh] in
      try Self.runGhResult(gh, ["api", $0], timeout: 30)
    }
    self.sbPath = sbPath
    self.hostCLIRunner = HostCLIRunner(program: sbPath)
    self.keeper = SnapshotKeeper(path: home.database, every: config.snapshotEvery)
    self.tokenReader = TokenReader(database: home.database, machine: mac.machine, work: runtime.work)
    self.liveCap = config.liveCap
    self.defaultAutoMode = config.autoMode
    self.openShellByDefault = config.openShell
    self.removeDoneAfterDays = config.removeDoneAfterDays
    self.managerModel = config.manager.model
    self.issueSettings = config.issues
    self.sites = SiteRegistry(
      ssh: findExecutable(config.ssh) ?? config.ssh, home: home, coderList: coderList, runtime: runtime)
    for (name, host) in config.hosts {
      guard let destination = host.sshDestination else { continue }
      sites.add(key: .host(name), config: host, destination: destination)
    }
    _ = configExists()
  }

  public var tickSeconds: Double { config.tickSeconds }

  /// Loads the sessions and rebuilds their facts, queued messages, and the prompts that claude has not submitted
  /// from the event log. It records `delivered` or `delivery_unknown` for each message whose
  /// paste may have reached claude. Its last step queues the pastes of each
  /// running claude's queued messages on the state queue.
  public func load() throws {
    loading = true
    try? FileManager.default.removeItem(atPath: home.explain)
    loadChosenAccount()
    for refusal in Account.survey(claudeConfigDirs: config.claudeConfigDirs, codexHomes: config.codexHomes).refusals {
      logLine("not listing an account: \(refusal)")
    }
    autoContinueOn = autoContinueSwitch.isOn
    activityOn = activitySwitch.isOn
    loadIssueCache()
    skillLabels = SkillLabelCache.load(home.skillLabels)
    try store.pruneSnapshots()
    var uncertain: [String: [WaitingMessage]] = [:]
    for session in try store.sessions() {
      let session = try upgraded(session)
      let (replay, loggedCards) = try replayed(session)
      var e = Entry(session: session)
      e.facts = replay.facts
      e.pending = replay.pending.map { restored($0, session) }
      e.unconfirmedPastes = replay.unconfirmedPastes
      e.inFlight = replay.facts.promptOnItsWaySince.map { InFlight($0) }
      e.launchSent = try lastLaunchSent(session.id, replay.facts)
      e.events = replay.events
      // The store does not keep the time, and the reads from before the restart are gone.
      if session.host != nil, mayRunClaude(e) { e.jobsUnreadSince = nowMs() }
      entries[session.id] = e
      try keepSpooledCardsAfterRestart(of: session, logged: loggedCards)
      holdUnfinishedDoneWorktree(session)
      if !replay.uncertain.isEmpty { uncertain[session.id] = replay.uncertain }
    }
    try store.backfillSessionStarts(entries.values.map(\.session))
    resumeBoxSessions()
    for r in try store.removedSessions() { removedNames[r.id] = r.name }
    for s in try store.claudeSessions() { remembered[s.id] = s }
    for g in try store.groups() { groups[g.id] = g }
    for p in try store.plans() { plans[p.id] = p }
    slackThreads = try store.slackThreads()
    pruneDeclinedSuggestions()
    mac.snapshot = buildSnapshot() ?? Snapshot()
    noteSeenRunning(mac.snapshot, onSite: nil)
    for (id, messages) in uncertain {
      // A transcript on a host can't be read before the host's link is up. The reconcile settles those.
      if entries[id]?.session.host == nil { try settleUncertain(id, messages) } else { unsettled[id] = messages }
    }
    markInterruptedPosts()
    recoverRuns()
    // Replay gives no session its Operator items. The parent marks must include them, or the next digest tells each
    // parent again about an ask that it already heard about.
    syncOperatorItems()
    seedParentMarks(now: nowMs())
    migrateOperatorName()
    migrateReadState()
    try? refreshManagerGuide()
    refreshChatGuides()
    try startMCPServers()
    github = GitHubPoller(
      service: self, settings: config.github, depot: config.depot, trunk: config.trunk, gitlab: config.gitlab)
    let reader = UsageReader(service: self, settings: config.usage)
    usageReader = reader
    quota = reader
    let poller = SelfDrivingPoller(settings: config.selfDriving)
    selfDriving = poller
    let reports = SelfDrivingSource(service: self, poller: poller)
    selfDrivingSource = reports
    selfDrivingLinks = reports.links()
    itemSources = workItemSources(config.extensions)
    extensions.load(config.extensions.installed)
    argoCD = ArgoCDAuth(settings: config.argocd)
    // The steps above take time, so each paste's time starts after them. `facts.live` alone is not enough, because sbd can
    // have missed a SessionStart. `claudeState` alone is not enough, because it is `.stopped` when the process read failed.
    for (id, e) in entries {
      entries[id]!.unconfirmedPastes.sbdRestarted(
        now: nowMs(), agentMayRun: e.facts.live || claudeState(id) != .stopped)
    }
    // The deliveries change `entries` on the state queue, so they start after load's own changes.
    work.async(on: queue) { [self] in
      loading = false
      // A migrated session holds its queued messages, so its pause comes before the deliveries.
      migrateSnoozes(Set(entries.keys), now: nowMs())
      // A summary that was running when sbd stopped never finished. `summarizeTurn` builds the summary on the state
      // queue, so it starts after load's own changes.
      for (id, e) in entries {
        afterTrack(id, evaluate(e.session, e.facts, now: nowMs()))
      }
      for id in entries.keys {
        if case .running = claudeState(id) { deliverPending(id, after: 0) }
      }
      superviseSites(now: nowMs())
      purgeUnnamedTrash()
      tellAboutUnnamedSavedFiles()
      recoverReclaims()
      dropSelfRemovalsAfterRestart()
      resumeRemovals()
      resumeDoneWorktrees()
      loadSbdMerges()
      resumeActions()
      recoverLocalStarts()
      refreshManagerSkills()
    }
  }

  // MARK: Requests

  static let actsOnProcesses: Set<String> = [
    "send", "send-group", "stop", "pause", "resume", "open", "terminals", "shell", "resolve-wait", "answer",
    "account-move",
    "dependency-resolved", "live-next", "operator-clear",
  ]
  /// The requests that show that someone wants the session they name. Each one sets
  /// `selfRemovalDropped`, which ends a removal that the session asked for. `terminals` is not one, because the app sends it to show a session.
  static let cancelsSelfRemoval: Set<String> = ["send", "open", "live-next", "pause", "resume", "answer"]
  static let launches: Set<String> = [
    "send", "resume", "open", "resolve-wait", "answer", "dependency-resolved", "live-next",
  ]
  /// The requests that wait for the host of the session they name, and read its panes and processes first.
  static let needsHost: Set<String> = [
    "open", "pause", "resume", "stop", "send", "answer", "screen", "terminals", "shell", "live-next", "type-held",
  ]
  /// The requests that can send claude a message. Each one first waits up to 5 s for a starting claude
  /// to go live. `open` sends nothing, so it doesn't wait for that.
  static let settles: Set<String> = ["send", "resume", "resolve-wait", "answer", "dependency-resolved"]
  private static let settleSeconds = 5.0

  /// `origin` is the socket that the request arrived on. `caller` lets a request that stops a session's
  /// panes refuse a client inside that session. `hookGone` reports whether the client closed its
  /// connection, which a held PermissionRequest checks while it waits. A quick ask ends its claude turn when it
  /// turns true.
  public func handle(
    _ request: Request, origin: RequestOrigin = .mac, caller: Caller = .inProcess,
    hookGone: @escaping @Sendable () -> Bool = { false }
  ) -> Response {
    var answer = Response.failure("sbd gave no answer")
    handle(request, origin: origin, caller: caller, hookGone: hookGone) { answer = $0 }
    return answer
  }

  /// Runs the request as the other `handle` does and passes its one answer to `reply`, which sends it. A host's
  /// `cli` request calls `reply` while its run still holds one of the host's slots, so the slot stays taken
  /// until the answer is sent.
  public func handle(
    _ request: Request, origin: RequestOrigin, caller: Caller, hookGone: @escaping @Sendable () -> Bool,
    reply: (Response) -> Void
  ) {
    var replied = false
    do {
      if case .remote(let key) = origin {
        return try handleHostRequest(request, site: key, caller: caller, hookGone: hookGone) {
          replied = true
          reply($0)
        }
      }
      // `sender` takes a snapshot, so it runs before `route`'s state queue block.
      let sender: Sender
      do {
        sender = try self.sender(of: request.op, origin: .mac, caller: caller)
      } catch {
        if case .client = caller { queue.sync { dropEverySelfRemoval() } }
        throw error
      }
      reply(try route(request, from: sender, origin: .mac, caller: caller, hookGone: hookGone))
    } catch {
      if !replied { reply(.failure("\(error)")) }
    }
  }

  /// Runs a request from this Mac, or a request from a host that `HostScope.authorize` returned, as the request of
  /// `sender`, which `sender(of:origin:caller:)` found for it. In the state queue block that runs the op, each
  /// session that a host's request names is checked again to be on that host: by `requireOnHost`, or for the parent
  /// of `new` and `spawn`, by `create`. A request that sbd refuses still goes to `dropSelfRemovals`.
  func route(
    _ sent: Request, from sender: Sender, origin: RequestOrigin, caller: Caller,
    hookGone: @escaping @Sendable () -> Bool
  ) throws -> Response {
    var request = sent
    do {
      request = try attributed(sent, by: sender, origin: origin)
      let response = try notingInboxAct(request, sender: sender, caller: caller) {
        try perform(request, origin: origin, caller: caller, sender: sender, hookGone: hookGone)
      }
      // Some handlers return a refusal, such as the decision ops, and others throw it.
      if !response.ok { queue.sync { dropSelfRemovals(refused: request, origin: origin) } }
      return response
    } catch {
      queue.sync { dropSelfRemovals(refused: request, origin: origin) }
      throw error
    }
  }

  private func perform(
    _ request: Request, origin: RequestOrigin, caller: Caller, sender: Sender,
    hookGone: @escaping @Sendable () -> Bool
  ) throws -> Response {
    if Self.appWriteOps.contains(request.op) {
      return try .success(
        prepared(request, origin: origin) { try groupRequest(request.op, request.args, fromApp: sender == .app) })
    }
    switch request.op {
    case "hook":
      return try handleHook(request.args, caller: caller, hookGone: hookGone)
    case "new":
      guard request.args["item"] == nil else {
        throw APIError("a new session can't name a work item. Start the item from the Switchboard app")
      }
      return try .success(
        JSON(
          encoding: startOnce(
            JSONCoding.convert(request.args, to: NewSession.self), origin: origin,
            promptBy: Self.promptAuthor(request.args))))
    case "spawn":
      return try .success(JSON(encoding: spawn(request.args, origin: origin)))
    case "local-start-ask":
      return try .success(JSON(encoding: askLocalStart(request.args, origin: origin, sender: sender)))
    case "local-start-pending":
      return try .success(JSON(encoding: localStartStatus(request.args, origin: origin, sender: sender)))
    case "repos":
      return try .success(JSON(encoding: knownRepos()))
    case "repo-add":
      return try .success(JSON(encoding: addRepo(request.args)))
    case "manager":
      return managerRequest(request.args)
    case "operator":
      return keptSessionRequest(request.args, .operator)
    case "operator-chat":
      return keptSessionRequest(request.args, .operatorChat)
    case "chat":
      return chatRequest(request.args)
    case "chat-log":
      return .success(try chatLog(request.args))
    case "slash-commands":
      return .success(try slashCommands(request.args))
    case "rm":
      return .success(try remove(request.args, caller: caller, handsOff: true))
    case "host-connect":
      return .success(try hostConnect(request.args))
    case "host-setup", "host-doctor":
      return .success(try hostChecks(request.op, request.args))
    case "manager-end":
      return .success(try managerEnd(request.args, caller: caller))
    case "cleanup":
      return .success(try cleanup(request.args, caller: caller))
    case "reclaim":
      return .success(try reclaimRequest(request.args))
    case "rm-done":
      return .success(try removeDone(request.args, caller: caller))
    case "rm-plan":
      return .success(try removalPlan(request.args, caller: caller))
    case "rm-queue":
      return .success(try queueRemovals(request.args, caller: caller))
    case "merge":
      return .success(try mergeRequest(request.args))
    case "review":
      return .success(try reviewRequest(request.args))
    case "draft-post":
      return .success(try postDraft(request.args))
    case "draft-check":
      return .success(try checkDraft(request.args))
    case "wait-approve":
      // The check reads the client's panes, so it takes a new snapshot.
      let fresh = buildSnapshot()
      return try .success(
        queue.sync {
          install(fresh)
          return try approveWait(request.args, caller: caller)
        })
    case "schedule-log":
      // A log can hold a mebibyte, so sbd reads it after it leaves the state queue.
      let log = try prepared(request, origin: origin) { try scheduleLogPath(request.args) }
      return .success(try Self.scheduleLog(log))
    case "type-held":
      return try .success(JSON(encoding: typeHeldRequest(request, origin: origin, caller: caller)))
    case "schedule", "schedules", "remove-schedule", "pause-schedule", "edit-schedule", "run-schedule",
      "schedule-pending":
      return try .success(
        prepared(request, origin: origin) {
          try scheduleRequest(request.op, request.args, origin: origin, caller: caller)
        })
    case "wait", "clear-wait", "resolve-wait":
      let wait = request.op == "wait" ? try? JSONCoding.convert(request.args, to: WaitRequest.self) : nil
      // A reply wait's Slack read can take minutes, so it runs before the state queue block.
      let probe = try probeSlackThread(for: request, wait: wait, origin: origin, clientGone: hookGone)
      return try .success(
        prepared(request, origin: origin) {
          if let probe { try applySlackProbe(probe, clientGone: hookGone) }
          return try waitRequest(request.op, request.args, origin: origin, caller: caller, probed: probe?.ref)
        })
    case "resume":
      // Recreating a worktree checks out a whole repo, so it runs before the state queue block.
      return try .success(resume(request, origin: origin))
    case "pause":
      // The Slack read can fail, or outlast the session's removal of itself, so the request ends that removal first.
      try queue.sync {
        try requireOnHost(request, origin: origin)
        try pauseTargetToKeep(request.args)
      }
      // A Slack condition's read can take minutes, so it runs before the state queue block.
      let probe = try probeSlackThread(for: request, clientGone: hookGone)
      return try .success(
        prepared(request, origin: origin) {
          if let probe {
            try applySlackProbe(probe, clientGone: hookGone)
            try refuseSlackPauseWhenDone(request.args)
          }
          return try pauseRequest(request.args, probed: probe?.ref)
        })
    // An advance runs a tick before the reply, so the stop rule sees the
    // new time. `tick` takes the state queue itself, so `clock` runs here
    // and not in `dispatch`.
    case "clock":
      let now = try queue.sync { try clockRequest(request.args) }
      if request.args["advance"] != nil {
        tick()
        // The removal job's timer runs on real time, so a removal whose `notBefore` the clock passed starts now.
        runRemovals()
      }
      return .success(now)
    // The follow-up requests take the state queue themselves, because `add` and `start` run git first.
    case "followup-add":
      return .success(try JSON(encoding: addFollowup(request.args)))
    case "followup-ls":
      return .success(try JSON(encoding: queue.sync { summaries().filter(\.waitsToStart) }))
    case "followup-start":
      return .success(try JSON(encoding: startFollowup(request.args)))
    case "followup-rm":
      return .success(try removeFollowup(request.args))
    case "followup-import":
      return .success(try importFollowups(request.args))
    case "importable":
      let all = request.args["all"]?.bool ?? false
      return .success(try JSON(encoding: importList(all: all, repo: request.args["repo"]?.string)))
    case "import":
      return .success(try JSON(encoding: importSessions(request.args)))
    case "triage", "choose", "reply", "summary-set", "item-context":
      return try triageRequest(request, origin: origin, caller: caller, hookGone: hookGone)
    case "done":
      let since = nowMs()
      let (id, marked) = try prepared(request, origin: origin) {
        (try lookup(request.args), try dispatch(request.op, request.args, origin: origin))
      }
      if request.args["done"]?.bool != false { sweepAfterDone(id, caller: caller, since: since) }
      return .success(marked)
    case "rm-retry":
      let sender = caller.sweepAncestry()
      return try .success(
        prepared(request, origin: origin) {
          let id = try lookup(request.args)
          let queued = try dispatch(request.op, request.args, origin: origin)
          removalCallers[id] = sender
          return queued
        })
    case "answer":
      // `prepared` waits for the card's host, and this answer needs nothing from it. The start also takes the state queue
      // itself.
      if queue.sync(execute: { (try? chosenCard(request.args))?.kind == .localStart }) {
        return try .success(JSON(encoding: answerLocalStart(request.args, caller: caller)))
      }
      return try .success(
        prepared(request, origin: origin) { try answer(request.args, origin: origin, caller: caller) })
    case "decisions", "decision-answer", "decision-submit", "decision-resend", "decision-discard", "decision-ask":
      return try decisionRequest(request.op, request.args)
    case "plan-attach", "plan-update":
      return .success(try planDocumentRequest(request.op, request.args))
    case "plan-propose", "plan-apply":
      return .success(try planProposalDocumentRequest(request.op, request.args))
    case "plan-artifact-read", "plan-artifact-rewrite", "plan-artifact-apply":
      return .success(try artifactTurnRequest(request.op, request.args))
    case "plan-followup":
      // `planFollowup` takes the state queue itself.
      return .success(try JSON(encoding: planFollowup(request.args)))
    case "issues-refresh", "issues-start", "issues-clone":
      return .success(try issueWorkRequest(request.op, request.args))
    case "selfdriving-refresh", "selfdriving-report", "selfdriving-run", "selfdriving-setup", "selfdriving-key",
      "selfdriving-start", "selfdriving-release", "selfdriving-wait":
      // They wait on PostHog, so they run off the state queue.
      return .success(try selfDrivingWorkRequest(request.op, request.args, caller: caller))
    case "items-sources", "items", "items-refresh", "item", "items-start", "items-do", "items-release":
      return .success(try itemsRequest(request.op, request.args, origin: origin, caller: caller))
    case "extensions", "extension-add", "extension-rm", "extension-enable", "extension-approve",
      "extension-settings":
      return .success(try extensionRequest(request.op, request.args, sender: sender))
    case "extension-browse", "extension-preview", "extension-install", "extension-order":
      // All but the last wait on GitHub, so they run off the state queue.
      return .success(try marketplaceRequest(request.op, request.args, sender: sender))
    case "extension-signin", "extension-signin-wait", "extension-signin-cancel", "extension-signout":
      // They wait on the server, the browser, or the Keychain, so they run off the state queue.
      return .success(try extensionSignInRequest(request.op, request.args, sender: sender))
    case "argocd-login-start", "argocd-login-wait", "argocd-status":
      // They wait on ArgoCD, the IdP, or the browser, so they run off the state queue.
      return .success(try argoCDRequest(request.op, request.args))
    case "poll":
      if request.args["stats"]?.bool == true {
        var report = github?.usageReport().object ?? [:]
        if let health = github?.health(now: nowMs()) { report["health"] = try JSON(encoding: health) }
        return .success(.object(report))
      }
      // A poll waits on GitHub, so it runs off the state queue.
      return .success(github?.poll(all: request.args["all"]?.bool ?? false) ?? [:])
    case "poll-health":
      // A stalled poll holds the poller's queue, so the health reads only locks.
      return .success(try JSON(encoding: github?.health(now: nowMs()) ?? PollHealth()))
    case "sources":
      // The report waits for the poller's queue. A poll holds that queue while it waits for the state queue, so the
      // report runs off the state queue.
      return .success(
        try JSON(encoding: github?.sources(recheck: request.args["recheck"]?.bool ?? false) ?? PRSources(providers: []))
      )
    case "project-history", "project-history-forget", "project-history-backfill":
      // They can decode every record of a project or every audit file, so they take the state queue only for the store.
      return .success(try projectHistoryRequest(request.op, request.args))
    case "stats":
      // The GitHub counts wait on GitHub, so the request runs off the state queue.
      return .success(try JSON(encoding: userStats(request.args)))
    case "session-tokens":
      // It waits for transcript reads, so it runs off the state queue.
      return .success(try JSON(encoding: sessionTokens(request.args)))
    case "ref-details":
      // A fetch waits on GitHub, so it runs off the state queue.
      return .success(try JSON(encoding: referenceDetails(request.args)))
    case "docket-start":
      return .success(try JSON(encoding: startDocket(request.args)))
    case "usage":
      // `usage` runs off the state queue. The reader takes that queue itself
      // to list the accounts, and a refresh waits on the network.
      return .success(try JSON(encoding: usageRequest(request.args)))
    case "quick-ask":
      // A quick ask can run claude for minutes. It runs off the state queue.
      return .success(try quickAsk(request.args, clientGone: hookGone))
    case "explain":
      // An explanation reads the transcript and can run claude for minutes. It runs off the state queue.
      return .success(try explain(request.args, clientGone: hookGone))
    case "operator-judge":
      // A judgment can run claude for a minute. It runs off the state queue.
      return .success(try operatorJudge(request.args, clientGone: hookGone))
    case "manager-skills":
      // A relabel scans the folders and the transcript, so it runs off the state queue.
      return .success(try managerSkills(request.args))
    case "send" where request.args["images"] != nil:
      return try sendWithImages(request, hookGone: hookGone)
    case "account-use", "account-move", "group-account":
      try requireSignedIn(request.args)
      if request.op == "account-move", request.args["stop"]?.bool == true, request.args["dryRun"]?.bool != true {
        try stopAndWait(request, origin: origin, reason: "a move to another account") {
          try sessionsToStopForMove(request.args)
        }
      }
    case "stop":
      let id = try stopAndWait(request, origin: origin, reason: "asked") { [try lookup(request.args)] }[0]
      let fresh = buildSnapshot()
      return .success(
        try queue.sync {
          install(fresh)
          return try JSON(encoding: summary(id, for: origin))
        })
    default:
      break
    }
    return try .success(prepared(request, origin: origin) { try dispatch(request.op, request.args, origin: origin) })
  }

  /// Takes the steps that `request` needs before it acts, then runs `body`
  /// on the state queue. For a request that acts on a session on a host, or messages one, the commands that `body`
  /// sends to the host share the limit of `Config.hostReadSeconds` with those steps, as `HostReadLimit.request` says.
  func prepared<T>(_ request: Request, origin: RequestOrigin, _ body: () throws -> T) throws -> T {
    let target = try requestTarget(of: request, origin: origin)
    let limit = target?.key.map { _ in HostReadLimit(seconds: config.hostReadSeconds, work: work) }
    var hostRead: (site: SiteKey, snapshot: Snapshot?)?
    if let (id, key) = target {
      if let key, let limit {
        if Service.needsHost.contains(request.op) {
          hostRead = try readHost(key, for: request, of: id, within: limit)
        } else {
          // A check of the pane can outlast the wait, so the request leaves it behind.
          let wait = HostReadLimit(seconds: min(Service.settleSeconds, limit.seconds), work: work)
          try? wait.run("the check of \(id)'s claude") { [self] in settle(id, within: wait) }
        }
      } else if Service.settles.contains(request.op) {
        settle(id)
      }
    }
    // The app sends `open` with `terminals` to show a session, which must not wait.
    if request.op == "open", request.args["terminals"]?.bool != true { awaitExit(request.args) }
    if Service.waitsForMCP.contains(request.op) { awaitMCPServers(for: request) }
    // A group send has no session argument. It waits for every server that is starting.
    // A request from inside Claude only opens a card, so it sends nothing and waits for nothing.
    if request.op == "send-group", request.args["confirmed"]?.bool == true, request.args["from"] == nil {
      awaitMCPServers()
    }
    let sendsGroupMessage =
      request.op == "answer" && request.args["behavior"]?.string == "allow"
      && queue.sync(execute: { answersGroupMessage(request.args) })
    if sendsGroupMessage { awaitMCPServers() }
    // A request that acts on claude decides from the current processes,
    // so it takes a new snapshot. Other requests use the tick's. A request
    // about a session on a host takes the host's read instead. An approved
    // group message can reach sessions on this Mac, so it takes both.
    let fresh =
      Service.actsOnProcesses.contains(request.op) && (hostRead == nil || sendsGroupMessage) ? buildSnapshot() : nil
    return try queue.sync {
      try requireOnHost(request, origin: origin)
      if let fresh { install(fresh) }
      if let hostRead { install(hostRead.snapshot, onSite: hostRead.site) }
      // A request in `cancelsSelfRemoval` checks a removal that the session asked for itself, after it has checked
      // its caller.
      if Service.actsOnProcesses.contains(request.op), let id = try? lookup(request.args),
        let refusal = removalRefusal(id), !(Service.cancelsSelfRemoval.contains(request.op) && selfRemoval(id) != nil)
      {
        throw refusal
      }
      return try HostReadLimit.$request.withValue(limit) { try body() }
    }
  }

  /// For a request from a host: throws unless each session that the request names is still on that host. A
  /// session can leave the host, and another can take its id, between `HostScope.authorize` and the op. After a
  /// session's removal, `lookup` of its id can find another session by name or id prefix. So each state queue block
  /// that looks up a session of the request, to act on it or to contact its host, calls this first. It runs on the
  /// state queue.
  func requireOnHost(_ request: Request, origin: RequestOrigin) throws {
    guard case .remote(let key) = origin else { return }
    for id in HostScope.sessionIds(of: request) where entries[id]?.session.siteKey != key {
      throw HostScope.notOnHost(key.host)
    }
  }

  /// The session whose claude `request` can message: the session it names, or
  /// the operator for a `resolve-wait` of a wait that a conversation handed it.
  /// A met pause condition resumes the session that it names.
  private func messaged(_ request: Request) throws -> String {
    let id = try lookup(request.args)
    let waitId = request.args["wait"]?.string
    guard request.op == "resolve-wait", pauseCondition(id, waitId) == nil else { return id }
    return try openWait(id, waitId).holder
  }

  /// The session that `request` acts on or can message, with its site when it is on a host. It is nil for a request in
  /// neither `needsHost` nor `settles`. It throws for a request that `requireOnHost` refuses, before sbd contacts a host.
  private func requestTarget(of request: Request, origin: RequestOrigin) throws -> (id: String, key: SiteKey?)? {
    guard Service.needsHost.contains(request.op) || Service.settles.contains(request.op) else { return nil }
    return try queue.sync {
      try requireOnHost(request, origin: origin)
      guard let id = try? messaged(request) else { return nil }
      return (id, entries[id]?.session.siteKey)
    }
  }

  /// For a request in `needsHost` on the session `id` at the site `key`: waits for the host and for a starting claude
  /// that the request can message, then reads the host's panes and processes. It throws the reason when the host is not
  /// ready or the read got no answer. A `send` does not fail then, because it queues its message: its snapshot is nil,
  /// so the session reads `.unknown`. Nor does an `open` on a hogli site whose link is not connected, which queues its
  /// start until the box runs. A `screen` reads no snapshot, so it only waits for the host and returns nil. The waits
  /// and the read together count as unanswered once `limit` passed, and a reconcile that already began runs on. It runs
  /// off the state queue.
  private func readHost(_ key: SiteKey, for request: Request, of id: String, within limit: HostReadLimit) throws
    -> (site: SiteKey, snapshot: Snapshot?)?
  {
    let readsPanes = request.op != "screen"
    let settles = Service.settles.contains(request.op)
    do {
      let read = try limit.run("the read of \(key.host)'s sessions") { [self] () -> Snapshot? in
        let site = try queue.sync { try self.site(of: id) }
        return try withSiteUse(site) {
          try awaitSite(site, within: limit)
          guard readsPanes else { return nil }
          if settles { settle(id, within: limit) }
          try limit.requireTime()
          return try readSnapshot(onSite: key)
        }
      }
      return read.map { (key, $0) }
    } catch {
      let queuesInsteadOfFailing =
        request.op == "send" || (request.op == "open" && queue.sync { boxHoldsStart(id) })
      guard queuesInsteadOfFailing else { throw error }
      return (key, nil)
    }
  }

  private func dispatch(_ op: String, _ args: JSON, origin: RequestOrigin) throws -> JSON {
    switch op {
    case "ping":
      var ping: [String: JSON] = [
        "pid": .number(Double(getpid())), "home": .string(home.path), "version": .string(Version.text),
      ]
      if let trunkProblem { ping["trunk"] = .string(trunkProblem) }
      return .object(ping)
    case "ls":
      return try JSON(
        encoding: summaries(for: origin).filter {
          $0.state != .notStarted && origin.reaches(entries[$0.id]?.session.siteKey)
        }.map(\.withoutDoneWorktreePaths))
    case "removed-ls":
      return try JSON(encoding: store.removedSessions())
    case "get":
      return try JSON(encoding: summary(try lookup(args), for: origin))
    case "terminals":
      return try JSON(encoding: terminals(try lookup(args), for: origin, launches: args["launch"]?.bool != false))
    case "shell":
      return try shellRequest(args, origin: origin)
    case "open":
      let id = try lookup(args)
      // The app opens a session with its terminals to show it, which is no act on the session.
      if args["terminals"]?.bool != true {
        try requireReachable(id, because: "someone opened it")
      } else if let refusal = removalRefusal(id) {
        throw refusal
      }
      try openSession(id, keepsQueue: args["keepsQueue"]?.bool == true)
      if Self.isUser(args) { userLooksAtPR(id) }
      if args["terminals"]?.bool == true { return try JSON(encoding: terminals(id, for: origin)) }
      return try JSON(encoding: summary(id, for: origin))
    case "send":
      return try sendRequest(args, by: Service.author(args))
    case "brief":
      // Unlike `open`, it starts no claude and records no view.
      let id = try lookup(args)
      if Self.isUser(args) { userLooksAtPR(id) }
      return try JSON(encoding: summary(id, for: origin))
    case "dependency-resolved":
      return try dependencyResolved(args)
    case "pause-reminder":
      return try pauseReminderRequest(args)
    case "pause-keep-waiting":
      return try pauseKeepWaitingRequest(args)
    case "done":
      let id = try lookup(args)
      let done = args["done"]?.bool ?? true
      if done { try refuseOnOperatorChat(id, Self.operatorChatDoneRefusal) }
      // sbd skips a done session's waits, so the operator's waits would stop without a message.
      if done, entries[id]?.session.kind == .operator {
        throw APIError(
          "the operator can't be marked done, because its waits would stop without a message. "
            + "To remove it, run: sb rm \(Manager.operatorName)")
      }
      try update(id) {
        if done { $0.doneWorktree = doneWorktreeRecord(for: $0) }
        $0.done = done
      }
      record(id, done ? "done" : "undone")
      if done { runDoneWorktrees() }
      return try JSON(encoding: summary(id, for: origin))
    case "ack":
      return try acknowledgeRequest(args)
    case "highlight":
      return try highlightRequest(args)
    case ChatActivity.readEvent:
      return try chatReadRequest(args)
    case "note", "remove-note", "resolve-note":
      return try noteRequest(op, args, origin: origin)
    case "link-add", "link-rm":
      return try sessionLinkRequest(op, args, origin: origin)
    case "link-open":
      return try linkOpenRequest(args, origin: origin)
    case "wait-check":
      return try waitCheckRequest(args, origin: origin)
    case "resolved-todos":
      return try resolvedTodos(args)
    case "rm-retry", "rm-keep", "rm-cancel", "removal-notices", "removal-notice-dismiss":
      return try removalRequest(op, args)
    case "manager-ls":
      return try JSON(encoding: managerList())
    case "chat-ls":
      return try JSON(encoding: chatList(args))
    case "manager-mcp":
      return try managerMCP(args)
    case "manager-mcp-request":
      return try openMCPRequest(args)
    case "operator-report":
      return try operatorReport(args)
    case "operator-reports":
      return try operatorReports(args)
    case "operator-clear":
      return try operatorClear(args)
    case "operator-tasks":
      return try operatorTasks(args)
    case "finish-task":
      return try finishTask(args)
    case "manager-pin":
      return try managerPin(args)
    case "manager-hint":
      return try managerHint(args)
    case "profile":
      return try profileRequest(args)
    case "manager-model":
      if args["model"] != nil {
        try requireUser(
          args, "only you can change the Manager's model. Set manager.model in config.json and run sb service install")
      }
      return try modelRequest(args, "manager", example: "sonnet", who: "the Manager", current: { managerModel }) {
        managerModel = $0
      }
    case "operator-model":
      if args["model"] != nil {
        try requireUser(
          args, "only you can change the operator's model. Set operator.model in config.json and run sb service install"
        )
      }
      return try modelRequest(
        args, "operator", example: "haiku", who: "the operator", current: { operatorSettings.model })
    case "auto-mode":
      if args["autoMode"] != nil {
        try requireUser(args, "only you can turn auto mode on or off, from the Switchboard app")
      }
      return try onOffRequest(
        args, "autoMode", \.defaultAutoMode, refusal: "auto mode is on or off", on: "new sessions start in auto mode",
        off: "new sessions start without auto mode")
    case "open-shell":
      return try onOffRequest(
        args, "openShell", \.openShellByDefault, refusal: "open shell is on or off", on: "new sessions open a shell",
        off: "new sessions open without a shell")
    case "restore":
      return try restoreRequest(args)
    case "auto-remove":
      if args["days"] != nil {
        try requireUser(args, "only you can change when Done sessions are removed, from the Switchboard app")
      }
      return try autoRemoveRequest(args)
    case "done-worktree":
      if args["remove"] != nil {
        try requireUser(
          args,
          "only you can change whether sbd removes a Done session's worktree, from the Switchboard app or in config.json"
        )
      }
      return try doneWorktreeRequest(args)
    case "rename":
      let id = try lookup(args)
      guard let name = args["name"]?.string, !name.isEmpty else { throw APIError("rename needs a name") }
      try renameSession(id, to: name)
      return try JSON(encoding: summary(id, for: origin))
    case "parent":
      return try parentRequest(args, origin: origin)
    case "issue":
      let id = try lookup(args)
      let session = entries[id]!.session
      guard session.kind == .work, session.runsClaude else {
        throw APIError("sb issue works only on a work session that has started")
      }
      let clear = args["clear"]?.bool == true
      let text = args["issue"]?.string
      guard clear != (text != nil) else { throw APIError("issue needs an issue or clear, not both") }
      let issue = try text.map(IssueRef.parse)
      try update(id) { $0.issue = issue }
      return try JSON(encoding: summary(id, for: origin))
    case "events":
      let session = try args["session"].map { _ in try lookup(args) }
      var sessions = try args["sessions"]?.array.map { try $0.map { try lookup(["session": $0]) } }
      // A host that names no session reads the events of its own sessions only.
      if case .remote = origin, session == nil, sessions == nil {
        sessions = entries.values.filter { origin.reaches($0.session.siteKey) }.map(\.session.id)
      }
      let limit = args["all"]?.bool == true ? Int.max : args["limit"]?.int ?? Event.defaultLimit
      let kinds = try args["kinds"].map { value in
        guard let kinds = value.strings else { throw APIError("kinds needs a list of event kinds") }
        return kinds
      }
      // Without `since`, the newest events, so `sb events` shows what just happened.
      var events =
        try args["since"]?.int.map {
          try store.events(since: Int64($0), session: session, sessions: sessions, kinds: kinds, limit: limit)
        } ?? store.events(session: session, sessions: sessions, kinds: kinds, limit: limit, newest: true)
      if case .remote(let key) = origin { events = events.map { event($0, shownTo: key) } }
      return try JSON(encoding: args["full"]?.bool == true ? events : events.map(\.slimmed))
    case "screen":
      let id = try lookup(args)
      let pane = Pane(rawValue: args["pane"]?.string ?? "claude") ?? .claude
      return .string(try site(of: id).screen(paneName(id, pane), colors: args["colors"]?.bool == true))
    case "accounts", "account-use", "account-move", "account-add":
      return try accountRequest(op, args)
    case "mcp":
      return try JSON(encoding: mcpStatus())
    case "hosts", "host-disconnect":
      return try hostRequest(op, args)
    case "snapshots":
      return try snapshotRequest(args)
    case "autocontinue":
      return try autoContinueRequest(args)
    case "activity":
      return try activityRequest(args)
    case "activity-report":
      return try activityReport(args)
    case "activity-metrics":
      return try activityMetrics(args)
    case "activity-clear":
      try store.clearActivity()
      inboxTracker = nil
      return try activityRequest([:])
    case "headless-usage":
      return try headlessUsage(args)
    case "activity-record":
      return try activityRecord(args)
    case "live":
      return try liveRequest(args)
    case "live-next":
      let id = try lookup(args)
      try requireReachable(id, because: "someone started it")
      // `openSession` only shows a session that a reclaim holds. Start Now asks for claude, so it gets the refusal.
      if entries[id]?.session.reclaim != nil, claudeState(id) == .stopped { _ = try requireStartable(id) }
      // A session that started after the user asked, such as on a second click, is already where it should be.
      try openSession(id)
      return try liveRequest(.object([:]))
    case "group-show":
      return try JSON(encoding: groupShow(args, origin: origin))
    case "group-ls", "group-rm", "group-move", "group-note", "group-link-rm", "group-account",
      "group-suggest",
      "send-group",
      "send-pending":
      return try groupRequest(op, args, fromApp: false)
    case "plan-ls", "plan-get", "plan-detach", "plan-auto":
      return try planRequest(op, args)
    case "issues", "issues-source-add", "issues-source-rm", "issues-settings", "issues-dismiss":
      return try issuesRequest(op, args)
    case "selfdriving", "selfdriving-settings":
      return try selfDrivingRequest(op, args)
    case "plan-proposals", "plan-reject":
      return try planProposalRequest(op, args)
    case "plan-artifact-reject", "plan-artifact-report":
      return try artifactRequest(op, args)
    default:
      throw APIError("unknown request \(op)")
    }
  }

  /// Finds a session by id, by unique id prefix, or by unique name.
  func lookup(_ args: JSON) throws -> String {
    guard let key = args["session"]?.string, !key.isEmpty else { throw APIError("name a session") }
    // An older sbd let any session take a name that is now reserved. The name finds only the reserved kind's session,
    // so a retried `sb rm` can't reach the other session.
    if let kind = Manager.reservedKind(named: key) {
      guard let id = keptSessionID(kind, quiet: true) else { throw APIError("no session \(key)") }
      return id
    }
    return try resolveRef(key, "session", entries.values.map { ($0.session.id, $0.session.name) })
  }

  /// The session that `args` names, refused when it is the asking session
  /// `caller`. The refusal says that the session can't do `action`. A request
  /// that the user didn't send and that names no `caller` is refused too,
  /// because sbd can't tell that it doesn't come from the session it names.
  func lookupOther(_ args: JSON, refusing action: String) throws -> String {
    let id = try lookup(args)
    if isCaller(id, args) { throw APIError("\(entries[id]!.session.name) can't \(action)") }
    if !Self.isUser(args), args["caller"]?.string == nil {
      throw APIError(
        "sbd can't tell which session sent the request, and a session can't \(action). Do it from the Switchboard "
          + "app, or from a session's Claude on another session")
    }
    return id
  }

  /// True when the request's `caller` names session `id`.
  func isCaller(_ id: String, _ args: JSON) -> Bool {
    guard let caller = args["caller"]?.string else { return false }
    return (try? lookup(["session": .string(caller)])) == id
  }

  // MARK: Hooks

  /// Records a hook event and returns it with what the hook prints, or nil
  /// for an unknown session. A UserPromptSubmit of a Manager or a chat prints
  /// the digest of its children, and the SessionStart of a new Manager
  /// conversation or the operator prints the digest of the whole board. sbd records each
  /// digest as a `digest` event. A work session's UserPromptSubmit prints
  /// the replies that the user posted from its drafts since it last heard.
  /// `stamp` is set for an event that a host's shim made. Such an event is recorded with its id and its own
  /// time. The result is nil, and nothing is recorded, when the id is already recorded. It throws, and
  /// records nothing, when the store can't keep the event. A hook for which `isOfOlderTurn` is true is
  /// recorded as `Event.lateHook`. It leaves the newer turn's state as it is.
  /// `ancestry` holds the `sb hook` process that sent the event and its parents, nearest first. The result is nil,
  /// and nothing is recorded, for an event of another conversation that a claude other than the Claude pane's own
  /// sent, as `isOtherClaude` decides. Such a claude inherited `SB_SESSION_ID`, so its events would move the session to its conversation.
  func hook(_ args: JSON, stamp: HostEventStamp? = nil, ancestry: ProcessTable? = nil) throws -> (
    event: Event, answer: JSON
  )? {
    guard let id = args["session"]?.string, let session = entries[id]?.session, var payload = args["payload"] else {
      return nil
    }
    var kind = payload["hook_event_name"]?.string ?? "unknown"
    guard HostHook.agentKinds.contains(kind) else {
      throw APIError("a hook needs the name of an agent's hook in hook_event_name, and \(kind) is not one")
    }
    if let ancestry, let peer = ancestry.all.first?.pid, let conversation = payload["session_id"]?.string,
      conversation != session.claudeSessionId,
      Service.isOtherClaude(
        peer: peer, in: ancestry, program: program(for: session),
        shellPane: livePanePids(id, panes: [.shell]).first)
    {
      if kind == "SessionStart" {
        logLine(
          "ignores the SessionStart of \(conversation) in \(id): a claude other than the Claude pane's own sent it")
      }
      return nil
    }
    adapter(for: session).prepareHook(kind, &payload, of: id, in: self)
    if let stamp {
      if try store.hasHostEvent(stamp.id) { return nil }
      if try isOfOlderTurn(id, kind, payload, stamp: stamp) { kind = Event.lateHook }
    }
    let before = entries[id]!.facts
    // A job starts inside a turn, and the tick skips a running turn. The count
    // is recorded before the Stop, so the session never shows Needs you
    // between the Stop and the next tick.
    if kind == "Stop" {
      if session.host != nil {
        recordHostJobs(id, payload)
      } else if case .running(let pid) = claudeState(id) {
        recordJobs(id, backgroundJobs(pid, in: (try? site(for: session).processes()) ?? ProcessTable()))
      }
    }
    let event: Event
    if let stamp {
      storeUnstoredReplies(id)
      var data = kind == Event.lateHook ? ["hook": payload] : payload.object ?? [:]
      if let raisedFrom = stamp.raisedFrom { data[Event.raisedFromKey] = .number(Double(raisedFrom)) }
      if kind == "UserPromptSubmit" || HostHook.waits(payload) { data[Event.hostEventKey] = .string(stamp.id.text) }
      let stored = try store.append(
        Event(session: id, t: stamp.t, kind: kind, data: .object(data)), hostEvent: stamp.id, host: stamp.site.folder)
      guard let stored else { return nil }
      dropUnstoredReplies(id)
      lowerSpoolFloors(stamp.id, site: stamp.site)
      if kind == "SessionStart" { noteStartOnHost(id) }
      event = fold(stored)
    } else {
      event = record(id, kind, payload)
    }
    entries[id]?.lastHook = nowMs()
    if let facts = entries[id]?.facts, Self.showsEveryCall(event, facts) { entries[id]?.callsConfirmed = true }
    var answer: JSON = [:]
    switch kind {
    case "SessionStart":
      // The answer to the launch can get lost while claude runs. Without this record, the next launch passes
      // `--session-id`, which claude refuses for a conversation that exists.
      noteStarted(id, at: event.ranAt)
      // `/clear` and `/resume` in the pane start another conversation, which
      // the next resume has to open.
      let current = payload["session_id"]?.string ?? session.claudeSessionId
      if current == session.claudeSessionId {
        recordResumeReady(id, before, at: event.t)
      } else {
        logFailure("can't save the new conversation of \(id)") {
          try update(id, keepUnsaved: true) {
            $0.claudeSessionId = current
            $0.codeMode = nil
          }
        }
      }
      checkFolderRule(session, payload)
      // claude reads a launch's prompt after SessionStart, and a slow start
      // can outlast the in-flight window. The window starts again here.
      entries[id]?.inFlight?.since = event.t
      // This claude takes the queued resume message, so the tick launches no other claude for the resume.
      entries[id]?.resumeLaunch = nil
      // claude can still exit before it gets a waiting message, so that message's delay stays until its paste.
      // A message that left `pending` for a paste comes back when the paste does not start.
      if let e = entries[id], e.pending.isEmpty, e.pastesOpen == 0 { entries[id]?.relaunchFailure = nil }
      refreshSoon()
      // A message that arrived while claude was starting waits until claude has drawn its prompt.
      deliverPending(id, after: config.pasteSettleSeconds)
      if stamp == nil, let account = managerSkillAccount(id) { refreshManagerSkills(account: account) }
      if let text = startDigest(id, source: payload["source"]?.string) {
        record(id, "digest", ["text": .string(text)])
        answer = ParentDigest.hookOutput(text, event: kind)
      }
    case "UserPromptSubmit":
      entries[id]?.inFlight = nil
      if !event.fromSubagent {
        entries[id]?.promptUnstored = event.id == 0
        // A paste that began before the launch can reach this claude, and `notePasted` can't tell. A host can send the
        // prompt of an earlier claude late.
        if let facts = entries[id]?.facts, facts.startedSinceLaunch, event.ranAt >= facts.lastLaunch ?? 0 {
          endFailedStarts(id)
        }
      }
      if let block = managerSkillPromptGate(id, payload, stamp: stamp) {
        answer = block
        break
      }
      // The facts count only the user's prompts. A message that sbd sent on its own, such as a wait's outcome, names
      // no conversation.
      if let after = entries[id]?.facts, after.prompts > before.prompts {
        logFailure("can't name the conversation \(id)") {
          try nameConversation(id, prompt: payload["prompt"]?.string)
        }
      }
      // A host's hook answer never reaches claude, so a host session keeps its digest, its replies, and its group's
      // changes unheard.
      let digestText = stamp == nil ? digest(id, now: event.t) : nil
      if let digestText { record(id, "digest", ["text": .string(digestText)]) }
      let notices = stamp == nil ? [repliesNotice(id), groupContextNotice(id)] : []
      let context = ([digestText] + notices).compactMap { $0 }
      if !context.isEmpty { answer = ParentDigest.hookOutput(context.joined(separator: "\n\n"), event: kind) }
    case "PreToolUse":
      answer = pauseToolGate(id, event) ?? managerSkillToolGate(id, payload, stamp: stamp) ?? answer
    case "Stop", "StopFailure", "Interrupt":
      deliverPending(id, after: 0.5)
      if session.kind.tracksContextSize { recordContext(id) }
      if kind == "Stop", !event.fromSubagent, session.kind == .operatorChat {
        endTaskAfterTurn(id, promptID: event.data["prompt_id"]?.string)
      }
    case "Notification" where payload["notification_type"]?.string == "idle_prompt":
      deliverPending(id, after: 0.5)
    default:
      break
    }
    if entries[id]?.session.pause != nil, case .running = claudeState(id) { enforcePause(id, now: nowMs()) }
    trackTokens(after: event)
    return (event, answer)
  }

  /// Whether the hook shows that sbd's facts hold each call that this claude has open. A main SessionStart from
  /// `startup` starts a claude with no call. A `compact`, `clear`, `fork`, or `resume` SessionStart can come from a
  /// claude that keeps running, with its background subagents. The launch already confirms a resume that sbd
  /// launches. The main session's Stop ends its turn's calls. A subagent can outlive the main turn with calls whose
  /// PreToolUse sbd lost, so the Stop confirms only when its background tasks list no running task that makes tool
  /// calls and the facts hold no subagent. The idle prompt carries no background tasks, so it confirms nothing.
  static func showsEveryCall(_ event: Event, _ facts: SessionFacts) -> Bool {
    guard !event.fromSubagent else { return false }
    switch event.kind {
    case "SessionStart":
      return event.data["source"]?.string == "startup"
    case "Stop":
      return event.listsRunningCaller == false && facts.subagents.isEmpty
    default:
      return false
    }
  }

  /// Appends an event to the log and folds it into the session's facts. It
  /// folds in an event that the store failed to keep too.
  @discardableResult
  func record(_ id: String, _ kind: String, _ data: JSON = [:]) -> Event {
    do {
      return try recordStored(id, kind, data)
    } catch {
      logLine("can't store \(kind) for \(id): \(error)")
      // The log now lacks an event that the facts hold, so its replay can't show that a removed card is still open.
      spooledCards = spooledCards.filter { $0.key.session != id || $0.value.state != .removedByRestart }
      var lost = Event(session: id, t: nowMs(), kind: kind, data: renamingReplies(id, kind, in: data))
      // The facts tell two rejected replies apart by their ids. The store gives no negative id.
      if let e = entries[id], SessionFacts.replyKinds.contains(kind) { lost.id = -Int64(e.events + 1) }
      return fold(lost)
    }
  }

  /// Stores the events of the session's replies that the store rejected before, oldest first, and gives the facts of
  /// each reply its event's id. An item then gets a ref that a restart gives again. An event that the store still
  /// rejects waits. Once the store takes a later one, sbd drops it, because a replay reads the events in the order of
  /// their ids.
  func storeUnstoredReplies(_ id: String) {
    for lost in entries[id]?.unstoredReplies ?? [] {
      // The log already names the write that failed.
      guard let stored = try? store.append(lost) else { continue }
      entries[id]?.unstoredReplies.removeAll { $0.id >= lost.id }
      entries[id]?.facts.renameReply(lost.id, to: stored.id)
      entries[id]?.renamedReplies[lost.id] = stored.id
    }
  }

  /// `data` with the current ref of each reply that it names by the ref from before the store took the reply.
  /// A hook's payload stays as the agent sent it.
  private func renamingReplies(_ id: String, _ kind: String, in data: JSON) -> JSON {
    HostHook.agentKinds.contains(kind)
      ? data : Triage.renamingReplies(entries[id]?.renamedReplies ?? [:], in: data)
  }

  /// Appends an event to the log and folds it into the session's facts. It throws, and doesn't fold the event, when
  /// the store can't keep it. It first stores the replies that the store rejected before, which can change the ref of
  /// the session's item. A caller that compares a ref calls `storeUnstoredReplies` before it reads the item.
  @discardableResult
  func recordStored(_ id: String, _ kind: String, _ data: JSON = [:]) throws -> Event {
    storeUnstoredReplies(id)
    let stored = try store.append(Event(session: id, t: nowMs(), kind: kind, data: renamingReplies(id, kind, in: data)))
    dropUnstoredReplies(id)
    return fold(stored)
  }

  /// Gives up on the replies that the store rejected again just before it took a later event. A replay reads the events
  /// in the order of their ids, so a reply stored after that event would end the wrong turn.
  private func dropUnstoredReplies(_ id: String) { entries[id]?.unstoredReplies = [] }

  @discardableResult
  private func fold(_ event: Event) -> Event {
    let id = event.session
    if var e = entries[id] {
      let calls = e.facts.openCalls.count
      // The first end of a claude counts. A host's SessionEnd can arrive after a stop and a relaunch, and a bound from
      // then would hide the keys that the pane dropped since the stop. The app remembers keys only while the session
      // is live. The user typed nothing for a claude that they ended on purpose, and the `/exit` itself must not show
      // on a card.
      if event.endsClaude, e.facts.claudeRuns, !event.leavesOnPurpose, !leftOnPurpose(event) {
        if let bound = Self.keysLostSince(event, e) {
          e.keysLostSince = bound
          // A host's SessionStart that waited for its turn can make a dead claude live again. No read then moves the
          // bound of its second end, so the app needs the id to see that end.
          e.keysLostEnd = UUID()
        }
      }
      let wasActive = e.facts.turnRunning || e.facts.hasBlockingPrompt
      // A host's event carries the host's clock.
      e.unconfirmedPastes.apply(event, with: &e.facts, now: nowMs())
      if e.facts.openCalls.count < calls { e.lastCallEnd = nowMs() }
      // The bypass lets through the Skill calls of a run-here message until its turn ends.
      if e.skillBypass == .turn, event.endsTurn { e.skillBypass = nil }
      // sbd can miss the start of a turn. A hook of the main claude or the end of a card then shows that claude ran.
      // A subagent's hooks could keep the time ahead of every read, and a SessionStart starts no job.
      let claudeActed =
        HostHook.agentKinds.contains(event.kind) && !event.fromSubagent && event.kind != "SessionStart"
      if e.session.host != nil, !e.facts.turnRunning, wasActive || event.endsTurn || claudeActed {
        // The end of claude ends its jobs. No read may follow it, because sbd can close the link of a host where no
        // claude runs. The Mac's clock can go back, so the time is never before the start of the read that sbd holds.
        e.jobsUnreadSince = mayRunClaude(e) ? max(nowMs(), snapshotReadAt(id) ?? 0) : nil
      }
      let verdict = track(e.session, &e.facts, now: event.t)
      e.events += 1
      if event.id != 0, e.facts.lastReplyEvent == event.id {
        if e.facts.lastReplyHasText {
          e.replies += 1
          e.lastReplyAt = event.ranAt
        }
        // `afterTrack` can record an event, which must come after this reply in the log.
        if event.id < 0 { e.unstoredReplies.append(event) }
      }
      entries[id] = e
      // A reply can decide the state after its turn ended, as when a
      // background job outlasts the turn or a PR rule stops applying.
      afterTrack(id, verdict)
      dropStaleFailedRemoval(id, event: event)
      followDoneWorktree(id, event)
      readWorktreeHead(after: event)
      if let reason = selfRemovalDropReason(id, event) { dropSelfRemoval(id, because: reason) }
      // `recordReport` syncs after it routes the report, so the ask never shows on a fallback owner first.
      if e.session.kind == .operator, event.kind != OperatorReport.event { syncOperatorItems() }
    }
    releaseCards(id)
    return event
  }

  /// Whether `event` is the `exited` of a claude on a host whose `/exit` or `/logout` SessionEnd waits for its turn in
  /// `hostEvents`. sbd read the dead pane before it applied the hook.
  private func leftOnPurpose(_ event: Event) -> Bool {
    guard event.kind == "exited", let waiting = hostEvents[event.session]?.payloads.values else { return false }
    return waiting.contains {
      Event(session: event.session, t: 0, kind: HostHook.kind($0) ?? "", data: $0).leavesOnPurpose
    }
  }

  /// The `keysLostSince` of the claude that `event` ends, or nil when sbd knows no time at which that claude ran. No
  /// event's own time says when claude stopped reading keys: a hook can arrive late or carry a host's clock, and sbd
  /// records `exited` when it notices the exit. So the last read that showed claude running stands in. That read can
  /// show a claude that already runs its shutdown, which takes up to `shutdownMs`. A stop needs no such margin. sbd
  /// holds the state queue from its signal to the `stopped`, so it takes no read that began after the signal.
  private static func keysLostSince(_ event: Event, _ e: Entry) -> Int64? {
    let launch = e.facts.lastLaunch
    if event.kind == "stopped" {
      return [e.seenRunning, launch].compactMap(\.self).max().map { min($0, event.t) } ?? event.t
    }
    return [e.seenRunning.map { $0 - shutdownMs }, launch].compactMap(\.self).max()
  }

  /// Runs after each verdict sbd computes for a session: after an event, on
  /// each tick, and once at startup. A plan's brief and a draft's target serve the Inbox item, so a paused session that woke
  /// gets them from its unpaused verdict.
  func afterTrack(_ id: String, _ verdict: Verdict) {
    recordDoneSince(id, verdict)
    // The spool's later lines can replace this state, so sbd starts no model call or lookup for it. The next tick
    // after the recording calls this again. No line of a spool changes the user's Done mark.
    guard !recordsSpool(of: id) else {
      if entries[id]?.session.done == true { clearHighlightOnDone(id, verdict) }
      return
    }
    summarizeTurn(id, verdict)
    briefEndedTurn(id)
    let item = entries[id].flatMap { wokenVerdict($0.session, $0.facts, verdict, now: nowMs()) } ?? verdict
    summarizePlan(id, item)
    resolveDraftTargets(id, item)
    clearHighlightOnDone(id, verdict)
  }

  // MARK: Sessions

  /// The main checkout of the repo at `path` and the folder that a worktree of
  /// it on `branch` gets.
  func worktreeLocation(
    _ path: String, _ branch: String, at site: any SessionSite
  ) throws -> (main: String, dir: String) {
    // The first worktree names the main checkout, whose folder name names the repo.
    let main = try worktreeEntries(path, at: site).first?.path ?? path
    return (main, "\(try site.worktreeRoot())/\((main as NSString).lastPathComponent)/\(branch)")
  }

  /// Whether `branch` exists in the repo at `path`, or the folder for a worktree on it does. It throws when git
  /// can't say whether the branch exists or where the worktree goes.
  func branchOrFolderTaken(_ path: String, _ branch: String, at site: any SessionSite) throws -> Bool {
    try freeWorktreeFolder(path, branch, at: site) == nil
  }

  /// The folder that a worktree on `branch` gets, or nil when the branch or that folder exists.
  func freeWorktreeFolder(_ path: String, _ branch: String, at site: any SessionSite) throws -> String? {
    guard try !branchExists(path, branch, at: site) else { return nil }
    let folder = try worktreeLocation(path, branch, at: site).dir
    return site.machine.exists(folder) ? nil : folder
  }

  /// The folder a new session runs in, its branch, and its repo. With a branch, the
  /// folder is a worktree of the repo at <worktreeRoot>/<repo>/<branch>,
  /// which this creates unless it exists. An existing one must have the
  /// branch checked out. A branch that isn't in the repo starts at `args.base`. Without a base, it starts at the
  /// remote's branch of that name, and at HEAD only when `remoteHolding` finds none. The repo is the main checkout, or
  /// the passed path when that is the main checkout. It is nil without a branch.
  /// The folders and the repo are at `site`. `refusal` gets the folder and whether it was there before this call, and
  /// says why no session may start there. A refusal removes the worktree and the branch that this call made.
  /// With `mustBeNew`, this refuses a start with no branch, a branch that the repo has, and a worktree folder that
  /// exists. A branch that only a remote has isn't refused.
  func prepareFolder(
    _ args: NewSession, at site: any SessionSite, mustBeNew: Bool,
    refusal: (String, Bool) -> String? = { _, _ in nil }
  ) throws -> (cwd: String, branch: String?, repo: String?) {
    // `standardizingPath` reads this Mac's folders. A path on a host stays as `newSession` resolved it there.
    let path = site.hostName == nil ? (args.path as NSString).standardizingPath : args.path
    guard site.machine.isFolder(path) else { throw APIError("no folder \(path)") }
    guard let branch = args.branch, !branch.isEmpty else {
      guard !mustBeNew else { throw APIError("name the new branch: this start can't use the folder \(path) itself") }
      if let reason = refusal(path, true) { throw APIError(reason) }
      let current = try? gitOutput(path, ["branch", "--show-current"], at: site)
      return (path, current?.isEmpty == false ? current : nil, nil)
    }
    let common = try commonGitFolder(path, at: site)
    let (main, dir) = try worktreeLocation(path, branch, at: site)
    // The path can be a linked worktree, which goes away. The main checkout stays.
    let repo = try site.samePath(main, path) ? path : main
    let taken = APIError("branch \(branch) or its worktree exists in \(path)")
    if site.machine.exists(dir) {
      guard !mustBeNew else { throw taken }
      let other = try? commonGitFolder(dir, at: site)
      guard other == common else { throw APIError("\(dir) exists and is not a worktree of \(main)") }
      let current = (try? gitOutput(dir, ["branch", "--show-current"], at: site)) ?? ""
      guard current == branch else {
        throw APIError("\(dir) has \(current.isEmpty ? "no branch" : current) checked out, not \(branch)")
      }
      if let reason = refusal(dir, true) { throw APIError(reason) }
      return (dir, branch, repo)
    }
    // A folder that sbd set aside is missing here, and a new one would take its place.
    if let reason = refusal(dir, false) { throw APIError(reason) }
    let exists = try branchExists(path, branch, at: site)
    if exists, mustBeNew { throw taken }
    let tip = exists ? nil : try makeBranch(branch, base: args.base, in: path, at: site)
    do {
      try site.machine.createFolder((dir as NSString).deletingLastPathComponent)
      _ = try gitOutput(path, ["worktree", "add", dir, branch], at: site, limit: .unlimited)
    } catch {
      if !exists { deleteNewBranch(branch, in: path, at: site, madeAt: tip) }
      throw error
    }
    if let reason = refusal(dir, false) {
      _ = try? gitOutput(path, ["worktree", "remove", "--force", dir], at: site, limit: .unlimited)
      if !exists { deleteNewBranch(branch, in: path, at: site, madeAt: tip) }
      throw APIError(reason)
    }
    return (dir, branch, repo)
  }

  struct WorktreeEntry {
    var path: String
    var head: String?
    var branch: String?
    /// Set by `git worktree lock`, which tools such as Supacode use. `worktree remove` refuses it.
    var locked: Bool
    /// The lock is Supacode's, which `removeWorktree` asks Supacode to delete.
    var lockedBySupacode = false
  }

  func worktreeEntries(_ repo: String, at site: any SessionSite) throws -> [WorktreeEntry] {
    var entries: [WorktreeEntry] = []
    for line in try gitOutput(repo, ["worktree", "list", "--porcelain", "-z"], at: site).split(
      separator: "\0", omittingEmptySubsequences: true)
    {
      if line.hasPrefix("worktree ") {
        entries.append(
          WorktreeEntry(path: String(line.dropFirst("worktree ".count)), head: nil, branch: nil, locked: false))
      } else if line.hasPrefix("HEAD ") {
        entries[entries.count - 1].head = String(line.dropFirst("HEAD ".count))
      } else if line.hasPrefix("branch refs/heads/") {
        entries[entries.count - 1].branch = String(line.dropFirst("branch refs/heads/".count))
      } else if line == "locked" || line.hasPrefix("locked ") {
        entries[entries.count - 1].locked = true
        entries[entries.count - 1].lockedBySupacode = Self.isSupacodeLock(line.dropFirst("locked".count))
      }
    }
    return entries
  }

  /// The real path of the main checkout that holds the session's folder.
  /// The repo that `new` made the worktree from is that checkout. For any
  /// other folder, this returns nil until a lookup off the queue has read it.
  func checkout(_ s: Session) -> String? {
    let site = self.site(for: s)
    // Resolving a path on a host is a round trip, and this runs on the state queue for every summary.
    if let repo = s.repo { return site.hostName == nil ? (try? site.realPath(repo)) ?? repo : repo }
    // A follow-up that hasn't started has no folder. `git -C ""` would read sbd's own folder.
    guard !s.cwd.isEmpty else { return nil }
    let folder = SitePath(s.cwd, at: site)
    if let known = checkouts[folder],
      known.path != nil || !GitHub.elapsed(since: known.readMs, Self.checkoutRetryMs, now: nowMs())
    {
      return known.path
    }
    if checkoutLookups.insert(folder).inserted {
      work.async(on: .global()) { [self] in
        let main: String?
        let failed: Bool
        do {
          // The first worktree that git lists is the main checkout.
          main = try worktreeEntries(folder.path, at: site).first.flatMap { try? site.realPath($0.path) }
          failed = main == nil
        } catch {
          // git exits 128 for a folder outside any repo, a folder that is gone, a broken gitdir, and a repo of another
          // owner. Only a folder outside any repo is a read. Only git's message for that folder has this prefix.
          main = nil
          failed = !"\(error)".contains("not a git repository (or any")
        }
        work.async(on: queue) { [self] in
          checkouts[folder] = (main, nowMs(), failed)
          checkoutLookups.remove(folder)
        }
      }
    }
    return nil
  }

  /// The worktree of the repo that git lists at `path`.
  func worktreeEntry(_ repo: String, holding path: String, at site: any SessionSite) throws -> WorktreeEntry? {
    try worktreeEntries(repo, at: site).first { try site.samePath($0.path, path) }
  }

  /// The GitHub owner/name that the origin remote of `checkout` names. This
  /// returns nil until a lookup off the queue has read it, and nil when
  /// origin is not on GitHub.
  func repository(_ checkout: String, of s: Session) -> String? {
    cachedOrigin(checkout, of: s)?.github
  }

  /// The GitLab project path that the origin remote of `checkout` names.
  func gitlabProject(_ checkout: String, of s: Session) -> String? {
    cachedOrigin(checkout, of: s)?.gitlab
  }

  /// Starts a lookup of the origin remote when the last one is missing or old, and returns what it stored.
  private func cachedOrigin(_ checkout: String, of s: Session) -> CheckoutOrigin? {
    let site = self.site(for: s)
    let key = SitePath(checkout, at: site)
    if let known = repositories[key],
      known.github != nil || known.gitlab != nil
        || !GitHub.elapsed(since: known.readMs, Self.checkoutRetryMs, now: nowMs())
    {
      return known
    }
    if repositoryLookups.insert(key).inserted {
      DispatchQueue.global().async { [self] in
        let result = try? runGit(checkout, ["remote", "get-url", "origin"], at: site)
        let url = result?.status == 0 ? result?.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let hosts = config.gitlab.hostSet
        let github = url.flatMap { GitHub.repo(remoteURL: $0) }
        let gitlab = url.flatMap { GitLab.project(remoteURL: $0, extraHosts: hosts) }
        // git exits 2 when the checkout has no origin remote, and 128 when it can't read the checkout.
        let failed = result.map { $0.status != 0 && $0.status != 2 } ?? true
        queue.async { [self] in
          repositories[key] = CheckoutOrigin(github: github, gitlab: gitlab, readMs: nowMs(), failed: failed)
          repositoryLookups.remove(key)
        }
      }
    }
    return nil
  }

  /// The owner/name of the session's checkout, or nil until sbd has read both.
  func repository(of s: Session) -> String? {
    checkout(s).flatMap { repository($0, of: s) }
  }

  /// Whether sbd has read the session's checkout and, when it has one, the
  /// checkout's origin remote. A lookup that failed counts as a read.
  func repositoryRead(_ s: Session, checkout: String?) -> Bool {
    let site = self.site(for: s)
    if let checkout { return repositories[SitePath(checkout, at: site)] != nil }
    return checkouts[SitePath(s.cwd, at: site)] != nil
  }

  /// Whether a lookup read the session's checkout and, when it has one, the checkout's origin remote, and neither
  /// lookup failed.
  func repositoryKnown(_ s: Session, checkout: String?) -> Bool {
    let site = self.site(for: s)
    if let checkout { return repositories[SitePath(checkout, at: site)]?.failed == false }
    return checkouts[SitePath(s.cwd, at: site)]?.failed == false
  }

  func lockedError(_ path: String) -> APIError {
    APIError("\(path) is a locked worktree, so git won't remove it. Unlock it with `git worktree unlock` first.")
  }

  /// Whether git answers that the branch exists. Any status but git's yes or no throws, so a check that got no
  /// answer never reads as either.
  func branchExists(_ repo: String, _ branch: String, at site: any SessionSite, limit: GitLimit = .read) throws -> Bool
  {
    let r = try runGit(repo, ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], at: site, limit: limit)
    switch r.status {
    case 0: return true
    case 1: return false
    default: throw APIError("git can't tell whether \(branch) exists: \(r.problem)")
    }
  }

  /// Whether `commit` is in origin/main of the repo that `dir` belongs to. It throws when git didn't answer.
  func isInMain(_ dir: String, _ commit: String, at site: any SessionSite) throws -> Bool {
    do {
      return try runGit(dir, ["merge-base", "--is-ancestor", commit, "refs/remotes/origin/main"], at: site).status == 0
    } catch let unanswered as GitUnanswered {
      throw unanswered
    } catch {
      return false
    }
  }

  /// Starts the session that a `new` request asks for, on the host that `SessionHost.choose` picks. A request
  /// from this Mac with no host and a parent on a host fails, because `sb new` resolved its folder on this Mac.
  /// `mustBeNew` is as in `startSession`. `configure` changes the session before its record is first saved, as `create`
  /// says.
  func newSession(
    _ args: NewSession, origin: RequestOrigin = .mac, promptBy: PromptAuthor = .you, mustBeNew: Bool = false,
    configure: (inout Session) -> Void = { _ in }
  ) throws -> SessionSummary {
    let parent = try queue.sync { try parentOfNew(args.parent, origin: origin) }
    if origin == .mac, args.host == nil, let parentHost = parent.host {
      throw APIError(
        "name --host \(parentHost) or --host local: a folder typed on this Mac is not a folder on \(parentHost)")
    }
    var args = args
    args.parent = parent.id
    args.host = try SessionHost.choose(named: args.host, parent: parent.host, origin: origin)
    return try startSession(args, origin: origin, promptBy: promptBy, mustBeNew: mustBeNew, configure: configure)
  }

  /// Makes the session's folder and worktree off the state queue, then creates the session and launches claude.
  /// `args.host` is a host of config.json, or nil for this Mac. `args.parent` is an id from `parentOfNew`. `origin` is
  /// the machine that asked, which `create` checks the parent against. With `mustBeNew`, or with an item,
  /// `prepareFolder` refuses a branch or a worktree folder that is there, and a start on a per-session box is refused.
  func startSession(
    _ args: NewSession, origin: RequestOrigin, promptBy: PromptAuthor = .you, mustBeNew: Bool = false,
    configure: (inout Session) -> Void = { _ in }
  ) throws -> SessionSummary {
    // Before either path sets an auto branch, which would read as a branch that the caller chose.
    let named = args.name != nil || !(args.branch ?? "").isEmpty
    // Another session can have made the branch since `items-start` checked it, and the two would share a worktree.
    let mustBeNew = mustBeNew || args.item != nil
    if let host = args.host {
      return try startSession(
        args, onHost: host, origin: origin, promptBy: promptBy, mustBeNew: mustBeNew, named: named,
        configure: configure)
    }
    var args = args
    try nameBranch(of: &args, repo: (args.path as NSString).standardizingPath, at: mac)
    // An unknown group, an unknown account, an account that differs from the group's, the operator's name, or a
    // Codex account or a Codex config outside the project that refuses the repo fails here, before prepareFolder makes
    // a worktree.
    try refuseReservedName(args.name ?? args.branch)
    let path = (args.path as NSString).standardizingPath
    let codexFolder = try queue.sync { try codexFolderForNew(args) }
    let codexProject = codexFolder.map { _ in (try? mainCheckout(of: path)) ?? realFolder(path) }
    if let codexFolder, let codexProject,
      let refusal = codexConfigRefusal(folder: codexFolder, project: codexProject, cwd: nil)
    {
      throw APIError(refusal)
    }
    let folder = try prepareFolder(args, at: mac, mustBeNew: mustBeNew) { cwd, existing in
      if let refusal = self.queue.sync(execute: { self.startRefusal(folder: cwd, existing: existing) }) {
        return refusal.description
      }
      guard let codexFolder, let codexProject else { return nil }
      return self.codexConfigRefusal(folder: codexFolder, project: codexProject, cwd: cwd)
    }
    let main = try? mainCheckout(of: folder.cwd)
    awaitMCPServers()
    return try queue.sync {
      // The launch reads the cached checkout, so git doesn't run on the state queue.
      if let main { memoryCheckouts[folder.cwd] = main }
      let summary = try create(args, folder, origin: origin, promptBy: promptBy, configure: configure)
      queueSessionName(summary.id, prompt: args.prompt, worktree: args.worktree == true, named: named)
      // The session's creation time keeps the repo in its place in the list after the session is removed.
      if let main { try? store.remember(repo: main, used: summary.created ?? nowMs()) }
      return summary
    }
  }

  /// The Codex account folder that the new session on this Mac runs under, or nil when it runs under a Claude account.
  /// It throws when sbd refuses the group, the account, or a Codex start of the session. It runs on the state queue.
  func codexFolderForNew(_ args: NewSession) throws -> String? {
    var probe = try probeSession(parent: args.parent, group: args.group)
    guard case .codex(let account) = try accountForNew(named: args.account, parent: probe.parent, for: probe) else {
      return nil
    }
    probe.name = args.name ?? args.branch ?? ((args.path as NSString).standardizingPath as NSString).lastPathComponent
    probe.planMode = args.planMode
    probe.manualMode = args.manualMode
    if let refusal = codexAccountRefusal(probe, folder: account.folder) { throw APIError(refusal) }
    return account.folder
  }

  /// Starts a session on a remote host. The folder is absolute or starts with `~`, and the host resolves it.
  /// It waits for the host, makes the folder and worktree there off the state queue, and reads the host's
  /// panes and processes before it creates the session.
  private func startSession(
    _ args: NewSession, onHost host: String, origin: RequestOrigin, promptBy: PromptAuthor, mustBeNew: Bool,
    named: Bool, configure: (inout Session) -> Void
  ) throws -> SessionSummary {
    let key = SiteKey.host(host)
    var args = args
    var folder: (cwd: String, branch: String?, repo: String?)
    var read: Snapshot?
    var box: BoxRecord?
    var repositories: [String] = []
    var use: SiteKey?
    defer { endSiteUse(use) }
    // A SessionSummary takes kilobytes of a debug build's stack, so both paths share the one create below.
    if try isPerSession(host) {
      // The box's checkout doesn't exist yet, so nothing here can check its branches.
      guard !mustBeNew else {
        throw APIError("sbd can't check that the branch is new on \(host) before its box exists")
      }
      box = try newBoxRecord(args, onHost: host)
      folder = (cwd: args.path, branch: args.branch, repo: nil)
    } else {
      let site = try remoteSite(key)
      if args.account?.isEmpty == false { throw Self.noAccount(on: host) }
      try queue.sync {
        // `create` checks the parent again, but a refusal there leaves the new worktree on the host.
        try requireParentOnHost(args.parent, origin: origin)
        try refuseGroup(of: probeSession(parent: args.parent, group: args.group), onHost: host)
      }
      use = beginSiteUse(site)
      try awaitSiteToStart(site)
      args.path = try site.expand(args.path)
      guard args.path.hasPrefix("/") else {
        throw APIError("a folder on \(host) is an absolute path or starts with ~, and \(args.path) is neither")
      }
      repositories = try self.repositories(at: args.path, on: site)
      do {
        try nameBranch(of: &args, repo: args.path, at: site)
        try refuseReservedName(args.name ?? args.branch)
        folder = try prepareFolder(args, at: site, mustBeNew: mustBeNew)
      } catch {
        // A check that got no answer reads as a missing folder or a git failure. The host's own reason replaces that.
        try site.requireReady()
        throw error
      }
      read = try readSnapshot(onSite: key)
    }
    return try queue.sync {
      if let box {
        try refuseTakenBox(box.workspace)
      } else if let read {
        install(read, onSite: key)
      }
      let path = args.path
      let summary = try create(args, folder, origin: origin, box: box, promptBy: promptBy) {
        if !repositories.isEmpty { $0.startRepositories = Box(StartRepositories(folder: path, names: repositories)) }
        configure(&$0)
      }
      queueSessionName(summary.id, prompt: args.prompt, worktree: args.worktree == true, named: named)
      return summary
    }
  }

  /// A session with only the parent and the group of a new session, for the checks that run before its folder
  /// exists. `parent` is an exact id. It runs on the state queue.
  func probeSession(parent: String?, group: String?) throws -> Session {
    var probe = Session(id: "", name: "", cwd: "", branch: nil, claudeSessionId: "", model: nil, created: 0)
    probe.parent = parent.flatMap { entries[$0]?.session.id }
    probe.group = try groupOfNew(group, parent: probe.parent)
    return probe
  }

  static func noAccount(on host: String) -> APIError {
    APIError("a session on \(host) takes no account: \(hostLogin(host))")
  }

  /// Refuses a new session on the host when its group runs its sessions under an account that a session on the host
  /// can't run under, such as a Codex account. It runs on the state queue.
  func refuseGroup(of session: Session, onHost host: String) throws {
    guard let group = session.group.flatMap({ groups[$0] }), joinRefusal(session, group) != nil else { return }
    throw APIError(
      "the project \(group.name) runs its sessions under \(Account.name(ofFolder: group.account!)), and a session on \(host) runs under the Claude login of \(host). Name another project"
    )
  }

  /// The id and the host of the session that a request names as the parent of a new one. `host` is nil for a session
  /// on this Mac. Both are nil when `parent` names no single session, or this throws then when it is `required`. The
  /// steps after this one take the id and find the parent by it alone. A second lookup of the name, or a lookup of the
  /// id, could find another session after a rename or a removal. It runs on the state queue.
  func parentOfNew(_ parent: String?, origin: RequestOrigin, required: Bool = false) throws -> (
    id: String?, host: String?
  ) {
    try requireParentOnHost(parent, origin: origin)
    guard let parent else { return (nil, nil) }
    let found = Result { try lookup(["session": .string(parent)]) }
    guard let id = required ? try found.get() : try? found.get() else { return (nil, nil) }
    return (id, entries[id]?.session.host)
  }

  /// Gives a worktree that names no branch a free one at the site. Without a base, a branch that the remote has isn't
  /// free either, and the branch then starts at HEAD, so `prepareFolder` doesn't ask the remote again.
  /// `repo` is the repo's path at the site.
  /// It throws when git can't say whether a branch exists.
  private func nameBranch(of args: inout NewSession, repo: String, at site: any SessionSite) throws {
    guard args.worktree == true, (args.branch ?? "").isEmpty else { return }
    guard site.machine.isFolder(repo) else { throw APIError("no folder \(repo)") }
    args.branch = try NewSession.freeAutoBranch(prefix: config.branchPrefix, name: args.name) {
      if try branchOrFolderTaken(repo, $0, at: site) { return true }
      return try args.base == nil && remoteHolding($0, of: repo, at: site) != nil
    }
    args.base = args.base ?? "HEAD"
  }

  /// A session id that no live session has and no removed session had, so an old mention of a removed
  /// session never names a new one. It runs on the state queue.
  func newSessionID() -> String {
    var generator = SystemRandomNumberGenerator()
    return newSessionID(using: &generator)
  }

  func newSessionID(using generator: inout some RandomNumberGenerator) -> String {
    shortId(SessionID.prefix, taken: Set(entries.keys).union(removedNames.keys), using: &generator)
  }

  /// For a new session that a host asked for: throws unless the parent that it names is still on that host, for the
  /// reasons that `requireOnHost` gives. `parent` is an exact id, as `HostScope.authorize` returns it. It runs on the
  /// state queue.
  func requireParentOnHost(_ parent: String?, origin: RequestOrigin) throws {
    guard case .remote(let key) = origin, let parent, entries[parent]?.session.siteKey != key else { return }
    throw APIError("the parent \(parent) is not on \(key.host)")
  }

  /// `configure` changes the session before its first launch. A session that host h asked for takes a parent only
  /// on h, which this checks in the state queue block that saves the record. A session with `box` gets its box's
  /// site and a queued start, and `beginBoxCreation` makes the box and its panes.
  func create(
    _ args: NewSession, _ folder: (cwd: String, branch: String?, repo: String?), origin: RequestOrigin = .mac,
    box: BoxRecord? = nil, promptBy: PromptAuthor = .you, configure: (inout Session) -> Void = { _ in }
  ) throws -> SessionSummary {
    let id = newSessionID()
    var session = Session(
      id: id, name: args.name ?? args.branch ?? (folder.cwd as NSString).lastPathComponent, cwd: folder.cwd,
      branch: folder.branch, claudeSessionId: UUID().uuidString.lowercased(), model: args.model,
      created: nowMs())
    session.repo = folder.repo
    try requireParentOnHost(args.parent, origin: origin)
    session.parent = args.parent.flatMap { entries[$0]?.session.id }
    session.group = try groupOfNew(args.group, parent: session.parent)
    session.setStartModes(
      auto: args.autoMode, plan: args.planMode, manual: args.manualMode, defaultAuto: defaultAutoMode)
    session.host = args.host
    session.box = box.map { Box($0) }
    session.issue = args.issue
    session.item = args.item.map { Box($0) }
    configure(&session)
    // A conversation shows Claude's terminal alone. The user opens its shell on demand.
    if session.kind.isConversation { session.shellClosed = true }
    applyOpenShellSetting(to: &session)
    session.model = startModel(of: session, requested: session.model)
    try refuseReservedName(session.name, for: session.kind)
    if let host = session.host {
      guard session.kind == .work else { throw APIError("the Manager and a chat run on this Mac, not on \(host)") }
      try refuseGroup(of: session, onHost: host)
      // The host's site is ready before the record is saved, so a host that dropped leaves no session behind. A box
      // doesn't exist yet.
      if box == nil { try site(for: session).requireReady() }
    } else {
      // After `configure`, which sets a chat's group. `configure` may also set an account folder that no name resolves.
      let account = try accountForNew(named: args.account, parent: session.parent, for: session)
      session.claudeConfigDir = account?.folder ?? session.claudeConfigDir ?? activeAccount.folder
      if case .codex = account {
        guard session.kind == .work else { throw APIError("the Manager and a chat run only on Claude accounts") }
        if let refusal = codexSessionRefusal(session, project: codexProject(session)) { throw APIError(refusal) }
        try makeCodex(&session, model: args.model)
      }
    }
    if let refusal = reclaimedFolderRefusal(session) { throw refusal }
    // `new` checks the folder before it waits for the MCP servers, and a recreate can start during that wait.
    // A conversation's folder is no worktree.
    if session.host == nil {
      if session.kind == .work {
        try requireStartFolder(session.cwd)
      } else if let refusal = startRefusal(folder: session.cwd) {
        throw refusal
      }
    }
    try addEntry(session)
    record(id, "created", ["cwd": .string(folder.cwd)])
    if let parent = session.parent, entries[parent]?.session.kind.recordsSpawnedChildren == true {
      record(parent, "child", ["child": .string(id)])
    }
    if session.kind.isConversation { recordRead(id, 0) }
    if session.box != nil {
      try beginBoxCreation(id, prompt: args.prompt)
    } else {
      if session.shellClosed != true {
        try site(for: session).terminals().create(paneName(id, .shell), cwd: folder.cwd, env: newPaneEnv(id))
      }
      try launch(id, prompt: args.prompt, by: promptBy.by, from: promptBy.from, trigger: .create)
    }
    return summary(id)
  }

  /// Saves the changed session, then changes it in memory. When the store refuses the save, it throws, and the
  /// session in memory stays as it was. It runs on the state queue.
  ///
  /// With `keepUnsaved`, memory keeps the change although the save failed, and this still throws. Pass it when the old
  /// value in memory would be false or would make sbd repeat work, such as after a message went out. Without it, do
  /// the work that the change describes only after `update` returns.
  func update(_ id: String, keepUnsaved: Bool = false, _ change: (inout Session) throws -> Void) throws {
    guard var session = entries[id]?.session else { throw APIError("no session \(id)") }
    try change(&session)
    let saved = Result { try store.save(session) }
    if !keepUnsaved { try saved.get() }
    entries[id]?.session = session
    // The operator's waits, and whether a session may own an item, decide which sessions show the operator's items.
    syncOperatorItems()
    try saved.get()
  }

  /// Saves a new session, then adds its entry. When the store refuses the save, it throws and adds nothing. It runs on
  /// the state queue.
  func addEntry(_ session: Session) throws {
    try store.save(session)
    entries[session.id] = Entry(session: session)
  }

  /// Gives the session a new name, unless the name breaks `sb get Operator`. A naming call that has not answered
  /// then leaves the name alone. It runs on the state queue.
  func renameSession(_ id: String, to name: String) throws {
    try refuseRename(id, to: name)
    try update(id) { $0.name = name }
    entries[id]?.pendingName = nil
  }

  /// The session as `sessionMention` writes it, with its live name, else the name that sbd recorded when it
  /// removed it. An id with neither stays bare. It runs on the state queue.
  func mention(_ id: String) -> String {
    guard let name = entries[id]?.session.name ?? removedNames[id] else { return id }
    return sessionMention(name: name, id: id)
  }

  func paneName(_ id: String, _ pane: Pane) -> String { Self.paneName(id, pane) }

  static func paneName(_ id: String, _ pane: Pane) -> String { "\(id)-\(pane.rawValue)" }

  /// The environment of a pane that sbd is about to start. A pane on a host gets the session's id and `SB_HOME`
  /// set to the host's `~/.sb`, and nothing of this Mac. It throws `HostUnread` while the host's site is not ready.
  func newPaneEnv(_ id: String) throws -> [String: String] {
    guard let session = entries[id]?.session, session.host != nil else { return paneEnv(id) }
    return ["SB_SESSION_ID": id, "SB_HOME": try site(for: session).sbFolder()]
  }

  func paneEnv(_ id: String) -> [String: String] {
    if let session = entries[id]?.session, session.host != nil {
      return (try? newPaneEnv(id)) ?? ["SB_SESSION_ID": id]
    }
    var env = ["SB_SESSION_ID": id, "SB_HOME": home.path]
    let session = entries[id]?.session
    for (key, value) in (session?.launchSettings).merged(env: config.env) {
      env[key] = value.expandingTilde
    }
    // A session runs under the account it recorded. A session without one, stored by an older sbd, uses the account
    // that config.env, the session's saved launch settings, or sbd's own environment picks.
    adapter(of: id).env(&env, account: session?.claudeConfigDir)
    return env
  }

  /// The two panes' tmux targets. It starts claude when the Claude pane is missing, and creates the pane without
  /// claude when that start queues. It starts a missing shell pane unless the shell is closed. It closes a shell pane
  /// whose shell exited. It leaves a dead Claude pane dead. Only a request from this Mac gets the route through the
  /// link's master, whose paths are this Mac's.
  ///
  /// Without `launches`, a missing Claude pane starts no claude. The app reads the terminals on its own after a
  /// host's link connects again, and a claude that the user stopped stays stopped.
  private func terminals(_ id: String, for origin: RequestOrigin, launches: Bool = true) throws -> Terminals {
    guard let session = entries[id]?.session else { throw APIError("no session \(id)") }
    try requireRead(id)
    try requireFolder(session)
    let shell = paneName(id, .shell)
    if paneRow(id, .shell)?.dead == true { try closeShell(id) }
    if claudeState(id) == .stopped { try requireResumedFolder(session) }
    if entries[id]?.session.shellClosed != true { try startShell(id) }
    // Showing a paused or reclaimed session starts nothing. The restore of a reclaimed session can take minutes.
    if launches, Service.heldPaneMessage(session) == nil, paneRow(id, .claude) == nil {
      try launch(id, prompt: nil, trigger: .open)
    }
    if paneRow(id, .claude) == nil { try createIdlePane(id, session) }
    let terminals = try site(for: session).terminals()
    var route: SSHRoute?
    if origin == .mac, let key = session.siteKey {
      route = sites.link(key)?.route
      guard route != nil else { throw HostUnread(hostName: key.host, why: "its link dropped") }
    }
    return Terminals(
      tmux: terminals.tmux, socket: terminals.socket, claude: paneName(id, .claude), shell: shell, host: session.host,
      route: route)
  }

  /// Creates a Claude pane without claude, so that a terminal can attach to it. A later launch starts claude in the
  /// same pane, and the terminal stays attached. The pane shows why claude does not run.
  private func createIdlePane(_ id: String, _ session: Session) throws {
    let queued = entries[id]?.queuedSince != nil
    let message =
      Service.heldPaneMessage(session)
      ?? (queued ? Service.queuedPaneMessage(session.runningAgent) : Service.stoppedPaneMessage)
    let terminals = try site(for: session).terminals()
    let name = paneName(id, .claude)
    // The pane can already run claude when sbd's snapshot is out of date. The next snapshot shows it.
    guard try terminals.createIdle(name, cwd: session.cwd, env: try newPaneEnv(id), message: message) else { return }
    // The wait lets the caller read the message from the screen. A start doesn't need it, because it replaces the
    // idle command. Each check on a host takes an ssh command, so a host gets no wait.
    if session.host == nil { poll(seconds: 2) { terminals.hasExited(name) } }
    markIdle(name)
  }

  /// The text of a launch's `--append-system-prompt`, or nil to pass none. The triage prompt is written for work
  /// sessions, so each kind that `Manager.systemPrompt(for:)` names gets its own prompt instead. A work session in a
  /// group also gets the group's block. Every session gets the user's profile last.
  func appendedSystemPrompt(for session: Session) -> String? {
    let text = Manager.systemPrompt(for: session.kind) ?? config.triage.systemPrompt(for: session.runningAgent)
    let parts = [text.isEmpty ? nil : text, groupPromptBlock(for: session), profile.promptBlock].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
  }

  /// The claudeArgs of a launch of the session with `settings`, which are none for a session that started in manual
  /// mode. An option there can turn the permission checks off or take `--permission-mode` as its value, and sbd can't
  /// tell which ones do. A launch after claude reported another mode gets none either.
  func launchClaudeArgs(_ session: Session, _ settings: LaunchSettings?) -> [String] {
    session.manualMode == true ? [] : settings.args(current: config.claudeArgs)
  }

  /// Ends an open startup dialog's card, and records `exited` for a claude that ended without a hook. Call it only
  /// when `claudeState` is `.stopped`.
  func noteExit(_ id: String, now: Int64) {
    // Exit typed in the terminal, a stop, or a crash ends claude at a startup dialog.
    if let card = entries[id]?.facts.startupDialogCard { closeStartupDialog(card) }
    // A claude that dies before its SessionStart while its launch prompt is pending needs the event too. Without it,
    // the session reads Working until `launchPromptWindowMs` passes. So does a claude that dies between the two hooks
    // of `/clear` or `/resume`, because only an end of claude sets `keysLostSince`.
    // A built-in command is never pending, but `launchPromptUnread` counts it.
    guard let facts = entries[id]?.facts,
      facts.claudeRuns || facts.launchPromptPending(now: now) || facts.launchPromptUnread
    else { return }
    record(id, "exited")
  }

  /// Puts back the prompt of the stopped claude's last launch when claude never read it, before a send or a start
  /// replaces the dead pane. It ends an open startup dialog's card and reads the pane for a Code Mode refusal, as the
  /// tick does. It also records the end of a launch's claude that the log lacks. That end then comes before the `sent`
  /// event of a new message in the log. An exit at a startup screen that sbd records later, as for a dialog that the
  /// tick captured before claude exited, then does not hold back that message's launch.
  ///
  /// The end is `exited` for a claude that reported its start. A launch doesn't end `facts.live`, so without that event
  /// the session would read live until the new claude starts, or for as long as its start is queued, and the app would
  /// send the user's keys to the dead pane. `exited` also ends a turn, cards, and a decision question that sbd already
  /// pasted. So any other claude gets `launch_ended`, and the tick records its `exited`.
  /// `deliver` and `launch` call it, so a start that the live cap queued ran it when it queued, unless sbd couldn't read
  /// the host then.
  ///
  /// `claude` is the state that the caller already read, for a caller whose host can become unread since. The read of
  /// the pane then waits for the tick. It waits for the next start when `readsPane` is false, as for a start that
  /// `holdsOwnStart` holds.
  func settleExitedLaunch(_ id: String, claude: ClaudeState? = nil, readsPane: Bool = true) {
    guard (claude ?? claudeState(id)) == .stopped else { return }
    if let card = entries[id]?.facts.startupDialogCard { closeStartupDialog(card) }
    if entries[id]?.facts.claudeRuns == true { record(id, "exited") }
    if let f = entries[id]?.facts, f.lastLaunch != nil, f.lacksLaunchEnd {
      record(id, SessionFacts.launchEndedEvent)
    }
    if readsPane { noteCodeModeRefusalBeforeLaunch(id) }
  }

  /// Starts claude in the session's Claude pane. A launch resumes the
  /// conversation when its transcript exists, and starts it otherwise.
  /// `prompt` becomes the first prompt. The pane runs only claude, so the pane
  /// dies when claude exits. tmux keeps the dead pane's last screen until the
  /// next launch. It ignores the live cap. Callers use `launch` unless they
  /// have already found a free slot. `sent` is the `sent` event of the message that `prompt` delivers. `author`
  /// and `from` name who wrote a prompt that has no `sent` event, such as a new session's first prompt.
  /// It throws `HostUnread` when the session's host didn't answer. Claude may then run, with the prompt, unless the
  /// error is `unsent`.
  func startClaude(
    _ id: String, prompt: String?, sent: Event? = nil, by author: MessageAuthor = .you, from: String? = nil,
    trigger: LaunchTrigger
  ) throws {
    let (local, resume, mode): (Bool, Bool, String?)
    let wasRead = !isUnread(id)
    do { (local, resume, mode) = try openClaudePane(id, prompt: prompt) } catch let error as HostUnread {
      if let key = entries[id]?.session.siteKey {
        if error.unsent {
          noteUnsentStart(id)
        } else if wasRead {
          forgetPanes(onSite: key)
        }
      }
      throw error
    }
    if let key = entries[id]?.session.siteKey { siteStates[key]?.unsentStart = nil }
    noteLaunch(id, prompt: prompt, sent: sent)
    var launched: [String: JSON] = [
      "prompt": prompt.map(JSON.string) ?? .null, "mcp": local ? mcpListening : [],
      "permission_mode": mode.map(JSON.string) ?? .null,
      "trigger": .string(trigger.rawValue),
      "sent": sent.map { .number(Double($0.id)) } ?? .null,
    ]
    // A pause before claude reads the prompt queues it again with this author.
    if prompt != nil, author == .claude {
      launched["promptBy"] = .string(author.rawValue)
      launched["promptFrom"] = from.map(JSON.string) ?? .null
    }
    record(id, resume ? "resumed" : "started", .object(launched))
    entries[id]?.callsConfirmed = true
    // The block carries only the number of notes. A resumed conversation therefore hears a change it missed as a
    // notice at its next prompt.
    if !resume { hearGroupContext(id) }
  }

  /// Starts claude in the session's pane. Returns whether the session runs on this Mac, whether claude resumes its
  /// conversation, and the permission mode that it starts in.
  ///
  /// It is separate from `startClaude` because its copies of the session take tens of KB of a debug frame, which would
  /// stay on the stack while `record` evaluates the session.
  private func openClaudePane(_ id: String, prompt: String?) throws -> (local: Bool, resume: Bool, mode: String?) {
    // A session on a host runs under the host's Claude login, with the host's hook settings and no shared
    // MCP servers or `claudeArgs` of this Mac. It gets the triage nudge, because claude on the host runs `sb`
    // through the host's wrapper. This Mac's trust file and groups do not apply.
    let (started, codexProject) = try requireStartable(id)
    let local = started.host == nil
    entries[id]?.jumpedAt = nil
    entries[id]?.startedFromQueue = nil
    if local {
      moveToGroupAccount(id)
      trustOwnFolder(id)
    }
    applyRequestedResetOrDrop(id)
    var session = entries[id]!.session
    let adapter = self.adapter(for: session)
    let resume = try hasTranscript(session)
    // A resume keeps the saved config, so a key deleted from config.env still reaches the conversation that started
    // with it.
    let refreshSettings =
      local && (!resume || session.launchSettings == nil) && session.launchSettings != config.launchSettings
    let clearCodeMode = !resume && session.codeMode != nil
    let claudeArgs =
      local ? launchClaudeArgs(session, refreshSettings ? config.launchSettings : session.launchSettings) : []
    if refreshSettings || clearCodeMode {
      // A caller can have stored the prompt's `sent` event already, so a save that fails doesn't stop the launch. A
      // retry would send the prompt again.
      logFailure("can't save the launch settings of \(id)") {
        try update(id, keepUnsaved: true) {
          if refreshSettings { $0.launchSettings = config.launchSettings }
          if clearCodeMode { $0.codeMode = nil }
        }
      }
      session = entries[id]!.session
    }
    let start = PermissionMode.launch(
      session, resume: resume, lastReported: entries[id]?.facts.permissionMode, prompt: prompt,
      slashCommands: !claudeArgs.contains("--disable-slash-commands"))
    let model = SessionModel.launch(
      kind: session.kind, stored: session.model, coordinatorModel: managerModel, operatorModel: operatorSettings.model,
      operatorChatModel: operatorChatSettings.model)
    let site = self.site(for: session)
    let terminals = try site.terminals()
    let spec = try adapter.launch(
      id, session,
      AgentLaunch(
        resume: resume, permissionMode: start.flag, model: model, claudeArgs: claudeArgs,
        appendedPrompt: appendedSystemPrompt(for: session), prompt: start.prompt, env: try newPaneEnv(id),
        codexProject: codexProject),
      in: self)
    try writeLauncher(
      (local ? "" : RemoteSite.launcherPreamble)
        + (!local && prompt?.isEmpty == false ? RemoteSite.firstPromptLine : "")
        + "# Written by sbd. The Claude pane sources it to start or resume claude.\n"
        + (session.codeMode == true ? CodeMode.launcherLine : "")
        + ([adapter.command(for: session, in: self)] + spec.args).map(shellQuote).joined(separator: " ") + "\n",
      for: id, at: site)
    let command =
      "\(terminals.shell) \(Service.claudeShellFlags.joined(separator: " ")) 'source \"$SB_HOME/sessions/$SB_SESSION_ID/claude.sh\"'"
    let name = paneName(id, .claude)
    let exists = paneRow(id, .claude) != nil
    // The pane can hold the line of the queued start. tmux writes the line when claude exits.
    if exists { refreshClaudeDeadMessage(id) }
    let unanswered = entries[id]?.unansweredLaunchPrompt
    do {
      try site.startPane {
        entries[id]?.unansweredLaunchPrompt = prompt
        if exists {
          try $0.respawn(name, cwd: session.cwd, env: spec.env, command: command)
        } else {
          try $0.create(
            name, cwd: session.cwd, env: spec.env, command: command, deadMessage: Service.stoppedPaneMessage)
        }
      }
    } catch let error where !(error is HostUnread) || error.sentNothingToHost {
      entries[id]?.unansweredLaunchPrompt = unanswered
      throw error
    }
    entries[id]?.unansweredLaunchPrompt = nil
    markStarting(name)
    noteStarted(id, at: nowMs())
    return (local, resume, start.mode)
  }

  /// Saves that claude started the session's conversation at `t`, unless sbd already knows. It throws nothing, because
  /// claude can have the prompt already and a throw would make the caller send it again.
  func noteStarted(_ id: String, at t: Int64) {
    guard let session = entries[id]?.session, !session.started else { return }
    logFailure("can't save that \(id) started") { try update(id, keepUnsaved: true) { $0.started = true } }
    do {
      try store.recordSessionStart(id: id, t: t, kind: session.kind)
    } catch {
      logLine("can't record the start of \(id): \(error)")
    }
  }

  /// The id of the `sent` event of the last launch's prompt, which a running sbd keeps until the next launch. It is
  /// nil when the prompt has no `sent` event, or in a log from before the launch events named it. Claude reports
  /// SessionStart before it shows the account dialog, so a hook since the launch doesn't show that claude read the
  /// prompt.
  private func lastLaunchSent(_ id: String, _ f: SessionFacts) throws -> Int64? {
    if let sent = f.startupDialogCard?.input["sent"]?.int { return Int64(sent) }
    guard f.lastLaunchPrompt != nil else { return nil }
    let launch = try store.events(session: id, kinds: ["started", "resumed"], limit: 1, newest: true).last
    return launch?.namedSent
  }

  /// Resets what sbd kept about the session's last claude, and notes the prompt that the new one launched with.
  private func noteLaunch(_ id: String, prompt: String?, sent: Event?) {
    forgetClaudePid(id)
    // This launch reads the current MCP servers, so no relaunch for a change to them is still due.
    entries[id]?.mcpRelaunch = nil
    // `relaunchFailure` stays, so the delay grows when this claude exits early too.
    let messageWaits = entries[id]?.pending.isEmpty == false
    entries[id]?.launchedForMessage = messageWaits
    entries[id]?.pasteBeganSinceLaunch = false
    entries[id]?.resumeLaunch = nil
    entries[id]?.pasteFailed = false
    entries[id]?.unreportedSince = nil
    // A claude that exits before SessionStart records no exit event. So only the next start can clear its armed bypass.
    entries[id]?.skillBypass = nil
    entries[id]?.inFlight =
      prompt.flatMap { $0.isEmpty ? nil : InFlight(nowMs(), startsTurn: !SlashCommand.isBuiltIn(prompt: $0)) }
    entries[id]?.launchSent = prompt == nil ? nil : sent?.id
  }

  /// Whether the session's conversation has a transcript. `--resume` fails
  /// without one. Claude writes none before the conversation's first prompt,
  /// so a claude that exits before one leaves a conversation that only
  /// `--session-id` can start. SessionStart names the transcript in the
  /// account that claude runs under. A shell profile or a wrapper can pick
  /// that account. Before a SessionStart for the conversation, as for an
  /// imported one, this looks in the account that the pane sets. A session
  /// that sbd never started claude for has none. An archive that the agent can resume from, such as a compressed
  /// Codex rollout, counts.
  /// For a session on a host, it throws `HostUnread` unless the host answered every read of the lookup, so a
  /// lookup that got no answer never starts the conversation again.
  func hasTranscript(_ session: Session) throws -> Bool {
    let named = entries[session.id]?.facts.transcriptPath
    return try site(for: session).confirmed("the transcript lookup of \(session.id)") {
      // Only Codex archives conversations. Codex runs only on this Mac. A host's account lookup can throw.
      try transcriptFile(session, named: named, on: $0) != nil
        || (session.started && session.host == nil
          && adapter(for: session).conversation.hasArchive(
            session.claudeSessionId, named: named, account: try conversationAccount(of: session), on: $0))
    }
  }

  /// The session's transcript file, by the rules of `hasTranscript`. It is nil when the session's host is not
  /// ready, and a read that got no answer reads as a missing file.
  func transcriptFile(_ session: Session) -> (any Conversation)? {
    let named = entries[session.id]?.facts.transcriptPath
    return (try? transcriptFile(session, named: named, on: site(for: session).machine)) ?? nil
  }

  /// A session on a host keeps its transcripts under `~/.claude` there. `named` is the transcript that the
  /// session's last SessionStart named. For a session on a host, this reads nothing of the state queue.
  func transcriptFile(_ session: Session, named: String?, on machine: any Machine) throws -> (any Conversation)? {
    guard session.started else { return nil }
    let conversation = adapter(for: session).conversation
    if let path = named, conversation.isFile(path, of: session.claudeSessionId) {
      let transcript = conversation.init(path: path, machine: machine)
      return transcript.exists ? transcript : nil
    }
    return conversation.find(
      session.claudeSessionId, account: try conversationAccount(of: session), cwd: session.cwd, on: machine)
  }

  /// The folder of the account that holds the session's conversations. A Codex session's is its CODEX_HOME. A
  /// Claude session's on this Mac is `claudeAccount(of:)`'s folder, which follows the transcript that
  /// SessionStart named. On a host it is `~/.claude` there. For a host session it does not read `entries`, so a
  /// host's queue may call it. It throws `HostUnread` while the host's site is not ready.
  func conversationAccount(of session: Session) throws -> String {
    try accountLookup(of: session)(site(for: session))
  }

  /// As `conversationAccount`, but the returned function takes a host's home folder from the site that it gets. A
  /// scoped read passes its scope's site, because a host can have another home folder on its next connection. The
  /// returned function can run off the state queue.
  func accountLookup(of session: Session) -> (any SessionSite) throws -> String {
    if session.agent == .codex { return { _ in session.claudeConfigDir ?? "" } }
    if session.host != nil { return { "\(try $0.userHome())/.claude" } }
    let folder = claudeAccount(of: session.id).key
    return { _ in folder }
  }

  /// Whether claude sits at its prompt, ready for a paste: this launch's
  /// claude reported SessionStart at least `pasteSettleSeconds` ago, no turn runs, and no
  /// message is on its way. A claude that shows a dialog at startup, such as
  /// the workspace trust dialog, has not reported SessionStart. A paused session takes no paste, and neither does
  /// one that pauses when its turn ends, because a paste would start another turn.
  /// A session that `awaitsFirstThread` counts from the launch once the tick marks it running.
  /// A session takes no paste while `accountDialogHoldsPaste` holds it.
  func readyForPaste(_ id: String, now: Int64) -> Bool {
    guard let e = entries[id], e.session.messageHold == nil, e.facts.live, !e.facts.turnRunning,
      e.facts.openPermission == nil, e.facts.openQuestion == nil, !accountDialogHoldsPaste(e)
    else {
      return false
    }
    guard let start = Self.settleStart(e) else { return false }
    if let launch = e.facts.lastLaunch, start < launch { return false }
    if let sent = e.inFlight?.since, now - sent < Service.inFlightMs { return false }
    return now - start >= pasteSettleMs
  }

  private var pasteSettleMs: Int64 { Int64(config.pasteSettleSeconds * 1000) }

  /// Whether the session is a Codex session with no SessionStart since its launch and no prompt on its way. Codex
  /// sends SessionStart only at a thread's first prompt, and a codex that runs none of sbd's hooks never sends one.
  static func awaitsFirstThread(_ e: Entry) -> Bool {
    e.session.agent == .codex && !e.facts.startedSinceLaunch && e.facts.promptOnItsWaySince == nil
  }

  /// The time the paste settle wait counts from.
  static func settleStart(_ e: Entry) -> Int64? {
    awaitsFirstThread(e) ? e.facts.lastLaunch : e.facts.lastStart
  }

  /// Handles the `send` request with `author` as the writer of the text. `Service.author` derives the author of a
  /// request from its `from` and `insideClaude`. sbd's own callers pass `sbd`, which no request field can set. It runs
  /// on the state queue.
  func sendRequest(_ args: JSON, by author: MessageAuthor) throws -> JSON {
    guard let text = args["text"]?.string, !text.isEmpty else { throw APIError("send needs text") }
    // sbd checks `reports` before it finds the target, so a refused send never creates a reserved session.
    let reports = try args["reports"].map { value -> [JSON] in
      // A dropped `reports` would make the `sent` event close every open report.
      guard let list = value.array, list.allSatisfy({ $0.int != nil }) else {
        throw APIError("send's reports must be an array of integer report ids")
      }
      return list
    }
    let id = try messageTarget(args, by: author)
    let runHere = args["runHere"]?.bool == true
    if runHere { try refuseRunHere(id, args) }
    // The `sent` event names a session that messages itself as the sender. Its launch trigger stays `send`.
    // A sender that sbd no longer knows goes unrecorded.
    let sender = try? lookup(["session": args["from"] ?? .null])
    // claude's prompt shows an attached image as `[Image #n]` after the text, so the request keeps the text alone.
    let typed = (Attachments.split(text, folder: home.attachmentsFolder(id))?.text ?? text)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    // A message from a Claude Code, such as the Manager's, doesn't hold the session for the user.
    let request = author == .claude ? nil : args["ref"]?.string.flatMap { inboxRequest(id, ref: $0, message: typed) }
    let trigger: LaunchTrigger = sender == nil || sender == id ? .send : .session
    // Only the user's message closes the operator's reports, so `reports` from a Claude Code is dropped.
    var extra: [String: JSON] = [:]
    if let reports, author == .you, id == operatorID() { extra["reports"] = .array(reports) }
    if let ref = args["ref"]?.string, try answersCard(id, args, ref: ref, typed: typed) {
      extra[Triage.answersKey] = .string(ref)
    }
    // The user's message starts a stopped Operator chat ahead of the queued starts, as opening a session does.
    let jumps = author == .you && entries[id]?.session.kind == .operatorChat && claudeState(id) == .stopped
    let jumpedAt = entries[id]?.jumpedAt
    if jumps { entries[id]?.jumpedAt = nowMs() }
    let delivery: Delivery
    do {
      delivery = try deliver(id, text, by: author, trigger: trigger, from: sender, runHere: runHere, extra: extra)
        .delivery
    } catch {
      if jumps { entries[id]?.jumpedAt = jumpedAt }
      throw error
    }
    if author == .you { recordSendActivity(id, typed, via: Self.sendVia(args["via"]?.string), delivery) }
    if let request { record(id, InboxRequest.event, try JSON(encoding: request)) }
    var reply: [String: JSON] = ["delivery": .string(delivery.rawValue)]
    if let session = entries[id]?.session,
      let held = session.pause?.line ?? session.startHold
        ?? session.pendingPause.map({ "It pauses itself when its turn ends\($0.detail)" })
    {
      reply["held"] = .string(held)
      reply["name"] = .string(session.name)
    }
    return .object(reply)
  }

  /// Whether a send that names the item `ref` answers the session's own summary card or its last reply. `choose` says
  /// so in `answersCard`. Otherwise only text that the user typed in the Inbox field answers it. A slash command, such as
  /// /compact, and the Board's Merge main button don't. It throws for a request that carries `answersCard`, true or
  /// false, once `ref` no longer names the item. The item can change after `choose` checks it, because the send can
  /// first wait for a starting claude or a host. A reply to the operator's report carries no `answersCard`, because it
  /// goes to the operator and its `ref` can name an item of another session. It also throws for a choice while sbd
  /// holds an earlier answer to the item, or can't tell yet whether claude read one. The user can still add to that
  /// answer from the Inbox field.
  private func answersCard(_ id: String, _ args: JSON, ref: String, typed: String) throws -> Bool {
    // The `sent` event stores the reply first and so changes the item's ref, which `ref` must name.
    storeUnstoredReplies(id)
    let chosen = args["answersCard"]?.bool
    if let chosen {
      // `deliver` puts a dead launch's unread prompt back in the queue. That prompt can be an answer to this item, so
      // it goes back before the check.
      if chosen { settleExitedLaunch(id) }
      let item = summary(id).triage
      let name = entries[id]!.session.name
      guard let item, item.ref == ref else { throw APIError("\(name) has a new item since you looked. Look again") }
      if chosen {
        if item.answerHeld {
          throw APIError(
            "sbd already holds your answer to \(name) until Claude can take it. To add to it, send a message")
        }
        try refuseUnreadAnswer(id, ref: ref)
      }
    }
    guard entries[id]?.facts.namesAnswerableItem(ref) == true else { return false }
    return chosen ?? (args["via"]?.string == "inbox" && SkillCommand.name(inPrompt: typed) == nil)
  }

  /// Records that a message for the session arrived, as `requireReachable` does. It throws when sbd would delete the
  /// message with the session: while the removal job holds the session, and while `forgetting` holds it. It runs on
  /// the state queue.
  func requireTakesMessage(_ id: String) throws {
    try requireReachable(id, because: "a new message arrived")
    if forgetting.contains(id) { throw APIError("\(id) is being deleted") }
  }

  /// How `deliver` handled a message, and the `sent` event it stored.
  struct SentMessage {
    var delivery: Delivery
    var sent: Event
  }

  /// Whether a launch of the session's claude may pass a message as claude's prompt. A message that already waits goes
  /// first, as a paste. On a host, the answer to the start can get lost after claude got the prompt. The start then
  /// fails, and a caller that sends the message again would send it twice. A paste can find out later whether it ran.
  /// The first prompt of a new session goes out again only from `finishStart`, after the host showed no
  /// Claude pane and no `RemoteSite.firstPromptFolder`.
  func launchTakesPrompt(_ id: String, trigger: LaunchTrigger) -> Bool {
    guard let e = entries[id], e.pending.isEmpty else { return false }
    return e.session.host == nil || trigger == .create
  }

  /// Sends `text` to the session and returns how it handled the message and the `sent` event it stored.
  /// `by` is who wrote the message, which the `sent` event records. With `launchesWithPrompt` or `launchTakesPrompt`
  /// false, a stopped claude starts without a prompt and gets the message as a paste, which
  /// checks that the log still holds the `sent` event. It throws, and pastes
  /// nothing, when the store can't keep the `sent` event.
  /// `from` is the session that sent the message, which the `sent` event records.
  /// A paused or reclaimed session holds every message in its queue, with no launch and no paste. A reclaimed
  /// session that isn't paused starts its restore, and the restore's end starts claude.
  /// A session that pauses when its turn ends holds the message too.
  /// `runHere` lets the message's work skill run in a manager-kind session, from the moment claude gets it.
  /// `extra` adds fields to the `sent` event. `onLaunchSent` gets the stored event of a message that starts claude,
  /// before the start, which can still fail.
  /// When the start fails, this throws its error and doesn't queue the message, so the caller can send it again. A
  /// caller that doesn't send it again uses `deliverKept`, or passes the message to `keepMessage`. In a request
  /// with a `HostReadLimit.request`, a start that got no answer from the host does queue the message, and the tick then
  /// starts claude. While `holdsOwnStart` is true, the message queues without a try of the start.
  func deliver(
    _ id: String, _ text: String, by: MessageAuthor, launchesWithPrompt: Bool = true, trigger: LaunchTrigger,
    from: String? = nil, runHere: Bool = false, extra: [String: JSON] = [:], onLaunchSent: (Event) -> Void = { _ in }
  ) throws -> SentMessage {
    guard let e = entries[id] else { throw APIError("no session \(id)") }
    if by == .claude { try refuseOnOperatorChat(id, Self.operatorChatSendRefusal) }
    try requireTakesMessage(id)
    var extra = extra
    if runHere { extra["runHere"] = true }
    if e.session.startHold != nil || e.session.pendingPause != nil {
      let sent = try recordSent(id, text, .queued, by: by, from: from, extra: extra.merging(["held": true]) { $1 })
      entries[id]?.pending.append(QueuedMessage(text: text, sent: sent))
      // A reclaimed session that isn't paused restores its files. The restore's end starts claude.
      if e.session.startHold != nil, e.session.pause == nil, e.session.pendingPause == nil {
        holdForRestore(id, trigger: trigger)
      }
      return SentMessage(delivery: .queued, sent: sent)
    }
    // The launch below replaces a dead pane whose prompt claude never read, so that prompt goes first.
    let now = nowMs()
    settleExitedLaunch(id, readsPane: !holdsOwnStart(id, trigger: trigger, now: now))
    // Claude Code does not attach the images of a prompt that starts it, so
    // a message with images waits for a paste.
    let attaches = Attachments.split(text, folder: home.attachmentsFolder(id)) != nil
    if launchesWithPrompt, claudeState(id) == .stopped, launchTakesPrompt(id, trigger: trigger), !attaches,
      hasRoom(onHost: entries[id]!.session.host)
    {
      // startClaude's checks come before `sent` is stored, so a start that they refuse stores no message.
      _ = try requireStartable(id)
      let sent = try recordLaunchSent(id, text, by: by, from: from, extra: extra, trigger: trigger)
      onLaunchSent(sent)
      try startClaude(id, prompt: text, sent: sent, trigger: trigger)
      if runHere { armSkillBypass(id, text) }
      return SentMessage(delivery: .resumed, sent: sent)
    } else if case .running = claudeState(id), entries[id]!.pending.isEmpty, readyForPaste(id, now: now) {
      let sent = try recordSent(id, text, .pasted, by: by, from: from, extra: extra)
      paste(id, QueuedMessage(text: text, sent: sent))
      return SentMessage(delivery: .pasted, sent: sent)
    } else {
      // A stopped session launches without a prompt when it is on a host, older
      // messages wait, the message has images, the live cap is full, or another
      // start is queued. Its messages arrive in order after SessionStart.
      let stopped = claudeState(id) == .stopped
      var tickStarts = stopped && holdsOwnStart(id, trigger: trigger, now: now)
      if stopped, !tickStarts {
        do { try launch(id, prompt: nil, trigger: trigger) } catch let error as HostUnread {
          // The limit also shortens each command's wait for the host's shell, so it can refuse one before it passes.
          guard HostReadLimit.request != nil else { throw error }
          logLine("the start of \(id) got no answer within the request's limit, so its message waits: \(error)")
          tickStarts = true
        }
      }
      let sent = try queueMessage(id, text, by: by, from: from, extra: extra)
      if tickStarts { startForQueued(id, trigger: trigger) }
      return SentMessage(delivery: .queued, sent: sent)
    }
  }

  /// Stores the `sent` event of a message that launches claude with it. A pending clear takes effect first, because
  /// `resumeMark` names the conversation that the prompt goes to. When the store can't keep the fresh conversation, a
  /// message of the user's own request throws and stores no event. A message that sbd sends on its own answers no
  /// request, so it drops the clear and goes to the current conversation. It runs on the state queue.
  func recordLaunchSent(
    _ id: String, _ text: String, by: MessageAuthor, from: String?, extra: [String: JSON] = [:],
    trigger: LaunchTrigger
  ) throws -> Event {
    if trigger.userCaused { try applyRequestedResetBeforeLaunch(id) } else { applyRequestedResetOrDrop(id) }
    return try recordSent(id, text, .resumed, by: by, from: from, extra: extra.merging(resumeMark(id)) { $1 })
  }

  /// The conversation and the transcript's size before a launch with a prompt. `chat-log` uses them to find a loop
  /// run's prompt, and to end an earlier run's mark at any later launch. Only a conversation gets them, because
  /// `chat-log` reads only conversations. A size that a host did not answer leaves both out. A missing transcript reads as
  /// size 0.
  private func resumeMark(_ id: String) -> [String: JSON] {
    guard let session = entries[id]?.session, session.kind.isConversation else { return [:] }
    let size: UInt64
    do { size = try transcriptSize(id)?.size ?? 0 } catch { return [:] }
    return ["conversation": .string(session.claudeSessionId), "transcript_bytes": .number(Double(size))]
  }

  /// Adds the message to the session's queue. The `sent` event lets a
  /// restart of sbd rebuild the queue.
  @discardableResult
  func queueMessage(_ id: String, _ text: String, by: MessageAuthor, from: String? = nil, extra: [String: JSON] = [:])
    throws -> Event
  {
    let sent = try recordSent(id, text, .queued, by: by, from: from, extra: extra)
    entries[id]?.pending.append(QueuedMessage(text: text, sent: sent))
    deliverPending(id, after: 0.2)
    return sent
  }

  /// Queues a message of sbd's own that `deliver` threw `error` for and that nothing sends again. The tick starts
  /// claude for it. `extra` holds the fields that `deliver` got. It throws `error` when the store can't keep the
  /// message.
  ///
  /// The failed start must not have had the message as its prompt. tmux can start the pane and still report a failure,
  /// and claude would then get the message twice.
  func keepMessage(
    _ id: String, _ text: String, trigger: LaunchTrigger, extra: [String: JSON], after error: any Error
  ) throws {
    do {
      try queueForStart(id, text, trigger: trigger, extra: extra)
    } catch let refused {
      logLine("can't keep the message of \(id) whose start failed: \(refused)")
      throw error
    }
    noteFailedRelaunch(id, error, now: nowMs())
  }

  /// Sends a message of sbd's own that nothing sends again. It stores the message before it starts a stopped claude,
  /// so a failed start or an exit of sbd doesn't lose it. The start has no prompt, because tmux can start the pane and
  /// still report a failure, and claude would then get the message twice. The tick tries a failed start again. It
  /// throws, and starts nothing, when the store can't keep the message.
  func deliverKept(_ id: String, _ text: String, trigger: LaunchTrigger) throws {
    guard let e = entries[id], e.session.startHold == nil, e.session.pendingPause == nil, claudeState(id) == .stopped
    else {
      _ = try deliver(id, text, by: .sbd, trigger: trigger)
      return
    }
    try requireTakesMessage(id)
    // A prompt that the last claude never read goes first.
    settleExitedLaunch(id)
    try queueForStart(id, text, trigger: trigger)
    do { try launch(id, prompt: nil, trigger: trigger) } catch { noteFailedRelaunch(id, error, now: nowMs()) }
  }

  /// Queues a message of sbd's own and makes the tick start a stopped claude for it.
  private func queueForStart(_ id: String, _ text: String, trigger: LaunchTrigger, extra: [String: JSON] = [:]) throws {
    try queueMessage(id, text, by: .sbd, extra: extra)
    startForQueued(id, trigger: trigger)
  }

  /// Makes the tick start the session's stopped claude for its queued message. As in `queueStart`, the first trigger
  /// stays, unless the user caused the new one and not the first.
  private func startForQueued(_ id: String, trigger: LaunchTrigger) {
    if let kept = entries[id]?.resumeLaunch, kept.userCaused || !trigger.userCaused { return }
    entries[id]?.resumeLaunch = trigger
  }

  /// `extra` adds fields to the event, such as `held`.
  @discardableResult
  func recordSent(
    _ id: String, _ text: String, _ delivery: Delivery, by: MessageAuthor, from: String?, extra: [String: JSON] = [:]
  ) throws -> Event {
    var data = extra.merging(["text": .string(text), "delivery": .string(delivery.rawValue)]) { $1 }
    if delivery == .pasted { data[Delivery.awaitsDeliveredKey] = true }
    data["by"] = .string(by.rawValue)
    if let from { data["from"] = .string(from) }
    let hostUnread = isUnread(id)
    if hostUnread { data[Card.hostUnreadKey] = true }
    let sent = try recordStored(id, "sent", .object(data))
    if hostUnread { entries[id]?.unreadSendAt = sent.t }
    return sent
  }

  /// Pastes the oldest queued message after `delay`, if claude is ready for
  /// it. When claude is idle but its SessionStart is under `pasteSettleSeconds` old, or a
  /// message is still in flight, this tries again when that wait ends.
  /// Otherwise the next SessionStart or end of a turn tries again.
  func deliverPending(_ id: String, after delay: Double) {
    guard entries[id]?.pending.isEmpty == false else { return }
    entries[id]!.deliveryGeneration += 1
    let generation = entries[id]!.deliveryGeneration
    work.async(on: queue, after: delay) { [self] in
      // A session that the removal job holds keeps its messages. `failRemoval` delivers them.
      guard let e = entries[id], !e.pending.isEmpty, e.deliveryGeneration == generation, removalRefusal(id) == nil
      else { return }
      // The facts of a session whose host sbd can't read may be old. The next read that the host answers delivers.
      guard claudeState(id) != .unknown else { return }
      // The check types nothing, so it doesn't wait until claude is ready.
      if let message = e.pending.first(where: \.awaitsPasteOutcome) {
        checkPasteOutcome(id, message)
        return
      }
      let now = nowMs()
      guard readyForPaste(id, now: now) else {
        if e.facts.live, !e.facts.turnRunning, let start = Self.settleStart(e), start >= (e.facts.lastLaunch ?? 0) {
          let startWait = max(0, pasteSettleMs - (now - start))
          let flightWait = e.inFlight.map { max(0, Service.inFlightMs - (now - $0.since)) } ?? 0
          let wait = max(startWait, flightWait)
          if wait > 0 { deliverPending(id, after: Double(wait) / 1000 + 0.1) }
        }
        return
      }
      paste(id, entries[id]!.pending.removeFirst())
    }
  }

  /// Records `delivered` for each message whose paste started before sbd
  /// stopped and whose text the transcript holds in a user message after
  /// that paste started. It records `delivery_unknown` for the rest, which
  /// sbd leaves for the user instead of pasting them again.
  private func settleUncertain(_ id: String, _ messages: [WaitingMessage]) throws {
    let machine = try site(of: id).machine
    for paste in try uncertainPastes(id, messages) {
      // A paste that found no transcript started before claude wrote any of it.
      let path = paste.transcript ?? entries[id].flatMap { transcriptFile($0.session)?.path }
      settle(id, paste, landed: paste.landed(in: path, on: machine))
    }
  }

  /// Records whether the transcript holds the message of a paste that started before sbd stopped.
  func settle(_ id: String, _ paste: UncertainPaste, landed: Bool) {
    let data: JSON = [
      "text": .string(paste.message.text), "sent": QueuedMessage.sentField(paste.message.sent),
    ]
    record(id, landed ? "delivered" : "delivery_unknown", data)
  }

  /// The queued message that the replay of the log rebuilt, with its `sent` event.
  /// On a host, an earlier paste of it may have run after sbd recorded `requeued`.
  private func restored(_ message: WaitingMessage, _ session: Session) -> QueuedMessage {
    let pasting = session.host == nil ? nil : message.pasting.flatMap { try? store.event(id: $0) }
    return QueuedMessage(
      text: message.text, sent: sentEvent(session.id, eventId: message.sent, text: message.text),
      unanswered: pasting.map { UnansweredPaste(pasting: $0, pastedAt: $0.t, requeued: true) })
  }

  /// A message whose paste started before sbd stopped, with what its `pasting` event recorded.
  struct UncertainPaste {
    var message: WaitingMessage
    /// The text that the paste typed, without the image paths.
    var pasted: String
    /// Whether the log holds the message's `pasting` event.
    var started: Bool
    /// What the paste saved in tmux when Enter ran, or nil when the log lacks its `pasting` event.
    var mark: String?
    /// The transcript and its size when the paste started.
    var transcript: String?
    var offset: UInt64
    /// The kind of the session agent's conversation file.
    var conversation: any Conversation.Type

    /// Whether the transcript at `path` holds the message in a user message after the paste started.
    func landed(in path: String?, on machine: any Machine) -> Bool {
      guard started, let path else { return false }
      return conversation.init(path: path, machine: machine).hasUserMessage(holding: pasted, from: offset)
    }
  }

  /// The text that claude gets for a message to the session `id`, without the paths of its images.
  func pastedText(_ text: String, _ id: String) -> String {
    Attachments.split(text, folder: home.attachmentsFolder(id))?.text ?? text
  }

  /// The messages with the `pasting` event of each. It runs on the state queue.
  func uncertainPastes(_ id: String, _ messages: [WaitingMessage]) throws -> [UncertainPaste] {
    try messages.map { message in
      let pasting = try message.pasting.flatMap { try store.event(id: $0) }
      return UncertainPaste(
        message: message, pasted: pastedText(message.text, id),
        started: pasting != nil, mark: pasting.map(UnansweredPaste.mark),
        transcript: pasting?.data["transcript"]?.string,
        offset: UInt64(pasting?.data["transcript_bytes"]?.int ?? 0),
        conversation: adapter(of: id).conversation)
    }
  }

  /// Pastes on the paste queue and marks the session busy until the prompt's
  /// UserPromptSubmit. `pasting` reaches the log before the paste starts, so
  /// a restart never pastes a message that may have arrived. `delivered`
  /// follows only a paste that succeeded. A failed paste records `requeued`
  /// and puts the message back at the front of the session's queue. When a
  /// host did not say whether the paste ran, the message goes back too, and
  /// `checkPasteOutcome` records the outcome. A paste
  /// also submits text that the user left in claude's prompt box, so a
  /// message waits at the front of the queue until the box shows empty. It also waits while `awaitsHeldText`.
  /// `notePromptBox` tells the user when no box shows for long.
  func paste(_ id: String, _ message: QueuedMessage) {
    let text = message.text
    let name = paneName(id, .claude)
    let parts = Attachments.split(text, folder: home.attachmentsFolder(id))
    let pastedAt = nowMs()
    let startsTurn = !SlashCommand.isBuiltIn(prompt: text)
    entries[id]?.inFlight = InFlight(pastedAt, startsTurn: startsTurn)
    entries[id]?.pastesOpen += 1
    let site = try? site(of: id)
    let terminals = try? site?.terminals()
    let onHost = site?.hostName != nil
    let readsPromptBox = adapter(of: id).features.contains(.promptBox)
    let canShowDialog = entries[id]?.facts.launchCanShowAccountDialog(onHost: onHost) == true
    let launch = entries[id]?.facts.lastLaunch
    work.async(on: pasteQueue) { [self] in
      // Each exit below queues its own block first, so a message that goes back is in `pending` before this runs.
      defer { work.async(on: queue) { self.entries[id]?.pastesOpen -= 1 } }
      waitAtGate("hold-paste")
      let screen = readsPromptBox ? try? site?.screen(name, colors: true) : nil
      guard let terminals, !queue.sync(execute: { awaitsHeldText(id, now: nowMs()) }),
        !readsPromptBox || screen.map({ ClaudeScreen.takesPaste($0, canShowAccountDialog: canShowDialog) }) == true
      else {
        let box = screen.map(ClaudeScreen.promptBoxState)
        work.async(on: queue) { [self] in
          guard requeue(id, message, after: 2) else { return }
          if entries[id]?.heldText != text {
            logLine("holds a message for \(id) until claude's prompt box shows empty")
            entries[id]?.heldText = text
          }
          notePromptBox(id, box, launch: launch, now: nowMs())
        }
        return
      }
      // claude can finish the turn before the paste returns. A test can make the gate after that turn. The paste reads
      // the gate before it records `pasting`, which keeps that gate from holding it.
      let holdsDelivered = gateIsClosed("hold-delivered")
      guard let message = settledForPaste(id, message, pastedAt: pastedAt),
        let pasting = queue.sync(execute: { startPaste(id, message) })
      else { return }
      do {
        try terminals.paste(
          name, parts?.text ?? text, attachments: parts?.paths,
          mark: onHost ? UnansweredPaste.mark(pasting) : nil)
        if holdsDelivered { waitAtGate("hold-delivered") }
        work.async(on: queue) { self.notePasted(id, message, pastedAt: pastedAt) }
      } catch let error as TerminalHost.NoAnswer {
        logLine("can't tell whether \(id) got a message: \(error)")
        work.async(on: queue) { self.noteUnansweredPaste(id, message, pasting: pasting, pastedAt: pastedAt) }
      } catch {
        logLine("can't paste into \(id): \(error)")
        work.async(on: queue) { self.noteFailedPaste(id, message) }
      }
    }
  }

  /// Records `delivered` for the message of the paste that started at `pastedAt`. `ownPastes` is how many of the open
  /// pastes are the message's own.
  func notePasted(_ id: String, _ message: QueuedMessage, pastedAt: Int64, ownPastes: Int = 1) {
    record(id, "delivered", .object(message.eventData))
    // A paste that began before the last launch can have gone to an earlier claude, so it doesn't end the delay of
    // another message that waits or that is in a paste of its own.
    if let e = entries[id], e.pasteBeganSinceLaunch || (e.pending.isEmpty && e.pastesOpen <= ownPastes) {
      endFailedStarts(id)
    }
    // Claude Code runs a built-in command without a turn. No UserPromptSubmit clears its paste.
    // A `/clear` or `/compact` can move the window with its SessionStart first, so this compares `sent`.
    if SlashCommand.isBuiltIn(prompt: message.text) { endFlight(id, of: pastedAt) }
  }

  /// Ends the delay of failed starts, because the claude of the last launch works.
  private func endFailedStarts(_ id: String) {
    entries[id]?.relaunchFailure = nil
    entries[id]?.launchedForMessage = false
  }

  /// Puts the message of a paste that tmux failed back in the queue and records `requeued`.
  func noteFailedPaste(_ id: String, _ message: QueuedMessage) {
    requeue(id, message)
    entries[id]?.pasteFailed = true
    record(id, "requeued", .object(message.eventData))
  }

  /// Puts the message back at the front of the session's queue and tries again after `delay` seconds. It drops a
  /// message whose `sent` event the log lacks and returns false, because the tick starts a stopped agent for a queued
  /// message. A store that can't answer keeps the message.
  @discardableResult
  func requeue(_ id: String, _ message: QueuedMessage, after delay: Double = 1) -> Bool {
    entries[id]?.inFlight = nil
    guard (try? logHoldsSent(id, message)) ?? true else {
      logLine("drops a message for \(id), because the log lacks its sent event")
      return false
    }
    entries[id]?.pending.insert(message, at: 0)
    deliverPending(id, after: delay)
    return true
  }

  /// Whether the log holds the message's `sent` event, or the message names none. A rolled-back transaction can leave
  /// a message without its `sent` event, and SQLite can give the event's id to a later row, so the check also compares
  /// the session, the time, the kind, and the text.
  private func logHoldsSent(_ id: String, _ message: QueuedMessage) throws -> Bool {
    guard let sent = message.sent else { return true }
    guard let row = try store.event(id: sent.id) else { return false }
    return row.session == id && row.t == sent.t && row.kind == "sent" && row.data["text"] == sent.data["text"]
  }

  /// Checks that the log holds the message's `sent` event, then records
  /// `pasting` with the transcript's path and size, so that a restart looks
  /// for the message only in what claude wrote after it. It returns the
  /// `pasting` event. It returns nil and drops the message when the log lacks
  /// the `sent` event. It returns nil and requeues the message when the store
  /// fails, or when the session's host did not answer the read of the
  /// transcript's size.
  func startPaste(_ id: String, _ message: QueuedMessage) -> Event? {
    entries[id]?.heldText = nil
    notePromptBoxShown(id)
    // The removal job can take the session after `deliverPending` let the paste start.
    // A pause that came after the paste was queued keeps the message for the resume.
    // The tick can open the account card after `deliverPending` let the paste start, and Enter would answer its
    // dialog.
    // Claude can stop after `deliverPending` let the paste start. tmux refuses a paste into a dead pane, and a failed
    // paste keeps `noteEarlyExit` from starting claude again.
    if removalRefusal(id) != nil || entries[id]?.session.messageHold != nil
      || entries[id].map(accountDialogHoldsPaste) == true || claudeState(id) == .stopped
    {
      requeue(id, message)
      return nil
    }
    var data = message.eventData
    do {
      // A restart looks for the message after this size, so a size that a host did not answer must not
      // read as a missing transcript.
      if let found = try transcriptSize(id) {
        data["transcript"] = .string(found.path)
        data["transcript_bytes"] = .number(Double(found.size))
      }
      // `chat-log` finds a run's prompt from the last `pasting` that names its `sent` event.
      if let conversation = entries[id]?.session.claudeSessionId { data["conversation"] = .string(conversation) }
      guard try logHoldsSent(id, message) else {
        logLine("drops a message for \(id), because the log lacks its sent event")
        entries[id]?.inFlight = nil
        return nil
      }
      let pasting = try recordStored(id, "pasting", .object(data))
      entries[id]?.pasteBeganSinceLaunch = true
      // The agent runs, so the tick's own trigger is stale. It outlives a start that ran and reported an error, and it
      // would send this message to a second agent. A resume's trigger stays, because the resume can come before the
      // old agent stops.
      if entries[id]?.resumeLaunch == .pending { entries[id]?.resumeLaunch = nil }
      if message.runHere { armSkillBypass(id, message.text) }
      return pasting
    } catch {
      logLine("can't start a paste into \(id): \(error)")
      requeue(id, message)
      return nil
    }
  }

  /// The session's transcript and its size in bytes, or nil when the session or its transcript is missing. It
  /// throws when the session's host did not answer the read.
  func transcriptSize(_ id: String) throws -> (path: String, size: UInt64)? {
    guard let session = entries[id]?.session else { return nil }
    let named = entries[id]?.facts.transcriptPath
    return try site(for: session).confirmed("the transcript size of \(id)") {
      guard let transcript = (try? transcriptFile(session, named: named, on: $0)) ?? nil, let size = transcript.size
      else { return nil }
      return (transcript.path, size)
    }
  }

  /// Waits while the gate file exists in the home. Only a test instance has
  /// gates, and they run on the paste queue, the removal queue, or the sweep
  /// queue, never on the state queue.
  func waitAtGate(_ gate: String) {
    while gateIsClosed(gate) { usleep(50_000) }
  }

  /// Whether the gate file exists in the home of a test instance.
  func gateIsClosed(_ gate: String) -> Bool {
    config.testClock && FileManager.default.fileExists(atPath: "\(home.path)/\(gate)")
  }

  /// Defers the session's held questions just before the signal goes out, so that their cards stay. A stop that sends
  /// no signal defers none, as when `HostReadLimit.request` passed first.
  func stop(_ id: String, reason: String) throws {
    try requireRead(id)
    guard case .running(let pid) = claudeState(id) else { throw APIError("\(id) is not running") }
    // A request that covers several sessions can use up its limit on a host and then stop a claude on this Mac.
    if entries[id]?.session.host != nil { try HostReadLimit.request?.requireTimeToSend() }
    try stopClaude(id, pid) { deferQuestions(id) }
    record(id, "stopped", ["reason": .string(reason), "pid": .number(Double(pid))])
  }

  /// Stops the claude of each session that `pick` returns on the state queue.
  /// Then it waits off the queue up to `stopWaitSeconds` for the Claude pane of each such
  /// session on this Mac to die. `claudeState` reads a session as stopped only
  /// once its pane is dead, so a request that follows sees each such claude
  /// stopped, unless the pane outlived the wait. A session on a host gets no
  /// wait, because each check of its pane runs a command over ssh. Returns
  /// the picked sessions.
  @discardableResult
  func stopAndWait(
    _ request: Request, origin: RequestOrigin, reason: String, _ pick: () throws -> [String]
  ) throws -> [String] {
    var picked: [String] = []
    var panes: [String] = []
    try prepared(request, origin: origin) {
      picked = try pick()
      for id in picked {
        try stop(id, reason: reason)
        if entries[id]?.session.host == nil { panes.append(paneName(id, .claude)) }
      }
    }
    if !panes.isEmpty {
      let terminals = mac.terminals()
      poll(seconds: config.stopWaitSeconds) { panes.allSatisfy { terminals.isDead($0) != false } }
    }
    // The caller can delete a worktree as soon as this returns. The caller also waits for this read, so it gets less
    // time than the poll's.
    for id in picked { readWorktreeHead(id, gitSeconds: 5) }
    return picked
  }

  /// Stops claude, removes the worktree when asked, then closes the panes and
  /// forgets the session. A removal that asked for the worktree first checks
  /// that nothing is lost, and refuses before it stops anything. `branch`
  /// also deletes the local branch, and needs `worktree`. `remote_branch`
  /// also deletes the branch on its remote, and needs `branch`. git runs off
  /// the state queue, because removing a worktree with large ignored folders
  /// can take a while. A removal of the worktree closes the panes first, and
  /// runs the checks again once `finishPaneStop` returns. A refusal there, or
  /// a failed removal, leaves the session. A store that can't delete the
  /// session's record also refuses the removal before anything stops. After
  /// the worktree is gone, the session is forgotten whatever happens to the
  /// branch, because its folder is missing. The branch is checked again at
  /// that point. A failed check or delete keeps
  /// the branch and throws after the session is forgotten. The conversation's
  /// transcript stays in the account's projects folder, because Claude Code has
  /// no command that archives a local session. When the session's folder is
  /// gone, sbd skips the uncommitted-file check but still refuses a locked
  /// worktree and commits on the worktree's HEAD that are on no pushed branch.
  /// It removes that worktree's record from git and no other. The branch
  /// checks read the branch from the main repo, because the worktree is gone.
  /// The remote branch is deleted only after the local branch is, and only when
  /// it is at the merged PR's head. A remote branch at another commit stays and
  /// the call throws. Without a merged PR for the branch, the remote branch is
  /// left alone and the call succeeds. The call refuses a session with an open to-do
  /// before anything stops, unless `resolve` names each open to-do. A to-do
  /// that arrives later keeps the session, even after its worktree is gone.
  /// For a session on a host, rm waits for the host, then runs every check and
  /// git command there on one connection, and refuses before the next command
  /// once one got no answer. It refuses while sbd can't read the session's
  /// claude there, and it closes the host's panes from the host's answers
  /// before it forgets the session. A session whose host config.json no longer
  /// lists is forgotten only when its claude stopped on record.
  /// A removal of the worktree refuses a caller inside a session on this Mac before anything stops, as
  /// `beginPaneStop` describes. It refuses a session that the removal job holds, or that another `rm` or
  /// `cleanup` is removing. With `whileIdle`, it throws `NotIdleError` instead of stopping a turn that runs, a
  /// message on its way, or a paused session when the stop would begin. A message that sbd takes before that keeps the
  /// session. sbd refuses one that would start claude or resume a paused session, because `removing` holds the session.
  /// From then on, and from the start without `whileIdle`, sbd refuses each message for the session. A removal that
  /// keeps the worktree stops the session's own processes, as `sweepLeftovers` describes, before it returns.
  /// With `only_saved_files`, the user saw that the worktree is gone, so it refuses once something is at its path.
  /// With `handsOff`, a work session that asks to remove itself and its worktree goes through `handOffRemoval`.
  func remove(_ args: JSON, caller: Caller, whileIdle: Bool = false, handsOff: Bool = false) throws -> JSON {
    let resolving = try resolveArgument(args)
    let removesWorktree = args["worktree"]?.bool == true
    let removesBranch = args["branch"]?.bool == true
    let removesRemoteBranch = args["remote_branch"]?.bool == true
    guard removesWorktree || !removesBranch else {
      throw APIError("A branch checked out in a worktree can't be deleted. Remove the worktree too.")
    }
    guard removesBranch || !removesRemoteBranch else {
      throw APIError("The remote branch can't be deleted without the local branch. Delete the local branch too.")
    }
    let flags =
      (removesWorktree ? ["--worktree"] : []) + (removesBranch ? ["--delete-branch"] : [])
      + (removesRemoteBranch ? ["--delete-remote-branch"] : [])
    let ancestry = try caller.removalAncestry(worktree: removesWorktree)
    do {
      let (id, prompts) = try queue.sync {
        let id = try lookup(args)
        if entries[id]?.session.kind.isUserConversation == true { try requireUser(args, Self.conversationEndRefusal) }
        if let refusal = beingDeletedRefusal(id) ?? trashRefusal(id) { throw refusal }
        if args["only_saved_files"]?.bool == true, let session = entries[id]?.session, linkStatus(session.cwd) != nil {
          throw APIError(
            "The worktree of \(session.mention) is back at \(session.cwd), so sbd deleted nothing. Remove the session again to see what goes with it"
          )
        }
        // A session that `rm` can't delete now still takes messages, such as the one that a finished merge sends.
        if let refusal = busyRefusal(id) { throw refusal }
        removing.insert(id)
        if !whileIdle { forgetting.insert(id) }
        return (id, beginRemovalRequest(id))
      }
      defer {
        queue.sync {
          removing.remove(id)
          forgetting.remove(id)
        }
      }
      if handsOff, removesWorktree, let ancestry,
        let answer = try handOffRemoval(
          id, .init(branch: removesBranch, remoteBranch: removesRemoteBranch, prompts: prompts), resolving: resolving,
          ancestry: ancestry)
      {
        return answer
      }
      let released = try removeAtSite(
        id, worktree: removesWorktree, branch: removesBranch, remoteBranch: removesRemoteBranch,
        resolving: resolving, caller: ancestry, stopRefusal: whileIdle ? notIdle : nil, by: .rm
      ) { check, stopped, site in
        try releaseFiles(
          check.session, repo: stopped.repo, branch: stopped.branch, supacode: stopped.supacode, pr: stopped.pr,
          branchName: stopped.branchName, tracked: check.tracked, folderGone: check.folderGone,
          remoteBranch: check.remoteTarget, at: site)
      }
      if let kept = released.keptMessage(queue.sync { mention(id) }, remoteBranch: removesRemoteBranch) {
        throw APIError(kept)
      }
      var answer: [String: JSON] = [
        "removed": .string(id), "worktree_removed": .bool(released.worktree),
        "branch_removed": .bool(released.branch), "remote_branch_removed": .bool(released.remoteBranch),
      ]
      if let box = released.box { answer["box"] = .string(box) }
      if let saved = savedFilesNote(id) { answer["saved_files"] = .string(saved) }
      return .object(answer)
    } catch var error as OpenTodoError {
      error.flags = flags
      throw error
    }
  }

  /// What `checkRemoval` returns: the repo, the branch to delete with its tip, whether Supacode locked the
  /// worktree, the PR as `provenPR` finds it, and the branch whose remote branch goes.
  typealias ReleaseTargets = (
    repo: String?, branch: (name: String, tip: String)?, supacode: Bool, pr: PullRequest?, branchName: String?
  )

  /// The command whose run inside a session `rm` refuses when the session's worktree would go.
  static let removalCommand = "sb rm --worktree"

  /// Runs `rm`'s phases on the session and returns what `release` removed and kept. A session whose host
  /// config.json no longer lists goes through `removeFromUnlistedHost`, which removes no file. For any other
  /// session, sbd waits for the session's site, then runs `checkBeforeRemoval`, `stopAndCheckAgain`, and
  /// `release` in one scope of the site, so on a host every check and git command runs on one connection, and the
  /// scope's machine refuses each command once one got no answer. `release` gets the scope's site. Then
  /// `forgetRemoved` forgets the session. For the job, `forgetRemoved` also stores a removal notice for a branch or
  /// remote branch that stayed. `stopRefusal` goes to `stopAndCheckAgain`. A removal that keeps the worktree then runs
  /// `sweepLeftovers`, unless `caller` is nil because sbd doesn't know which processes sent the request. It runs off
  /// the state queue.
  func removeAtSite(
    _ id: String, worktree: Bool, branch: Bool, remoteBranch: Bool, resolving: Set<String>, caller: Set<Int>?,
    stopRefusal: ((Entry) -> NotIdleError?)? = nil, by runner: RemovalRunner,
    release: (RemovalSubject, ReleaseTargets, any SessionSite) throws -> ReleasedFiles
  ) throws -> ReleasedFiles {
    let entry = try removalEntry(id, resolving: resolving, for: runner)
    let keptBox: String?
    switch try removeBox(entry, resolving: resolving, for: runner, worktree: worktree) {
    case .removed(let released): return released
    case .continues(let kept): keptBox = kept
    }
    let site = self.site(for: entry.session)
    if site is UnlistedSite {
      _ = try removeFromUnlistedHost(
        entry.session, resolving: resolving, for: runner, worktree: worktree, mayRunClaude: entry.mayRunClaude,
        notice: runner == .job ? keptBox : nil, site: site)
      return ReleasedFiles(worktree: false, box: keptBox)
    }
    return try withSiteUse(site) {
      try awaitSite(site)
      var kept: PaneStop?
      var released = try releaseInScope("the removal of \(entry.session.mention)", at: site) { scope in
        let check = try checkBeforeRemoval(
          entry, worktree: worktree, branch: branch, remoteBranch: remoteBranch, at: scope.site)
        let stopped = try stopAndCheckAgain(
          check, worktree: worktree, branch: branch, resolving: resolving, for: runner, caller: caller,
          stopRefusal: stopRefusal, scope: scope)
        kept = stopped.kept
        return try release(check, stopped.targets, scope.site)
      }
      waitAtGate("hold-removal-forget")
      if let keptBox { released.box = keptBox }
      let stayed = [released.keptMessage(entry.session.mention, remoteBranch: remoteBranch), released.box].compactMap {
        $0
      }
      let notice = runner == .job && !stayed.isEmpty ? stayed.joined(separator: " ") : nil
      try forgetRemoved(
        entry.session, released, resolving: resolving, for: runner, withWorktree: worktree, notice: notice, at: site)
      if let kept { sweepLeftovers(of: entry.session, kept) }
      // The removal answers after PostHog answers the release of the session's claim.
      if entry.session.selfDrivingReport != nil { selfDrivingLinks?.waitForQueue() }
      return released
    }
  }

  /// Runs `body` in one scope of the site, as `SessionSite.scoped` says, and returns what `body` released. When
  /// the scope's final check fails after `body` removed the worktree, it logs the error and returns the release,
  /// because the worktree is gone. Each step after the worktree's removal keeps its own error in the release.
  func releaseInScope(
    _ what: String, at site: any SessionSite, _ body: (SiteScope) throws -> ReleasedFiles
  ) throws -> ReleasedFiles {
    var released: ReleasedFiles?
    do {
      return try site.scoped(what) { scope in
        let result = try body(scope)
        released = result
        return result
      }
    } catch {
      guard let released, released.worktree else { throw error }
      logLine("\(what): \(error)")
      return released
    }
  }

  /// What `removalEntry` and `checkBeforeRemoval` read, for the phases that follow them.
  struct RemovalSubject {
    var session: Session
    var pr: PullRequest?
    var sharedWith: String?
    /// Whether the session's claude may still run, as `mayRunClaude` says.
    var mayRunClaude: Bool
    var folderGone = false
    /// The remote branch that `releaseFiles` deletes, or nil when it stays.
    var remoteTarget: RemoteTarget?
    /// The branch that the worktree has checked out and the remote that it tracks, which `releaseWorktree` records.
    /// It is nil when sbd couldn't read them.
    var tracked: RemoteTarget?
  }

  /// A branch whose remote branch `rm` deletes, the checkout that git runs in, and the remote that the branch tracks.
  /// `remote` is nil when sbd can't read which remote that is.
  typealias RemoteTarget = (repo: String, remote: String?, branch: String)

  /// `rm`'s first phase. It refuses a session that is starting or merging,
  /// or that has an open to-do that `resolving` doesn't name. It runs off the
  /// state queue.
  func removalEntry(_ id: String, resolving: Set<String>, for runner: RemovalRunner) throws -> RemovalSubject {
    try queue.sync {
      guard let entry = entries[id] else { throw APIError("no session \(id)") }
      // The start would otherwise leave its new worktree behind.
      if let refusal = busyRefusal(id) { throw refusal }
      // `forgetSession` checks again, because a wait can land on the operator while its panes stop.
      try refuseOperatorRemoval(id)
      try refuseConversationRemoval(id)
      try checkTodos(id, resolving: removalResolving(id, resolving, for: runner))
      return RemovalSubject(
        session: entry.session, pr: entry.facts.pr, sharedWith: sharedSession(entry.session),
        mayRunClaude: mayRunClaude(entry))
    }
  }

  /// `rm`'s checks at the session's site: it runs `checkRemoval`. It reads the
  /// remote that the worktree's branch tracks before anything stops,
  /// because the branch's git config goes with the branch, and the worktree's
  /// own config goes with the worktree. A removal that keeps the remote branch
  /// goes on without `tracked` when that read fails. Only a removal of
  /// the worktree reads whether the folder is gone, so a plain rm asks a host
  /// nothing about the folder. It runs off the state queue.
  func checkBeforeRemoval(
    _ entry: RemovalSubject, worktree: Bool, branch: Bool, remoteBranch: Bool, at site: any SessionSite
  ) throws -> RemovalSubject {
    var check = entry
    let session = entry.session
    check.folderGone = worktree ? try folderIsGone(session.cwd, at: site) : false
    let checked = try checkRemoval(
      session, pr: entry.pr, sharedWith: entry.sharedWith, folderGone: check.folderGone, worktree: worktree,
      branch: branch, at: site)
    guard worktree else { return check }
    if remoteBranch {
      check.remoteTarget = try remoteTarget(checked, of: session, folderGone: check.folderGone, at: site)
      check.tracked = check.remoteTarget
    } else {
      check.tracked = try? remoteTarget(checked, of: session, folderGone: check.folderGone, at: site)
    }
    return check
  }

  /// The remote branch that goes with the checked removal. A local branch that is already gone still has one. git in
  /// the session's folder names the remote that the branch tracks, because a worktree can have its own git config.
  /// With the folder gone, the remote is the one that sbd recorded for the branch as it removed the worktree. It is
  /// nil when that record holds another branch or no remote that sbd could read. Only without a record, or with a
  /// record that has no `remote` key, the repo's config names the remote. That config can't show what the worktree's
  /// own config held, so the remote is then nil when the repo keeps config per worktree.
  func remoteTarget(
    _ checked: ReleaseTargets, of session: Session, folderGone: Bool, at site: any SessionSite
  ) throws -> RemoteTarget? {
    guard let repo = checked.repo, let name = checked.branchName else { return nil }
    guard folderGone else { return (repo, try trackedRemote(session.cwd, name, at: site), name) }
    if let removed = removedBranch(session) {
      guard removed.name == name else { return (repo, nil, name) }
      if let remote = removed.remote { return (repo, remote.string, name) }
    }
    let perWorktree = try runGit(repo, ["config", "--type=bool", "extensions.worktreeConfig"], at: site)
    guard perWorktree.stdout.trimmingCharacters(in: .whitespacesAndNewlines) != "true" else { return (repo, nil, name) }
    return (repo, try trackedRemote(repo, name, at: site), name)
  }

  /// The branch that the session's worktree had checked out when sbd removed the worktree, and what sbd recorded of
  /// the remote that the branch tracked. `name` is nil when sbd couldn't read the branch. `remote` is nil when the
  /// event has no `remote` key, and `.null` when sbd couldn't read the remote or `remoteRecord` refused to store it.
  /// It returns nil when the event log holds no removal of the session's folder, or when the poller read another
  /// branch from the folder after it. It runs off the state queue.
  func removedBranch(_ session: Session) -> (name: String?, remote: JSON?)? {
    queue.sync {
      guard
        let last = try? store.events(
          session: session.id, kinds: ["cleanup", Self.worktreeRemovedEvent, Self.doneWorktreeRemovedEvent, "branch"],
          limit: 1, newest: true
        ).last,
        last.kind != "branch", last.data["worktree"]?.string == session.cwd
      else { return nil }
      return (last.data["branch"]?.string.flatMap { $0.isEmpty ? nil : $0 }, last.data["remote"])
    }
  }

  /// The event that records the branch of a worktree that sbd removed, so a removal that stopped after it can finish.
  private static let worktreeRemovedEvent = "worktree-removed"

  /// The event that records the removal of the worktree of a session that was marked Done. It isn't `worktree-removed`,
  /// because a later delete that stops partway stores that event without the folder access and the deleted paths, and a
  /// resume would then read that one.
  static let doneWorktreeRemovedEvent = "done-worktree-removed"

  /// The data of a `worktree-removed` event. `branch` is null when sbd couldn't read the branch. `remote` is null
  /// unless `tracked` holds a remote for that branch that `remoteRecord` stores.
  static func removalRecord(worktree: String, branch: String?, tracked: RemoteTarget?) -> JSON {
    let remote = tracked.flatMap { $0.branch == branch ? $0.remote : nil }
    return [
      "worktree": .string(worktree), "branch": branch.map(JSON.string) ?? .null, "remote": remoteRecord(remote),
    ]
  }

  /// The `remote` of an event. A remote that is a URL can hold a token, so the event stores null for it. git allows
  /// no colon in a remote's name.
  static func remoteRecord(_ remote: String?) -> JSON {
    remote.flatMap { $0.contains(":") ? nil : .string($0) } ?? .null
  }

  /// `rm`'s second phase, after `checkRemoval`. It closes the panes and waits
  /// for their processes as `stopPanes` describes
  /// when `worktree` is set, and otherwise stops claude as
  /// `stopForRemoval(_:at:)` says. It first refuses a session that changed
  /// since the checks, whose record the store can't delete, or whose scope's
  /// check fails. It throws the error that `stopRefusal` returns for the
  /// session when the stop would begin. It returns what `checkRemoval`
  /// returns when it runs again after the stop, and what `stopForRemoval`
  /// returns. It runs off the state queue.
  func stopAndCheckAgain(
    _ check: RemovalSubject, worktree: Bool, branch: Bool, resolving: Set<String>, for runner: RemovalRunner,
    caller: Set<Int>?, stopRefusal: ((Entry) -> NotIdleError?)? = nil, scope: SiteScope
  ) throws -> (targets: ReleaseTargets, kept: PaneStop?) {
    let session = check.session
    func requireUnchanged() throws {
      guard entries[session.id]?.session.cwd == session.cwd, !starting.contains(session.id),
        !merging.contains(session.id)
      else {
        throw APIError("\(session.mention) changed while it was being removed")
      }
      // A record that can't be deleted after the worktree is gone would list the session with its folder missing.
      try store.checkDeletable(
        session: removal(session.id, resolving: removalResolving(session.id, resolving, for: runner)))
    }
    func requireStoppable() throws {
      if let e = entries[session.id], let refusal = stopRefusal?(e) { throw refusal }
      // The removal job refuses messages itself, as `removalRefusal` says.
      if runner == .rm { forgetting.insert(session.id) }
    }
    var kept: PaneStop?
    if worktree {
      // The processes that queued a removal don't wait inside this call, so the job makes no inside check.
      try stopPanes(
        of: session, in: scope, ancestry: runner == .rm ? caller : nil, queuedBy: caller ?? [],
        command: Self.removalCommand, again: runner.again, cancelRunsFirst: true, beforeInstall: requireUnchanged,
        afterInstall: requireStoppable)
    } else {
      kept = try beginStop(
        of: session, in: scope, beforeInstall: requireUnchanged, afterInstall: requireStoppable
      ) {
        // A run that sbd started is below no pane, so no pane stop reaches it.
        cancelRuns(of: session.id)
        return try stopForRemoval(session, caller: caller, at: site(for: session))
      }
    }
    let targets = try checkRemoval(
      session, pr: check.pr, sharedWith: check.sharedWith, folderGone: check.folderGone, worktree: worktree,
      branch: branch, at: scope.site)
    return (targets, kept)
  }

  /// What `releaseFiles` removed, and the error that kept each branch that stayed.
  struct ReleasedFiles {
    var worktree: Bool
    var branch = false
    var remoteBranch = false
    var keptBranch: (name: String, error: any Error)?
    var keptRemoteBranch: (any Error)?
    /// What the removal did with the session's per-session box, as one line for the user, or nil.
    var box: String?

    /// The sentence that names the branch or remote branch that stayed after
    /// the session's removal, or nil when none stayed. `mention` names the
    /// session. `remoteBranch` says whether the removal asked for the remote
    /// branch.
    func keptMessage(_ mention: String, remoteBranch: Bool) -> String? {
      if let kept = keptBranch {
        let remote = remoteBranch ? " It also kept the remote branch." : ""
        return "Removed \(mention) and its worktree, and kept \(kept.name): \(kept.error)\(remote)"
      }
      return keptRemoteBranch.map {
        "Removed \(mention), its worktree, and its local branch, and kept the remote branch: \($0)"
      }
    }
  }

  /// `rm`'s third phase: removes the worktree's folder and record when
  /// `repo` is set, then the branch, then the remote branch of
  /// `remoteBranch`. A failed worktree removal throws. A failed branch check
  /// or delete keeps the branch, keeps the remote branch, and is returned.
  /// The remote branch goes only once the local branch is gone and only with
  /// a merged PR for it. git runs at `site`. It runs off the state queue.
  func releaseFiles(
    _ session: Session, repo: String?, branch: (name: String, tip: String)?, supacode: Bool, pr: PullRequest?,
    branchName: String?, tracked: RemoteTarget?, folderGone: Bool, remoteBranch remoteTarget: RemoteTarget?,
    at site: any SessionSite
  ) throws -> ReleasedFiles {
    if let repo {
      try releaseWorktree(
        session, repo: repo, branchName: branchName, tracked: tracked, folderGone: folderGone, at: site)
    }
    return releaseBranches(
      session, repo: repo, branch: branch, supacode: supacode, pr: pr, remoteBranch: remoteTarget, at: site)
  }

  /// Removes the worktree's folder and record. With `folderGone`, it removes
  /// only the record, and nothing when git no longer lists the worktree.
  /// Then, in every case, it stores the `removalRecord` of `branchName`, the branch that the worktree had
  /// checked out, and `tracked`. `removedBranch` reads it.
  func releaseWorktree(
    _ session: Session, repo: String, branchName: String?, tracked: RemoteTarget?, folderGone: Bool,
    at site: any SessionSite
  ) throws {
    // Prune would also drop the records of other worktrees whose folders are missing. Git can't resolve a missing
    // folder's path through a symlink, so it gets the path that it lists for the worktree.
    let listed = folderGone ? try worktreeEntry(repo, holding: session.cwd, at: site)?.path : session.cwd
    if let listed { try removeWorktree(repo, listed, at: site) }
    // The branch's config goes with the branch, so a later delete can read the remote only here.
    let removed = Self.removalRecord(worktree: session.cwd, branch: branchName, tracked: tracked)
    queue.sync { _ = record(session.id, Self.worktreeRemovedEvent, removed) }
  }

  /// The branch and remote-branch half of `releaseFiles`, after the worktree is gone.
  func releaseBranches(
    _ session: Session, repo: String?, branch: (name: String, tip: String)?, supacode: Bool, pr: PullRequest?,
    remoteBranch remoteTarget: RemoteTarget?, at site: any SessionSite
  ) -> ReleasedFiles {
    var released = ReleasedFiles(worktree: repo != nil)
    if let repo, let branch {
      do {
        if supacode {
          released.branch = try deleteBranchInMain(repo, branch, at: site)
        } else {
          try deleteMergedBranch(repo, branch, pr: pr, at: site)
          released.branch = true
        }
      } catch {
        released.keptBranch = (branch.name, error)
      }
    }
    if let target = remoteTarget, released.keptBranch == nil, let merged = Self.mergedPR(pr, of: target.branch) {
      do {
        if try !branchExists(target.repo, target.branch, at: site) {
          guard let remote = target.remote else {
            throw APIError(
              "\(session.cwd) is gone, and sbd can't tell which remote \(target.branch) tracked. Keep the remote branch."
            )
          }
          released.remoteBranch = try deleteRemoteBranch(target.repo, remote, target.branch, pr: merged, at: site)
        }
      } catch {
        released.keptRemoteBranch = error
      }
    }
    return released
  }

  /// `rm`'s last phase: forgets the session, closes its panes, detaches its
  /// plans, and deletes its launcher folder at `site`. It refuses a session
  /// that changed since the checks. A to-do that arrived since the checks
  /// keeps the session, and its error names what `releaseFiles` removed and
  /// kept. A host's panes closed in `stopAndCheckAgain`, from answers of the host.
  /// It stores `notice` as a removal notice in the same state-queue step that
  /// forgets the session, so a client that sees the session gone can read it.
  func forgetRemoved(
    _ session: Session, _ released: ReleasedFiles, resolving: Set<String>, for runner: RemovalRunner,
    withWorktree: Bool, notice: String?, at site: any SessionSite
  ) throws {
    try queue.sync {
      // A follow-up can start between the two steps.
      guard !starting.contains(session.id), !merging.contains(session.id),
        entries[session.id]?.session.cwd == session.cwd
      else {
        throw APIError("\(session.mention) changed while it was being removed")
      }
      // A to-do can arrive while the panes stop. The record stays. The refusal names what rm already removed.
      let removed = [
        released.worktree ? "the worktree" : nil, released.branch ? "the local branch" : nil,
        released.remoteBranch ? "the remote branch" : nil,
      ].compactMap { $0 }
      let kept =
        removed.isEmpty
        ? "Kept \(session.mention)" : "Removed \(englishList(removed)) of \(session.mention) and kept the session"
      var stayed = ""
      if let keptBranch = released.keptBranch {
        stayed = " It kept \(keptBranch.name): \(keptBranch.error)"
      } else if let remoteError = released.keptRemoteBranch {
        stayed = " It kept the remote branch: \(remoteError)"
      }
      let terminals = session.host == nil ? try site.terminals() : nil
      do {
        try forgetSession(
          session.id, resolving: removalResolving(session.id, resolving, for: runner), withWorktree: withWorktree)
      } catch var error as OpenTodoError {
        error.kept = kept
        error.stayed = stayed
        throw error
      } catch let error where !removed.isEmpty {
        throw APIError("\(kept): \(error)\(stayed)")
      }
      storeRemovalNotice(session, notice)
      terminals?.kill(paneName(session.id, .claude))
      terminals?.kill(paneName(session.id, .shell))
      try detachPlans { $0.session == session.id }
    }
    removeSessionFolder(session.id, at: site)
  }

  /// Stores `notice` as a removal notice of the session, and logs it. A removal calls it in the state-queue step that
  /// forgets the session, so a client that sees the session gone can read the notice. It runs on the state queue.
  func storeRemovalNotice(_ session: Session, _ notice: String?) {
    guard let notice else { return }
    logLine(notice)
    logFailure("can't record the removal notice for \(session.id)") {
      try store.addRemovalNotice(session: session.id, name: session.name, message: notice)
    }
  }

  /// The checks that `rm` makes before it stops anything. Returns the repo
  /// when `worktree` is set, and with `branch` the branch to delete and its
  /// tip. The branch is nil when the folder and the branch are both gone, and
  /// when Supacode locked the worktree and origin/main doesn't contain the tip.
  /// `supacode` is true when Supacode locked the worktree. `branchName` names the branch that the worktree has checked
  /// out, even when it is already gone. Without `branch`, it is nil when git can't name that branch, and the checks
  /// go on.
  /// The checks run git and read the folder at `site`. They count the PR only as
  /// `provenPR` finds it, and return that PR for the steps after them.
  func checkRemoval(
    _ session: Session, pr: PullRequest?, sharedWith: String?, folderGone: Bool, worktree: Bool, branch: Bool,
    at site: any SessionSite
  ) throws -> ReleaseTargets {
    guard worktree else { return (nil, nil, false, pr, nil) }
    let pr = try provenPR(pr, of: session, in: folderGone ? session.repo ?? session.cwd : session.cwd, at: site)
    let merged = pr?.state == .merged
    if folderGone {
      let (repo, entry) = try checkGoneWorktree(session, mergedPR: merged, at: site)
      let name = goneBranch(entry, session)
      let checked = branch ? try checkGoneBranchIsMerged(repo, name, session, pr: pr, at: site) : nil
      return (repo, checked, false, pr, name)
    }
    let (repo, supacode) = try checkWorktreeIsLossless(
      session, mergedPR: merged, sharedWith: sharedWith, onlyBuildOutputIgnored: false, at: site)
    guard branch else { return (repo, nil, supacode, pr, (try? currentBranch(session.cwd, at: site))?.name) }
    let checked =
      supacode
      ? try supacodeBranch(session, pr: pr, at: site) : try checkBranchIsMerged(session, pr: pr, at: site)
    return (repo, checked, supacode, pr, checked?.name ?? session.branch)
  }

  /// The session's repo, or throws when sbd made no worktree for the session. When the repo folder is
  /// gone, because the session started from a linked worktree that was later removed, this returns the
  /// one known main checkout that still lists the session's worktree.
  func worktreeRepo(_ session: Session, at site: any SessionSite) throws -> String {
    guard let repo = session.repo else {
      throw APIError(
        "\(session.mention) runs in \(session.cwd), and sbd didn't make a worktree for it. Remove the session without the worktree instead."
      )
    }
    if site.machine.isFolder(repo) { return repo }
    let folders = queue.sync {
      entries.values.map(\.session).filter { $0.host == session.host }.flatMap { [$0.repo, $0.cwd].compactMap { $0 } }
    }
    var mains: [String] = []
    var seen: [String] = []
    for folder in folders
    where try site.machine.isFolder(folder) && !seen.contains(where: { try site.samePath($0, folder) }) {
      guard let listed = try? worktreeEntries(folder, at: site), let main = listed.first?.path else { continue }
      seen += listed.map(\.path)
      if try listed.contains(where: { try site.samePath($0.path, session.cwd) }) { mains.append(main) }
    }
    if mains.count == 1 { return mains[0] }
    if mains.count > 1 {
      throw APIError(
        "\(session.mention)'s repo \(repo) is gone, and \(mains.joined(separator: " and ")) both list its worktree."
      )
    }
    throw APIError(
      "\(session.mention)'s repo \(repo) is gone, and no known checkout lists \(session.cwd) as a worktree. Remove the session without the worktree instead."
    )
  }

  /// Returns the session's repo and the record that git keeps of the worktree, for a session whose folder is gone,
  /// or throws when sbd made no worktree for it, git keeps the worktree locked, or the worktree's HEAD has commits
  /// that are on no pushed branch. Removing the worktree's record drops the only ref to such commits.
  private func checkGoneWorktree(
    _ session: Session, mergedPR: Bool, at site: any SessionSite
  ) throws -> (repo: String, entry: WorktreeEntry?) {
    let repo = try worktreeRepo(session, at: site)
    guard let entry = try worktreeEntry(repo, holding: session.cwd, at: site) else { return (repo, nil) }
    if entry.locked { throw lockedError(session.cwd) }
    // git lists the zero OID when the worktree's HEAD names a ref that no longer exists. Commits made there
    // survive only in the worktree's reflog, which goes with its record, so they can't be checked.
    guard let head = entry.head, !head.allSatisfy({ $0 == "0" }) else {
      throw APIError(
        "git lists no commit at the HEAD of the gone worktree \(session.cwd), so its commits can't be checked.")
    }
    try requireNoUnpushedCommits(
      in: repo, at: head, mergedPR: mergedPR, subject: "\(session.cwd) is gone, and its HEAD", at: site)
    return (repo, entry)
  }

  /// Throws when `rev` has commits on no remote branch. With a merged PR, local branches count too, because a
  /// squash merge leaves the commits on no remote branch and `worktree remove` keeps the branch.
  private func requireNoUnpushedCommits(
    in dir: String, at rev: String, mergedPR: Bool, subject: String, at site: any SessionSite
  ) throws {
    let kept = mergedPR ? ["--remotes", "--branches"] : ["--remotes"]
    let unpushed = try gitOutput(dir, ["rev-list", "--count", rev, "--not"] + kept, at: site)
    guard unpushed == "0" else {
      throw APIError(
        "\(subject) has commits that are not on a pushed branch and not in a merged PR (\(unpushed)). Push them first."
      )
    }
  }

  /// `checkBranchIsMerged` for a session whose folder is gone, on the branch that `goneBranch` names. A branch that is
  /// already gone leaves nothing to delete, so it returns nil.
  private func checkGoneBranchIsMerged(
    _ repo: String, _ name: String?, _ session: Session, pr: PullRequest?, at site: any SessionSite
  ) throws -> (name: String, tip: String)? {
    guard let name, try branchExists(repo, name, at: site) else { return nil }
    try requireOwnOrMerged(name, of: session, pr: pr)
    let branch = (name: name, tip: try gitOutput(repo, ["rev-parse", "refs/heads/\(name)"], at: site))
    try recheckBranch(repo, branch.name, pr: pr, ignoring: session.cwd, at: site)
    return branch
  }

  /// The branch of a session whose folder is gone: the one that the worktree's `entry` lists. With no `entry`, it is
  /// the branch that sbd recorded as it removed the worktree, else the session's own. The branch that the poller last
  /// read is no evidence, because the folder can switch branches after the poll. It runs off the state queue.
  private func goneBranch(_ entry: WorktreeEntry?, _ session: Session) -> String? {
    if let entry { return entry.branch ?? session.branch }
    return removedBranch(session)?.name ?? session.branch
  }

  /// The remote that git in `dir` says the branch tracks, else origin. It throws when git didn't answer.
  func trackedRemote(_ dir: String, _ branch: String, at site: any SessionSite) throws -> String {
    let tracked: String?
    do {
      tracked = try gitOutput(dir, ["config", "branch.\(branch).remote"], at: site)
    } catch let unanswered as GitUnanswered {
      throw unanswered
    } catch {
      tracked = nil
    }
    return tracked.flatMap { $0.isEmpty ? nil : $0 } ?? "origin"
  }

  /// Deletes the branch from `remote` when the remote is the merged PR's repo, the PR's head branch is in that
  /// repo, and the remote's tip is the head of the merged PR. Returns false when the remote has no such branch.
  /// It throws when a URL that git pushes to, other than the one it read, still has the branch.
  /// The push names the tip it expects, so git refuses when the branch moved after the check.
  private func deleteRemoteBranch(
    _ repo: String, _ remote: String, _ branch: String, pr: PullRequest, at site: any SessionSite
  ) throws -> Bool {
    // `gitOutput` would quote `remote` in its error. `remote` can be a URL that holds a token.
    let listed = try listRemoteBranch(repo, remote, branch, at: site)
    guard listed.status == 0 else {
      throw APIError("git ls-remote can't read \(branch): \(Self.withoutURLs(listed.problem))")
    }
    guard let tip = listed.stdout.split(whereSeparator: \.isWhitespace).first.map(String.init) else {
      try requireGoneWherePushed(repo, remote, branch, pr: pr, at: site)
      return false
    }
    try requireRemoteBranchIsPRHead(repo, remote, branch, pr: pr, at: site)
    guard tip == pr.headSha else {
      throw APIError(
        "\(remote)/\(branch) is at \(tip.prefix(8)), not the merged PR's head \(pr.headSha.prefix(8)). Keep the remote branch."
      )
    }
    let pushed = try runGit(
      repo, ["push", remote, "--delete", "--force-with-lease=refs/heads/\(branch):\(tip)", branch], at: site,
      limit: .unlimited)
    guard pushed.status == 0 else {
      throw APIError("git push can't delete \(remote)/\(branch): \(Self.withoutURLs(pushed.problem))")
    }
    return true
  }

  /// git's message with each URL replaced, because a URL can hold a token.
  static func withoutURLs(_ message: String) -> String {
    message.replacing(#/[A-Za-z][A-Za-z0-9+.\-]*://[^\s'"]+/#, with: "<url>")
  }

  /// What `git ls-remote` prints for the branch at `remote`, which is a remote's name or a URL.
  func listRemoteBranch(
    _ repo: String, _ remote: String, _ branch: String, at site: any SessionSite, limit: GitLimit = .unlimited
  ) throws -> CommandResult {
    try runGit(repo, ["ls-remote", "--heads", remote, "refs/heads/\(branch)"], at: site, limit: limit)
  }

  /// Throws unless every URL that git pushes `remote` to is shown to have no such branch, after the URL that git
  /// reads showed none. A push URL that is the URL that git read, or names the same forge repo, needs no second read.
  /// The errors quote neither a URL nor git's output, because a URL can hold a token.
  private func requireGoneWherePushed(
    _ repo: String, _ remote: String, _ branch: String, pr: PullRequest, at site: any SessionSite
  ) throws {
    let elsewhere = ForgeRepo.pushedElsewhere(
      try contactedURLs(repo, remote, push: true, at: site),
      read: try contactedURLs(repo, remote, push: false, at: site).first, gitlabHosts: config.gitlab.hostSet)
    for url in elsewhere {
      let listed = try listRemoteBranch(repo, url, branch, at: site)
      if listed.status == 0, listed.stdout.allSatisfy(\.isWhitespace) { continue }
      try requireRemoteIsPRRepo(repo, remote, pr: pr, at: site)
      throw APIError(
        "the remote that \(branch) tracks pushes to a repo that may still have the branch. Keep the remote branch.")
    }
  }

  /// The checks of `deleteRemoteBranch` that contact no remote.
  private func requireRemoteBranchIsPRHead(
    _ repo: String, _ remote: String, _ branch: String, pr: PullRequest, at site: any SessionSite
  ) throws {
    try requireNotBase(branch, of: pr)
    try requireRemoteIsPRRepo(repo, remote, pr: pr, at: site)
    try requireHeadInRepo(pr)
  }

  /// Whether `rm` would delete the remote branch of the checked removal, by the checks that contact no remote.
  func mayDeleteRemoteBranch(
    _ checked: ReleaseTargets, of session: Session, folderGone: Bool, at site: any SessionSite
  ) throws -> Bool {
    guard let target = try remoteTarget(checked, of: session, folderGone: folderGone, at: site),
      let remote = target.remote, let pr = Self.mergedPR(checked.pr, of: target.branch)
    else { return false }
    do {
      try requireRemoteBranchIsPRHead(target.repo, remote, target.branch, pr: pr, at: site)
      return true
    } catch let unanswered as GitUnanswered {
      throw unanswered
    } catch {
      return false
    }
  }

  /// Returns the branch that the session's worktree has checked out and its tip, or throws unless the tip is
  /// the head of the session's merged PR. The branch is the session's own, or the merged PR's head when the
  /// folder switched to it, as `gh pr checkout` does. A branch with no merged PR may hold the only copy of the
  /// work. A commit made after the merge is in no PR.
  func checkBranchIsMerged(
    _ session: Session, pr: PullRequest?, at site: any SessionSite
  ) throws -> (name: String, tip: String) {
    let (branch, tip) = try currentBranch(session.cwd, at: site)
    try requireOwnOrMerged(branch, of: session, pr: pr)
    try requireTip(tip, of: branch, inMerged: try requireMergedPR(pr, of: branch))
    return (branch, tip)
  }

  /// Throws unless `branch`, which the session's worktree has checked out, is the session's own branch or the head
  /// of its merged PR. `requireMergedPR` refuses the same branches. This error also names the session's own branch.
  private func requireOwnOrMerged(_ branch: String, of session: Session, pr: PullRequest?) throws {
    guard branch != session.branch, Self.mergedPR(pr, of: branch) == nil else { return }
    throw APIError(
      "\(session.cwd) has \(branch) checked out, not \(session.branch ?? "the branch of \(session.id)"), and no merged PR has \(branch) as its head. Keep the branch."
    )
  }

  /// Throws when `branch` is the branch that `pr` merged into or the repo's default branch, or when the poll did
  /// not read both. A fork's PR from its `main` has a head of that name.
  private func requireNotBase(_ branch: String, of pr: PullRequest) throws {
    guard let isBase = pr.isBase(branch) else {
      throw APIError("sbd has not read the base and default branches of \(pr.repo). Keep the branch.")
    }
    if isBase { throw APIError("\(branch) is a base branch of \(pr.repo). Keep the branch.") }
  }

  /// Throws unless the PR's head branch is known to be in the PR's own repo. The repo can have another branch with
  /// the name of a fork's head.
  private func requireHeadInRepo(_ pr: PullRequest) throws {
    guard pr.crossRepo == false else {
      throw APIError("the head of #\(pr.number) isn't known to be in \(pr.repo). Keep the remote branch.")
    }
  }

  /// Throws unless every URL of `remote` in `repo` names the repo of `pr`, both as the config holds it and as git
  /// contacts it after `insteadOf` and `pushInsteadOf` rewrite it. A rewritten URL that names no forge repo passes
  /// only when it is the URL that git reads the remote from, so the delete goes to the repo whose tip was checked.
  /// A branch on a contributor's fork is theirs to delete. The errors quote no URL, because a URL can hold a token.
  private func requireRemoteIsPRRepo(
    _ repo: String, _ remote: String, pr: PullRequest, at site: any SessionSite
  ) throws {
    let urls = try remoteConfig(repo, at: site).urls(of: remote)
    guard !urls.isEmpty else {
      throw APIError("the remote that the branch tracks has no configured URL. Keep the remote branch.")
    }
    let hosts = config.gitlab.hostSet
    let other = ForgeRepo.firstURL(
      offRepoOf: pr, configured: urls, read: try contactedURLs(repo, remote, push: false, at: site).first,
      pushed: try contactedURLs(repo, remote, push: true, at: site), gitlabHosts: hosts)
    guard let other else { return }
    let named =
      ForgeRepo(remoteURL: other, gitlabHosts: hosts)?.description ?? "a URL that names no GitHub or GitLab repo"
    throw APIError("\(remote) is \(named), not \(pr.repo), the repo of #\(pr.number). Keep the remote branch.")
  }

  /// The remotes' URLs and the URL rewrites in the config that git reads in `repo`. The error quotes none of git's
  /// output.
  private func remoteConfig(_ repo: String, at site: any SessionSite) throws -> RemoteConfig {
    // `config --get-regexp` exits 1 when no key matches.
    let r = try runGit(repo, ["config", "-z", "--get-regexp", RemoteConfig.pattern], at: site)
    guard r.status == 0 || r.status == 1 else {
      throw APIError("git can't read the config of the remote that the branch tracks.")
    }
    return RemoteConfig(listing: r.stdout)
  }

  /// The URLs that git contacts for `remote`, after `insteadOf` and `pushInsteadOf` rewrite the configured ones: the
  /// URLs that it pushes to, or the URLs that it fetches from, of which `ls-remote` reads the first. A branch can
  /// track a URL or `.` in place of a remote that the config names, and git rewrites that value the same way.
  private func contactedURLs(
    _ repo: String, _ remote: String, push: Bool, at site: any SessionSite
  ) throws -> [String] {
    let config = try remoteConfig(repo, at: site)
    guard !config.urls(of: remote).isEmpty else { return [config.contacted(remote, push: push)] }
    // The config can name a remote with a colon, which `git remote add` refuses. Such a name can be a URL that holds
    // a token, and `runGit` quotes its arguments when git doesn't answer.
    guard !remote.contains(":") else {
      throw APIError("git can't read the URL of the remote that the branch tracks.")
    }
    let r = try runGit(repo, ["remote", "get-url", "--all"] + (push ? ["--push"] : []) + [remote], at: site)
    guard r.status == 0 else { throw APIError("git can't read the URL of the remote that the branch tracks.") }
    return r.stdout.split(separator: "\n").map(String.init)
  }

  /// The PR, or throws unless it merged `branch` and `branch` is not a base branch.
  func requireMergedPR(_ pr: PullRequest?, of branch: String) throws -> PullRequest {
    guard let pr = Self.mergedPR(pr, of: branch) else {
      throw APIError("\(branch) has no merged PR, so it may hold the only copy of the work. Keep the branch.")
    }
    try requireNotBase(branch, of: pr)
    return pr
  }

  /// The session's branch and its tip, or throws unless the session's worktree has that branch checked out.
  func checkedOutBranch(_ session: Session, at site: any SessionSite) throws -> (name: String, tip: String) {
    let current = try currentBranch(session.cwd, at: site)
    guard current.name == session.branch else {
      throw APIError("\(session.cwd) doesn't have the branch of \(session.id) checked out.")
    }
    return current
  }

  /// The branch that `folder` has checked out and its tip, or throws when HEAD is detached.
  func currentBranch(_ folder: String, at site: any SessionSite) throws -> (name: String, tip: String) {
    let shown = try runGit(folder, ["branch", "--show-current"], at: site)
    guard shown.status == 0 else { throw APIError("git branch --show-current: \(shown.problem)") }
    let branch = Self.branchName(shown)
    guard !branch.isEmpty else { throw APIError("\(folder) has no branch checked out.") }
    return (branch, try gitOutput(folder, ["rev-parse", "HEAD"], at: site))
  }

  /// The PR when it merged `branch`, or nil. It compares bytes, as git does, because `==` takes a composed and a
  /// decomposed name for the same branch.
  static func mergedPR(_ pr: PullRequest?, of branch: String) -> PullRequest? {
    guard let pr, pr.state == .merged, pr.head.utf8.elementsEqual(branch.utf8) else { return nil }
    return pr
  }

  private func requireTip(_ tip: String, of branch: String, inMerged pr: PullRequest) throws {
    guard tip == pr.headSha else {
      throw APIError("\(branch) has commits that are not in its merged PR \(pr.url). Keep the branch.")
    }
  }

  /// Runs the checks that `checkBranchIsMerged` made, now that the worktree is gone: the branch
  /// still exists, its tip is the head of the merged PR, and no worktree has it checked out.
  /// Deleting the ref of a checked-out branch breaks that worktree.
  /// A worktree at `path` does not count as having the branch checked out.
  func recheckBranch(
    _ repo: String, _ branch: String, pr: PullRequest?, ignoring path: String? = nil,
    at site: any SessionSite
  ) throws {
    let pr = try requireMergedPR(pr, of: branch)
    guard try branchExists(repo, branch, at: site) else { throw APIError("\(branch) no longer exists.") }
    try requireTip(
      try gitOutput(repo, ["rev-parse", "refs/heads/\(branch)"], at: site), of: branch, inMerged: pr)
    try requireNotCheckedOut(repo, branch, ignoring: path, at: site)
  }

  /// Throws when a worktree other than the one at `path` has the branch checked out.
  /// Deleting the ref of a checked-out branch breaks that worktree.
  func requireNotCheckedOut(
    _ repo: String, _ branch: String, ignoring path: String? = nil, at site: any SessionSite
  ) throws {
    let checkedOut = try worktreeEntries(repo, at: site).contains { entry in
      try entry.branch == branch && !(path.map { try site.samePath(entry.path, $0) } ?? false)
    }
    guard !checkedOut else { throw APIError("\(branch) is checked out in a worktree.") }
  }

  /// Deletes the branch after `recheckBranch` passes. A squash merge leaves
  /// the branch's commits outside the base branch, so `branch -d` refuses.
  /// Passing the checked tip makes git refuse when a commit landed after the
  /// check.
  func deleteMergedBranch(
    _ repo: String, _ branch: (name: String, tip: String), pr: PullRequest?, at site: any SessionSite
  ) throws {
    try recheckBranch(repo, branch.name, pr: pr, at: site)
    try deleteBranchRef(repo, branch, at: site)
  }

  /// Deletes the branch's ref at the checked tip, so git refuses when a commit landed after the check.
  func deleteBranchRef(_ repo: String, _ branch: (name: String, tip: String), at site: any SessionSite) throws {
    _ = try gitOutput(repo, ["update-ref", "-d", "refs/heads/\(branch.name)", branch.tip], at: site, limit: .unlimited)
    // `update-ref` leaves the upstream settings that `branch -D` removes.
    removeBranchConfig(repo, branch.name, at: site)
  }

  /// Another session that runs in the session's folder, or in a folder inside it, at the session's site, as
  /// `sessionInFolder` finds it. It runs on the state queue.
  func sharedSession(_ session: Session) -> String? { sessionInFolder(of: session)?.id }

  /// The refusal for a removal of the session's worktree while another session runs in it, or nil. `known` is such
  /// a session from an earlier read. It runs on the state queue.
  func sharedRefusal(_ session: Session, known: String? = nil) -> APIError? {
    (sharedSession(session) ?? known).map {
      APIError("\($0) also runs in \(session.cwd). Remove that session first, or remove this one without the worktree.")
    }
  }

  /// Returns the session's repo and whether Supacode locked the worktree, or
  /// throws unless the session's folder is a linked worktree of the repo that
  /// `new` made it from, no other session runs in it, git doesn't lock it
  /// unless the lock is Supacode's, the folder is on this Mac, and sbd can
  /// find supacode, it has no
  /// uncommitted file and no file whose change git status
  /// skips, and HEAD is on a remote branch. With a merged PR, HEAD may instead
  /// be on a local branch, because a squash merge leaves the commits on no
  /// remote branch and `worktree remove` keeps the branch. `worktree remove`
  /// deletes ignored files. With `onlyBuildOutputIgnored`, an ignored file that
  /// is not build output or in `cleanupDeletes` also refuses. Any git failure
  /// refuses the removal. `folder` is where the worktree's files are, when
  /// they moved away from the path that git lists. The errors name `session.cwd`.
  /// git runs at `site`.
  func checkWorktreeIsLossless(
    _ session: Session, mergedPR: Bool, sharedWith: String?, onlyBuildOutputIgnored: Bool, in folder: String? = nil,
    at site: any SessionSite
  ) throws -> (repo: String, supacode: Bool) {
    let repo = try worktreeRepo(session, at: site)
    // A session can have started in the folder since the caller read `sharedWith`.
    if let refusal = queue.sync(execute: { sharedRefusal(session, known: sharedWith) }) { throw refusal }
    let entry = try linkedWorktreeEntry(repo, of: session, at: site)
    if entry.locked && !entry.lockedBySupacode { throw lockedError(session.cwd) }
    let folder = folder ?? session.cwd
    let ignored = try requireNoChangedFiles(
      folder, naming: session.cwd, listingIgnored: onlyBuildOutputIgnored, at: site)
    if onlyBuildOutputIgnored { try requireOnlyBuildOutputIgnored(session.cwd, ignored: ignored) }
    try requireNoUnpushedCommits(
      in: folder, at: "HEAD", mergedPR: mergedPR, subject: session.cwd, at: site)
    if entry.lockedBySupacode { try requireSupacode(for: session.cwd, at: site) }
    return (repo, entry.lockedBySupacode)
  }

  /// git's entry for the session's folder among the linked worktrees of `repo`. Throws when git lists none there, and
  /// when the folder is the main checkout. `worktrees` are the entries that the caller just read.
  func linkedWorktreeEntry(
    _ repo: String, of session: Session, among worktrees: [WorktreeEntry]? = nil, at site: any SessionSite
  ) throws -> WorktreeEntry {
    // git lists the main checkout first.
    guard
      let entry = try (worktrees ?? worktreeEntries(repo, at: site)).dropFirst().first(where: {
        try site.samePath($0.path, session.cwd)
      })
    else {
      throw APIError("\(session.cwd) is not a worktree of \(repo)")
    }
    return entry
  }

  /// Throws when `folder` has an uncommitted file or a file whose change git status skips. Returns the ignored paths
  /// that `readStatus` lists, which are none without `listingIgnored`. The errors name `cwd`. `strict` is as in
  /// `readStatus`.
  func requireNoChangedFiles(
    _ folder: String, naming cwd: String, listingIgnored: Bool, strict: Bool = false, at site: any SessionSite
  ) throws -> [String] {
    let status = try readStatus(folder, listingIgnored: listingIgnored, strict: strict, at: site)
    guard status.changed == 0 else {
      throw APIError("\(cwd) has uncommitted files (\(status.changed)). Commit or discard them first.")
    }
    try requireNoHiddenChanges(folder, naming: cwd, strict: strict, at: site)
    return status.ignored
  }

  /// Throws when a tracked file in `folder` has git's assume-unchanged or
  /// skip-worktree flag, because `git status` doesn't list a change to such a
  /// file. The error names `cwd`.
  func requireNoHiddenChanges(
    _ folder: String, naming cwd: String, strict: Bool = false, at site: any SessionSite
  ) throws {
    let args = ["ls-files", "-v", "-z"]
    let listed = strict ? try strictGitOutput(folder, args, at: site) : try gitOutput(folder, args, at: site)
    let hidden = listed.split(separator: "\0").filter { $0.first.map { $0.isLowercase || $0 == "S" } ?? false }
      .map { String($0.dropFirst(2)) }
    guard hidden.isEmpty else {
      throw APIError(
        "\(cwd) has files that git status skips (\(hidden.count)): \(preview(hidden)). Clear their assume-unchanged or skip-worktree flag first."
      )
    }
  }

  /// The settings under which git compares every file with its index and starts no file watcher. A user's setting can
  /// make git skip a change of a file's mode, or one that keeps the file's size and modification time.
  private static let strictGit = [
    "core.fsmonitor=false", "core.untrackedCache=false", "core.fileMode=true", "core.trustctime=true",
    "core.checkStat=default",
  ].flatMap { ["-c", $0] }

  /// `gitOutput` for a command that reads the files of a folder before sbd deletes it. It throws when git prints a
  /// warning, because git then exits 0 for a folder that it couldn't read.
  func strictGitOutput(_ folder: String, _ args: [String], at site: any SessionSite) throws -> String {
    let r = try runGit(folder, Self.strictGit + args, at: site)
    let warning = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
    guard r.status == 0 else { throw APIError("git can't read \(folder): \(r.problem)") }
    guard warning.isEmpty else { throw APIError("git can't read all of \(folder): \(oneLine(warning, max: 200))") }
    return r.stdout
  }

  /// The number of changed paths, and with `listingIgnored` the ignored
  /// paths, from one walk of the folder. Listing the ignored paths takes
  /// about three times as long in posthog/posthog. `matching` lists each
  /// ignored path without what is inside it, and `-z` leaves names unquoted.
  /// A rename or copy entry is followed by its source path, which has no
  /// status of its own. With `strict`, git runs as `strictGitOutput` runs it, and it starts no git in a submodule,
  /// whose own config can name a command. It then misses a changed file in one, so a caller checks submodules itself.
  func readStatus(
    _ cwd: String, listingIgnored: Bool, strict: Bool = false, at site: any SessionSite
  ) throws -> (changed: Int, ignored: [String]) {
    // The flag keeps status from taking the index lock while claude commits.
    // The user's `status.showUntrackedFiles` can be `no`, which hides untracked files and makes git refuse
    // `--ignored=matching`, so the flag names the mode.
    let args =
      ["--no-optional-locks", "status", "--porcelain", "-z", "--untracked-files=normal"]
      + (listingIgnored ? ["--ignored=matching"] : []) + (strict ? ["--ignore-submodules=dirty"] : [])
    let listed = strict ? try strictGitOutput(cwd, args, at: site) : try gitOutput(cwd, args, at: site)
    var fields = listed.split(separator: "\0").makeIterator()
    var changed = 0
    var ignored: [String] = []
    while let field = fields.next() {
      if field.hasPrefix("!! ") {
        ignored.append(String(field.dropFirst(3)))
        continue
      }
      changed += 1
      if field.prefix(2).contains(where: { $0 == "R" || $0 == "C" }) { _ = fields.next() }
    }
    return (changed, ignored)
  }

  /// Throws when one of the folder's ignored paths is neither build output
  /// nor a name in `cleanupDeletes`.
  private func requireOnlyBuildOutputIgnored(_ cwd: String, ignored: [String]) throws {
    let also = Set(config.cleanupDeletes)
    let kept = ignored.filter { !BuildOutput.contains($0, also: also) }
    guard kept.isEmpty else {
      throw APIError(
        "\(cwd) has ignored files that no build makes again (\(kept.count)): \(preview(kept)). Move or delete them, or add their names to cleanupDeletes in config.json."
      )
    }
  }

  /// The first five paths, and an ellipsis when there are more.
  func preview(_ paths: [String]) -> String {
    paths.prefix(5).joined(separator: ", ") + (paths.count > 5 ? ", …" : "")
  }

  // MARK: Processes and the stop rule

  /// Reads the panes and the processes. It reads no Service state, so it runs
  /// off the state queue. It returns nil when tmux can't list the panes. An
  /// empty list would make sbd start the panes that it already has.
  func buildSnapshot() -> Snapshot? {
    // A Codex session's pane runs codex, which only this Mac runs. A codex can run claude, and a claude can run
    // codex, so the program nearest the pane is the pane's agent.
    let codex = (CodexAdapter.command(in: self) as NSString).lastPathComponent
    return try? mac.readSnapshot(programs: [claudeProgram, codex])
  }

  /// Whether the pid can name a pane's process or a process below one. Every process on the machine runs below pid 0
  /// or pid 1. `PaneRow.parse` gives 0 for a pane that tmux prints no pid for.
  static func namesPaneProcess(_ pid: Int) -> Bool { Processes.isValidPid(pid) && pid > 1 }

  /// The process nearest the pane's shell whose command names one of the programs. A forked child of claude keeps
  /// its command line, so the nearest one is claude itself. It is nil for a pane whose pid `namesPaneProcess` refuses.
  static func findClaude(below pane: Int, programs: Set<String>, in processes: ProcessTable) -> Int? {
    guard namesPaneProcess(pane) else { return nil }
    var level = [pane]
    while !level.isEmpty {
      let kids = level.flatMap { processes.children(of: $0) }
      if let match = kids.first(where: { kid in
        let command = processes.command(of: kid.pid) ?? ""
        return programs.contains { runs(command, program: $0) }
      }) {
        return match.pid
      }
      level = kids.map(\.pid)
    }
    return nil
  }

  /// Whether a process's command line names the claude command, in its
  /// first or second word.
  static func runs(_ command: String, program: String) -> Bool {
    command.split(separator: " ").prefix(2).contains { ($0 as NSString).lastPathComponent == program }
  }

  /// Programs that run a script named in the second word of their command.
  private static let interpreters: Set<String> = ["node", "bun", "deno", "python", "python3", "sh", "bash", "zsh"]

  /// Whether a process's command line is claude itself: it starts with the claude
  /// command, or with an interpreter that runs it. `runs` is looser, because
  /// any argument in the second word matches, such as `tail /tmp/claude`.
  /// Signals use this one.
  static func isClaude(_ command: String, program: String) -> Bool {
    let words = command.split(separator: " ").map { ($0 as NSString).lastPathComponent }
    guard let first = words.first else { return false }
    return first == program || (interpreters.contains(first) && words.dropFirst().first == program)
  }

  /// Whether the claude that ran the hook whose `sb hook` process is `peer` is not the Claude pane's own. That
  /// claude is the nearest process at or above `peer` whose command `isClaude` matches. It is another claude when a
  /// second claude runs above it or when it runs in the shell pane. A hook with no claude above it, as from a test
  /// or a person who runs `sb hook`, is not from another claude. The check reads only the processes above `peer`,
  /// so it needs no snapshot. A launch respawns the Claude pane, and the new claude's SessionStart can arrive
  /// before a snapshot shows its pane.
  static func isOtherClaude(peer: Int, in table: ProcessTable, program: String, shellPane: Int?) -> Bool {
    var senderCommand: String?
    var claudeBelow = false
    var pid = peer
    var seen: Set<Int> = []
    while Processes.isValidPid(pid), seen.insert(pid).inserted, let row = table.row(pid) {
      let command = table.command(of: pid) ?? ""
      let claude = isClaude(command, program: program)
      if claude {
        // A fork keeps its parent's command line, as a subshell of a script does. It is the same claude.
        if let senderCommand, !(claudeBelow && senderCommand == command) { return true }
        senderCommand = command
      }
      if pid == shellPane { return senderCommand != nil }
      claudeBelow = claude
      pid = row.ppid
    }
    return false
  }

  /// Takes a snapshot off the state queue and installs it, without making
  /// the caller wait.
  private func refreshSoon() {
    work.async(on: .global()) { [self] in
      let s = buildSnapshot()
      work.async(on: queue) { self.install(s) }
    }
  }

  /// Where the session's claude is. It looks the snapshot up once, because a host's link can drop between two lookups.
  /// The second one would then find no pane, and a running claude would read as stopped.
  func claudeState(_ id: String) -> ClaudeState {
    guard let read = snapshot(of: id) else { return .unknown }
    guard let pane = read.panes[paneName(id, .claude)], !pane.dead else { return .stopped }
    return read.claudePids[id].map(ClaudeState.running) ?? .starting
  }

  /// Returns once the session's claude is live, or its Claude pane is dead
  /// or missing, or after `settleSeconds`. It checks one pane, without a snapshot. Once `limit` passed, it starts no
  /// check.
  private func settle(_ id: String, within limit: HostReadLimit? = nil) {
    let name = paneName(id, .claude)
    guard let terminals = queue.sync(execute: { try? site(of: id).terminals() }) else { return }
    poll(seconds: Service.settleSeconds) {
      queue.sync(execute: { entries[id]?.facts.live ?? true }) || limit?.hasPassed == true
        || terminals.isDead(name) != false
    }
  }

  /// Returns once the Claude pane of a session whose claude is exiting is dead, or after `stopWaitSeconds`. `open`
  /// launches only when the pane is dead, so without this wait it would start nothing. A session on a host gets no
  /// wait, because each check of its pane runs a command over ssh.
  private func awaitExit(_ args: JSON) {
    let exiting: (id: String, pane: String)? = queue.sync {
      guard let id = try? lookup(args), let e = entries[id], e.session.host == nil, !mayRunClaude(e),
        e.session.messageHold ?? e.session.startHold == nil
      else { return nil }
      return (id, paneName(id, .claude))
    }
    guard let exiting else { return }
    let terminals = mac.terminals()
    poll(seconds: config.stopWaitSeconds) {
      terminals.isDead(exiting.pane) != false || queue.sync { entries[exiting.id].map(mayRunClaude) ?? true }
    }
  }

  /// Checks `done` every 50 ms until it returns true, or for at most `seconds`.
  func poll(seconds: Double, _ done: () -> Bool) {
    let deadline = work.now().addingTimeInterval(seconds)
    while !done(), work.now() < deadline { work.sleep(microseconds: 50_000) }
  }

  /// The number of background jobs. A job is a child of claude that leads its
  /// own process group, as a background Bash job does. An agent's own helper is no job.
  func backgroundJobs(_ pid: Int, in processes: ProcessTable) -> Int {
    processes.children(of: pid).filter { kid in
      kid.pgid == kid.pid && !Self.isAgentHelper(processes.command(of: kid.pid) ?? "")
    }.count
  }

  /// Whether the command is a helper that an agent starts in its own process group for its whole life. Codex runs
  /// codex-code-mode-host. Claude Code has `sh` run `git fsmonitor--daemon run` under `claudeWatchdog`. The words
  /// after the watchdog must be a program named git, then only options that Claude Code passes to git, then
  /// `fsmonitor--daemon run`. A command joins its arguments with spaces. A word that the rule cannot place therefore
  /// makes the command a job, because it could be another git command's argument. A command with a byte outside
  /// ASCII is a job too, because Swift joins a combining mark to the space or `=` before it, which git reads alone.
  static func isAgentHelper(_ command: String) -> Bool {
    if runs(command, program: "codex-code-mode-host") { return true }
    guard command.utf8.allSatisfy({ $0 < 0x80 }) else { return false }
    let head = command.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
    guard head.count == 3, (head[0] as NSString).lastPathComponent == "sh", head[1] == "-c",
      head[2].hasPrefix(claudeWatchdog)
    else { return false }
    let words = head[2].dropFirst(claudeWatchdog.count).split(separator: " ", omittingEmptySubsequences: false)
    guard let program = words.first, (program as NSString).lastPathComponent == "git",
      words.count >= 3, words.suffix(2) == ["fsmonitor--daemon", "run"]
    else { return false }
    var options = words.dropFirst().dropLast(2)
    while let option = options.popFirst() {
      if option == "--literal-pathspecs" { continue }
      guard option == "-c" else { return false }
      if options.starts(with: claudeAlternateRefsCommand) {
        options = options.dropFirst(claudeAlternateRefsCommand.count)
      } else {
        // Git rejects an option whose name, the text before the first `=`, is empty.
        guard let pair = options.popFirst(), let equals = pair.firstIndex(of: "="), equals != pair.startIndex
        else { return false }
      }
    }
    return true
  }

  /// The `sh -c` script that Claude Code wraps around its git fsmonitor daemon, and the `sh` that names the script.
  /// The script ends the daemon's process group when claude closes the script's stdin. The daemon therefore lives as
  /// long as claude.
  static let claudeWatchdog =
    #"exec 3<&0; "$@" & watcher=$!; (read -r _ <&3; kill 0) & stopper=$!; wait $watcher; kill $stopper sh "#

  /// The one `-c` value with spaces that Claude Code passes to git, as the words of the command.
  static let claudeAlternateRefsCommand =
    #"core.alternateRefsCommand=f() { git --git-dir="$1" for-each-ref --format='%(objectname)'; }; f"#
    .split(separator: " ")

  /// The number of background jobs of the session's claude `pid`, from the last read of its site. It is nil when the
  /// site has no read, and while `jobsUnreadSince` is set and the read did not begin later, because that read can
  /// miss a job. It looks the read up once, because a host's link can drop between two lookups.
  func jobCount(_ id: String, _ pid: Int) -> Int? {
    guard let read = processRead(of: id) else { return nil }
    if let since = entries[id]?.jobsUnreadSince, read.began <= since { return nil }
    return backgroundJobs(pid, in: read.processes)
  }

  /// Records the jobs of a session on a host at the Stop of its main turn: the jobs that claude lists in the payload,
  /// or the jobs in the host's last answered read when that has more. A process read here would hold the state queue
  /// for a round trip. A Stop that arrives after claude ended records none, because no later read would clear them.
  private func recordHostJobs(_ id: String, _ payload: JSON) {
    guard payload["agent_id"]?.string == nil, mayRunClaude(id) else { return }
    var count = Event.listedJobs(payload)
    // The link can drop after `claudeState` answers. The site then has no read, and an empty table would count 0.
    if case .running(let pid) = claudeState(id), let read = processRead(of: id) {
      count = max(count ?? 0, backgroundJobs(pid, in: read.processes))
    }
    if let count { recordJobs(id, count) }
  }

  /// Records the job count when it differs from the one in the session's facts.
  func recordJobs(_ id: String, _ count: Int) {
    if count != entries[id]?.facts.jobs { record(id, "job", ["count": .number(Double(count))]) }
  }

  /// Records each claude that exited or started without a hook, and stops
  /// idle sessions. sbd calls it every `tickSeconds`.
  public func tick() {
    _ = configExists()
    let fresh = buildSnapshot()
    queue.sync {
      install(fresh)
      let now = nowMs()
      superviseMCPServers(now: now)
      superviseBoxes(now: now)
      superviseBoxCreations(now: now)
      superviseHosts(now: now)
      superviseSites(now: now)
      closeIdleLinks(now: now)
      closeExitedShells()
      superviseCodexSessions(now: now)
      // Pauses, removals, and conversations' activity change the owners of the operator's items without an event.
      syncOperatorItems()
      migrateSnoozes(pendingSnoozes, now: now)
      for id in entries.keys.sorted() { superviseSession(id, now: now) }
      noteViewed(now: now)
      runQueuedStarts(now: now)
      // A resolved `resume` wait and a schedule's run can launch claude.
      if !mcpStarting(now: now) {
        resolveDueWaits(now: now)
        checkFailedCI(now: now)
        fireDueSchedules(now: now)
      }
      armTopupMerges()
      rotateOperatorIfDue(now: now)
      clearOperatorChatIfDue(now: now)
      deferDueQuestions(now: now)
      expireGroupMessages(now: now)
      expireScriptProposals(now: now)
      storeLocalStartDecisions()
      expireLocalStarts(now: now)
      readyDueFollowups(now: now)
      pollDocketsIfDue(now: now)
      pollSlackThreadsIfDue(now: now)
      applyMCPChanges(now: now)
      autoContinueSessions(now: now)
      resumeFailedLogins(now: now)
      countActivityIfDue(now: now)
      observeInboxSoon()
      compactSnapshots()
      pruneHostEvents(now: now)
      sweepDoneIfDue(now: now)
      runDoneWorktrees()
      auditIfDue(now: now)
      settleItemLinks()
    }
    endIdleTurns()
    closeGoneDialogs()
    noteStartupDialogs()
    noteAccountDialogs()
    noteCodeModeRefusals()
    followCodexRollouts()
  }

  /// Records what the tick's snapshot shows about the session's claude, and tracks the session's state.
  ///
  /// It is separate from `tick` because its copies of the entry take over 100 KB of a debug frame. In `tick`, that
  /// frame would stay on the state queue's 512 KB stack while a due schedule launches claude.
  private func superviseSession(_ id: String, now: Int64) {
    storeUnstoredReplies(id)
    let live = entries[id]?.facts.live ?? false
    switch claudeState(id) {
    case .running(let pid):
      // SessionStart marks claude live. A claude that runs for 10 s with
      // no SessionStart, because its hook failed, counts as live too. A
      // claude whose SessionStart arrived and whose SessionEnd followed
      // is exiting, and stays not live.
      if live || entries[id]?.facts.startedSinceLaunch == true {
        entries[id]?.unreportedSince = nil
      } else if let e = entries[id], Self.awaitsFirstThread(e) {
        record(id, "running")
        entries[id]?.unreportedSince = nil
        deliverPending(id, after: config.pasteSettleSeconds)
      } else if let since = entries[id]?.unreportedSince {
        if now - since > Service.unreportedMs {
          record(id, "running")
          entries[id]?.unreportedSince = nil
        }
      } else {
        entries[id]?.unreportedSince = now
      }
      let jobs = jobCount(id, pid)
      if jobs ?? entries[id]?.facts.jobs ?? 0 > 0 { entries[id]?.lastJobSeen = now }
      // A running turn outranks the job rule. The tick records the count after the turn ends.
      if entries[id]?.session.host != nil {
        countHostJobs(id)
      } else if live, let jobs, entries[id]?.facts.turnRunning == false {
        recordJobs(id, jobs)
      }
      applyAtTurnEnd(id, now: now)
      if let e = entries[id] {
        if Pause.blocker(e.session) != nil {
          enforcePause(id, now: now)
        } else if stopPolicy.idleStopDue(stopInput(e, jobs: jobs, now: now), now: now) {
          try? stop(id, reason: "idle for \(config.idleStopSeconds) s")
        }
      }
    case .stopped:
      entries[id]?.unreportedSince = nil
      noteExit(id, now: now)
      // `noteExit` records no exit for a claude that never reported its start.
      countHostJobs(id)
      // Once claude is gone, a queued start's message waits for the next launch. The hold ends here.
      entries[id]?.startedFromQueue = nil
      // A relaunch for a held message would start the turn that the pause holds back.
      applyAtTurnEnd(id, now: now)
      noteEarlyExit(id, now: now)
      relaunchIfDue(id, now: now)
    case .starting:
      entries[id]?.unreportedSince = nil
      countHostJobs(id)
    case .unknown:
      break
    }
    if var e = entries[id] {
      let verdict = track(e.session, &e.facts, now: now)
      entries[id] = e
      afterTrack(id, verdict)
      checkUnknownPosts(id)
    }
  }

  var stopPolicy: StopPolicy { StopPolicy(idleStopSeconds: config.idleStopSeconds) }

  /// Records that each session with a terminal on its Claude pane was viewed now.
  func noteViewed(now: Int64) {
    for id in entries.keys where attached(id) { entries[id]?.lastViewed = now }
  }

  /// The session's running claude, as the stop rules see it.
  func stopInput(_ e: Entry, jobs: Int?, now: Int64) -> StopPolicy.Claude {
    var c = StopPolicy.Claude(
      session: e.session, facts: e.facts, lastJobSeen: e.lastJobSeen, jobs: jobs,
      messageWaiting: messageWaiting(e, now: now), attached: attached(e.session.id))
    c.startupScreenPending = startupScreenPending(e, now: now)
    return c
  }

  // MARK: Summaries

  func summaries(for origin: RequestOrigin = .mac) -> [SessionSummary] {
    let rowFollowups = planRowFollowups()
    let watched = watchedSlackKeys(now: nowMs())
    return entries.keys.map { summary($0, rowFollowups: rowFollowups, watchedSlack: watched, for: origin) }.sorted {
      $0.state != $1.state ? $0.state < $1.state : $0.since < $1.since
    }
  }

  /// The summary of session `id` as a request from `origin` may read it. A request from a host reads the GitHub
  /// data only where `showsGitHub` allows it. `watchedSlack` is `watchedSlackKeys`, which it computes when it is nil
  /// and the session lists a Slack link or has a reply wait. A caller that builds many summaries computes the set once
  /// and passes it to each call. Each reply wait gets its thread's status, which no stored wait has.
  func summary(
    _ id: String, rowFollowups: PlanRowFollowups? = nil, watchedSlack: Set<String>? = nil,
    for origin: RequestOrigin = .mac
  ) -> SessionSummary {
    let e = entries[id]!
    let now = nowMs()
    let facts = shownFacts(id, for: origin)
    let verdict = shown(id, evaluate(e.session, facts, now: now), now: now, facts: facts)
    let s = e.session
    // `track` sees a paused session as Waiting, so only the wake's own time says when the shown state began.
    let since = verdict.pauseWake == nil ? facts.stateSince : facts.pauseWatch?.wokeAt ?? facts.stateSince
    var out = SessionSummary(
      id: id, name: s.name, cwd: s.cwd, repo: s.repo, branch: e.branch,
      claudeSessionId: s.claudeSessionId, state: verdict.state, reason: verdict.reason, since: since,
      lastActivity: facts.lastActivity,
      live: facts.live, claudePid: claudePid(id),
      attached: attached(id), lastReply: facts.shownReply,
      waits: s.waits ?? [], notes: s.notes ?? [], cards: facts.cards,
      openPrompt: facts.openPermission != nil || facts.openQuestion != nil, pr: facts.pr.map(PRSummary.init),
      markedDone: s.done)
    out.url = SessionLink.url(for: id).absoluteString
    out.goal = facts.goal?.value
    out.finishedReply = facts.finishedReply
    out.prBrief = PRBriefSummary(facts).map(Box.init)
    if let pr = facts.pr, let github {
      out.pr?.source = github.hub.source(of: PRRef(repo: pr.repo, number: pr.number))
      // The poller has no read of a PR until its first poll after a restart, so the PR's last `pr` event stands in.
      // A `pr` event is not always a GitHub read, because a Depot change records one too.
      let read = github.polledAt.withLock { $0[pr.id] }
      out.pr?.lateRead = config.github.lateRead(
        of: pr, readAt: read?.at ?? facts.prRead ?? 0, needed: read?.needed ?? false, now: now)
    }
    out.divergence = github?.divergence(of: id, pr: facts.pr)
    // `prNumbers` keeps no repo, so a host could read the number of an earlier PR in a repo that it may not read.
    // `shownFacts` keeps every number, because `seedParentMarks` reads them to skip PRs that a parent already heard about.
    if origin == .mac {
      out.startBranch = BranchSwitch.startBranch(s, facts)
      let earlier = facts.earlierPRNumbers
      if !earlier.isEmpty { out.earlierPRs = earlier }
    }
    let schedules = s.allSchedules
    if !schedules.isEmpty { out.schedules = schedules }
    if s.kind == .work {
      out.checkout = checkout(s)
      out.repository = out.checkout.flatMap { repository($0, of: s) }
      out.gitlabProject = out.checkout.flatMap { gitlabProject($0, of: s) }
      if repositoryRead(s, checkout: out.checkout) { out.repositoryRead = true }
    }
    out.parent = s.parent
    out.manager = s.manager
    out.mcp = s.mcp
    out.kind = s.kind
    out.chat = s.chat
    if s.kind.isConversation { out.activity = ChatActivity(facts) }
    if let pr = facts.pr, var stack = github?.stack(of: pr.id) {
      for i in stack.entries.indices {
        let entry = stack.entries[i]
        let owner = prOwner(besides: id) {
          $0.number == entry.number && Dependencies.sameRepo($0.repo, entry.repo)
        }
        stack.entries[i].session = owner
        if let newer = i == stack.current ? pr : owner.flatMap({ entries[$0]?.facts.pr }) {
          stack.entries[i].refresh(from: newer)
        }
      }
      out.stack = stack
    }
    let shown = Triage.itemAndDecisions(facts, verdict, kind: s.kind)
    out.triage = shown.item
    out.decisions = shown.decisions
    if shown.claudeBlocked { out.claudeBlocked = true }
    if out.triage != nil {
      let details = Triage.details(for: out)
      out.triage?.details = details
      if let callout = Triage.branchCallout(for: out) { out.triage?.callouts.append(callout) }
      checkPRs(&out, of: id, for: origin)
    }
    if shown.decisionsSent { out.decisionsSent = true }
    out.decisionsDelivery = facts.decisionsDelivery
    out.followup = s.followup
    out.selfDrivingReport = s.selfDrivingReport
    out.item = s.item
    out.created = s.created
    out.account = s.claudeConfigDir
    out.agent = s.runningAgent
    out.cleanup = facts.cleanup
    out.group = s.group
    if let group = s.group.flatMap({ groups[$0] }) {
      out.groupName = group.name
      out.groupDescription = group.description
    }
    if !facts.dependencies.isEmpty { out.dependencies = facts.dependencies }
    out.plans = planSummaries(session: s, rowFollowups: rowFollowups)
    if !facts.artifacts.isEmpty { out.artifacts = facts.artifacts }
    let listed = s.links(found: facts.links)
    let readsSlack = listed.contains { $0.kind == .slack } || out.waits.contains { $0.kind == .reply }
    let watched = watchedSlack ?? (readsSlack ? watchedSlackKeys(now: now) : [])
    let links = listed.map { withSlackStatus($0, facts: facts, watched: watched) }
    if !links.isEmpty { out.links = links }
    out.waits = out.waits.map { withThreadStatus($0, watched: watched) }
    out.conversationStarted = facts.conversationStarted
    out.docket = s.docket.map { DocketSummary($0, facts.docket) }
    out.mergeError = facts.mergeError
    out.prOwnedBy = facts.prOwner.flatMap { entries[$0]?.session.name }
    if verdict.acknowledged { out.acknowledged = true }
    if s.highlighted == true { out.highlighted = true }
    if verdict.requested { out.requested = true }
    if verdict.busyHold == .ended { out.busyHoldEnded = true }
    out.permissionMode = facts.permissionMode
    out.launch = facts.lastLaunch
    out.keysLostSince = e.keysLostSince
    out.keysLostEnd = e.keysLostEnd
    if facts.userPromptSinceReply == true { out.replyAnswered = true }
    if facts.jobs > 0 { out.backgroundJobs = facts.jobs }
    if facts.subagentsRunning(now: now) { out.subagents = facts.subagents.count }
    out.pr?.mergeMethod = facts.mergeMethod
    if verdict.state == .readyToMerge, let since = facts.readyToMergeSince { out.since = since }
    if let since = e.queuedSince {
      out.queued = true
      out.queuedSince = since
    }
    // The box's reason says why a start waits, and the place in line does not.
    let setupError = s.siteKey.flatMap { sites.site($0)?.setupError }
    let queuedPlace = e.queuedSince != nil && facts.box == nil ? queuedReason(id, onHost: e.session.host) : nil
    let queuedTurn = e.queuedSince == nil && verdict.queuedTurn ? "starting with its queued message" : nil
    let override = setupError ?? queuedPlace ?? queuedTurn
    out.reason = override ?? out.reason
    // `reason` holds the first 50 characters of the command, and a host may read no more of another session's.
    if origin == .mac, verdict.namesTool, override == nil {
      out.runningCommand = facts.runningTool.flatMap(RunningCommand.init)
    }
    if let key = s.siteKey {
      out.host = key.host
      out.link = sites.link(key)?.status.state
      out.box = s.box?.workspace
      if preparesHost(of: id) { out.preparing = true }
    }
    out.shellClosed = s.shellClosed
    out.removal = s.removal
    out.reclaim = s.reclaim
    out.atTurnEnd = s.atTurnEnd
    showDoneWorktree(s, in: &out)
    // A follow-up has been Not started since it was added, which for an
    // imported one is the date of its line.
    if verdict.state == .notStarted { out.since = s.created }
    if verdict.state == .readyForReview, let ready = facts.readySince { out.since = ready }
    if s.pause != nil || !e.pending.isEmpty { out.heldMessages = e.pending.count }
    if let pause = s.pause {
      if case .remote = origin { out.pause = pause.withoutJudgeNote } else { out.pause = pause }
      out.pauseDue = verdict.pauseDue
      out.pauseWake = verdict.pauseWake
      // A replay tracks each event under the current session, so the tracked state can start before the pause.
      if !s.done, verdict.pauseWake == nil { out.since = pause.since }
    }
    if s.kind == .work && s.docket == nil {
      out.board = BoardColumn.place(
        state: verdict.state, acknowledged: verdict.acknowledged, stateSince: out.since, waits: s.waits ?? [],
        facts: facts, created: s.created, pause: s.pause, pauseDue: verdict.pauseDue)
      if s.runsClaude { out.issues = Issues.shown(set: s.issue, pr: facts.pr, branch: e.branch) }
    }
    if s.kind.hasConversationFields { addConversationFields(to: &out, e, facts) }
    return out
  }

  // MARK: Settings

  /// Writes the --settings file of a local session's claude. A claude that an
  /// earlier sbd started reads <SB_HOME>/claude-settings.json. sbd leaves that
  /// file in place. Its hooks keep working until that claude's next launch.
  func writeClaudeSettings(_ id: String, _ session: Session) throws {
    try FileManager.default.createDirectory(atPath: home.sessionFolder(id), withIntermediateDirectories: true)
    var settings = Service.hookSettings(command: hookCommand)
    if !memoryPinOff, let base = memoryBase(session) {
      settings["autoMemoryDirectory"] = .string(ClaudeFolder.memoryDirectory(base))
    }
    if session.codeMode == true { settings["env"] = CodeMode.settingsEnv }
    try JSON.object(settings).text.write(toFile: home.claudeSettings(id), atomically: true, encoding: .utf8)
  }

  /// The folder that claude names a local session's auto-memory folder after: the main checkout of the git
  /// repository that holds the session's folder, or the folder's real path when no repository holds it. It is
  /// nil when git can't name the main checkout of a repository, such as a bare one. `newSession` and
  /// `rememberRepo` cache the main checkout before the first launch. This runs git on the state queue at the
  /// first launch in a folder that neither cached, such as one from before sbd restarted, and at each launch
  /// in a folder outside git.
  private func memoryBase(_ s: Session) -> String? {
    if let known = memoryCheckouts[s.cwd] { return known }
    if let main = try? mainCheckout(of: s.cwd) {
      memoryCheckouts[s.cwd] = main
      return main
    }
    if (try? gitOutput(s.cwd, ["rev-parse", "--git-dir"], at: mac)) != nil {
      memoryCheckouts[s.cwd] = .some(nil)
      return nil
    }
    return realFolder(s.cwd)
  }

  /// The path on this Mac with its links resolved, or the path itself when it can't be resolved.
  func realFolder(_ path: String) -> String { (try? mac.realPath(path)) ?? path }

  /// The command of every hook of a local session, which runs this build's `sb hook`.
  var hookCommand: String { "\(shellQuote(sbPath)) hook" }

  /// The folder that Codex keys a local session's project trust by: `memoryBase`, because Codex also names a
  /// linked worktree by its main checkout, else the folder's real path. It may run git as `memoryBase` does.
  func codexProject(_ s: Session) -> String { memoryBase(s) ?? realFolder(s.cwd) }

  /// Makes later launches leave out `autoMemoryDirectory` when claude started a conversation of a local
  /// session in a folder that `ClaudeFolder.name` doesn't give for its cwd. A resumed conversation keeps the
  /// folder it started in, so only a new one shows how claude names folders. It checks how claude names a
  /// folder, not which folder claude names the memory folder after.
  private func checkFolderRule(_ session: Session, _ payload: JSON) {
    guard !memoryPinOff, session.host == nil, supports(.memoryFolder, session),
      ["startup", "clear"].contains(payload["source"]?.string),
      let transcript = payload["transcript_path"]?.string
    else { return }
    let cwd = payload["cwd"]?.string ?? session.cwd
    guard !ClaudeFolder.holds(transcript, startedIn: cwd, realPath: try? mac.realPath(cwd)) else { return }
    memoryPinOff = true
    logLine(
      "stops pinning auto-memory: claude put a conversation that started in \(cwd) in \(transcript), not in \(ClaudeFolder.name(cwd))"
    )
  }

  /// The settings that run `command` for every hook that sbd
  /// reads. Every hook runs `sb hook`, which forwards the payload to sbd. It
  /// exits 0 with no output when sbd is down, so the session shows no hook errors.
  static func hookSettings(command: String) -> [String: JSON] {
    var hooks: [String: JSON] = [:]
    for event in SessionFacts.hookKinds {
      let timeout: JSON = event == "PermissionRequest" ? .number(Double(Card.holdSeconds)) : 30
      let handler: JSON = ["type": "command", "command": .string(command), "timeout": timeout]
      hooks[event] = [["matcher": "", "hooks": [handler]]]
    }
    return ["hooks": .object(hooks)]
  }

  /// A refresh request's `maxAgeSeconds` in ms, 0 when it names none. A client can send any whole number. The
  /// clamp keeps the multiplication from overflowing, which would trap.
  static func maxAgeMs(_ args: JSON) -> Int64 {
    max(0, min(Int64(args["maxAgeSeconds"]?.int ?? 0), Int64.max / 1000)) * 1000
  }
}

extension SessionFacts {
  /// Whether the claude that the last launch started has ended, so that its
  /// process is exiting.
  var exiting: Bool { !live && startedSinceLaunch }
}
