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

  /// Stands in for macOS's audit token, which Linux lacks. The start time tells the process from a later one with its
  /// pid. Unlike macOS's token, it still names a process that ran another program after it connected.
  public struct audit_token_t: Sendable {
    public let pid: Int32
    /// As `Processes.startTime(of:)` reads it. Only the sbd that read it can compare it.
    public let startTime: Int64

    public init(pid: Int32, startTime: Int64) {
      self.pid = pid
      self.startTime = startTime
    }
  }

  extension stat {
    public var st_mtimespec: timespec { st_mtim }
  }

  extension sockaddr_in {
    /// Linux's address has no length field, so a write does nothing.
    public var sin_len: UInt8 {
      get { UInt8(MemoryLayout<sockaddr_in>.size) }
      set {}
    }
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

  /// The path with its tilde expanded and its `.`, `..`, and empty parts removed. It keeps symlinks, as macOS's
  /// `standardizingPath` does. Foundation on Linux resolves them. A `..` after a symlink drops the symlink, where macOS
  /// goes to the parent of its target.
  public func standardizedKeepingSymlinks(_ path: String) -> String {
    let path = (path as NSString).expandingTildeInPath
    let isAbsolute = path.hasPrefix("/")
    var parts: [Substring] = []
    for part in path.split(separator: "/") where part != "." {
      if part != ".." {
        parts.append(part)
      } else if let last = parts.last, last != ".." {
        parts.removeLast()
      } else if !isAbsolute {
        parts.append(part)
      }
    }
    return (isAbsolute ? "/" : "") + parts.joined(separator: "/")
  }

  // SwitchboardService has its own, because a public one here would be ambiguous with Foundation's there.
  extension NSString {
    var standardizingPath: String { standardizedKeepingSymlinks(self as String) }
  }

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
      guard !separator.isEmpty else { return [String(self)] }
      return Array(utf8).split(separator: Array(separator.utf8), omittingEmptySubsequences: false).map {
        String(decoding: $0, as: UTF8.self)
      }
    }
  }
#endif
