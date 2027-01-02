import Foundation
import SwitchboardCore

struct RemoteResult {
  var status: Int32
  var stdout: Data
  var stderr: Data
}

/// One child process whose stdin and stdout carry the framing of `RemoteShellProtocol`. The
/// process runs until `close()` or until it ends by itself, also when nothing holds the object.
final class RemoteShell: @unchecked Sendable {
  /// A failure that closes the shell, because the stream's position is then unknown or nothing can be written.
  private struct Broken: Error {
    var reason: String
    /// The shell took no byte of the command, so the command never ran.
    var unsent = false
    /// The shell took the whole command, and at the deadline its process still ran and no byte of the answer had come.
    var unanswered = false
  }

  private static let closedMidway =
    "the connection closed before the answer arrived, so the command may or may not have run"
  private static let closedBefore = "the connection closed before sbd sent the command"
  private static let stderrTailLines = 20
  private static let stderrTailBytes = 16 * 1024

  private let process = Process()
  private let stdinPipe: Pipe
  /// The write end of stdin. `fileDescriptor` raises on a closed FileHandle, so `send` reads
  /// this copy.
  private let writer: Int32
  private let stdoutPipe = Pipe()
  private let stderrPipe = Pipe()
  private let onReady: @Sendable (RemoteShellProtocol.Ready) -> Void
  private let onClose: @Sendable (String) -> Void
  private let readyMarker: Data

  /// Guards every `var` below it but `seq` and `inputOpen`.
  private let state = NSCondition()
  private var unread = Data()
  private var handshake: RemoteShellProtocol.Ready?
  private var awaitingAnswer = false
  private var closed = false
  private var stderrTail = Data()
  private let stderrEnded = DispatchSemaphore(value: 0)

  /// Held for a whole command, so one command is in flight at a time. It guards `seq`.
  private let commands = NSLock()
  private var seq = 0

  /// Guards the write descriptor, so `close()` never closes it during a `write`.
  private let input = NSLock()
  private var inputOpen = true

  /// Starts the program and writes the boot script. `onReady` runs when the shell answers the
  /// handshake. `onClose` runs once, with the reason, when the shell ends for any cause. Both
  /// run on the thread that saw the event, which can be the thread of a caller of `run`.
  init(
    executable: String, arguments: [String], environment: [String: String]?,
    onReady: @escaping @Sendable (RemoteShellProtocol.Ready) -> Void,
    onClose: @escaping @Sendable (String) -> Void
  ) throws {
    self.onReady = onReady
    self.onClose = onClose
    let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    readyMarker = Data(RemoteShellProtocol.readyPrefix(token: token).utf8)
    let stdin = Pipe()
    stdinPipe = stdin
    writer = stdin.fileHandleForWriting.fileDescriptor
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let environment { process.environment = environment }
    process.standardInput = stdinPipe
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe
    // A write to a pipe whose reader ended would otherwise raise SIGPIPE and end sbd.
    SIGPIPEGuard.set(onPipe: writer)
    // A write must be able to stop at a deadline, so it never blocks.
    _ = fcntl(writer, F_SETFL, fcntl(writer, F_GETFL) | O_NONBLOCK)
    try process.run()

    // Blocking reads run on queues of their own, never on Swift's cooperative pool.
    DispatchQueue(label: "RemoteShell.stdout").async { [self] in
      Self.drain(stdoutPipe.fileHandleForReading.fileDescriptor) { received($0) }
      end(nil)
    }
    DispatchQueue(label: "RemoteShell.stderr").async { [self] in
      Self.drain(stderrPipe.fileHandleForReading.fileDescriptor) { chunk in
        state.withLock { stderrTail = (stderrTail + Data(chunk)).suffix(Self.stderrTailBytes) }
      }
      stderrEnded.signal()
    }
    do {
      _ = try send(Data(RemoteShellProtocol.bootScript(token: token).utf8), until: nil, thenFor: nil)
    } catch let failure as Broken {
      end(failure.reason)
    }
  }

  var pid: Int32 { process.processIdentifier }

  /// Whether the process has not exited yet. While it is true, `pid` still names this process.
  var isRunning: Bool { process.isRunning }

  var isOpen: Bool { state.withLock { !closed } }

  /// What the shell answered in the handshake, or nil before the handshake.
  var ready: RemoteShellProtocol.Ready? { state.withLock { handshake } }

