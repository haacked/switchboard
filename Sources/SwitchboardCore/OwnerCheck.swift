import Foundation

/// Reads the owners that an approval check names in its check run's title and summary, as PostHog's stamphog writes
/// them. The title names the owners that the check waits for. The summary has a table with a row for each owner.
enum OwnerCheck {
  private enum Approval {
    case approved, waiting, changesRequested
  }

  private static let header = "| Owner | Approval | Why |"
  private static let divider = "| --- | --- | --- |"
  /// What can follow the names of the owners that a title asks for.
  private static let notes = [" (required in owners.yaml)", " (some required in owners.yaml)"]
  /// The end of a summary that the check cut at its size limit.
  private static let cutNote = "The rest of this summary was cut."

  /// The required owners of a failed check, each as a group of one, in the table's order. nil unless every row reads
  /// as expected and the title names the same missing approvals as the table. A title that says something else, such
  /// as that the check could not find every owner, gives nil.
  static func groups(title: String, summary: String) -> [CodeOwnerGroup]? {
    guard let rows = rows(summary) else { return nil }
    func owners(_ approval: Approval) -> [String] { rows.filter { $0.approval == approval }.map(\.owner) }
    let ask = "Needs approval from "
    let objection = " requested changes"
    if title.hasPrefix(ask) {
      let note = notes.first(where: title.hasSuffix) ?? ""
      let names = String(title.dropFirst(ask.count).dropLast(note.count))
      guard owners(.changesRequested).isEmpty, isList(names, of: owners(.waiting)) else { return nil }
    } else {
      guard title.hasSuffix(objection), isList(String(title.dropLast(objection.count)), of: owners(.changesRequested))
      else { return nil }
    }
    return rows.map { CodeOwnerGroup(owners: [$0.owner], approved: $0.approval == .approved) }
  }

  /// Whether `text` lists exactly `owners` as a title does: "A", "A, B and C", or "A, B, C and 2 more". A title
  /// names every owner up to three, and only the first three of more.
  private static func isList(_ text: String, of owners: [String]) -> Bool {
    guard let last = owners.last else { return false }
    switch owners.count {
    case 1: return text == last
    case ...3: return text == "\(owners.dropLast().joined(separator: ", ")) and \(last)"
    default: return text == "\(owners.prefix(3).joined(separator: ", ")) and \(owners.count - 3) more"
    }
  }

  /// The required owners in the summary's one table. nil when a row does not read as expected or the table can lack
  /// rows. The table ends at the first empty line, so a line before it that is not a row gives nil. The "Why" cell is
  /// not read, because it can quote a path that the PR chose.
  private static func rows(_ summary: String) -> [(owner: String, approval: Approval)]? {
    // `isNewline` also matches U+2028 and others that a path in a "Why" cell can hold, which would split its row.
    let lines = summary.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.map(String.init)
    let starts = lines.indices.filter { lines[$0] == header }
    guard starts.count == 1, let start = starts.first, lines.dropFirst(start + 1).first == divider,
      !summary.contains(cutNote)
    else { return nil }
    var rows: [(owner: String, approval: Approval)] = []
    for line in lines.dropFirst(start + 2).prefix(while: { !$0.isEmpty }) {
      let cells = line.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
      guard line.hasPrefix("|"), line.hasSuffix("|"), cells.count >= 5, let owner = owner(cells[1]) else { return nil }
      if cells[2] == "Not required" { continue }
      guard let approval = approval(cells[2]) else { return nil }
      rows.append((owner, approval))
    }
    return rows
  }

  private static func approval(_ cell: String) -> Approval? {
    if let match = cell.wholeMatch(of: #/Required, waiting(?: for ([1-9][0-9]*) approvals)?/#) {
      return match.1.map { Int($0) != nil } ?? true ? .waiting : nil
    }
    if let match = cell.wholeMatch(of: #/Required, changes requested by (.+)/#) {
      return arePeople(match.1) ? .changesRequested : nil
    }
    // An owner that needs several approvals has a count, such as "(1 of 2)", until it has them all.
    guard let match = cell.wholeMatch(of: #/Required, approved by ([^(]+?)(?: \(([1-9][0-9]*) of ([1-9][0-9]*)\))?/#),
      arePeople(match.1)
    else { return nil }
    guard let count = match.2, let needed = match.3 else { return .approved }
    guard let count = Int(count), let needed = Int(needed), count < needed else { return nil }
    return .waiting
  }

  /// Whether `text` lists people as a cell does: "`@alice`, `@helper[bot]`, the author".
  private static func arePeople(_ text: Substring) -> Bool {
    text.components(separatedBy: ", ").allSatisfy {
      $0.wholeMatch(of: #/`@[A-Za-z0-9][A-Za-z0-9_-]*(?:\[bot\])?`|the author/#) != nil
    }
  }

  /// The `@login` or `@org/team` in a cell that is one code span, or nil. Each part starts with a letter or a digit.
  private static func owner(_ cell: String) -> String? {
    cell.wholeMatch(of: #/`(@[A-Za-z0-9][A-Za-z0-9_-]*(?:\/[A-Za-z0-9][A-Za-z0-9_-]*)?)`/#).map { String($0.1) }
  }
}
