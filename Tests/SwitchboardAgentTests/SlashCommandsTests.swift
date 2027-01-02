import Foundation
import Testing

@testable import SwitchboardCore

/// Fixtures/SkillListing holds `skill_listing` lines that Claude Code 2.1.318
/// and 2.1.322 wrote, trimmed to a few items. manager-launches.jsonl keeps a
/// constructed line order whose timestamps are out of order, because the fold
/// goes by line order. probe-repo/dot-claude holds the files that
/// probe-listing.jsonl was made from. Tests copy it to a temporary folder as
/// `.claude`.
private let skillListingFolder = coreFixtures.appendingPathComponent("SkillListing")

private func listingFixture(_ name: String) -> String {
  skillListingFolder.appendingPathComponent(name).path
}

private func fixtureLines(_ name: String) throws -> [String] {
  try String(contentsOfFile: listingFixture(name), encoding: .utf8).split(separator: "\n").map(String.init)
}

/// The listing items of one line of a fixture.
private func fixtureItems(_ name: String, line: Int = 0) throws -> [SlashCommand] {
  let object = try #require(JSON.parse(try fixtureLines(name)[line]))
  return SkillListing.items(try #require(object["attachment"]))
}

/// A `skill_listing` attachment with the names and the Markdown content.
private func attachment(_ names: [String], _ content: String, initial: Bool = true) -> JSON {
  [
    "type": "skill_listing", "content": .string(content), "skillCount": .number(Double(names.count)),
    "isInitial": .bool(initial), "names": .array(names.map(JSON.string)),
  ]
}

/// A transcript line that holds the attachment.
private func listingLine(_ attachment: JSON, sidechain: Bool = false) -> String {
  JSON.object(["type": "attachment", "isSidechain": .bool(sidechain), "attachment": attachment]).text
}

private func row(_ name: String, in commands: [SlashCommand]?) -> SlashCommand? {
  commands?.first { $0.name == name }
}

private func names(_ commands: [SlashCommand]?) -> Set<String> { Set((commands ?? []).map(\.name)) }

/// The commands by name, so that two paths compare without their order.
private func keyed(_ commands: [SlashCommand]?) -> [String: SlashCommand]? {
  commands.map { Dictionary($0.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }) }
}

private func append(_ text: String, to path: String) throws {
  let handle = try #require(FileHandle(forWritingAtPath: path))
  defer { try? handle.close() }
  try handle.seekToEnd()
  try handle.write(contentsOf: Data(text.utf8))
}

private func fileSize(_ path: String) throws -> UInt64 {
  try #require((try FileManager.default.attributesOfItem(atPath: path))[.size] as? UInt64)
}

/// The lines, each ended by a new line.
private func joined(_ lines: some Sequence<String>) -> String { lines.map { $0 + "\n" }.joined() }

/// A read of the whole transcript into a new state.
private func freshRead(_ path: String, on machine: any Machine = LocalMachine()) -> SkillListing.State {
  var state = SkillListing.State()
  _ = SkillListing.read(path, into: &state, on: machine)
  return state
}

/// A read that continues from the state's offset.
private func readOn(_ path: String, _ state: inout SkillListing.State, on machine: any Machine = LocalMachine()) {
  let offset = state.offset
  _ = SkillListing.read(path, from: offset, into: &state, on: machine)
}

/// A skill file with frontmatter.
private func skillFile(_ name: String, _ description: String, _ flags: String...) -> String {
  (["---", "name: \(name)", "description: \(description)"] + flags + ["---", "Say hi.", ""]).joined(separator: "\n")
}

/// A temporary account folder and a cwd, optionally holding a copy of
/// probe-repo/dot-claude as `.claude`.
private struct Folders {
  let root: String
  var account: String { "\(root)/account" }
  var cwd: String { "\(root)/repo" }

  init(probe: Bool) throws {
    root = try tempFolder()
    try FileManager.default.createDirectory(atPath: "\(root)/account", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: "\(root)/repo", withIntermediateDirectories: true)
    if probe {
      try FileManager.default.copyItem(
        atPath: listingFixture("probe-repo/dot-claude"), toPath: "\(root)/repo/.claude")
    }
  }

  func remove() { try? FileManager.default.removeItem(atPath: root) }

  func scan() -> [ScannedSkill] { SkillFolders.scan(account: account, cwd: cwd, on: LocalMachine()) }

  /// The rows for the listing, or for the scan alone when `listing` is nil.
  func rows(listing: [SlashCommand]?) -> [SlashCommand] {
    SlashCommands.merge(
      listing: listing, scanned: scan(), overrides: SkillFolders.overrides(account: account, on: LocalMachine()))
  }
}

/// The rows that are not built-ins.
private func own(_ rows: [SlashCommand]) -> [SlashCommand] { rows.filter { $0.source != .builtIn } }

private let builtInNames = Set(SlashCommand.builtIns.map(\.name))

/// Forwards to this Mac and counts the bytes that `read` returns.
private final class CountingMachine: ForwardingMachine, @unchecked Sendable {
  private let local = LocalMachine()
  private let lock = NSLock()
  private var count = 0

  var bytesRead: Int {
    get { lock.withLock { count } }
    set { lock.withLock { count = newValue } }
  }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    let data = local.read(path, from: offset, count: count)
    lock.withLock { self.count += data?.count ?? 0 }
    return data
  }
}

/// Forwards to this Mac, but reports `staleSize` as every file's size while
/// it is set, as a size read before the file grew does.
private final class StaleSizeMachine: ForwardingMachine, @unchecked Sendable {
  private let local = LocalMachine()
  private let lock = NSLock()
  private var stale: UInt64?

  init(size: UInt64) { stale = size }

  var staleSize: UInt64? {
    get { lock.withLock { stale } }
    set { lock.withLock { stale = newValue } }
  }

  func size(_ path: String) -> UInt64? { staleSize ?? local.size(path) }
}

/// Forwards to this Mac, but returns nil for each read whose offset and count
/// `failsRead` accepts, and for every size while `failsSize` is true, as a
/// dropped SSH connection does.
private final class FailingMachine: ForwardingMachine, @unchecked Sendable {
  private let local = LocalMachine()
  private let lock = NSLock()
  private var readRule: (@Sendable (UInt64, Int?) -> Bool)?
  private var sizeRule = false

  init(failsRead: (@Sendable (UInt64, Int?) -> Bool)? = nil, failsSize: Bool = false) {
    readRule = failsRead
    sizeRule = failsSize
  }

  /// Ends every failure.
  func heal() {
    lock.withLock {
      readRule = nil
      sizeRule = false
    }
  }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    if let rule = lock.withLock({ readRule }), rule(offset, count) { return nil }
    return local.read(path, from: offset, count: count)
  }

  func size(_ path: String) -> UInt64? { lock.withLock { sizeRule } ? nil : local.size(path) }
}

/// Forwards to this Mac, but refuses each read after the first `chunks` of an attempt, and each read of a byte that an
/// earlier read got. It always answers a read of one byte, because a walk asks for the last byte before its first
/// chunk.
private final class OnceMachine: ForwardingMachine, @unchecked Sendable {
  private let chunks: Int
  private let lock = NSLock()
  private var left: Int
  private var got: [Range<UInt64>] = []
  private var repeated = false

  init(chunks: Int) { (self.chunks, left) = (chunks, chunks) }

  /// Whether a read asked for a byte that an earlier read got.
  var askedAgain: Bool { lock.withLock { repeated } }

  func startAttempt() { lock.withLock { left = chunks } }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    let data = LocalMachine().read(path, from: offset, count: count)
    guard count != 1, let data else { return data }
    return lock.withLock {
      let range = offset..<(offset + UInt64(data.count))
      if got.contains(where: { $0.overlaps(range) }) {
        repeated = true
        return nil
      }
      guard left > 0 else { return nil }
      left -= 1
      got.append(range)
      return data
    }
  }
}

/// Forwards to this Mac, but leaves out the last byte of each chunk that starts before `end`.
private struct ShortChunkMachine: ForwardingMachine {
  let end: UInt64

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    let data = LocalMachine().read(path, from: offset, count: count)
    return count != 1 && offset < end ? data?.dropLast() : data
  }
}

/// Forwards to this Mac, and runs `change` once, before its read number `number`, which counts from 1.
private final class ChangingMachine: ForwardingMachine, @unchecked Sendable {
  private let lock = NSLock()
  private var left: Int
  private let change: () -> Void

  init(beforeRead number: Int, _ change: @escaping () -> Void) { (left, self.change) = (number, change) }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    let isDue = lock.withLock {
      left -= 1
      return left == 0
    }
    if isDue { change() }
    return LocalMachine().read(path, from: offset, count: count)
  }
}

