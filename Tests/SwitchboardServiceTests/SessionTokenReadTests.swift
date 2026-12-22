import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private func tokenLine(_ id: String, output: Int) -> String {
  let line: JSON = [
    "type": "assistant", "timestamp": "2026-12-20T12:00:00.000Z", "requestId": "r",
    "message": ["id": .string(id), "model": "opus", "usage": ["output_tokens": .number(Double(output))]],
  ]
  return line.text + "\n"
}

private func append(_ text: String, to path: String) throws {
  let old = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
  try (old + text).write(toFile: path, atomically: true, encoding: .utf8)
}

extension Service {
  fileprivate func start(_ id: String, _ transcript: String) throws {
    _ = try queue.sync {
      try hook([
        "session": .string(id),
        "payload": [
          "hook_event_name": "SessionStart", "session_id": .string("c-\(id)"), "transcript_path": .string(transcript),
        ],
      ])
    }
  }

  /// The output tokens of each session in the report.
  fileprivate func outputs() throws -> [String: Int] {
    #expect(tokenReader.wait(seconds: 60))
    let report = try sessionTokens([:])
    try #require(!report.reading)
    return Dictionary(uniqueKeysWithValues: report.sessions.map { ($0.info.session, $0.usage.output) })
  }
}

@Suite struct SessionTokenReadTests {
  @Test func aReportReadsOnlyWhatEachConversationGained() throws {
    try withService { service, home in
      let (first, second) = ("\(home.path)/one.jsonl", "\(home.path)/two.jsonl")
      try service.addLive("s1", name: "one")
      try service.start("s1", first)
      try append(tokenLine("m1", output: 1), to: first)
      #expect(try service.outputs() == ["s1": 1])

      // The second conversation is a fork, which copies the first one's lines.
      try service.start("s1", second)
      try append(tokenLine("m1", output: 1) + tokenLine("m2", output: 2), to: second)
      try append(tokenLine("m3", output: 4), to: first)
      #expect(try service.outputs() == ["s1": 7])
    }
  }

  @Test func theEndOfATurnReadsTheTranscriptWithoutARequest() throws {
    try withService { service, home in
      let path = "\(home.path)/one.jsonl"
      try service.addLive("s1", name: "one")
      try service.start("s1", path)
      try append(tokenLine("m1", output: 1), to: path)

      _ = try service.queue.sync {
        try service.hook(["session": "s1", "payload": ["hook_event_name": "Stop", "session_id": "c-s1"]])
      }

      #expect(service.tokenReader.wait(seconds: 60))
      #expect(try service.store.tokenRows()["s1"]?.first?.usage.output == 1)
    }
  }

  /// The SessionStart of the second conversation never reached sbd.
  @Test func theEndOfATurnRecordsAConversationWhoseStartWasLost() throws {
    try withService { service, home in
      let (first, second) = ("\(home.path)/one.jsonl", "\(home.path)/two.jsonl")
      try service.addLive("s1", name: "one")
      try service.start("s1", first)
      try append(tokenLine("m1", output: 1), to: second)

      _ = try service.queue.sync {
        try service.hook([
          "session": "s1",
          "payload": ["hook_event_name": "Stop", "session_id": "c-lost", "transcript_path": .string(second)],
        ])
      }

      #expect(try service.outputs() == ["s1": 1])
    }
  }

  /// The lines land after the last read, and the session's record and events are gone when sbd reads them.
  @Test func aRemovedSessionKeepsItsNameAndGainsItsUnreadLines() throws {
    try withService { service, home in
      let path = "\(home.path)/one.jsonl"
      try service.addLive("s1", name: "one")
      try service.start("s1", path)
      try append(tokenLine("m1", output: 1), to: path)
      #expect(try service.outputs() == ["s1": 1])
      try append(tokenLine("m2", output: 2), to: path)

      service.queue.sync { service.entries["s1"]?.facts.prNumbers = [7] }
      try service.queue.sync { try service.forgetSession("s1", resolving: []) }

      #expect(service.tokenReader.wait(seconds: 60))
      #expect(try service.store.tokenRows()["s1"]?.first?.usage.output == 3)
      let entry = try #require(try service.sessionTokens([:]).sessions.first)
      #expect(entry.info.name == "one")
      #expect(entry.info.removed != nil)
      #expect(entry.info.earlierPRs == [7])
    }
  }

