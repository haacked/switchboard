import Foundation
import Testing

@testable import SwitchboardCore

/// 2026-12-20T12:00:00Z.
private let noon: Int64 = 1_797_768_000_000

private func counts(_ input: Int, _ output: Int, _ read: Int = 0, _ write: Int = 0) -> TokenCounts {
  TokenCounts(input: input, output: output, cacheRead: read, cacheWrite: write)
}

private func usageJSON(_ c: TokenCounts) -> [String: JSON] {
  [
    "input_tokens": .number(Double(c.input)), "output_tokens": .number(Double(c.output)),
    "cache_read_input_tokens": .number(Double(c.cacheRead)),
    "cache_creation_input_tokens": .number(Double(c.cacheWrite)),
  ]
}

/// An assistant line as claude writes it.
private func line(
  _ id: String?, _ usage: TokenCounts, request: String? = "r", model: String = "opus", sidechain: Bool = false,
  type: String = "assistant", uuid: String? = nil, iterations: [JSON]? = nil
) -> String {
  var used = usageJSON(usage)
  if let iterations { used["iterations"] = .array(iterations) }
  var message: [String: JSON] = ["role": "assistant", "model": .string(model), "usage": .object(used)]
  message["id"] = id.map(JSON.string)
  var line: [String: JSON] = [
    "type": .string(type), "isSidechain": .bool(sidechain), "timestamp": "2026-12-20T12:00:00.000Z",
    "message": .object(message),
  ]
  line["requestId"] = request.map(JSON.string)
  line["uuid"] = uuid.map(JSON.string)
  return JSON.object(line).text + "\n"
}

private func iteration(_ type: String, _ usage: TokenCounts, model: String? = nil) -> JSON {
  var fields = usageJSON(usage)
  fields["type"] = .string(type)
  fields["model"] = model.map(JSON.string)
  return .object(fields)
}

private func parse(_ text: String, subagentFile: Bool = false) -> [TokenRequest] {
  TokenTranscript.requests(in: Data(text.utf8), subagentFile: subagentFile, now: 7)
}

