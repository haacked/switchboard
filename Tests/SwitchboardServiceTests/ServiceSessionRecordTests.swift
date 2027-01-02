import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let id = "s1"
private let docs = SessionGroup(id: "gdocs", name: "Docs", created: 2)

extension Service {
  /// Saves the groups and the sessions to the store and adds them to the service.
  fileprivate func seed(groups added: [SessionGroup] = [], _ sessions: [Session]) throws {
    try seedHistory(groups: added)
    try queue.sync { for session in sessions { try addEntry(session) } }
  }

  /// Appends the event to the session's stored events and applies it to the session's facts.
  fileprivate func apply(_ kind: String, at t: Int64, _ data: JSON = [:], to id: String = id) throws {
    try queue.sync {
      let event = try store.append(Event(session: id, t: t, kind: kind, data: data))
      entries[id]?.facts.apply(event)
    }
  }

  /// The main agent's reply that ends a turn.
  fileprivate func reply(_ text: String, at t: Int64, in id: String = id) throws {
    try apply("Stop", at: t, ["last_assistant_message": .string(text)], to: id)
  }

  fileprivate func change(_ id: String = id, _ body: (inout SessionFacts) -> Void) {
    queue.sync { if entries[id] != nil { body(&entries[id]!.facts) } }
  }

  fileprivate func forget(_ id: String = id) throws {
    try queue.sync { try forgetSession(id, resolving: []) }
  }

  fileprivate func isLive(_ id: String) -> Bool { queue.sync { entries[id] != nil } }

  /// The id that `newGroupID(using:)` returns for a generator with `seed`.
  fileprivate func groupID(seed: UInt64) throws -> String {
    var generator = SeededGenerator(state: seed)
    return try queue.sync { try newGroupID(using: &generator) }
  }
}

extension Event {
  fileprivate static func stop(_ text: String?, at t: Int64) -> Event {
    Event(session: "s1", t: t, kind: "Stop", data: ["last_assistant_message": text.map(JSON.string) ?? .null])
  }

  fileprivate static func other(_ kind: String, at t: Int64, _ data: JSON = [:]) -> Event {
    Event(session: "s1", t: t, kind: kind, data: data)
  }

  /// The transcript's reply, which sbd reads 5 ms after the session's last activity at `t`. `transcript` is the
  /// time of the transcript's last activity.
  fileprivate static func read(
    _ kind: String, _ text: String?, at t: Int64, transcript: Int64? = nil, repeated: Bool = false
  ) -> Event {
    Event(
      session: "s1", t: t + 5, kind: kind,
      data: [
        "lastReply": text.map(JSON.string) ?? .null, "lastActivity": .number(Double(t)),
        "transcriptActivity": transcript.map { .number(Double($0)) } ?? .null,
        SessionFacts.repeatedReplyKey: .bool(repeated),
      ])
  }
}

/// The stored records by session id, read through a new connection.
private func records(_ home: Home) throws -> [String: SessionRecord] {
  Dictionary(uniqueKeysWithValues: try Store(path: home.database).sessionRecords().map { ($0.id, $0) })
}

private func work(_ id: String = id, group: SessionGroup? = nil, byHand: Bool = false) -> Session {
  var s = session(id, .work)
  s.started = true
  s.group = group?.id
  s.placedByHand = byHand
  return s
}

/// A removed work session leaves a closing record, which sbd builds from the session, its facts, and its events.
@Suite struct ServiceSessionRecordTests {
  // MARK: Contents

  @Test func aRemovedSessionLeavesItsPromptRepliesCardAndPR() throws {
    try withService { service, home in
      try service.seed(groups: [historyFlags], [work(group: historyFlags)])
      try service.apply("started", at: 10, ["prompt": "Cache the flags.", "trigger": "create"])
      try service.reply("I read the code.", at: 20)
      try service.reply("I wrote the cache.", at: 30)
      try service.reply("The PR is ready.", at: 40)
      try service.apply(
        "summary", at: 50, ["title": "Review the cache", "kind": "review", "summary": "It caches each flag."])
      service.change {
        $0.pr = PullRequest(
          id: "PR_1", number: 12, url: "https://github.com/acme/widgets/pull/12", repo: "acme/widgets",
          title: "Cache the flags", state: .merged)
      }
      let before = nowMs()

      try service.forget()

      let after = nowMs()
      let record = try #require(try records(home)[id])
      #expect(record.name == "work s1")
      #expect(record.project == historyFlags.id)
      #expect(record.projectName == historyFlags.name)
      #expect(record.prompt == "Cache the flags.")
      #expect(record.replies.map(\.text) == ["I read the code.", "I wrote the cache.", "The PR is ready."])
      #expect(record.replies.map(\.t) == [20, 30, 40])
      #expect(record.card?.title == "Review the cache")
      #expect(record.card?.summary == "It caches each flag.")
      #expect(record.pr?.repo == "acme/widgets")
      #expect(record.pr?.number == 12)
      #expect(record.pr?.title == "Cache the flags")
      #expect(record.pr?.url == "https://github.com/acme/widgets/pull/12")
      #expect(record.pr?.state == .merged)
      #expect(before <= record.removed && record.removed <= after, "\(record.removed) is outside \(before)...\(after)")
    }
  }

