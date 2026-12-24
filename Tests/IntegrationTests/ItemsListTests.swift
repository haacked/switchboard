import Foundation
import SwitchboardCore
import Testing

/// `sb items`, `sb items <source>`, and `sb items show`, over a fixture file.
@Suite(.blocking(timeLimit: .seconds(120))) struct ItemsListTests {
  // MARK: Sources

  @Test func itemsListsTheSourcesWithTheirViewsAndActions() throws {
    let b = try ItemsBench()

    let sources = try decode([SourceDescriptor].self, b.sbd.sb("items", "--json"))

    #expect(sources.map(\.id) == ["fixture", "issues"])
    #expect(sources.first?.views.map(\.id) == ["open", "mine"])
    #expect(sources.first?.actions.map(\.id) == ["snooze"])
    #expect(sources.first?.state == .ready)
  }

  @Test func withoutAnExtensionsSectionIssuesIsTheOnlySource() throws {
    let sbd = try Instance()

    let sources = try decode([SourceDescriptor].self, sbd.sb("items", "--json"))

    #expect(sources.map(\.id) == ["issues"])
    #expect(sources.first?.state == .needsSettings)
  }

  // MARK: Lists

  @Test func aSourcesListIsItsFirstViewWithoutAFlag() throws {
    let b = try ItemsBench()

    let list = try b.list("fixture")

    #expect(list.source == "fixture")
    #expect(list.view == "open")
    #expect(list.items.map(\.id) == ["SEC-13", "SEC-14", "SEC-15"])
    #expect(list.error == nil)
    #expect(list.items.allSatisfy { $0.session == nil })
  }

  @Test func aViewListsItsItems() throws {
    let b = try ItemsBench()

    let list = try b.list("fixture", "--view", "mine")

    #expect(list.view == "mine")
    #expect(list.items.map(\.id) == ["SEC-12", "SEC-13", "SEC-14", "SEC-15"])
    let item = try #require(list.items.first)
    #expect(item.title == "Rotate the key")
    #expect(item.url == ItemsBench.url)
    #expect(item.repo == ItemsBench.repository)
  }

  @Test func anUnknownNameIsAnErrorThatNamesIt() throws {
    let b = try ItemsBench()

    for args in [
      ["items", "nope"], ["items", "fixture", "--view", "nope"], ["items", "fixture", "--view", "nope", "--refresh"],
      ["items", "show", "fixture", "nope"], ["items", "show", "nope", "SEC-12"],
    ] {
      let r = try b.sbd.run(args + ["--json"])
      #expect(r.status != 0, "\(args): \(text(r))")
      #expect(r.stderr.contains("nope"), "\(args): \(text(r))")
    }
  }

  @Test func aFlagThatTheCommandDoesNotTakeIsRefused() throws {
    let b = try ItemsBench()

    for args in [
      ["items", "--view", "mine"], ["items", "fixture", "--preset", "plain"],
      ["items", "show", "fixture", "SEC-12", "--view", "mine"], ["items", "show", "fixture", "SEC-12", "--refresh"],
    ] {
      let r = try b.sbd.run(args)
      #expect(r.status != 0, "\(args): \(text(r))")
    }
  }

  @Test func aChangedFileShowsOnlyAfterARefresh() throws {
    let b = try ItemsBench()
    try ItemsBench.fixture([ItemsBench.item("SEC-20", "New")]).write(toFile: b.file, atomically: true, encoding: .utf8)

    #expect(try b.list("fixture").items.map(\.id) == ["SEC-13", "SEC-14", "SEC-15"])
    #expect(try b.list("fixture", "--refresh").items.map(\.id) == ["SEC-20"])
    #expect(try b.list("fixture").items.map(\.id) == ["SEC-20"])
  }

  /// The file's first view changes from `open` to `mine`. The refresh reads the file before it looks up the view, so its
  /// answer is for the new views.
  @Test func aRefreshAnswersTheViewsOfTheNewFile() throws {
    let b = try ItemsBench()
    let mine: JSON = [
      "views": [["id": "mine", "title": "Mine"]], "items": [["id": "T-1", "title": "New", "views": ["mine"]]],
    ]
    try mine.text.write(toFile: b.file, atomically: true, encoding: .utf8)

    let refreshed = try b.list("fixture", "--refresh")

    #expect(refreshed.view == "mine")
    #expect(refreshed.items.map(\.id) == ["T-1"])
    #expect(try b.list("fixture").view == "mine")
  }

  @Test func aFileThatTurnedBadKeepsTheOldListAndSetsTheError() throws {
    let b = try ItemsBench()
    let good = try b.list("fixture", "--view", "mine")
    try "not JSON".write(toFile: b.file, atomically: true, encoding: .utf8)

    let refreshed = try b.refresh()

    #expect(refreshed.items == good.items)
    let error = try #require(refreshed.error)
    #expect(error.contains("extensions.fixture"), "\(error)")
    #expect(!error.contains(b.repos.root), "\(error)")
    let sources = try decode([SourceDescriptor].self, b.sbd.sb("items", "--json"))
    #expect(sources.first?.state == .ready)
    // This throws unless a good file clears the error.
    try b.replaceItems(ItemsBench.items)
  }

  /// An open of a FIFO with no writer blocks for ever, so a source that opened it would stop sbd's start or its
  /// refresh.
  @Test func aFIFOAsTheFileDoesNotHangSbd() throws {
    let repos = try Repos()
    let fifo = "\(repos.root)/items.json"
    try #require(mkfifo(fifo, 0o600) == 0)
    let sbd = try Instance(config: ["extensions": ["fixture": .string(fifo)]])

    let r = try sbd.run(["items", "fixture", "--refresh", "--json"], timeout: 20)

    let list = try JSONCoding.convert(try parse(r), to: WorkItemList.self)
    #expect(list.items.isEmpty)
    #expect(list.error?.contains("extensions.fixture") == true, "\(text(r))")
    #expect((try? sbd.client.call("ping", timeout: 5)) != nil)
  }

  // MARK: Show

  @Test func showPrintsTheItemsBodyFieldsAndHolder() throws {
    let b = try ItemsBench()

    let detail = try decode(WorkItemDetail.self, b.sbd.sb("items", "show", "fixture", "SEC-12", "--json"))
    let held = try decode(WorkItemDetail.self, b.sbd.sb("items", "show", "fixture", "SEC-14", "--json"))

    #expect(detail.item.id == "SEC-12")
    #expect(detail.item.title == "Rotate the key")
    #expect(detail.body == "The key leaked.")
    #expect(detail.fields == [WorkItemDetail.Field(label: "Team", value: "Infra")])
    #expect(detail.holder == nil)
    #expect(held.holder == WorkItemHolder(name: "Ana", since: "2026-12-01T10:00:00Z", isYou: false))
  }

  // MARK: Text

  @Test func theTextNamesTheSourcesAndTheItems() throws {
    let b = try ItemsBench()

    let sources = try b.sbd.sb("items")
    let items = try b.sbd.sb("items", "fixture", "--view", "mine")
    let shown = try b.sbd.sb("items", "show", "fixture", "SEC-12")

    #expect(sources.contains("fixture"), "\(sources)")
    #expect(items.contains("SEC-12") && items.contains("Rotate the key"), "\(items)")
    #expect(shown.contains("The key leaked.") && shown.contains("Infra"), "\(shown)")
  }

  /// A terminal would act on an escape that an item's text holds.
  @Test func theTextHoldsNoTerminalEscape() throws {
    let hostile = ItemsBench.item("SEC-12", "Ro\u{1B}]0;owned\u{7}tate", ["body": "one\u{1B}[2J\ntwo"])
    let b = try ItemsBench(items: [hostile])

    let printed = try b.sbd.sb("items", "fixture") + b.sbd.sb("items", "show", "fixture", "SEC-12")

    #expect(printed.contains("tate"), "\(printed)")
    #expect(!printed.unicodeScalars.contains("\u{1B}") && !printed.unicodeScalars.contains("\u{7}"))
  }
}
