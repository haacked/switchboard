import Foundation
import Testing

@testable import SwitchboardCore

/// A row of an owner check's table. `owner` and `approval` are the cells' Markdown.
struct OwnerRow: Sendable {
  var owner: String
  var approval: String
  var why: String

  init(cell owner: String, _ approval: String, why: String = "`owners.yaml` marks `lib/a.swift`.") {
    self.owner = owner
    self.approval = approval
    self.why = why
  }

  init(_ owner: String, _ approval: String = "Required, waiting", why: String = "`owners.yaml` marks `lib/a.swift`.") {
    self.init(cell: "`\(owner)`", approval, why: why)
  }
}

let ownerHeader = "| Owner | Approval | Why |\n| --- | --- | --- |\n"

/// An owner check's summary: a sentence, the table, and a sentence.
func ownerSummary(_ rows: [OwnerRow], header: String = ownerHeader) -> String {
  let lines = rows.map { "| \($0.owner) | \($0.approval) | \($0.why) |\n" }.joined()
  return "Some owners must approve.\n\n\(header)\(lines)\nThe check passes once every required owner approves."
}

/// Each group as "@a or @b: waiting" in lowercase, sorted, so that neither the order nor the case counts.
func ownerLines(_ groups: [CodeOwnerGroup]?) -> [String]? {
  groups?.map { group in
    let owners = group.owners.map { $0.lowercased() }.sorted().joined(separator: " or ")
    return "\(owners): \(group.approved ? "approved" : "waiting")"
  }.sorted()
}

@Suite struct OwnerCheckTests {
  struct Report: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var title: String
    var summary: String
    /// `ownerLines` of the groups, or nil when the report is refused.
    var groups: [String]?

    init(_ description: String, title: String, summary: String, groups: [String]? = nil) {
      testDescription = description
      self.title = title
      self.summary = summary
      self.groups = groups
    }

