import Foundation
import Testing

@testable import SwitchboardCore

private func eventId(_ n: Int) -> String { String(format: "%020lld-4242-%04x", 1_700_000_000_000_000_000 + n, n) }

/// One spool line as the shim writes it, with its newline.
private func line(_ n: Int, session: String = "s1") -> Data {
  let payload: JSON = ["hook_event_name": "Notification", "message": .string("event \(n) ✓ \"quoted\"")]
  let fields: JSON = ["v": 1, "id": .string(eventId(n)), "session": .string(session), "payload": payload]
  return Data((fields.text + "\n").utf8)
}

private func text(_ s: String) -> Data { Data(s.utf8) }

private func ids(_ numbers: Int...) -> Set<String> { Set(numbers.map(eventId)) }

/// The cut of the spool. `recorded` holds the ids that this sbd recorded, `removed` the sessions that this sbd
/// removed, and `unknown` the sessions that it neither holds nor removed. This is the one call of the function under
/// test.
private func plan(
  _ spool: Data, recorded: Set<String>, removed: Set<String> = [], unknown: Set<String> = []
) -> SpoolCut {
  Spool.cut(Spool.parse(spool).lines) { line in
    if recorded.contains(line.id.text) || removed.contains(line.session) { return .remove }
    return unknown.contains(line.session) ? .setAside : .stay
  }
}

/// The count of bytes that the cut covers when sbd knows every session of the spool.
private func cut(_ spool: Data, recorded: Set<String>, removed: Set<String> = []) -> Int {
  plan(spool, recorded: recorded, removed: removed).length
}

/// The file after sbd cut what it may.
private func after(_ spool: Data, recorded: Set<String>, removed: Set<String> = []) -> Data {
  let cut = plan(spool, recorded: recorded, removed: removed)
  let lines = wholeLines(spool.prefix(cut.length).asData)
  return cut.keep.joined().reduce(Data()) { $0 + lines[$1] } + spool.dropFirst(cut.length)
}

/// Each line that ends in a newline, with its newline.
private func wholeLines(_ data: Data) -> [Data] {
  data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast().map { $0 + text("\n") }
}

extension Data.SubSequence {
  fileprivate var asData: Data { Data(self) }
}

/// A line that `Spool.parse` can't read as a spool line.
private let unreadable: [(name: String, bytes: Data)] = [
  ("text that is not JSON", text("not json\n")),
  ("an empty line", text("\n")),
  ("half an object", text("{\"v\":1,\"id\":\n")),
  ("a JSON array", text("[1,2]\n")),
  ("another version", text("{\"v\":2,\"id\":\"\(eventId(2))\",\"session\":\"s1\",\"payload\":{}}\n")),
  ("no version", text("{\"id\":\"\(eventId(2))\",\"session\":\"s1\",\"payload\":{}}\n")),
  ("an id that is not well formed", text("{\"v\":1,\"id\":\"12-4242-0002\",\"session\":\"s1\",\"payload\":{}}\n")),
  (
    "an id with uppercase hex",
    text("{\"v\":1,\"id\":\"01700000000000000002-4242-00AB\",\"session\":\"s1\",\"payload\":{}}\n")
  ),
  ("no id", text("{\"v\":1,\"session\":\"s1\",\"payload\":{}}\n")),
  ("no session", text("{\"v\":1,\"id\":\"\(eventId(2))\",\"payload\":{}}\n")),
  ("a session that is a number", text("{\"v\":1,\"id\":\"\(eventId(2))\",\"session\":7,\"payload\":{}}\n")),
  ("a payload that is text", text("{\"v\":1,\"id\":\"\(eventId(2))\",\"session\":\"s1\",\"payload\":\"x\"}\n")),
  ("bytes that are not UTF-8", Data([0xff, 0xfe, 0x7b, 0x0a])),
  ("a NUL", Data([0x00, 0x0a])),
]

/// Spools of every kind of line, for the tests of the property.
private let mixed: [(name: String, spool: Data)] = [
  ("recorded lines", line(1) + line(2) + line(3)),
  ("a gap", line(1) + line(9) + line(2)),
  ("a removed session", line(1) + line(8, session: "gone") + line(2) + line(9) + line(3)),
  ("a stranger", line(1) + line(2, session: "stranger") + line(3)),
  ("garbage", line(1) + text("garbage\n") + line(2)),
  ("a torn end", line(1) + line(2) + line(3).dropLast(4).asData),
  ("only garbage", text("\n\n{}\n")),
  ("a line with CR", line(1) + text("{\"v\":1}\r\n") + line(2)),
]

/// A kind of spool line, by what sbd does with it. sbd can't read a `garbage` line.
private enum Kind: CaseIterable {
  case recorded, removed, unknown, held, garbage

  var leaves: Bool { self != .held && self != .garbage }

