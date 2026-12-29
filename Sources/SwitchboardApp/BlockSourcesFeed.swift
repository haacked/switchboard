import SwitchboardCore

/// Reads the blocks of the session's recent assistant messages off the main thread, and calls back on it.
typealias BlockSourcesLoader = (@escaping @MainActor @Sendable (BlockSources) -> Void) -> Void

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
      self.unknown = unknown
      unknownFetches = 0
      // The first read can start at once, because a pane that opens shows finished messages.
      if lastFetch != nil { settledAt = ContinuousClock.now + settleInterval }
      if !isHovered, !needsStaleRead { cancelPending() }
    }
    fetchUnknown()
    fetchStale()
  }

  /// Reads the transcript again once a Mermaid block is on screen, because the transcript can hold a new reply.
  func transcriptChanged() {
    staleReads = 2
    retryUnknown()
    fetchStale()
  }

  private func fetchStale() {
    guard !fetching, needsStaleRead else { return }
    fetch()
  }

  /// Starts the reads for the unknown blocks again.
  private func retryUnknown() {
    unknownFetches = 0
    fetchUnknown()
  }

  /// The transcript gets a block only when Claude finishes the message, which can be long after the block shows.
  private func fetchUnknown() {
    guard !fetching, !unknown.isEmpty, unknownFetches < unknownFetchIntervals.count else { return }
    fetch(after: unknownFetchIntervals[unknownFetches], notBefore: settledAt)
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
    staleReads = max(0, staleReads - 1)
    load { [weak self] sources in
      guard let self else { return }
      fetching = false
      lastFetch = ContinuousClock.now
      unknownFetches += 1
      if sources != self.sources {
        self.sources = sources
        onChange()
      }
      if fetchRequested {
        fetchRequested = false
        fetch()
      } else {
        fetchUnknown()
        fetchStale()
      }
    }
  }
}
