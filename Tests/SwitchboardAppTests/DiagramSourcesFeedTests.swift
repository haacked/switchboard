import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

private let reply = "Flow:\n\n```mermaid\ngraph LR\n  X --> Y\n```\n\nFinished."
private let unknown = [["mermaid", "graphLR", "X-->Y"]]

/// What one transcript read gives the feed.
enum FeedRead: Sendable {
  case blocks, noBlocks, failure

  var sources: BlockSources? {
    switch self {
    case .blocks: BlockSources(messages: [reply])
    case .noBlocks: BlockSources(messages: [])
    case .failure: nil
    }
  }
}

/// A feed whose reads give `answers` in turn, and then the last of them.
@MainActor
private final class ReadFeed {
  let feed: BlockSourcesFeed
  private let counted: () -> Int
  var readCount: Int { counted() }

  init(_ answers: [FeedRead], unknownIntervals: [Duration]) {
    var remaining = answers
    var count = 0
    feed = BlockSourcesFeed { done in
      count += 1
      let answer = remaining.count > 1 ? remaining.removeFirst() : remaining[0]
      Task { @MainActor in done(answer.sources) }
    }
    feed.fetchInterval = .milliseconds(10)
    feed.settleInterval = .milliseconds(10)
    feed.unknownFetchIntervals = unknownIntervals
    counted = { count }
  }

  /// Waits until the feed has read `count` times, and then long enough for a read that should not follow.
  func settled(at count: Int, unknown rows: [[String]]) async {
    feed.show(unknown: rows, showsMermaid: true)
    await settle { readCount >= count }
    await wait(.milliseconds(100), unknown: rows)
  }

  /// Waits `time`, while the screen refreshes with the same rows as a pane's overlay does.
  func wait(_ time: Duration, unknown rows: [[String]]) async {
    let end = ContinuousClock.now + time
    while ContinuousClock.now < end {
      feed.show(unknown: rows, showsMermaid: true)
      try? await Task.sleep(for: .milliseconds(5))
    }
  }
}

/// What a loader gave its caller.
@MainActor
private final class Answers {
  var given: [BlockSources?] = []
}

/// Rows that follow `unknown` on screen, and how many reads the feed has made in all once they settle.
private let changedRows: [([[String]], Int)] = {
  let text = unknown[0]
  let other = ["mermaid", "graphLR", "P-->Q"]
  return [
    (unknown, 3), ([text + ["", "Y-->Z"]], 4), ([text + ["", "Fin"]], 4), ([Array(text.dropLast())], 4),
    ([["mermaid", "graph LR", "X-->Y"]], 4),
    ([other], 6), ([text, other], 6),
  ]
}()

@MainActor
@Suite(.timeLimit(.minutes(1))) struct DiagramSourcesFeedTests {
  private static let short = Array(repeating: Duration.milliseconds(10), count: 3)

  /// A message without a code block gives empty blocks. sbd answers without messages for a host that is not connected.
  @Test(arguments: [(String?.some("Finished."), false, false), (nil, false, true), (nil, true, true)])
  func theModelsLoaderGivesNilForAReadWithoutMessages(text: String?, fails: Bool, isNil: Bool) async {
    let model = offlineModel()
    model.send = { _, _ in
      if fails { throw Boom() }
      let messages: [ChatMessage] = text.map { [ChatMessage(role: .assistant, text: $0, t: 0)] } ?? []
      return try JSON(encoding: messages)
    }
    let answers = Answers()

    model.loadBlockSources("w", kind: .work) { answers.given.append($0) }
    await settle { !answers.given.isEmpty }

    #expect(answers.given.map { $0 == nil } == [isNil])
  }

  /// The read result, the blocks the feed held before it, and what it holds after.
  @Test(arguments: [
    ([FeedRead.blocks, .failure], true), ([.blocks, .noBlocks], false), ([.blocks, .blocks], true),
    ([.noBlocks, .failure], false), ([.noBlocks, .blocks], true),
  ])
  func aFailedReadKeepsTheBlocksOfTheLastRead(answers: [FeedRead], holdsBlocks: Bool) async {
    let reads = ReadFeed(answers, unknownIntervals: Self.short)

    reads.feed.show(unknown: [], showsMermaid: true)
    reads.feed.fetch()
    await settle { reads.readCount == 1 }
    reads.feed.transcriptChanged()
    await settle { reads.readCount == 2 }
    try? await Task.sleep(for: .milliseconds(20))

    #expect((reads.feed.sources == FeedRead.blocks.sources) == holdsBlocks)
  }

  /// Three reads count for an unknown block. A failed one is none of them.
  @Test(arguments: [
    ([FeedRead.noBlocks], 3), ([.failure, .noBlocks], 4), ([.failure, .failure, .noBlocks], 5),
    ([.noBlocks, .failure, .noBlocks], 4),
  ])
  func aFailedReadDoesNotCountForAnUnknownBlock(answers: [FeedRead], total: Int) async {
    let reads = ReadFeed(answers, unknownIntervals: Self.short)

    await reads.settled(at: total, unknown: unknown)

    #expect(reads.readCount == total)
  }

  @Test func aTranscriptChangeStillGetsItsTwoReadsAfterAFailedOne() async {
    let reads = ReadFeed([.blocks, .failure, .blocks], unknownIntervals: Self.short)
    reads.feed.show(unknown: [], showsMermaid: true)
    reads.feed.fetch()
    await settle { reads.readCount == 1 }

    reads.feed.transcriptChanged()
    await reads.settled(at: 4, unknown: [])

    #expect(reads.readCount == 4)
  }

  /// sbd can be down for hours, and each refresh of the screen asks the feed again.
  @Test(arguments: [unknown, [[String]]()])
  func readsThatKeepFailingStop(rows: [[String]]) async {
    let reads = ReadFeed([.failure], unknownIntervals: Self.short)
    reads.feed.show(unknown: rows, showsMermaid: true)
    reads.feed.transcriptChanged()

    await reads.settled(at: 3, unknown: rows)

    #expect(reads.readCount == 3)
  }

  @Test func eachReadAfterAFailedOneWaitsLonger() async {
    let reads = ReadFeed([.failure], unknownIntervals: [.milliseconds(10), .seconds(30), .seconds(30)])

    await reads.settled(at: 2, unknown: unknown)

    #expect(reads.readCount == 2)
  }

  /// The hover buttons need the blocks at once when sbd is back.
  @Test func aHoverReadsRightAfterAFailedRead() async {
    let reads = ReadFeed([.failure, .blocks], unknownIntervals: Array(repeating: .seconds(30), count: 3))
    await reads.settled(at: 1, unknown: unknown)
    #expect(reads.readCount == 1)

    reads.feed.isHovered = true
    reads.feed.fetch()
    await settle { reads.readCount == 2 }

    #expect(reads.readCount == 2)
  }

  /// Three reads come for the rows at first. Rows below them can be more of the block or the prose of a reply that
  /// streams, so they add one read. Rows of another block start again.
  @Test(arguments: changedRows)
  func newRowsOfAnUnknownBlockAddOneReadAndAnotherBlockStartsAgain(rows: [[String]], total: Int) async {
    let reads = ReadFeed([.noBlocks], unknownIntervals: Self.short)
    await reads.settled(at: 3, unknown: unknown)
    #expect(reads.readCount == 3)

    await reads.settled(at: total, unknown: rows)

    #expect(reads.readCount == total)
  }
}