/// Forwards to this Mac, counts the reads of one byte, and refuses every other read until `heal`.
private final class LastByteMachine: ForwardingMachine, @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  private var refuses = true

  var lastByteReads: Int { lock.withLock { count } }

  func heal() { lock.withLock { refuses = false } }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    let refused = lock.withLock {
      if count == 1 { self.count += 1 }
      return count != 1 && refuses
    }
    return refused ? nil : LocalMachine().read(path, from: offset, count: count)
  }
}

/// When the file has its last byte again, after the read of that byte got none.
private enum LastByteBack: String, CaseIterable, Sendable {
  case never, afterTheLastByteRead, beforeTheChunk
}

/// Forwards to this Mac, but writes `cut` to the file before the first read of one byte, so that read gets no byte.
/// It writes `whole` as `back` says.
private final class LostByteMachine: ForwardingMachine, @unchecked Sendable {
  private let path: String
  private let whole: String
  private let cut: String
  private let back: LastByteBack
  private let lock = NSLock()
  private var isLost = false
  private var isBack = false

  init(_ path: String, whole: String, cut: String, back: LastByteBack) {
    (self.path, self.whole, self.cut, self.back) = (path, whole, cut, back)
  }

  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? {
    let isFirst = lock.withLock {
      guard count == 1, !isLost else { return false }
      isLost = true
      return true
    }
    if isFirst {
      try? write(cut, to: self.path)
      let data = LocalMachine().read(path, from: offset, count: count)
      if back == .afterTheLastByteRead { try? write(whole, to: self.path) }
      return data
    }
    let isDue = lock.withLock {
      guard back == .beforeTheChunk, count != 1, !isBack else { return false }
      isBack = true
      return true
    }
    if isDue { try? write(whole, to: self.path) }
    return LocalMachine().read(path, from: offset, count: count)
  }
}

@Suite struct SkillListingItemTests {
  @Test func projectListingKeepsTheOrderOfTheNamesArray() throws {
    let items = try fixtureItems("project-listing.jsonl")

    #expect(
      items.map(\.name) == [
        "commit", "adding-activity-logging", "analyzing-insights-across-teams", "conventions", "claude-api",
        "anthropic-skills:computer-use", "anthropic-skills:pdf",
      ])
  }

  @Test(arguments: [
    "analyzing-insights-across-teams", "conventions", "anthropic-skills:computer-use", "anthropic-skills:pdf",
  ])
  func bareItemHasNoDescription(_ name: String) throws {
    let items = try fixtureItems("project-listing.jsonl")

    let item = try #require(row(name, in: items))

    #expect(item.description == nil)
  }

  @Test func describedItemKeepsItsDescription() throws {
    let items = try fixtureItems("project-listing.jsonl")

    #expect(
      row("commit", in: items)?.description == "Commit staged/unstaged changes with a well-crafted commit message.")
  }

  @Test func multiLineDescriptionKeepsOnlyItsFirstLine() throws {
    let items = try fixtureItems("project-listing.jsonl")

    #expect(
      row("claude-api", in: items)?.description
        == "Reference for the Claude API / Anthropic SDK — model ids, pricing, params, streaming, tool use, MCP, agents, caching, token counting, model migration."
    )
  }

  @Test func colonNameIsNotSplitAtItsColon() throws {
    let items = try fixtureItems("project-listing.jsonl")

    #expect(items.contains { $0.name == "anthropic-skills:pdf" })
    #expect(!items.contains { $0.name == "anthropic-skills" })
  }

  @Test func describedColonNameTakesTheTextAfterTheColonThatFollowsTheName() throws {
    let items = try fixtureItems("manager-launches.jsonl", line: 3)

    let item = try #require(row("anthropic-skills:computer-use", in: items))

    #expect(item.description?.hasPrefix("Read this skill before the first step") == true)
  }

  @Test func parentheticalPluginNameIsNotPartOfTheNameOrTheDescription() throws {
    let items = try fixtureItems("parenthetical-listing.jsonl")

    #expect(items.map(\.name) == ["commit", "tone-writing-style"])
    #expect(row("tone-writing-style", in: items)?.description?.hasPrefix("Write copy") == true)
  }

  @Test func everyItemComesFromTheListing() throws {
    let items = try fixtureItems("project-listing.jsonl")

    #expect(items.allSatisfy { $0.source == .listing })
  }

  @Test func descriptionKeepsTheColonsAfterTheFirst() {
    let items = SkillListing.items(attachment(["go"], "- go: Plan: then build."))

    #expect(items.map(\.description) == ["Plan: then build."])
  }

  @Test func colonNameWithADescriptionAndAParenthesis() {
    let items = SkillListing.items(
      attachment(["anthropic-skills:pdf"], "- anthropic-skills:pdf (anthropic-skills): Reads PDFs."))

    #expect(items.map(\.name) == ["anthropic-skills:pdf"])
    #expect(items.map(\.description) == ["Reads PDFs."])
  }

  @Test func continuationLineThatStartsWithADashAndNamesNoSkillIsDropped() {
    let items = SkillListing.items(
      attachment(["alpha", "beta"], "- alpha: First line.\n- see the docs for more\n- beta: Second."))

    #expect(items.map(\.name) == ["alpha", "beta"])
    #expect(items.map(\.description) == ["First line.", "Second."])
  }

  @Test func itemOfALongerNameIsNotTakenForTheShorterName() {
    let items = SkillListing.items(attachment(["go-fast", "go"], "- go-fast: Fast.\n- go: Slow."))

    #expect(row("go", in: items)?.description == "Slow.")
    #expect(row("go-fast", in: items)?.description == "Fast.")
  }

  @Test func itemOfALongerNameBeforeTheShorterOneDoesNotHideIt() {
    let items = SkillListing.items(attachment(["go"], "- go-fast: Not this one.\n- go: This one."))

    #expect(items.map(\.name) == ["go"])
    #expect(row("go", in: items)?.description == "This one.")
  }

  @Test func pluginItemWhoseNameStartsWithABareNameDoesNotHideTheBareItem() {
    let items = SkillListing.items(
      attachment(["code-review:code-review", "code-review"], "- code-review:code-review: A.\n- code-review: B."))

    #expect(row("code-review:code-review", in: items)?.description == "A.")
    #expect(row("code-review", in: items)?.description == "B.")
  }

  @Test func bareItemBeforeAPluginItemWhoseNameStartsWithItIsNotTakenForThePluginItem() {
    let items = SkillListing.items(
      attachment(["code-review", "code-review:code-review"], "- code-review: B.\n- code-review:code-review: A."))

    #expect(row("code-review:code-review", in: items)?.description == "A.")
    #expect(row("code-review", in: items)?.description == "B.")
  }

  @Test func bareColonPluginItemDoesNotHideTheBareItem() {
    let items = SkillListing.items(
      attachment(["code-review:code-review", "code-review"], "- code-review:code-review\n- code-review: B."))

    #expect(row("code-review:code-review", in: items)?.description == nil)
    #expect(row("code-review", in: items)?.description == "B.")
  }

  @Test func itemWithAColonAndNoDescriptionHasNoDescription() {
    let items = SkillListing.items(attachment(["foo", "bar"], "- foo:\n- bar: Bar."))

    #expect(items.map(\.description) == [nil, "Bar."])
  }

  @Test func nameWithNoItemLineIsListedWithoutADescription() {
    let items = SkillListing.items(attachment(["alpha", "missing"], "- alpha: First."))

    #expect(items.map(\.name) == ["alpha", "missing"])
    #expect(row("missing", in: items)?.description == nil)
  }
}

@Suite struct SkillListingFoldTests {
  /// The set that manager-launches.jsonl folds to: the second launch's
  /// initial listing and the delta after it.
  static let managerSet: Set<String> = ["commit", "go", "code-review", "claude-api", "explain-open"]

  @Test func managerLaunchesFoldToTheLastInitialListingAndTheDeltasAfterIt() {
    let state = freshRead(listingFixture("manager-launches.jsonl"))

    #expect(names(state.commands) == Self.managerSet)
  }

  @Test func foldNeverRepeatsAName() throws {
    let state = freshRead(listingFixture("manager-launches.jsonl"))

    let commands = try #require(state.commands)
    #expect(commands.count == Set(commands.map(\.name)).count)
  }

  @Test func goTakesItsDescriptionFromTheSecondLaunch() throws {
    let second = try fixtureItems("manager-launches.jsonl", line: 5)

    let state = freshRead(listingFixture("manager-launches.jsonl"))

    let expected = try #require(row("go", in: second)?.description)
    #expect(row("go", in: state.commands)?.description == expected)
  }

  @Test func readingUpToTheFirstUserLineGivesTheFirstLaunch() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try write(joined(try fixtureLines("manager-launches.jsonl").prefix(2)), to: path)
    let first = try fixtureItems("manager-launches.jsonl", line: 0)

    let state = freshRead(path)

