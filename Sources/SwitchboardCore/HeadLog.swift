import Foundation

/// The id of an object, as git writes it: in lower case.
enum GitObjectId {
  /// Whether the text is an id that isn't shortened, of either hash that git uses.
  static func isWhole(_ text: some StringProtocol) -> Bool { isHex(text, [40, 64]) }

  /// Whether the text is a part of an id with one of `lengths`.
  static func isHex(_ text: some StringProtocol, _ lengths: Set<Int>) -> Bool {
    lengths.contains(text.utf8.count) && text.allSatisfy { "0123456789abcdef".contains($0) }
  }
}

/// A log that git keeps for a ref, such as a worktree's `logs/HEAD`.
public enum HeadLog {
  private struct Entry {
    var old: String
    var new: String
    var message: Substring
  }

  /// Every commit that the log names, or nil when a line is not a log entry.
  public static func commits(in text: String) -> Set<String>? {
    entries(text).map { entries in Set(entries.flatMap { [$0.old, $0.new] }.filter { !isZero($0) }) }
  }

  /// The commits that the log names and that `reaches` finds nowhere else, oldest first, or nil when a line is not a
  /// log entry. A finished rebase leaves its intermediate commits in the log, so a commit that only the entries of a
  /// finished rebase made doesn't count. A rebase that was aborted, or that has no finish, can hold the only copy.
  public static func lost(in text: String, reaches: (String) -> Bool) -> [String]? {
    guard let entries = entries(text) else { return nil }
    let finished = finishedRebases(entries)
    var lost: [String] = []
    var last: String?
    for (index, entry) in entries.enumerated() {
      // git can drop entries from a log, and then no entry says what made the old commit.
      var made = entry.old == last ? [] : [entry.old]
      if !finished.contains(index) { made.append(entry.new) }
      for commit in made where !isZero(commit) && !lost.contains(commit) && !reaches(commit) { lost.append(commit) }
      last = entry.new
    }
    return lost
  }

  /// The indexes of the entries that finished rebases made, each from its `(start)`, which git may have
  /// dropped from the log, to its `(finish)`.
  private static func finishedRebases(_ entries: [Entry]) -> Set<Int> {
    var finished: Set<Int> = []
    var run: [Int] = []
    for (index, entry) in entries.enumerated() where entry.message.hasPrefix("rebase") {
      let step = entry.message.prefix { $0 != ":" }
      if step.hasSuffix("(start)") { run = [] }
      run.append(index)
      if step.hasSuffix("(finish)") { finished.formUnion(run) }
      if step.hasSuffix("(finish)") || step.hasSuffix("(abort)") { run = [] }
    }
    return finished
  }

  private static func isZero(_ commit: String) -> Bool { commit.allSatisfy { $0 == "0" } }

  /// The entries, oldest first. An entry without a message has no tab.
  private static func entries(_ text: String) -> [Entry]? {
    var entries: [Entry] = []
    for line in text.split(separator: "\n") {
      let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
      let words = parts[0].split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
      guard words.count == 3, GitObjectId.isWhole(words[0]), GitObjectId.isWhole(words[1]) else { return nil }
      entries.append(Entry(old: String(words[0]), new: String(words[1]), message: parts.count > 1 ? parts[1] : ""))
    }
    return entries
  }
}
