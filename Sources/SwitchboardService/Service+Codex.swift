import Foundation
import SwitchboardCore

/// What sbd learns of a running Codex session without a hook: Codex's own approval dialog from the pane's title, a
/// launch whose hooks never ran, the thread that such a launch started, and that thread's replies.
extension Service {
  /// How long a prompt waits for its SessionStart before sbd records `hooks-missing`.
  static let hooksMissingMs: Int64 = 15_000

  /// Whether the pane title starts with Codex's mark for its own approval dialog, as in
  /// `[ . ] Action Required | <title> | <folder>`. Codex shows the mark as `[ ! ]` or `[ . ]`, and it puts `● ` before
  /// the mark while its microphone listens. The rest of the title holds the thread's and the folder's names, which
  /// come from the user.
  static func isCodexActionTitle(_ title: String) -> Bool {
    title.prefixMatch(of: #/(?:● )?\[ [!.] \] Action Required(?: \||$)/#) != nil
  }

  static let hooksMissingReason =
    "codex took a prompt and ran none of Switchboard's hooks, so sbd follows its thread from the rollout"

  /// The longest wait between two thread scans of one launch. The wait doubles after each scan, from one second.
  static let codexScanMaxGapMs: Int64 = 16_000

  /// The newest activity that a hookless Codex session's rollout shows is recorded only once it is this much
  /// newer than the session's own, or half the idle stop time when that is shorter, so a running turn records no
  /// event per tick. A new reply is recorded at once.
  var codexActivityGapMs: Int64 { min(60_000, Int64(config.idleStopSeconds) * 500) }

  /// Runs on each tick, on the state queue, for each local Codex session whose codex runs.
  func superviseCodexSessions(now: Int64) {
    for id in entries.keys.sorted() {
      guard let e = entries[id], Self.isLocalCodex(e.session), case .running = claudeState(id)
      else { continue }
      noteCodexDialog(id)
      if !e.facts.hooksMissing, !e.facts.startedSinceLaunch,
        let since = e.facts.promptOnItsWaySince, now - since >= Self.hooksMissingMs
      {
        record(id, "hooks-missing", ["reason": .string(Self.hooksMissingReason)])
      }
    }
  }

  /// Whether codex exited after it took a prompt that sbd sent since its launch, and before it sent a SessionStart
  /// or sbd recorded `hooks-missing`. Its rollout can already show its thread, or the reply to a resumed thread.
  static func exitedBeforeHookWait(_ e: Entry) -> Bool {
    let f = e.facts
    guard !f.hooksMissing, !f.startedSinceLaunch, !f.exitedAtTrust,
      let launch = f.lastLaunch, let since = f.promptOnItsWaySince, let exit = f.lastExit
    else { return false }
    return since >= launch && exit >= since
  }

  /// Whether a running codex may hold a prompt that sbd sent it, in a session whose turns sbd can't see. Codex keeps a
  /// message that reaches it during a turn, and no hook tells sbd that the turn runs. A paste leaves the list once the
  /// rollout shows its message and the end of that message's turn.
  static func codexMayHoldPrompt(_ e: Entry) -> Bool {
    isLocalCodex(e.session) && e.facts.live && e.facts.hidesTurns
      && (e.facts.promptOnItsWaySince != nil || !e.unconfirmedPastes.pastes.isEmpty)
  }

  /// One tick's reads of a hookless Codex session's rollouts.
  struct CodexRead {
    var id: String
    var session: Session
    /// The rollout that the session's last SessionStart or `thread-adopted` named.
    var named: String?
    var follow: CodexFollow
    var scan: Bool
    /// The session's real folder.
    var cwd: String
    /// The prompts that sbd sent since the launch. The scan keeps only a thread whose rollout holds one of them.
    var sent: [String]
    /// When the session's codex exited, for a session whose codex no longer runs. No thread that started later is
    /// its thread.
    var until: Int64?
    var now: Int64
    /// The session's unconfirmed pastes.
    var pastes: [UnconfirmedPastes.Paste]
    /// The newest of them that the rollout's user messages confirm, up to the newest turn end that this read reached.
    var taken: UnconfirmedPastes.Paste?
    /// The turn end before which this read looked for the messages of `pastes`, or the one of an earlier read.
    var searched: CodexRollout.TurnEnd?
    var known: KnownReply
    /// What `KnownReply.endedCard` gave for the read's tail.
    var endedCard: Int64?
    var threads: [CodexRollout.Meta]?
    /// Whether a read failed, so a read after codex exited must run again.
    var failed = false
  }

  /// Follows the rollouts of each local Codex session whose codex runs none of sbd's hooks, or exited before sbd
  /// could tell. Scans for the thread of a session that has none, and reads the tail of the thread's rollout. It
  /// reads the files off the state queue. The scan waits longer after each scan. It reads no rollout's first line
  /// twice in one launch. A tail read reads only what the rollout gained. Once codex has exited, the session gets
  /// reads until a scan adopts nothing or a tail read ran, and none of them failed.
  func followCodexRollouts() {
    let due = codexReads()
    if !due.isEmpty { applyCodexReads(due.map(readRollouts)) }
  }

  /// The reads that are due, with no file read yet.
  func codexReads() -> [CodexRead] {
    queue.sync {
      let now = nowMs()
      return entries.keys.sorted().compactMap { id in
        guard let e = entries[id], Self.isLocalCodex(e.session), let launch = e.facts.lastLaunch else { return nil }
        let running: Bool
        switch claudeState(id) {
        case .running: running = true
        case .stopped: running = false
        default: return nil
        }
        guard e.facts.hooksMissing || (!running && Self.exitedBeforeHookWait(e)) else { return nil }
        let follow = e.codexFollow.flatMap { $0.launch == launch ? $0 : nil } ?? CodexFollow(launch: launch)
        if !running, follow.settled || (e.facts.lastExit ?? 0) < launch { return nil }
        let thread = e.session.claudeSessionId
        let sent = thread.isEmpty && !e.facts.threadAmbiguous && now >= follow.nextScan ? sentTexts(id, e) : []
        let scan = !sent.isEmpty
        guard scan || !thread.isEmpty else { return nil }
        return CodexRead(
          id: id, session: e.session, named: follow.rollout ?? e.facts.transcriptPath, follow: follow, scan: scan,
          cwd: scan ? realFolder(e.session.cwd) : "", sent: sent, until: running ? nil : e.facts.lastExit, now: now,
          pastes: e.unconfirmedPastes.pastes, known: knownReply(e))
      }
    }
  }

  /// Applies the reads that `readRollouts` did. A read did not look for a paste that started since `codexReads`. So
  /// for a session whose unconfirmed pastes changed since, it confirms none, and the next read looks again.
  func applyCodexReads(_ done: [CodexRead]) {
    queue.sync {
      let now = nowMs()
      for r in done {
        guard let e = entries[r.id], e.facts.lastLaunch == r.follow.launch,
          e.facts.hooksMissing || Self.exitedBeforeHookWait(e)
        else { continue }
        var follow = r.follow
        let searched = e.unconfirmedPastes.pastes.map(\.at) == r.pastes.map(\.at)
        if searched { follow.searched = r.searched }
        if r.scan {
          follow.nextScan = now + follow.scanGap
          follow.scanGap = min(follow.scanGap * 2, Self.codexScanMaxGapMs)
        }
        if let threads = r.threads, e.session.claudeSessionId.isEmpty, !e.facts.threadAmbiguous {
          adoptThread(r.id, from: threads)
        }
        let adopted = e.session.claudeSessionId.isEmpty && entries[r.id]?.session.claudeSessionId.isEmpty == false
        if r.until != nil, !adopted, !r.failed { follow.settled = true }
        // Until the rollout holds a newer reply, each later read starts from this tail, so it can't bring the old one back.
        if let tail = follow.tail?.tail, isOvertaken(tail, r.known, e, offset: 0) {
          follow.tail?.tail.lastReply = nil
          follow.tail?.tail.lastReplyAt = nil
        }
        entries[r.id]?.codexFollow = follow
        if !r.session.claudeSessionId.isEmpty, e.session.claudeSessionId == r.session.claudeSessionId,
          let followed = follow.tail
        {
          applyTail(followed.tail, to: r.id, offset: 0, quietMs: codexActivityGapMs, endedCard: r.endedCard)
          if searched, let taken = r.taken, let end = r.searched {
            record(r.id, UnconfirmedPastes.takenEvent, UnconfirmedPastes.taken(taken, readTo: end.start))
          }
          let earlier = e.codexFollow.flatMap { $0.launch == follow.launch ? $0.tail?.turnEnd : nil }
          noteRolloutTurnEnd(r.id, followed.turnEnd, earlier: earlier, running: r.until == nil)
        }
      }
    }
  }

  /// The prompts that sbd gave the session's codex since its launch: the launch's prompt and each paste's text
  /// without the paths of its images. A built-in command starts no turn, so it is left out.
  private func sentTexts(_ id: String, _ e: Entry) -> [String] {
    guard let launch = e.facts.lastLaunch else { return [] }
    let pastes = ((try? store.events(session: id, kinds: ["pasting"])) ?? []).filter { $0.t >= launch }
      .compactMap { $0.data["text"]?.string }.filter { !SlashCommand.isBuiltIn(prompt: $0) }.map { pastedText($0, id) }
    let prompt = e.facts.lastLaunchPrompt.flatMap { $0.isEmpty || SlashCommand.isBuiltIn(prompt: $0) ? nil : $0 }
    return ([prompt].compactMap { $0 } + pastes).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  }

  /// Handles the newest turn end that a read of the rollout reached. `earlier` is the one that the read before it
  /// reached. Codex submits a message that it held once a turn ends, so a turn end that no earlier read reached starts
  /// the time of each unconfirmed paste again, while codex runs. A codex that exited submits nothing.
  func noteRolloutTurnEnd(_ id: String, _ end: CodexRollout.TurnEnd?, earlier: CodexRollout.TurnEnd?, running: Bool) {
    if running, let end, end != earlier { entries[id]?.unconfirmedPastes.restart(now: nowMs()) }
    notePromptTaken(id, end)
  }

  /// Records `rollout-turn-ended`, which ends the wait for the prompt on its way, once the rollout shows a turn that
  /// ended after sbd sent that prompt. A codex that runs none of sbd's hooks sends no UserPromptSubmit to end it. A
  /// paste's turn ends past the rollout's size that its `pasting` event recorded. The launch's prompt's turn ends at
  /// or after the launch. A queued message's first paste gave up while the prompt was on its way, so this tries the
  /// queue again. The turn that ran before a paste can end past that size too, and Codex then starts the paste's turn. So
  /// this confirms no paste.
  private func notePromptTaken(_ id: String, _ end: CodexRollout.TurnEnd?) {
    guard let end, let e = entries[id], let since = e.facts.promptOnItsWaySince else { return }
    if since == e.facts.lastLaunch {
      guard let t = end.t, t >= since else { return }
    } else {
      guard let pasting = try? store.events(session: id, kinds: ["pasting"], limit: 1, newest: true).first,
        pasting.t == since, end.start >= UInt64(pasting.data["transcript_bytes"]?.int ?? 0)
      else { return }
    }
    entries[id]?.inFlight = nil
    record(id, "rollout-turn-ended", ["start": .number(Double(end.start))])
    deliverPending(id, after: 0.5)
  }

  /// Does one session's reads. It reads no state of the queue. A read fails when the account's folder can't be
  /// listed, as on a volume that is gone, or when the thread's rollout can't be read.
  func readRollouts(_ read: CodexRead) -> CodexRead {
    var r = read
    if let home = r.session.claudeConfigDir, !mac.machine.isFolder(home) { r.failed = true }
    if r.scan, let home = r.session.claudeConfigDir {
      let threads = CodexRollout.threads(
        home: home, since: r.follow.launch, now: r.until ?? r.now, on: mac.machine, cache: &r.follow.scanned)
      r.threads = threads.filter { meta in
        guard meta.isTUI, meta.cwd == r.cwd, r.until.map({ meta.started <= $0 }) ?? true else { return false }
        let rollout = CodexRollout(path: meta.path, machine: mac.machine)
        return r.sent.contains { rollout.hasUserMessage(holding: $0, from: 0) }
      }
    }
    if !r.session.claudeSessionId.isEmpty,
      let rollout = (try? transcriptFile(r.session, named: r.named, on: mac.machine)) as? CodexRollout
    {
      if rollout.path != r.follow.rollout {
        r.follow.tail = nil
        r.follow.searched = nil
      }
      r.follow.rollout = rollout.path
      let read = Self.readTail(of: rollout, after: r.follow.tail, searched: r.follow.searched, pastes: r.pastes) {
        pastedText($0, r.id)
      }
      r.follow.tail = read.tail
      r.endedCard = r.known.endedCard(read.tail?.tail, in: rollout, offset: 0)
      r.taken = read.taken
      r.searched = read.searched
      if read.failed { r.failed = true }
    }
    return r
  }

  /// Reads what the rollout gained since `earlier`. `searched` is the turn end before which an earlier read looked for
  /// the pastes' messages. When the newest turn end is another one, it finds the newest of the pastes that the user
  /// messages before that end confirm, and returns that end as `searched`. A removal before that end would stop codex
  /// while it works on a message. When only the read of the messages fails, the tail is the new one and `searched`
  /// stays, so sbd applies what the tail shows and the next read looks for the messages again.
  static func readTail(
    of rollout: CodexRollout, after earlier: CodexRollout.Followed?, searched: CodexRollout.TurnEnd?,
    pastes: [UnconfirmedPastes.Paste], typed: (String) -> String
  ) -> (
    tail: CodexRollout.Followed?, taken: UnconfirmedPastes.Paste?, searched: CodexRollout.TurnEnd?, failed: Bool
  ) {
    guard let followed = rollout.follow(earlier) else { return (earlier, nil, searched, true) }
    guard let end = followed.turnEnd, end != searched else { return (followed, nil, searched, false) }
    guard let from = pastes.map(\.offset).min() else { return (followed, nil, end, false) }
    guard let messages = rollout.userMessages(from: from, before: end.start) else {
      return (followed, nil, searched, true)
    }
    return (followed, UnconfirmedPastes(pastes).newestTaken(by: messages, typed: typed), end, false)
  }

  /// Records `action-required` when the pane's title starts or stops showing Codex's own approval dialog. While
  /// a card holds the request, Codex shows no dialog.
  private func noteCodexDialog(_ id: String) {
    guard let e = entries[id], let title = paneRow(id, .claude)?.title else { return }
    let shown = Self.isCodexActionTitle(title)
    let marked = e.facts.openPermission?.tool == Attention.notificationPromptTool
    if shown, !marked, e.facts.openPermission == nil, e.facts.cards.isEmpty {
      record(id, "action-required", ["shown": true])
    } else if !shown, marked {
      record(id, "action-required", ["shown": false])
    }
  }

  /// Adopts the thread of a Codex session whose hooks never ran: the one rollout among `threads` that no other
  /// session owns or could own. `readRollouts` keeps only threads that the interactive CLI started in the session's
  /// folder since the launch, whose rollouts hold a prompt that sbd sent. Another Codex session with no thread in the
  /// same folder and account could own it when that session launched before the rollout started and its codex ran
  /// when the rollout started. More than one candidate, or a candidate that another session could own, records
  /// `thread-ambiguous` once per launch and adopts nothing. A session whose codex exited before sbd recorded
  /// `hooks-missing` records it with the adoption.
  private func adoptThread(_ id: String, from threads: [CodexRollout.Meta]) {
    guard let e = entries[id], let home = e.session.claudeConfigDir else { return }
    let cwd = realFolder(e.session.cwd)
    let codex = entries.values.filter { Self.isLocalCodex($0.session) }
    let owned = Set(codex.map(\.session.claudeSessionId))
    let candidates = threads.filter { $0.isTUI && $0.cwd == cwd && !owned.contains($0.id) }
    guard let first = candidates.first else { return }
    let rivals = codex.filter {
      $0.session.id != id && $0.session.claudeSessionId.isEmpty && $0.session.claudeConfigDir == home
        && realFolder($0.session.cwd) == cwd
    }
    let contested = rivals.contains { rival in
      guard let launch = rival.facts.lastLaunch, launch <= first.started else { return false }
      if case .running = claudeState(rival.session.id) { return true }
      return (rival.facts.lastExit ?? 0) >= first.started
    }
    guard candidates.count == 1, !contested else {
      record(
        id, "thread-ambiguous",
        [
          "reason": .string(
            "can't tell which Codex thread is this session's: \(candidates.count) started in \(cwd) since its launch, and \(rivals.count) other session(s) there have no thread"
          ),
          "threads": .array(candidates.map { .string($0.id) }),
        ])
      return
    }
    if !e.facts.hooksMissing { record(id, "hooks-missing", ["reason": .string(Self.hooksMissingReason)]) }
    try? update(id, keepUnsaved: true) { $0.claudeSessionId = first.id }
    record(id, "thread-adopted", ["thread": .string(first.id), "transcript_path": .string(first.path)])
  }

  /// Whether the session is a Codex session, which runs only on this Mac.
  static func isLocalCodex(_ session: Session) -> Bool { session.agent == .codex && session.host == nil }
}

/// What sbd keeps in memory between ticks to follow the rollouts of one launch of a Codex session that runs none of
/// its hooks.
struct CodexFollow {
  var launch: Int64
  var scanned = CodexRollout.ScanCache()
  var nextScan: Int64 = 0
  var scanGap: Int64 = 1_000
  /// The thread's rollout, once a read found it.
  var rollout: String?
  var tail: CodexRollout.Followed?
  /// The turn end before which a read looked for the messages of every unconfirmed paste.
  var searched: CodexRollout.TurnEnd?
  /// Whether the reads after codex exited are done.
  var settled = false
}
