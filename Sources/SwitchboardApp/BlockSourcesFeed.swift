import SwitchboardCore

/// Reads the blocks of the session's recent assistant messages off the main thread, and calls back on it, with nil
/// when the read failed.
typealias BlockSourcesLoader = (@escaping @MainActor @Sendable (BlockSources?) -> Void) -> Void

/// Decides when a Claude pane reads its session's transcript, and holds the blocks of the last read.
@MainActor
final class BlockSourcesFeed {
  /// The shortest time between two reads. Tests shorten this and the two intervals below.
  var fetchInterval: Duration = .seconds(2)
  /// How long after the last read each read for the same unknown Mermaid blocks comes. A block that no message has,
  /// such as one in a prompt that the user wrote, must not cause a read every `fetchInterval` for a whole turn.
  var unknownFetchIntervals: [Duration] = [.seconds(2), .seconds(2), .seconds(4), .seconds(8), .seconds(16)]

  /// How long the rows of the unknown blocks must stay the same before a read. Claude adds a row at a time, and the
  /// transcript has none of them yet.
  var settleInterval: Duration = .seconds(1)

  private let load: BlockSourcesLoader
  private(set) var sources = BlockSources(messages: [])
  /// Runs when a read changed `sources`.
  var onChange: () -> Void = {}
  /// Whether the pointer is in the pane. Reads during a hover add to `unknownFetches`, so the count restarts when the
  /// pointer leaves.
  var isHovered = false {
    didSet { if oldValue, !isHovered { retryUnknown() } }
  }

  /// How many reads the last transcript change still needs. The first can come before the transcript has the reply.
  private var staleReads = 0
  /// Whether a Mermaid block is on screen. A match counts too, because it can be an older diagram whose lines a new one
  /// repeats.
  private var showsMermaid = false
  private var needsStaleRead: Bool { staleReads > 0 && showsMermaid }
  /// The Mermaid blocks on screen that `sources` doesn't have, as their rows.
  private var unknown: [[String]] = []
  /// How many reads ended since `unknown` last changed or `retryUnknown` ran.
  private var unknownFetches = 0
  /// When the rows of `unknown` count as settled.
  private var settledAt = ContinuousClock.now
  private var fetching = false
  private var fetchRequested = false
  private var pending: (task: Task<Void, Never>, due: ContinuousClock.Instant)?
  private var lastFetch: ContinuousClock.Instant?
  /// How many reads in a row failed. The waits for a read that no hover asked for grow with it, and none comes after as
  /// many as `unknownFetchIntervals` has.
  private var failures = 0
  private var stopped = false

  init(load: @escaping BlockSourcesLoader) { self.load = load }

  func stop() {
    stopped = true
    cancelPending()
  }

  /// Takes the Mermaid blocks that the screen shows and `sources` doesn't have, and whether it shows any Mermaid block.
  func show(unknown: [[String]], showsMermaid: Bool) {
    self.showsMermaid = showsMermaid
    if unknown != self.unknown {
      if Self.areSameBlocks(unknown, self.unknown) {
        // Text below a block changes for as long as a reply streams or the user scrolls, so it adds only one read.
        unknownFetches = min(unknownFetches, unknownFetchIntervals.count - 1)
      } else {
        unknownFetches = 0
        failures = 0
      }
      self.unknown = unknown
      // The first read can start at once, because a pane that opens shows finished messages.
      if lastFetch != nil { settledAt = ContinuousClock.now + settleInterval }
      if !isHovered, !needsStaleRead { cancelPending() }
    }
    fetchNeeded()
  }

  /// Whether each block has the same text in both, apart from white space and from text that only one of them has at its
  /// end. The last row can grow, and its last word can then wrap.
  private static func areSameBlocks(_ new: [[String]], _ old: [[String]]) -> Bool {
    new.count == old.count
      && zip(new, old).allSatisfy {
        let (new, old) = ($0.joined().filter { !$0.isWhitespace }, $1.joined().filter { !$0.isWhitespace })
        return new.hasPrefix(old) || old.hasPrefix(new)
      }
  }

  /// Reads the transcript again once a Mermaid block is on screen, because the transcript can hold a new reply.
  func transcriptChanged() {
    staleReads = 2
    retryUnknown()
  }

  /// Starts the reads for the unknown blocks again.
  private func retryUnknown() {
    unknownFetches = 0
    failures = 0
    fetchNeeded()
  }

  /// The transcript gets a block only when Claude finishes the message, which can be long after the block shows.
  private func fetchNeeded() {
    guard failures < unknownFetchIntervals.count else { return }
    let retryInterval = failures > 0 ? unknownFetchIntervals[failures - 1] : fetchInterval
    if !fetching, !unknown.isEmpty, unknownFetches < unknownFetchIntervals.count {
      let interval = unknownFetchIntervals[unknownFetches]
      fetch(after: failures > 0 ? max(interval, retryInterval) : interval, notBefore: settledAt)
    }
    // The fetch above can start a read at once.
    if !fetching, needsStaleRead { fetch(after: retryInterval) }
  }

  private func cancelPending() {
    pending?.task.cancel()
    pending = nil
  }

  /// Reads the transcript once `fetchInterval` has passed since the last read. A request during a read runs one
  /// interval after that read. The transcript gets a reply's last lines as the screen settles. No later screen change
  /// would ask for them.
  func fetch() { fetch(after: fetchInterval) }

  private func fetch(after interval: Duration, notBefore earliest: ContinuousClock.Instant? = nil) {
    if fetching {
      fetchRequested = true
      return
    }
    guard !stopped else { return }
    let now = ContinuousClock.now
    let due = max(lastFetch.map { $0 + interval } ?? now, earliest ?? now)
    if let pending {
      if pending.due <= due { return }
      cancelPending()
    }
    guard due > now else { return read() }
    let task = Task { @MainActor [weak self] in
      try? await Task.sleep(until: due, clock: .continuous)
      guard let self, !Task.isCancelled else { return }
      pending = nil
      if isHovered || !unknown.isEmpty || needsStaleRead { read() }
    }
    pending = (task, due)
  }

  private func read() {
    fetching = true
    let staleBefore = staleReads
    staleReads = max(0, staleReads - 1)
    load { [weak self] sources in
      guard let self else { return }
      fetching = false
      lastFetch = ContinuousClock.now
      guard let sources else {
        // A failed read says nothing about the transcript, so the blocks stay and the read does not count.
        staleReads = max(staleReads, staleBefore)
        failures += 1
        return fetchNext()
      }
      failures = 0
      unknownFetches += 1
      if sources != self.sources {
        self.sources = sources
        onChange()
      }
      fetchNext()
    }
  }

  private func fetchNext() {
    if fetchRequested {
      fetchRequested = false
      fetch()
    } else {
      fetchNeeded()
    }
  }
}
