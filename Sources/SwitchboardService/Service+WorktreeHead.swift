import Foundation
import SwitchboardCore

/// The commit and branch of each session's worktree, which `resume` needs once the folder and git's record of it are
/// gone.
extension Service {
  /// Starts a read of every session's worktree. sbd calls it at startup, because no poll runs while
  /// `github.pollSeconds` is 0, and a session that an older sbd stored has no commit. It runs off the state queue.
  func readWorktreeHeads() {
    for id in queue.sync(execute: { Array(entries.keys) }) { startWorktreeHeadRead(id, after: 0) }
  }

  /// Reads the worktree's HEAD after `seconds`, and again each minute until git answers.
  private func startWorktreeHeadRead(_ id: String, after seconds: Double) {
    worktreeHeadQueue.asyncAfter(deadline: .now() + seconds) { [self] in
      guard queue.sync(execute: { worktreeHeadTarget(id) }) != nil, !readWorktreeHead(id) else { return }
      startWorktreeHeadRead(id, after: 60)
    }
  }

  /// Starts a read of the worktree's HEAD when the event ends a turn, which may have moved HEAD. It runs on the state
  /// queue.
  func readWorktreeHead(after event: Event) {
    guard event.endsTurn, worktreeHeadTarget(event.session) != nil else { return }
    worktreeHeadQueue.async { [self] in readWorktreeHead(event.session) }
  }

  /// Reads what the session's worktree has checked out, and records it when it changed. A read that fails, as for a
  /// folder that is gone, keeps the last value. It returns false when a retry can read more, because git didn't answer
  /// within `gitSeconds` or `resume` recreates the folder. It also returns false for a session whose worktree sbd
  /// doesn't recreate. It runs off the state queue.
  @discardableResult
  func readWorktreeHead(_ id: String, gitSeconds: Double = 30) -> Bool {
    let site = CheckedSite(mac, machine: mac.machine, gitSeconds: gitSeconds)
    while true {
      guard let before = queue.sync(execute: { worktreeHeadTarget(id) }) else { return false }
      let head: WorktreeHead?
      do {
        let r = try runGit(before.cwd, WorktreeHead.revParseArgs, at: site)
        head = r.status == 0 ? WorktreeHead(revParse: r.stdout) : nil
      } catch {
        return !(error is GitUnanswered)
      }
      guard let head else { return true }
      let current: Bool? = queue.sync {
        guard let now = worktreeHeadTarget(id), now.cwd == before.cwd else { return false }
        // Another read recorded a value meanwhile, and this one can be older.
        guard now.head == before.head else { return nil }
        recordWorktreeHead(id, head)
        return true
      }
      if let current { return current }
    }
  }

  /// Records what the worktree has checked out when it changed. It runs on the state queue.
  func recordWorktreeHead(_ id: String, _ head: WorktreeHead) {
    guard entries[id]?.facts.worktreeHead?.value != head, let data = try? JSON(encoding: head) else { return }
    record(id, WorktreeHead.event, data)
  }

  /// The folder to read and the last value, or nil for a session whose worktree sbd doesn't recreate. It is nil while
  /// `resume` recreates the worktree, because `resume` can still reject what the folder has. It runs on the state queue.
  private func worktreeHeadTarget(_ id: String) -> (cwd: String, head: WorktreeHead?)? {
    guard let e = entries[id], canRecreateWorktree(e), !recreating.contains(id) else { return nil }
    return (e.session.cwd, e.facts.worktreeHead?.value)
  }
}