    #expect(names(state.commands) == ["commit", "create-pr", "go", "sessions", "loop"])
    #expect(row("go", in: state.commands)?.description == row("go", in: first)?.description)
  }

  @Test func deltaUpsertsAChangedDescriptionAndAddsNewSkills() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try write(joined(try fixtureLines("manager-launches.jsonl").prefix(5)), to: path)
    let delta = try fixtureItems("manager-launches.jsonl", line: 2)

    let state = freshRead(path)

    #expect(
      names(state.commands) == [
        "commit", "create-pr", "go", "sessions", "loop", "code-review", "anthropic-skills:computer-use",
      ])
    #expect(row("go", in: state.commands)?.description == row("go", in: delta)?.description)
  }

  @Test func transcriptOfOnlyDeltasUsesTheDeltas() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let lines = try fixtureLines("manager-launches.jsonl")
    try write(joined([lines[2], lines[3]]), to: path)

    let state = freshRead(path)

    #expect(names(state.commands) == ["go", "code-review", "anthropic-skills:computer-use"])
  }

  @Test func transcriptWithoutAListingHasNoListing() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let lines = try fixtureLines("manager-launches.jsonl")
    try write(joined([lines[1], lines[4]]), to: path)

    let state = freshRead(path)

    #expect(state.commands == nil)
  }

  @Test func missingTranscriptHasNoListing() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }

    let state = freshRead("\(dir)/missing.jsonl")

    #expect(state.commands == nil)
  }

  /// Lines after the last initial listing that hold the bytes
  /// `"skill_listing"` but are not listings of the main conversation.
  static let ignoredLines: [String] = [
    listingLine(attachment(["from-a-subagent"], "- from-a-subagent: A sidechain's listing."), sidechain: true),
    listingLine(
      attachment(["from-a-subagent-delta"], "- from-a-subagent-delta: A sidechain's delta.", initial: false),
      sidechain: true),
    #"{"type":"user","isSidechain":false,"message":{"role":"user","content":"skill_listing"}}"#,
    #"{"type":"user","isSidechain":false,"message":{"role":"user","content":"skill_listing"},"attachment":{"type":"skill_listing","content":"- from-a-user-line: Not a listing.","skillCount":1,"isInitial":true,"names":["from-a-user-line"]}}"#,
    #"{"type":"attachment","isSidechain":false,"attachment":{"type":"hook_additional_context","content":["skill_listing"]}}"#,
    #"{"type":"attachment","isSidechain":false,"attachment":{"type":"skill_listing","content":"- broken: Cut off.","isInitial":true,"names":["broken"]"#,
  ]

  @Test(arguments: ignoredLines)
  func lineThatIsNotAMainListingChangesNothingInAFreshRead(_ line: String) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try write(joined(try fixtureLines("manager-launches.jsonl") + [line]), to: path)

    let state = freshRead(path)

    #expect(keyed(state.commands) == keyed(freshRead(listingFixture("manager-launches.jsonl")).commands))
  }

  @Test(arguments: ignoredLines)
  func lineThatIsNotAMainListingChangesNothingInAReadFromTheOffset(_ line: String) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try write(joined(try fixtureLines("manager-launches.jsonl")), to: path)
    var state = freshRead(path)
    try append(line + "\n", to: path)

    readOn(path, &state)

    #expect(keyed(state.commands) == keyed(freshRead(listingFixture("manager-launches.jsonl")).commands))
  }

  @Test func freshReadStopsAtTheLastInitialListing() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let filler =
      #"{"type":"user","isSidechain":false,"message":{"role":"user","content":""#
      + String(repeating: "x", count: 1000) + #""}}"#
    try write(
      joined(Array(repeating: filler, count: 2000) + (try fixtureLines("probe-listing.jsonl"))), to: path)
    let machine = CountingMachine()

    let state = freshRead(path, on: machine)

    #expect(names(state.commands).contains("probe-default"))
    #expect(UInt64(machine.bytesRead) < (try fileSize(path)) / 2)
  }
}

@Suite struct SkillListingOffsetTests {
  @Test func freshReadOfWholeLinesEndsAtTheEndOfTheFile() throws {
    let state = freshRead(listingFixture("manager-launches.jsonl"))

    #expect(state.offset == (try fileSize(listingFixture("manager-launches.jsonl"))))
  }

  @Test func readFromTheOffsetAfterANewLaunchEqualsAFreshRead() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let lines = try fixtureLines("manager-launches.jsonl")
    try write(joined(lines.prefix(5)), to: path)
    var state = freshRead(path)
    try append(joined(lines.dropFirst(5)), to: path)

    readOn(path, &state)

    let fresh = freshRead(path)
    #expect(names(state.commands) == SkillListingFoldTests.managerSet)
    #expect(keyed(state.commands) == keyed(fresh.commands))
    #expect(state.offset == fresh.offset)
  }

  @Test func halfWrittenLineIsLeftForTheNextRead() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let lines = try fixtureLines("manager-launches.jsonl")
    let last = lines[6]
    let half = last.utf8.count / 2
    try write(joined(lines.prefix(6)), to: path)
    var state = freshRead(path)
    let before = state
    try append(String(decoding: Array(last.utf8.prefix(half)), as: UTF8.self), to: path)

    readOn(path, &state)

    #expect(keyed(state.commands) == keyed(before.commands))
    #expect(state.offset == before.offset)
  }

  @Test func halfWrittenLineIsFoldedOnceItsNewLineArrives() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let lines = try fixtureLines("manager-launches.jsonl")
    let last = Array(lines[6].utf8)
    let half = last.count / 2
    try write(joined(lines.prefix(6)), to: path)
    var state = freshRead(path)
    try append(String(decoding: last.prefix(half), as: UTF8.self), to: path)
    readOn(path, &state)
    try append(String(decoding: last.dropFirst(half), as: UTF8.self) + "\n", to: path)

    readOn(path, &state)

    let fresh = freshRead(path)
    #expect(names(state.commands).contains("explain-open"))
    #expect(keyed(state.commands) == keyed(fresh.commands))
    #expect(state.offset == (try fileSize(path)))
  }

  @Test func halfWrittenLineAtTheEndOfAFreshReadIsFoldedOnceItsNewLineArrives() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let lines = try fixtureLines("manager-launches.jsonl")
    let last = Array(lines[6].utf8)
    let half = last.count / 2
    let whole = joined(lines.prefix(6))
    try write(whole + String(decoding: last.prefix(half), as: UTF8.self), to: path)
    var state = freshRead(path)
    #expect(state.offset == UInt64(whole.utf8.count))
    #expect(!names(state.commands).contains("explain-open"))
    try append(String(decoding: last.dropFirst(half), as: UTF8.self) + "\n", to: path)

    readOn(path, &state)

    #expect(keyed(state.commands) == keyed(freshRead(path).commands))
  }

  @Test func fileThatShrankIsReadFromTheStart() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try write(joined(try fixtureLines("manager-launches.jsonl")), to: path)
    var state = freshRead(path)
    try write(joined(try fixtureLines("probe-listing.jsonl")), to: path)
    #expect((try fileSize(path)) < state.offset)

    readOn(path, &state)

    let fresh = freshRead(path)
    #expect(names(state.commands) == ["commit", "probe-default", "probe-model-only", "probe-cmd-plain"])
    #expect(keyed(state.commands) == keyed(fresh.commands))
    #expect(state.offset == fresh.offset)
  }

  @Test func listingThatArrivesAfterAReadWithoutOneIsFound() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let lines = try fixtureLines("manager-launches.jsonl")
    try write(joined([lines[1]]), to: path)
    var state = freshRead(path)
    #expect(state.commands == nil)
    try append(joined(try fixtureLines("probe-listing.jsonl")), to: path)

    readOn(path, &state)

    #expect(keyed(state.commands) == keyed(freshRead(path).commands))
    #expect(names(state.commands).contains("probe-default"))
  }

  @Test func freshReadStopsAtTheSizeItReadEvenWhenTheFileHasGrown() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let lines = try fixtureLines("manager-launches.jsonl")
    let before = joined(lines.prefix(6))
    try write(before + joined([lines[6]]), to: path)
    let machine = StaleSizeMachine(size: UInt64(before.utf8.count))

    var state = freshRead(path, on: machine)

    #expect(!names(state.commands).contains("explain-open"))
    #expect(state.offset == UInt64(before.utf8.count))
    machine.staleSize = nil
    readOn(path, &state, on: machine)
    #expect(names(state.commands).contains("explain-open"))
    #expect(keyed(state.commands) == keyed(freshRead(path).commands))
    #expect(state.offset == (try fileSize(path)))
  }

  @Test func readOfAnUnchangedTranscriptReadsNoBytes() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try write(joined(try fixtureLines("manager-launches.jsonl")), to: path)
    let machine = CountingMachine()
    var state = freshRead(path, on: machine)
    let before = state
    machine.bytesRead = 0

    readOn(path, &state, on: machine)

    #expect(machine.bytesRead == 0)
    #expect(keyed(state.commands) == keyed(before.commands))
  }
}

