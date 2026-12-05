import Foundation
import Testing

@testable import SwitchboardCore

private let name = "devbox-tester-feat-x"
private let recordId = "0b8e7f52-3d4c-4f0a-9d7e-1f2a3b4c5d6e"

/// The record of a box that sbd created for the session and never saw run.
private func record(id: String? = recordId, ran: Bool = false) -> BoxRecord {
  BoxRecord(workspace: name, id: id, ran: ran, failures: 1, firstFailureAt: 1_000, deletedAt: nil)
}

/// One element of `coder list -o json`. A failed creation's build 1 is the default.
private func element(
  name: String = name, id: String = recordId, build: Int = 1, status: String = "failed", transition: String = "start",
  agents: [JSON] = []
) -> JSON {
  var resources: [JSON] = [["type": "aws_ebs_volume", "name": "home"]]
  if !agents.isEmpty { resources.append(["type": "aws_instance", "name": "dev", "agents": .array(agents)]) }
  return [
    "id": .string(id), "name": .string(name), "owner_name": "tester",
    "latest_build": [
      "build_number": .number(Double(build)), "transition": .string(transition), "status": .string(status),
      "job": ["status": .string(status == "failed" ? "failed" : "succeeded")], "resources": .array(resources),
    ],
  ]
}

private func listed(_ elements: JSON...) throws -> [CoderWorkspace] {
  try CoderWorkspace.parse(Data(JSON.array(elements).text.utf8))
}

private let connected: JSON = ["id": "ag-1", "name": "main", "status": "connected", "lifecycle_state": "ready"]
private let disconnected: JSON = ["id": "ag-1", "name": "main", "status": "disconnected", "lifecycle_state": "off"]

/// A list of `coder list` that breaks one condition of the rule, with what it shows.
struct FailedDeleteCase: CustomTestStringConvertible, Sendable {
  var label: String
  var list: [JSON]

  var testDescription: String { label }
}

private let listsThatRefuse: [FailedDeleteCase] = [
  FailedDeleteCase(label: "the name with another id", list: [element(id: "another-id")]),
  FailedDeleteCase(label: "the id under another name", list: [element(name: "devbox-tester-other")]),
  FailedDeleteCase(label: "running", list: [element(status: "running", agents: [connected])]),
  FailedDeleteCase(label: "running with no agent", list: [element(status: "running")]),
  FailedDeleteCase(label: "stopped", list: [element(status: "stopped", transition: "stop")]),
  FailedDeleteCase(label: "starting", list: [element(status: "starting")]),
  FailedDeleteCase(label: "canceled at build 1", list: [element(status: "canceled")]),
  FailedDeleteCase(label: "build 2 failed", list: [element(build: 2)]),
  FailedDeleteCase(label: "build 3 failed", list: [element(build: 3)]),
  FailedDeleteCase(label: "an agent present", list: [element(agents: [connected])]),
  FailedDeleteCase(label: "a disconnected agent present", list: [element(agents: [disconnected])]),
  FailedDeleteCase(label: "transition stop", list: [element(transition: "stop")]),
  FailedDeleteCase(label: "transition delete", list: [element(transition: "delete")]),
]

/// D12's rule for deleting a per-session workspace that failed at its creation, without the lossless checks.
@Suite struct FailedBoxDeleteRuleTests {
  private func refusal(_ record: BoxRecord, _ list: [CoderWorkspace], hogliRunning: Bool = false) -> String? {
    FailedBoxDelete.refusal(record: record, listed: list, hogliRunning: hogliRunning)
  }

  @Test func allowsBuild1FailedOnAStartWithNoAgentAndTheRecordsId() throws {
    #expect(refusal(record(), try listed(element())) == nil)
  }

  @Test func allowsItAmongOtherWorkspaces() throws {
    let list = try listed(
      element(name: "devbox-tester", id: "w-default", build: 14, status: "running", agents: [connected]), element(),
      element(name: "devbox-tester-api", id: "w-api", build: 3, status: "stopped", transition: "stop"))

    #expect(refusal(record(), list) == nil)
  }

  @Test func refusesARecordWithNoId() throws {
    #expect(refusal(record(id: nil), try listed(element())) != nil)
  }

  @Test func refusesAWorkspaceWhoseIdDiffersFromTheRecords() throws {
    #expect(refusal(record(id: "another-id"), try listed(element())) != nil)
  }

  @Test func refusesAfterSbdSawItRun() throws {
    #expect(refusal(record(ran: true), try listed(element())) != nil)
  }

  @Test func refusesWhileHogliRuns() throws {
    #expect(refusal(record(), try listed(element()), hogliRunning: true) != nil)
  }

  @Test(arguments: listsThatRefuse)
  func refusesAListingThatDoesNotShowANewFailedBuild(_ c: FailedDeleteCase) throws {
    #expect(refusal(record(), try CoderWorkspace.parse(Data(JSON.array(c.list).text.utf8))) != nil)
  }

  @Test func refusesEachConditionWithItsOwnText() throws {
    let refusals = [
      refusal(record(id: nil), try listed(element())),
      refusal(record(id: "another-id"), try listed(element())),
      refusal(record(ran: true), try listed(element())),
      refusal(record(), try listed(element()), hogliRunning: true),
      refusal(record(), try listed(element(status: "running"))),
      refusal(record(), try listed(element(build: 2))),
      refusal(record(), try listed(element(agents: [connected]))),
      refusal(record(), try listed(element(transition: "stop"))),
    ]

    #expect(refusals.allSatisfy { $0 != nil }, "\(refusals)")
    #expect(Set(refusals.compactMap { $0 }).count == refusals.count, "\(refusals)")
  }

  /// A workspace that `coder list` doesn't list is already gone, so sbd clears the record's id instead of refusing.
  @Test func aMissingListingIsNotARefusal() throws {
    #expect(refusal(record(), []) == nil)
    #expect(refusal(record(), try listed(element(name: "devbox-tester-other", id: "w-other"))) == nil)
  }
}
