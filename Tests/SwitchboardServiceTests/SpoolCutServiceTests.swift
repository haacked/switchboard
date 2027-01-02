import Foundation
import SQLite3
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private func eventId(_ n: Int) -> String { String(format: "%020lld-4242-%04x", 1_700_000_000_000_000_000 + n, n) }

private func line(_ n: Int, session: String = "s1") -> Data {
  let payload: JSON = ["hook_event_name": "Notification", "message": .string("event \(n)")]
  let fields: JSON = ["v": 1, "id": .string(eventId(n)), "session": .string(session), "payload": payload]
  return Data((fields.text + "\n").utf8)
}

private func record(_ service: Service, _ n: Int, session: String = "s1", host: String = "mini") throws {
  let id = try #require(HostEventID(eventId(n)))
  _ = try service.store.append(
    Event(session: session, t: 1_000, kind: "Notification", data: [:]), hostEvent: id, host: host)
}

/// Text that a host can put in a session name or on the shim's stderr: each character that ends a line, the two that
/// a quoted text escapes, and names that are long in scalars and in bytes.
private let hostTexts = [
  "a\nb", "a\rb", "a\r\nb", "a\u{b}b", "a\u{c}b", "a\u{85}b", "a\u{2028}b", "a\u{2029}b", "a\"b", "a\\b",
  "a" + String(repeating: "\u{301}", count: 5_000), String(repeating: "x", count: 5_000),
  String(repeating: "\u{10FFFF}", count: 5_000),
]

/// A spool whose lines of `s1` leave, and what the log says about the lines that stay.
struct StayNote: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let spool: Data
  let note: String?
}

private let garbage = Data("not json\n".utf8)
private let held = line(7, session: "held")

private let stayNotes = [
  StayNote(testDescription: "every line leaves", spool: line(1) + line(2), note: nil),
  StayNote(
    testDescription: "two unreadable lines, an unrecorded line, and a recorded line",
    spool: garbage + garbage + held + line(1),
    note: "host mini: sbd leaves 3 lines in the spool. The first, at byte 0, is not a spool line"),
  StayNote(
    testDescription: "an unrecorded line, an unreadable line, and a recorded line", spool: held + garbage + line(1),
    note: "host mini: sbd leaves 2 lines in the spool. The first, at byte 0, holds an event that sbd did not record"),
  StayNote(
    testDescription: "an unreadable line behind the cut", spool: line(1) + garbage,
    note: "host mini: sbd leaves 1 lines in the spool. The first, at byte \(line(1).count), is not a spool line"),
  StayNote(
    testDescription: "unrecorded lines and no line that leaves", spool: held + held,
    note: "host mini: sbd leaves 2 lines in the spool. The first, at byte 0, holds an event that sbd did not record"),
  StayNote(
    testDescription: "an unrecorded line behind the cut", spool: line(1) + held,
    note: "host mini: sbd leaves 1 lines in the spool. The first, at byte \(line(1).count), "
      + "holds an event that sbd did not record"),
]

/// The cut that sbd asks a host to make in its spool. sbd removes a line only when its store holds the line's id
/// for that host and that session, or lists the line's session as one that it removed from that host. It sets
/// aside a line of a session that it neither holds nor removed from that host. sbd holds `s1` in each test.
@Suite struct SpoolCutServiceTests {
  private func plan(_ service: Service, _ spool: Data, from host: String = "mini") -> SpoolCut {
    service.spoolCut(spool, from: host)
  }

  /// The length of a cut that takes out every line that it covers and sets nothing aside.
  private func cut(_ service: Service, _ spool: Data, from host: String = "mini") -> Int {
    let cut = plan(service, spool, from: host)
    #expect(cut.setAside == [] && cut.keep == [])
    return cut.length
  }

