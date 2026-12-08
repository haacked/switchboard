import AppKit
import SwitchboardCore
import os

/// Reads the blocks of the session's recent assistant messages off the main thread and calls back on it. The
/// callback gets nil when the read failed.
typealias BlockSourcesLoader = (@escaping @MainActor @Sendable (BlockSources?) -> Void) -> Void

/// Reads the visible rows of a Claude terminal and finds the block quotes and code blocks on them, for the
/// views that draw over those blocks. It reads the screen after output while a watcher is registered. It finds
/// the blocks, which reads the transcript, only while a watcher needs them for the rows on the screen.
@MainActor
final class TerminalScreen {
  static let refreshDelay: Duration = .milliseconds(100)
  static let fetchInterval: Duration = .seconds(2)
  /// How many times the tracker reads the transcript for one screen of rows. Claude Code can write a reply to
  /// the transcript after it draws the reply. A screen that stays the same sends no output to ask again.
  static let readsPerScreen = 3

  private struct Watcher {
    /// Whether these rows need the transcript's blocks. The transcript read costs more than the screen read.
    var needsSources: ([String]) -> Bool
    var changed: () -> Void
  }

  private unowned let host: PaddedTerminalView
  private let loadBlockSources: BlockSourcesLoader
  private var watchers: [ObjectIdentifier: Watcher] = [:]
  /// Set on SwiftTerm's parse thread when output arrives, and cleared by `refresh`. Only the output that sets it
  /// wakes the main actor, so a burst of output costs one refresh.
  private let outputPending = OSAllocatedUnfairLock(initialState: false)

  private var rows: [String] = []
  /// The blocks on `rows`. Empty while no watcher needs the transcript's blocks for these rows.
  private(set) var blocks: [TerminalBlock] = []
  /// Whether `blocks` holds the blocks of the current rows and sources.
  private var matched = false
  private var sources = BlockSources(messages: [])
  private var refreshPending = false
  private var fetching = false
  /// The transcript reads that the rows on the screen may still start.
  private var readsLeft = 0
  private var pendingFetch: Task<Void, Never>?
  private var lastFetch: ContinuousClock.Instant?

  init(host: PaddedTerminalView, loadBlockSources: @escaping BlockSourcesLoader) {
    self.host = host
    self.loadBlockSources = loadBlockSources
  }

  /// Calls `changed` after each read of the screen and each new set of transcript blocks, until `unwatch`.
  func watch(_ owner: AnyObject, needsSources: @escaping ([String]) -> Bool, changed: @escaping () -> Void) {
    if watchers.isEmpty {
      // The handler runs on SwiftTerm's parse thread, only while a watcher is registered.
      host.terminal.setProcessOutputHandler { [weak self, outputPending] in
        let first = outputPending.withLock { pending in
          defer { pending = true }
          return !pending
        }
        if first { Task { @MainActor in self?.scheduleRefresh() } }
      }
    }
    watchers[ObjectIdentifier(owner)] = Watcher(needsSources: needsSources, changed: changed)
    matched = false
    readsLeft = Self.readsPerScreen
    refresh()
  }

  func unwatch(_ owner: AnyObject) {
    watchers[ObjectIdentifier(owner)] = nil
    matched = false
    if watchers.isEmpty { host.terminal.setProcessOutputHandler(nil) }
  }

  func stop() {
    watchers = [:]
    host.terminal.setProcessOutputHandler(nil)
    pendingFetch?.cancel()
  }

  /// The height of one row in the terminal's coordinates, or nil before the terminal has rows.
  var cellHeight: CGFloat? {
    let terminal = host.terminal
    let rowCount = terminal.terminalDimensions.rows
    guard rowCount > 0 else { return nil }
    let height = terminal.getOptimalFrameSize().height / CGFloat(rowCount)
    return height > 0 ? height : nil
  }

  /// Runs `refresh` once after a short delay, however many redraws arrive before then. SwiftTerm can report
  /// a redraw while it holds the terminal lock, which `visibleRowsText` takes, so the read never runs inline.
  func scheduleRefresh() {
    guard !watchers.isEmpty, !refreshPending else { return }
    refreshPending = true
    Task { @MainActor [weak self] in
      try? await Task.sleep(for: Self.refreshDelay)
      self?.refreshPending = false
      self?.refresh()
    }
  }

  private func refresh() {
    outputPending.withLock { $0 = false }
    guard !watchers.isEmpty else { return }
    let terminal = host.terminal
    let screen = terminal.visibleRowsText(0..<terminal.terminalDimensions.rows)
    if screen != rows {
      rows = screen
      matched = false
      readsLeft = Self.readsPerScreen
    }
    if !matched { rematch(fetch: true) }
    notify()
  }

  private var needsSources: Bool { watchers.values.contains { $0.needsSources(rows) } }

  private func notify() {
    for watcher in watchers.values { watcher.changed() }
  }

  /// Finds the blocks only for rows that a watcher needs them for, and with `fetch` asks for the transcript too.
  /// Matching every redraw of a streaming reply against the transcript would cost more than reading the screen.
  private func rematch(fetch: Bool) {
    if needsSources {
      if fetch { fetchIfStale() }
      blocks = TerminalBlocks.find(rows: rows, sources: sources)
    } else {
      blocks = []
    }
    matched = true
  }

  /// Reads the transcript at most once per `fetchInterval`. A request inside the interval runs when the interval
  /// ends. Each read asks for the next one until the rows on the screen have had `readsPerScreen` reads, because
  /// the transcript can get a reply's last lines after the screen settles. No later screen change would ask for
  /// them.
  private func fetchIfStale() {
    guard !fetching, pendingFetch == nil else { return }
    let wait = lastFetch.map { Self.fetchInterval - (ContinuousClock.now - $0) } ?? .zero
    if wait > .zero {
      pendingFetch = Task { @MainActor [weak self] in
        try? await Task.sleep(for: wait)
        guard let self, !Task.isCancelled else { return }
        pendingFetch = nil
        if needsSources { fetchIfStale() }
      }
      return
    }
    fetching = true
    readsLeft -= 1
    loadBlockSources { [weak self] sources in
      guard let self else { return }
      fetching = false
      lastFetch = ContinuousClock.now
      // A failed read keeps the blocks of the last read that worked.
      if let sources, sources != self.sources {
        self.sources = sources
        rematch(fetch: false)
        notify()
      }
      if readsLeft > 0 { fetchIfStale() }
    }
  }
}
