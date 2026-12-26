import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

private let docsRow = "| 2 | Docs | Not started |"
private let runbookRow = "| 2 | Runbook | Not started |"

/// A `plan-followup` names the item that the user clicked, and a plan edit can put another item under the row's ref.
@Suite struct PlanFollowupItemTests {
  /// Runs `body` with a plan whose row 2 is Docs.
  private static func withPlan(_ body: (Service) throws -> Void) throws {
    try withService { service, _ in
      service.queue.sync {
        service.groups["g"] = SessionGroup(id: "g", name: "Flags", created: 0)
        service.plans["p1"] = PlanDocument(
          id: "p1", source: PlanSource(kind: .file, path: "/tmp/plan.md"), group: "g", attached: 0)
      }
      setRow(service, docsRow)
      try body(service)
    }
  }

  private static func setRow(_ service: Service, _ row: String) {
    let text = """
      | # | Item | Status |
      | --- | --- | --- |
      | 1 | Breaker counts | Not started |
      \(row)
      """
    service.queue.sync { service.plans["p1"]?.update(from: text, now: 1) }
  }

  private static func followUp(_ service: Service, row: String, item: JSON?) -> Response {
    var args: [String: JSON] = ["plan": "p1", "row": .string(row)]
    if let item { args["item"] = item }
    return service.handleOnLargeStack(Request(op: "plan-followup", args: .object(args)))
  }

  private static func prompts(_ service: Service) -> [String] {
    service.queue.sync { service.entries.values.compactMap { $0.session.followup?.prompt } }
  }

  private static func expectChanged(_ response: Response) {
    #expect(!response.ok)
    #expect(response.error?.contains("Look again") == true, "\(response.error ?? "made a follow-up")")
  }

  @Test(arguments: ["2", "#2"])
  func aNumberThatNamesAnotherItemIsRefused(_ ref: String) throws {
    try Self.withPlan { service in
      Self.setRow(service, runbookRow)

      let response = Self.followUp(service, row: ref, item: "Docs")

      Self.expectChanged(response)
      #expect(Self.prompts(service) == [])
    }
  }

  @Test func anItemThatIsNowThePrefixOfAnotherIsRefused() throws {
    try Self.withPlan { service in
      Self.setRow(service, "| 2 | Docs site | Not started |")

      let response = Self.followUp(service, row: "Docs", item: "Docs")

      Self.expectChanged(response)
      #expect(Self.prompts(service) == [])
    }
  }

  @Test func anItemThatDiffersOnlyByCaseIsRefused() throws {
    try Self.withPlan { service in
      Self.setRow(service, "| 2 | DOCS | Not started |")

      let response = Self.followUp(service, row: "Docs", item: "Docs")

      Self.expectChanged(response)
      #expect(Self.prompts(service) == [])
    }
  }

  /// The row's own refusal would describe an item that the user did not click.
  @Test(arguments: [
    Named("links a PR", "| 2 | [Runbook](https://github.com/acme/widgets/pull/42) | Not started |"),
    Named("is in progress", "| 2 | Runbook | In progress (https://github.com/acme/widgets/pull/42) |"),
    Named("has no item", "| 2 | | In review (https://github.com/acme/widgets/pull/42) |"),
  ])
  func aReplacedRowThatTakesNoFollowupIsReportedAsChanged(_ row: Named<String>) throws {
    try Self.withPlan { service in
      Self.setRow(service, row.value)

      let response = Self.followUp(service, row: "2", item: "Docs")

      Self.expectChanged(response)
      #expect(Self.prompts(service) == [])
    }
  }

  @Test func aReplacedRowThatHasAFollowupIsReportedAsChanged() throws {
    try Self.withPlan { service in
      Self.setRow(service, runbookRow)
      let made = Self.followUp(service, row: "2", item: nil)
      try #require(made.ok, "\(made.error ?? "")")

      let response = Self.followUp(service, row: "2", item: "Docs")

      Self.expectChanged(response)
      #expect(Self.prompts(service) == ["Runbook"])
    }
  }

  @Test(arguments: [
    Named<JSON>("null", .null), Named<JSON>("a number", 2), Named<JSON>("a list", ["Docs"]),
    Named<JSON>("an object", ["item": "Docs"]),
  ])
  func anItemThatIsNotAStringIsRefused(_ item: Named<JSON>) throws {
    try Self.withPlan { service in
      let response = Self.followUp(service, row: "2", item: item.value)

      #expect(!response.ok)
      #expect(response.error?.contains("item must be") == true, "\(response.error ?? "made a follow-up")")
      #expect(Self.prompts(service) == [])
    }
  }

  @Test(arguments: ["2", "#2", "Docs", "docs", "Do", docsRow])
  func aMatchingItemMakesOneFollowup(_ ref: String) throws {
    try Self.withPlan { service in
      let response = Self.followUp(service, row: ref, item: "Docs")

      #expect(response.ok, "\(response.error ?? "")")
      #expect(Self.prompts(service) == ["Docs"])
    }
  }

  @Test func anOlderClientThatSendsNoItemFollowsUpOnWhatTheNumberNamesNow() throws {
    try Self.withPlan { service in
      Self.setRow(service, runbookRow)

      let response = Self.followUp(service, row: "2", item: nil)

      #expect(response.ok, "\(response.error ?? "")")
      #expect(Self.prompts(service) == ["Runbook"])
    }
  }
}
