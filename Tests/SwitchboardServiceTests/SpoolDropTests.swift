import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// About 8 MB of spool lines, which take the shim long enough to rewrite that another process can overlap it.
private func largePrefix() -> Data {
  var data = Data()
  for n in 0..<20_000 { data.append(spoolLine(n, padding: 300)) }
  return data
}

/// Lines inside the prefix that are not spool lines.
private let unreadable: [(name: String, bytes: Data)] = [
  ("text that is not JSON", Data("not json\n".utf8)),
  ("an empty line", Data("\n".utf8)),
  ("a JSON array", Data("[1,2]\n".utf8)),
  ("another version", Data("{\"v\":2,\"id\":\"\(spoolEventId(2))\",\"session\":\"s1\",\"payload\":{}}\n".utf8)),
  ("an id that is not well formed", Data("{\"v\":1,\"id\":\"12-1-zz\",\"session\":\"s1\",\"payload\":{}}\n".utf8)),
  ("no session", Data("{\"v\":1,\"id\":\"\(spoolEventId(2))\",\"payload\":{}}\n".utf8)),
  ("bytes that are not UTF-8", Data([0xff, 0xfe, 0x7b, 0x0a])),
  ("arrays nested too deeply for Python", Data((String(repeating: "[", count: 100_000) + "\n").utf8)),
]

/// `sb-shim spool-drop <bytes> <sha256> 0 0`, the destructive half of the spool cut. It takes the spool lock, checks
/// that the file still starts with bytes of that hash, and rewrites the file without them. It keeps a line that it
/// can't read. It refuses, and removes nothing, on a mismatch or any error. Each test asserts the exact bytes of the
/// file afterwards.
@Suite struct SpoolDropTests {
  // MARK: The drop

  @Test(.timeLimit(.minutes(1)), arguments: [1, 2, 3])
  func theDropRemovesExactlyThePrefixAndKeepsTheRest(lines: Int) throws {
    try withDropBench { b in
      let all = [spoolLine(1), spoolLine(2), spoolLine(3), spoolLine(4)]
      try b.write(all.reduce(Data(), +))
      let prefix = all.prefix(lines).reduce(Data(), +)

      let r = try b.drop(prefix)

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == all.dropFirst(lines).reduce(Data(), +))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aDropOfTheWholeSpoolLeavesAnEmptySpool() throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)

      let r = try b.drop(all)