@Suite struct SkillListingFailedReadTests {
  static let filler =
    #"{"type":"user","isSidechain":false,"message":{"role":"user","content":""#
    + String(repeating: "x", count: 1000) + #""}}"#

  private func delta(_ name: String) -> String {
    listingLine(attachment([name], "- \(name): Added", initial: false))
  }

  /// A transcript whose initial listing is more than one 64 KB chunk before
  /// the end, so that a fresh read needs more than one read of the machine.
  func farListing(in dir: String, tail: String = "") throws -> (path: String, size: UInt64) {
    let path = "\(dir)/t.jsonl"
    try write(
      joined((try fixtureLines("probe-listing.jsonl")) + Array(repeating: Self.filler, count: 200)) + tail, to: path)
    return (path, try fileSize(path))
  }

  @Test func freshReadWhoseWalkFailsBeforeTheListingIsReadAgainFromTheStart() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, size) = try farListing(in: dir)
    let machine = FailingMachine(failsRead: { offset, _ in offset < size - 70_000 })
    var state = SkillListing.State()

    let succeeded = SkillListing.read(path, into: &state, on: machine)

    #expect(!succeeded)
    #expect(state == SkillListing.State())
    machine.heal()
    #expect(SkillListing.read(path, from: state.offset, into: &state, on: machine))
    #expect(names(state.commands) == ["commit", "probe-default", "probe-model-only", "probe-cmd-plain"])
    #expect(keyed(state.commands) == keyed(freshRead(path).commands))
  }

  @Test func freshReadWhoseFirstChunkFailsBehindAHalfWrittenLineIsReadAgainFromTheStart() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, size) = try farListing(in: dir, tail: #"{"type":"user","#)
    let machine = FailingMachine(failsRead: { offset, count in
      count != 1 && offset + UInt64(count ?? 0) == size
    })
    var state = SkillListing.State()

    let succeeded = SkillListing.read(path, into: &state, on: machine)

    #expect(!succeeded)
    #expect(state == SkillListing.State())
    machine.heal()
    #expect(SkillListing.read(path, from: state.offset, into: &state, on: machine))
    #expect(keyed(state.commands) == keyed(freshRead(path).commands))
    #expect(state.offset == freshRead(path).offset)
  }

  /// The file ends in a whole line, or in a line that claude finishes between the two reads.
  @Test(arguments: ["", #"{"type":"user","#])
  func aSavedWalkGoesOnWhereTheFailedReadEnded(tail: String) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, size) = try farListing(in: dir, tail: tail)
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    #expect(
      !SkillListing.read(
        path, into: &state, on: FailingMachine(failsRead: { offset, _ in offset < size - 70_000 }), saved: saved))
    #expect(
      !SkillListing.read(
        path, into: &state, on: FailingMachine(failsRead: { offset, _ in offset < size - 140_000 }), saved: saved))
    #expect(state == SkillListing.State())
    let added = #"{"type":"user"}"# + "\n" + joined([delta("late")])
    try append((tail.isEmpty ? "" : "}\n") + added, to: path)

    // This machine refuses each read of the part that the first two attempts got.
    let rest = FailingMachine(failsRead: { offset, count in
      offset < size - 1_200 && offset + UInt64(count ?? 0) > size - 120_000
    })
    #expect(SkillListing.read(path, into: &state, on: rest, saved: saved))

    #expect(names(state.commands).isSuperset(of: ["commit", "probe-default", "late"]))
    #expect(state == freshRead(path))
  }

  @Test func aFinishedWalkIsNotReadAgain() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, size) = try farListing(in: dir)
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))
    try append(joined([delta("late")]), to: path)

    #expect(
      SkillListing.read(
        path, into: &state, on: FailingMachine(failsRead: { offset, _ in offset < size }), saved: saved))

    #expect(state == freshRead(path))
  }

  @Test(arguments: ["a shorter file", "another path"])
  func aSavedWalkOfAnotherFileIsNotUsed(change: String) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, _) = try farListing(in: dir)
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))
    let next = change == "another path" ? "\(dir)/next.jsonl" : path
    try write(joined([listingLine(attachment(["other"], "- other: Other"))]), to: next)

    #expect(SkillListing.read(next, into: &state, on: LocalMachine(), saved: saved))

    #expect(names(state.commands) == ["other"])
  }

  /// The machine refuses each read of more than 1 MB and each read of the part that the first read got.
  @Test(arguments: [true, false])
  func aLongStretchOfNewLinesIsReadInPiecesFromTheEarlierEnd(fromTheOffset: Bool) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, size) = try farListing(in: dir)
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))
    let filler = Array(repeating: Self.filler, count: 5_000)
    try append(joined(filler + [delta("late")]), to: path)
    let slow = FailingMachine(failsRead: { offset, count in offset < size || count ?? .max > 1 << 20 })

    #expect(
      SkillListing.read(
        path, from: fromTheOffset ? state.offset : nil, into: &state, on: slow,
        saved: fromTheOffset ? SkillListing.SavedWalk() : saved))

    #expect(state == freshRead(path))
    #expect(names(state.commands).isSuperset(of: ["commit", "probe-default", "late"]))
  }

  @Test func aFailedReadOfNewLinesGoesOnWhereItEnded() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, size) = try farListing(in: dir)
    var state = freshRead(path)
    let before = state
    let filler = Array(repeating: Self.filler, count: 3_000)
    try append(joined([delta("early")] + filler + [delta("late")]), to: path)
    let saved = SkillListing.SavedWalk()
    #expect(
      !SkillListing.read(
        path, from: state.offset, into: &state,
        on: FailingMachine(failsRead: { offset, _ in offset >= size + 1_000_000 }), saved: saved))
    #expect(state == before)

    #expect(
      SkillListing.read(
        path, from: state.offset, into: &state,
        on: FailingMachine(failsRead: { offset, _ in offset < size + 900_000 }), saved: saved))

    #expect(state == freshRead(path))
    #expect(names(state.commands).isSuperset(of: ["commit", "early", "late"]))
  }

  /// The first attempt gets only the file's last byte, and the line is whole when the second attempt starts.
  @Test func aHalfWrittenListingIsReadWholeAfterAFailedFirstChunk() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let line = delta("late")
    let half = line.count / 2
    let (path, size) = try farListing(in: dir, tail: String(line.prefix(half)))
    let machine = FailingMachine(failsRead: { offset, count in
      count != 1 && offset + UInt64(count ?? 0) == size
    })
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    #expect(!SkillListing.read(path, into: &state, on: machine, saved: saved))
    machine.heal()
    try append(String(line.dropFirst(half)) + "\n", to: path)

    #expect(SkillListing.read(path, into: &state, on: machine, saved: saved))

    #expect(state == freshRead(path))
    #expect(names(state.commands).contains("late"))
  }

  enum LongLine: String, CaseIterable, Sendable {
    case whole, unfinished, finishedAfterTheFirstAttempt
  }

  /// The line is a listing that needs several attempts. Its words differ, so pieces in a wrong order change its
  /// description.
  @Test(arguments: [true, false], LongLine.allCases)
  func noAttemptReadsTheBytesOfAVeryLongLineAgain(fromTheOffset: Bool, line: LongLine) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try write(joined(try fixtureLines("probe-listing.jsonl")), to: path)
    var state = fromTheOffset ? freshRead(path) : SkillListing.State()
    let before = state
    let description = (0..<90_000).map { "w\($0)" }.joined(separator: " ")
    let long = joined([listingLine(attachment(["long"], "- long: \(description)", initial: false))])
    let end = String(long.suffix(1000))
    try append(line == .whole ? long : String(long.dropLast(1000)), to: path)
    let machine = OnceMachine(chunks: 2)
    let saved = SkillListing.SavedWalk()
    var failures = 0

    while !SkillListing.read(
      path, from: fromTheOffset ? state.offset : nil, into: &state, on: machine, saved: saved)
    {
      #expect(state == before)
      failures += 1
      try #require(failures < 20, "no attempt succeeded, and a read asked for bytes again: \(machine.askedAgain)")
      if line == .finishedAfterTheFirstAttempt, failures == 1 { try append(end, to: path) }
      machine.startAttempt()
    }

    #expect(failures > 1)
    #expect(!machine.askedAgain)
    // A direct comparison would print the long description when it fails.
    let isFresh = state == freshRead(path)
    #expect(isFresh)
    let isListed = row("long", in: state.commands)?.description == description
    #expect(isListed == (line != .unfinished))
    #expect(names(state.commands).isSuperset(of: ["commit", "probe-default"]))
  }

  /// The first chunk of the walk is short, or the second one.
  @Test(arguments: [0, 70_000] as [UInt64])
  func aChunkShorterThanAskedForFailsTheWalk(fromEnd: UInt64) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, size) = try farListing(in: dir)
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()

    #expect(!SkillListing.read(path, into: &state, on: ShortChunkMachine(end: size - fromEnd), saved: saved))

    #expect(state == SkillListing.State())
    #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))
    #expect(state == freshRead(path))
  }

  /// The last line is whole or half-written, and the file grows between the two attempts or stays as it was.
  @Test(arguments: ["", #"{"type":"user","#], [false, true])
  func theNextAttemptDoesNotReadTheLastByteAgain(tail: String, grows: Bool) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, _) = try farListing(in: dir, tail: tail)
    let machine = LastByteMachine()
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    #expect(!SkillListing.read(path, into: &state, on: machine, saved: saved))
    #expect(machine.lastByteReads == 1)
    if grows { try append((tail.isEmpty ? "" : "}\n") + joined([delta("late"), Self.filler]), to: path) }
    machine.heal()

    #expect(SkillListing.read(path, into: &state, on: machine, saved: saved))

    #expect(machine.lastByteReads == 1)
    #expect(state == freshRead(path))
    #expect(names(state.commands).contains("late") == grows)
  }

  /// The chunk of a walk back that finds the file shorter than the walk began with.
  enum ShortChunk: String, CaseIterable, Sendable {
    case firstOfANewWalk, secondOfANewWalk, firstOfASavedWalk
  }

  /// Another file replaces the transcript, or it loses all but its first lines, after the read got its size.
  @Test(arguments: ShortChunk.allCases, ["replaced", "cut"])
  func aWalkBackThatFindsTheFileShorterReadsItFromItsEnd(chunk: ShortChunk, change: String) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, size) = try farListing(in: dir)
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    if chunk == .firstOfASavedWalk {
      #expect(
        !SkillListing.read(
          path, into: &state, on: FailingMachine(failsRead: { offset, _ in offset < size - 70_000 }), saved: saved))
    }
    let shorter =
      change == "cut"
      ? joined(try fixtureLines("probe-listing.jsonl") + [delta("kept")])
      : joined([listingLine(attachment(["other"], "- other: Other"))])
    // A new walk reads the last byte before its first chunk.
    let read = [ShortChunk.firstOfANewWalk: 2, .secondOfANewWalk: 3, .firstOfASavedWalk: 1][chunk]!
    let machine = ChangingMachine(beforeRead: read) { try? write(shorter, to: path) }

    let succeeded = SkillListing.read(path, into: &state, on: machine, saved: saved)

    #expect(succeeded)
    #expect(state == freshRead(path))
    #expect(names(state.commands).contains(change == "cut" ? "kept" : "other"))
    #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))
    #expect(state == freshRead(path))
  }

  /// The file ends in an empty line, and loses that line's new line after the read of the last byte.
  @Test func aFileThatLosesItsLastByteBeforeTheFirstChunkStillGivesItsListing() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let text = joined([listingLine(attachment(["listed"], "- listed: Listed"))])
    try write(text + "\n", to: path)
    var state = SkillListing.State()

    let succeeded = SkillListing.read(
      path, into: &state, on: ChangingMachine(beforeRead: 2) { try? write(text, to: path) })

    #expect(succeeded)
    #expect(state == freshRead(path))
    #expect(names(state.commands) == ["listed"])
  }

  /// The file ends in a new line and loses it before the read of the last byte. A file that ends in a line without a
  /// new line gives no listing yet.
  @Test(arguments: LastByteBack.allCases)
  fileprivate func aLastByteReadThatGetsNoByteFindsTheFileShorter(back: LastByteBack) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let cut = listingLine(attachment(["listed"], "- listed: Listed"))
    try write(cut + "\n", to: path)
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()

    let succeeded = SkillListing.read(
      path, into: &state, on: LostByteMachine(path, whole: cut + "\n", cut: cut, back: back), saved: saved)

    // The file has its old size again at the next size read, so the read can't tell what it holds.
    #expect(succeeded == (back != .afterTheLastByteRead))
    #expect(state == SkillListing.State())
    #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))
    #expect(state == freshRead(path))
    #expect(names(state.commands) == (back == .never ? [] : ["listed"]))
  }

  /// The file is longer again when its size is read after the short chunk, and a listing crosses its earlier end.
  @Test func aWalkWhoseChunkCameShortIsNotUsedAgain() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try write(joined([Self.filler]), to: path)
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    #expect(
      !SkillListing.read(path, into: &state, on: ShortChunkMachine(end: try fileSize(path)), saved: saved))
    let long = String(repeating: "x", count: 2000)
    try write(joined([#"{"type":"user"}"#, listingLine(attachment(["later"], "- later: \(long)"))]), to: path)

    #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))

    #expect(names(state.commands) == ["later"])
  }

  /// How far the first attempt got on the first path.
  enum EarlierWalk: String, CaseIterable, Sendable {
    case lastByteOnly, finished
  }

  /// Each row is the two paths, then the second file's size beside the first one's. Swift compares the first two paths
  /// as equal, and a Linux host holds them as two files.
  static let otherPaths = [["/p\u{E9}/t.jsonl", "/pe\u{301}/t.jsonl"], ["/p1/t.jsonl", "/p2/t.jsonl"]].flatMap {
    paths in ["shorter", "same", "longer"].map { paths + [$0] }
  }

  @Test(arguments: EarlierWalk.allCases, otherPaths)
  func aSavedWalkIsNotUsedForAPathWithOtherBytes(earlier: EarlierWalk, paths: [String]) {
    let blank = "\n\n"
    let files = [
      (
        path: paths[0],
        text: joined([listingLine(attachment(["listed"], "- listed: Listed"))])
          + (paths[2] == "shorter" ? blank : "")
      ),
      (
        path: paths[1],
        text: joined([listingLine(attachment(["second"], "- second: Listed"))])
          + (paths[2] == "longer" ? blank : "")
      ),
    ]
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    let first = SkillListing.read(
      paths[0], into: &state, on: BytePathMachine(files, answersChunks: earlier == .finished), saved: saved)
    #expect(first == (earlier == .finished))

    #expect(SkillListing.read(paths[1], into: &state, on: BytePathMachine(files), saved: saved))

    #expect(names(state.commands) == ["second"])
  }

  @Test func freshReadWhoseLastByteFailsReportsTheFailure() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, _) = try farListing(in: dir)
    var state = SkillListing.State()

    let succeeded = SkillListing.read(path, into: &state, on: FailingMachine(failsRead: { _, count in count == 1 }))

    #expect(!succeeded)
    #expect(state == SkillListing.State())
  }

  @Test func readWhoseSizeFailsReportsTheFailure() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, _) = try farListing(in: dir)
    var state = SkillListing.State()

    let succeeded = SkillListing.read(path, into: &state, on: FailingMachine(failsSize: true))

    #expect(!succeeded)
    #expect(state == SkillListing.State())
  }

  @Test func readFromTheOffsetWhoseSizeFailsKeepsTheStateAndTheOffset() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, _) = try farListing(in: dir)
    var state = freshRead(path)
    let before = state
    #expect(state.commands != nil)

    let succeeded = SkillListing.read(path, from: state.offset, into: &state, on: FailingMachine(failsSize: true))

    #expect(!succeeded)
    #expect(state == before)
  }

  @Test func readWithoutAnOffsetWhoseSizeFailsLeavesNoListing() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, _) = try farListing(in: dir)
    var state = freshRead(path)

    let succeeded = SkillListing.read(path, into: &state, on: FailingMachine(failsSize: true))

    #expect(!succeeded)
    #expect(state == SkillListing.State())
  }

  @Test func readFromAnOffsetPastTheEndWhoseWalkFailsLeavesNoListing() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, size) = try farListing(in: dir)
    var state = freshRead(path)
    state.offset = size + 1

    let succeeded = SkillListing.read(
      path, from: state.offset, into: &state, on: FailingMachine(failsRead: { offset, _ in offset < size - 70_000 }))

    #expect(!succeeded)
    #expect(state == SkillListing.State())
  }

  @Test func readFromTheOffsetThatFailsKeepsTheStateAndTheOffset() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    let lines = try fixtureLines("manager-launches.jsonl")
    try write(joined(lines.prefix(6)), to: path)
    var state = freshRead(path)
    let before = state
    try append(joined([lines[6]]), to: path)
    let machine = FailingMachine(failsRead: { offset, _ in offset >= before.offset })

    let succeeded = SkillListing.read(path, from: state.offset, into: &state, on: machine)

    #expect(!succeeded)
    #expect(state == before)
    machine.heal()
    #expect(SkillListing.read(path, from: state.offset, into: &state, on: machine))
    #expect(names(state.commands).contains("explain-open"))
    #expect(keyed(state.commands) == keyed(freshRead(path).commands))
  }

  @Test func readsThatNeedNoBytesOrFindNoWholeLineSucceed() throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let path = "\(dir)/t.jsonl"
    try write("", to: path)
    var state = SkillListing.State()
    #expect(SkillListing.read(path, into: &state, on: LocalMachine()))
    try write(joined(try fixtureLines("probe-listing.jsonl")), to: path)
    #expect(SkillListing.read(path, into: &state, on: LocalMachine()))
    #expect(SkillListing.read(path, from: state.offset, into: &state, on: LocalMachine()))
    try append(#"{"type":"user","#, to: path)
    #expect(SkillListing.read(path, from: state.offset, into: &state, on: LocalMachine()))
    #expect(names(state.commands).contains("probe-default"))
  }

  /// The failed walk saw a delta `old` and a half-written line after it. The file at the next read has a delta `new`
  /// of the same length in its place, so it ends where the walk's last whole line ended, or later.
  @Test(arguments: [
    "it ends after the delta", "it was empty at a read in between and is longer now",
    "it was longer at a failed read in between",
  ])
  func aSavedWalkOfAFileThatBecameShorterIsNotUsed(change: String) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let unfinished = #"{"type":"user","text":""# + String(repeating: "x", count: 4096)
    let (path, size) = try farListing(in: dir, tail: joined([delta("old")]) + unfinished)
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    #expect(
      !SkillListing.read(
        path, into: &state, on: FailingMachine(failsRead: { offset, _ in offset < size - 70_000 }), saved: saved))
    let replaced = joined(
      (try fixtureLines("probe-listing.jsonl")) + Array(repeating: Self.filler, count: 200) + [delta("new")])
    let more = joined(Array(repeating: Self.filler, count: 10))
    switch change {
    case "it ends after the delta":
      try write(replaced, to: path)
    case "it was empty at a read in between and is longer now":
      try write("", to: path)
      #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))
      try write(replaced + more, to: path)
    default:
      try append("\"}\n" + more + more, to: path)
      let longer = try fileSize(path)
      #expect(
        !SkillListing.read(
          path, into: &state, on: FailingMachine(failsRead: { offset, _ in offset < longer - 70_000 }), saved: saved))
      try write(replaced + more, to: path)
    }

    #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))

    #expect(state == freshRead(path))
    #expect(names(state.commands).contains("new"))
    #expect(!names(state.commands).contains("old"))
  }

  /// The file becomes shorter after the first of several reads of its new lines: another file replaces it, or it
  /// loses its last lines.
  @Test(arguments: [true, false], ["replaced", "cut"])
  func aReadOfNewLinesThatFindsTheFileShorterReadsItFromItsEnd(fromTheOffset: Bool, change: String) throws {
    let dir = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let (path, _) = try farListing(in: dir)
    let saved = SkillListing.SavedWalk()
    var state = SkillListing.State()
    #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))
    let kept = joined([delta("early")] + Array(repeating: Self.filler, count: 100))
    let shorter =
      change == "cut"
      ? try String(contentsOfFile: path, encoding: .utf8) + kept
      : joined([listingLine(attachment(["other"], "- other: Other"))])
    try append(kept + joined(Array(repeating: Self.filler, count: 100) + [delta("late")]), to: path)
    let machine = ChangingMachine(beforeRead: 2) { try? write(shorter, to: path) }

    let succeeded = SkillListing.read(
      path, from: fromTheOffset ? state.offset : nil, into: &state, on: machine, saved: fromTheOffset ? nil : saved)

    #expect(succeeded)
    #expect(state == freshRead(path))
    #expect(names(state.commands).contains(change == "cut" ? "early" : "other"))
    #expect(!names(state.commands).contains("late"))
    #expect(SkillListing.read(path, into: &state, on: LocalMachine(), saved: saved))
    #expect(state == freshRead(path))
  }
}

