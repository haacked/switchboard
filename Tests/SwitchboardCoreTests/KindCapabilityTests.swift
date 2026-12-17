import Testing

@testable import SwitchboardCore

/// A behavior that a session's kind decides, with the kinds that answer true. The holders are written out as data,
/// so a changed switch in `SessionKind` fails this test.
enum KindCapability: String, CaseIterable, Sendable {
  case handsWaitsToOperator, mayArmActions, getsChildDigest, tracksContextSize, recordsSpawnedChildren
  case hasConversationFields, addsScriptSchedulesDirectly, receivesOperatorItems, mayRequestMCPServers
  case spansAllProjects, listedBySbLs, isPermanent, offersAccountAndServers

  var holders: Set<SessionKind> {
    switch self {
    case .handsWaitsToOperator, .tracksContextSize, .recordsSpawnedChildren, .mayRequestMCPServers:
      [.manager, .operatorChat]
    case .addsScriptSchedulesDirectly, .receivesOperatorItems: [.manager]
    case .mayArmActions, .spansAllProjects: [.manager, .operator, .operatorChat]
    case .getsChildDigest, .listedBySbLs: [.work, .manager, .chat]
    case .hasConversationFields: [.manager, .chat, .operatorChat]
    case .isPermanent: [.operatorChat]
    case .offersAccountAndServers: [.work, .manager, .chat, .operator]
    }
  }

  func answer(_ kind: SessionKind) -> Bool {
    switch self {
    case .handsWaitsToOperator: kind.handsWaitsToOperator
    case .mayArmActions: kind.mayArmActions
    case .getsChildDigest: kind.getsChildDigest
    case .tracksContextSize: kind.tracksContextSize
    case .recordsSpawnedChildren: kind.recordsSpawnedChildren
    case .hasConversationFields: kind.hasConversationFields
    case .addsScriptSchedulesDirectly: kind.addsScriptSchedulesDirectly
    case .receivesOperatorItems: kind.receivesOperatorItems
    case .mayRequestMCPServers: kind.mayRequestMCPServers
    case .spansAllProjects: kind.spansAllProjects
    case .listedBySbLs: kind.listedBySbLs
    case .isPermanent: kind.isPermanent
    case .offersAccountAndServers: kind.offersAccountAndServers
    }
  }
}

struct CapabilityRow: CustomTestStringConvertible, Sendable {
  var kind: SessionKind
  var capability: KindCapability
  var testDescription: String { "\(kind.rawValue), \(capability.rawValue)" }
}

/// One row for each kind and capability. `everyKind` stops compiling when a kind is added, and the switches above stop
/// compiling when a capability is added.
let kindCapabilityTable = KindCapability.allCases.flatMap { capability in
  everyKind.map { CapabilityRow(kind: $0, capability: capability) }
}

@Suite struct KindCapabilityTests {
  @Test(arguments: kindCapabilityTable)
  func eachKindGivesTheTablesAnswer(_ row: CapabilityRow) {
    #expect(row.capability.answer(row.kind) == row.capability.holders.contains(row.kind))
  }
}
