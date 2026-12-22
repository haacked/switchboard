import Foundation
import SwitchboardCore
import Testing
import os

@testable import SwitchboardService

/// The item of the plan's example, without its holder.
private let sec12: JSON = [
  "id": "SEC-12", "title": "Rotate the key", "url": "https://example.com/SEC-12", "repo": "acme/ledger",
  "views": ["mine"], "body": "The key leaked.", "fields": [["label": "Team", "value": "Infra"]],
]
private let sec13: JSON = ["id": "SEC-13", "title": "Audit the logs"]

private func fixture(_ items: [JSON]) -> JSON {
  [
    "views": [["id": "open", "title": "Open"], ["id": "mine", "title": "Mine"]],
    "actions": [["id": "snooze", "title": "Snooze", "confirm": "Snooze this item?"]], "items": .array(items),
  ]
}

/// A fixture source over a file in a folder of its own, which `remove` deletes.
private struct Bench {
  let folder: String
  let path: String
  let clock = LinkClock()
  let source: FixtureSource

  /// The file holds `text`, or doesn't exist when `text` is nil.
  init(_ text: String?) throws {
    folder = try makeShortTempFolder()
    path = "\(folder)/items.json"
    if let text { try text.write(toFile: path, atomically: true, encoding: .utf8) }
    let ticks = clock
    source = FixtureSource(path: path, now: { ticks.now })
  }

  init(_ items: [JSON]) throws { try self.init(fixture(items).text) }

  func remove() { try? FileManager.default.removeItem(atPath: folder) }

  func replace(with text: String) throws { try text.write(toFile: path, atomically: true, encoding: .utf8) }

  /// Reads the file, however recent the last read is. A blocked open would hold the test's thread for ever, so the
  /// read runs on a thread of its own and the test fails after 10 seconds.
  @discardableResult
  func read(_ view: String = "open", sourceLocation: SourceLocation = #_sourceLocation) throws -> WorkItemList {
    clock.advance(60_000)
    let reader = source
    let answer = OSAllocatedUnfairLock<WorkItemList?>(initialState: nil)
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      let list = reader.refresh(view: view, olderThan: 0)
      answer.withLock { $0 = list }
      done.signal()
    }
    if done.wait(timeout: .now() + 10) == .timedOut {
      // A writer on the FIFO ends the blocked open.
      let fd = open(path, O_RDWR | O_NONBLOCK)
      _ = done.wait(timeout: .now() + 2)
      if fd >= 0 { close(fd) }
      Issue.record("the read of \(path) hung", sourceLocation: sourceLocation)
    }
    return try #require(answer.withLock { $0 }, sourceLocation: sourceLocation)
  }
}

private func withBench(_ items: [JSON], _ body: (Bench) throws -> Void) throws {
  let bench = try Bench(items)
  defer { bench.remove() }
  try body(bench)
}

/// A file that the source can't take a list from.
enum BadFixtureFile: String, CaseIterable, Sendable, CustomTestStringConvertible {
  case missing, folder, fifo, unreadable, over2MB, empty, notJSON, notAnObject
  case emptyId, repeatedId, longId, idWithNewline, idWithNUL, idWithEscape
  case noViews, repeatedView, repeatedAction, itemInAnUnknownView, itemInNoView