@Suite struct SkillFolderScanTests {
  /// What the scan finds in a cwd whose `.claude` holds only the file at `relative`.
  func scanned(_ relative: String, _ text: String) throws -> [ScannedSkill] {
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try write(text, to: "\(folders.cwd)/.claude/\(relative)")
    return folders.scan()
  }

  @Test func blockScalarDescriptionIsItsFirstLine() throws {
    let found = try scanned(
      "skills/block/SKILL.md", "---\nname: block\ndescription: |\n  First line.\n  Second line.\n---\nSay hi.\n")

    #expect(found.map(\.description) == ["First line."])
  }

  @Test func quotedDescriptionLosesItsQuotes() throws {
    let found = try scanned(
      "skills/quoted/SKILL.md", "---\nname: quoted\ndescription: \"Deploys: the app, then waits.\"\n---\nSay hi.\n")

    #expect(found.map(\.description) == ["Deploys: the app, then waits."])
  }

  @Test func crlfLineEndsReadAsNewLines() throws {
    let found = try scanned(
      "skills/crlf/SKILL.md",
      "---\r\nname: crlf\r\ndescription: Uses CRLF line ends.\r\ndisable-model-invocation: true\r\n---\r\nSay hi.\r\n")

    let skill = try #require(found.first)
    #expect(skill.name == "crlf")
    #expect(skill.description == "Uses CRLF line ends.")
    #expect(skill.modelInvocable == false)
  }