  /// The request and the prompt after the merge, such as a cleanup, are not part of what the merge took.
  @Test func aMergedSessionCountsUntilItsMergeAlsoAfterItsRemoval() throws {
    try withService { service, home in
      let path = "\(home.path)/one.jsonl"
      try service.addLive("s1", name: "one")
      try service.start("s1", path)
      try append(tokenLine("m1", output: 1), to: path)
      try append(tokenLine("m2", output: 2).replacingOccurrences(of: "T12:", with: "T14:"), to: path)
      let mergedAt = "2026-12-20T13:00:00Z"
      let merged = try #require(Transcript.milliseconds(mergedAt))
      service.queue.sync {
        var pr = PullRequest(id: "p7", number: 7, url: "https://github.com/a/b/pull/7", repo: "a/b", state: .merged)
        pr.mergedAt = mergedAt
        service.entries["s1"]?.facts.pr = pr
        for (i, t) in [merged - 9, merged - 5, merged + 5].enumerated() {
          service.entries["s1"]?.facts.apply(
            Event(session: "s1", t: t, kind: "UserPromptSubmit", data: ["prompt": .string("p\(i)")]))
        }
      }
      #expect(try service.outputs() == ["s1": 3])

      func check() throws {
        let entry = try #require(try service.sessionTokens([:]).sessions.first)
        #expect(entry.lifetime.usage.output == 3)
        #expect(entry.lifetime.interventions.total == 2)
        #expect(entry.toMerge?.usage.output == 1)
        #expect(entry.toMerge?.interventions.total == 1)
        #expect(try service.mergedSessions(since: merged).map(\.cost) == [try #require(entry.toMerge)])
        #expect(try service.mergedSessions(since: merged + 1).isEmpty)
      }
      try check()
      try service.queue.sync { try service.forgetSession("s1", resolving: []) }
      try check()
    }
  }

  /// An older sbd recorded the SessionStart events and no transcripts.
  @Test func theStartReadsTheTranscriptsOfSessionsFromBeforeTheTokenTables() throws {
    try withService { service, home in
      let path = "\(home.path)/one.jsonl"
      try append(tokenLine("m1", output: 1), to: path)
      var s = makeSession("s1", name: "one")
      s.started = true
      try service.store.save(s)
      service.queue.sync { service.entries["s1"] = Service.Entry(session: s) }
      try service.store.append(
        Event(session: "s1", t: 1, kind: "SessionStart", data: ["transcript_path": .string(path)]))

      service.startTokenReads()

      #expect(service.tokenReader.wait(seconds: 60))
      #expect(try service.store.tokenRows()["s1"]?.first?.usage.output == 1)
    }
  }

  /// A host's path names a file on the host, so sbd must not open the file of that name on this Mac.
  @Test func aSessionOnAHostIsNotRead() throws {
    try withService { service, home in
      let path = "\(home.path)/one.jsonl"
      try append(tokenLine("m1", output: 1), to: path)
      var s = makeSession("s1", name: "one")
      s.host = "mini"
      s.started = true
      try service.store.save(s)
      service.queue.sync {
        service.entries["s1"] = Service.Entry(session: s)
        service.trackTokens(
          after: Event(session: "s1", t: 1, kind: "SessionStart", data: ["transcript_path": .string(path)]))
      }
      service.startTokenReads()

      #expect(try service.outputs().isEmpty)
      #expect(try service.store.transcripts().isEmpty)
    }
  }
}
