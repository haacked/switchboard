import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// Only the user takes over a report's claim. A client that runs below a
/// session's pane needs a live pane, so IntegrationTests/SelfDrivingTests covers those callers.
@Suite struct SelfDrivingTakeoverCallerTests {
  private let takeover: JSON = [
    "id": "0a1b2c3d-0000-4000-8000-000000000001", "takeoverClaimId": "9f000000-0000-4000-8000-0000000000aa",
  ]

  /// sbd's own code never takes over for the user. The service has no self-driving reader, so the refusal comes
  /// before any step that needs PostHog.
  @Test(arguments: [Caller.inProcess, .client(pid: nil)])
  func aTakeoverFromSbdOrAnUnknownProcessIsRefused(_ caller: Caller) throws {
    try withService { service, _ in
      let response = service.handleOnLargeStack(Request(op: "selfdriving-start", args: takeover), caller: caller)

      #expect(!response.ok)
      #expect(
        response.error?.contains("only you can take over a report's claim") == true,
        "\(String(describing: response.error))")
    }
  }

  /// A start without a takeover needs no check of who sent it.
  @Test func aStartWithoutATakeoverIsNotCheckedForTheCaller() throws {
    try withService { service, _ in
      let response = service.handleOnLargeStack(
        Request(op: "selfdriving-start", args: ["id": "0a1b2c3d-0000-4000-8000-000000000001"]), caller: .inProcess)

      #expect(
        response.error?.contains("self-driving reader hasn't started") == true, "\(String(describing: response.error))")
    }
  }
}
