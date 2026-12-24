import Foundation

/// The part of a PR's diff that a brief's prompt holds, from the first page of the files that GitHub's REST API lists.
public struct PRDiff: Equatable, Sendable {
  /// The patches, source before tests and short before long.
  public var text: String
  /// The path of every file on the page, also of one whose patch `text` leaves out.
  public var paths: [String]
  /// How many of the PR's changed files have no patch in `text`.
  public var leftOut: Int

  static let maxBytes = 60_000
  static let maxFileBytes = 8_000

  /// "Generated" with a capital matches only as a whole part of the path, and "generateD" never matches, because
  /// hand-written names such as `GeneratedImageView` and `generateDemoData` have them.
  private static let generated = try! NSRegularExpression(
    pattern: [
      #"\.(?:ambr|snap|lock|svg)\b"#, #"(?:^|[/-])(?:package|pnpm)-lock\.(?:json|ya?ml)$"#,
      #"(?:^|/)(?:go\.sum|Package\.resolved)$"#,
      "(?-i:generated)", #"(?-i:(?:^|[/.])Generated[/.])"#,
    ].joined(separator: "|"),
    options: [.caseInsensitive])

  /// `files` is the first page of the files, and `changedFiles` is GitHub's count of all of them. It leaves out
  /// generated files, snapshots, and lock files, and then the files that don't fit in `maxBytes`.
  public static func cut(_ files: [JSON], changedFiles: Int) -> PRDiff {
    let listed = files.compactMap { file in file["filename"]?.string.map { (path: $0, patch: file["patch"]?.string) } }
    let patches = listed.compactMap { file -> (test: Bool, text: String)? in
      guard let patch = file.patch, !patch.isEmpty, !generated.hasMatch(file.path) else { return nil }
      return (file.path.lowercased().contains("test"), "--- \(oneLine(file.path, max: 400))\n\(patch)")
    }.sorted { ($0.test ? 1 : 0, $0.text.utf8.count) < ($1.test ? 1 : 0, $1.text.utf8.count) }
    var text = ""
    var shown = 0
    for patch in patches {
      let part = cut(patch.text, toBytes: maxFileBytes) + "\n"
      guard text.utf8.count + part.utf8.count <= maxBytes else { continue }
      text += part
      shown += 1
    }
    return PRDiff(text: text, paths: listed.map(\.path), leftOut: max(0, max(changedFiles, listed.count) - shown))
  }

  /// The text, or its first `max` bytes and a line that says so.
  static func cut(_ text: String, toBytes max: Int) -> String {
    guard text.utf8.count > max else { return text }
    return String(decoding: text.utf8.prefix(max), as: UTF8.self) + "\n[cut]"
  }
}
