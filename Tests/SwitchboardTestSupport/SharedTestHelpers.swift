import Foundation
import Testing

@testable import SwitchboardCore

extension CustomTestStringConvertible where Self: RawRepresentable, Self.RawValue == String {
  public var testDescription: String { rawValue }
}

/// One case of a parameterized test, described by the name of the test it stands for.
public struct Named<Value: Sendable>: Sendable, CustomTestStringConvertible {
  public let testDescription: String
  public let value: Value

  public init(_ name: String, _ value: Value) {
    testDescription = name
    self.value = value
  }
}

/// A machine with no folders, no processes, and commands that succeed with no output.
public protocol InertMachine: Machine {}

extension InertMachine {
  public func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    CommandResult(status: 0, stdout: "", stderr: "")
  }

  public func isFolder(_ path: String) -> Bool { false }
  public func modified(_ path: String) -> Date? { nil }
  public func list(_ folder: String) -> [String] { [] }
  public func find(_ name: String, inFoldersOf parent: String) -> String? { nil }
  public func createFolder(_ path: String) throws {}
  public func signal(_ pid: Int, _ signal: Int32) {}
}

/// This Mac, for each member that a double does not replace.
public protocol ForwardingMachine: Machine {}

extension ForwardingMachine {
  public func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    try LocalMachine().run(executable, args, env: env, input: input, timeout: timeout)
  }

  public func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    LocalMachine().read(path, from: offset, count: count)
  }

  public func size(_ path: String) -> UInt64? { LocalMachine().size(path) }
  public func exists(_ path: String) -> Bool { LocalMachine().exists(path) }
  public func isFolder(_ path: String) -> Bool { LocalMachine().isFolder(path) }
  public func modified(_ path: String) -> Date? { LocalMachine().modified(path) }
  public func list(_ folder: String) -> [String] { LocalMachine().list(folder) }
  public func find(_ name: String, inFoldersOf parent: String) -> String? {
    LocalMachine().find(name, inFoldersOf: parent)
  }
  public func createFolder(_ path: String) throws { try LocalMachine().createFolder(path) }
  public func signal(_ pid: Int, _ signal: Int32) { LocalMachine().signal(pid, signal) }
}

/// Holds files in memory and tells their paths apart by their bytes, as a Linux host does. With `answersChunks` false
/// it refuses each read of more than one byte.
public struct BytePathMachine: ForwardingMachine {
  private let files: [[UInt8]: Data]
  private let answersChunks: Bool

  public init(_ files: [(path: String, text: String)], answersChunks: Bool = true) {
    self.files = Dictionary(
      files.map { (Array($0.path.utf8), Data($0.text.utf8)) }, uniquingKeysWith: { _, last in last })
    self.answersChunks = answersChunks
  }

  public func size(_ path: String) -> UInt64? { files[Array(path.utf8)].map { UInt64($0.count) } }

  public func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    guard let data = files[Array(path.utf8)], answersChunks || count == 1 else { return nil }
    let rest = data.dropFirst(Int(offset))
    return Data(count.map { rest.prefix($0) } ?? rest)
  }
}

/// The one paragraph that cmark reads from `markdown`.
public func paragraph(_ markdown: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> MarkdownText {
  let blocks = MarkdownBlock.parse(markdown)
  try #require(blocks.count == 1, "\(markdown) parses to \(blocks)", sourceLocation: sourceLocation)
  guard case .paragraph(let text) = blocks[0] else {
    Issue.record("\(markdown) parses to \(blocks[0]), not a paragraph", sourceLocation: sourceLocation)
    return MarkdownText()
  }
  return text
}

/// The message of the error that the body throws, or "no error".
public func message(_ body: () throws -> Any) -> String {
  do {
    _ = try body()
    return "no error"
  } catch {
    return "\(error)"
  }
}

/// The lines that are only `tag`, so a mention of the tag inside a sentence does not count.
public func tagLines(_ text: String, _ tag: String) -> Int {
  text.split(separator: "\n", omittingEmptySubsequences: false).filter { $0 == tag }.count
}

public func suggest(
  _ candidates: [GroupSuggestions.Candidate], groups: [SessionGroup] = [], declined: Set<String> = [],
  limit: Int = GroupSuggestions.defaultLimit
) -> [GroupSuggestion] {
  GroupSuggestions.make(candidates: candidates, groups: groups, declined: declined, limit: limit)
}

public func write(_ data: Data, to path: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try data.write(to: URL(fileURLWithPath: path))
}

public func write(_ text: String, to path: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try text.write(toFile: path, atomically: true, encoding: .utf8)
}

public func withStore(_ body: (Store) throws -> Void) throws {
  let dir = try tempFolder()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  try body(try Store(path: "\(dir)/sb.db"))
}

public func withDetails(_ pr: PullRequest, _ details: MergeDetails?) -> PullRequest {
  var pr = pr
  pr.mergeDetails = details
  return pr
}

/// A one-row work table under `header`.
public func table(_ header: String, _ row: String) -> String {
  let columns = header.split(separator: "|", omittingEmptySubsequences: true).count
  let separator = "|" + String(repeating: " --- |", count: columns)
  return "\(header)\n\(separator)\n\(row)\n"
}

public func url(_ repo: String, _ number: Int) -> String { "https://github.com/\(repo)/pull/\(number)" }

/// The pid that a script wrote to the file, or nil when it wrote none.
public func writtenPid(_ file: String) -> pid_t? {
  guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { return nil }
  return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
}

public func since(_ start: Date) -> Double { Date().timeIntervalSince(start) }

public func textBlock(_ text: String) -> JSON { ["type": "text", "text": .string(text)] }

/// The query without whitespace, so a check doesn't depend on its layout.
public func compact(_ query: String) -> String { query.filter { !$0.isWhitespace } }

/// For each cut of `events`, saves a snapshot of the events before the cut, appends the rest, and refreshes the
/// snapshot again. The body gets the cut, the second refresh, and a full replay of the stored events.
public func forEachSnapshotCut(
  of session: Session, _ events: [Event],
  _ body: (_ cut: Int, _ second: (snapshot: SessionSnapshot, outcome: SnapshotOutcome), _ full: SessionReplay) throws
    -> Void
) throws {
  let dir = try tempFolder()
  defer { try? FileManager.default.removeItem(atPath: dir) }
  let store = try Store(path: "\(dir)/sb.db")
  for cut in 1..<events.count {
    try store.delete(session: SessionRemoval(id: session.id, name: session.name))
    try store.save(session)
    for e in events[..<cut] { try store.append(e) }
    try Snapshots.refresh(store, session, build: "b1")
    for e in events[cut...] { try store.append(e) }

    let second = try Snapshots.refresh(store, session, build: "b1")

    let full = SessionReplay.replaying(try store.events(session: session.id), session: session)
    try body(cut, second, full)
  }
}

extension Store {
  /// Every closing record of every project and of no project, newest first.
  public func sessionRecords() throws -> [SessionRecord] {
    try (recordedProjects().sorted() + [nil]).flatMap { try recordRows(project: $0) }.map { try $0.record() }
      .sorted { $0.removed > $1.removed }
  }
}
