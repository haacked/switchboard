import Foundation

@testable import SwitchboardCore

/// The summary that sbd builds from the shown verdict, as far as `InboxAudit`, the Inbox, and the Paused group read it.
public func auditSummary(_ f: SessionFacts, session s: Session = session(), now: Int64 = 10) -> SessionSummary {
  let verdict = pauseShown(s, f, at: now)
  var out = SessionSummary(
    id: s.id, name: s.name, cwd: s.cwd, repo: nil, branch: nil, claudeSessionId: s.claudeSessionId,
    state: verdict.state, reason: verdict.reason, since: f.stateSince, lastActivity: f.lastActivity, live: f.live,
    claudePid: nil, attached: false, lastReply: f.shownReply, waits: s.waits ?? [], notes: [], cards: f.cards,
    openPrompt: f.openPermission != nil || f.openQuestion != nil, pr: f.pr.map(PRSummary.init), markedDone: s.done)
  out.triage = Triage.item(f, verdict, kind: s.kind)
  if !f.dependencies.isEmpty { out.dependencies = f.dependencies }
  if verdict.acknowledged { out.acknowledged = true }
  if verdict.requested { out.requested = true }
  if verdict.busyHold == .ended { out.busyHoldEnded = true }
  if f.userPromptSinceReply == true { out.replyAnswered = true }
  if f.jobs > 0 { out.backgroundJobs = f.jobs }
  if f.subagentsRunning(now: now) { out.subagents = f.subagents.count }
  out.pause = s.pause
  out.pauseDue = verdict.pauseDue
  out.pauseWake = verdict.pauseWake
  out.board = BoardColumn.place(
    state: verdict.state, acknowledged: verdict.acknowledged, stateSince: f.stateSince, waits: s.waits ?? [], facts: f,
    created: s.created, pause: s.pause, pauseDue: verdict.pauseDue)
  return out
}