  /// Runs one command. Only one runs at a time. The `deadline` seconds count from the call until the first
  /// byte of the command is written, so they include the wait for an earlier command. A `sendBy` replaces the
  /// end of that time, for a caller that already waited before the call. From that first write,
  /// the rest of the write and the answer get `deadline` seconds of their own. It throws when the shell is
  /// closed, when it has not answered the handshake, when `RemoteShellProtocol.request` refuses the command,
  /// and when the deadline counted from the call passes before the first byte is written. Those throws send
  /// nothing and leave the shell as it was. A first write that fails also sends nothing, and closes the shell. Each
  /// throw that sends nothing is a `HostCommandNotSent`, or the `HostCommandInvalid` of a refused command, and no
  /// other throw is. It also throws when the shell closes before the whole answer
  /// arrives, when the answer breaks the framing, and when the deadline counted from the first write passes
  /// before the whole command is written or the whole answer arrives. Each of those throws also closes the shell. It
  /// is a `HostCommandUnanswered` only when the whole command was written, and when at that deadline no byte of the
  /// answer had arrived and the process still ran.
  func run(
    _ argv: [String], env: [String: String]?, input: Data?, timeout: Double?, deadline: Double?, sendBy: Date?
  ) throws -> RemoteResult {
    let limit = sendBy ?? deadline.map { Date().addingTimeInterval($0) }
    do {
      return try holdingCommands(until: limit) {
        try state.withLock {
          if closed { throw HostCommandNotSent(description: "the host's shell is closed") }
          if handshake == nil {
            throw HostCommandNotSent(description: "the host's shell has not answered the handshake")
          }
        }
        let request = try RemoteShellProtocol.request(
          seq: seq + 1, argv: argv, env: env, input: input, timeout: timeout)
        seq += 1
        state.withLock { awaitingAnswer = true }
        let answerLimit: Date?
        do {
          answerLimit = try send(request, until: limit, thenFor: deadline)
        } catch let unsent as HostCommandNotSent {
          seq -= 1
          state.withLock { awaitingAnswer = false }
          throw unsent
        }
        let missed = "the host did not answer command \(seq) (\(argv[0])) before the deadline"
        let line = try take(until: answerLimit, missed: missed, startsAnswer: true) { unread in
          if let newline = unread.prefix(RemoteShellProtocol.maxLineBytes + 1).firstIndex(of: UInt8(ascii: "\n")) {
            return newline - unread.startIndex + 1
          }
          if unread.count > RemoteShellProtocol.maxLineBytes { throw Broken(reason: "the host's answer has no header") }
          return nil
        }
        let header: RemoteShellProtocol.Header
        do {
          header = try RemoteShellProtocol.parseHeader(String(decoding: line.dropLast(), as: UTF8.self), seq: seq)
        } catch {
          throw Broken(reason: "\(error)")
        }
        let stdout = try take(until: answerLimit, missed: missed) {
          $0.count >= header.stdoutBytes ? header.stdoutBytes : nil
        }
        let stderr = try take(until: answerLimit, missed: missed) {
          $0.count >= header.stderrBytes ? header.stderrBytes : nil
        }
        state.withLock { awaitingAnswer = false }
        return RemoteResult(status: header.status, stdout: stdout, stderr: stderr)
      }
    } catch let failure as Broken {
      end(failure.reason)
      if failure.unsent { throw HostCommandNotSent(description: failure.reason) }
      if failure.unanswered { throw HostCommandUnanswered(description: failure.reason) }
      throw APIError(failure.reason)
    }
  }

  static let notSent = HostCommandNotSent(
    description: "the host's shell ran another command until the deadline, so sbd did not send this one")

  /// Runs `body` while it holds `commands`. It throws, and runs nothing, when the lock is not free before `limit`.
  private func holdingCommands<T>(until limit: Date?, _ body: () throws -> T) throws -> T {
    guard commands.lock(before: limit ?? .distantFuture) else { throw Self.notSent }
    defer { commands.unlock() }
    return try body()
  }

  /// Ends the process. A command in flight throws. The process gets SIGTERM when it still runs
  /// a second after its stdin closed, so `close()` can return before the process ends.
  func close() { end("closed") }

  /// Closes the shell once and reports why. A nil reason means that stdout ended, and the
  /// reason is then what the process last wrote to stderr.
  private func end(_ reason: String?) {
    state.lock()
    if closed {
      state.unlock()
      return
    }
    closed = true
    state.broadcast()
    state.unlock()
    input.withLock {
      inputOpen = false
      try? stdinPipe.fileHandleForWriting.close()
    }
    // The shell removes its temporary folder when it reads the end of its stdin. A shell that
    // waits for a command never reads it.
    DispatchQueue(label: "RemoteShell.terminate").asyncAfter(deadline: .now() + 1) { [process] in
      if process.isRunning { process.terminate() }
    }
    if let reason {
      onClose(reason)
      return
    }
    _ = stderrEnded.wait(timeout: .now() + 1)
    let lines = state.withLock { String(decoding: stderrTail, as: UTF8.self) }
      .split(whereSeparator: \.isNewline).suffix(Self.stderrTailLines)
    onClose(lines.isEmpty ? "the connection closed" : lines.joined(separator: "\n"))
  }

