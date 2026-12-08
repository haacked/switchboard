import AppKit
import SwitchboardCore
import os

/// Reads the visible rows of a Claude terminal and finds the block quotes and code blocks on them, for the
/// views that draw over those blocks. It reads the screen only while a watcher is registered.
@MainActor
final class TerminalScreen {
  static let refreshDelay: Duration = .milliseconds(100)
  static let fetchInterval: Duration = .seconds(2)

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

  private(set) var rows: [String] = []
  private(set) var blocks: [TerminalBlock] = []
  private var sources = BlockSources(messages: [])
  private var refreshPending = false
  private var fetching = false
  private var fetchRequested = false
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
    if needsSources(rows) { fetchIfStale() }
    refresh()
  }

  func unwatch(_ owner: AnyObject) {
    watchers[ObjectIdentifier(owner)] = nil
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
      rematch()
      if needsSources { fetchIfStale() }
    }
    notify()
  }

  private var needsSources: Bool { watchers.values.contains { $0.needsSources(rows) } }

  private func notify() {
    for watcher in watchers.values { watcher.changed() }
  }

  private func rematch() { blocks = TerminalBlocks.find(rows: rows, sources: sources) }

  /// Reads the transcript at most once per `fetchInterval`. A request inside the interval runs when the interval
  /// ends, and a request during a read runs one interval after that read. The transcript gets a reply's last
  /// lines as the screen settles. No later screen change would ask for them.
  private func fetchIfStale() {
    if fetching {
      fetchRequested = true
      return
    }
    guard pendingFetch == nil else { return }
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
    loadBlockSources { [weak self] sources in
      guard let self else { return }
      fetching = false
      lastFetch = ContinuousClock.now
      if sources != self.sources {
        self.sources = sources
        rematch()
        notify()
      }
      if fetchRequested {
        fetchRequested = false
        fetchIfStale()
      }
    }
  }
}
