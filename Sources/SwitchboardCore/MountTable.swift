import Foundation

/// The kernel's list of mounts on Linux, as `/proc/self/mounts` holds it.
public enum MountTable {
  /// The folder of each mount, or nil when a line can't be read. The kernel writes a space, a tab, a newline, a
  /// backslash, and `#` in a path as a backslash and three octal digits.
  public static func folders(in text: String) -> [String]? {
    var folders: [String] = []
    for line in text.split(separator: "\n") {
      let fields = line.split(separator: " ", omittingEmptySubsequences: false)
      guard fields.count >= 4, let folder = decode(fields[1]), folder.hasPrefix("/") else { return nil }
      folders.append(folder)
    }
    return folders.isEmpty ? nil : folders
  }

  private static func decode(_ field: Substring) -> String? {
    var bytes: [UInt8] = []
    var rest = field.utf8[...]
    while let byte = rest.popFirst() {
      guard byte == UInt8(ascii: "\\") else {
        bytes.append(byte)
        continue
      }
      let digits = rest.prefix(3)
      guard digits.count == 3, digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "7")).contains($0) }),
        let value = UInt8(String(decoding: digits, as: UTF8.self), radix: 8)
      else { return nil }
      bytes.append(value)
      rest = rest.dropFirst(3)
    }
    return String(decoding: bytes, as: UTF8.self)
  }
}
