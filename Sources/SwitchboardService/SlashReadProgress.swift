import Foundation
import SwitchboardCore

/// What the unfinished `slash-commands` reads of one session on a host got from the host. The next read of the session
/// asks the host only for the rest, so a read that needs longer than its limit ends after a few requests. A read can
/// go on after its request failed, and it still saves here.
///
/// One request at a time has it. A request that answered keeps it, so no second answer holds what it saved.
final class SlashReadProgress: @unchecked Sendable {
  private struct Head: Hashable {
    /// The bytes of the file's path, because a Linux host can hold two paths that Swift compares as equal strings.
    var path: Data
    var count: Int
  }

  let site: SiteKey
  let walk = SkillListing.SavedWalk()
  private let lock = NSLock()
  /// The first bytes of each file, or nil for a file that the host answered it can't read.
  private var heads: [Head: Data?] = [:]
  private var taken = false

  init(site: SiteKey) { self.site = site }

  /// Gives the progress to the calling request. It returns false while a request has it.
  func take() -> Bool {
    lock.withLock {
      guard !taken else { return false }
      taken = true
      return true
    }
  }

  /// Ends the use of a request that failed, so the next request can take the progress.
  func giveBack() { lock.withLock { taken = false } }

  /// `scope`'s machine, except that it answers a read of a file's head from here when an earlier read got it. Every
  /// other call goes to the host.
  func savingHeads(in scope: SiteScope) -> any Machine {
    HeadSavingMachine(base: scope.site.machine, progress: self, requireAnswered: scope.require)
  }

  private struct HeadSavingMachine: WrappingMachine {
    let base: any Machine
    let progress: SlashReadProgress
    let requireAnswered: @Sendable () throws -> Void

    func run(
      _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
    ) throws -> CommandResult {
      try base.run(executable, args, env: env, input: input, timeout: timeout)
    }

    func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
      guard offset == 0, let count else { return base.read(path, from: offset, count: count) }
      let head = Head(path: Data(path.utf8), count: count)
      if let saved = progress.lock.withLock({ progress.heads[head] }) { return saved }
      let data = base.read(path, from: offset, count: count)
      // A read that got no answer also returns nil. Saved, it would leave the file out of the next read's list.
      if data != nil || (try? requireAnswered()) != nil {
        progress.lock.withLock { progress.heads[head] = .some(data) }
      }
      return data
    }
  }
}