@Suite struct TokenTranscriptTests {
  @Test func anAssistantLineGivesItsRequest() {
    #expect(
      parse(line("m1", counts(1, 2, 3, 4)))
        == [TokenRequest(key: "m1 r", t: noon, model: "opus", usage: counts(1, 2, 3, 4))])
  }

  @Test func onlyRealAssistantLinesWithUsageCount() {
    let text =
      line("m1", counts(1, 1), type: "user") + line("m2", counts(1, 1), model: "<synthetic>")
      + #"{"type":"assistant","message":{"id":"m3","model":"opus"},"note":"usage"}"# + "\n"
      + #"{"type":"assistant","message":{"usage": broken"# + "\n" + line(nil, counts(1, 1))

    #expect(parse(text).isEmpty)
  }

  @Test(arguments: [(false, true), (true, false)])
  func aSidechainLineOrASubagentFileMarksASubagent(sidechain: Bool, file: Bool) {
    #expect(parse(line("m1", counts(1, 1), sidechain: sidechain), subagentFile: file).map(\.subagent) == [true])
  }

  @Test func missingIdsAndTimeHaveStandIns() {
    #expect(parse(line("m1", counts(1, 1), request: nil)).map(\.key) == ["m1 "])
    #expect(parse(line(nil, counts(1, 1), uuid: "u1")).map(\.key) == ["u1 r"])
    let untimed = line("m1", counts(1, 1)).replacingOccurrences(of: "2026-12-20T12:00:00.000Z", with: "")
    #expect(parse(untimed).map(\.t) == [7])
  }

  /// sbd adds these counts, and an overflow would crash it at every start.
  @Test func hugeAndNegativeCountsAreBounded() {
    func usage(_ output: String, _ iterations: String = "[]") -> [TokenCounts] {
      let usage = #"{"output_tokens":\#(output),"iterations":\#(iterations)}"#
      return parse(#"{"type":"assistant","message":{"id":"m1","model":"opus","usage":\#(usage)}}"#).map(\.usage)
    }
    let huge = "9223372036854775807"
    let bound = 1_000_000_000

    #expect(usage(huge) == [counts(0, bound)])
    #expect(usage("-5") == [counts(0, 0)])
    #expect(
      usage("1", #"[{"type":"message","output_tokens":\#(huge)},{"type":"message","output_tokens":\#(huge)}]"#)
        == [counts(0, 2 * bound)])
    #expect(
      usage("1", #"[{"type":"advisor_message","output_tokens":\#(huge)}]"#) == [counts(0, 1), counts(0, bound)])
  }

  @Test(arguments: ["10000-01-01T00:00:00Z", "1969-12-31T23:59:59Z"])
  func aTimeOutsideTheStorableRangeHasAStandIn(_ time: String) {
    let text = line("m1", counts(1, 1)).replacingOccurrences(of: "2026-12-20T12:00:00.000Z", with: time)
    #expect(parse(text).map(\.t) == [7])
  }

  /// The API leaves an advisor call out of the request's own counts.
  @Test func anAdvisorCallIsItsOwnRow() {
    let text = line(
      "m1", counts(4, 30, 200, 5),
      iterations: [
        iteration("message", counts(2, 10, 100, 5)), iteration("advisor_message", counts(900, 70), model: "fable"),
        iteration("message", counts(2, 20, 100, 0)),
      ])

    #expect(
      parse(text) == [
        TokenRequest(key: "m1 r", t: noon, model: "opus", usage: counts(4, 30, 200, 5)),
        TokenRequest(key: "m1 r advisor 0", t: noon, model: "fable", advisor: true, usage: counts(900, 70)),
      ])
  }

  @Test func zeroedCountsTakeTheIterationsSum() {
    let text = line("m1", counts(0, 0), iterations: [iteration("message", counts(2, 131, 300, 9))])

    #expect(parse(text).map(\.usage) == [counts(2, 131, 300, 9)])
  }

  /// The chunk of 64 bytes is shorter than a line, so each line needs a longer read.
  @Test(arguments: [64, 1 << 20])
  func aReadStopsBeforeAPartialLineAndResumesThere(chunk: Int) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/c.jsonl"
    let (first, second) = (line("m1", counts(1, 1)) + line("m2", counts(1, 1)), line("m3", counts(1, 1)))
    var keys: [String] = []
    var bytes: UInt64 = 0
    func read() {
      TokenTranscript.read(path, from: bytes, subagentFile: false, on: LocalMachine(), now: 0, chunk: chunk) {
        keys += $0.map(\.key)
        bytes = $1
      }
    }

    try write(first + second.prefix(50), to: path)
    read()
    #expect(keys == ["m1 r", "m2 r"])
    #expect(bytes == UInt64(first.utf8.count))

    try write(first + second, to: path)
    read()
    read()
    #expect(keys == ["m1 r", "m2 r", "m3 r"])

    try write(second, to: path)
    read()
    #expect(keys == ["m1 r", "m2 r", "m3 r", "m3 r"], "a shorter file is another file, so it reads from 0")
  }

  @Test func subagentFilesIncludeNestedFolders() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    for name in ["c/subagents/agent-a.jsonl", "c/subagents/workflows/w1/agent-b.jsonl"] {
      try write("", to: "\(dir)/\(name)")
    }
    for name in ["c/subagents/agent-a.meta.json", "c/tool-results/x.jsonl", "d/subagents/agent-c.jsonl"] {
      try write("", to: "\(dir)/\(name)")
    }

    #expect(
      TokenTranscript.subagentFiles(of: "\(dir)/c.jsonl", on: LocalMachine())
        == ["\(dir)/c/subagents/agent-a.jsonl", "\(dir)/c/subagents/workflows/w1/agent-b.jsonl"])
  }
}

@Suite struct TokenStoreTests {
  private func request(
    _ key: String, _ usage: TokenCounts, t: Int64 = noon, model: String = "opus", subagent: Bool = false
  ) -> TokenRequest {
    TokenRequest(key: key, t: t, model: model, subagent: subagent, usage: usage)
  }

  private func session(_ id: String) -> Session {
    Session(id: id, name: "name-\(id)", cwd: "/a", branch: "b", claudeSessionId: "c", created: 5)
  }

  private func start(_ store: Store, _ id: String, _ path: String) throws {
    try store.append(Event(session: id, t: 1, kind: "SessionStart", data: ["transcript_path": .string(path)]))
  }

  @Test func aRepeatedRequestCountsOnceWithItsLargestOutput() throws {
    try withStore { store in
      let lines = [request("k", counts(1, 5)), request("k", counts(1, 9)), request("k", counts(1, 2))]

      try store.save(tokenRequests: lines, session: "s1", path: "/a", bytes: 10)

      let row = try #require(try store.tokenRows()["s1"]?.first)
      #expect(row.requests == 1)
      #expect(row.usage == counts(1, 9))
      #expect(try store.tokenBytes("/a") == 10)
      #expect(try store.tokenBytes("/b") == 0)
    }
  }

