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
  static let fiveOwners = ["@acme/api", "@acme/billing", "@acme/core", "@acme/data", "@acme/edge"].map { OwnerRow($0) }
  static let fourOwners = Array(fiveOwners.prefix(4))
  static let platformLine = "| `@acme/platform` | Required, waiting | Why |\n"

  /// A report whose table has platform's row and then `text`.
  static func after(_ description: String, _ text: String, groups: [String]? = nil) -> Report {
    Report(
      "after a row, \(description)", title: platformTitle, summary: ownerHeader + platformLine + text, groups: groups)
  }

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
      "five owners, of which the title names three",
      title: "Needs approval from @acme/api, @acme/billing, @acme/core and 2 more", fiveOwners,
      groups: fiveOwners.map { "\($0.owner.dropFirst().dropLast()): waiting" }),
    Report(
      "four owners that asked for changes",
      title: "@acme/api, @acme/billing, @acme/core and 1 more requested changes",
      fourOwners.map { OwnerRow(cell: $0.owner, "Required, changes requested by `@bob`") },
      groups: fourOwners.map { "\($0.owner.dropFirst().dropLast()): waiting" }),
    Report(
      "owners that start with a digit", title: "Needs approval from @9lives/0day and @4d",
      [OwnerRow("@9lives/0day"), OwnerRow("@4d")],
      groups: ["@4d: waiting", "@9lives/0day: waiting"]),
    Report(
      "an owner that needs one approval", title: platformTitle,
      [OwnerRow("@acme/platform", "Required, waiting for 1 approvals")], groups: ["@acme/platform: waiting"]),
    Report(
      "an approver with an underscore", title: platformTitle,
      [OwnerRow("@acme/data", "Required, approved by `@bob_acme`, `@9-lives`"), platform],
      groups: ["@acme/data: approved", "@acme/platform: waiting"]),
    after("the end of the summary", "", groups: ["@acme/platform: waiting"]),
    after(
      "an empty line and text", "\nThe check passes once every required owner approves.",
      groups: ["@acme/platform: waiting"]),
    Report(
      "a last row without a line end", title: platformTitle, summary: ownerHeader + String(platformLine.dropLast()),
      groups: ["@acme/platform: waiting"]),
    Report(
      "lines that end in CRLF", title: platformTitle,
      summary: ownerSummary([platform]).replacingOccurrences(of: "\n", with: "\r\n"),
      groups: ["@acme/platform: waiting"]),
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

  /// A report for each way that the parser could read `approval` on @acme/data's row. Each title matches the table
  /// under one reading, so that only the cell can refuse the report.
  static func approval(_ approval: String) -> [Report] {
    [
      ("waiting", "Needs approval from @acme/platform and @acme/data"),
      ("approved", platformTitle),
      ("a change request", "@acme/data requested changes"),
    ].map { reading, title in
      Report(
        "the approval \"\(approval)\" under the title for \(reading)", title: title,
        [platform, OwnerRow("@acme/data", approval)])
    }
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
    [
      "acme/platform", "@acme/", "@/platform", "@acme/platform/api", "@acme/plat form", "@", "@-", "@_", "@-alice",
      "@_alice", "@acme/-", "@acme/_core", "@-/platform", "@_acme/platform", "@-/-",
    ].map { owner($0) }

  static let refusedCells: [Report] = [
    "@acme/platform", "", "`@acme/platform` (lead)", "`@acme/platform` `@acme/data`",
    "[`@acme/platform`](https://example.com)",
  ].map { cell($0) }

  static let refusedApprovals: [Report] =
    [
      "", "Optional", "Required", "Required, skipped", "required, waiting", "Not required, waiting",
      "Required, waiting for some approvals", "Required, approved by @bob", "Required, approved by `@bob` (2 of 2)",
      "Required, approved by `@bob` (soon)", "Required, changes requested by nobody",
      "Required, waiting for 0 approvals", "Required, waiting for 02 approvals",
      "Required, waiting for 99999999999999999999 approvals",
      "Required, approved by `@bob` (0 of 2)", "Required, approved by `@bob` (3 of 2)",
      "Required, approved by `@bob` (1 of 1)", "Required, approved by `@bob` (01 of 2)",
      "Required, approved by `@bob` (1 of 02)", "Required, approved by `@bob` (1 of 99999999999999999999)",
      "Required, approved by `@bob` (99999999999999999998 of 99999999999999999999)",
    ]
    .flatMap { approval($0) }

  /// Texts that name no person, each in every place of a cell that lists people.
  static let refusedPeople: [Report] =
    [
      "`@not a login`", "`@`", "`@-`", "`@_bob`", "`@acme/data`", "`@bob[bot`", "`@bob[bot][bot]`", "`@bob`[bot]",
      "`bob`", "nobody",
    ]
    .flatMap { person in
      [
        "Required, approved by \(person)", "Required, approved by `@amy`, \(person)",
        "Required, approved by \(person), `@amy`", "Required, approved by \(person), the author",
        "Required, approved by \(person) (1 of 2)", "Required, changes requested by \(person)",
        "Required, changes requested by `@amy`, \(person)",
      ]
    }
    .flatMap { approval($0) }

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
      "a summary that was cut, with a line end after the note", title: platformTitle,
      summary: ownerSummary([platform]) + "\n\nThe rest of this summary was cut.\n"),
    Report(
      "a summary that was cut, with spaces after the note", title: platformTitle,
      summary: ownerSummary([platform]) + "\n\nThe rest of this summary was cut.  "),
    Report(
      "a summary that was cut, with text after the note", title: platformTitle,
      summary: ownerSummary([platform]) + "\n\nThe rest of this summary was cut.\n\nSee the check run."),
    Report(
      "a summary with the note of a cut before the table", title: platformTitle,
      summary: "The rest of this summary was cut.\n\n" + ownerSummary([platform])),
    after("an indented row of an owner that approved", " | `@acme/data` | Required, approved by `@bob` | Why |\n"),
    after("an indented row of an owner that waits", " | `@acme/data` | Required, waiting | Why |\n"),
    after("an indented row of an owner that is not required", " | `@acme/data` | Not required | Why |\n"),
    after("an indented copy of the row", " " + platformLine),
    after("a row after a tab", "\t| `@acme/data` | Required, approved by `@bob` | Why |\n"),
    after("a row without its last pipe", "| `@acme/data` | Required, approved by `@bob` | Owns `a | b`\n"),
    after("a row with text after its last pipe", "| `@acme/data` | Required, approved by `@bob` | Why | more\n"),
    after("a row with a space after its last pipe", "| `@acme/data` | Required, approved by `@bob` | Why | \n"),
    after("a row without its first pipe", "`@acme/data` | Required, approved by `@bob` | Why |\n"),
    after("a line of spaces and a row", "  \n| `@acme/data` | Required, approved by `@bob` | Why |\n"),
    after("a line of spaces", "  \n"),
    after("text with no empty line between", "The check passes once every required owner approves."),
    after(
      "an indented row and a row", " | `@acme/data` | Not required | Why |\n| `@acme/core` | Not required | Why |\n"),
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
      "four owners in full", title: "Needs approval from @acme/api, @acme/billing, @acme/core and @acme/data",
      fourOwners),
    Report(
      "two owners, one as a count", title: "Needs approval from @acme/api and 1 more", Array(fourOwners.prefix(2))),
    Report(
      "three owners, one as a count", title: "Needs approval from @acme/api, @acme/billing and 1 more",
      Array(fourOwners.prefix(3))),
    Report(
      "three owners, two as a count", title: "Needs approval from @acme/api and 2 more", Array(fourOwners.prefix(3))),
    Report(
      "four owners, of which the title names two", title: "Needs approval from @acme/api, @acme/billing and 2 more",
      fourOwners),
    Report("four owners, of which the title names one", title: "Needs approval from @acme/api and 3 more", fourOwners),
    Report(
      "five owners, of which the title names four",
      title: "Needs approval from @acme/api, @acme/billing, @acme/core, @acme/data and 1 more", fiveOwners),
    Report("one owner and a count of none", title: "Needs approval from @acme/platform and 0 more", [platform]),
    Report(
      "two owners that asked for changes, one as a count", title: "@acme/api and 1 more requested changes",
      fourOwners.prefix(2).map { OwnerRow(cell: $0.owner, "Required, changes requested by `@bob`") }),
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
    refusedTitles, refusedOwners, refusedCells, refusedApprovals, refusedPeople, refusedTables, disagreements,
  ].flatMap { $0 }

  @Test(arguments: OwnerCheckTests.refused)
  func aReportThatIsNotUnderstoodInFullGivesNoOwners(_ report: Report) {
    #expect(ownerLines(OwnerCheck.groups(title: report.title, summary: report.summary)) == nil)
  }
}
