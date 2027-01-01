import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// A prefix of about 8 MB. Every second line is numbered, so the shim also appends several MB.
private struct LargeSpool {
  let prefix: Data
  let numbered: Data
  let numbers: [Int]
  let rest = spoolLine(70_000) + spoolLine(70_001, session: "gone")

  init() {
    let lines = (0..<20_000).map { spoolLine($0, session: $0 % 2 == 0 ? "s1" : "gone", padding: 300) }
    numbers = Array(stride(from: 1, to: lines.count, by: 2))
    prefix = joined(lines)
    numbered = joined(numbers.map { lines[$0] })
  }
}

extension DropBench {
  var asidePath: String { "\(folder)/spool-unknown.jsonl" }
  /// The bytes of the set-aside file, or nil when the file is missing. The read blocks when the name is a FIFO.
  var aside: Data? { FileManager.default.contents(atPath: asidePath) }

  func write(_ data: Data, to path: String) throws { try data.write(to: URL(fileURLWithPath: path)) }

  /// The type of the file at the path. It does not follow a link.
  func type(_ path: String) -> mode_t? {
    var info = stat()
    return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
  }

  func size(_ path: String) -> Int {
    var info = stat()
    return lstat(path, &info) == 0 ? Int(info.st_size) : 0
  }

  /// The shim's arguments and stdin that sbd sends for the prefix and the numbers of the lines.
  func request(_ prefix: Data, setAside numbers: [Int], keep: [Int] = []) -> (arguments: [String], input: Data?) {
    BoxShim.drop(SpoolCut(length: prefix.count, setAside: numbers, keep: keep), digest: spoolDigest(prefix))
  }

  /// Runs the drop that sbd sends for the prefix and the numbers.
  func drop(_ prefix: Data, setAside numbers: [Int], keep: [Int] = []) throws -> CommandResult {
    let request = self.request(prefix, setAside: numbers, keep: keep)
    return try runCommand(python, [shim] + request.arguments, env: environment, input: request.input, timeout: 30)
  }

  /// Starts a drop and returns at once. The list comes from a file, so a shim that is killed can't block the test on
  /// a full pipe.
  func start(_ prefix: Data, setAside numbers: [Int]) throws -> Process {
    let list = "\(home)/numbers.json"
    let request = self.request(prefix, setAside: numbers)
    try write(try #require(request.input), to: list)
    return try launch(request.arguments, stdin: FileHandle(forReadingFrom: URL(fileURLWithPath: list)))
  }
}

/// The shim ended on its own with a failure. A shim that hangs also gets a nonzero status, from the timeout's signal.
func expectRefused(_ r: CommandResult, _ name: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
  #expect(!r.timedOut, "the shim hung: \(name)", sourceLocation: sourceLocation)
  #expect(r.status != 0, "the shim accepted: \(name)", sourceLocation: sourceLocation)
}

/// Two lines that the drop covers and two lines behind them, so the number 2 names a line of the spool that is
/// outside the first `count` bytes.
private let covered = spoolLine(0) + spoolLine(1, session: "gone")
private let behind = spoolLine(2) + spoolLine(3, session: "gone")

/// Runs a drop that the shim must refuse, with the set-aside file missing and with lines in it, and checks that
/// neither file changed. A valid drop on the same files then succeeds, so the refused input is the only cause.
private func expectRefusal(
  _ name: String, arguments: [String], input: Data, sourceLocation: SourceLocation = #_sourceLocation
) throws {
  for old in [nil, spoolLine(90, session: "gone")] as [Data?] {
    try withDropBench { b in
      try b.write(covered + behind, to: b.spoolPath)
      if let old { try b.write(old, to: b.asidePath) }

      let refused = try b.drop(arguments: arguments, input: input)

      expectRefused(refused, name, sourceLocation: sourceLocation)
      #expect(b.spool == covered + behind, "\(name)", sourceLocation: sourceLocation)
      #expect(b.aside == old, "\(name)", sourceLocation: sourceLocation)

      let valid = try b.drop(covered, setAside: [1])
      #expect(valid.status == 0, "\(valid.stderr)", sourceLocation: sourceLocation)
      #expect(b.spool == behind, sourceLocation: sourceLocation)
    }
  }
}

/// A value of `<n>` and a stdin that the shim refuses.
struct BadList: Sendable, CustomTestStringConvertible {
  let n: String
  let input: Data