  /// Puts the bad file at `path`, in place of any file there.
  func put(at path: String) throws {
    let fm = FileManager.default
    try? fm.removeItem(atPath: path)
    switch self {
    case .missing: break
    case .folder: try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
    case .fifo: try #require(mkfifo(path, 0o600) == 0)
    case .unreadable:
      try write(fixture([sec13]).text, path)
      try #require(chmod(path, 0) == 0)
    case .over2MB:
      // The file is a valid fixture but for its size.
      let body = JSON.string(String(repeating: "a", count: 3_000_000))
      try write(fixture([["id": "SEC-99", "title": "Large", "body": body]]).text, path)
    case .empty: try write("", path)
    case .notJSON: try write(#"{"items": ["#, path)
    case .notAnObject: try write("[]", path)
    case .emptyId: try write(items(id: ""), path)
    case .repeatedId: try write(fixture([sec13, ["id": "SEC-13", "title": "Another"]]).text, path)
    case .longId: try write(items(id: String(repeating: "a", count: 201)), path)
    case .idWithNewline: try write(items(id: "SEC\n99"), path)
    case .idWithNUL: try write(items(id: "SEC\u{0}99"), path)
    case .idWithEscape: try write(items(id: "SEC\u{1B}[31m99"), path)
    case .noViews: try write(#"{"views": [], "items": []}"#, path)
    case .repeatedView:
      try write(#"{"views": [{"id": "a", "title": "A"}, {"id": "a", "title": "B"}], "items": []}"#, path)
    case .repeatedAction:
      try write(#"{"actions": [{"id": "a", "title": "A"}, {"id": "a", "title": "B"}], "items": []}"#, path)
    case .itemInAnUnknownView:
      try write(fixture([sec13, ["id": "SEC-99", "title": "Lost", "views": ["open", "mien"]]]).text, path)
    case .itemInNoView: try write(fixture([sec13, ["id": "SEC-99", "title": "Lost", "views": []]]).text, path)
    }
  }

  /// A good item beside the bad one, so a source that only dropped the bad item would answer a list.
  private func items(id: String) -> String {
    fixture([["id": "SEC-98", "title": "Good"], ["id": .string(id), "title": "Bad"]]).text
  }

  private func write(_ text: String, _ path: String) throws {
    try text.write(toFile: path, atomically: true, encoding: .utf8)
  }
}

/// The fixture file of `extensions.fixture`, read by the source without sbd.
@Suite struct FixtureSourceTests {
  // MARK: A good file

  @Test func theItemsKeepTheFilesFieldsAndOrder() throws {
    let rich: JSON = [
      "id": "SEC-12", "title": "Rotate the key", "url": "https://example.com/SEC-12", "caption": ["Infra"],
      "badges": [["text": "High", "tone": "critical"]], "status": "open", "section": "Open", "rank": 1,
      "repo": "acme/ledger", "createdAt": "2026-12-01T10:00:00Z", "updatedAt": "2026-12-02T10:00:00Z",
    ]
    try withBench([rich, sec13]) { b in
      let list = try b.read()

      #expect(
        list.items.first
          == WorkItem(
            source: "fixture", id: "SEC-12", title: "Rotate the key", url: "https://example.com/SEC-12",
            caption: ["Infra"], badges: [WorkItem.Badge(text: "High", tone: .critical)], status: "open",
            section: "Open", rank: 1, repo: "acme/ledger", createdAt: "2026-12-01T10:00:00Z",
            updatedAt: "2026-12-02T10:00:00Z", session: nil))
      #expect(list.items.map(\.id) == ["SEC-12", "SEC-13"])
      #expect(list.source == "fixture")
      #expect(list.view == "open")
      #expect(list.error == nil)
      #expect(list.polledAt != nil)
      #expect(b.source.descriptor.state == .ready)
    }
  }

  @Test func anItemWithoutViewsIsInEveryView() throws {
    try withBench([sec12, sec13]) { b throws in
      #expect(try b.read("open").items.map(\.id) == ["SEC-13"])
      #expect(try b.read("mine").items.map(\.id) == ["SEC-12", "SEC-13"])
      #expect(b.source.descriptor.count == 1, "the count is of the first view")
    }
  }

  @Test func theDescriptorHasTheFilesViewsAndActions() throws {
    try withBench([sec12]) { b in
      try b.read()

      let descriptor = b.source.descriptor

      #expect(descriptor.id == "fixture")
      #expect(
        descriptor.views == [
          SourceDescriptor.View(id: "open", title: "Open"), SourceDescriptor.View(id: "mine", title: "Mine"),
        ])
      #expect(
        descriptor.actions
          == [SourceDescriptor.Action(id: "snooze", title: "Snooze", confirm: "Snooze this item?")])
      #expect(!descriptor.runsCode)
    }
  }

  @Test func aFileWithoutViewsHasTheOneViewAll() throws {
    let b = try Bench(JSON.object(["items": [sec13]]).text)
    defer { b.remove() }

    let list = try b.read("all")

    #expect(list.items.map(\.id) == ["SEC-13"])
    #expect(b.source.descriptor.views.map(\.id) == ["all"])
    #expect(b.source.descriptor.actions.isEmpty)
  }

  /// sbd fills `session` from its own sessions, so the file can't claim one.
  @Test func aSessionInTheFileIsIgnored() throws {
    try withBench([["id": "SEC-13", "title": "Audit the logs", "session": "swb_forged"]]) { b throws in
      #expect(try b.read().items.map(\.session) == [nil])
      #expect(try b.source.detail(id: "SEC-13").item.session == nil)
    }
  }

  // MARK: The cache

  @Test func listAnswersTheLastReadAndNeverReadsTheFile() throws {
    try withBench([sec13]) { b in
      try b.read()
      try b.replace(with: fixture([["id": "SEC-20", "title": "New"]]).text)

      #expect(b.source.list(view: "open").items.map(\.id) == ["SEC-13"])
      #expect(try b.read().items.map(\.id) == ["SEC-20"])
      #expect(b.source.list(view: "open").items.map(\.id) == ["SEC-20"])
    }
  }

  /// `olderThan` is the age in ms that the last read may have.
  @Test func aRefreshReadsTheFileOnlyWhenTheLastReadIsOlder() throws {
    try withBench([sec13]) { b in
      try b.read()
      try b.replace(with: fixture([["id": "SEC-20", "title": "New"]]).text)

      b.clock.advance(1_000)
      #expect(b.source.refresh(view: "open", olderThan: 60_000).items.map(\.id) == ["SEC-13"])
      b.clock.advance(120_000)
      #expect(b.source.refresh(view: "open", olderThan: 60_000).items.map(\.id) == ["SEC-20"])
    }
  }

  // MARK: A bad file

  @Test(arguments: BadFixtureFile.allCases)
  func aBadFileThatNoReadCameBeforeFailsTheSource(_ bad: BadFixtureFile) throws {
    let b = try Bench(nil)
    defer { b.remove() }
    try bad.put(at: b.path)

    let list = try b.read()

    let error = try #require(list.error)
    #expect(list.items.isEmpty)
    #expect(error.contains("extensions.fixture"), "\(error)")
    #expect(!error.contains(b.folder), "\(error)")
    guard case .failed(let message) = b.source.descriptor.state else {
      Issue.record("the state is \(b.source.descriptor.state)")
      return
    }
    #expect(!message.contains(b.folder), "\(message)")
  }

  @Test(arguments: BadFixtureFile.allCases)
  func aBadFileAfterAGoodReadKeepsTheLastListAndSetsTheError(_ bad: BadFixtureFile) throws {
    try withBench([sec12, sec13]) { b in
      let good = try b.read("mine")
      try #require(good.items.count == 2)
      try bad.put(at: b.path)

      let list = try b.read("mine")

      #expect(list.items == good.items)
      let error = try #require(list.error)
      #expect(error.contains("extensions.fixture"), "\(error)")
      #expect(!error.contains(b.folder), "\(error)")
      #expect(b.source.descriptor.state == .ready)
      #expect(try b.source.detail(id: "SEC-12").body == "The key leaked.")
    }
  }

  @Test func aGoodFileAfterABadOneClearsTheError() throws {
    let b = try Bench("not JSON")
    defer { b.remove() }
    try #require(try b.read().error != nil)
    try b.replace(with: fixture([sec13]).text)

    let list = try b.read()

    #expect(list.error == nil)
    #expect(list.items.map(\.id) == ["SEC-13"])
    #expect(b.source.descriptor.state == .ready)
  }

  // MARK: Detail and actions

  @Test func aDetailHasTheBodyTheFieldsAndTheHolder() throws {
    var held = try #require(sec12.object)
    held["holder"] = ["name": "Ana", "since": "2026-12-01T10:00:00Z", "isYou": false]
    try withBench([.object(held)]) { b in
      try b.read()

      let detail = try b.source.detail(id: "SEC-12")

      #expect(detail.item.id == "SEC-12")
      #expect(detail.item.source == "fixture")
      #expect(detail.body == "The key leaked.")
      #expect(detail.fields == [WorkItemDetail.Field(label: "Team", value: "Infra")])
      #expect(detail.holder == WorkItemHolder(name: "Ana", since: "2026-12-01T10:00:00Z", isYou: false))
    }
  }

  /// The id decides which session works on the item, so a near match is another item.
  @Test(arguments: ["SEC-99", "sec-12", "SEC-1", "SEC-12 ", ""])
  func aDetailOfAnIdThatIsNotInTheFileThrows(_ id: String) throws {
    try withBench([sec12]) { b in
      try b.read()

      #expect(throws: (any Error).self) { try b.source.detail(id: id) }
    }
  }

  @Test func anActionAnswersItsNameAndTheItemAndChangesNothing() throws {
    try withBench([sec12]) { b in
      let before = try b.read("mine")
      let file = try String(contentsOfFile: b.path, encoding: .utf8)

      let answer = try b.source.perform(action: "snooze", id: "SEC-12")

      #expect(answer == ["action": "snooze", "id": "SEC-12"])
      #expect(try String(contentsOfFile: b.path, encoding: .utf8) == file)
      #expect(try b.read("mine").items == before.items)
    }
  }
}
