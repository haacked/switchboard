import Foundation
import SwitchboardCore
import os

/// Reads the tokens that sessions' claudes used from their transcripts into the store. Its reads run one at a time on
/// its own queue and its own database connection, so a long transcript never blocks the state queue.
final class TokenReader: @unchecked Sendable {
  private let database: String
  private let machine: any Machine
  private let queue = DispatchQueue(label: "sbd.tokens", qos: .utility)
  /// Only `queue` uses it.
  private var store: Store?
  /// The sessions whose read is queued and has not started.
  private let queued = OSAllocatedUnfairLock(initialState: Set<String>())
  private let caughtUp = OSAllocatedUnfairLock(initialState: false)
  /// Whether a read of every transcript has finished since sbd started.
  var hasReadAll: Bool { caughtUp.withLock { $0 } }

  init(database: String, machine: any Machine) {
    self.database = database
    self.machine = machine
  }

  /// Queues a read of what the session's transcripts gained. A read that is already queued covers this one.
  func read(session: String) {
    guard queued.withLock({ $0.insert(session).inserted }) else { return }
    queue.async { [self] in
      queued.withLock { _ = $0.remove(session) }
      readTranscripts(session)
    }
  }

  /// Queues the record of a transcript that the session's event names.
  func record(_ transcript: String, of session: String) {
    // A read that is already queued runs before this record, so the next `read` must queue another.
    queued.withLock { _ = $0.remove(session) }
    queue.async { [self] in
      logFailure("can't record the transcript of \(session)") {
        try connection().recordTranscripts(session: session, path: transcript)
      }
    }
  }

  /// Queues a read of every recorded transcript. It first records the transcripts of `sessions`, in order, from
  /// their events. A session with a recorded transcript already has them all.
  func readAll(recording sessions: [String] = []) {
    queue.async { [self] in
      for id in sessions {
        logFailure("can't record the transcripts of \(id)") { try connection().recordTranscripts(session: id) }
      }
      readTranscripts(nil)
      caughtUp.withLock { $0 = true }
    }
  }

  /// Whether the reads that were queued before this call finished within `seconds`.
  func wait(seconds: Double) -> Bool {
    let done = DispatchSemaphore(value: 0)
    queue.async { done.signal() }
    return done.wait(timeout: .now() + seconds) == .success
  }

  private func connection() throws -> Store {
    if let store { return store }
    let opened = try Store(path: database)
    store = opened
    return opened
  }

  private func readTranscripts(_ session: String?) {
    logFailure("can't list the transcripts to read tokens from") {
      let store = try connection()
      for (path, owner) in try store.transcripts(session: session) {
        let files = [(path, false)] + TokenTranscript.subagentFiles(of: path, on: machine).map { ($0, true) }
        for (file, subagent) in files {
          logFailure("can't read the tokens of \(file)") {
            try TokenTranscript.read(
              file, from: store.tokenBytes(file), subagentFile: subagent, on: machine, now: nowMs()
            ) { requests, bytes in
              try store.save(tokenRequests: requests, session: owner, path: file, bytes: bytes)
            }
          }
        }
      }
    }
  }
}

extension Service {
  /// The events after which a transcript has gained requests.
  private static let tokenEvents: Set<String> = ["Stop", "StopFailure", "Interrupt", "SubagentStop", "SessionEnd"]

  /// How long `session-tokens` waits for the reads.
  static let tokenWaitSeconds = 10.0

  /// Whether sbd reads the session's tokens. The transcripts of a session on a host are not on this Mac, and Codex
  /// writes no Claude transcript.
  func readsTokens(of session: Session) -> Bool { session.host == nil && session.agent != .codex }

  func tokenSession(_ e: Entry, removed: Int64? = nil) -> TokenSession {
    TokenSession(
      e.session, branch: e.branch, pr: e.facts.pr, earlierPRs: e.facts.earlierPRNumbers,
      interventions: e.facts.interventions.all, removed: removed)
  }

  /// Records the transcript that the event names, and queues a read after an event that ends a turn. The end of a turn
  /// records the path too, because a SessionStart that fires while sbd is down is lost. A SessionEnd records none,
  /// because a claude that is not the session's own can send it. It runs on the state queue.
  func trackTokens(after event: Event) {
    guard let session = entries[event.session]?.session, readsTokens(of: session) else { return }
    let endsTurn = Self.tokenEvents.contains(event.kind)
    if event.kind == "SessionStart" || (endsTurn && event.kind != "SessionEnd"),
      let path = event.data["transcript_path"]?.string
    {
      tokenReader.record(path, of: session.id)
    }
    if endsTurn { tokenReader.read(session: session.id) }
  }

  /// Queues a read of what every transcript gained while sbd did not run. The first run after an update that adds the
  /// token tables reads the existing sessions' transcripts from their start. The oldest session goes first, so a
  /// request that a fork copied belongs to the session that made it.
  func startTokenReads() {
    let sessions = queue.sync { entries.values.map(\.session).filter { $0.started && readsTokens(of: $0) } }
    tokenReader.readAll(recording: sessions.sorted { ($0.created, $0.id) < ($1.created, $1.id) }.map(\.id))
  }

  /// The `session-tokens` request. It first reads what the transcripts gained, because a running turn has fired no
  /// event yet. When the reads take longer than `tokenWaitSeconds`, it answers what the store has and sets `reading`.
  /// It runs off the state queue.
  func sessionTokens(_ args: JSON) throws -> SessionTokensReport {
    let since = try sinceMs(args)
    tokenReader.readAll()
    let finished = tokenReader.wait(seconds: Self.tokenWaitSeconds)
    let store = try Store(path: home.database)
    let info = try tokenSessions(store)
    let lifetime = try info.mapValues { try tokensSinceCreation($0, through: .max, store) }
    let toMerge = try info.compactMapValues { try costToMerge($0, store) }
    return .build(
      try store.tokenRows(since: since ?? 0), lifetime: lifetime, toMerge: toMerge, info: info, since: since,
      reading: !finished)
  }

  /// The sessions that exist and those that sbd removed, by id. It runs off the state queue.
  private func tokenSessions(_ store: Store) throws -> [String: TokenSession] {
    // The live sessions come first, so a session that is removed between the two reads is in one of them.
    let live = queue.sync { entries.mapValues { tokenSession($0) } }
    return try store.removedTokenSessions().merging(live) { $1 }
  }

  /// An imported session's transcript also holds requests from before the import, which this leaves out.
  private func tokensSinceCreation(_ session: TokenSession, through: Int64, _ store: Store) throws -> TokenTotal {
    try store.tokenTotal(session: session.session, from: session.created ?? 0, through: through)
  }

  private func costToMerge(_ session: TokenSession, _ store: Store) throws -> SessionCost? {
    try session.costToMerge { try tokensSinceCreation(session, through: $0, store) }
  }

  /// The work sessions whose PR merged at or after `since`, with what sbd has stored of their tokens. It runs off the
  /// state queue.
  func mergedSessions(since: Int64) throws -> [MergedSession] {
    let store = try Store(path: home.database)
    return try tokenSessions(store).values.compactMap { session in
      guard session.kind == .work, let merged = session.mergedAfterCreation, merged >= since,
        let cost = try costToMerge(session, store)
      else { return nil }
      return MergedSession(merged: merged, cost: cost)
    }
  }
}
