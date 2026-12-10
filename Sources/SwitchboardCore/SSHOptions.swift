import Foundation

/// The `-o` values that sbd and the app pass to ssh.
public enum SSHOptions {
  /// The `-o` value that sets the control path. ssh splits the value into words as it splits a
  /// line of its config file, so a path with any character outside the plain set goes in
  /// double quotes.
  public static func controlPath(_ path: String) -> String {
    let plain = path.utf8.allSatisfy { ($0 < 128 && isalnum(Int32($0)) != 0) || "/._%-".utf8.contains($0) }
    if plain { return "ControlPath=\(path)" }
    let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    return "ControlPath=\"\(escaped)\""
  }
}

