import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The numbers that the shim printed, or nil when its output is not a JSON array of integers.
private func answer(_ r: CommandResult) -> [Int]? {
  try? JSONDecoder().decode([Int].self, from: Data(r.stdout.utf8))
}

/// A line that sbd reads as a spool line and Python's JSON reader refuses, because a comma follows the last field.
private func looseLine(_ n: Int, session: String = "s1") throws -> Data {
  let text = #"{"v":1,"id":"\#(spoolEventId(n))","session":"\#(session)","payload":{},}"#
  let line = Data((text + "\n").utf8)
  try #require(Spool.parse(line).lines.map(\.session) == [session], "sbd does not read the line")
  return line
}

/// Three lines that the drop covers and two lines behind them, so the number 3 names a line of the spool that is
/// outside the first `count` bytes.
private let covered = spoolLine(0) + spoolLine(1, session: "gone") + spoolLine(2)
private let behind = spoolLine(3) + spoolLine(4, session: "gone")

/// Values of `<n>` and `<k>` and a stdin that the shim refuses.
struct BadKeepList: Sendable, CustomTestStringConvertible {
  let n: String
  let k: String
  let input: String

  init(_ n: String, _ k: String, _ input: String) {
    self.n = n
    self.k = k
    self.input = input
  }

  var testDescription: String { "n '\(n)', k '\(k)', stdin '\(input)'" }
}

private let badKeepLists = [
  // A line to set aside and to keep.
  BadKeepList("1", "1", "[1,1]"), BadKeepList("2", "1", "[0,1,1]"), BadKeepList("1", "2", "[2,0,2]"),
  // A part that is not strictly increasing.
  BadKeepList("0", "2", "[2,0]"), BadKeepList("0", "2", "[1,1]"), BadKeepList("2", "1", "[1,0,2]"),
  BadKeepList("1", "2", "[0,2,1]"),
  // Outside the first `count` bytes. The number 3 names a line of the spool that the drop does not cover.
  BadKeepList("0", "1", "[3]"), BadKeepList("1", "1", "[0,3]"), BadKeepList("1", "1", "[3,0]"),
  BadKeepList("0", "1", "[-1]"),
  // Another count of numbers than `<n>` and `<k>` together.
  BadKeepList("1", "1", "[1]"), BadKeepList("1", "1", "[0,1,2]"), BadKeepList("0", "1", "[]"),
  BadKeepList("0", "0", "[1]"),
  // Not one JSON array of integers. Python takes a boolean as an integer.
  BadKeepList("0", "1", "[true]"), BadKeepList("1", "1", "[[0],[1]]"), BadKeepList("1", "1", "[0][1]"),
  // A `<k>` that is not a count.
  BadKeepList("0", "", "[1]"), BadKeepList("0", "-1", "[1]"), BadKeepList("0", "1.0", "[1]"),
  BadKeepList("0", "١", "[1]"),
]

/// Whole lines that are not spool lines.
private let garbage: [(name: String, bytes: Data)] = [
  ("text that is not JSON", Data("not json\n".utf8)),
  ("an empty line", Data("\n".utf8)),
  ("a line that ends in CR", Data("{\"v\":1}\r\n".utf8)),
  ("a Unicode line separator", Data("a\u{2028}b\n".utf8)),
  ("bytes that are not UTF-8", Data([0xff, 0xfe, 0x7b, 0x0a])),
  ("a NUL", Data([0x00, 0x0a])),
]

/// `sb-shim spool-drop <count> <sha256> <n> <k>`, where stdin numbers the `n` lines to set aside and then the `k` lines
/// to keep. The kept lines stay in the spool ahead of the lines behind the first `count` bytes. The shim prints the
/// numbers of the other lines that it kept, which are the ones that it can't read. Each test asserts the exact bytes of
/// the spool afterwards.
@Suite struct SpoolKeepTests {
  // MARK: The kept lines

