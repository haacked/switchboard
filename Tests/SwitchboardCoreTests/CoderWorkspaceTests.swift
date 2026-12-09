import Foundation
import Testing

@testable import SwitchboardCore

/// `coder list -o json` for one user, scrubbed, with a running box, a stopped one, and one whose start failed. Coder
/// lists a stopped box's volume as a resource with no agents.
private let listed = #"""
  [
    {
      "id": "0b8e7f52-3d4c-4f0a-9d7e-1f2a3b4c5d6e",
      "created_at": "2026-11-20T17:02:11.412Z",
      "updated_at": "2026-12-02T09:14:03.120Z",
      "owner_id": "5f0c2a1e-7b6d-4c3e-8a9f-0e1d2c3b4a59",
      "owner_name": "tester",
      "organization_name": "coder",
      "template_name": "devbox",
      "template_display_name": "Devbox",
      "name": "devbox-tester",
      "outdated": false,
      "autostart_schedule": null,
      "ttl_ms": 3600000,
      "last_used_at": "2026-12-02T09:13:58.004Z",
      "health": {"healthy": true, "failing_agents": []},
      "latest_build": {
        "id": "7c2d9e10-0a1b-4c2d-8e3f-4a5b6c7d8e9f",
        "build_number": 14,
        "transition": "start",
        "reason": "initiator",
        "status": "running",
        "deadline": "2026-12-02T10:14:03.120Z",
        "daily_cost": 0,
        "job": {"id": "a1b2c3d4-0000-4000-8000-000000000001", "status": "succeeded", "error": ""},
        "resources": [
          {"id": "r-1", "type": "aws_ebs_volume", "name": "home", "workspace_transition": "start", "hide": true},
          {
            "id": "r-2",
            "type": "aws_instance",
            "name": "dev",
            "workspace_transition": "start",
            "agents": [
              {
                "id": "ag-1",
                "name": "main",
                "status": "connected",
                "lifecycle_state": "ready",
                "operating_system": "linux",
                "architecture": "amd64"
              }
            ]
          }
        ]
      }
    },
    {
      "id": "1c9f8063-4e5d-4a1b-8e8f-2a3b4c5d6e7f",
      "owner_name": "tester",
      "template_name": "devbox",
      "name": "devbox-tester-api-eu",
      "outdated": true,
      "latest_build": {
        "build_number": 3,
        "transition": "stop",
        "status": "stopped",
        "job": {"status": "succeeded"},
        "resources": [
          {"id": "r-3", "type": "aws_ebs_volume", "name": "home", "workspace_transition": "stop"}
        ]
      }
    },
    {
      "id": "2da09174-5f6e-4b2c-9f90-3b4c5d6e7f80",
      "owner_name": "tester",
      "template_name": "devbox",
      "name": "devbox-tester-feat-x",
      "latest_build": {
        "build_number": 1,
        "transition": "start",
        "status": "failed",
        "job": {"status": "failed", "error": "VcpuLimitExceeded"},
        "resources": []
      }
    }
  ]
  """#

/// A list that `parse` must refuse.
struct BrokenList: CustomTestStringConvertible, Sendable {
  var label: String
  var text: String

  var testDescription: String { label }
}

private let goodElement =
  #"{"id": "w-1", "name": "devbox-tester", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": []}}"#

@Suite struct CoderWorkspaceTests {
  private func parsed() throws -> [String: CoderWorkspace] {
    let workspaces = try CoderWorkspace.parse(Data(listed.utf8))
    return Dictionary(uniqueKeysWithValues: workspaces.map { ($0.name, $0) })
  }

  @Test func parsesEveryWorkspaceInTheListInOrder() throws {
    let workspaces = try CoderWorkspace.parse(Data(listed.utf8))

    #expect(workspaces.map(\.name) == ["devbox-tester", "devbox-tester-api-eu", "devbox-tester-feat-x"])
  }

  @Test func parsesARunningBoxWithItsAgent() throws {
    let running = try #require(try parsed()["devbox-tester"])

    #expect(running.id == "0b8e7f52-3d4c-4f0a-9d7e-1f2a3b4c5d6e")
    #expect(running.owner == "tester")
    #expect(running.status == "running")
    #expect(running.transition == "start")
    #expect(running.buildNumber == 14)
    #expect(running.agents.count == 1)
  }

  @Test func parsesAStoppedBoxWithNoAgent() throws {
    let stopped = try #require(try parsed()["devbox-tester-api-eu"])

    #expect(stopped.id == "1c9f8063-4e5d-4a1b-8e8f-2a3b4c5d6e7f")
    #expect(stopped.status == "stopped")
    #expect(stopped.transition == "stop")
    #expect(stopped.buildNumber == 3)
    #expect(stopped.agents.isEmpty)
  }

  @Test func parsesABoxWhoseFirstBuildFailed() throws {
    let failed = try #require(try parsed()["devbox-tester-feat-x"])

    #expect(failed.status == "failed")
    #expect(failed.transition == "start")
    #expect(failed.buildNumber == 1)
    #expect(failed.agents.isEmpty)
  }

  @Test func countsTheAgentsOfEveryResource() throws {
    let text = #"""
      [{"id": "w-1", "name": "devbox-tester", "owner_name": "tester",
        "latest_build": {"build_number": 2, "transition": "start", "status": "running", "job": {"status": "succeeded"},
          "resources": [
            {"name": "a", "agents": [{"id": "ag-1", "name": "main", "status": "connected"}]},
            {"name": "home"},
            {"name": "b", "agents": [{"id": "ag-2", "name": "side", "status": "connecting"}]}]}}]
      """#

    let workspace = try #require(try CoderWorkspace.parse(Data(text.utf8)).first)

    #expect(workspace.agents.count == 2)
  }

  @Test func parsesAnEmptyListAsNoWorkspaces() throws {
    #expect(try CoderWorkspace.parse(Data("[]".utf8)).isEmpty)
  }

  @Test func parsesAWorkspaceWhoseBuildListsNoResourcesKey() throws {
    let text =
      #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 2, "transition": "stop", "status": "stopping", "job": {"status": "running"}}}]"#

    let workspace = try #require(try CoderWorkspace.parse(Data(text.utf8)).first)

    #expect(workspace.status == "stopping")
    #expect(workspace.agents.isEmpty)
  }

  /// Coder writes null for a list that it has no items for.
  @Test func parsesNullResourcesAndNullAgentsAsNoAgents() throws {
    let text =
      #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": null}}]"#
    let agents =
      #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": [{"name": "dev", "agents": null}]}}]"#

    #expect(try CoderWorkspace.parse(Data(text.utf8)).first?.agents.isEmpty == true)
    #expect(try CoderWorkspace.parse(Data(agents.utf8)).first?.agents.isEmpty == true)
  }

  @Test(arguments: [
    BrokenList(label: "an object", text: #"{"workspaces": []}"#),
    BrokenList(label: "a string", text: #""devbox-tester""#),
    BrokenList(label: "null", text: "null"),
    BrokenList(label: "text that is not JSON", text: "<html>502 Bad Gateway</html>"),
    BrokenList(label: "no output", text: ""),
    BrokenList(label: "an element that is not an object", text: "[\(goodElement), 5]"),
    BrokenList(label: "a missing latest_build", text: #"[{"id": "w-1", "name": "b", "owner_name": "tester"}]"#),
    BrokenList(
      label: "a latest_build that is not an object",
      text: #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": "running"}]"#),
    BrokenList(
      label: "a build number that is a string",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": "1", "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": []}}]"#
    ),
    BrokenList(
      label: "a build number that is not whole",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1.5, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": []}}]"#
    ),
    BrokenList(
      label: "a missing build number",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": []}}]"#
    ),
    BrokenList(
      label: "a missing status",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "job": {"status": "succeeded"}, "resources": []}}]"#
    ),
    BrokenList(
      label: "a missing transition",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "status": "running", "job": {"status": "succeeded"}, "resources": []}}]"#
    ),
    BrokenList(
      label: "a missing name",
      text:
        #"[{"id": "w-1", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": []}}]"#
    ),
    BrokenList(
      label: "a missing id",
      text:
        #"[{"name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": []}}]"#
    ),
    BrokenList(
      label: "a missing owner",
      text:
        #"[{"id": "w-1", "name": "b", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": []}}]"#
    ),
    BrokenList(
      label: "resources that are a string",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": "none"}}]"#
    ),
    BrokenList(
      label: "a resource that is not an object",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": ["dev"]}}]"#
    ),
    BrokenList(
      label: "agents that are a string",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": [{"name": "dev", "agents": "main"}]}}]"#
    ),
    BrokenList(
      label: "agents that are an object",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": [{"name": "dev", "agents": {"id": "ag-1"}}]}}]"#
    ),
    BrokenList(
      label: "an agent that is null",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": [{"name": "dev", "agents": [null]}]}}]"#
    ),
    BrokenList(
      label: "an agent that is a number",
      text:
        #"[{"id": "w-1", "name": "b", "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": [{"name": "dev", "agents": [5]}]}}]"#
    ),
    BrokenList(
      label: "a name that is a number",
      text:
        #"[{"id": "w-1", "name": 5, "owner_name": "tester", "latest_build": {"build_number": 1, "transition": "start", "status": "running", "job": {"status": "succeeded"}, "resources": []}}]"#
    ),
  ])
  func refusesAListThatIsNotTheShapeOfCoderList(list: BrokenList) {
    #expect(throws: (any Error).self) { try CoderWorkspace.parse(Data(list.text.utf8)) }
  }

  /// One bad element refuses the whole list, so sbd never acts on a partial read of the user's boxes.
  @Test func oneBadElementRefusesTheWholeList() {
    let text = "[\(goodElement), {\"id\": \"w-2\", \"name\": \"c\", \"owner_name\": \"tester\"}]"

    #expect(throws: (any Error).self) { try CoderWorkspace.parse(Data(text.utf8)) }
  }
}
