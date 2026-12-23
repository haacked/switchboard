import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

@Suite struct InboxWaitOwnerTests {
  struct Row: Sendable, CustomTestStringConvertible {
    var testDescription: String
    /// The session whose item this is, whether the item is a `held:` one, and the waits that it lists.
    var session = "sab2cd"
    var held = false
    var lists = ["w1"]
    /// The waits that the request ended, by their holder.
    var ended: [(holder: String, ids: [String])]
    var op: String? = "sop1cd"
    var acted: Bool
  }

  static let rows: [Row] = [
    Row(testDescription: "the session's own wait", ended: [("sab2cd", ["w1"])], acted: true),
    Row(testDescription: "another session's wait with the same id", ended: [("sab3cd", ["w1"])], acted: false),
    Row(testDescription: "the session's other wait", ended: [("sab2cd", ["w2"])], acted: false),
    Row(
      testDescription: "one of two ended waits is the session's",
      ended: [("sab3cd", ["w1"]), ("sab2cd", ["w2", "w1"])],
      acted: true),
    Row(
      testDescription: "a held item's wait, which the Operator holds", held: true, ended: [("sop1cd", ["w1"])],
      acted: true),
    Row(
      testDescription: "a held item, and the session's own wait with the same id", held: true,
      ended: [("sab2cd", ["w1"])], acted: false),
    Row(
      testDescription: "the Operator's wait with the same id as the session's own", ended: [("sop1cd", ["w1"])],
      acted: false),
    Row(
      testDescription: "a held item with no Operator", held: true, ended: [("sab2cd", ["w1"])], op: nil,
      acted: false),
    Row(testDescription: "an item that lists no wait", lists: [], ended: [("sab2cd", ["w1"])], acted: false),
    Row(testDescription: "no wait ended", ended: [], acted: false),
  ]

  /// A request that ends a wait acts on an item only when the item lists that wait of that holder.
  @Test(arguments: rows)
  func aWaitIsMatchedByItsHolderAndItsId(_ row: Row) {
    var item = TriageItem(title: "t", kind: .info, summary: "", source: .rule)
    item.details.overdueWaits = row.lists
    if row.held { item.ref = "held:" + row.lists.joined(separator: ",") }
    try? #require(Triage.isHeldRef(item.ref) == row.held)

    #expect(Service.lists(item, of: row.session, operator: row.op, anyOf: row.ended) == row.acted)
  }
}