  private func withHostService(_ body: (Service, Home) throws -> Void) throws {
    try SwitchboardServiceTests.withHostService { service, home in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      try body(service, home)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func linesThatThisHostRecordedForTheirSessionAreCut() throws {
    try withHostService { service, _ in
      try record(service, 1)
      try record(service, 2)

      #expect(cut(service, line(1) + line(2) + line(3)) == (line(1) + line(2)).count)
    }
  }

  /// Ids are recorded once for every host. A line on one host that carries an id which another host's event
  /// recorded was never recorded for this host.
  @Test(.timeLimit(.minutes(1)))
  func aLineWhoseIdAnotherHostRecordedStays() throws {
    try withHostService { service, _ in
      try record(service, 1)
      try record(service, 2, host: "other")

      #expect(cut(service, line(1) + line(2) + line(3)) == line(1).count)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aLineWhoseIdAnotherSessionRecordedStays() throws {
    try withHostService { service, _ in
      try record(service, 1)
      try record(service, 2, session: "s2")

      #expect(cut(service, line(1) + line(2, session: "s1") + line(3)) == line(1).count)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aLineOfASessionThatSbdRemovedFromThisHostIsCut() throws {
    try withHostService { service, _ in
      try record(service, 1)
      try service.store.recordRemovedHostSession("gone", host: "mini")

      let spool = line(1) + line(2, session: "gone") + line(3, session: "gone")

      #expect(cut(service, spool) == spool.count)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aLineOfASessionThatSbdRemovedFromAnotherHostIsSetAside() throws {
    try withHostService { service, _ in
      try record(service, 1)
      try service.store.recordRemovedHostSession("gone", host: "other")
      let spool = line(1) + line(2, session: "gone")

      #expect(plan(service, spool) == SpoolCut(length: spool.count, setAside: [1]))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theLinesOfASessionThatSbdNeverHeldAreSetAsideAndTheLinesBehindThemAreCut() throws {
    try withHostService { service, _ in
      try record(service, 3)
      try service.store.recordRemovedHostSession("gone", host: "mini")
      let spool =
        line(1, session: "stranger") + line(2, session: "stranger") + line(3) + line(4, session: "gone")

      #expect(plan(service, spool) == SpoolCut(length: spool.count, setAside: [0, 1]))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aLineOfAHeldSessionThatSbdDidNotRecordStaysBeforeAndBehindAnUnknownSessionsLine() throws {
    try withHostService { service, _ in
      let stranger = line(1, session: "stranger")

      let spool = stranger + line(2) + stranger

      #expect(plan(service, spool) == SpoolCut(length: spool.count, setAside: [0, 2], keep: [1..<2]))
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: [nil, "other"])
  func aLineOfASessionThatSbdHoldsElsewhereStays(host: String?) throws {
    try withHostService { service, _ in
      var elsewhere = remoteSession("elsewhere")
      elsewhere.host = host
      service.queue.sync { service.entries["elsewhere"] = Service.Entry(session: elsewhere) }

      try record(service, 2)
      let spool = line(1, session: "elsewhere") + line(2)

      #expect(plan(service, spool) == SpoolCut(length: spool.count, keep: [0..<1]))
    }
  }

  /// The count holds every whole line that sbd leaves in the spool, also one that is not a spool line.
  @Test(arguments: stayNotes)
  func theLogCountsEveryLineThatStaysAndSaysWhyTheFirstDoes(row: StayNote) {
    let parsed = Spool.parse(row.spool)
    let cut = Spool.cut(parsed.lines) { $0.session == "s1" ? .remove : .stay }

    let note = Service.stayNote(
      cut.staying(parsed.lines), unreadable: parsed.unreadable, firstUnreadable: parsed.firstUnreadable, host: "mini")

    #expect(note == row.note)
  }

  /// The host chooses the session names in its spool, so a name can hold a newline or a Character of any
  /// size, and there can be many of them.
  @Test func theLogOfTheLinesSetAsideStaysOnOneShortLine() {
    let huge = "a" + String(repeating: "\u{301}", count: 5_000)
    let names = ["a\nb", huge, String(repeating: "x", count: 5_000)] + (0..<50).map { "z\($0)" }
    let spool = names.enumerated().reduce(Data()) { $0 + line($1.offset, session: $1.element) }

    let note = Service.setAsideNote(Spool.parse(spool + line(99, session: "a\nb")).lines, host: "mini")

    #expect(note.contains("moving 54 spool lines to spool-unknown.jsonl, because"))
    #expect(note.contains(#""a\nb" (2)"#))
    #expect(note.contains("48 more"))
    #expect(!note.contains("\n"))
    #expect(note.utf8.count < 1_000)
  }

  /// Each text is the only session name of a note, so the note renders it, and the whole of the shim's stderr in the
  /// entry for a refused cut.
  @Test(arguments: hostTexts.indices)
  func aLogEntryThatQuotesTextFromAHostStaysOnOneShortLine(text: Int) {
    let text = hostTexts[text]

    let note = Service.setAsideNote(Spool.parse(line(1, session: text)).lines, host: "mini")
    let quoted = Service.logQuoted(text, max: 200)

    #expect(note.contains("moving 1 spool lines to spool-unknown.jsonl, because"))
    #expect(note.hasSuffix(#"" (1)"#))
    for entry in [note, quoted] {
      let scalars = entry.unicodeScalars.map(\.value)
      let endsALine = entry.contains { $0.isNewline }
      #expect(!endsALine, "\(scalars)")
      #expect(scalars.allSatisfy { $0 >= 0x20 && $0 < 0x7f })
    }
    #expect(note.utf8.count < 700)
    #expect(quoted.utf8.count < 2_500)
  }

  @Test func aQuotedLogEntryEscapesOnlyWhatItMust() {
    #expect(Service.logQuoted(#"No such file: '/h/a "b"\c'"#, max: 200) == #""No such file: '/h/a \"b\"\\c'""#)
    #expect(Service.logQuoted("café", max: 200) == #""caf\u{00E9}""#)
    #expect(Service.logQuoted("abcdef", max: 4) == #""abc\u{2026}""#)
  }

  /// The store lists the id as removed, and sbd holds a session of that id. The line's event may still be one
  /// that sbd must record, so only its recorded id lets it go.
  @Test(.timeLimit(.minutes(1)))
  func aLineOfARemovedSessionWhoseIdSbdHoldsAgainStays() throws {
    try withHostService { service, _ in
      try service.store.recordRemovedHostSession("back", host: "mini")
      service.queue.sync { service.entries["back"] = Service.Entry(session: remoteSession("back")) }

      #expect(cut(service, line(1, session: "back") + line(2, session: "back")) == 0)
    }
  }

  /// A line that stays in a host's spool is read again on each reconnect, and only its recorded id stops sbd
  /// from recording its event twice. sbd knows what a spool holds only after a reconcile read it.
  @Test(.timeLimit(.minutes(1)))
  func thePruneKeepsTheIdsOfAHostWhoseSpoolNoReconcileHasRead() throws {
    try withHostService { service, _ in
      let old = try #require(HostEventID("00000000000000000001-4242-a1b2"))
      _ = try service.store.append(Event(session: "s1", t: 1, kind: "Stop", data: [:]), hostEvent: old, host: "mini")
      try record(service, 1)

      service.queue.sync { service.pruneHostEvents(now: 1) }
      let keptBeforeARead = try service.store.hasHostEvent(old)
      service.queue.sync {
        service.siteStates[.host("mini"), default: SiteState()].spoolFloor = .some(nil)
        service.hostEventsPruned = 0
        service.pruneHostEvents(now: 1)
      }

      #expect(keptBeforeARead)
      #expect(try !service.store.hasHostEvent(old))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aStoreWithNothingRecordedCutsNothing() throws {
    try withHostService { service, _ in
      #expect(cut(service, line(1) + line(2)) == 0)
    }
  }

  /// A store that can't answer whether a line was recorded, or which sessions sbd removed, counts as no. The
  /// test renames the table through a second connection, so the store's query fails.
  @Test(.timeLimit(.minutes(1)), arguments: ["host_events", "removed_host_sessions"])
  func aStoreThatCantAnswerCutsNothing(table: String) throws {
    try withHostService { service, home in
      try record(service, 1)
      try record(service, 2)
      try service.store.recordRemovedHostSession("gone", host: "mini")
      let spool = table == "host_events" ? line(1) + line(2) : line(1, session: "gone") + line(2, session: "gone")
      let answered = cut(service, spool)

      try renameTable(table, to: "\(table)_gone", in: home)

      #expect(answered == spool.count)
      #expect(cut(service, spool) == 0)
      #expect(plan(service, line(3, session: "stranger")) == SpoolCut())
    }
  }
}

/// Renames a table of the store through a second connection, so the store's queries of that table fail.
private func renameTable(_ table: String, to name: String, in home: Home) throws {
  var db: OpaquePointer?
  defer { sqlite3_close(db) }
  let opened = sqlite3_open(home.database, &db)
  try #require(opened == SQLITE_OK, "can't open \(home.database)")
  let renamed = sqlite3_exec(db, "ALTER TABLE \(table) RENAME TO \(name)", nil, nil, nil)
  try #require(renamed == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
}

/// What a shim that exits 0 prints after a cut, and the floor that sbd then holds.
struct CutAnswer: Sendable, CustomTestStringConvertible {
  enum Floor: Sendable { case old, now }

  let answer: String
  /// The id at the floor, or nil when the floor is at no id.
  let floor: Floor?
  /// The spool is a line from now that stays, and then the recorded line with the old id. Otherwise it is the
  /// recorded line with the old id, and then a recorded line from now.
  var keepsFirst = false

  var testDescription: String { "'\(answer)'\(keepsFirst ? " behind a line that stays" : "")" }
}

private let cutAnswers = [
  // Not a JSON array of integers.
  CutAnswer(answer: "", floor: .old), CutAnswer(answer: "done", floor: .old), CutAnswer(answer: "[1.5]", floor: .old),
  CutAnswer(answer: "{}", floor: .old),
  // A number of no line of the file.
  CutAnswer(answer: "[2]", floor: .old), CutAnswer(answer: "[-1]", floor: .old),
  CutAnswer(answer: "[1, 2]", floor: .old),
  // The lines that the shim kept.
  CutAnswer(answer: "[]", floor: nil), CutAnswer(answer: "[0]", floor: .old), CutAnswer(answer: "[1]", floor: .now),
  CutAnswer(answer: "[0, 1]", floor: .old),
  // The number of a line that sbd told the shim to keep.
  CutAnswer(answer: "[0]", floor: .old, keepsFirst: true),
  // The shim kept the other line, or no more lines than sbd told it to.
  CutAnswer(answer: "[1]", floor: .old, keepsFirst: true), CutAnswer(answer: "[]", floor: .now, keepsFirst: true),
]

/// sbd forgets a recorded id only when a read of the host's spool showed that the id's line is gone. The shim
/// spools every hook, also one that it delivers live, so a line stays in the spool until the next reconcile
/// cuts it. Each test records an id two days old and an id from now, so the prune's time rule alone would
/// forget the old one.
@Suite struct SpoolCutFloorTests {
  private let now = UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
  private var old: UInt64 { now - 2 * 86_400_000_000_000 }

  private func id(_ ns: UInt64) -> String { String(format: "%020llu-4242-abcd", ns) }

  private func line(_ ns: UInt64, session: String = "s1") -> Data {
    let payload: JSON = ["hook_event_name": "Notification", "message": .string("event \(ns)")]
    let fields: JSON = ["v": 1, "id": .string(id(ns)), "session": .string(session), "payload": payload]
    return Data((fields.text + "\n").utf8)
  }

  /// Records the event the way a hook from the host's socket or a spool line does.
  private func hook(_ service: Service, _ ns: UInt64, session: String = "s1", site: SiteKey = .host("mini")) throws {
    let id = try #require(HostEventID(id(ns)))
    let payload: JSON = ["hook_event_name": "Notification", "message": .string("event \(ns)")]
    let recorded = try service.queue.sync {
      try service.hook(
        ["session": .string(session), "payload": payload], stamp: HostEventStamp(id: id, site: site, t: 1_000))
    }
    try #require(recorded != nil)
  }

  private func prune(_ service: Service) {
    service.queue.sync {
      service.hostEventsPruned = 0
      service.pruneHostEvents(now: 1)
    }
  }

  private func isRecorded(_ service: Service, _ ns: UInt64) throws -> Bool {
    try service.store.hasHostEvent(try #require(HostEventID(id(ns))))
  }

  private func withSession(_ body: (Service) throws -> Void) throws {
    try withHostService { service, _ in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      try body(service)
    }
  }

  /// The last reconcile cut every line. The link then stays up for more than a day, and the hooks that arrive
  /// on the socket stay in the spool.
  @Test(.timeLimit(.minutes(1)))
  func anIdRecordedAfterAReconcileCutEveryLineIsKept() throws {
    try withSession { service in
      service.setSpoolFloor(.host("mini"), keeping: [])
      try hook(service, old)
      try hook(service, now)

      prune(service)

      #expect(try isRecorded(service, old))
    }
  }

  /// Two shims made their ids in one order and appended their lines in the other, or the host's clock stepped
  /// back. The read holds a line with a later id, and the line of the lower id came after the read.
  @Test(.timeLimit(.minutes(1)))
  func anIdRecordedDuringTheReadWhoseLineTheReadDoesNotHoldIsKept() throws {
    try withSession { service in
      try hook(service, now)
      service.queue.sync { service.siteStates[.host("mini"), default: SiteState()].spoolReadFloor = .some(nil) }
      try hook(service, old)
      let read = Spool.parse(line(now)).lines

      service.setSpoolFloor(.host("mini"), keeping: read)
      service.queue.sync { service.siteStates[.host("mini")]?.spoolReadFloor = nil }
      prune(service)

      #expect(try isRecorded(service, old))
    }
  }

  /// The shim refused the cut, or the link dropped before the cut answered. Every line that the read held is
  /// still in the spool.
  @Test(.timeLimit(.minutes(1)))
  func theIdOfALineThatACutDidNotRemoveIsKept() throws {
    try withSession { service in
      service.queue.sync { service.siteStates[.host("mini"), default: SiteState()].spoolReadFloor = .some(nil) }
      try hook(service, old)
      try hook(service, now)
      let read = Spool.parse(line(old) + line(now)).lines

      service.setSpoolFloor(.host("mini"), keeping: read)
      service.queue.sync { service.siteStates[.host("mini")]?.spoolReadFloor = nil }
      prune(service)

      #expect(try isRecorded(service, old))
    }
  }

  /// The store can't answer whether the read's lines were recorded. Each of those lines may hold an id that sbd
  /// recorded, so the floor stays at or below its id. The test renames the table away for the floor and back
  /// for the prune.
  @Test(.timeLimit(.minutes(1)))
  func anIdWhoseLineTheStoreCouldNotCheckIsKept() throws {
    try withHostService { service, home in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      try hook(service, old)
      try hook(service, now)
      service.queue.sync { service.siteStates[.host("mini"), default: SiteState()].spoolReadFloor = .some(nil) }
      let read = Spool.parse(line(old) + line(now)).lines

      try renameTable("host_events", to: "host_events_gone", in: home)
      service.setSpoolFloor(.host("mini"), keeping: read)
      service.queue.sync { service.siteStates[.host("mini")]?.spoolReadFloor = nil }
      try renameTable("host_events_gone", to: "host_events", in: home)
      prune(service)

      #expect(try isRecorded(service, old))
      #expect(service.queue.sync { service.siteStates[.host("mini")]?.spoolFloor ?? nil }?.text == id(old))
    }
  }

  /// The spool can hold a line whose id the store holds for another session of the host. The dedup skips that
  /// line by its id alone, so the floor must keep the id too.
  @Test(.timeLimit(.minutes(1)))
  func anIdThatTheStoreHoldsForAnotherSessionIsKept() throws {
    try withSession { service in
      try hook(service, old)
      try hook(service, now)
      service.queue.sync { service.siteStates[.host("mini"), default: SiteState()].spoolReadFloor = .some(nil) }

      service.setSpoolFloor(.host("mini"), keeping: Spool.parse(line(old, session: "s2") + line(now)).lines)
      service.queue.sync { service.siteStates[.host("mini")]?.spoolReadFloor = nil }
      prune(service)

      #expect(try isRecorded(service, old))
      #expect(service.queue.sync { service.siteStates[.host("mini")]?.spoolFloor ?? nil }?.text == id(old))
    }
  }

  /// Reconciles `spool` on the connected host mini, where sbd holds `s1`. It also holds `local` on this Mac. `prepare`
  /// runs before the reconcile.
  private func reconcile(
    _ spool: Data, prepare: (Service, BoxFacts) throws -> Void = { _, _ in },
    after: (Service, BoxFacts) throws -> Void
  ) throws {
    let key = SiteKey.host("mini")
    try withReadyService(config: ["sessionNames": ["enabled": false]]) { _, service, facts in
      service.queue.sync {
        service.entries["s1"] = Service.Entry(session: remoteSession("s1"))
        service.entries["local"] = Service.Entry(session: remoteSession("local", host: nil))
      }
      try spool.write(to: URL(fileURLWithPath: "\(facts.folder)/spool.jsonl"))
      try prepare(service, facts)
      let site = try #require(service.sites.site(key))
      try #require(service.sites.queue(key)).sync { try service.reconcileSpool(key, site, facts) }
      try after(service, facts)
    }
  }

  /// The cut removes the later line and leaves the unrecorded one, whose id is the lowest in the spool.
  @Test(.timeLimit(.minutes(1)))
  func anUnrecordedLineThatStaysBehindACutHoldsTheFloor() throws {
    let stays = line(old, session: "local")
    try reconcile(
      stays + line(now),
      after: { service, facts in
        let recorded = try isRecorded(service, now)
        #expect(recorded)
        #expect(FileManager.default.contents(atPath: "\(facts.folder)/spool.jsonl") == stays)
        #expect(service.queue.sync { service.siteStates[.host("mini")]?.spoolFloor ?? nil }?.text == id(old))
      })
  }

  /// The shim exits 0 and prints the answer. The ids are recorded before the read, so only the read's lines and the
  /// answer set the floor. sbd takes the answer only when each number is one of a line that it asked the shim to take
  /// out. After any other answer, any line of the read can still be in the spool, so the floor from before the cut
  /// stands.
  @Test(.timeLimit(.minutes(1)), arguments: cutAnswers)
  func theShimsAnswerSetsTheFloorOnlyWhenItNamesLinesThatShouldLeave(row: CutAnswer) throws {
    let spool = row.keepsFirst ? line(now, session: "local") + line(old) : line(old) + line(now)
    try reconcile(
      spool,
      prepare: { service, facts in
        try hook(service, old)
        if !row.keepsFirst { try hook(service, now) }
        try Data("print('\(row.answer)')".utf8).write(to: URL(fileURLWithPath: BoxShim.shimPath(for: facts)))
      },
      after: { service, _ in
        let floor = service.queue.sync { service.siteStates[.host("mini")]?.spoolFloor ?? nil }?.text
        #expect(floor == row.floor.map { id($0 == .old ? old : now) })
      })
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["exit 1", "/usr/bin/head -n 1; exit 1"])
  func aReadWhoseHeadFailsRecordsAndCutsNothingAndLeavesTheFloor(head: String) throws {
    let key = SiteKey.host("mini")
    try withReadyService(config: ["sessionNames": ["enabled": false]]) { b, service, facts in
      service.queue.sync { service.entries["s1"] = Service.Entry(session: remoteSession("s1")) }
      let spool = line(old) + line(now)
      let spoolPath = "\(facts.folder)/spool.jsonl"
      try spool.write(to: URL(fileURLWithPath: spoolPath))
      service.setSpoolFloor(key, keeping: Spool.parse(line(old - 1)).lines)
      try SiteBench.write(
        "#!/bin/sh\n[ $# -le 2 ] || exec /usr/bin/head \"$@\"\n\(head)\n", to: "\(b.home)/box-bin/head")
      // The spool read runs in a shell of its own, whose PATH lacks `box-bin` unless the stub gets this variable.
      let wrapper = "\(b.home)/ssh-wrapper"
      let real = try String(contentsOfFile: wrapper, encoding: .utf8)
      let path = "\(b.home)/box-bin:/usr/bin:/bin"
      try SiteBench.write("#!/bin/sh\nexport SB_SSH_STUB_PATH=\(shellQuote(path))\n\(real)", to: wrapper)
      let site = try #require(service.sites.site(key))
      let queue = try #require(service.sites.queue(key))

      let error = #expect(throws: APIError.self) { try queue.sync { try service.reconcileSpool(key, site, facts) } }

      if let error { #expect("\(error)".contains("can't read \(spoolPath) on mini"), "\(error)") }
      #expect(try !isRecorded(service, old))
      #expect(try !isRecorded(service, now))
      #expect(FileManager.default.contents(atPath: spoolPath) == spool)
      #expect(service.queue.sync { service.siteStates[key]?.spoolFloor ?? nil }?.text == id(old - 1))
    }
  }

  /// A read that showed the line gone lets the prune forget its id.
  @Test(.timeLimit(.minutes(1)))
  func anIdRecordedBeforeTheReadWhoseLineTheReadDoesNotHoldIsForgotten() throws {
    try withSession { service in
      try hook(service, old)
      try hook(service, now)
      service.queue.sync { service.siteStates[.host("mini"), default: SiteState()].spoolReadFloor = .some(nil) }

      service.setSpoolFloor(.host("mini"), keeping: Spool.parse(line(now)).lines)
      service.queue.sync { service.siteStates[.host("mini")]?.spoolReadFloor = nil }
      prune(service)

      #expect(try !isRecorded(service, old))
      #expect(try isRecorded(service, now))
    }
  }

  /// Each box of a perSession host has its own spool, so the store keeps each box's ids apart from the other
  /// boxes' ids. A read of one box's spool lets the prune forget only that box's ids.
  @Test(.timeLimit(.minutes(1)))
  func aBoxsFloorForgetsOnlyThatBoxsIds() throws {
    let first = SiteKey.box(host: "boxes", session: "s1")
    let second = SiteKey.box(host: "boxes", session: "s2")
    try withHostService(hosts: ["boxes": ["kind": "hogli", "layout": "perSession"]]) { service, _ in
      service.queue.sync {
        for id in ["s1", "s2"] {
          var s = remoteSession(id, host: "boxes")
          s.box = Box(BoxRecord(workspace: "devbox-tester-\(id)"))
          service.entries[id] = Service.Entry(session: s)
        }
      }
      try hook(service, old, session: "s1", site: first)
      try hook(service, now, session: "s1", site: first)
      try hook(service, old + 1, session: "s2", site: second)
      try hook(service, now + 1, session: "s2", site: second)

      service.setSpoolFloor(first, keeping: Spool.parse(line(now)).lines)
      service.setSpoolFloor(second, keeping: Spool.parse(line(old + 1, session: "s2")).lines)
      prune(service)

      #expect(try !isRecorded(service, old))
      #expect(try isRecorded(service, now))
      #expect(try isRecorded(service, old + 1))
      #expect(try isRecorded(service, now + 1))
    }
  }
}

/// The read of a host's spool: one command with a timeout of 60 s, which gives the file's exact bytes and
/// refuses a spool above 64 MB.
@Suite struct SpoolCutReadTests {
  private func withBox(_ body: (BoxFacts, String) throws -> Void) throws {
    let home = try makeShortTempFolder()
    defer { try? FileManager.default.removeItem(atPath: home) }
    try FileManager.default.createDirectory(atPath: "\(home)/.sb", withIntermediateDirectories: true)
    try body(stubBoxFacts(home: home), "\(home)/.sb/spool.jsonl")
  }

  @Test(.timeLimit(.minutes(1)))
  func aMissingSpoolReadsAsEmpty() throws {
    try withBox { facts, _ in
      let read = try Service.readSpool(LocalMachine(), facts: facts, host: "mini")

      #expect(read == Data())
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anEmptySpoolReadsAsEmpty() throws {
    try withBox { facts, path in
      try Data().write(to: URL(fileURLWithPath: path))

      let read = try Service.readSpool(LocalMachine(), facts: facts, host: "mini")

      #expect(read == Data())
    }
  }

  /// The hash that sbd sends with the cut is of the bytes that it read, so the read must not change a byte.
  @Test(.timeLimit(.minutes(1)))
  func theReadGivesTheExactBytesOfTheFile() throws {
    try withBox { facts, path in
      let bytes = line(1) + Data([0xff, 0xfe, 0x00, 0x0a]) + Data("\r\n".utf8) + line(2).dropLast(3)
      try bytes.write(to: URL(fileURLWithPath: path))

      let read = try Service.readSpool(LocalMachine(), facts: facts, host: "mini")

      let same = read == bytes
      #expect(same, "the read holds \(read.count) bytes, and the file \(bytes.count)")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theReadIsOneCommandWithATimeoutOfSixtySeconds() throws {
    try withBox { facts, path in
      try line(1).write(to: URL(fileURLWithPath: path))
      let machine = CallRecorder(LocalMachine())

      _ = try Service.readSpool(machine, facts: facts, host: "mini")

      #expect(machine.runs.count == 1)
      #expect(machine.runs.first?.timeout == 60)
      #expect(machine.runs.first?.args.contains(path) == true)
      #expect(machine.calls.isEmpty)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSpoolThatIsAFolderFailsTheRead() throws {
    try withBox { facts, path in
      try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)

      #expect(throws: APIError.self) { try Service.readSpool(LocalMachine(), facts: facts, host: "mini") }
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aSpoolOfExactlyTheLimitIsRead() throws {
    try withBox { facts, path in
      FileManager.default.createFile(atPath: path, contents: nil)
      let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
      try handle.truncate(atOffset: UInt64(Service.spoolLimitBytes))
      try handle.close()

      let read = try Service.readSpool(LocalMachine(), facts: facts, host: "mini")

      #expect(read.count == Service.spoolLimitBytes)
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func aSpoolAboveTheLimitFailsTheReadWithAMessageAndIsNotLoaded() throws {
    try withBox { facts, path in
      FileManager.default.createFile(atPath: path, contents: nil)
      let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
      try handle.truncate(atOffset: UInt64(Service.spoolLimitBytes) + 1)
      try handle.close()

      do {
        _ = try Service.readSpool(LocalMachine(), facts: facts, host: "mini")
        Issue.record("the read of a spool above the limit did not fail")
      } catch {
        #expect("\(error)".contains("holds more than 64 MB"), "\(error)")
        #expect("\(error)".contains("mini"), "\(error)")
      }
    }
  }

  /// The host answers from the file's size, so sbd does not stream about 85 MB of base64 for a spool that it
  /// refuses.
  @Test(.timeLimit(.minutes(2)))
  func aSpoolAboveTheLimitIsRefusedOnTheHostBeforeItsBytesAreStreamed() throws {
    try withBox { facts, path in
      FileManager.default.createFile(atPath: path, contents: nil)
      let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
      try handle.truncate(atOffset: UInt64(Service.spoolLimitBytes) + 1)
      try handle.close()
      let machine = CallRecorder(LocalMachine())

      #expect { try Service.readSpool(machine, facts: facts, host: "mini") } throws: {
        "\($0)".contains("holds more than 64 MB")
      }

      #expect(machine.results.map(\.stdout) == [""])
    }
  }
}