  /// An account move copies a transcript, and a fork copies its lines into another session's.
  @Test func aCopyInAnotherFileOrSessionAddsNothing() throws {
    try withStore { store in
      try store.save(tokenRequests: [request("k", counts(1, 5))], session: "s1", path: "/a", bytes: 10)
      let before = try store.tokenRows()

      try store.save(tokenRequests: [request("k", counts(1, 5))], session: "s1", path: "/b", bytes: 10)
      try store.save(
        tokenRequests: [request("k", counts(1, 5), t: noon + 86_400_000)], session: "s2", path: "/c", bytes: 10)

      #expect(try store.tokenRows() == before)
    }
  }

  @Test func rowsSplitByDayModelAndSubagentAndSinceIncludesItsOwnTime() throws {
    try withStore { store in
      let day: Int64 = 86_400_000
      try store.save(
        tokenRequests: [
          request("a", counts(1, 1)), request("b", counts(1, 2)), request("c", counts(1, 4), subagent: true),
          request("d", counts(1, 8), model: "haiku"), request("e", counts(1, 16), t: noon + 2 * day),
        ], session: "s1", path: "/a", bytes: 1)

      let rows = try #require(try store.tokenRows()["s1"])
      #expect(rows.map(\.usage.output) == [8, 3, 4, 16])
      #expect(rows.map(\.requests) == [1, 2, 1, 1])
      #expect(rows.map(\.subagent) == [false, false, true, false])
      let format = Wait.formatter("yyyy-MM-dd", .current)
      #expect(rows.last?.day == format.string(from: Date(timeIntervalSince1970: Double(noon + 2 * day) / 1000)))
      #expect(try store.tokenRows(since: noon + 2 * day)["s1"]?.map(\.usage.output) == [16])
      #expect(try store.tokenRows(since: noon + 2 * day + 1).isEmpty)
    }
  }

  @Test func theFirstRecordTakesEveryTranscriptOfTheEventLogInOrder() throws {
    try withStore { store in
      for path in ["/z", "/a", "/z"] { try start(store, "s1", path) }
      try store.append(Event(session: "s1", t: 1, kind: "SessionStart", data: [:]))
      try start(store, "s2", "/other")

      try store.recordTranscripts(session: "s1", path: "/new")
      try store.recordTranscripts(session: "s1", path: "/new")

      #expect(try store.transcripts().map(\.path) == ["/z", "/a", "/new"])
    }
  }

  @Test func aTotalIncludesBothOfItsEnds() throws {
    try withStore { store in
      try store.save(
        tokenRequests: [
          request("a", counts(1, 1)), request("b", counts(2, 2), t: noon + 5), request("c", counts(4, 4), t: noon + 6),
        ], session: "s1", path: "/a", bytes: 1)
      func total(_ session: String, _ from: Int64, _ through: Int64) throws -> TokenTotal {
        try store.tokenTotal(session: session, from: from, through: through)
      }

      #expect(try total("s1", 0, .max) == TokenTotal(requests: 3, usage: counts(7, 7)))
      #expect(try total("s1", noon, noon + 5) == TokenTotal(requests: 2, usage: counts(3, 3)))
      #expect(try total("s1", noon + 1, .max) == TokenTotal(requests: 2, usage: counts(6, 6)))
      #expect(try total("s2", 0, .max) == TokenTotal())
    }
  }

  /// A host's transcript path names a file on the host.
  @Test func aRemovalOfAnUnreadSessionKeepsItsInfoAndNoTranscript() throws {
    try withStore { store in
      let s = session("s1")
      try store.save(s)
      try start(store, "s1", "/a")
      let kept = TokenSession(
        s, branch: "b", pr: nil, interventions: [Intervention(t: 4, kind: .prompt)], removed: 9)

      try store.delete(session: SessionRemoval(id: "s1", name: s.name, tokens: kept, readsTranscripts: false))

      #expect(try store.transcripts().isEmpty)
      #expect(try store.removedTokenSessions() == ["s1": kept])
    }
  }

  /// The removal deletes the events that name the transcripts, so it records them first.
  @Test func aRemovalKeepsTheTotalsTheTranscriptsAndWhatTheSessionWas() throws {
    try withStore { store in
      let s = session("s1")
      try store.save(s)
      try start(store, "s1", "/a")
      try store.save(tokenRequests: [request("k", counts(1, 5))], session: "s1", path: "/a", bytes: 10)
      let kept = TokenSession(s, branch: "b", pr: nil, removed: 9)

      try store.checkDeletable(session: SessionRemoval(id: "s1", name: s.name, tokens: kept))
      #expect(try store.transcripts().isEmpty)
      #expect(try store.removedTokenSessions().isEmpty)
      try store.delete(session: SessionRemoval(id: "s1", name: s.name, tokens: kept))

      #expect(try store.events(session: "s1").isEmpty)
      #expect(try store.transcripts(session: "s1").map(\.path) == ["/a"])
      #expect(try store.tokenRows()["s1"]?.first?.usage == counts(1, 5))
      #expect(try store.removedTokenSessions() == ["s1": kept])
    }
  }
}