  /// The bytes that `body` gets are valid only until it returns.
  private static func drain(_ descriptor: Int32, _ body: (UnsafeRawBufferPointer) -> Void) {
    var chunk = [UInt8](repeating: 0, count: 64 * 1024)
    chunk.withUnsafeMutableBytes { buffer in
      while true {
        let count = read(descriptor, buffer.baseAddress, buffer.count)
        if count > 0 {
          body(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
        } else if count == 0 || errno != EINTR {
          return
        }
      }
    }
  }

  /// Takes stdout bytes as they arrive. Before the handshake it looks for the ready line and
  /// drops what comes before it. After the handshake, bytes that no command waits for break
  /// the framing.
  private func received(_ chunk: UnsafeRawBufferPointer) {
    var announce: RemoteShellProtocol.Ready?
    var failure: String?
    state.lock()
    if closed {
      state.unlock()
      return
    }
    unread.append(chunk.bindMemory(to: UInt8.self))
    if handshake == nil {
      if let marker = unread.range(of: readyMarker) {
        let rest = unread[marker.upperBound...]
        if let newline = rest.firstIndex(of: UInt8(ascii: "\n")),
          newline - rest.startIndex <= RemoteShellProtocol.maxLineBytes
        {
          do {
            announce = try RemoteShellProtocol.parseReady(String(decoding: rest[..<newline], as: UTF8.self))
            handshake = announce
            unread = Data(rest[(newline + 1)...])
          } catch {
            failure = "\(error)"
          }
        } else if rest.count > RemoteShellProtocol.maxLineBytes {
          failure = "the host's ready line is too long"
        } else {
          unread = Data(unread[marker.lowerBound...])
        }
      } else {
        unread = Data(unread.suffix(readyMarker.count - 1))
      }
    }
    if handshake != nil, !awaitingAnswer, !unread.isEmpty { failure = "the host sent output that no command asked for" }
    state.broadcast()
    state.unlock()
    if let announce, failure == nil { onReady(announce) }
    if let failure { end(failure) }
  }

  /// Waits until `length` says how many bytes at the front of the unread stdout to take. When `limit` passes
  /// first, it throws `Broken` with `missed` as the reason. `startsAnswer` says that no byte of the answer was taken yet.
  private func take(
    until limit: Date?, missed: String, startsAnswer: Bool = false, _ length: (Data) throws -> Int?
  ) throws -> Data {
    state.lock()
    defer { state.unlock() }
    while true {
      if let count = try length(unread) {
        let whole = count == unread.count
        let taken = whole ? unread : Data(unread.prefix(count))
        unread = whole ? Data() : Data(unread.dropFirst(count))
        return taken
      }
      if closed { throw Broken(reason: Self.closedMidway) }
      guard let limit else {
        state.wait()
        continue
      }
      if Date() >= limit {
        // A child of a process that exited can keep stdout open, and `closed` is then still false.
        throw Broken(reason: missed, unanswered: startsAnswer && unread.isEmpty && process.isRunning)
      }
      _ = state.wait(until: limit)
    }
  }

  /// Writes `data` to the shell. When `limit` passes before the first byte is written, it throws `notSent` and
  /// leaves the shell open. The first write that takes a byte replaces `limit` with `seconds` from that write.
  /// When the new limit passes before the rest of `data` is written, or a write fails, it throws `Broken`. It returns
  /// the limit in force when the write ends.
  private func send(_ data: Data, until limit: Date?, thenFor seconds: Double?) throws -> Date? {
    let descriptor = writer
    var limit = limit
    var sent = 0
    while sent < data.count {
      if let limit, Date() >= limit {
        if sent == 0 { throw Self.notSent }
        throw Broken(reason: "the host did not take the command before the deadline")
      }
      let (count, code): (Int, Int32) = input.withLock {
        guard inputOpen else { return (-1, EBADF) }
        let count = data.withUnsafeBytes { write(descriptor, $0.baseAddress! + sent, $0.count - sent) }
        return (count, errno)
      }
      if count >= 0 {
        if sent == 0, count > 0 { limit = seconds.map { Date().addingTimeInterval($0) } }
        sent += count
      } else if code == EAGAIN {
        var waiting = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        _ = poll(&waiting, 1, 50)
      } else if code == EBADF || code == EPIPE {
        throw Broken(reason: sent == 0 ? Self.closedBefore : Self.closedMidway, unsent: sent == 0)
      } else if code != EINTR {
        throw Broken(reason: "could not write to the host: \(String(cString: strerror(code)))", unsent: sent == 0)
      }
    }
    return limit
  }
}
