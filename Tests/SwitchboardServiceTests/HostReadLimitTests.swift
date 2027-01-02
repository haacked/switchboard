import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

@Suite struct HostReadLimitTests {
  @Test func aReadThatEndsInTimeReturnsItsResult() throws {
    let limit = HostReadLimit(seconds: 5)

    #expect(try limit.run("the read") { "read" } == "read")
  }

  @Test func aReadThatOutlastsTheLimitThrowsAtTheDeadline() {
    let limit = HostReadLimit(seconds: 1)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }

    let started = Date()
    let error = #expect(throws: APIError.self) { try limit.run("the read") { release.wait() } }

    #expect(error.map { "\($0)" } == "the read did not finish within 1 s")
    #expect(Date().timeIntervalSince(started) < 4)
  }

  @Test(arguments: [(0, "0 s"), (0.25, "0.25 s"), (1, "1 s"), (1.5, "1.5 s"), (0.0123456789, "0.0123456789 s")])
  func theTimeoutErrorNamesTheLimit(_ seconds: Double, _ named: String) {
    let limit = HostReadLimit(seconds: seconds)
    let release = DispatchSemaphore(value: 0)
    defer { release.signal() }

    let error = #expect(throws: APIError.self) { try limit.run("the read") { release.wait() } }

    #expect(error.map { "\($0)" } == "the read did not finish within \(named)")
  }

  @Test func aReadDoesNotStartOnceTheLimitPassed() {
    let began = DispatchSemaphore(value: 0)

    #expect(throws: APIError.self) { try HostReadLimit(seconds: -1).run("the read") { began.signal() } }

    #expect(began.wait(timeout: .now() + 0.5) == .timedOut)
  }

  @Test func aReadThatFindsNothingInTimeIsNotATimeout() throws {
    let limit = HostReadLimit(seconds: 5)

    #expect(try limit.run("the read") { nil as String? } == nil)
  }

  @Test func aGatedMachineSendsNothingOnceTheLimitPassed() {
    let base = CallRecorder()
    #expect(HostReadLimit(seconds: 60).gate(base).exists("/a"))

    let gated = HostReadLimit(seconds: -1).gate(base)

    #expect(!gated.exists("/a"))
    #expect(gated.find("a", inFoldersOf: "/") == nil)
    #expect(throws: APIError.self) { try gated.run("/bin/true", [], env: nil, input: nil, timeout: nil) }
    #expect(base.calls == ["exists /a"])
    #expect(base.runs.isEmpty)
  }
}

@Suite struct SentNothingTests {
  @Test func onlyAnErrorOfWorkThatNoHostRanSaysThatNothingWasSent() {
    #expect(HostCommandNotSent(description: "closed").sentNothingToHost)
    #expect(HostCommandInvalid(description: "a NUL").sentNothingToHost)
    #expect(HostUnread(hostName: "mini", why: "closed", unsent: true).sentNothingToHost)

    #expect(!HostUnread(hostName: "mini", why: "no answer").sentNothingToHost)
    #expect(!TerminalHost.NoAnswer(description: "no answer").sentNothingToHost)
    #expect(!APIError("no answer").sentNothingToHost)
  }
}

@Suite struct RequestReadLimitTests {
  private func expectTimeout(_ op: String, of service: Service) {
    let response = requestTranscript(op, service)

    #expect(!response.ok)
    #expect(response.error?.contains("did not finish within") == true, "\(response.error ?? "")")
  }

  /// The session has no reply from a Stop hook, so `reply` has nothing to fall back on.
  @Test(arguments: transcriptOps)
  func aTranscriptReadThatOutlastsTheLimitFails(_ op: String) throws {
    try withHostService(config: ["hostReadSeconds": 0]) { service, _ in
      try service.addLive("s1", name: "s1")

      expectTimeout(op, of: service)
    }
  }

  @Test func aCommandsReadThatOutlastsTheLimitFails() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      service.slashReadSeconds = 0

      expectTimeout("slash-commands", of: service)
    }
  }
}

/// Reads this Mac's files, except that `size` or `read` gets no answer when its flag is set.
private struct UnansweredMachine: InertMachine {
  var noSize = false
  var noRead = false

  func run(_ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?) throws
    -> CommandResult
  { CommandResult(status: 0, stdout: "", stderr: "") }
  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    noRead ? nil : LocalMachine().read(path, from: offset, count: count)
  }
  func size(_ path: String) -> UInt64? { noSize ? nil : LocalMachine().size(path) }
  func exists(_ path: String) -> Bool { true }
}

/// What `skillListing` leaves in `slashListings` for each saved entry, read, deadline, and entry at the write.
@Suite struct ListingSaveTests {
  enum Saved: Sendable {
    case absent
    /// An entry whose offset the file still reaches. The file has one more listing after it.
    case reached
    /// An entry whose offset is past the end of the file, as after another file took the path.
    case outgrown
  }

  enum Unanswered: Sendable { case nothing, size, read }