  @Test func theRecordKeepsWhatTheSessionHeld() throws {
    try withService { service, home in
      var s = work()
      s.branch = "haacked/flag-cache"
      s.repo = "/src/widgets"
      s.parent = "sparent"
      s.created = 7
      s.claudeConfigDir = "/accounts/work"
      s.issue = IssueRef(repo: "acme/widgets", number: 9)
      s.notes = [Note(id: "n1", text: "The cache expires after an hour.", by: .claude, t: 10)]
      s.addedLinks = [ExternalLink(id: "l1", title: "Design", url: "https://example.com/design", by: .you, t: 11)]
      try service.seed([s])
      try service.apply("SessionStart", at: 5, ["transcript_path": "/accounts/work/projects/a/c-s1.jsonl"])

      try service.forget()

      let record = try #require(try records(home)[id])
      #expect(record.branch == "haacked/flag-cache")
      #expect(record.repo == "/src/widgets")
      #expect(record.parent == "sparent")
      #expect(record.created == 7)
      #expect(record.account == "/accounts/work")
      #expect(record.issue == IssueRef(repo: "acme/widgets", number: 9))
      #expect(record.notes.map(\.text) == ["The cache expires after an hour."])
      #expect(record.links.map(\.url) == ["https://example.com/design"])
      #expect(record.claudeSessionId == "c-s1")
      #expect(record.transcriptPath == "/accounts/work/projects/a/c-s1.jsonl")
      #expect(record.host == nil)
      #expect(!record.neverStarted)
      #expect(!record.backfilled)
    }
  }

  @Test func aSessionOnAHostLeavesARecordThatNamesTheHost() throws {
    try withHostService { service, home in
      var s = work()
      s.host = "mini"
      try service.seed([s])

      try service.forget()

      #expect(try records(home)[id]?.host == "mini")
    }
  }

  @Test func aSessionWithoutEventsLeavesARecordWithoutTheirText() throws {
    try withService { service, home in
      try service.seed([work()])

      try service.forget()

      let record = try #require(try records(home)[id])
      #expect(record.prompt == nil)
      #expect(record.replies.isEmpty)
      #expect(record.card == nil)
      #expect(record.pr == nil)
    }
  }

  @Test func theNewestThreeOfMoreRepliesStay() throws {
    try withService { service, home in
      try service.seed([work()])
      for n in 1...5 { try service.reply("reply \(n)", at: Int64(n * 10)) }

      try service.forget()

      let replies = try #require(try records(home)[id]).replies
      #expect(replies.map(\.text) == ["reply 3", "reply 4", "reply 5"])
      #expect(replies.map(\.t) == [30, 40, 50])
    }
  }

  /// A Stop that a later turn sends without a reply, or that a subagent sends, must not push a reply out.
  @Test(arguments: [
    Named("a subagent's reply", ["last_assistant_message": "a subagent's answer", "agent_id": "a1"] as JSON),
    Named("no message", [:] as JSON),
    Named("a null message", ["last_assistant_message": .null] as JSON),
    Named("an empty message", ["last_assistant_message": ""] as JSON),
    Named("a blank message", ["last_assistant_message": " \n"] as JSON),
  ])
  func aStopWithoutAReplyOfTheSessionDoesNotCount(_ stop: Named<JSON>) throws {
    try withService { service, home in
      try service.seed([work()])
      for n in 1...3 { try service.reply("reply \(n)", at: Int64(n * 10)) }
      for t in 41...43 { try service.apply("Stop", at: Int64(t), stop.value) }

      try service.forget()

      #expect(try records(home)[id]?.replies.map(\.text) == ["reply 1", "reply 2", "reply 3"])
    }
  }

