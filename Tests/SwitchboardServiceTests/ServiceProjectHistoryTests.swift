import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let inFlags: JSON = ["group": "Flags"]

/// `project-history` lists, searches, and shows the closing records, and `project-history-forget` deletes one.
@Suite struct ServiceProjectHistoryTests {
  // MARK: The list

  @Test func theListHoldsTheProjectsRecordsNewestFirst() throws {
    try withService { service, _ in
      try service.seedHistory(
        groups: [historyFlags, historyBilling],
        [
          historyRecord("a", removed: 1_000), historyRecord("b", removed: 3_000), historyRecord("c", removed: 2_000),
          historyRecord("other", in: historyBilling, removed: 4_000), historyRecord("loose", in: nil, removed: 5_000),
        ])

      let list = try service.history(inFlags)

      #expect(list.ids == ["b", "c", "a"])
      #expect(list.omitted == 0)
      #expect(list.unreadable == 0)
    }
  }

  @Test func aLiveProjectWithoutRecordsHasAnEmptyList() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags])

      let list = try service.history(inFlags)

      #expect(list.records.isEmpty)
      #expect(list.omitted == 0)
    }
  }

  @Test func anEntryNamesTheSessionItsPRAndItsCard() throws {
    try withService { service, _ in
      let record = historyRecord("a", removed: 7_000) {
        $0.card = SessionRecord.Card(title: "Review the cache", summary: "It caches each flag.")
        $0.replies = [SessionRecord.Reply(t: 1, text: "The PR is ready.")]
        $0.pr = SessionRecord.PR(
          repo: "acme/widgets", number: 12, title: "Cache the flags",
          url: "https://github.com/acme/widgets/pull/12", state: .merged)
      }
      try service.seedHistory(groups: [historyFlags], [record])

      let answer = try service.accepted(HistoryOp.read, inFlags)

      #expect(answer.object.map { Set($0.keys) } == ["records", "omitted", "unreadable"])
      let entry = try #require(answer["records"]?.array?.first)
      #expect(entry.object.map { Set($0.keys) } == ["id", "name", "removed", "pr", "title", "neverStarted"])

      #expect(entry["id"]?.string == "a")
      #expect(entry["name"]?.string == "work a")
      #expect(entry["removed"]?.int == 7_000)
      #expect(entry["pr"]?["number"]?.int == 12)
      #expect(entry["pr"]?["state"]?.string == PRState.merged.rawValue)
      #expect(entry["title"]?.string == "Review the cache")
      #expect(entry["neverStarted"]?.bool == false)
    }
  }

  @Test func anEntryWithoutACardShowsTheFirstLineOfTheLastReply() throws {
    try withService { service, _ in
      let record = historyRecord("a") {
        $0.replies = [
          SessionRecord.Reply(t: 1, text: "I read the code."),
          SessionRecord.Reply(t: 2, text: "The PR is ready.\n\nIt caches each flag."),
        ]
      }
      try service.seedHistory(groups: [historyFlags], [record])

      #expect(try service.history(inFlags).records.first?.title == "The PR is ready.")
    }
  }

  @Test func aLongFirstLineIsCutToOneLength() throws {
    try withService { service, _ in
      let records = [("a", 5_000), ("b", 9_000)].map { id, length in
        historyRecord(id) { $0.replies = [SessionRecord.Reply(t: 1, text: String(repeating: "x", count: length))] }
      }
      try service.seedHistory(groups: [historyFlags], records)

      let lengths = try service.history(inFlags).records.compactMap { $0.title?.count }

      #expect(lengths.count == 2)
      #expect(Set(lengths).count == 1, "\(lengths)")
      #expect(lengths.allSatisfy { 0 < $0 && $0 < 1_000 }, "\(lengths)")
    }
  }

  @Test func anEntryLeavesOutTheRecordsLongText() throws {
    try withService { service, _ in
      let record = historyRecord("a") {
        $0.prompt = "prompt-text"
        $0.replies = [SessionRecord.Reply(t: 1, text: "First line.\nreply-text")]
        $0.notes = [Note(id: "n1", text: "note-text", by: .claude, t: 1)]
      }
      try service.seedHistory(groups: [historyFlags], [record])

      let answer = try service.accepted(HistoryOp.read, inFlags).text

      #expect(answer.contains("First line."), "\(answer)")
      for text in ["prompt-text", "reply-text", "note-text"] { #expect(!answer.contains(text), "\(answer)") }
    }
  }

  @Test func aFollowupThatNeverStartedSaysSo() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a") { $0.neverStarted = true }])

      #expect(try service.history(inFlags).records.first?.neverStarted == true)
    }
  }

  // MARK: The limit

  private func many(_ count: Int) -> [SessionRecord] {
    (1...count).map { n in
      historyRecord("s\(n)", removed: Int64(n)) { $0.prompt = n.isMultiple(of: 2) ? "Even work." : "Odd work." }
    }
  }

  @Test func theDefaultLimitListsTheNewest50AndCountsTheRest() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], many(53))

      let list = try service.history(inFlags)

      #expect(list.ids == (4...53).reversed().map { "s\($0)" })
      #expect(list.omitted == 3)
    }
  }

  @Test(arguments: [(2, 3), (5, 0), (9, 0)])
  func aLimitListsThatManyAndCountsTheRest(limit: Int, omitted: Int) throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], many(5))

      let list = try service.history(["group": "Flags", "limit": .number(Double(limit))])

      #expect(list.ids == ["s5", "s4", "s3", "s2", "s1"].prefix(limit).map { $0 })
      #expect(list.omitted == omitted)
    }
  }

  /// The count covers the records that match, so it tells how many more a larger limit would list.
  @Test func theLimitAppliesAfterTheSearch() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], many(8))

      let list = try service.history(["group": "Flags", "search": "even", "limit": 3])

      #expect(list.ids == ["s8", "s6", "s4"])
      #expect(list.omitted == 1)
    }
  }

  @Test(arguments: [0, -1, 1.5, "ten"] as [JSON])
  func aLimitThatIsNoPositiveWholeNumberIsRefused(_ limit: JSON) throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], many(2))

      #expect(try service.refusal(HistoryOp.read, ["group": "Flags", "limit": limit]).contains("limit"))
    }
  }

  // MARK: Search

  /// The records of Flags that the search finds.
  private func found(_ search: String, in records: [SessionRecord]) throws -> [String] {
    var ids: [String] = []
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], records)
      ids = try service.history(["group": "Flags", "search": .string(search)]).ids
    }
    return ids
  }

  @Test(arguments: [
    Named("name", historyRecord("hit") { $0.name = "the zebra work" }),
    Named("prompt", historyRecord("hit") { $0.prompt = "Feed the zebra." }),
    Named(
      "an older reply",
      historyRecord("hit") {
        $0.replies = [SessionRecord.Reply(t: 1, text: "Fed the zebra."), SessionRecord.Reply(t: 2, text: "Done.")]
      }),
    Named("card title", historyRecord("hit") { $0.card = SessionRecord.Card(title: "Pet the zebra", summary: "") }),
    Named(
      "card summary",
      historyRecord("hit") { $0.card = SessionRecord.Card(title: "Pet it", summary: "The zebra is fed.") }),
    Named("note", historyRecord("hit") { $0.notes = [Note(id: "n1", text: "The zebra bites.", by: .you, t: 1)] }),
    Named("branch", historyRecord("hit") { $0.branch = "haacked/zebra-feed" }),
    Named(
      "PR title",
      historyRecord("hit") {
        $0.pr = SessionRecord.PR(
          repo: "acme/widgets", number: 12, title: "Feed the zebra", url: "https://example.com/12", state: .open)
      }),
  ])
  func aSearchReadsEachField(_ hit: Named<SessionRecord>) throws {
    let records = [hit.value, historyRecord("miss") { $0.prompt = "Feed the lion." }]

    #expect(try found("ZeBra", in: records) == ["hit"])
  }

  @Test func aSearchNeedsEveryWordInAnyFieldAndOrder() throws {
    let records = [
      historyRecord("both") {
        $0.prompt = "Cache the flags."
        $0.branch = "haacked/rollout"
      },
      historyRecord("one") { $0.prompt = "Cache the flags." },
      historyRecord("two") { $0.branch = "haacked/rollout" },
    ]

    #expect(try found("  rollout   CACHE ", in: records) == ["both"])
  }

  @Test(arguments: [
    Named("%", ("100%", "It is 100% done.", "It is 100 done.")),
    Named("% alone", ("%", "It is 100% done.", "It is 100 done.")),
    Named("_", ("flag_cache", "Fix flag_cache.", "Fix flag-cache.")),
    Named("backslash", (#"a\b"#, #"Open a\b now."#, "Open ab now.")),
    Named("quote", (#""flags""#, #"Cache "flags" now."#, "Cache flags now.")),
    Named("slash", ("a/b", "Open a/b now.", "Open a-b now.")),
    Named("SQL quote", ("it's", "Say it's done.", "Say its done.")),
    Named("accented letter in another case", ("CAFÉ", "Open the café.", "Open the cafe.")),
  ])
  func aSearchMatchesItsCharactersThemselves(_ texts: Named<(String, String, String)>) throws {
    let (search, hit, miss) = texts.value

    let ids = try found(
      search, in: [historyRecord("hit") { $0.prompt = hit }, historyRecord("miss") { $0.prompt = miss }])

    #expect(ids == ["hit"])
  }

  /// A search of the stored JSON as one string would find each of these.
  @Test(arguments: ["replies", "transcriptPath", "hidden-account", "hidden-folder", "nflags"])
  func aSearchReadsNoOtherPartOfTheRecord(_ search: String) throws {
    try withService { service, _ in
      let record = historyRecord("a") {
        $0.prompt = "Cache:\nflags"
        $0.account = "/accounts/hidden-account"
        $0.transcriptPath = "/hidden-folder/c.jsonl"
      }
      try service.seedHistory(groups: [historyFlags], [record])
      try #require(try service.history(["group": "Flags", "search": "flags"]).ids == ["a"])

      #expect(try service.history(["group": "Flags", "search": .string(search)]).ids.isEmpty)
    }
  }

  // MARK: Since

  @Test func sinceListsOnlyTheRecordsRemovedAfterIt() throws {
    try withService { service, _ in
      let day = { (text: String) in try #require(Wait.parseTime("\(text)T12:00", now: 0)) }
      try service.seedHistory(
        groups: [historyFlags],
        [
          historyRecord("old", removed: try day("2026-12-01")), historyRecord("new", removed: try day("2026-12-20")),
          historyRecord("mid", removed: try day("2026-12-10")),
        ])

      let list = try service.history(["group": "Flags", "since": "2026-12-05"])

      #expect(list.ids == ["new", "mid"])
      #expect(list.omitted == 0)
    }
  }

  /// `Wait.parseTime` alone reads a duration as a time after now, which lists nothing.
  @Test func aSinceDurationCountsBackFromNow() throws {
    try withService { service, _ in
      let day: Int64 = 86_400_000
      try service.seedHistory(
        groups: [historyFlags],
        [historyRecord("old", removed: nowMs() - 8 * day), historyRecord("new", removed: nowMs() - 6 * day)])

      #expect(try service.history(["group": "Flags", "since": "7d"]).ids == ["new"])
      #expect(try service.history(["group": "Flags", "since": " 2w "]).ids == ["new", "old"])
    }
  }

  /// A list that ignored a value of the wrong type would hold more than the request asks for.
  @Test(
    arguments: [["since": 7], ["search": 5], ["search": ["a"]], ["group": 5], ["session": 5], ["session": ""]] as [JSON]
  )
  func anArgumentOfTheWrongTypeIsRefused(_ args: JSON) throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a")])
      let request = (inFlags.object ?? [:]).merging(args.object ?? [:]) { $1 }

      _ = try service.refusal(HistoryOp.read, .object(request))
    }
  }

  @Test func aSinceThatIsNoDateIsRefusedWithItsText() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a")])

      let error = try service.refusal(HistoryOp.read, ["group": "Flags", "since": "someday"])

      #expect(error.contains("someday"), "\(error)")
    }
  }

  // MARK: Which project

  @Test(arguments: ["gflag", "Flags"])
  func aRemovedProjectIsFoundByTheIdOrTheNameInItsRecords(_ ref: String) throws {
    try withService { service, _ in
      try service.seedHistory(
        groups: [historyFlags, historyBilling], [historyRecord("a"), historyRecord("b", in: historyBilling)])
      try service.accepted("group-rm", ["group": "gflag"])

      #expect(try service.history(["group": .string(ref)]).ids == ["a"])
    }
  }

  /// The live project wins even when it has no record of its own.
  @Test(arguments: [true, false])
  func aLiveProjectWinsOverTheSameNameInTheRecords(liveHasRecord: Bool) throws {
    try withService { service, _ in
      let old = SessionGroup(id: "gold", name: "Flags", created: 1)
      try service.seedHistory(
        groups: [historyFlags], [historyRecord("before", in: old)] + (liveHasRecord ? [historyRecord("now")] : []))

      #expect(try service.history(inFlags).ids == (liveHasRecord ? ["now"] : []))
      #expect(try service.history(["group": "gold"]).ids == ["before"])
    }
  }

  /// A rename leaves the old name in the records from before it. The letter é matches in its composed and its
  /// decomposed form.
  @Test(arguments: ["Flags", "Caf\u{e9} flags", "Cafe\u{301} flags", "gflag"])
  func aRemovedProjectWithTwoNamesInItsRecordsIsOneProject(_ ref: String) throws {
    try withService { service, _ in
      let renamed = SessionGroup(id: "gflag", name: "Caf\u{e9} flags", created: 1)
      try service.seedHistory([historyRecord("a", removed: 1), historyRecord("b", in: renamed, removed: 2)])

      #expect(try service.history(["group": .string(ref)]).ids == ["b", "a"])
    }
  }

  @Test func aNameOfTwoRemovedProjectsIsRefusedWithTheirIds() throws {
    try withService { service, _ in
      let other = SessionGroup(id: "gother", name: "Flags", created: 1)
      try service.seedHistory([historyRecord("a"), historyRecord("b", in: other)])

      let error = try service.refusal(HistoryOp.read, inFlags)

      #expect(error.contains("gflag") && error.contains("gother"), "\(error)")
      #expect(try service.history(["group": "gother"]).ids == ["b"])
    }
  }

  @Test func anUnknownProjectIsRefusedWithItsName() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a")])

      let error = try service.refusal(HistoryOp.read, ["group": "Nowhere"])

      #expect(error.contains("Nowhere"), "\(error)")
    }
  }

  /// The id is exact, so it wins over a name. The live project stays reachable by its own id.
  @Test func aRemovedProjectsIdWinsOverALiveProjectsName() throws {
    try withService { service, _ in
      let old = SessionGroup(id: "gold", name: "Old", created: 1)
      let live = SessionGroup(id: "glive", name: "gold", created: 2)
      try service.seedHistory(groups: [live], [historyRecord("before", in: old), historyRecord("now", in: live)])

      #expect(try service.history(["group": "gold"]).ids == ["before"])
      #expect(try service.history(["group": "glive"]).ids == ["now"])
    }
  }

  /// A live project's old name finds it, but not while another project's records carry that name.
  @Test func theOldNameOfALiveProjectFindsItWhileNoOtherProjectHadIt() throws {
    try withService { service, _ in
      let renamed = SessionGroup(id: "gflag", name: "Feature flags", created: 1)
      try service.seedHistory(groups: [renamed], [historyRecord("a")])
      #expect(try service.history(inFlags).ids == ["a"])

      try service.seedHistory([historyRecord("b", in: SessionGroup(id: "gother", name: "Flags", created: 1))])

      let error = try service.refusal(HistoryOp.read, inFlags)
      #expect(error.contains("gflag") && error.contains("gother"), "\(error)")
    }
  }

  @Test func theCallersProjectIsTheDefault() throws {
    try withService { service, _ in
      var worker = session("s1", .work)
      worker.group = historyBilling.id
      var chat = session("schat", .chat)
      chat.chat = historyFlags.id
      try service.queue.sync { for s in [worker, chat] { try service.addEntry(s) } }
      try service.seedHistory(
        groups: [historyFlags, historyBilling], [historyRecord("a"), historyRecord("b", in: historyBilling)])

      #expect(try service.history(["caller": "s1"]).ids == ["b"])
      #expect(try service.history(["caller": "schat"]).ids == ["a"])
      #expect(try service.history(["caller": "s1", "group": "Flags"]).ids == ["a"])
      #expect(try service.history(["caller": "s1", "ungrouped": true]).ids.isEmpty)
      #expect(try service.accepted(HistoryOp.read, ["caller": "s1", "session": "a"])["id"]?.string == "a")
    }
  }

  @Test(arguments: [[:], ["group": .null], ["caller": "loose"], ["caller": "nope7"]] as [JSON])
  func aRequestThatNamesNoProjectWithoutADefaultIsRefused(_ args: JSON) throws {
    try withService { service, _ in
      try service.queue.sync { try service.addEntry(session("loose", .work)) }
      try service.seedHistory(groups: [historyFlags], [historyRecord("a"), historyRecord("b", in: nil)])

      let error = try service.refusal(HistoryOp.read, args)

      #expect(error.contains("Name a project") && error.contains("--no-project"), "\(error)")
    }
  }

  @Test func aProjectAndNoProjectTogetherAreRefused() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a")])

      #expect(try service.refusal(HistoryOp.read, ["group": "Flags", "ungrouped": true]).contains("not both"))
    }
  }

  @Test func ungroupedListsOnlyTheRecordsInNoProject() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a"), historyRecord("loose", in: nil)])

      #expect(try service.history(["ungrouped": true]).ids == ["loose"])
    }
  }

  // MARK: One record

  @Test func aSessionShowsItsFullRecord() throws {
    try withService { service, _ in
      let record = historyRecord("a") {
        $0.prompt = "Cache the flags.\nThen stop."
        $0.replies = [
          SessionRecord.Reply(t: 1, text: String(repeating: "long ", count: 2_000)),
          SessionRecord.Reply(t: 2, text: "It's \"done\"; 100%. ☕"),
        ]
        $0.card = SessionRecord.Card(title: "Review the cache", summary: "The PR is ready.")
        $0.notes = [Note(id: "n1", text: "It expires after an hour.", by: .claude, t: 1)]
        $0.links = [ExternalLink(id: "l1", title: "Design", url: "https://example.com/design", by: .you, t: 1)]
        $0.branch = "haacked/flag-cache"
        $0.transcriptPath = "/accounts/work/c.jsonl"
      }
      try service.seedHistory(groups: [historyFlags], [record, historyRecord("b")])

      #expect(try service.shownRecord("a") == record)
    }
  }

  @Test(arguments: [HistoryOp.read, HistoryOp.forget])
  func anUnknownSessionIsRefusedWithItsId(_ op: String) throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a")])

      let error = try service.refusal(op, ["session": "nope7"])

      #expect(error.contains("nope7"), "\(error)")
    }
  }

  /// A project chat's request names its project and a session, so sbd shows the record only when both match.
  @Test(arguments: ["elsewhere", "loose"])
  func aSessionOutsideTheNamedProjectIsRefused(_ outside: String) throws {
    try withService { service, _ in
      let secret = { (r: inout SessionRecord) in r.prompt = "secret-text" }
      try service.seedHistory(
        groups: [historyFlags, historyBilling],
        [
          historyRecord("a"), historyRecord("elsewhere", in: historyBilling, secret),
          historyRecord("loose", in: nil, secret),
        ])
      try service.accepted(HistoryOp.read, ["group": "gflag", "session": "a"])

      let error = try service.refusal(HistoryOp.read, ["group": "gflag", "session": .string(outside)])

      #expect(!error.contains("secret-text"), "\(error)")
    }
  }

  @Test func aSessionInAProjectIsRefusedWithUngrouped() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a"), historyRecord("loose", in: nil)])

      try service.accepted(HistoryOp.read, ["ungrouped": true, "session": "loose"])
      _ = try service.refusal(HistoryOp.read, ["ungrouped": true, "session": "a"])
    }
  }

  // MARK: Resolved to-dos

  @Test func aTodoThatTheRemovalResolvedReadsAsResolved() throws {
    try withService { service, _ in
      let todo = Note(id: "n1", text: "Turn the flag on.", by: .claude, t: 5, kind: .todo)
      var s = session("s1", .work)
      s.notes = [todo, Note(id: "n2", text: "It expires after an hour.", by: .claude, t: 6)]
      try service.queue.sync {
        try service.addEntry(s)
        try service.forgetSession("s1", resolving: ["n1"])
      }
      let row = try #require(try service.queue.sync { try service.store.resolvedTodos(limit: 5) }.first)

      let stored = try service.queue.sync { try service.store.recordRow(session: "s1")?.record() }
      let notes = try service.shownRecord("s1").notes

      #expect(notes.map(\.id) == ["n1", "n2"])
      #expect(notes.first?.resolved == Note.Resolution(t: row.resolved, by: .you, how: row.how))
      #expect(notes.last?.resolved == nil)
      #expect(stored?.notes == notes)
    }
  }

  // MARK: Damaged records

  private static let damage = ["{\"name\": \"cut o", "", "null", "[]", "{}"]

  @Test(arguments: damage)
  func aListSkipsADamagedRecordAndCountsIt(_ text: String) throws {
    try withService { service, home in
      try service.seedHistory(
        groups: [historyFlags, historyBilling],
        [
          historyRecord("a", removed: 1), historyRecord("bad", removed: 2), historyRecord("c", removed: 3),
          historyRecord("elsewhere", in: historyBilling),
        ])
      try damageRecord(home, "bad", text)
      try damageRecord(home, "elsewhere", text)

      for args in [inFlags, ["group": "Flags", "search": "work"]] {
        let list = try service.history(args)
        #expect(list.ids == ["c", "a"], "\(args.text)")
        #expect(list.unreadable == 1, "\(args.text)")
        #expect(list.omitted == 0, "\(args.text)")
      }
      #expect(try service.shownRecord("a").id == "a")
    }
  }

  @Test(arguments: damage)
  func aRequestForADamagedRecordSaysItCannotBeRead(_ text: String) throws {
    try withService { service, home in
      try service.seedHistory(groups: [historyFlags], [historyRecord("bad"), historyRecord("good")])
      try damageRecord(home, "bad", text)

      let damaged = try service.refusal(HistoryOp.read, ["session": "bad"])
      let unknown = try service.refusal(HistoryOp.read, ["session": "nope7"])

      #expect(damaged.contains("bad") && damaged.contains("read"), "\(damaged)")
      #expect(damaged.replacingOccurrences(of: "bad", with: "nope7") != unknown)
    }
  }

  // MARK: Forget

  @Test func aForgottenRecordIsInNoListSearchOrAnswer() throws {
    try withService { service, home in
      try service.seedHistory(
        groups: [historyFlags],
        [historyRecord("a") { $0.prompt = "Feed the zebra." }, historyRecord("b") { $0.prompt = "Pet the zebra." }])

      try service.accepted(HistoryOp.forget, ["session": "a"])

      for args in [inFlags, ["group": "Flags", "search": "zebra"]] {
        let list = try service.history(args)
        #expect(list.ids == ["b"], "\(args.text)")
        #expect(list.unreadable == 0, "\(args.text)")
        #expect(list.omitted == 0, "\(args.text)")
      }
      let error = try service.refusal(HistoryOp.read, ["session": "a"])
      #expect(!error.contains("zebra"), "\(error)")
      #expect(try recordRow(home, "a") == ["a", "gflag", .null, 1_000, .null])
    }
  }

  @Test func aForgottenRecordCannotBeForgottenAgain() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a")])
      try service.accepted(HistoryOp.forget, ["session": "a"])

      #expect(try service.refusal(HistoryOp.forget, ["session": "a"]).contains("a"))
    }
  }

  /// Only an exact id names a record to delete.
  @Test(arguments: ["s1", "work s1a", "%", "s1a'"])
  func aPrefixOrANameForgetsNothing(_ ref: String) throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("s1a")])

      _ = try service.refusal(HistoryOp.forget, ["session": .string(ref)])

      #expect(try service.history(inFlags).ids == ["s1a"])
    }
  }

  @Test func aDamagedRecordCanBeForgotten() throws {
    try withService { service, home in
      try service.seedHistory(groups: [historyFlags], [historyRecord("bad")])
      try damageRecord(home, "bad")

      try service.accepted(HistoryOp.forget, ["session": "bad"])

      #expect(try service.history(inFlags).unreadable == 0)
      #expect(try recordRow(home, "bad") == ["bad", "gflag", .null, 1_000, .null])
    }
  }

  /// `rm` lets Claude remove a work session, so Claude may forget its record too.
  @Test func claudeCanForgetARecordAsItCanRemoveASession() throws {
    try withService { service, _ in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a")])

      try service.accepted(HistoryOp.forget, ["session": "a", "by": "claude", "insideClaude": true])

      #expect(try service.history(inFlags).ids.isEmpty)
    }
  }

  // MARK: Hosts

  /// This Mac can send each request, so the refusal comes from the host.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      (HistoryOp.read, ["group": "Flags"] as JSON), (HistoryOp.read, ["session": "a"] as JSON),
      (HistoryOp.forget, ["session": "a"] as JSON), (HistoryOp.backfill, [:] as JSON),
    ])
  func aHostIsRefused(op: String, args: JSON) throws {
    try withHostService { service, home in
      try service.seedHistory(groups: [historyFlags], [historyRecord("a") { $0.prompt = "secret-text" }])
      let before = try recordRow(home, "a")

      let error = try service.refusal(op, args, origin: .remote(.host("mini")))

      #expect(error.contains("\(op) can't run from mini"), "\(error)")
      #expect(!error.contains("secret-text"), "\(error)")
      #expect(try recordRow(home, "a") == before)
      try service.accepted(op, args)
    }
  }
}