  enum Left: Sendable {
    case nothing
    /// The entry that the read started from.
    case saved
    /// The state of a whole read of the file.
    case read
    /// The entry that another read saved meanwhile.
    case retry
  }

  struct Case: Sendable {
    var saved: Saved
    var unanswered = Unanswered.nothing
    /// The request's limit passed before the read ended.
    var late = false
    /// Another read saved its entry after this read started.
    var retried = false
    var leaves: Left
  }

  static let cases: [Named<Case>] = [
    Named("a first read saves its state", Case(saved: .absent, leaves: .read)),
    Named("a first read that fails saves nothing", Case(saved: .absent, unanswered: .read, leaves: .nothing)),
    Named("a late first read saves nothing", Case(saved: .absent, late: true, leaves: .nothing)),
    Named("a read from the offset saves its state", Case(saved: .reached, leaves: .read)),
    Named(
      "a read from the offset that fails keeps the entry", Case(saved: .reached, unanswered: .read, leaves: .saved)),
    Named("a size that fails keeps the entry", Case(saved: .reached, unanswered: .size, leaves: .saved)),
    Named(
      "a size that the limit cut off keeps the entry",
      Case(saved: .reached, unanswered: .size, late: true, leaves: .saved)),
    Named("a late read from the offset saves nothing", Case(saved: .reached, late: true, leaves: .saved)),
    Named(
      "a late read from the offset keeps a retry's entry",
      Case(saved: .reached, late: true, retried: true, leaves: .retry)),
    Named("a read in time replaces another read's entry", Case(saved: .reached, retried: true, leaves: .read)),
    Named("a read that starts over saves its state", Case(saved: .outgrown, leaves: .read)),
    Named(
      "a read that starts over and fails drops the entry",
      Case(saved: .outgrown, unanswered: .read, leaves: .nothing)),
    Named(
      "a read that starts over and that the limit cut off drops the entry",
      Case(saved: .outgrown, unanswered: .read, late: true, leaves: .nothing)),
    Named("a late read that starts over drops the entry", Case(saved: .outgrown, late: true, leaves: .nothing)),
    Named(
      "a late read that starts over and fails keeps a retry's entry",
      Case(saved: .outgrown, unanswered: .read, late: true, retried: true, leaves: .retry)),
    Named(
      "a late read that starts over keeps a retry's entry",
      Case(saved: .outgrown, late: true, retried: true, leaves: .retry)),
  ]

  private func listing(_ name: String, initial: Bool) -> String {
    let attachment: JSON = [
      "type": "skill_listing", "isInitial": .bool(initial), "names": [.string(name)], "content": .string("- \(name)"),
    ]
    return (["type": "attachment", "isSidechain": false, "attachment": attachment] as JSON).text + "\n"
  }

  @Test(arguments: cases)
  func aListingReadLeavesTheEntry(_ named: Named<Case>) throws {
    let c = named.value
    try withService { service, home in
      try service.addLive("s1", name: "s1")
      let path = home.path + "/u-s1.jsonl"
      let first = listing("first", initial: true)
      try (first + listing("added", initial: false)).write(toFile: path, atomically: true, encoding: .utf8)
      var whole = SkillListing.State()
      try #require(SkillListing.read(path, into: &whole, on: LocalMachine()))
      var state = SkillListing.State()
      state.commands = [SlashCommand(name: "first", description: nil, source: .listing)]
      state.offset = c.saved == .outgrown ? whole.offset + 4096 : UInt64(first.utf8.count)
      let saved = c.saved == .absent ? nil : (path: path, state: state)
      var other = SkillListing.State()
      other.commands = [SlashCommand(name: "retry", description: nil, source: .listing)]
      other.offset = whole.offset
      service.queue.sync { service.slashListings["s1"] = c.retried ? (path, other) : saved }
      let machine = UnansweredMachine(noSize: c.unanswered == .size, noRead: c.unanswered == .read)
      let transcript = ClaudeTranscript(path: path, machine: machine)

      _ = service.skillListing(
        "s1", findTranscript: { transcript }, cached: saved, within: HostReadLimit(seconds: c.late ? -1 : 60))

      let left = service.queue.sync { service.slashListings["s1"]?.state }
      switch c.leaves {
      case .nothing: #expect(left == nil)
      case .saved: #expect(left == state)
      case .read: #expect(left == whole)
      case .retry: #expect(left == other)
      }
    }
  }
}

/// The answer of `reply` for each end of its transcript read and each Stop hook before and during the read.
@Suite struct ReplyFallbackTests {
  enum Read: Sendable {
    case findsAReply, findsNone, cutOff, unanswered

    /// A part of the error when the hook said nothing either.
    var error: String {
      switch self {
      case .findsAReply, .findsNone: "has no reply yet"
      case .cutOff: "did not finish within 2 s"
      case .unanswered: "mini is not connected"
      }
    }
  }