  init(_ n: String, _ input: String) { self.init(n, Data(input.utf8)) }
  init(_ n: String, _ input: Data) {
    self.n = n
    self.input = input
  }

  var testDescription: String { "n \(n), stdin '\(String(decoding: input, as: UTF8.self))'" }
}

private let badLists = [
  // Another count of numbers than `<n>`.
  BadList("1", "[0,1]"), BadList("2", "[1]"), BadList("1", "[]"), BadList("0", "[0]"),
  // Not a JSON array.
  BadList("1", ""), BadList("0", ""), BadList("2", "[0,1"), BadList("1", Data([0xff, 0xfe])), BadList("0", "{}"),
  // Not integers. Python takes a boolean as an integer, and a float with a whole value as equal to one.
  BadList("1", "[\"1\"]"), BadList("1", "[true]"), BadList("1", "[1.0]"), BadList("1", "[NaN]"),
  // Outside the first `count` bytes. The number 2 names a line of the spool that the drop does not cover.
  BadList("1", "[2]"), BadList("2", "[0,2]"), BadList("1", "[-1]"),
  // Not strictly increasing.
  BadList("2", "[1,1]"), BadList("2", "[1,0]"),
]

/// `sb-shim spool-drop <count> <sha256> <n> 0`, which also moves the lines that stdin numbers to `spool-unknown.jsonl`.
/// It appends them there before it cuts the spool, so a kill can leave a line in both files and never in neither. Each
/// test asserts the exact bytes of both files afterwards.
@Suite struct SpoolSetAsideTests {
  // MARK: The move

  @Test(.timeLimit(.minutes(1)), arguments: [[0], [1], [2], [0, 2], [1, 2], [0, 1, 2]])
  func theNumberedLinesMoveAndTheOtherLinesOfThePrefixAreRemoved(numbers: [Int]) throws {
    try withDropBench { b in
      let lines = [spoolLine(0), spoolLine(1), spoolLine(2)]
      try b.write(joined(lines) + behind, to: b.spoolPath)

      let r = try b.drop(joined(lines), setAside: numbers)

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside == joined(numbers.map { lines[$0] }))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aMoveOfTheWholeSpoolLeavesAnEmptySpool() throws {
    try withDropBench { b in
      try b.write(covered, to: b.spoolPath)

      let r = try b.drop(covered, setAside: [0, 1])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(FileManager.default.contents(atPath: b.spoolPath) == Data(), "the spool is not an empty file")
      #expect(b.type(b.spoolPath) == S_IFREG, "the spool is not a regular file")
      #expect(b.aside == covered)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aTornLastLineOfTheSpoolStaysByteForByte() throws {
    try withDropBench { b in
      let torn = Data(spoolLine(2).dropLast(7))
      try b.write(covered + torn, to: b.spoolPath)

      let r = try b.drop(covered, setAside: [1])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == torn)
      #expect(b.aside == spoolLine(1, session: "gone"))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aDropWithoutACountOfLinesCreatesNoSetAsideFile() throws {
    try withDropBench { b in
      try b.write(covered + behind, to: b.spoolPath)

      let r = try b.drop(arguments: [String(covered.count), spoolDigest(covered)], input: Data())

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == behind)
      #expect(b.type(b.asidePath) == nil)
    }
  }

  // MARK: The bytes of a moved line

  /// The session holds an "e" and a combining accent. A shim that decodes and encodes the line could compose them.
  @Test(.timeLimit(.minutes(1)))
  func aLineWhoseSessionHoldsDecomposedUnicodeMovesByteForByte() throws {
    try withDropBench { b in
      let moved = spoolLine(1, session: "cafe\u{301}")
      try #require(moved.range(of: Data([0x65, 0xcc, 0x81])) != nil, "the line does not hold decomposed Unicode")
      try b.write(spoolLine(0) + moved + behind, to: b.spoolPath)

      let r = try b.drop(spoolLine(0) + moved, setAside: [1])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside == moved)
    }
  }

