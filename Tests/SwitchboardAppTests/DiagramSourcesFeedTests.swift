import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

private let reply = "Flow:\n\n```mermaid\ngraph LR\n  X --> Y\n```\n\nFinished."
/// The rows that Claude Code draws for `reply`.
private let screen = ["\u{23FA} Flow:", "", "  mermaid", "  graph LR", "    X --> Y", "", "  Finished."]
/// A message with the chart of `reply` and more lines below a blank one.
private let older = "Flow:\n\n```mermaid\ngraph LR\n  X --> Y\n\n  Y --> Z\n```\n\nWorking."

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

/// A feed whose reads give `answers` in turn, and then the last of them. Its turn is over.
@MainActor
private final class ReadFeed {
  let feed: BlockSourcesFeed
  private let counted: () -> Int
  var readCount: Int { counted() }

  init(_ answers: [FeedRead], retries: [Duration] = Array(repeating: .milliseconds(10), count: 3)) {
    var remaining = answers
    var count = 0
    feed = BlockSourcesFeed { done in
      count += 1
      let answer = remaining.count > 1 ? remaining.removeFirst() : remaining[0]
      Task { @MainActor in done(answer.sources) }
    }
    feed.fetchInterval = .milliseconds(10)
    feed.retryIntervals = retries
    counted = { count }
    feed.turn = BlockSourcesFeed.Turn(finished: 1, reply: reply)
  }

  /// Waits until the feed has read `count` times, and then long enough for a read that should not follow, while the
  /// screen refreshes as a pane's overlay does.
  func settled(at count: Int, unmatched: Bool = false) async {
    feed.show(mermaid: true, unmatched: unmatched)
    await settle { readCount >= count }
    let end = ContinuousClock.now + .milliseconds(100)
    while ContinuousClock.now < end {
      feed.show(mermaid: true, unmatched: unmatched)
      try? await Task.sleep(for: .milliseconds(5))
    }
  }
}

