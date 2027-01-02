import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let text = "From the transcript"

/// Checks the answer of a request that found no transcript.
private func expectEmpty(
  _ op: String, _ response: Response, sourceLocation: SourceLocation = #_sourceLocation
) {
  switch op {
  case "reply":
    #expect(response.error?.contains("has no reply yet") == true, "\(response)", sourceLocation: sourceLocation)
  case "item-context":
    #expect(response.result?["steps"]?.array?.isEmpty == true, "\(response)", sourceLocation: sourceLocation)
  default: #expect(response.result?.array?.isEmpty == true, "\(response)", sourceLocation: sourceLocation)
  }
}

private func expectUnread(
  _ response: Response, sourceLocation: SourceLocation = #_sourceLocation
) {
  #expect(!response.ok, sourceLocation: sourceLocation)
  #expect(
    response.error?.contains("mini is not connected") == true, "\(response.error ?? "")", sourceLocation: sourceLocation
  )
}

/// An empty answer about a session on a host means that the host answered and has no messages.
@Suite struct SlowHostTranscriptReadTests {
  @Test(.timeLimit(.minutes(1)), arguments: transcriptOps)
  func anAnsweredReadGivesTheTranscript(op: String) throws {
    try withSlowHost { host in
      try writeReply(text, to: host.transcript)

      let response = requestTranscript(op, host.service)

      try #require(response.ok, "\(response.error ?? "")")
      #expect(response.result?.text.contains(text) == true)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: transcriptOps)
  func aTranscriptThatTheHostAnsweredIsMissingGivesAnEmptyAnswer(op: String) throws {
    try withSlowHost { host in expectEmpty(op, requestTranscript(op, host.service)) }
  }

  @Test(
    .timeLimit(.minutes(1)), arguments: transcriptOps, noAnswerShapes)
  func aReadWhoseCommandsGetNoAnswerFails(op: String, shape: String) throws {
    try withSlowHost { host in
      try writeReply(text, to: host.transcript)
      try makeUnanswered(shape, host.b, host.service)

      expectUnread(requestTranscript(op, host.service))
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: transcriptOps)
  func aTranscriptWhoseTextGetsNoAnswerFails(op: String) throws {
    try withSlowHost { host in
      try writeReply(text, to: host.transcript)
      try host.leaveTranscriptTextUnanswered()

      let response = requestTranscript(op, host.service)

      try #require(host.commands.contains { $0.isRead }, "the request never read the transcript")
      expectUnread(response)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHookReplyAnswersWhenTheHostDoesNot() throws {
    try withSlowHost { host in
      host.service.queue.sync { host.service.entries["s1"]!.facts.lastReply = "From the hook" }
      try host.reconnect()

      let response = requestTranscript("reply", host.service)

      try #require(response.ok, "\(response.error ?? "")")
      #expect(response.result?["reply"]?.string == "From the hook")
      #expect(response.result?["source"]?.string == "hook")
    }
  }

  /// The read starts after a new connection's setup. The request began before it.
  @Test(.timeLimit(.minutes(1)), arguments: [true, false])
  func aReadSearchesTheHomeFolderOfItsOwnConnection(homeMoves: Bool) throws {
    try withSlowHost { host in
      if !homeMoves { try host.reconnect() }
      let read = host.service.queue.sync {
        host.service.transcriptRead(of: "s1", within: HostReadLimit(seconds: 30))
      }
      let home = homeMoves ? try host.moveHome() : host.home
      if homeMoves { try host.reconnect() }
      let transcript = "\(home)/.claude/projects/elsewhere/u-s1.jsonl"
      try writeReply(text, to: transcript)
      try host.setUp()

      #expect(try read.run { $0?.path } == transcript)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aReadThatPassesItsLimitSendsNoFurtherCommand() throws {
    try withSlowHost { host in
      try writeReply(text, to: host.transcript)
      let limit = HostReadLimit(seconds: 5)
      let read = host.service.queue.sync { host.service.transcriptRead(of: "s1", within: limit) }
      let ended = DispatchSemaphore(value: 0)
      nonisolated(unsafe) let slowHost = host
      nonisolated(unsafe) var exists: Bool?

      #expect(throws: APIError.self) {
        try read.run { transcript in
          defer { ended.signal() }
          while !limit.hasPassed { Thread.sleep(forTimeInterval: 0.05) }
          try slowHost.clearLog()
          exists = transcript?.exists
        }
      }

      try #require(ended.wait(timeout: .now() + 20) == .success)
      #expect(exists == false, "the read found the transcript, and the late check got no answer")
      #expect(host.commands.isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: transcriptOps)
  func aSessionThatNeverStartedNeedsNoHost(op: String) throws {
    try withSlowHost { host in
      host.service.queue.sync { host.service.entries["s1"]!.session.started = false }
      host.link?.disconnect()

      expectEmpty(op, requestTranscript(op, host.service))
    }
  }

  @Test(arguments: transcriptOps)
  func aMissingTranscriptOnThisMacGivesAnEmptyAnswer(op: String) throws {
    try withService { service, home in
      try service.addLive("s1", name: "s1")
      service.queue.sync {
        service.entries["s1"]!.session.started = true
        // The search takes the account folder from this path, so it stays below the test's home.
        service.entries["s1"]!.facts.transcriptPath = "\(home.path)/account/projects/p/c-s1.jsonl"
      }
      let account = try service.queue.sync { try service.conversationAccount(of: service.entries["s1"]!.session) }
      try #require(account == "\(home.path)/account")

      expectEmpty(op, requestTranscript(op, service))
    }
  }
}