  struct Case: Sendable {
    var read: Read
    /// The Stop hook's reply when the request starts.
    var before: String?
    /// The reply of a Stop hook that sbd records during the read.
    var during: String?
    /// Another request keeps the state queue busy when the read ends.
    var busy = false
    /// The reply and its source, or a part of the error.
    var reply: String?
    var source: String?
    var error: String?
  }

  static let fromTranscript = "From the transcript"

  static let cases: [Named<Case>] = {
    var cases: [Named<Case>] = []
    let reads = [
      (Read.findsAReply, "finds a reply"), (.findsNone, "finds none"), (.cutOff, "is cut off"),
      (.unanswered, "gets no answer"),
    ]
    for (read, readName) in reads {
      for before in [nil, "Old"] {
        for during in [nil, "New"] {
          var c = Case(read: read, before: before, during: during)
          if read == .findsAReply {
            (c.reply, c.source) = (fromTranscript, "transcript")
          } else if let hooked = during ?? before {
            (c.reply, c.source) = (hooked, "hook")
          } else {
            c.error = read.error
          }
          cases.append(
            Named(
              "the read \(readName), the hook said \(before ?? "nothing") before and \(during ?? "nothing") during", c))
        }
        // `cutOff` covers a busy queue after a read that throws.
        if read == .unanswered { continue }
        var c = Case(read: read, before: before, busy: true)
        if read == .findsAReply {
          (c.reply, c.source) = (fromTranscript, "transcript")
        } else if let before {
          (c.reply, c.source) = (before, "hook")
        } else {
          c.error = read.error
        }
        cases.append(
          Named("the read \(readName), the hook said \(before ?? "nothing") before, and the state queue is busy", c))
      }
    }
    return cases
  }()

  @Test(.timeLimit(.minutes(1)), arguments: cases)
  func replyAnswersFromTheHookAsItIsWhenTheReadEnds(_ named: Named<Case>) throws {
    let c = named.value
    try withService { service, home in
      try service.addLive("s1", name: "s1")
      service.queue.sync {
        service.entries["s1"]!.facts.lastReply = c.before
        service.entries["s1"]!.facts.turnRunning = true
      }
      let path = home.path + "/u-s1.jsonl"
      try writeReply(Self.fromTranscript, to: path)
      let release = DispatchSemaphore(value: 0)
      let queueRelease = DispatchSemaphore(value: 0)
      defer {
        release.signal()
        queueRelease.signal()
      }
      let held = service.queue.sync { Service.HookReply(service.entries["s1"]!.facts) }
      nonisolated(unsafe) let find: () throws -> (any Conversation)? = {
        if let during = c.during {
          service.queue.sync {
            service.entries["s1"]!.facts.lastReply = during
            service.entries["s1"]!.facts.turnRunning = false
          }
        }
        if c.busy {
          service.queue.async {
            // An answer that waits for this request gives the reply "Late".
            _ = queueRelease.wait(timeout: .now() + 10)
            service.entries["s1"]?.facts.lastReply = "Late"
          }
        }
        switch c.read {
        case .findsAReply: return ClaudeTranscript(path: path, machine: LocalMachine())
        case .findsNone: return nil
        case .cutOff:
          release.wait()
          return nil
        case .unanswered: throw HostUnread(hostName: "mini", why: "no answer")
        }
      }

      let answer = Result {
        try service.reply(of: "s1", held: held) {
          try HostReadLimit(seconds: c.read == .cutOff ? 2 : 60).run("the read") { try find()?.tail().lastReply }
        }
      }

      if let expected = c.error {
        let error = #expect(throws: (any Error).self) { try answer.get() }
        #expect(error.map { "\($0)".contains(expected) } == true, "\(String(describing: error))")
      } else {
        let json = try answer.get()
        #expect(json["reply"]?.string == c.reply)
        #expect(json["source"]?.string == c.source)
        #expect(json["turnRunning"]?.bool == (c.read == .findsAReply || c.during == nil))
      }
    }
  }
  @Test func aReplyFromTheTranscriptAnswersWhenTheSessionIsRemovedDuringTheRead() throws {
    try withService { service, home in
      try service.addLive("s1", name: "s1")
      let path = home.path + "/u-s1.jsonl"
      try writeReply(Self.fromTranscript, to: path)

      let held = service.queue.sync { Service.HookReply(service.entries["s1"]!.facts) }

      let answer = try service.reply(of: "s1", held: held) {
        service.queue.sync { service.entries["s1"] = nil }
        return ClaudeTranscript(path: path, machine: LocalMachine()).tail().lastReply
      }

      #expect(answer["reply"]?.string == Self.fromTranscript)
    }
  }

  @Test func aSessionRemovedDuringAReadThatFindsNoneIsAnError() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      service.queue.sync { service.entries["s1"]!.facts.lastReply = "Old" }
      let held = service.queue.sync { Service.HookReply(service.entries["s1"]!.facts) }

      let error = #expect(throws: APIError.self) {
        try service.reply(of: "s1", held: held) {
          service.queue.sync { service.entries["s1"] = nil }
          return nil
        }
      }

      #expect(error.map { "\($0)" } == "no session s1")
    }
  }
}