      #expect(r.status == 0, "\(r.stderr)")
      #expect(FileManager.default.contents(atPath: b.spoolPath) == Data(), "the spool is not an empty file")
      #expect(b.type(b.spoolPath) == S_IFREG, "the spool is not a regular file")
    }
  }

  /// A line that the shim is still writing has no newline yet. It is behind the prefix, and its bytes stay.
  @Test(.timeLimit(.minutes(1)))
  func theDropKeepsATornLastLineByteForByte() throws {
    try withDropBench { b in
      let torn = Data(spoolLine(3).dropLast(7))
      try b.write(spoolLine(1) + spoolLine(2) + torn)

      try b.drop(spoolLine(1) + spoolLine(2))

      #expect(b.spool == torn)
    }
  }

  /// The shim on the box appended a line after sbd read the spool. The file still starts with the bytes that sbd
  /// read, so the drop removes those and keeps the new line.
  @Test(.timeLimit(.minutes(1)))
  func aLineAppendedAfterSbdReadTheSpoolIsStillThereAfterTheDrop() throws {
    try withDropBench { b in
      let read = spoolLine(1) + spoolLine(2)
      try b.write(read)
      try b.append(spoolLine(3))

      let r = try b.drop(read)

      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == spoolLine(3))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHookAfterADropAppendsBehindTheLinesThatStayed() throws {
    try withDropBench { b in
      try b.write(spoolLine(1) + spoolLine(2))
      try b.drop(spoolLine(1))

      let hook = try b.start(["hook"], input: Data(#"{"hook_event_name":"Stop","probe":"after"}"#.utf8))
      try #require(b.ended(hook, within: 10))

      let parsed = Spool.parse(b.spool)
      #expect(b.spool.starts(with: spoolLine(2)))
      #expect(parsed.firstUnreadable == nil)
      #expect(parsed.lines.map { $0.payload["probe"]?.string } == [nil, "after"])
    }
  }

  // MARK: A mismatch removes nothing

  @Test(.timeLimit(.minutes(1)))
  func aHashOfOtherBytesRemovesNothing() throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)

      let r = try b.drop(
        arguments: [String(spoolLine(1).count), spoolDigest(spoolLine(2))] + DropBench.noLines.arguments,
        input: DropBench.noLines.input)

      #expect(r.status != 0)
      #expect(b.spool == all)
    }
  }

  /// The count and the hash are of the same length of bytes, with one byte different from the file's.
  @Test(.timeLimit(.minutes(1)))
  func aPrefixThatDiffersFromTheFileInOneByteRemovesNothing() throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)
      var changed = spoolLine(1)
      changed[changed.count - 3] ^= 0x01

      let r = try b.drop(changed)

      #expect(r.status != 0)
      #expect(b.spool == all)
    }
  }

  /// Another cut ran between sbd's read and this one, so the file no longer starts with what sbd read.
  @Test(.timeLimit(.minutes(1)))
  func aFileWhoseStartChangedAfterSbdReadItRemovesNothing() throws {
    try withDropBench { b in
      let read = spoolLine(1) + spoolLine(2)
      try b.write(spoolLine(2) + spoolLine(3))

      let r = try b.drop(read)

      #expect(r.status != 0)
      #expect(b.spool == spoolLine(2) + spoolLine(3))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aFileShorterThanTheCountRemovesNothing() throws {
    try withDropBench { b in
      try b.write(spoolLine(1))

      let r = try b.drop(spoolLine(1) + spoolLine(2))

      #expect(r.status != 0)
      #expect(b.spool == spoolLine(1))
    }
  }

  /// The hash matches the first bytes of the file, and the count names more bytes than were hashed.
  @Test(.timeLimit(.minutes(1)))
  func aCountThatDoesNotMatchTheHashedBytesRemovesNothing() throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2) + spoolLine(3)
      try b.write(all)

      let r = try b.drop(
        arguments: [String((spoolLine(1) + spoolLine(2)).count), spoolDigest(spoolLine(1))]
          + DropBench.noLines.arguments, input: DropBench.noLines.input)

      #expect(r.status != 0)
      #expect(b.spool == all)
    }
  }

  @Test(.timeLimit(.minutes(1)), arguments: ["", "0", "abc", String(repeating: "0", count: 64), "sha256:"])
  func aHashThatIsNotTheHashOfThePrefixRemovesNothing(hash: String) throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)

      let r = try b.drop(
        arguments: [String(spoolLine(1).count), hash] + DropBench.noLines.arguments, input: DropBench.noLines.input)

      #expect(r.status != 0)
      #expect(b.spool == all)
    }
  }

  // MARK: The prefix must be whole lines

  @Test(.timeLimit(.minutes(1)))
  func aZeroByteDropLeavesTheFileAsItWas() throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)

      try b.drop(Data())

      #expect(b.spool == all)
    }
  }

  /// The hash is right, and the prefix ends inside a line. The drop would leave half a line at the start.
  @Test(.timeLimit(.minutes(1)), arguments: [1, 7, -1])
  func aPrefixThatEndsInsideALineRemovesNothing(offset: Int) throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)
      let count = offset > 0 ? offset : spoolLine(1).count + spoolLine(2).count + offset

      let r = try b.drop(Data(all.prefix(count)))

      #expect(r.status != 0)
      #expect(b.spool == all)
    }
  }

  /// The hash is right, and the prefix holds a line that is not a spool line. sbd never recorded such a line, so it
  /// stays although sbd did not say so.
  @Test(.timeLimit(.minutes(1)), arguments: unreadable.indices)
  func anUnreadableLineOfThePrefixStaysAndTheShimNamesIt(shape: Int) throws {
    try withDropBench { b in
      let (name, bad) = unreadable[shape]
      let all = spoolLine(1) + bad + spoolLine(3)
      try b.write(all)

      let r = try b.drop(spoolLine(1) + bad)

      #expect(r.status == 0, "\(name): \(r.stderr)")
      #expect(r.stdout == "[1]", "\(name)")
      #expect(b.spool == bad + spoolLine(3), "\(name)")
    }
  }

  /// Lines that Python's JSON reader takes more loosely than sbd's. sbd never recorded such a line.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      "{\"v\":true,\"id\":\"01700000000000000002-4242-0002\",\"session\":\"s1\",\"payload\":{}}\n",
      "{\"v\":1,\"id\":\"99999999999999999999-4242-0002\",\"session\":\"s1\",\"payload\":{}}\n",
      "{\"v\":1,\"id\":\"01700000000000000002-12345678901-0002\",\"session\":\"s1\",\"payload\":{}}\n",
      "{\"v\":1,\"id\":\"01700000000000000002-4242-0002\\n\",\"session\":\"s1\",\"payload\":{}}\n",
      "{\"v\":1,\"id\":\"01700000000000000002-4242-0002\",\"session\":\"s1\",\"payload\":[]}\n",
      "{\"v\":1,\"id\":\"٠١٧٠٠٠٠٠٠٠٠٠٠٠٠٠٠٠٠٠٠٢-4242-0002\",\"session\":\"s1\",\"payload\":{}}\n",
    ])
  func aLineThatOnlyALooseReaderTakesStaysAndTheShimNamesIt(bad: String) throws {
    try withDropBench { b in
      let all = spoolLine(1) + Data(bad.utf8) + spoolLine(3)
      try b.write(all)

      let r = try b.drop(spoolLine(1) + Data(bad.utf8))

      #expect(r.status == 0, "\(bad): \(r.stderr)")
      #expect(r.stdout == "[1]", "\(bad)")
      #expect(b.spool == Data(bad.utf8) + spoolLine(3), "\(bad)")
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aHashInUppercaseRemovesNothing() throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)

      let r = try b.drop(
        arguments: [String(spoolLine(1).count), spoolDigest(spoolLine(1)).uppercased()] + DropBench.noLines.arguments,
        input: DropBench.noLines.input)

      #expect(r.status != 0)
      #expect(b.spool == all)
    }
  }

  /// The drop writes the kept lines to a file beside the spool first. A link at that name leads to another file,
  /// which the drop must not write.
  @Test(.timeLimit(.minutes(1)))
  func aLinkAtTheNameOfTheDropsOwnFileIsNotWrittenThrough() throws {
    try withDropBench { b in
      try b.write(spoolLine(1) + spoolLine(2))
      let other = "\(b.home)/other.txt"
      try Data("keep me\n".utf8).write(to: URL(fileURLWithPath: other))
      try FileManager.default.createSymbolicLink(atPath: "\(b.spoolPath).drop", withDestinationPath: other)

      let r = try b.drop(spoolLine(1))

      #expect(FileManager.default.contents(atPath: other) == Data("keep me\n".utf8))
      #expect(r.status == 0, "\(r.stderr)")
      #expect(b.spool == spoolLine(2))
    }
  }

  /// The spool's name is a link to a file elsewhere. The drop replaces the link and leaves that file as it was.
  @Test(.timeLimit(.minutes(1)))
  func aSpoolThatIsALinkLeavesTheFileThatItLeadsToAsItWas() throws {
    try withDropBench { b in
      let other = "\(b.home)/elsewhere.jsonl"
      let all = spoolLine(1) + spoolLine(2)
      try all.write(to: URL(fileURLWithPath: other))
      try FileManager.default.createSymbolicLink(atPath: b.spoolPath, withDestinationPath: other)

      try b.drop(spoolLine(1))

      #expect(FileManager.default.contents(atPath: other) == all)
      let left = b.spool
      #expect(left == all || left == spoolLine(2), "the spool holds \(left.count) bytes")
    }
  }

  /// The spool's folder is a link to a folder elsewhere that holds a spool. The drop refuses, and the folder that
  /// the link leads to stays as it was.
  @Test(.timeLimit(.minutes(1)))
  func aSpoolFolderThatIsALinkIsRefusedAndTheFolderThatItLeadsToStaysAsItWas() throws {
    try withDropBench { b in
      let target = "\(b.home)/elsewhere"
      try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
      let all = spoolLine(1) + spoolLine(2)
      try all.write(to: URL(fileURLWithPath: "\(target)/spool.jsonl"))
      let link = "\(b.home)/linked"
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

      let r = try runCommand(
        b.python,
        [b.shim, "spool-drop", String(spoolLine(1).count), spoolDigest(spoolLine(1))] + DropBench.noLines.arguments,
        env: ["PATH": "/usr/bin:/bin", "HOME": b.home, "SB_HOME": link], input: DropBench.noLines.input, timeout: 30)

      #expect(r.status != 0)
      #expect(FileManager.default.contents(atPath: "\(target)/spool.jsonl") == all)
      #expect(try FileManager.default.contentsOfDirectory(atPath: target) == ["spool.jsonl"])
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aSpoolFolderThatIsAFileIsRefusedAndKeepsTheFile() throws {
    try withDropBench { b in
      let file = "\(b.home)/not-a-folder"
      try Data("keep\n".utf8).write(to: URL(fileURLWithPath: file))

      let r = try runCommand(
        b.python,
        [b.shim, "spool-drop", String(spoolLine(1).count), spoolDigest(spoolLine(1))] + DropBench.noLines.arguments,
        env: ["PATH": "/usr/bin:/bin", "HOME": b.home, "SB_HOME": file], input: DropBench.noLines.input, timeout: 30)

      #expect(r.status != 0)
      #expect(FileManager.default.contents(atPath: file) == Data("keep\n".utf8))
    }
  }

  // MARK: Arguments and errors

  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      [], ["12"], ["-1", "x"], ["abc", "x"], ["1.5", "x"], ["1e3", "x"], ["0x10", "x"], ["", ""], ["١٢", "x"],
    ] as [[String]])
  func argumentsThatAreNotACountAndAHashRemoveNothing(arguments: [String]) throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)

      let counts = arguments.count == 2 ? DropBench.noLines.arguments : []
      let r = try b.drop(arguments: arguments + counts, input: DropBench.noLines.input)

      #expect(r.status != 0)
      #expect(b.spool == all)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aNegativeCountWithTheHashOfNothingRemovesNothing() throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)

      let r = try b.drop(
        arguments: ["-\(spoolLine(1).count)", spoolDigest(Data())] + DropBench.noLines.arguments,
        input: DropBench.noLines.input)

      #expect(r.status != 0)
      #expect(b.spool == all)
    }
  }

  /// The sbd of an earlier version sends two or three arguments, and reads exit 0 as a cut that took out every line
  /// of the prefix. This shim keeps a line that it can't read, so it refuses that sbd.
  @Test(.timeLimit(.minutes(1)), arguments: [[], ["0"], ["1"], ["0", "0", "0"]] as [[String]], [false, true])
  func aRequestWithAnotherCountOfArgumentsRemovesNothing(counts: [String], unreadable: Bool) throws {
    try withDropBench { b in
      let prefix = spoolLine(1) + (unreadable ? Data("not json\n".utf8) : spoolLine(2))
      try b.write(prefix + spoolLine(3))

      let r = try b.drop(
        arguments: [String(prefix.count), spoolDigest(prefix)] + counts,
        input: Data((counts.first == "1" ? "[0]" : "[]").utf8))

      #expect(r.status != 0)
      #expect(r.stdout.isEmpty)
      #expect(b.spool == prefix + spoolLine(3))

      // The same file takes the four arguments, so the count of arguments is the only cause.
      let valid = try b.drop(prefix)
      #expect(valid.status == 0, "\(valid.stderr)")
      #expect(b.spool == (unreadable ? Data("not json\n".utf8) : Data()) + spoolLine(3))
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func anExtraArgumentRemovesNothing() throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)

      let r = try b.drop(
        arguments: [String(spoolLine(1).count), spoolDigest(spoolLine(1))] + DropBench.noLines.arguments + ["--force"],
        input: DropBench.noLines.input)

      #expect(r.status != 0)
      #expect(b.spool == all)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  func aDropWithNoSpoolFileFailsAndCreatesNoSpool() throws {
    try withDropBench { b in
      let r = try b.drop(spoolLine(1))

      #expect(r.status != 0)
      #expect(!FileManager.default.fileExists(atPath: b.spoolPath))
    }
  }

  /// The drop can't rewrite the file, so it leaves the file as it was.
  @Test(.timeLimit(.minutes(1)))
  func aDropThatCanNotWriteTheFolderRemovesNothing() throws {
    try withDropBench { b in
      let all = spoolLine(1) + spoolLine(2)
      try b.write(all)
      try Data().write(to: URL(fileURLWithPath: b.lockPath))
      try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: b.spoolPath)
      try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: b.folder)
      defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: b.folder) }

      let r = try b.drop(spoolLine(1))

      #expect(r.status != 0)
      #expect(b.spool == all)
    }
  }

  /// The hook's contract stays: it exits 0 and prints nothing whatever happens.
  @Test(.timeLimit(.minutes(1)))
  func theHookStillExitsZeroAndPrintsNothingOnAFailure() throws {
    try withDropBench { b in
      let r = try runCommand(b.python, [b.shim, "hook"], env: b.environment, input: Data("not json".utf8), timeout: 20)

      #expect(r.status == 0)
      #expect(r.stdout.isEmpty)
    }
  }

  // MARK: The lock

  /// A hook holds the spool lock while it appends. The drop waits for the lock, so it never rewrites the file
  /// around a line that is half written.
  @Test(.timeLimit(.minutes(1)))
  func theDropWaitsForTheSpoolLockAndKeepsTheLineWrittenUnderIt() throws {
    try withDropBench { b in
      let read = spoolLine(1) + spoolLine(2)
      try b.write(read)
      let lock = open(b.lockPath, O_CREAT | O_RDWR, 0o600)
      try #require(lock >= 0)
      defer { close(lock) }
      try #require(flock(lock, LOCK_EX) == 0)

      let drop = try b.start(
        ["spool-drop", String(read.count), spoolDigest(read)] + DropBench.noLines.arguments,
        input: DropBench.noLines.input)
      let endedUnderTheLock = b.ended(drop, within: 1.5)
      let whileLocked = b.spool
      try b.append(spoolLine(3))
      try #require(flock(lock, LOCK_UN) == 0)
      try #require(b.ended(drop, within: 20), "the drop did not finish after the lock was released")

      #expect(!endedUnderTheLock, "the drop did not wait for the spool lock")
      #expect(whileLocked == read)
      #expect(drop.terminationStatus == 0)
      #expect(b.spool == spoolLine(3))
    }
  }

  /// Hooks append while the drop runs. Every line that a hook wrote is in the file afterwards, whole.
  @Test(.timeLimit(.minutes(2)))
  func hooksThatAppendWhileTheDropRunsLoseNoLine() throws {
    try withDropBench { b in
      // A large prefix makes the rewrite take long enough for the hooks to overlap it.
      let read = largePrefix()
      try b.write(read + spoolLine(70_000))
      let markers = (0..<12).map { "during-\($0)" }
      func hook(_ marker: String) throws -> Process {
        try b.start(["hook"], input: Data(#"{"hook_event_name":"Notification","probe":"\#(marker)"}"#.utf8))
      }

      var running = try markers.prefix(4).map(hook)
      let drop = try b.start(
        ["spool-drop", String(read.count), spoolDigest(read)] + DropBench.noLines.arguments,
        input: DropBench.noLines.input)
      running += try markers.dropFirst(4).map(hook)
      for p in running + [drop] { try #require(b.ended(p, within: 60)) }

      let after = b.spool
      let parsed = Spool.parse(after)
      #expect(drop.terminationStatus == 0)
      #expect(after.starts(with: spoolLine(70_000)), "the line behind the prefix is not first in the file")
      #expect(parsed.firstUnreadable == nil, "a line is torn at byte \(parsed.firstUnreadable ?? -1)")
      #expect(parsed.complete == after.count)
      #expect(parsed.lines.count == 1 + markers.count)
      #expect(Set(parsed.lines.compactMap { $0.payload["probe"]?.string }) == Set(markers))
    }
  }

  /// The link can drop while the drop runs, which ends the command at any point. The file is then the one from
  /// before or the one without the prefix, never a part of either.
  @Test(.timeLimit(.minutes(3)), arguments: [0, 20, 40, 60, 80, 120, 160, 250])
  func aDropThatIsKilledLeavesTheWholeFileOrTheFileWithoutThePrefix(milliseconds: Int) throws {
    try withDropBench { b in
      let read = largePrefix()
      let rest = spoolLine(70_000) + spoolLine(70_001)
      try b.write(read + rest)

      let drop = try b.start(
        ["spool-drop", String(read.count), spoolDigest(read)] + DropBench.noLines.arguments,
        input: DropBench.noLines.input)
      usleep(UInt32(milliseconds) * 1_000)
      kill(drop.processIdentifier, SIGKILL)
      try #require(b.ended(drop, within: 10))

      let after = b.spool
      #expect(after == rest || after == read + rest, "the spool holds \(after.count) bytes after the kill")
    }
  }

  /// A drop that was killed left its lock, which the kernel released. The next drop works.
  @Test(.timeLimit(.minutes(1)))
  func aDropAfterAKilledDropStillWorks() throws {
    try withDropBench { b in
      let read = largePrefix()
      try b.write(read + spoolLine(70_000))
      let killed = try b.start(
        ["spool-drop", String(read.count), spoolDigest(read)] + DropBench.noLines.arguments,
        input: DropBench.noLines.input)
      usleep(60_000)
      kill(killed.processIdentifier, SIGKILL)
      try #require(b.ended(killed, within: 10))
      let left = b.spool
      try #require(left == spoolLine(70_000) || left == read + spoolLine(70_000))

      if left != spoolLine(70_000) { try b.drop(read) }

      // Swift Testing computes a difference of the two sides of a failed `==`, which takes minutes on 8 MB.
      let cut = b.spool == spoolLine(70_000)
      #expect(cut, "the spool holds \(b.spool.count) bytes after the second drop")
    }
  }
}
