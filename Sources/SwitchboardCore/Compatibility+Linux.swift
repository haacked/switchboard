#if os(Linux)
  // Foundation on Linux leaves URLSession out. The export reaches every file of this module.
  @_exported import FoundationNetworking
  import Foundation
  import Glibc

  // Glibc declares these as enums or as Int. These have the types of macOS.
  public let SOCK_STREAM = Int32(Glibc.SOCK_STREAM.rawValue)
  public let SOCK_DGRAM = Int32(Glibc.SOCK_DGRAM.rawValue)
  public let SHUT_WR = Int32(Glibc.SHUT_WR)
  public let SHUT_RDWR = Int32(Glibc.SHUT_RDWR)
  let MSG_PEEK = Int32(Glibc.MSG_PEEK)
  let MSG_DONTWAIT = Int32(Glibc.MSG_DONTWAIT)

  /// Linux has no audit token. No code can make a value, so no check can pass with one.
  public struct audit_token_t: Sendable {
    private init() {}
  }

  extension stat {
    public var st_mtimespec: timespec { st_mtim }
  }

  /// `memmem` with macOS's optional pointers. An empty buffer has none.
  func memmem(
    _ text: UnsafeRawPointer?, _ textCount: Int, _ term: UnsafeRawPointer?, _ termCount: Int
  ) -> UnsafeMutableRawPointer? {
    guard let text, let term else { return nil }
    return Glibc.memmem(text, textCount, term, termCount)
  }

  /// Linux has no autorelease pools, so Foundation frees each object with its last reference.
  public func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }

  extension NSString {
    public var abbreviatingWithTildeInPath: String {
      let path = self as String
      let home = NSHomeDirectory()
      if path == home { return "~" }
      return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
  }

  extension StringProtocol {
    /// Splits as macOS does. Foundation on Linux compares by Character, so it doesn't split `\r\n` at `\n`.
    public func components(separatedBy separator: String) -> [String] {
      let bytes = Array(utf8)
      let mark = Array(separator.utf8)
      guard !mark.isEmpty else { return [String(self)] }
      var parts: [String] = []
      var start = 0
      var next = 0
      while next + mark.count <= bytes.count {
        if bytes[next] == mark[0], bytes[next..<next + mark.count].elementsEqual(mark) {
          parts.append(String(decoding: bytes[start..<next], as: UTF8.self))
          next += mark.count
          start = next
        } else {
          next += 1
        }
      }
      return parts + [String(decoding: bytes[start...], as: UTF8.self)]
    }
  }
#endif
