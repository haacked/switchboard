import SwiftUI
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A work session in group `g1`, which sbd names `name`.
private func namedGroupSession(_ name: String?) -> SessionSummary {
  var s = needsItem("work")
  s.group = "g1"
  s.groupName = name
  return s
}

@Suite struct SessionProjectName {
  @Test func groupedWorkSessionShowsItsGroupName() {
    #expect(SessionInfo(session: namedGroupSession("Billing")).projectName == "Billing")
  }

  @Test func ungroupedSessionShowsNoGroup() {
    #expect(SessionInfo(session: needsItem("work")).projectName == nil)
  }

  /// A chat, the Manager, and the operator show no project even if a later sbd change sends them a group name.
  @Test(arguments: [SessionKind.chat, .manager, .operator])
  func nonWorkSessionWithAGroupNameShowsNoGroup(_ kind: SessionKind) throws {
    var s = try #require(everyKind.first { $0.kind == kind })
    s.group = "g1"
    s.groupName = "Billing"

    #expect(SessionInfo(session: s).projectName == nil)
  }

  @Test func groupSetWithoutANameShowsNoGroup() {
    #expect(SessionInfo(session: namedGroupSession(nil)).projectName == nil)
  }

  @Test func emptyGroupNameShowsNoGroup() {
    #expect(SessionInfo(session: namedGroupSession("")).projectName == nil)
  }
}
