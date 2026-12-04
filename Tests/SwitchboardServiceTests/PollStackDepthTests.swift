import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let sessionId = "s1"

private final class BodyBox {
  let body: () -> Void
  init(_ body: @escaping () -> Void) { self.body = body }
}

/// Runs `body` on a thread whose stack is `size` bytes filled with a pattern, and returns how many bytes of the stack
/// `body` wrote. A frame that reserves more than it writes counts only the part that it wrote.
private func peakStack(size: Int = 2 << 20, _ body: @escaping () -> Void) throws -> Int {
  let pattern: UInt8 = 0xA5
  guard let memory = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), memory != MAP_FAILED
  else { throw POSIXError(.ENOMEM) }
  defer { munmap(memory, size) }
  memset(memory, Int32(pattern), size)
  var attr = pthread_attr_t()
  pthread_attr_init(&attr)
  defer { pthread_attr_destroy(&attr) }
  pthread_attr_setstack(&attr, memory, size)
  let box = Unmanaged.passRetained(BodyBox(body)).toOpaque()
  var thread: pthread_t?
  let created = pthread_create(
    &thread, &attr,
    { arg in
      Unmanaged<BodyBox>.fromOpaque(arg).takeRetainedValue().body()
      return nil
    }, box)
  guard created == 0, let thread else { throw POSIXError(POSIXErrorCode(rawValue: created) ?? .EINVAL) }
  pthread_join(thread, nil)
  let bytes = memory.assumingMemoryBound(to: UInt8.self)
  var low = 0
  while low < size, bytes[low] == pattern { low += 1 }
  return size - low
}

@Suite struct PollStackDepthTests {
  /// The poller's timer runs `cycle` on the `sbd.github` queue, whose GCD thread has a 512 KB stack that sbd can't
  /// change. A `poll` request runs the same `cycle` under `handle`, so its peak bounds the timer's. The peak leaves
  /// out the summary that `queue.async` runs later on a state-queue thread. Painting misses the part of the deepest
  /// frame that it reserves but never writes, which for `Attention.openPR` is up to 17 KB in a debug build. 64 KB of
  /// headroom covers that part and the GCD frames above `cycle`.
  static let budget = 448 * 1024

  /// A poll that clears a draft PR's conflict records a `pr` event. The request hold on the conflict then ends, and
  /// the reply decides the session's state. The event's fold then starts the turn's summary, which evaluates the
  /// session again.
  @Test func aPollThatStartsATurnSummaryFitsAGCDThread() throws {
    let h = try PollerHarness()
    let (home, service, poller) = (h.home, h.service, h.poller)
    let github = StatusReads()
    poller.client.transport = github.answer

    let cwd = "\(home.path)/work/\(sessionId)"
    try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
    var s = Session(id: sessionId, name: "widgets", cwd: cwd, claudeSessionId: "c-\(sessionId)", created: 5)
    s.started = true
    s.claudeConfigDir = "\(cwd)/claude"
    try service.store.save(s)
    let pr = PullRequest(
      id: StatusReads.prId, number: 42, url: "https://github.com/\(StatusReads.repo)/pull/42", repo: StatusReads.repo,
      title: "Count the DLQ lookups",
      draft: true, head: "haacked/dlq", headSha: "abc123", mergeable: .conflicting, checks: "SUCCESS",
      author: "haacked")
    let prJSON = try JSON(encoding: pr)
    service.queue.sync {
      service.entries[sessionId] = Service.Entry(session: s)
      _ = service.record(sessionId, "UserPromptSubmit", ["hook_event_name": "UserPromptSubmit", "prompt": "Open it."])
      _ = service.record(sessionId, "pr", ["pr": prJSON, "comments": []])
    }
    // The turn runs, so this poll's read of the PR starts no summary.
    _ = poller.poll(all: true)
    try service.queue.sync {
      // You asked the session to merge main in, so the conflict holds it in Waiting, and the Stop starts no summary.
      var ended = service.entries[sessionId]!.facts
      ended.apply(Event(session: sessionId, t: 1, kind: "Stop", data: ["last_assistant_message": "Opened #42."]))
      let conflict = Attention.unheld(s, ended, now: 1)
      try #require(conflict.reason.contains("conflicts"), "\(conflict.reason)")
      let request = InboxRequest(
        conflict, service.entries[sessionId]!.facts, message: "Merge main in.",
        until: Int64(Date().timeIntervalSince1970 * 1000) + 3_600_000, readMs: 3_600_000)
      _ = service.record(sessionId, InboxRequest.event, try JSON(encoding: request))
      _ = service.record(sessionId, "Stop", ["hook_event_name": "Stop", "last_assistant_message": "Opened #42."])
    }
    let before = service.queue.sync { service.entries[sessionId].map { ($0.summaryAttempt, $0.facts.lastState) } }
    try #require(before?.0 == 0, "the request holds the conflict, so no summary started yet")
    try #require(before?.1 == .waiting, "\(String(describing: before?.1))")

    github.mergeable = "MERGEABLE"
    var answer: Response?
    let peak = try peakStack {
      service.handle(Request(op: "poll", args: ["all": true]), origin: .mac, caller: .inProcess, hookGone: { false }) {
        answer = $0
      }
    }
    service.queue.sync {}
    service.triageJobs.waitUntilAllOperationsAreFinished()
    service.queue.sync {}

    #expect(answer?.ok == true)
    let e = try #require(service.queue.sync { service.entries[sessionId] })
    try #require(
      e.summaryAttempt != 0 && e.summaryAttempt == e.facts.lastStop, "the poll must start the turn's summary")
    try #require(!e.facts.summaryCalls.isEmpty, "the summary must run, not skip")
    #expect(peak <= Self.budget, "the poll used \(peak / 1024) KB of stack")
  }
}