  /// The spaces, the escapes, and the order of the keys differ from what an encoder would write.
  @Test(.timeLimit(.minutes(1)))
  func aLineThatAnEncoderWouldWriteDifferentlyMovesByteForByte() throws {
    try withDropBench { b in
      let text = #"{ "session": "caf\u00e9",  "payload": {"path": "a\/b"}, "v": 1, "id": "\#(spoolEventId(1))" }"#
      let moved = Data((text + "\n").utf8)
      try b.write(spoolLine(0) + moved + behind, to: b.spoolPath)

      let r = try b.drop(spoolLine(0) + moved, setAside: [1])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside == moved)
    }
  }

  /// JSON text can hold these characters unescaped. Python's `str.splitlines` ends a line at each of them, which
  /// would shift the numbers of the lines after it.
  @Test(.timeLimit(.minutes(1)), arguments: ["\u{2028}", "\u{2029}", "\u{85}"])
  func aLineSeparatorInsideALineDoesNotShiftTheNumbers(separator: String) throws {
    try withDropBench { b in
      let text = #"{"v":1,"id":"\#(spoolEventId(0))","session":"s1","payload":{"message":"a\#(separator)b"}}"#
      let first = Data((text + "\n").utf8)
      try b.write(first + spoolLine(1, session: "gone") + behind, to: b.spoolPath)

      let r = try b.drop(first + spoolLine(1, session: "gone"), setAside: [1])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside == spoolLine(1, session: "gone"))
    }
  }

  // MARK: A set-aside file that exists

  @Test(.timeLimit(.minutes(1)))
  func theNumberedLinesAreAppendedToTheLinesOfAnEarlierDrop() throws {
    try withDropBench { b in
      try b.write(covered + behind, to: b.spoolPath)

      let first = try b.drop(covered, setAside: [1])
      let second = try b.drop(behind, setAside: [1])

      #expect(first.status == 0, "\(first.stderr)")
      #expect(second.status == 0, "\(second.stderr)")
      #expect(b.spool == Data())
      #expect(b.aside == spoolLine(1, session: "gone") + spoolLine(3, session: "gone"))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anEmptySetAsideFileGetsNoLeadingNewline() throws {
    try withDropBench { b in
      try b.write(covered + behind, to: b.spoolPath)
      try b.write(Data(), to: b.asidePath)

      let r = try b.drop(covered, setAside: [1])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside == spoolLine(1, session: "gone"))
    }
  }

  /// The torn line is the first line of the file, or it follows a whole line.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aSetAsideFileThatEndsInATornLineGetsTheMovedLinesOnANewLine(afterAWholeLine: Bool) throws {
    try withDropBench { b in
      let old = (afterAWholeLine ? spoolLine(90) : Data()) + spoolLine(91).dropLast(9)
      try b.write(covered + behind, to: b.spoolPath)
      try b.write(old, to: b.asidePath)

      let r = try b.drop(covered, setAside: [0, 1])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside == old + Data("\n".utf8) + covered)
    }
  }

  /// A hard link is a second name of the same file, so the lines show under both names.
  @Test(.timeLimit(.minutes(1)))
  func aSetAsideFileWithASecondNameTakesTheMovedLines() throws {
    try withDropBench { b in
      let second = "\(b.home)/backup.jsonl"
      try b.write(covered + behind, to: b.spoolPath)
      try b.write(spoolLine(90), to: b.asidePath)
      try FileManager.default.linkItem(atPath: b.asidePath, toPath: second)

      let r = try b.drop(covered, setAside: [1])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside == spoolLine(90) + spoolLine(1, session: "gone"))
      #expect(FileManager.default.contents(atPath: second) == b.aside)
    }
  }

  // MARK: Something else at the name of the set-aside file

  @Test(.timeLimit(.minutes(1)))
  func aLinkToAFileIsRefusedAndTheFileStaysAsItWas() throws {
    try withDropBench { b in
      let other = "\(b.home)/other.txt"
      try b.write(Data("keep me\n".utf8), to: other)
      try b.write(covered + behind, to: b.spoolPath)
      try FileManager.default.createSymbolicLink(atPath: b.asidePath, withDestinationPath: other)

      let r = try b.drop(covered, setAside: [1])

      expectRefused(r)
      #expect(b.spool == covered + behind)
      #expect(FileManager.default.contents(atPath: other) == Data("keep me\n".utf8))
      #expect(b.type(b.asidePath) == S_IFLNK)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aLinkToNothingIsRefusedAndCreatesNoFile() throws {
    try withDropBench { b in
      let other = "\(b.home)/missing.txt"
      try b.write(covered + behind, to: b.spoolPath)
      try FileManager.default.createSymbolicLink(atPath: b.asidePath, withDestinationPath: other)

      let r = try b.drop(covered, setAside: [1])

      expectRefused(r)
      #expect(b.spool == covered + behind)
      #expect(b.type(other) == nil)
      #expect(b.type(b.asidePath) == S_IFLNK)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aFolderIsRefusedAndStaysEmpty() throws {
    try withDropBench { b in
      try b.write(covered + behind, to: b.spoolPath)
      try FileManager.default.createDirectory(atPath: b.asidePath, withIntermediateDirectories: false)

      let r = try b.drop(covered, setAside: [1])

      expectRefused(r)
      #expect(b.spool == covered + behind)
      #expect(try FileManager.default.contentsOfDirectory(atPath: b.asidePath).isEmpty)
      #expect(r.stderr.contains("spool-unknown.jsonl"), "the shim does not name the file: \(r.stderr)")
    }
  }

  /// Without a reader, an open for writing blocks. With a reader, the open and the write both succeed, and the lines
  /// would go to the reader instead of a file.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aFIFOIsRefusedWithoutAHang(withAReader: Bool) throws {
    try withDropBench { b in
      try b.write(covered + behind, to: b.spoolPath)
      try #require(mkfifo(b.asidePath, 0o600) == 0)
      let reader = withAReader ? open(b.asidePath, O_RDONLY | O_NONBLOCK) : -1
      try #require(!withAReader || reader >= 0)
      defer { if reader >= 0 { close(reader) } }

      let r = try b.drop(covered, setAside: [1])

      expectRefused(r)
      #expect(b.spool == covered + behind)
      #expect(b.type(b.asidePath) == S_IFIFO)
    }
  }

  // MARK: A list or an argument that the shim refuses

  @Test(.timeLimit(.minutes(1)), arguments: badLists)
  func aListThatDoesNotNumberNLinesOfThePrefixInOrderChangesNeitherFile(bad: BadList) throws {
    try expectRefusal(
      bad.testDescription, arguments: [String(covered.count), spoolDigest(covered), bad.n, "0"], input: bad.input)
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["", "-1", "1.0", "١", "--force"])
  func aCountOfLinesThatIsNotANumberChangesNeitherFile(n: String) throws {
    try expectRefusal(
      "n '\(n)'", arguments: [String(covered.count), spoolDigest(covered), n, "0"], input: Data("[1]".utf8))
  }

  @Test(.timeLimit(.minutes(1)))
  func anotherCountOfArgumentsChangesNeitherFile() throws {
    for counts in [["1"], ["1", "0", "0"]] {
      try expectRefusal(
        "\(counts)", arguments: [String(covered.count), spoolDigest(covered)] + counts, input: Data("[1]".utf8))
    }
  }

  // MARK: A prefix that the shim refuses, or that holds a line that it can't read

  @Test(.timeLimit(.minutes(1)))
  func aHashOfOtherBytesChangesNeitherFile() throws {
    try expectRefusal(
      "a hash of other bytes", arguments: [String(covered.count), spoolDigest(behind), "1", "0"],
      input: Data("[1]".utf8))
  }

  @Test(.timeLimit(.minutes(1)))
  func aPrefixThatEndsInsideALineChangesNeitherFile() throws {
    let cut = Data(covered.dropLast(5))
    try expectRefusal(
      "a prefix that ends inside a line", arguments: [String(cut.count), spoolDigest(cut), "1", "0"],
      input: Data("[0]".utf8)
    )
  }

  /// The number names the line that is not a spool line, or the line before it.
  @Test(.timeLimit(.minutes(1)), arguments: [0, 1])
  func anUnreadableLineOfThePrefixStaysInTheSpoolAlsoWhenItIsNumbered(number: Int) throws {
    try withDropBench { b in
      let prefix = spoolLine(0) + Data("not json\n".utf8)
      try b.write(prefix + behind, to: b.spoolPath)

      let r = try b.drop(prefix, setAside: [number])

      #expect(r.status == 0, "\(r.stderr)")
      #expect(r.stdout == "[1]")
      #expect(b.spool == Data("not json\n".utf8) + behind)
      #expect(b.aside == (number == 0 ? spoolLine(0) : nil))
    }
  }

  // MARK: Files that the shim can't write

  @Test(.timeLimit(.minutes(1)))
  func aSetAsideFileThatCanNotBeWrittenLeavesTheSpoolAsItWas() throws {
    try withDropBench { b in
      try b.write(covered + behind, to: b.spoolPath)
      try b.write(spoolLine(90), to: b.asidePath)
      try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: b.asidePath)

      let r = try b.drop(covered, setAside: [1])

      expectRefused(r)
      #expect(b.spool == covered + behind)
      #expect(b.aside == spoolLine(90))
      #expect(b.type(b.stagedPath) == nil, "the drop left the file that it staged")
    }
  }

  /// A limit on the size of a file stands in for a full disk: the open succeeds, and the append fails partway.
  @Test(.timeLimit(.minutes(1)))
  func anAppendThatFailsPartwayLeavesBothFilesAsTheyWere() throws {
    try withDropBench { b in
      let lines = (0..<40).map { spoolLine($0, session: "gone", padding: 300) }
      let old = spoolLine(90)
      try b.write(joined(lines) + behind, to: b.spoolPath)
      try b.write(old, to: b.asidePath)
      let request = b.request(joined(lines), setAside: Array(lines.indices))

      // 8 blocks of 512 bytes. The kept rest is smaller, and the moved lines are larger.
      let r = try runCommand(
        "/bin/sh", ["-c", "ulimit -f 8; exec \"$@\"", "sh", b.python, b.shim] + request.arguments,
        env: b.environment, input: request.input, timeout: 30)

      expectRefused(r)
      #expect(r.stderr.contains("OSError"), "the append did not fail: \(r.stderr)")
      #expect(b.spool == joined(lines) + behind)
      #expect(b.aside == old)
      #expect(b.type(b.stagedPath) == nil, "the drop left the file that it staged")
    }
  }

  /// The shim writes the kept rest before it appends, so a rest that it can't write leaves both files as they were.
  @Test(.timeLimit(.minutes(1)))
  func aFolderThatCanNotBeWrittenLeavesBothFilesAsTheyWere() throws {
    try withDropBench { b in
      try b.write(covered + behind, to: b.spoolPath)
      try b.write(spoolLine(90), to: b.asidePath)
      try b.write(Data(), to: b.lockPath)
      try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: b.folder)
      defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: b.folder) }

      let r = try b.drop(covered, setAside: [1])

      expectRefused(r)
      #expect(b.spool == covered + behind)
      #expect(b.aside == spoolLine(90))
    }
  }

  // MARK: The lock and a kill

  @Test(.timeLimit(.minutes(1)))
  func theMoveWaitsForTheSpoolLock() throws {
    try withDropBench { b in
      try b.write(covered + behind, to: b.spoolPath)
      let lock = open(b.lockPath, O_CREAT | O_RDWR, 0o600)
      try #require(lock >= 0)
      defer { close(lock) }
      try #require(flock(lock, LOCK_EX) == 0)

      let drop = try b.start(covered, setAside: [1])
      let endedUnderTheLock = b.ended(drop, within: 1.5)
      let spoolWhileLocked = b.spool
      let asideWhileLocked = b.aside ?? Data()
      try #require(flock(lock, LOCK_UN) == 0)
      try #require(b.ended(drop, within: 20), "the drop did not finish after the lock was released")

      #expect(!endedUnderTheLock, "the drop did not wait for the spool lock")
      #expect(spoolWhileLocked == covered + behind)
      #expect(asideWhileLocked.isEmpty)
      #expect(drop.terminationStatus == 0)
      #expect(b.spool == behind)
      #expect(b.aside == spoolLine(1, session: "gone"))
    }
  }

  @Test(.timeLimit(.minutes(3)), arguments: [0, 20, 40, 60, 80, 120, 160, 250, 350, 500])
  func aKillAfterADelayLosesNoNumberedLine(milliseconds: Int) throws {
    try expectNoLossAfterAKill { _, _, _ in usleep(UInt32(milliseconds) * 1_000) }
  }

  /// The kill arrives a few ms after the set-aside file starts to grow. The shim may have finished by then.
  /// `SpoolDropStepTests.aKillAtAStepLosesNoNumberedLine` stops it at each exact step.
  @Test(.timeLimit(.minutes(3)), arguments: [0, 1, 3, 10])
  func aKillAfterTheSetAsideFileGrowsLosesNoNumberedLine(milliseconds: Int) throws {
    try expectNoLossAfterAKill { b, drop, oldSize in
      let deadline = Date().addingTimeInterval(30)
      while drop.isRunning && b.size(b.asidePath) == oldSize && Date() < deadline { usleep(100) }
      usleep(UInt32(milliseconds) * 1_000)
    }
  }

  /// Kills a drop of a large spool once `wait` returns, checks both files, and runs the next drop.
  private func expectNoLossAfterAKill(wait: (DropBench, Process, Int) -> Void) throws {
    try withDropBench { b in
      let large = LargeSpool()
      let old = spoolLine(90, session: "gone")
      try b.write(large.prefix + large.rest, to: b.spoolPath)
      try b.write(old, to: b.asidePath)

      let drop = try b.start(large.prefix, setAside: large.numbers)
      wait(b, drop, old.count)
      kill(drop.processIdentifier, SIGKILL)
      try #require(b.ended(drop, within: 10))

      // Swift Testing computes a difference of the two sides of a failed `==`, which takes minutes on 8 MB.
      let spool = b.spool
      let aside = try #require(b.aside)
      let uncut = spool == large.prefix + large.rest
      let cut = spool == large.rest
      try #require(uncut || cut, "the spool holds \(spool.count) bytes after the kill")
      let whole = aside == old + large.numbered
      let part = aside == (old + large.numbered).prefix(aside.count)
      #expect(whole || !cut, "the spool is cut and the set-aside file holds \(aside.count) bytes")
      #expect(part && aside.count >= old.count, "the set-aside file holds \(aside.count) other bytes")

      let prefix = uncut ? large.prefix : large.rest
      let moved = uncut ? large.numbered : spoolLine(70_001, session: "gone")
      let next = try b.drop(prefix, setAside: uncut ? large.numbers : [1])

      let newline = aside.last == 0x0a ? Data() : Data("\n".utf8)
      let spoolIsRight = b.spool == (uncut ? large.rest : Data())
      let asideIsRight = b.aside == aside + newline + moved
      #expect(next.status == 0, "\(next.stderr)")
      #expect(spoolIsRight, "the spool holds \(b.size(b.spoolPath)) bytes after the next drop")
      #expect(asideIsRight, "the set-aside file holds \(b.size(b.asidePath)) bytes after the next drop")
    }
  }
}