  @Test(
    arguments: [
      Named("an import", ([.read("imported", "A", at: 10)], [.init(t: 10, text: "A")])),
      Named(
        "a reply without a Stop",
        (
          [.stop("A", at: 10), .read("reconciled", "B", at: 20)],
          [.init(t: 10, text: "A"), .init(t: 20, text: "B")]
        )),
      Named("a reply before an ack", ([.read("reconciled", "A", at: 20, transcript: 10)], [.init(t: 10, text: "A")])),
      Named(
        "a transcript without a time",
        (
          [.read("reconciled", "A", at: 20, transcript: 0)],
          [.init(t: 20, text: "A")]
        )),
      Named(
        "a repeat of the Stop",
        (
          [.stop("A\n", at: 10), .read("reconciled", "A", at: 20)],
          [.init(t: 10, text: "A\n")]
        )),
      Named(
        "a new reply with the text of the Stop",
        (
          [.stop("A", at: 10), .read("reconciled", "A", at: 20, repeated: true)],
          [.init(t: 10, text: "A"), .init(t: 20, text: "A")]
        )),
      Named(
        "a new reply with the text of the Stop, and then its own Stop",
        (
          [.stop("A", at: 10), .read("reconciled", "A", at: 20, repeated: true), .stop("A", at: 30)],
          [.init(t: 10, text: "A"), .init(t: 30, text: "A")]
        )),
      Named(
        "a new reply with the text of the Stop, and then its own prompt and Stop, which both come late",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 15, ["prompt": "P"]),
            .read("reconciled", "A", at: 20, repeated: true), .other("UserPromptSubmit", at: 30, ["prompt": "P"]),
            .stop("A", at: 40),
          ],
          [.init(t: 10, text: "A"), .init(t: 40, text: "A")]
        )),
      Named(
        "a new reply with the text of the Stop, and then the next turn's Stop with other text",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 15, ["prompt": "P"]),
            .read("reconciled", "A", at: 20, repeated: true), .other("UserPromptSubmit", at: 30, ["prompt": "P"]),
            .stop("B", at: 40),
          ],
          [.init(t: 10, text: "A"), .init(t: 20, text: "A"), .init(t: 40, text: "B")]
        )),
      Named(
        "a new reply with the text of the Stop from the middle of a turn, and then that turn's Stop",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 15, ["prompt": "P"]),
            .read("reconciled", "A", at: 20, repeated: true), .stop("B", at: 30),
          ],
          [.init(t: 10, text: "A"), .init(t: 30, text: "B")]
        )),
      Named(
        "a new reply with the text of the Stop from the middle of a turn, and then that turn's Stop with its text",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 15, ["prompt": "P"]),
            .read("reconciled", "A", at: 20, repeated: true), .stop("A", at: 30),
          ],
          [.init(t: 10, text: "A"), .init(t: 30, text: "A")]
        )),
      Named(
        "a new reply with the text of the Stop after a prompt, and then a Stop without text",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 15, ["prompt": "P"]),
            .read("reconciled", "A", at: 20, repeated: true), .stop(nil, at: 30),
          ],
          [.init(t: 10, text: "A"), .init(t: 20, text: "A")]
        )),
      Named(
        "a new reply with the text of the Stop from the middle of a turn after two prompts, and then that turn's Stop",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 12, ["prompt": "P"]),
            .other("UserPromptSubmit", at: 15, ["prompt": "P"]), .read("reconciled", "A", at: 20, repeated: true),
            .stop("B", at: 30),
          ],
          [.init(t: 10, text: "A"), .init(t: 30, text: "B")]
        )),
      Named(
        "a new reply with the text of the Stop after two prompts, and then its own Stop",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 12, ["prompt": "P"]),
            .other("UserPromptSubmit", at: 15, ["prompt": "P"]), .read("reconciled", "A", at: 20, repeated: true),
            .stop("A", at: 30),
          ],
          [.init(t: 10, text: "A"), .init(t: 30, text: "A")]
        )),
      Named(
        "a new reply with the text of the Stop after two prompts, and then a Stop without text",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 12, ["prompt": "P"]),
            .other("UserPromptSubmit", at: 15, ["prompt": "P"]), .read("reconciled", "A", at: 20, repeated: true),
            .stop(nil, at: 30),
          ],
          [.init(t: 10, text: "A"), .init(t: 20, text: "A")]
        )),
      Named(
        "a new reply with the text of the Stop after two prompts, and then the next turn's Stop with other text",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 12, ["prompt": "P"]),
            .other("UserPromptSubmit", at: 15, ["prompt": "P"]), .read("reconciled", "A", at: 20, repeated: true),
            .other("UserPromptSubmit", at: 30, ["prompt": "P"]), .stop("B", at: 40),
          ],
          [.init(t: 10, text: "A"), .init(t: 20, text: "A"), .init(t: 40, text: "B")]
        )),
      Named(
        "a new reply with the text of the Stop after two prompts, and then its own prompt and Stop, which both come late",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 12, ["prompt": "P"]),
            .other("UserPromptSubmit", at: 15, ["prompt": "P"]), .read("reconciled", "A", at: 20, repeated: true),
            .other("UserPromptSubmit", at: 30, ["prompt": "P"]), .stop("A", at: 40),
          ],
          [.init(t: 10, text: "A"), .init(t: 40, text: "A")]
        )),
      Named(
        "a new reply with the text of the Stop from the middle of a turn after a Stop without text, and then that turn's Stop",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 12, ["prompt": "P"]), .stop(nil, at: 13),
            .other("UserPromptSubmit", at: 15, ["prompt": "P"]), .read("reconciled", "A", at: 20, repeated: true),
            .stop("B", at: 30),
          ],
          [.init(t: 10, text: "A"), .init(t: 30, text: "B")]
        )),
      Named(
        "a repeat of the Stop after two prompts, and then a Stop with other text",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 12, ["prompt": "P"]),
            .other("UserPromptSubmit", at: 15, ["prompt": "P"]), .read("reconciled", "A", at: 20), .stop("B", at: 30),
          ],
          [.init(t: 10, text: "A"), .init(t: 30, text: "B")]
        )),
      Named(
        "other text after two prompts, which can be the reply of the first one, and then a Stop",
        (
          [
            .stop("A", at: 10), .other("UserPromptSubmit", at: 12, ["prompt": "P"]),
            .other("UserPromptSubmit", at: 15, ["prompt": "P"]), .read("reconciled", "mid", at: 20), .stop("B", at: 30),
          ],
          [.init(t: 10, text: "A"), .init(t: 20, text: "mid"), .init(t: 30, text: "B")]
        )),
      Named(
        "a prompt and a Stop that both come late",
        (
          [
            .read("reconciled", "A", at: 10), .other("UserPromptSubmit", at: 20, ["prompt": "P"]), .stop("A", at: 30),
          ],
          [.init(t: 30, text: "A")]
        )),
      Named(
        "a Stop that comes late",
        (
          [.read("reconciled", "A", at: 10), .stop("A\n", at: 20)],
          [.init(t: 20, text: "A\n")]
        )),
      Named(
        "a later Stop without text",
        (
          [.read("reconciled", "A", at: 10), .stop(nil, at: 20)],
          [.init(t: 10, text: "A")]
        )),
      Named(
        "no reply in the transcript",
        (
          [.stop("A", at: 10), .read("reconciled", nil, at: 20)],
          [.init(t: 10, text: "A")]
        )),
      Named(
        "two Stops with one text",
        (
          [.stop("A", at: 10), .stop("A", at: 20)],
          [.init(t: 10, text: "A"), .init(t: 20, text: "A")]
        )),
      Named(
        "more replies than the limit",
        (
          [
            .read("reconciled", "A", at: 10), .read("reconciled", "B", at: 20), .read("reconciled", "C", at: 30),
            .read("reconciled", "D", at: 40),
          ], [.init(t: 20, text: "B"), .init(t: 30, text: "C"), .init(t: 40, text: "D")]
        )),
    ] as [Named<([Event], [SessionRecord.Reply])>])
  func aReplyFromTheTranscriptCounts(_ c: Named<([Event], [SessionRecord.Reply])>) throws {
    try withService { service, home in
      let (events, replies) = c.value
      try service.seed([work()])
      for event in events { try service.apply(event.kind, at: event.t, event.data) }

      try service.forget()

      #expect(try records(home)[id]?.replies == replies)
    }
  }

  /// The transcript's text can come from the middle of a turn. A Stop then carries that turn's reply. The text stays
  /// when its turn can have ended before the Stop's turn, because it is then the only copy of that turn's reply.
  @Test(
    arguments: [
      Named(
        "a turn that is still running",
        ([.stop("A", at: 10), .stop("B", at: 20), .read("reconciled", "mid", at: 30), .stop("C", at: 40)], "ABC")),
      Named(
        "a subagent's prompt",
        (
          [
            .read("reconciled", "mid", at: 10), .other("UserPromptSubmit", at: 20, ["prompt": "P", "agent_id": "a1"]),
            .stop("A", at: 30),
          ], "A"
        )),
      Named(
        "a subagent's Stop",
        (
          [
            .read("reconciled", "mid", at: 10),
            .other("Stop", at: 20, ["last_assistant_message": "sub", "agent_id": "a1"]), .stop("A", at: 30),
          ], "A"
        )),
      Named(
        "a repeat of the text in the same turn",
        ([.read("reconciled", "mid", at: 10), .read("reconciled", "mid", at: 20), .stop("A", at: 30)], "A")),
      Named(
        "a prompt",
        (
          [
            .read("reconciled", "A", at: 10), .other("UserPromptSubmit", at: 20, ["prompt": "P"]), .stop("B", at: 30),
          ], "AB"
        )),
      Named(
        "a dropped link",
        ([.read("reconciled", "A", at: 10), .other("link_down", at: 20), .stop("B", at: 30)], "AB")),
      Named(
        "a dropped link and a repeat",
        (
          [
            .read("reconciled", "A", at: 10), .other("link_down", at: 20), .read("reconciled", "A", at: 30),
            .stop("B", at: 40),
          ], "AB"
        )),
      Named(
        "a dropped link in the middle of a turn",
        (
          [.stop("A", at: 10), .other("link_down", at: 20), .read("reconciled", "mid", at: 30), .stop("B", at: 40)],
          "AB"
        )
      ),
      Named(
        "a Stop without text",
        ([.read("reconciled", "A", at: 10), .stop(nil, at: 20), .stop("B", at: 30)], "AB")),
      Named("an import", ([.read("imported", "A", at: 10), .stop("B", at: 20)], "AB")),
      Named(
        "the text of a turn that sent no Stop, read after the next prompt",
        (
          [
            .other("UserPromptSubmit", at: 10, ["prompt": "P"]), .other("link_down", at: 20),
            .other("UserPromptSubmit", at: 30, ["prompt": "P"]), .read("reconciled", "A", at: 40), .stop("B", at: 50),
          ], "AB"
        )),
      Named(
        "text read after a Stop without text",
        ([.stop(nil, at: 10), .read("reconciled", "A", at: 20), .stop("B", at: 30)], "AB")),
      Named(
        "a prompt and text of the same turn, both after a dropped link",
        (
          [
            .other("UserPromptSubmit", at: 10, ["prompt": "P"]), .stop("A", at: 20), .other("link_down", at: 30),
            .other("UserPromptSubmit", at: 40, ["prompt": "P"]),
            .read("reconciled", "mid", at: 50), .stop("B", at: 60),
          ], "AB"
        )),
      Named(
        "texts without a Stop, as from Codex without hooks",
        ([.read("reconciled", "A", at: 10), .read("reconciled", "B", at: 20)], "AB")),
    ] as [Named<([Event], String)>])
  func textFromTheMiddleOfATurnGivesWayToItsReply(_ c: Named<([Event], String)>) throws {
    try withService { service, home in
      let (events, replies) = c.value
      try service.seed([work()])
      for event in events { try service.apply(event.kind, at: event.t, event.data) }

      try service.forget()

      #expect(try records(home)[id]?.replies.map(\.text).joined() == replies)
    }
  }

  /// The `events` request cuts a string after `Event.slimStringLimit` characters. The record keeps it whole.
  @Test func aLongPromptAndReplyStayWhole() throws {
    try withService { service, home in
      let prompt = String(repeating: "p", count: Event.slimStringLimit * 3)
      let reply = String(repeating: "r", count: Event.slimStringLimit * 3)
      try service.seed([work()])
      try service.apply("started", at: 10, ["prompt": .string(prompt)])
      try service.reply(reply, at: 20)

      try service.forget()

      let record = try #require(try records(home)[id])
      #expect(record.prompt == prompt)
      #expect(record.replies.map(\.text) == [reply])
    }
  }

  @Test func theFirstStartGivesThePrompt() throws {
    try withService { service, home in
      try service.seed([work()])
      try service.apply("started", at: 10, ["prompt": "Cache the flags."])
      try service.apply("resumed", at: 20, ["prompt": "Go on."])
      try service.apply("started", at: 30, ["prompt": "Start over."])

      try service.forget()

      #expect(try records(home)[id]?.prompt == "Cache the flags.")
    }
  }

  @Test func theRecordHoldsNoTextOfAnotherSession() throws {
    try withService { service, home in
      try service.seed([work(), work("s2")])
      try service.apply("started", at: 10, ["prompt": "Cache the flags."], to: "s2")
      try service.reply("I wrote the cache.", at: 20, in: "s2")

      try service.forget()

      let all = try records(home)
      #expect(Array(all.keys) == [id])
      #expect(all[id]?.prompt == nil)
      #expect(all[id]?.replies.isEmpty == true)
    }
  }

  @Test(arguments: [
    Named("no prompt", [:] as JSON), Named("a null prompt", ["prompt": .null] as JSON),
    Named("a blank prompt", ["prompt": " \n"] as JSON), Named("a prompt that is no text", ["prompt": 7] as JSON),
  ])
  func aStartWithoutAPromptLeavesItToTheNextSource(_ start: Named<JSON>) throws {
    try withService { service, home in
      var followup = work("s2")
      followup.followup = Followup(prompt: "Tidy up the cache.")
      followup.followup?.started = 9
      try service.seed([work(), followup, work("s3")])
      for session in [id, "s2", "s3"] { try service.apply("started", at: 10, start.value, to: session) }
      try service.apply("started", at: 20, ["prompt": "Cache the flags."])

      for session in [id, "s2", "s3"] { try service.forget(session) }

      let all = try records(home)
      #expect(all[id]?.prompt == "Cache the flags.")
      #expect(all["s2"]?.prompt == "Tidy up the cache.")
      #expect(all["s3"] != nil)
      #expect(all["s3"]?.prompt == nil)
    }
  }

  @Test(arguments: [["triage", "summary"], ["summary", "triage"]])
  func theNewestTitledCardOfEitherKindStays(_ kinds: [String]) throws {
    try withService { service, home in
      try service.seed([work()])
      try service.apply(kinds[0], at: 10, ["title": "Older", "kind": "review", "summary": "The older card."])
      try service.apply(kinds[1], at: 20, ["title": "Newer", "kind": "review", "summary": "The newer card."])
      try service.apply("triage", at: 30, ["stop": 3, "skipped": "no quota left"])
      try service.apply("triage", at: 40, ["stop": 3, "error": "timed out"])
      try service.apply("summary", at: 50, ["title": " ", "kind": "review", "summary": "No title."])
      // A new prompt clears the card from the facts.
      try service.apply("UserPromptSubmit", at: 60, ["prompt": "Go on."])

      try service.forget()

      #expect(try records(home)[id]?.card == SessionRecord.Card(title: "Newer", summary: "The newer card."))
    }
  }

  @Test func theLinksThatTheSessionShowedStay() throws {
    try withService { service, home in
      var s = work()
      s.hiddenLinks = ["https://example.com/hidden"]
      try service.seed([s])
      service.change {
        $0.links = ["shown", "hidden"].map {
          ExternalLink(id: $0, title: $0, url: "https://example.com/\($0)", by: .found, t: 1)
        }
      }

      try service.forget()

      #expect(try records(home)[id]?.links.map(\.url) == ["https://example.com/shown"])
    }
  }

  // MARK: Events that can't be read

  /// The newest event of each kind has data that is not JSON, or JSON of another shape.
  @Test(arguments: ["{\"last_assistant_message\": \"cut o", "", "[1, 2]", "null", "{\"title\": {}, \"prompt\": []}"])
  func anEventThatDoesNotDecodeIsSkipped(_ data: String) throws {
    try withService { service, home in
      try service.seed([work()])
      for kind in ["started", "Stop", "triage", "summary"] { try service.apply(kind, at: 5) }
      try changeSchema(home, "UPDATE events SET data = '\(data)'")
      try service.apply("started", at: 10, ["prompt": "Cache the flags."])
      try service.reply("I wrote the cache.", at: 20)
      try service.apply("summary", at: 30, ["title": "Review", "kind": "review", "summary": "Ready."])
      for kind in ["started", "Stop", "triage", "summary"] { try service.apply(kind, at: 40) }
      try changeSchema(home, "UPDATE events SET data = '\(data)' WHERE t = 40")

      try service.forget()

      #expect(!service.isLive(id))
      let record = try #require(try records(home)[id])
      #expect(record.prompt == "Cache the flags.")
      #expect(record.replies == [SessionRecord.Reply(t: 20, text: "I wrote the cache.")])
      #expect(record.card == SessionRecord.Card(title: "Review", summary: "Ready."))
    }
  }

  /// The deletes name no `data` column, so only the read of the events fails.
  @Test func aFailedReadOfTheEventsRefusesTheRemoval() throws {
    try withService { service, home in
      try service.seed([work()])
      try service.reply("I wrote the cache.", at: 20)
      try changeSchema(home, "ALTER TABLE events RENAME COLUMN data TO payload")

      #expect(throws: APIError.self) { try service.forget() }

      #expect(service.isLive(id))
      try changeSchema(home, "ALTER TABLE events RENAME COLUMN payload TO data")
      let store = try Store(path: home.database)
      #expect(try store.sessions().map(\.id) == [id])
      #expect(try store.events(session: id).map(\.kind) == ["Stop"])
      #expect(try store.sessionRecords().isEmpty)
    }
  }

  // MARK: Which sessions leave one

  @Test(arguments: [SessionKind.manager, .chat, .operator])
  func aSessionThatIsNotWorkLeavesNoRecord(_ kind: SessionKind) throws {
    try withService { service, home in
      try service.seed([session(id, kind)])
      try service.apply("started", at: 10, ["prompt": "What is open?"])
      try service.reply("Two PRs.", at: 20)

      try service.forget()

      #expect(!service.isLive(id))
      #expect(try records(home).isEmpty)
    }
  }

  @Test func aSessionInNoProjectLeavesARecordWithANullProject() throws {
    try withService { service, home in
      try service.seed(groups: [historyFlags], [work()])

      try service.forget()

      let record = try #require(try records(home)[id])
      #expect(record.project == nil)
      #expect(record.projectName == nil)
    }
  }

  @Test func aFollowupThatNeverStartedLeavesARecordThatSaysSo() throws {
    try withService { service, home in
      var s = work(group: historyFlags)
      s.started = false
      s.cwd = ""
      s.followup = Followup(prompt: "Tidy up the cache.")
      try service.seed(groups: [historyFlags], [s])

      try service.accepted("followup-rm", ["session": .string(id)])

      let record = try #require(try records(home)[id])
      #expect(record.neverStarted)
      #expect(record.prompt == "Tidy up the cache.")
      #expect(record.project == historyFlags.id)
      #expect(record.replies.isEmpty)
    }
  }

  @Test func aFollowupThatStartedLeavesAnOrdinaryRecord() throws {
    try withService { service, home in
      var s = work()
      s.followup = Followup(prompt: "Tidy up the cache.")
      s.followup?.started = 9
      try service.seed([s])
      try service.apply("started", at: 10, ["prompt": "Tidy up the cache.", "trigger": "followup"])

      try service.forget()

      let record = try #require(try records(home)[id])
      #expect(!record.neverStarted)
      #expect(record.prompt == "Tidy up the cache.")
    }
  }

  // MARK: A record that can't be saved

  @Test func aRecordThatCannotBeSavedLeavesTheSessionAndItsEvents() throws {
    try withService { service, home in
      try service.seed([work()])
      try service.reply("I wrote the cache.", at: 20)
      try refuseRecordSaves(home)

      #expect(throws: APIError.self) { try service.forget() }

      #expect(service.isLive(id))
      #expect(service.queue.sync { service.removedNames[id] } == nil)
      let store = try Store(path: home.database)
      #expect(try store.sessions().map(\.id) == [id])
      #expect(try store.events(session: id).map(\.kind) == ["Stop"])
      #expect(try store.removedSessions().isEmpty)
      #expect(try store.sessionRecords().isEmpty)
    }
  }

  /// `rm` runs this check before it stops a pane or removes the worktree.
  @Test func theCheckBeforeARemovalRefusesARecordThatCannotBeSaved() throws {
    try withService { service, home in
      try service.seed([work()])
      try refuseRecordSaves(home)

      #expect(throws: APIError.self) {
        try service.queue.sync { try service.store.checkDeletable(session: service.removal(id, resolving: [])) }
      }
    }
  }

  private func refuseRecordSaves(_ home: Home) throws {
    try changeSchema(
      home,
      "CREATE TRIGGER refuse_record BEFORE INSERT ON session_records BEGIN SELECT RAISE(ABORT, '\(refusedSave)'); END;")
  }

  // MARK: Removed and merged projects

  @Test func removingAProjectKeepsItsRecords() throws {
    try withService { service, home in
      try service.seed(groups: [historyFlags], [work(group: historyFlags)])
      try service.forget()

      try service.accepted("group-rm", ["group": .string(historyFlags.id)])

      let record = try #require(try records(home)[id])
      #expect(service.queue.sync { service.groups[historyFlags.id] } == nil)
      #expect(record.project == historyFlags.id)
      #expect(record.projectName == historyFlags.name)
    }
  }

  /// Flags holds two sessions that the user placed, so it stays when Docs merges into it. `linked` depends on a
  /// session of Flags, which makes sbd suggest the merge. Each project has a removed session, and so does no project.
  private func seedMerge(_ service: Service, docsAlsoHas stays: Session? = nil) throws {
    let gone = [work("sgone1", group: docs), work("sgone2", group: historyFlags), work("sgone3")]
    let live = [work("skept1", group: historyFlags, byHand: true), work("skept2", group: historyFlags, byHand: true)]
    let linked = work("slinked", group: docs)
    try service.seed(groups: [historyFlags, docs], gone + live + [linked] + (stays.map { [$0] } ?? []))
    service.change(linked.id) {
      $0.dependencies = [Dependency(via: .stack, repo: "acme/widgets", number: 12, session: "skept1")]
    }
    for session in gone { try service.forget(session.id) }
  }

  private let merge: JSON = ["accept": .string("merge:\([historyFlags.id, docs.id].sorted().joined(separator: ":"))")]

  @Test func aMergeMovesTheRecordsToTheKeptProject() throws {
    try withService { service, home in
      try seedMerge(service)

      try service.accepted("group-suggest", merge)

      #expect(service.queue.sync { service.groups.keys.sorted() } == [historyFlags.id])
      let all = try records(home)
      #expect(all["sgone1"]?.project == historyFlags.id)
      #expect(all["sgone1"]?.projectName == historyFlags.name)
      #expect(all["sgone2"]?.project == historyFlags.id)
      #expect(all.count == 3)
      let unplaced = try #require(all["sgone3"])
      #expect(unplaced.project == nil)
      #expect(unplaced.projectName == nil)
    }
  }

  @Test func aMergeThatCannotMoveTheRecordsKeepsTheOtherProject() throws {
    try withService { service, home in
      try seedMerge(service)
      try changeSchema(
        home,
        "CREATE TRIGGER refuse_move BEFORE UPDATE ON session_records BEGIN SELECT RAISE(ABORT, '\(refusedSave)'); END;")

      let answer = service.handleOnLargeStack(Request(op: "group-suggest", args: merge))

      #expect(!answer.ok)
      #expect(service.queue.sync { service.groups.keys.sorted() } == [historyFlags.id, docs.id].sorted())
      #expect(try Store(path: home.database).groups().map(\.id) == [historyFlags.id, docs.id].sorted())
      let record = try #require(try records(home)["sgone1"])
      #expect(record.project == docs.id)
      #expect(record.projectName == docs.name)
    }
  }

  /// A session that the user placed in Docs keeps Docs alive, so Docs keeps its records too.
  @Test func aMergeThatLeavesTheOtherProjectMovesNoRecord() throws {
    try withService { service, home in
      try seedMerge(service, docsAlsoHas: work("sstays", group: docs, byHand: true))

      try service.accepted("group-suggest", merge)

      #expect(service.queue.sync { service.entries["slinked"]?.session.group } == historyFlags.id)
      #expect(service.queue.sync { service.groups.keys.sorted() } == [historyFlags.id, docs.id].sorted())
      #expect(try records(home)["sgone1"]?.project == docs.id)
    }
  }

  // MARK: Project ids

  private static let seed: UInt64 = 20_261_222

  /// The tests below rely on this: the same seed and the same taken ids give the same id.
  @Test func oneSeedGivesOneProjectId() throws {
    try withService { service, _ in
      let first = try service.groupID(seed: Self.seed)

      #expect(try service.groupID(seed: Self.seed) == first)
      #expect(first.hasPrefix("g"), "\(first)")
    }
  }

  @Test func aNewProjectNeverGetsTheIdOfALiveProjectOrOfAChat() throws {
    try withService { service, _ in
      let first = try service.groupID(seed: Self.seed)
      try service.seed(groups: [SessionGroup(id: first, name: "Flags", created: 1)], [])
      let second = try service.groupID(seed: Self.seed)
      var chat = session("schat", .chat)
      chat.chat = second
      try service.seed([chat])

      let third = try service.groupID(seed: Self.seed)

      #expect(Set([first, second, third]).count == 3)
    }
  }

  /// A removed project without records gives its id back, which shows that the record is what holds the id.
  @Test(arguments: [true, false])
  func aNewProjectNeverGetsTheIdOfARemovedProjectWithRecords(hasRecord: Bool) throws {
    try withService { service, _ in
      let first = try service.groupID(seed: Self.seed)
      let group = SessionGroup(id: first, name: "Flags", created: 1)
      try service.seed(groups: [group], hasRecord ? [work(group: group)] : [])
      if hasRecord { try service.forget() }
      try service.accepted("group-rm", ["group": .string(first)])

      #expect(try (service.groupID(seed: Self.seed) == first) == !hasRecord)
    }
  }

  @Test func aProjectIsNotMadeWhenTheRecordsCannotBeRead() throws {
    try withService { service, home in
      try changeSchema(home, "ALTER TABLE session_records RENAME COLUMN project TO other")

      let answer = service.handleOnLargeStack(Request(op: "group-add", args: ["name": "Flags"]))

      #expect(!answer.ok)
      #expect(service.queue.sync { service.groups.isEmpty })
    }
  }

  @Test func aRestartedServiceStillSkipsTheIdOfARemovedProjectWithRecords() throws {
    try withService { service, home in
      let first = try service.groupID(seed: Self.seed)
      let group = SessionGroup(id: first, name: "Flags", created: 1)
      try service.seed(groups: [group], [work(group: group)])
      try service.forget()
      try service.accepted("group-rm", ["group": .string(first)])

      let restarted = try Service(home: home, sbPath: "/usr/bin/true")
      defer { for link in restarted.sites.all.values.map(\.link) { link.disconnect() } }
      try restarted.load()

      #expect(try restarted.groupID(seed: Self.seed) != first)
    }
  }
}