    init(_ description: String, title: String, _ rows: [OwnerRow], groups: [String]? = nil) {
      self.init(description, title: title, summary: ownerSummary(rows), groups: groups)
    }
  }

  static let platformTitle = "Needs approval from @acme/platform (required in owners.yaml)"
  static let platform = OwnerRow("@acme/platform")
  static let fourOwners = ["@acme/api", "@acme/billing", "@acme/core", "@acme/data"].map { OwnerRow($0) }

  // MARK: Accepted

  static let accepted: [Report] = [
    Report("one team", title: platformTitle, [platform], groups: ["@acme/platform: waiting"]),
    Report(
      "one login, with no suffix", title: "Needs approval from @alice", [OwnerRow("@alice")],
      groups: ["@alice: waiting"]),
    Report(
      "two owners, some required", title: "Needs approval from @acme/data and @alice (some required in owners.yaml)",
      [OwnerRow("@acme/data"), OwnerRow("@alice")], groups: ["@acme/data: waiting", "@alice: waiting"]),
    Report(
      "three owners",
      title: "Needs approval from @acme/api, @acme/billing and @acme/core (required in owners.yaml)",
      Array(fourOwners.prefix(3)), groups: ["@acme/api: waiting", "@acme/billing: waiting", "@acme/core: waiting"]),
    Report(
      "four owners, of which the title names three",
      title: "Needs approval from @acme/api, @acme/billing, @acme/core and 1 more (required in owners.yaml)",
      fourOwners,
      groups: ["@acme/api: waiting", "@acme/billing: waiting", "@acme/core: waiting", "@acme/data: waiting"]),
    Report(
      "an owner that is not required", title: platformTitle, [OwnerRow("@acme/data", "Not required"), platform],
      groups: ["@acme/platform: waiting"]),
    Report(
      "an owner that approved", title: platformTitle,
      [OwnerRow("@acme/data", "Required, approved by `@bob`"), platform],
      groups: ["@acme/data: approved", "@acme/platform: waiting"]),
    Report(
      "an owner that needs two approvals", title: platformTitle,
      [OwnerRow("@acme/platform", "Required, waiting for 2 approvals")], groups: ["@acme/platform: waiting"]),
    Report(
      "an owner with one of two approvals", title: platformTitle,
      [OwnerRow("@acme/platform", "Required, approved by `@bob` (1 of 2)")], groups: ["@acme/platform: waiting"]),
    Report(
      "an owner that people and the author approved", title: platformTitle,
      [OwnerRow("@acme/data", "Required, approved by `@bob`, `@helper[bot]`, the author"), platform],
      groups: ["@acme/data: approved", "@acme/platform: waiting"]),
    Report(
      "an owner that asked for changes", title: "@acme/platform requested changes",
      [OwnerRow("@acme/platform", "Required, changes requested by `@bob`")], groups: ["@acme/platform: waiting"]),
    Report(
      "an owner that asked for changes beside one that waits", title: "@acme/platform requested changes",
      [OwnerRow("@acme/data"), OwnerRow("@acme/platform", "Required, changes requested by `@bob`")],
      groups: ["@acme/data: waiting", "@acme/platform: waiting"]),
    Report(
      "a Why cell with a pipe and another owner", title: platformTitle,
      [OwnerRow("@acme/platform", why: "Marks `a | b` for `@acme/data` | Required, waiting")],
      groups: ["@acme/platform: waiting"]),
    Report(
      "a Why cell with a pipe and a line separator, before an owner that waits", title: "@acme/data requested changes",
      [
        OwnerRow(
          "@acme/data", "Required, changes requested by `@bob`", why: "Owns the sensitive path `a|b\u{2028}c`."),
        platform,
      ],
      groups: ["@acme/data: waiting", "@acme/platform: waiting"]),
    Report(
      "a later table", title: platformTitle,
      summary: ownerSummary([platform])
        + "\n\n| Path | Reason |\n| --- | --- |\n| `@acme/data` | Required, waiting |\n",
      groups: ["@acme/platform: waiting"]),
  ]

  @Test(arguments: OwnerCheckTests.accepted)
  func aReportWhoseTitleMatchesItsTableGivesItsRequiredOwners(_ report: Report) {
    #expect(ownerLines(OwnerCheck.groups(title: report.title, summary: report.summary)) == report.groups)
  }

  // MARK: Refused

  /// The title and the table of a report that names `owner`, so that only the owner's form can refuse it.
  static func owner(_ owner: String) -> Report {
    Report("the owner \(owner)", title: "Needs approval from \(owner) (required in owners.yaml)", [OwnerRow(owner)])
  }

  static func cell(_ cell: String) -> Report {
    Report("the owner cell \(cell)", title: platformTitle, [OwnerRow(cell: cell, "Required, waiting")])
  }

  static func approval(_ approval: String) -> Report {
    Report(
      "the approval \"\(approval)\" beside a row that waits", title: platformTitle,
      [platform, OwnerRow("@acme/data", approval)])
  }

  static func title(_ title: String, _ rows: [OwnerRow] = [platform]) -> Report {
    Report("the title \"\(title)\"", title: title, rows)
  }

  static func header(_ description: String, _ header: String) -> Report {
    Report(description, title: platformTitle, summary: ownerSummary([platform], header: header))
  }

  static let refusedTitles: [Report] = [
    title(""),
    title("Cannot check the required approvals: the request timed out"),
    title("Needs approval from a person other than the author"),
    title("Approved by @acme/platform"),
    title("Needs approval from @acme/platform (required in another file)"),
    title("Needs approval from @acme/platform (required in owners.yaml) soon"),
    title("Needs approval from @acme/platform or somebody"),
  ]

  static let refusedOwners: [Report] =
    ["acme/platform", "@acme/", "@/platform", "@acme/platform/api", "@acme/plat form", "@"].map { owner($0) }

  static let refusedCells: [Report] = [
    "@acme/platform", "", "`@acme/platform` (lead)", "`@acme/platform` `@acme/data`",
    "[`@acme/platform`](https://example.com)",
  ].map { cell($0) }

  static let refusedApprovals: [Report] =
    [
      "", "Optional", "Required", "Required, skipped", "required, waiting", "Not required, waiting",
      "Required, waiting for some approvals", "Required, approved by @bob", "Required, approved by `@bob` (2 of 2)",
      "Required, approved by `@bob` (soon)", "Required, changes requested by nobody",
    ]
    .map { approval($0) }

  static let refusedTables: [Report] = [
    Report("an empty summary", title: platformTitle, summary: ""),
    Report(
      "a summary that was cut", title: platformTitle,
      summary: ownerSummary([platform]) + "\n\nThe rest of this summary was cut."),
    Report(
      "two tables of owners", title: platformTitle,
      summary: ownerSummary([platform]) + "\n" + ownerSummary([platform])),
    Report("a table without rows", title: platformTitle, []),
    Report("a row without a table", title: platformTitle, summary: "| `@acme/platform` | Required, waiting | Why |"),
    header("another column name", "| Team | Approval | Why |\n| --- | --- | --- |\n"),
    header("the columns in another order", "| Approval | Owner | Why |\n| --- | --- | --- |\n"),
    header("one more column", "| Owner | Approval | Count | Why |\n| --- | --- | --- | --- |\n"),
    header("a blank line before the first row", ownerHeader + "\n"),
    Report(
      "the title's second owner after a blank line", title: "Needs approval from @acme/data and @acme/platform",
      summary: ownerHeader + "| `@acme/data` | Required, waiting | Why |\n\n"
        + "| `@acme/platform` | Required, waiting | Why |\n"),
  ]

  static let disagreements: [Report] = [
    Report(
      "a title owner that the table lacks", title: "Needs approval from @acme/data and @acme/platform", [platform]),
    Report("a waiting owner that the title lacks", title: platformTitle, [OwnerRow("@acme/data"), platform]),
    Report("another owner in the title", title: platformTitle, [OwnerRow("@acme/data")]),
    Report(
      "a title owner that is not required", title: "Needs approval from @acme/data and @acme/platform",
      [OwnerRow("@acme/data", "Not required"), platform]),
    Report(
      "a title owner that approved", title: platformTitle, [OwnerRow("@acme/platform", "Required, approved by `@bob`")]),
    Report("only owners that are not required", title: platformTitle, [OwnerRow("@acme/platform", "Not required")]),
    Report(
      "a higher count of other owners", title: "Needs approval from @acme/api, @acme/billing, @acme/core and 2 more",
      fourOwners),
    Report(
      "a count of other owners that the table lacks",
      title: "Needs approval from @acme/api, @acme/billing, @acme/core and 1 more", Array(fourOwners.prefix(3))),
    Report(
      "four owners and no count", title: "Needs approval from @acme/api, @acme/billing and @acme/core", fourOwners),
    Report(
      "a requested change that the title lacks", title: platformTitle,
      [platform, OwnerRow("@acme/data", "Required, changes requested by `@bob`")]),
    Report(
      "a title of a requested change that the table lacks", title: "@acme/platform requested changes", [platform]),
    Report(
      "a title of another owner's requested change", title: "@acme/data requested changes",
      [OwnerRow("@acme/data"), OwnerRow("@acme/platform", "Required, changes requested by `@bob`")]),
  ]

  static let refused: [Report] = [
    refusedTitles, refusedOwners, refusedCells, refusedApprovals, refusedTables, disagreements,
  ].flatMap { $0 }

  @Test(arguments: OwnerCheckTests.refused)
  func aReportThatIsNotUnderstoodInFullGivesNoOwners(_ report: Report) {
    #expect(ownerLines(OwnerCheck.groups(title: report.title, summary: report.summary)) == nil)
  }
}