  @Test func commandWithoutFrontmatterTakesItsFirstNonEmptyLine() throws {
    let found = try scanned("commands/plain.md", "\n\nRuns the plain command.\nSecond line.\n")

    #expect(found.map(\.description) == ["Runs the plain command."])
  }

  @Test func commandBodyBetweenTwoRulesIsNotFrontmatter() throws {
    let found = try scanned(
      "commands/ruled.md", "Runs the ruled command.\n---\nname: other\ndisable-model-invocation: true\n---\nMore.\n")

    let command = try #require(found.first)
    #expect(command.name == "ruled")
    #expect(command.description == "Runs the ruled command.")
    #expect(command.modelInvocable)
  }

  @Test func openingRuleWithoutAClosingOneIsNotFrontmatter() throws {
    let found = try scanned("skills/open/SKILL.md", "---\nname: other\ndisable-model-invocation: true\nSay hi.\n")

    let skill = try #require(found.first)
    #expect(skill.name == "open")
    #expect(skill.modelInvocable)
  }

  @Test func frontmatterWithoutADescriptionTakesTheFirstBodyLine() throws {
    let found = try scanned("skills/nodesc/SKILL.md", "---\nname: nodesc\n---\n\nUses the body.\nMore.\n")

    #expect(found.map(\.description) == ["Uses the body."])
  }

  @Test func nameInTheFrontmatterReplacesTheFolderName() throws {
    let found = try scanned("skills/folder-name/SKILL.md", skillFile("real-name", "Named in its frontmatter."))

    #expect(found.map(\.name) == ["real-name"])
  }

  @Test func skillWithoutANameIsNamedAfterItsFolder() throws {
    let found = try scanned("skills/folder-name/SKILL.md", "---\ndescription: No name.\n---\nSay hi.\n")

    #expect(found.map(\.name) == ["folder-name"])
  }

  @Test func byteOrderMarkBeforeTheFrontmatterIsIgnored() throws {
    let found = try scanned(
      "skills/bom/SKILL.md", "\u{FEFF}---\nname: bom\ndescription: Has a BOM.\nuser-invocable: false\n---\nSay hi.\n")

    #expect(found.map(\.description) == ["Has a BOM."])
    #expect(found.map(\.userInvocable) == [false])
  }

  @Test func commandIsNamedAfterItsFile() throws {
    let found = try scanned("commands/ship-it.md", "---\ndescription: Ships it.\n---\nSay hi.\n")

    #expect(found.map(\.name) == ["ship-it"])
  }

  @Test func commandIgnoresTheNameInItsFrontmatter() throws {
    let found = try scanned("commands/ship-it.md", "---\nname: launch\ndescription: Ships it.\n---\nSay hi.\n")

    #expect(found.map(\.name) == ["ship-it"])
  }

  @Test(arguments: ["false", "False", "FALSE"])
  func userInvocableFalseInAnyCaseHidesItFromTheUser(_ value: String) throws {
    let found = try scanned("skills/hidden/SKILL.md", skillFile("hidden", "Hidden.", "user-invocable: \(value)"))

    #expect(found.map(\.userInvocable) == [false])
  }

  @Test(arguments: ["true", "True", "TRUE"])
  func disableModelInvocationTrueInAnyCaseHidesItFromTheModel(_ value: String) throws {
    let found = try scanned(
      "skills/user-only/SKILL.md", skillFile("user-only", "User only.", "disable-model-invocation: \(value)"))

    #expect(found.map(\.modelInvocable) == [false])
  }

  @Test func skillWithoutFlagsIsInvocableByTheUserAndTheModel() throws {
    let found = try scanned("skills/plain/SKILL.md", skillFile("plain", "Plain."))

    let skill = try #require(found.first)
    #expect(skill.userInvocable)
    #expect(skill.modelInvocable)
  }