  func line(_ n: Int) -> Data {
    self == .garbage ? text("garbage \(n)\n") : SwitchboardDataTests.line(n, session: "\(self)")
  }
}

/// Every spool of the count of lines, over all the kinds.
private func spools(of count: Int) -> [[Kind]] {
  (0..<count).reduce([[]]) { spools, _ in spools.flatMap { spool in Kind.allCases.map { spool + [$0] } } }
}

/// The spool cut is destructive. sbd removes a spool line only when this sbd recorded that line's id, or the
/// line's session is one that this sbd removed, and it sets aside a line of a session that it doesn't know. Every
/// other line stays where it is. Each test asserts the exact bytes that stay in the file.
@Suite struct SpoolCutTests {
  // MARK: What is cut

  @Test func anEmptySpoolCutsNothing() {
    #expect(cut(Data(), recorded: ids(1, 2)) == 0)
  }

  @Test func aSpoolOfRecordedLinesIsCutWhole() {
    let spool = line(1) + line(2) + line(3)

    #expect(cut(spool, recorded: ids(1, 2, 3)) == spool.count)
    #expect(after(spool, recorded: ids(1, 2, 3)) == Data())
  }

  @Test func theRecordedLinesAroundALineThatIsNotRecordedAreCut() {
    let spool = line(1) + line(2) + line(3) + line(4)

    #expect(after(spool, recorded: ids(1, 3, 4)) == line(2))
  }

  @Test func theLinesThatStayKeepTheirOrder() {
    let spool = line(4) + line(1) + line(2) + line(3) + line(5)

    #expect(after(spool, recorded: ids(1, 3)) == line(4) + line(2) + line(5))
  }

  /// The shim rewrites nothing behind the last line that leaves.
  @Test func theCutEndsAtTheLastLineThatLeaves() {
    let spool = line(1) + line(2) + line(3) + line(4)

    #expect(plan(spool, recorded: ids(2)) == SpoolCut(length: (line(1) + line(2)).count, keep: [0..<1]))
  }

  @Test func aSpoolWithNothingRecordedIsNotCut() {
    let spool = line(1) + line(2)

    #expect(cut(spool, recorded: []) == 0)
  }

  // MARK: A removed session, and a session that sbd never held

  @Test func theCutPassesALineOfARemovedSessionThatWasNeverRecorded() {
    let spool = line(1) + line(2, session: "gone") + line(3)

    #expect(after(spool, recorded: ids(1, 3), removed: ["gone"]) == Data())
  }

  @Test func aSpoolOfOnlyARemovedSessionsLinesIsCutWhole() {
    let spool = line(1, session: "gone") + line(2, session: "gone")

    #expect(after(spool, recorded: [], removed: ["gone"]) == Data())
  }

  // MARK: Lines that sbd sets aside

  @Test func aSpoolThatStartsWithAnUnknownSessionsLinesIsCutWholeAndThoseLinesAreSetAside() {
    let spool =
      line(1, session: "stranger") + line(2, session: "stranger") + line(3) + line(4, session: "gone")
      + line(5, session: "other")

    let cut = plan(spool, recorded: ids(3), removed: ["gone"], unknown: ["stranger", "other"])

    #expect(cut == SpoolCut(length: spool.count, setAside: [0, 1, 4]))
  }

  @Test func aLineThatStaysDoesNotKeepAnUnknownSessionsLines() {
    let spool = line(1, session: "stranger") + line(2) + line(3, session: "stranger")

    let cut = plan(spool, recorded: [], unknown: ["stranger"])

    #expect(cut == SpoolCut(length: spool.count, setAside: [0, 2], keep: [1..<2]))
  }

  @Test(arguments: unreadable.indices)
  func anUnreadableLineCountsInTheNumbersOfTheLinesBehindIt(shape: Int) {
    let (name, bad) = unreadable[shape]
    let spool = bad + line(1, session: "stranger") + bad + line(3) + line(4, session: "stranger")

    let cut = plan(spool, recorded: ids(3), unknown: ["stranger", "s1"])

    #expect(cut == SpoolCut(length: spool.count, setAside: [1, 4], keep: [0..<1, 2..<3]), "\(name)")
  }

  /// A removed session's name gives no pass to another session whose name only contains it.
  @Test(arguments: ["gone2", "gon", "GONE", " gone", "gone ", ""])
  func aLineOfASessionWhoseNameOnlyResemblesARemovedOneStays(name: String) {
    let spool = line(1) + line(2, session: name) + line(3)

    #expect(after(spool, recorded: ids(1, 3), removed: ["gone"]) == line(2, session: name))
  }

  /// The id decides for a session that sbd holds. A line of a held session whose id is not recorded stays, and so
  /// does a line whose session was removed but whose neighbor was not.
  @Test func aRemovedSessionsLineDoesNotCarryTheLineBehindIt() {
    let spool = line(1, session: "gone") + line(2) + line(3, session: "gone")

    #expect(after(spool, recorded: [], removed: ["gone"]) == line(2))
  }

