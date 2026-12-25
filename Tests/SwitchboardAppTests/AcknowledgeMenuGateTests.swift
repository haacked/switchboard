import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// Session > Acknowledge moves the Inbox to the next item, which replaces the view that owns a sheet.
@MainActor
@Suite struct AcknowledgeMenuGate {
  enum Target: String, CaseIterable, Sendable {
    case none, inboxItem, acknowledged, working

    var summary: SessionSummary? {
      switch self {
      case .none: return nil
      case .inboxItem: return needsItem("a")
      case .acknowledged:
        var s = needsItem("a", state: .waiting)
        s.acknowledged = true
        return s
      case .working:
        var s = needsItem("a", state: .working)
        s.triage = nil
        return s
      }
    }
    var canAcknowledge: Bool { self == .inboxItem || self == .acknowledged }
  }

  struct Row: Sendable, CustomTestStringConvertible {
    var target: Target
    /// Whether the session is selected. Otherwise it is the Inbox's current item.
    var selected: Bool
    var presentingSheet: Bool
    var mainWindowHasSheet: Bool
    var expected: Bool { target.canAcknowledge && !presentingSheet && !mainWindowHasSheet }
    var testDescription: String {
      "\(target.rawValue), \(selected ? "selected" : "in the Inbox"), presentingSheet \(presentingSheet), "
        + "mainWindowHasSheet \(mainWindowHasSheet)"
    }
  }

  nonisolated static let rows: [Row] = Target.allCases.flatMap { target in
    (target == .none ? [false] : [false, true]).flatMap { selected in
      [false, true].flatMap { presenting in
        [false, true].map { attached in
          Row(target: target, selected: selected, presentingSheet: presenting, mainWindowHasSheet: attached)
        }
      }
    }
  }

  @Test(arguments: rows)
  func theMenuItemIsOnOnlyWithoutASheet(_ row: Row) throws {
    let model = appliedModel([row.target.summary].compactMap { $0 })
    if row.selected { model.selection = "a" } else if row.target != .none { model.inboxFocus = "a" }
    try #require(model.acknowledgeTarget?.id == (row.target == .none ? nil : "a"))
    try #require((model.acknowledgeTarget?.canAcknowledge == true) == row.target.canAcknowledge)
    if row.presentingSheet { model.openNewSession() }
    model.mainWindowHasSheet = row.mainWindowHasSheet

    #expect(model.canAcknowledgeFromMenu == row.expected)
  }
}