  @Test func scansTheSkillsAndCommandsOfTheAccountAndTheCwd() throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try write(skillFile("account-skill", "A."), to: "\(folders.account)/skills/account-skill/SKILL.md")
    try write("Account command.\n", to: "\(folders.account)/commands/account-command.md")
    try write(skillFile("repo-skill", "R."), to: "\(folders.cwd)/.claude/skills/repo-skill/SKILL.md")
    try write("Repo command.\n", to: "\(folders.cwd)/.claude/commands/repo-command.md")

    let found = folders.scan()

    #expect(Set(found.map(\.name)) == ["account-skill", "account-command", "repo-skill", "repo-command"])
  }

  @Test func leavesOutTheFoldersThatAreNotScanned() throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try write("Nested command.\n", to: "\(folders.cwd)/.claude/commands/sub/nested.md")
    try write("Account nested command.\n", to: "\(folders.account)/commands/sub/nested-account.md")
    try write("Not markdown.\n", to: "\(folders.cwd)/.claude/commands/notes.txt")
    try write("No SKILL.md here.\n", to: "\(folders.cwd)/.claude/skills/no-skill-file/README.md")
    try write(skillFile("below", "Below the cwd."), to: "\(folders.cwd)/sub/.claude/skills/below/SKILL.md")
    try write(skillFile("above", "Above the cwd."), to: "\(folders.root)/.claude/skills/above/SKILL.md")

    let found = folders.scan()

    #expect(found.isEmpty, "\(found.map(\.name))")
  }

  @Test(.timeLimit(.minutes(1))) func aCommandLinkedToAnEndlessDeviceReadsOnlyItsStart() throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try FileManager.default.createDirectory(
      atPath: "\(folders.cwd)/.claude/commands", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      atPath: "\(folders.cwd)/.claude/commands/zero.md", withDestinationPath: "/dev/zero")

    #expect(folders.scan().map(\.name) == ["zero"])
  }

  @Test func missingFoldersGiveNothing() throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }

    #expect(
      SkillFolders.scan(account: "\(folders.root)/no-account", cwd: "\(folders.root)/no-repo", on: LocalMachine())
        .isEmpty)
  }
}

@Suite struct SlashCommandMergeTests {
  static let probeTypeable: Set<String> = [
    "commit", "probe-default", "probe-cmd-plain", "probe-user-only", "probe-cmd-user-only",
  ]

  @Test func overlayOfTheProbeListsWhatTheUserCanType() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }

    let rows = folders.rows(listing: try fixtureItems("probe-listing.jsonl"))

    #expect(names(own(rows)) == Self.probeTypeable)
  }

  @Test func overlayKeepsTheListingsSourceAndMarksScannedRows() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }

    let rows = folders.rows(listing: try fixtureItems("probe-listing.jsonl"))

    #expect(row("commit", in: rows)?.source == .listing)
    #expect(row("probe-default", in: rows)?.source == .listing)
    #expect(row("probe-user-only", in: rows)?.source == .scan)
    #expect(row("probe-cmd-user-only", in: rows)?.source == .scan)
  }

  @Test func fallbackScanOfTheProbeListsTheSameRowsWithoutCommit() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }

    let rows = folders.rows(listing: nil)

    #expect(names(own(rows)) == Self.probeTypeable.subtracting(["commit"]))
    #expect(own(rows).allSatisfy { $0.source == .scan })
  }

  @Test func overlayAndFallbackGiveTheSameDescriptionForEverySharedRow() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }

    let overlay = own(folders.rows(listing: try fixtureItems("probe-listing.jsonl")))
    let fallback = own(folders.rows(listing: nil))

    let shared = names(overlay).intersection(names(fallback))
    #expect(shared == Self.probeTypeable.subtracting(["commit"]))
    for name in shared {
      #expect(row(name, in: overlay)?.description != nil, "\(name)")
      #expect(row(name, in: overlay)?.description == row(name, in: fallback)?.description, "\(name)")
    }
  }

  struct ParityCase: Sendable, CustomTestStringConvertible {
    let label: String
    let name: String
    /// The file's path under `.claude`.
    let file: String
    let text: String
    /// The text after `- <name>: ` that the listing shows for the file.
    let listed: String
    var testDescription: String { label }
  }

  static let parityCases: [ParityCase] = [
    ParityCase(
      label: "quoted with a colon", name: "quoted", file: "skills/quoted/SKILL.md",
      text: "---\nname: quoted\ndescription: \"Deploys: the app, then waits.\"\n---\nSay hi.\n",
      listed: "Deploys: the app, then waits."),
    ParityCase(
      label: "block scalar", name: "block", file: "skills/block/SKILL.md",
      text: "---\nname: block\ndescription: |\n  Reads the first line.\n  Not this one.\n---\nSay hi.\n",
      listed: "Reads the first line.\nNot this one."),
    ParityCase(
      label: "CRLF", name: "crlf", file: "skills/crlf/SKILL.md",
      text: "---\r\nname: crlf\r\ndescription: Uses CRLF line ends.\r\n---\r\nSay hi.\r\n",
      listed: "Uses CRLF line ends."),
    ParityCase(
      label: "escaped characters", name: "escaped", file: "skills/escaped/SKILL.md",
      text: "---\nname: escaped\ndescription: Says \"hi\" to C:\\temp and back\\slash.\n---\nSay hi.\n",
      listed: "Says \"hi\" to C:\\temp and back\\slash."),
    ParityCase(
      label: "number", name: "number", file: "skills/number/SKILL.md",
      text: "---\nname: number\ndescription: 42\n---\nSay hi.\n", listed: "42"),
    ParityCase(
      label: "command without frontmatter", name: "plain", file: "commands/plain.md",
      text: "Runs the plain command.\n", listed: "Runs the plain command."),
  ]

  @Test(arguments: parityCases)
  func overlayAndFallbackAgreeOnTheDescription(_ c: ParityCase) throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try write(c.text, to: "\(folders.cwd)/.claude/\(c.file)")
    let listing = SkillListing.items(attachment([c.name], "- \(c.name): \(c.listed)"))

    let overlay = folders.rows(listing: listing)
    let fallback = folders.rows(listing: nil)

    let described = try #require(row(c.name, in: overlay)?.description)
    #expect(row(c.name, in: fallback)?.description == described)
  }

  @Test func overlayLeavesOutAScannedSkillThatTheListingLacks() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }
    let listing = SkillListing.items(attachment(["commit"], "- commit: Commit."))

    let rows = folders.rows(listing: listing)

    #expect(row("probe-default", in: rows) == nil)
    #expect(row("probe-user-only", in: rows) != nil)
  }

  @Test func skillOverrideOffRemovesAScannedSkill() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }
    try write(#"{"skillOverrides":{"probe-user-only":"off"}}"#, to: "\(folders.account)/settings.json")

    let overlay = folders.rows(listing: try fixtureItems("probe-listing.jsonl"))
    let fallback = folders.rows(listing: nil)

    #expect(row("probe-user-only", in: overlay) == nil)
    #expect(row("probe-user-only", in: fallback) == nil)
  }

  @Test func skillOverrideOffRemovesAListedSkill() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }
    try write(#"{"skillOverrides":{"commit":"off"}}"#, to: "\(folders.account)/settings.json")

    let rows = folders.rows(listing: try fixtureItems("probe-listing.jsonl"))

    #expect(row("commit", in: rows) == nil)
    #expect(row("probe-default", in: rows) != nil)
  }

  @Test func skillOverrideUserInvocableOnlyAddsAScannedSkillThatTheListingLacks() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }
    try write(#"{"skillOverrides":{"probe-default":"user-invocable-only"}}"#, to: "\(folders.account)/settings.json")
    let listing = SkillListing.items(attachment(["commit"], "- commit: Commit."))

    let rows = folders.rows(listing: listing)

    #expect(row("probe-default", in: rows)?.source == .scan)
    #expect(row("probe-default", in: rows)?.description == "Probe skill with default invocation.")
  }

  @Test func skillOverrideOffRemovesABuiltIn() throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try write(#"{"skillOverrides":{"doctor":"off"}}"#, to: "\(folders.account)/settings.json")

    #expect(row("doctor", in: folders.rows(listing: nil)) == nil)
  }

  @Test func accountCommandDoesNotHideACwdSkillOfItsName() throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try write("Account command.\n", to: "\(folders.account)/commands/dup.md")
    try write(skillFile("dup", "Repo skill."), to: "\(folders.cwd)/.claude/skills/dup/SKILL.md")

    #expect(row("dup", in: folders.rows(listing: nil))?.description == "Repo skill.")
  }

  @Test func unreadableSettingsRemoveNothing() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }
    let listing = try fixtureItems("probe-listing.jsonl")
    let without = folders.rows(listing: listing)
    try write("{not json", to: "\(folders.account)/settings.json")

    let rows = folders.rows(listing: listing)

    #expect(keyed(rows) == keyed(without))
  }

  @Test func bareListingItemTakesTheScannedDescription() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }
    let listing = SkillListing.items(attachment(["probe-default"], "- probe-default"))

    let rows = folders.rows(listing: listing)

    #expect(row("probe-default", in: rows)?.description == "Probe skill with default invocation.")
  }

  @Test func bareListingItemWithoutAFileStaysListedWithoutADescription() throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }

    let rows = folders.rows(listing: try fixtureItems("project-listing.jsonl"))

    let item = try #require(row("anthropic-skills:computer-use", in: rows))
    #expect(item.description == nil)
  }

  @Test func accountFileHidesASkillThatTheCwdFileShows() throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try write(
      skillFile("dup", "Account copy.", "user-invocable: false"), to: "\(folders.account)/skills/dup/SKILL.md")
    try write(
      skillFile("dup", "Repo copy.", "disable-model-invocation: true"), to: "\(folders.cwd)/.claude/skills/dup/SKILL.md"
    )
    let listing = SkillListing.items(attachment(["dup"], "- dup: Account copy."))

    #expect(row("dup", in: folders.rows(listing: listing)) == nil, "overlay")
    #expect(row("dup", in: folders.rows(listing: nil)) == nil, "fallback")
  }

  @Test func accountFileShowsASkillThatTheCwdFileHides() throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try write(skillFile("dup", "Account copy."), to: "\(folders.account)/skills/dup/SKILL.md")
    try write(
      skillFile("dup", "Repo copy.", "user-invocable: false"), to: "\(folders.cwd)/.claude/skills/dup/SKILL.md")
    let listing = SkillListing.items(attachment(["dup"], "- dup: Account copy."))

    #expect(row("dup", in: folders.rows(listing: listing)) != nil, "overlay")
    #expect(row("dup", in: folders.rows(listing: nil))?.description == "Account copy.", "fallback")
  }

  @Test func accountFileDecidesThatAUserOnlySkillIsAdded() throws {
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try write(
      skillFile("dup", "Account copy.", "disable-model-invocation: true"),
      to: "\(folders.account)/skills/dup/SKILL.md")
    try write(skillFile("dup", "Repo copy."), to: "\(folders.cwd)/.claude/skills/dup/SKILL.md")
    let listing = SkillListing.items(attachment(["commit"], "- commit: Commit."))

    let rows = folders.rows(listing: listing)

    #expect(row("dup", in: rows)?.description == "Account copy.")
    #expect(row("dup", in: rows)?.source == .scan)
  }

  @Test func scannedSkillHidesTheBuiltInOfItsName() throws {
    try #require(builtInNames.contains("model"))
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    try write(skillFile("model", "Picks the repo's model."), to: "\(folders.cwd)/.claude/skills/model/SKILL.md")

    let rows = folders.rows(listing: nil).filter { $0.name == "model" }

    #expect(rows.count == 1)
    #expect(rows.first?.source == .scan)
    #expect(rows.first?.description == "Picks the repo's model.")
  }

  @Test func listedSkillHidesTheBuiltInOfItsName() throws {
    try #require(builtInNames.contains("clear"))
    let folders = try Folders(probe: false)
    defer { folders.remove() }
    let listing = SkillListing.items(attachment(["clear"], "- clear: A listed clear."))

    let rows = folders.rows(listing: listing).filter { $0.name == "clear" }

    #expect(rows.count == 1)
    #expect(rows.first?.source == .listing)
  }

  @Test func overlayAndFallbackAddEveryBuiltIn() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }

    let overlay = folders.rows(listing: try fixtureItems("probe-listing.jsonl"))
    let fallback = folders.rows(listing: nil)

    #expect(names(overlay.filter { $0.source == .builtIn }) == builtInNames)
    #expect(names(fallback.filter { $0.source == .builtIn }) == builtInNames)
  }

  @Test func mergeNeverRepeatsAName() throws {
    let folders = try Folders(probe: true)
    defer { folders.remove() }

    let rows = folders.rows(listing: try fixtureItems("probe-listing.jsonl"))

    #expect(rows.count == names(rows).count)
  }
}

