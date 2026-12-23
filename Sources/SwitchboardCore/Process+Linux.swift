#if os(Linux)
  import Foundation

  /// The parts of Foundation's `Process` that Switchboard uses. Foundation's own on Linux starts a child with the
  /// blocked signals of the calling Dispatch thread, so SIGTERM never reaches the child. It also reports the exit only
  /// after every descendant has exited.
  public final class LinuxProcess: @unchecked Sendable {
    public enum TerminationReason: Sendable { case exit, uncaughtSignal }

    public var executableURL: URL?
    public var arguments: [String]?
    /// The child's whole environment. The child gets this process's when it is nil.
    public var environment: [String: String]?
    public var currentDirectoryURL: URL?
    /// Each of the three is a `Pipe` or a `FileHandle`, or nil to share this process's.
    public var standardInput: Any?
    public var standardOutput: Any?
    public var standardError: Any?
    public var terminationHandler: (@Sendable (LinuxProcess) -> Void)?
    public private(set) var processIdentifier: Int32 = 0
    private let exited = NSCondition()
    /// The wait status, which `exited` guards. The thread that sets it reaps the child under the same lock, so a
    /// signal sent under the lock while this is nil can't reach a process that reused the pid.
    private var status: Int32?

    public init() {}

    public func run() throws {
      guard let path = executableURL?.path, access(path, X_OK) == 0 else {
        throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: executableURL?.path ?? ""])
      }
      var actions = posix_spawn_file_actions_t()
      posix_spawn_file_actions_init(&actions)
      defer { posix_spawn_file_actions_destroy(&actions) }
      var childEnds: [FileHandle] = []
      for (stream, fd) in [(standardInput, 0), (standardOutput, 1), (standardError, 2)] as [(Any?, Int32)] {
        switch stream {
        case nil: posix_spawn_file_actions_adddup2(&actions, fd, fd)
        case let pipe as Pipe:
          let end = fd == 0 ? pipe.fileHandleForReading : pipe.fileHandleForWriting
          if !childEnds.contains(where: { $0 === end }) { childEnds.append(end) }
          posix_spawn_file_actions_adddup2(&actions, end.fileDescriptor, fd)
        case let handle as FileHandle where handle === FileHandle.nullDevice:
          posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_RDWR, 0)
        case let handle as FileHandle: posix_spawn_file_actions_adddup2(&actions, handle.fileDescriptor, fd)
        default: preconditionFailure("a standard stream must be a Pipe or a FileHandle")
        }
      }
      if let folder = currentDirectoryURL?.path { posix_spawn_file_actions_addchdir_np(&actions, folder) }
      posix_spawn_file_actions_addclosefrom_np(&actions, 3)
      var attributes = posix_spawnattr_t()
      posix_spawnattr_init(&attributes)
      defer { posix_spawnattr_destroy(&attributes) }
      // The child leads its own process group, as it does on macOS.
      posix_spawnattr_setflags(
        &attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
      var all = sigset_t()
      var none = sigset_t()
      sigfillset(&all)
      sigemptyset(&none)
      posix_spawnattr_setsigdefault(&attributes, &all)
      posix_spawnattr_setsigmask(&attributes, &none)
      let argv = ([path] + (arguments ?? [])).map { strdup($0) } + [nil]
      let envp = (environment ?? ProcessInfo.processInfo.environment).map { strdup("\($0.key)=\($0.value)") } + [nil]
      defer { (argv + envp).forEach { free($0) } }
      var pid: pid_t = 0
      let error = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
      guard error == 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EINVAL) }
      processIdentifier = pid
      for end in childEnds { try? end.close() }
      Thread.detachNewThread { [self] in reap() }
    }

    /// Waits for the child to exit, records its status, and calls `terminationHandler`.
    private func reap() {
      let pid = processIdentifier
      var info = siginfo_t()
      while waitid(P_PID, id_t(pid), &info, Int32(WEXITED | WNOWAIT)) != 0, errno == EINTR {}
      var raw: Int32 = 0
      exited.lock()
      while waitpid(pid, &raw, 0) < 0, errno == EINTR {}
      status = raw
      exited.broadcast()
      exited.unlock()
      terminationHandler?(self)
      terminationHandler = nil
    }

    public var isRunning: Bool { processIdentifier != 0 && exited.withLock { status == nil } }

    public func waitUntilExit() {
      exited.withLock { while status == nil { exited.wait() } }
    }

    /// The exit status, or the number of the signal that ended the child.
    public var terminationStatus: Int32 {
      let raw = endedStatus
      return raw & 0x7f == 0 ? (raw >> 8) & 0xff : raw & 0x7f
    }

    public var terminationReason: TerminationReason { endedStatus & 0x7f == 0 ? .exit : .uncaughtSignal }

    /// Foundation's own also stops the program when a caller reads the status of a child that still runs.
    private var endedStatus: Int32 {
      guard let status = exited.withLock({ status }) else { preconditionFailure("the process has not exited") }
      return status
    }

    public func terminate() {
      exited.withLock { if processIdentifier != 0, status == nil { _ = kill(processIdentifier, SIGTERM) } }
    }
  }

  typealias Process = LinuxProcess
#endif
