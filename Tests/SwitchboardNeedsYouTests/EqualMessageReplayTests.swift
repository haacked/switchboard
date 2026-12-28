import Foundation
import Testing

@testable import SwitchboardCore

/// The queue that a replay builds when two messages have the same text. Each event names the `sent` event of its
/// message (#1135).
@Suite struct EqualMessageReplayTests {
  static let text = "/compact"

  static func log(_ id: Int64, _ kind: String, _ data: [String: JSON] = [:]) -> Event {
    Event(id: id, session: "s1", t: id, kind: kind, data: .object(["text": .string(text)].merging(data) { $1 }))
  }

  static func queued(_ id: Int64, _ data: [String: JSON] = [:]) -> Event {
    log(id, "sent", ["delivery": .string(Delivery.queued.rawValue)].merging(data) { $1 })
  }

  static func about(_ kind: String, _ sent: JSON, id: Int64 = 90) -> Event { log(id, kind, ["sent": sent]) }

  static func replay(_ events: [Event]) -> SessionReplay { .replaying(events, session: session()) }

  /// `resume --message` put the message 2 in front after sbd took the message 1 from the queue for its paste.
  static let two = [queued(1), queued(2, ["first": true])]

  @Test func aPasteTakesItsOwnMessageFromTheQueue() {
    let r = Self.replay(Self.two + [Self.about("pasting", 1)])

    #expect(r.pending.map(\.sent) == [2])
    #expect(r.uncertain.map(\.sent) == [1])
  }

  @Test(arguments: ["delivered", "delivery_unknown"])
  func anOutcomeEndsItsOwnPaste(_ outcome: String) {
    let r = Self.replay(
      Self.two + [Self.about("pasting", 2), Self.about("pasting", 1), Self.about(outcome, 1)])

    #expect(r.uncertain.map(\.sent) == [2])
  }

  /// sbd looks for each message in what claude wrote after that message's own paste started.
  @Test func eachUncertainMessageKeepsItsPastingEvent() {
    let r = Self.replay(Self.two + [Self.about("pasting", 1, id: 80), Self.about("pasting", 2, id: 90)])

    #expect(r.uncertain.map(\.sent) == [1, 2])
    #expect(r.uncertain.map(\.pasting) == [80, 90])
  }

  @Test func aFailedPastePutsItsOwnMessageBack() {
    let r = Self.replay(
      Self.two + [Self.about("pasting", 2), Self.about("pasting", 1), Self.about("requeued", 1)])

    #expect(r.pending.map(\.sent) == [1])
    #expect(r.uncertain.map(\.sent) == [2])
  }

  /// tmux's answer to a paste was lost, sbd recorded `requeued`, and a later check found the message in claude.
  @Test func aRequeuedMessageThatIsFoundDeliveredLeavesTheQueue() {
    let requeued = Self.two + [Self.about("pasting", 1), Self.about("requeued", 1)]

    let r = Self.replay(requeued + [Self.about("delivered", 1)])

    #expect(r.pending.map(\.sent) == [2])
    #expect(r.uncertain.isEmpty)
  }

  /// The queue has only the equal message 2, so an event about another message leaves it there.
  @Test func anEventAboutAnotherMessageTakesNoEqualOne() {
    #expect(Self.replay([Self.queued(2), Self.about("delivered", 1)]).pending.map(\.sent) == [2])
  }

  @Test(arguments: ["trust_closed", "account_closed", "servers_closed", "code_mode_refused"])
  func anUnreadPromptKeepsItsId(_ closed: String) {
    let back = Self.log(3, closed, ["prompt": .string(Self.text), "sent": 1])
    let r = Self.replay([Self.queued(1, ["delivery": "resumed"]), Self.queued(2), back])

    #expect(r.pending.map(\.sent) == [1, 2])
  }

  /// `sb resume --prompt` records no `sent` event.
  @Test func aNullEventTakesTheMessageWithoutASentEvent() {
    let back = Self.log(3, "trust_closed", ["prompt": .string(Self.text), "sent": .null])
    let r = Self.replay([back, Self.queued(4, ["first": true]), Self.about("pasting", .null)])

    #expect(r.pending.map(\.sent) == [4])
    #expect(r.uncertain.map(\.sent) == [nil])
  }

  /// An older sbd recorded no id with the prompt that it put back, and its paste can still name the id.
  @Test func aPromptThatAnOlderSbdPutBackTakesTheIdOfItsPaste() {
    let r = Self.replay([Self.log(3, "trust_closed", ["prompt": .string(Self.text)]), Self.about("pasting", 1)])

    #expect(r.pending.isEmpty)
    #expect(r.uncertain.map(\.sent) == [1])
  }

  static let card = [queued(1), log(5, "card_message", ["card": 4])]

  @Test func aCardMessageTakesTheIdOfItsSentEvent() {
    let r = Self.replay(Self.card + [Self.queued(6, ["cardMessage": 5]), Self.about("pasting", 6)])

    #expect(r.pending.map(\.sent) == [1])
    #expect(r.uncertain.map(\.sent) == [6])
  }

  /// A message that arrived after the `card_message` is last in the queue.
  @Test(arguments: [5, nil] as [Int64?])
  func aWithdrawalTakesOutTheCardMessage(_ named: Int64?) {
    let withdrawn = Self.log(7, "withdrawn", named.map { ["cardMessage": .number(Double($0))] } ?? [:])
    let r = Self.replay(Self.card + (named == nil ? [] : [Self.queued(6)]) + [withdrawn])

    #expect(r.pending.map(\.sent) == (named == nil ? [1] : [1, 6]))
  }

  @Test func aSavedReplayKeepsTheIds() throws {
    let r = Self.replay(Self.two + Self.card.suffix(1) + [Self.about("pasting", 1)])

    #expect(try JSONCoding.decode(SessionReplay.self, from: JSONCoding.encode(r)) == r)
  }

  /// A log from an older sbd names no message, so the first one with the text stands for it.
  @Test func anOlderLogMatchesByText() {
    let r = Self.replay(Self.two + [Self.log(3, "pasting"), Self.log(4, "delivered")])

    #expect(r.pending.map(\.sent) == [1])
    #expect(r.uncertain.isEmpty)
  }
}