@Suite struct SlashCommandBuiltInTests {
  @Test func builtInsHaveUniqueNamesAndDescriptions() {
    let builtIns = SlashCommand.builtIns

    #expect(builtIns.count == builtInNames.count)
    #expect(builtIns.allSatisfy { $0.source == .builtIn })
    #expect(builtIns.allSatisfy { !($0.description ?? "").isEmpty })
  }

  @Test func builtInsIncludeClear() {
    #expect(builtInNames.contains("clear"))
  }

  @Test(arguments: ["init", "simplify", "loop", "code-review", "security-review"])
  func builtInsLeaveOutCommandsThatTheListingCarries(_ name: String) {
    #expect(!builtInNames.contains(name))
  }

  /// A built-in command's paste stops counting as a message on its way once it lands. A skill or a custom command
  /// sends a prompt, so its UserPromptSubmit clears the paste instead.
  @Test(arguments: [
    ("/compact", true), ("/compact keep the plan", true), ("/model\nopus", true), ("/code-review", false),
    ("/compactly", false), ("compact", false), ("the /compact command", false),
  ])
  func aPromptIsABuiltInByItsCommandsName(_ text: String, _ expected: Bool) {
    #expect(SlashCommand.isBuiltIn(prompt: text) == expected)
  }
}

@Suite struct SlashCommandRankTests {
  static func commands(_ names: [String]) -> [SlashCommand] {
    names.map { SlashCommand(name: $0, description: nil, source: .scan) }
  }

  static let mixed = commands([
    "record", "pre-commit", "commit", "help", "anthropic-skills:computer-use", "my_config", "claude-api",
    "code-review",
  ])

  @Test func emptyQueryListsEveryRowByName() {
    let ranked = SlashCommands.rank(Self.mixed, query: "")

    #expect(ranked.map(\.name) == Self.mixed.map(\.name).sorted())
  }

  @Test func prefixMatchesComeFirstThenSegmentMatchesThenSubstrings() {
    let ranked = SlashCommands.rank(Self.mixed, query: "co")

    #expect(
      ranked.map(\.name) == [
        "code-review", "commit", "anthropic-skills:computer-use", "my_config", "pre-commit", "record",
      ])
  }

  @Test func queryIgnoresCase() {
    let ranked = SlashCommands.rank(Self.commands(["anthropic-skills:pdf", "help", "pdf-tools"]), query: "PDF")

    #expect(ranked.map(\.name) == ["pdf-tools", "anthropic-skills:pdf"])
  }

  @Test func descriptionsAreNotSearched() {
    let commands = [SlashCommand(name: "zebra", description: "Mentions zzz in its description.", source: .scan)]

    #expect(SlashCommands.rank(commands, query: "zzz").isEmpty)
  }

  @Test func queryThatMatchesNoNameGivesNothing() {
    #expect(SlashCommands.rank(Self.mixed, query: "zzz").isEmpty)
  }
}

/// A `slash-commands` row carries an optional `label`, which sbd fills only for a Manager conversation or the
/// operator. An answer from an older sbd has no `label`, and the app still decodes it.
@Suite struct SlashCommandsTests {
  @Test func aRowWithoutALabelDecodesWithNone() throws {
    let row = try JSONCoding.decode(SlashCommand.self, from: #"{"name":"go","description":"Ship it.","source":"scan"}"#)

    #expect(row == SlashCommand(name: "go", description: "Ship it.", source: .scan))
    #expect(row.label == nil)
  }

  @Test func anAnswerFromAnOlderSbdDecodes() throws {
    let answer = #"[{"name":"go","source":"listing"},{"name":"clear","description":"Clear","source":"builtIn"}]"#

    let rows = try JSONCoding.decode([SlashCommand].self, from: answer)

    #expect(rows.map(\.name) == ["go", "clear"])
    #expect(rows.allSatisfy { $0.label == nil })
  }

  @Test(arguments: [("work", SkillLabel.work), ("safe", .safe)])
  func aRowWithALabelDecodesIt(_ raw: String, _ label: SkillLabel) throws {
    let row = try JSONCoding.decode(
      SlashCommand.self, from: #"{"name":"go","source":"scan","label":"\#(raw)"}"#)

    #expect(row.label == label)
  }

  @Test func theInitWithoutALabelSetsNone() {
    #expect(SlashCommand(name: "go", description: nil, source: .scan).label == nil)
  }

  @Test func aLabeledRowRoundTrips() throws {
    let row = SlashCommand(name: "go", description: nil, source: .scan, label: .work)

    let decoded = try JSONCoding.decode(SlashCommand.self, from: try JSON(encoding: row).text)

    #expect(decoded == row)
  }

  /// The label is part of a row's equality, so the app stores a fetched answer whose only change is a label.
  @Test func rowsThatDifferOnlyInTheLabelAreNotEqual() {
    #expect(
      SlashCommand(name: "go", description: nil, source: .scan, label: .work)
        != SlashCommand(name: "go", description: nil, source: .scan))
  }
}
