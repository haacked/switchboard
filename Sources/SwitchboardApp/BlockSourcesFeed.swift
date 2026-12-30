import SwitchboardCore

/// Reads the blocks of the session's recent assistant messages off the main thread, and calls back on it, with nil
/// when the read failed.
typealias BlockSourcesLoader = (@escaping @MainActor @Sendable (BlockSources?) -> Void) -> Void

/// Decides when a Claude pane reads its session's transcript, and holds the blocks of the last read.
@MainActor
final class BlockSourcesFeed {
  /// The state of the session's conversation, as sbd reports it.
  struct Turn: Equatable {
    /// The id of the reply that ended the turn, or nil while no drawing may cover the terminal's rows, such as during a
    /// turn.
    var finished: Int64?
    /// The agent's last reply.
    var reply: String?
    /// The id of the agent's conversation, each of which has a transcript of its own.
    var conversation = ""
  }

  /// The shortest time between two reads. Tests shorten this and `retryIntervals`.
  var fetchInterval: Duration = .seconds(2)
  /// How long after a read that did not make `sources` current each new try comes. The transcript can get the reply
  /// after the turn ends, and sbd can be down.
  var retryIntervals: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(16)]

  private let load: BlockSourcesLoader
  private(set) var sources = BlockSources(messages: [])
  /// Runs when a read changed `sources` or `isCurrent`.
  var onChange: () -> Void = {}
  var isHovered = false
  var turn = Turn() {
    didSet {
      guard turn != oldValue else { return }
      if turn.conversation != oldValue.conversation {
        sources = BlockSources(messages: [])
        if isHovered { fetch() }
      }
      turnReads = 0
      hasReadTurn = false
      if oldValue != Turn(), oldValue.finished == nil, turn.finished != nil { unconfirmed = used == nil }
      fetchNeeded()
    }
  }
  /// Whether `sources` holds the blocks of the agent's last reply, and no newer text is on screen. An older block could
  /// otherwise match the first rows of a newer one.
  var isCurrent: Bool {
    guard turn.finished != nil, hasReadTurn else { return false }
    // Two turns can end with the same text. The transcript then lacks the second reply until its newest message is
    // another one. sbd gives a reply that it can't store a negative id, and another id once it is stored.
    if let used, used.finished >= 0, used.finished != turn.finished, let newestAt = used.newestAt,
      newestAt == sources.newestAt
    {
      return false
    }
    guard !unconfirmed else { return false }
    return turn.reply.map(sources.isNewest) ?? true
  }

  /// The reply that `sources` was last current for, and when its message was written.
  private var used: (finished: Int64, newestAt: Int64?)?
  /// Whether a turn ended that no read of the turn before can be compared with. Two reads in a row must then give the
  /// same newest message.
  private var unconfirmed = false
  /// Whether a Mermaid block is on screen.
  private var showsMermaid = false
  /// Whether one of them matches no block of `sources`.
  private var showsUnmatched = false
  /// Whether a read that started after `turn` last changed succeeded.
  private var hasReadTurn = false
  /// How many reads ended since `turn` last changed.
  private var turnReads = 0
  private var fetching = false
  private var fetchRequested = false
  private var pending: (task: Task<Void, Never>, due: ContinuousClock.Instant)?
  private var lastFetch: ContinuousClock.Instant?
  private var stopped = false

  init(load: @escaping BlockSourcesLoader) { self.load = load }

  func stop() {
    stopped = true
    pending?.task.cancel()
    pending = nil
  }

  func show(mermaid: Bool, unmatched: Bool = false) {
    showsMermaid = mermaid
    showsUnmatched = unmatched
    fetchNeeded()
  }

  /// Whether the pane needs a read for a drawing. A read can miss messages although it has the last reply, so a block
  /// that matches nothing asks for more reads too. One that no reply has, such as a block in a file that Claude printed,
  /// uses up the turn's reads.
  private var needsRead: Bool {
    showsMermaid && turn.finished != nil && (!isCurrent || showsUnmatched) && turnReads <= retryIntervals.count
  }

  private func fetchNeeded() {
    guard !fetching, needsRead else { return }
    fetch(after: turnReads == 0 ? fetchInterval : retryIntervals[turnReads - 1])
  }

  /// Reads the transcript for the pointer in the pane once `fetchInterval` has passed since the last read. A request
  /// during a read runs one interval after that read. The transcript gets a reply's last lines as the screen settles.
  /// No later screen change would ask for them.
  func fetch() { fetch(after: fetchInterval) }

  private func fetch(after interval: Duration) {
    if fetching {
      fetchRequested = true
      return
    }
    guard !stopped else { return }
    let now = ContinuousClock.now
    let due = lastFetch.map { max(now, $0 + interval) } ?? now
    if let pending {
      if pending.due <= due { return }
      pending.task.cancel()
      self.pending = nil
    }
    guard due > now else { return read() }
    let task = Task { @MainActor [weak self] in
      try? await Task.sleep(until: due, clock: .continuous)
      guard let self, !Task.isCancelled else { return }
      pending = nil
      if isHovered || needsRead { read() }
    }
    pending = (task, due)
  }

  private func read() {
    fetching = true
    let readTurn = turn
    load { [weak self] sources in
      guard let self else { return }
      fetching = false
      lastFetch = ContinuousClock.now
      let before = (self.sources, isCurrent)
      // A read that started before the turn changed can lack the turn's reply.
      if readTurn == turn {
        turnReads += 1
        hasReadTurn = hasReadTurn || sources != nil
      }
      // A failed read says nothing about the transcript, so the blocks of the last one stay.
      if let sources, readTurn.conversation == turn.conversation {
        if turnReads > 1, sources.newestAt == self.sources.newestAt { unconfirmed = false }
        self.sources = sources
      }
      if isCurrent, let finished = turn.finished { used = (finished, self.sources.newestAt) }
      if before != (self.sources, isCurrent) { onChange() }
      if fetchRequested {
        fetchRequested = false
        fetch()
      } else {
        fetchNeeded()
      }
    }
  }
}