@Suite struct SessionTokensReportTests {
  private func row(_ output: Int, subagent: Bool = false) -> TokenRow {
    TokenRow(
      day: "2026-12-20", model: "opus", subagent: subagent, advisor: false, requests: 2, usage: counts(1, output))
  }

  private func info(_ id: String) -> TokenSession {
    TokenSession(
      Session(id: id, name: "name-\(id)", cwd: "/a", branch: nil, claudeSessionId: "c", created: 5), branch: nil,
      pr: nil)
  }

  @Test func sessionsSumTheirRowsAndSortByOutput() {
    let report = SessionTokensReport.build(
      ["s1": [row(5)], "s2": [row(10), row(30, subagent: true)], "unknown": [row(99)]],
      lifetime: [:], toMerge: [:], info: ["s1": info("s1"), "s2": info("s2"), "s3": info("s3")], since: 4,
      reading: false)

    #expect(report.sessions.map(\.info.session) == ["s2", "s1"])
    #expect(report.sessions.first?.usage == counts(2, 40))
    #expect(report.sessions.first?.requests == 4)
    #expect(report.table.count == 4)
    #expect(report.table[1].hasPrefix("name-s2") && report.table[1].contains(" 75%"), "\(report.table[1])")
    #expect(report.table[3].hasPrefix("total") && report.table[3].contains(" 67%"), "\(report.table[3])")
  }

  /// `since` cuts the window. The lifetime and the span until the merge always start at the session's creation.
  @Test func theLifetimeAndTheSpanUntilTheMergeIgnoreSince() throws {
    var merged = info("s1")
    var pr = samplePR(state: .merged)
    pr.mergedAt = "1970-01-01T00:00:10Z"
    merged.pr = TokenSession.PR(pr)
    merged.interventions = [
      Intervention(t: 1, kind: .prompt), Intervention(t: 10_000, kind: .question),
      Intervention(t: 10_001, kind: .prompt),
    ]
    let lifetime = TokenTotal(requests: 9, usage: counts(9, 90))
    var through: Int64?
    let toMerge = merged.costToMerge {
      through = $0
      return TokenTotal(requests: 5, usage: counts(5, 50))
    }
    #expect(through == 10_000)

    let report = SessionTokensReport.build(
      ["s1": [row(5)]], lifetime: ["s1": lifetime], toMerge: ["s1": try #require(toMerge)], info: ["s1": merged],
      since: 10_001,
      reading: false)

    let entry = try #require(report.sessions.first)
    #expect(entry.usage == counts(1, 5))
    #expect(entry.interventions.total == 1)
    #expect(entry.lifetime == SessionCost(lifetime, merged.interventions))
    #expect(
      entry.toMerge
        == SessionCost(TokenTotal(requests: 5, usage: counts(5, 50)), Array(merged.interventions.prefix(2))))
  }

  /// A session can start on a PR that already merged. `info` creates it at 5.
  @Test(arguments: [(4, false), (5, true)]) func aMergeBeforeTheSessionsCreationIsNotItsOwn(
    _ merged: Int64, _ own: Bool
  ) {
    var session = info("s1")
    var pr = samplePR(state: .merged)
    pr.mergedAt = "1970-01-01T00:00:00Z"
    session.pr = TokenSession.PR(pr)
    session.pr?.merged = merged
    #expect((session.costToMerge { _ in TokenTotal() } != nil) == own)
  }

  @Test func aSessionWithOnlyAnInterventionHasAnEntryAndAnOpenPRHasNoSpanUntilTheMerge() throws {
    var open = info("s1")
    open.pr = TokenSession.PR(samplePR())
    open.interventions = [Intervention(t: 5, kind: .prompt)]
    func report(since: Int64) -> SessionTokensReport {
      .build([:], lifetime: [:], toMerge: [:], info: ["s1": open], since: since, reading: false)
    }

    #expect(report(since: 6).sessions.isEmpty)
    let entry = try #require(report(since: 5).sessions.first)
    #expect(entry.toMerge == nil)
    #expect(entry.lifetime.interventions.prompts == 1)
  }
}