/// What a loader gave its caller.
@MainActor
private final class Answers {
  var given: [BlockSources?] = []
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct DiagramSourcesFeedTests {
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

  // MARK: - Which sources are current

  /// sbd can report a turn's end before the transcript has the reply.
  @Test(arguments: [([FeedRead.blocks], 1), ([.noBlocks, .blocks], 2), ([.failure, .failure, .blocks], 3)])
  func readsGoOnUntilTheTranscriptHasTheReply(answers: [FeedRead], total: Int) async {
    let reads = ReadFeed(answers)
    #expect(!reads.feed.isCurrent)

    await reads.settled(at: total)

    #expect(reads.readCount == total)
    #expect(reads.feed.isCurrent)
  }

  /// sbd can be down for hours, and each refresh of the screen asks the feed again.
  @Test(arguments: [FeedRead.failure, .noBlocks])
  func readsThatNeverGiveTheReplyStop(answer: FeedRead) async {
    let reads = ReadFeed([answer])

    await reads.settled(at: 4)

    #expect(reads.readCount == 4)
    #expect(!reads.feed.isCurrent)
  }

  @Test func aTurnWithoutAReplyHasNoCurrentSources() async {
    let reads = ReadFeed([.blocks])
    reads.feed.turn = BlockSourcesFeed.Turn(finished: 1)

    await reads.settled(at: 4)

    #expect(reads.readCount == 4)
    #expect(!reads.feed.isCurrent)
  }

  @Test func aTurnThatRunsNeedsNoReadAndHasNoCurrentSources() async {
    let reads = ReadFeed([.blocks])
    await reads.settled(at: 1)
    #expect(reads.feed.isCurrent)

    reads.feed.turn.finished = nil
    #expect(!reads.feed.isCurrent)
    await reads.settled(at: 1)
    #expect(reads.readCount == 1)

    // The hover buttons read the transcript during a turn too.
    reads.feed.isHovered = true
    reads.feed.fetch()
    await reads.settled(at: 2)
    #expect(reads.readCount == 2)
    #expect(!reads.feed.isCurrent)
  }

  nonisolated private static let nextTurns: [BlockSourcesFeed.Turn] = [
    .init(finished: 1, reply: "Another reply."), .init(finished: 1, reply: reply, conversation: "next"),
    .init(finished: 2, reply: reply),
  ]

  /// The reads for the turn before used up their tries.
  @Test(arguments: nextTurns)
  func anotherTurnOrConversationStartsTheReadsAgain(turn: BlockSourcesFeed.Turn) async {
    let reads = ReadFeed([.noBlocks])
    await reads.settled(at: 4)
    #expect(reads.readCount == 4)

    reads.feed.turn = turn
    await reads.settled(at: 8)

    #expect(reads.readCount == 8)
  }

  /// Both turns can end with the same reply, such as `Done.`.
  @Test(arguments: [nil, 1] as [Int64?])
  func aReadThatStartedBeforeTheTurnEndedDoesNotCount(finishedBefore: Int64?) async {
    var answers: [@MainActor @Sendable (BlockSources?) -> Void] = []
    let feed = BlockSourcesFeed { answers.append($0) }
    feed.fetchInterval = .milliseconds(10)
    feed.isHovered = true
    feed.turn = BlockSourcesFeed.Turn(finished: finishedBefore, reply: reply)
    feed.fetch()
    feed.show(mermaid: true)
    #expect(answers.count == 1)

    feed.turn = BlockSourcesFeed.Turn(finished: 2, reply: reply)
    answers[0](FeedRead.blocks.sources)
    #expect(!feed.isCurrent)

    await settle { answers.count == 2 }
    #expect(answers.count == 2)
    answers.last?(FeedRead.blocks.sources)
    #expect(feed.isCurrent)
  }

  /// Both turns can end with the same text, and the first read can come before the transcript has the second reply.
  /// Only the blocks of the newest message draw, and the same text holds the same blocks.
  @Test(arguments: [([reply, older], true), ([reply, "Working.", reply, older], true), (["Working.", reply], false)])
  func aReadCountsWhenItsNewestMessageHasTheRepliesText(messages: [String], counts: Bool) async {
    var answers: [@MainActor @Sendable (BlockSources?) -> Void] = []
    let feed = BlockSourcesFeed { answers.append($0) }
    feed.turn = BlockSourcesFeed.Turn(finished: 2, reply: reply)
    feed.show(mermaid: true)
    answers[0](BlockSources(messages: messages))

    #expect(feed.isCurrent == counts)
    let drawn = TerminalBlocks.find(rows: screen, sources: feed.sources).filter(\.canDraw)
    #expect(drawn.map(\.rows) == (counts ? [2...4] : []))
  }

  /// A read can lack messages before the last reply.
  @Test func aBlockThatMatchesNothingUsesTheTurnsReads() async {
    let reads = ReadFeed([.blocks])

    await reads.settled(at: 4, unmatched: true)

    #expect(reads.readCount == 4)
    #expect(reads.feed.isCurrent)
  }

  @Test func anotherConversationDropsTheBlocks() async {
    var answers: [@MainActor @Sendable (BlockSources?) -> Void] = []
    let feed = BlockSourcesFeed { answers.append($0) }
    feed.isHovered = true
    feed.fetchInterval = .milliseconds(10)
    feed.fetch()
    answers[0](FeedRead.blocks.sources)
    #expect(feed.sources == FeedRead.blocks.sources)
    feed.fetch()
    await settle { answers.count == 2 }
    #expect(answers.count == 2)

    feed.turn.conversation = "next"
    #expect(feed.sources == BlockSources(messages: []))
    answers.last?(FeedRead.blocks.sources)
    #expect(feed.sources == BlockSources(messages: []))

    // The pointer is still in the pane, so the hover buttons need the new blocks.
    await settle { answers.count == 3 }
    #expect(answers.count == 3)
  }

  // MARK: - When the feed reads

  /// The read result, the blocks the feed held before it, and what it holds after.
  @Test(arguments: [
    ([FeedRead.blocks, .failure], true), ([.blocks, .noBlocks], false), ([.noBlocks, .failure], false),
    ([.noBlocks, .blocks], true),
  ])
  func aFailedReadKeepsTheBlocksOfTheLastRead(answers: [FeedRead], holdsBlocks: Bool) async {
    let reads = ReadFeed(answers, retries: [])
    await reads.settled(at: 1)
    #expect(reads.readCount == 1)

    reads.feed.turn.finished = 2
    await reads.settled(at: 2)

    #expect((reads.feed.sources == FeedRead.blocks.sources) == holdsBlocks)
  }

  @Test func eachRetryWaitsLonger() async {
    let reads = ReadFeed([.failure], retries: [.milliseconds(10), .seconds(30)])

    await reads.settled(at: 2)

    #expect(reads.readCount == 2)
    let retries = BlockSourcesFeed { _ in }.retryIntervals
    #expect(zip(retries, retries.dropFirst()).allSatisfy { $0 < $1 })
  }

  /// The hover buttons need the blocks at once when sbd is back.
  @Test func aHoverReadsRightAfterAFailedRead() async {
    let reads = ReadFeed([.failure, .blocks], retries: [.seconds(30)])
    await reads.settled(at: 1)
    #expect(reads.readCount == 1)

    reads.feed.isHovered = true
    reads.feed.fetch()
    await settle { reads.readCount == 2 }

    #expect(reads.readCount == 2)
  }
}
