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
  /// The transcripts that the host answered are missing from a folder that the search looked in. Each one is the
  /// bytes of its path, as in `Head`.
  private var missing: Set<Data> = []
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

  /// `scope`'s machine for the search of the session's transcript. It answers from here for a file that an earlier
  /// search asked for and that the host answered is missing.
  ///
  /// `Transcript.find` asks for the paths that the transcript is most likely to get, and only then lists the other
  /// folders and looks in each. The machine answers from here only after that list, so each search asks the host for
  /// the likely paths.
  func savingSearch(in scope: SiteScope) -> any Machine {
    SearchSavingMachine(base: scope.site.machine, progress: self, requireAnswered: scope.require)
  }

  private final class SearchSavingMachine: WrappingMachine, @unchecked Sendable {
    let base: any Machine
    private let progress: SlashReadProgress
    private let requireAnswered: @Sendable () throws -> Void
    private let lock = NSLock()
    private var hasListed = false

    init(base: any Machine, progress: SlashReadProgress, requireAnswered: @escaping @Sendable () throws -> Void) {
      self.base = base
      self.progress = progress
      self.requireAnswered = requireAnswered
    }

    func run(
      _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
    ) throws -> CommandResult {
      try base.run(executable, args, env: env, input: input, timeout: timeout)
    }

    func list(_ folder: String) -> [String] {
      lock.withLock { hasListed = true }
      return base.list(folder)
    }

    func exists(_ path: String) -> Bool {
      let bytes = Data(path.utf8)
      if lock.withLock({ hasListed }), progress.lock.withLock({ progress.missing.contains(bytes) }) { return false }
      if base.exists(path) { return true }
      // A command that got no answer also returns false.
      if (try? requireAnswered()) != nil { _ = progress.lock.withLock { progress.missing.insert(bytes) } }
      return false
    }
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
