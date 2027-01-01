import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

extension Service {
  /// Holds `request` for card 7, which the session's cards don't list, then runs `releaseCards` as sbd does
  /// after each recorded event.
  fileprivate func holdAndRelease(_ request: HeldRequest) {
    queue.sync {
      held[7] = request
      releaseCards(request.session)
    }
  }

  fileprivate func kinds(_ session: String) throws -> [String] {
    try queue.sync { try store.events(session: session).map(\.kind) }
  }
}

/// A card can leave before the thread that holds its hook sees the hook close, as when the screen check
/// records `dialog_closed` right after Escape.
@Suite struct HeldRequestReleaseTests {
  @Test func aRequestWhoseHookIsGoneWhenItsCardLeavesStillRecordsCardClosed() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let request = HeldRequest(session: "s1", hookGone: { true })

      service.holdAndRelease(request)
      #expect(service.queue.sync { service.held[7] == nil })
      let reply = service.awaitAnswer((7, request), else: ["unused": true]) { true }

      #expect(reply == [:])
      #expect(try service.kinds("s1") == ["card_closed"])
    }
  }

  @Test func aRequestWhoseHookIsOpenWhenItsCardLeavesGetsAnEmptyReplyAndRecordsNoCardClosed() throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let request = HeldRequest(session: "s1", hookGone: { false })

      service.holdAndRelease(request)
      var checked = false
      let reply = service.awaitAnswer((7, request), else: ["unused": true]) {
        checked = true
        return true
      }

      #expect(reply == [:])
      #expect(!checked)
      #expect(try service.kinds("s1").isEmpty)
      #expect(service.queue.sync { service.held[7] == nil })
    }
  }

  /// A prompt whose held request closes because the link to its host dropped.
  enum Prompt: String, CaseIterable, CustomTestStringConvertible {
    /// sbd finds the dialogs of the first two on the screen.
    case bash, question, webFetch

    fileprivate var payload: JSON {
      let call =
        switch self {
        case .bash: touch
        case .question: ask()
        case .webFetch: tool("WebFetch", ["url": "https://example.com"])
        }
      return .object(call.merging(["permission_mode": "default"]) { $1 })
    }
  }

  /// Opens the card of the prompt and holds a request whose hook is already gone.
  private func holdCard(_ service: Service, _ prompt: Prompt) throws -> (card: Int64, request: HeldRequest) {
    try service.addLive("s1", name: "s1")
    return try service.queue.sync {
      let event = service.record("s1", "PermissionRequest", prompt.payload)
      return try #require(service.hold(event, hookGone: { true }))
    }
  }

  private func cards(_ service: Service) -> [Card] { service.queue.sync { service.entries["s1"]?.facts.cards ?? [] } }

  @Test(arguments: Prompt.allCases)
  func aCardWhoseLinkDroppedStaysAndOffersNoExtra(_ prompt: Prompt) throws {
    try withService { service, _ in
      let opened = try holdCard(service, prompt)
      #expect(cards(service).first?.offers(.autoMode) == (prompt != .question))

      let reply = service.awaitAnswer(opened, else: ["unused": true]) { false }

      #expect(reply == [:])
      #expect(cards(service).map(\.id) == [opened.card])
      #expect(cards(service).map(\.hookClosed) == [true])
      #expect(cards(service).flatMap(\.offeredExtras).isEmpty)
      #expect(cards(service).map(\.needsTerminal) == [prompt == .webFetch])
      let item = service.queue.sync { service.summary("s1").triage }
      #expect(item?.ref == cards(service).first?.ref)
      #expect(item?.options.contains { $0.action == .allowAutoMode } == false)
      #expect(item?.options.contains(where: \.recommended) == (prompt == .bash))
      #expect(try service.kinds("s1") == ["PermissionRequest"])
      #expect(service.queue.sync { service.held.isEmpty })
    }
  }

  @Test func aDroppedLinkLeavesTheHookOfALaterRequestOpen() throws {
    try withService { service, _ in
      let opened = try holdCard(service, .bash)
      let later = service.queue.sync { service.hold(opened.card, of: "s1", hookGone: { false }) }

      _ = service.awaitAnswer(opened, else: [:]) { false }

      #expect(cards(service).map(\.hookClosed) == [false])
      #expect(service.queue.sync { service.held[opened.card] === later?.request })
    }
  }

  /// The answer of a deferred question is a message, which needs no hook.
  @Test func aDroppedLinkDoesNotMarkADeferredQuestion() throws {
    try withService { service, _ in
      let opened = try holdCard(service, .question)
      service.queue.sync { _ = service.record("s1", "deferred", ["card": .number(Double(opened.card))]) }

      _ = service.awaitAnswer(opened, else: [:]) { false }

      #expect(cards(service).map(\.deferred) == [true])
      #expect(cards(service).map(\.hookClosed) == [false])
    }
  }
}
