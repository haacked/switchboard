import Foundation

/// Makes a write to a pipe or socket whose other end closed fail with EPIPE instead of raising SIGPIPE.
public enum SIGPIPEGuard {
  public static func set(onPipe fd: Int32) {
    #if os(Linux)
      _ = ignored
    #else
      _ = fcntl(fd, F_SETNOSIGPIPE, 1)
    #endif
  }

  public static func set(onSocket fd: Int32) {
    #if os(Linux)
      _ = ignored
    #else
      var one: Int32 = 1
      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    #endif
  }

  #if os(Linux)
    /// Linux has no setting for one descriptor, so the whole process ignores SIGPIPE.
    private static let ignored: Void = { _ = signal(SIGPIPE, SIG_IGN) }()
  #endif
}
