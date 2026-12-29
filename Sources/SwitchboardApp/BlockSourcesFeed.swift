import SwitchboardCore

/// Reads the blocks of the session's recent assistant messages off the main thread, and calls back on it.
typealias BlockSourcesLoader = (@escaping @MainActor @Sendable (BlockSources) -> Void) -> Void

/// Decides when a Claude pane reads its session's transcript, and holds the blocks of the last read.
@MainActor
final class BlockSourcesFeed {
  static let fetchInterval: Duration = .seconds(2)
  /// How long after the last read each read for the same unknown Mermaid blocks comes. A block that no message has,
  /// such as one in a prompt that the user wrote, must not cause a read every `fetchInterval` for a whole turn.
  static let unknownFetchIntervals: [Duration] = [.seconds(2), .seconds(2), .seconds(4), .seconds(8), .seconds(16)]

  /// How long the rows of the unknown blocks must stay the same before a read. Claude adds a row at a time, and the
  /// transcript has none of them yet.
  static let settleInterval: Duration = .seconds(1)

  private let load: BlockSourcesLoader
  private(set) var sources = BlockSources(messages: [])
  /// Runs when a read changed `sources`.
  var onChange: () -> Void = {}
  /// Whether the pointer is in the pane. Reads that the pointer caused don't count against the unknown blocks.
  var isHovered = false {
    didSet { if oldValue, !isHovered { retryUnknown() } }
  }

  /// The Mermaid blocks on screen that `sources` doesn't have, as their rows.
  private var unknown: [[String]] = []
  /// How many reads ended since `unknown` last changed or `retryUnknown` ran.
  private var unknownFetches = 0
  /// When the rows of `unknown` count as settled.
  private var settled = ContinuousClock.now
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

  /// Takes the Mermaid blocks that the screen shows and `sources` doesn't have.
  func show(unknown: [[String]]) {
    if unknown != self.unknown {
      self.unknown = unknown
      unknownFetches = 0
      // The first read can start at once, because a pane that opens shows finished messages.
      if lastFetch != nil { settled = ContinuousClock.now + Self.settleInterval }
      if !isHovered { cancelPending() }
    }
    fetchUnknown()
  }

  /// Starts the reads for the unknown blocks again.
  func retryUnknown() {
    unknownFetches = 0
    fetchUnknown()
  }

  /// The transcript gets a block only when Claude finishes the message, which can be long after the block shows.
  private func fetchUnknown() {
    guard !fetching, !unknown.isEmpty, unknownFetches < Self.unknownFetchIntervals.count else { return }
    fetch(after: Self.unknownFetchIntervals[unknownFetches], notBefore: settled)
  }

  private func cancelPending() {
    pending?.task.cancel()
    pending = nil
  }

  /// Reads the transcript once `fetchInterval` has passed since the last read. A request during a read runs one
  /// interval after that read. The transcript gets a reply's last lines as the screen settles. No later screen change
  /// would ask for them.
  func fetch() { fetch(after: Self.fetchInterval) }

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
      if isHovered || !unknown.isEmpty { read() }
    }
    pending = (task, due)
  }

  private func read() {
    fetching = true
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
      }
    }
  }
}