  @Test(.timeLimit(.minutes(1)), arguments: [[0], [1], [3], [0, 1], [0, 2], [1, 3], [0, 1, 2]])
  func theKeptLinesStayInTheirOrderAheadOfTheRest(keep: [Int]) throws {
    try withDropBench { b in
      let lines = (0..<4).map { spoolLine($0) }
      try b.write(joined(lines) + behind)

      let r = try b.drop(joined(lines), setAside: [], keep: keep)

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == joined(keep.map { lines[$0] }) + behind)
      #expect(answer(r) == [], "the shim printed '\(r.stdout)'")
      #expect(b.type(b.asidePath) == nil)
    }
  }

  /// Only each part of the list is increasing. The list as a whole is not.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [([1], [0]), ([0], [1]), ([1, 3], [0, 2]), ([0, 2], [1, 3]), ([3], [0, 1, 2])] as [([Int], [Int])])
  func aDropSetsLinesAsideAndKeepsOthers(setAside: [Int], keep: [Int]) throws {
    try withDropBench { b in
      let lines = (0..<4).map { spoolLine($0, session: setAside.contains($0) ? "gone" : "s1") }
      try b.write(joined(lines) + behind)

      let r = try b.drop(joined(lines), setAside: setAside, keep: keep)

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == joined(keep.map { lines[$0] }) + behind)
      #expect(b.aside == joined(setAside.map { lines[$0] }))
      #expect(answer(r) == [], "the shim printed '\(r.stdout)'")
    }
  }

  /// The shim does not check a line that it was told to keep, so the answer does not name it.
  @Test(.timeLimit(.minutes(1)), arguments: garbage.indices)
  func aKeptLineThatIsNotASpoolLineStaysByteForByte(shape: Int) throws {
    try withDropBench { b in
      let (name, bad) = garbage[shape]
      let prefix = bad + spoolLine(1, session: "gone") + bad + spoolLine(3)
      try b.write(prefix + behind)

      let r = try b.drop(prefix, setAside: [1], keep: [0, 2])

      #expect(r.status == 0, "\(name): \(r.stderr)")
      #expect(b.spool == bad + bad + behind, "\(name)")
      #expect(b.aside == spoolLine(1, session: "gone"), "\(name)")
      #expect(answer(r) == [], "\(name): the shim printed '\(r.stdout)'")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHookLineAppendedAfterTheReadStaysBehindTheKeptLines() throws {
    try withDropBench { b in
      try b.write(covered)
      let hook = try b.start(["hook"], input: Data(#"{"hook_event_name":"Stop","probe":"after"}"#.utf8))
      try #require(b.ended(hook, within: 10))
      let appended = Data(b.spool.dropFirst(covered.count))
      try #require(Spool.parse(appended).lines.map { $0.payload["probe"]?.string } == ["after"])

      let r = try b.drop(covered, setAside: [1], keep: [0])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == spoolLine(0) + appended)
    }
  }

  // MARK: A line that should leave and that the shim can't read

  @Test(.timeLimit(.minutes(1)))
  func aLineToRemoveThatTheShimCanNotReadStaysInItsPlaceAndIsInTheAnswer() throws {
    try withDropBench { b in
      let loose = try looseLine(1)
      let prefix = joined([spoolLine(0), loose, spoolLine(2), spoolLine(3), spoolLine(4)])
      try b.write(prefix + behind)

      let r = try b.drop(prefix, setAside: [], keep: [0, 3])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == joined([spoolLine(0), loose, spoolLine(3)]) + behind)
      #expect(answer(r) == [1], "the shim printed '\(r.stdout)'")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aLineToSetAsideThatTheShimCanNotReadStaysInTheSpoolAndIsInTheAnswer() throws {
    try withDropBench { b in
      let loose = try looseLine(1, session: "gone")
      let prefix = joined([spoolLine(0), loose, spoolLine(2, session: "gone"), spoolLine(3)])
      try b.write(prefix + behind)

      let r = try b.drop(prefix, setAside: [1, 2], keep: [0])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == spoolLine(0) + loose + behind)
      #expect(b.aside == spoolLine(2, session: "gone"))
      #expect(answer(r) == [1], "the shim printed '\(r.stdout)'")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func theAnswerNamesEachLineThatTheShimCanNotRead() throws {
    try withDropBench { b in
      let removed = try looseLine(3)
      let aside = try looseLine(1, session: "gone")
      let prefix = joined([spoolLine(0), aside, spoolLine(2), removed, spoolLine(4)])
      try b.write(prefix + behind)

      let r = try b.drop(prefix, setAside: [1], keep: [2])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == joined([aside, spoolLine(2), removed]) + behind)
      #expect(answer(r)?.sorted() == [1, 3], "the shim printed '\(r.stdout)'")
    }
  }

  // MARK: A drop in which every line stays

  @Test(.timeLimit(.minutes(1)))
  func aDropThatKeepsEveryLineDoesNotReplaceTheFile() throws {
    try withDropBench { b in
      try b.write(covered + behind)
      let before = try #require(inode(of: b.spoolPath))

      let r = try b.drop(covered, setAside: [], keep: [0, 1, 2])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == covered + behind)
      #expect(inode(of: b.spoolPath) == before, "the drop replaced the spool")
      #expect(b.type(b.stagedPath) == nil, "the drop left the file that it staged")
      #expect(answer(r) == [], "the shim printed '\(r.stdout)'")
    }
  }

  /// sbd asked for the last line to leave, and the shim can't read it.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aDropWhoseOnlyLeavingLineIsUnreadableChangesNothing(setAside: Bool) throws {
    try withDropBench { b in
      let prefix = try spoolLine(0) + looseLine(1, session: "gone")
      try b.write(prefix + behind)
      let before = try #require(inode(of: b.spoolPath))

      let r = try b.drop(prefix, setAside: setAside ? [1] : [], keep: [0])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == prefix + behind)
      #expect(inode(of: b.spoolPath) == before, "the drop replaced the spool")
      #expect(b.aside ?? Data() == Data())
      #expect(b.type(b.stagedPath) == nil, "the drop left the file that it staged")
      #expect(answer(r) == [1], "the shim printed '\(r.stdout)'")
    }
  }

  // MARK: A drop that the shim refuses

  @Test(.timeLimit(.minutes(1)), arguments: badKeepLists)
  func aBadListOfLinesChangesNeitherFile(bad: BadKeepList) throws {
    try withDropBench { b in
      try b.write(covered + behind)

      let refused = try b.drop(
        arguments: [String(covered.count), spoolDigest(covered), bad.n, bad.k], input: Data(bad.input.utf8))

      expectRefused(refused, bad.testDescription)
      #expect(b.spool == covered + behind)
      #expect(b.type(b.asidePath) == nil)

      // The same files take a valid list, so the refused one is the only cause.
      let valid = try b.drop(covered, setAside: [1], keep: [2])
      #expect(valid.status == 0, "\(valid.stderr)")
      #expect(b.spool == spoolLine(2) + behind)
    }
  }
}
