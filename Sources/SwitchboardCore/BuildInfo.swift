import Foundation

/// The build that a process runs. `bin/bundle` records its commit in Info.plist.
public enum BuildInfo {
  static let commitKey = "SBBuildCommit"
  static let dirtyKey = "SBBuildDirty"
  static let dirtySuffix = "-dirty"
  static let commitLength = 12

  /// This process's build, or nil outside the app bundle. An update replaces the bundle under a running process, so
  /// each process reads this once when it starts.
  public static let current = read(Bundle.main.infoDictionary ?? [:])

  static func read(_ info: [String: Any]) -> String? {
    guard let commit = info[commitKey] as? String else { return nil }
    let build = commit.prefix(commitLength) + (info[dirtyKey] as? Bool == true ? dirtySuffix : "")
    return isValid(String(build)) ? String(build) : nil
  }

  /// Whether `text` is 7 to 40 lowercase hex digits, with or without `-dirty` after them.
  public static func isValid(_ text: String) -> Bool {
    text.range(of: "\\A[0-9a-f]{7,40}(-dirty)?\\z", options: .regularExpression) != nil
  }
}
