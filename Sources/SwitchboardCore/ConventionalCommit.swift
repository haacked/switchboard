import Foundation

public enum ConventionalCommit {
  /// The title without its conventional-commit prefix, such as `feat(flags)!: `. A title that is only a prefix stays
  /// whole.
  public static func plainTitle(_ title: String) -> String {
    guard let match = title.prefixMatch(of: #/[a-z]+(\([^)]*\))?!?:\s*/#.ignoresCase()) else { return title }
    let rest = title[match.range.upperBound...]
    return rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? title : String(rest)
  }
}