  // MARK: A line that sbd can't read

  @Test(arguments: unreadable.indices)
  func anUnreadableLineStaysAndTheRecordedLinesAroundItAreCut(shape: Int) {
    let (name, bad) = unreadable[shape]

    #expect(after(line(1) + bad + line(3), recorded: ids(1, 2, 3), removed: ["s1"]) == bad, "\(name)")
    #expect(after(bad + line(1) + line(2), recorded: ids(1, 2), removed: ["s1"]) == bad, "\(name)")
  }

  // MARK: A line that the shim is still writing

  @Test func theCutLeavesATornLastLine() {
    let torn = line(3).dropLast(9).asData
    let spool = line(1) + line(2) + torn

    #expect(after(spool, recorded: ids(1, 2, 3)) == torn)
  }

  /// The whole text of a line without its newline is still a line that the shim has not finished.
  @Test func theCutLeavesALastLineThatLacksOnlyItsNewline() {
    let unfinished = line(2).dropLast().asData
    let spool = line(1) + unfinished

    #expect(after(spool, recorded: ids(1, 2)) == unfinished)
  }

  @Test func aSpoolOfOneTornLineIsNotCut() {
    let torn = line(1).dropLast(5).asData

    #expect(cut(torn, recorded: ids(1)) == 0)
  }

  // MARK: The property

  /// Whatever the spool holds, the lines that leave are exactly the ones that sbd recorded or that belong to a
  /// removed session. Every other byte stays, in its order.
  @Test(arguments: mixed.indices)
  func exactlyTheLinesThatAreRecordedOrOfARemovedSessionLeave(shape: Int) {
    let (name, spool) = mixed[shape]
    let recorded = ids(1, 2, 3)
    let lines = wholeLines(spool)
    let stay = lines.filter { bytes in
      guard let line = Spool.parse(bytes).lines.first else { return true }
      return !recorded.contains(line.id.text) && line.session != "gone"
    }

    let left = after(spool, recorded: recorded, removed: ["gone"])

    #expect(left == stay.reduce(Data(), +) + spool.dropFirst(lines.reduce(0) { $0 + $1.count }), "\(name)")
  }

  /// Each number counts the lines that sbd can't read. A line that leaves is between every two ranges.
  @Test func theCutEndsAtTheLastLineThatLeavesAndNamesEachLineInItThatStays() {
    for kinds in spools(of: 4) {
      let lines = kinds.enumerated().map { $1.line($0) }
      let end = (kinds.lastIndex { $0.leaves } ?? -1) + 1
      let recorded = Set(kinds.indices.filter { kinds[$0] == .recorded }.map(eventId))
      let spool = lines.reduce(Data(), +)

      let cut = plan(spool, recorded: recorded, removed: ["removed"], unknown: ["unknown"])

      let inside = kinds.prefix(end)
      #expect(cut.length == lines.prefix(end).reduce(0) { $0 + $1.count }, "\(kinds)")
      #expect(cut.setAside == inside.indices.filter { inside[$0] == .unknown }, "\(kinds)")
      #expect(Array(cut.keep.joined()) == inside.indices.filter { !inside[$0].leaves }, "\(kinds)")
      #expect(zip(cut.keep, cut.keep.dropFirst()).allSatisfy { $0.upperBound < $1.lowerBound }, "\(kinds)")
      #expect(cut.keep.count <= kinds.count { $0.leaves }, "\(kinds)")
      let staying = cut.staying(Spool.parse(spool).lines).map(\.number)
      #expect(staying == kinds.indices.filter { kinds[$0] == .held }, "\(kinds)")
    }
  }

  /// A line that stays can be one byte, so a list of one number for each such line would be larger than the spool.
  @Test(arguments: [false, true], [1, 2, 20_000])
  func aRunOfLinesThatStayIsOneRange(unreadable: Bool, count: Int) {
    let run = (0..<count).reduce(into: Data()) { $0.append(unreadable ? text("\n") : line($1, session: "held")) }
    let spool = run + line(count) + run + line(2 * count + 1) + run

    let cut = plan(spool, recorded: ids(count, 2 * count + 1))

    #expect(cut == SpoolCut(length: spool.count - run.count, keep: [0..<count, (count + 1)..<(2 * count + 1)]))
  }

  /// The bytes of the cut are the ones whose hash sbd sends with `spool-drop`, so the count is in bytes of the
  /// file and not in characters.
  @Test func theCutCountsBytesAndNotCharacters() {
    let spool = line(1) + line(2)

    #expect(String(decoding: line(1), as: UTF8.self).count < line(1).count)
    #expect(cut(spool, recorded: ids(1)) == line(1).count)
  }
}
