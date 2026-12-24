import Foundation
import SwitchboardCore

/// MCP's stdio transport. It runs the server program and exchanges one JSON message per line with it.
final class MCPStdioTransport: MCPTransport {
  /// The seconds between SIGTERM at the deadline and SIGKILL.
  static let killGrace: Double = 5
  /// The seconds that `terminate` waits for the end of stderr, which a child of the server can hold open.
  static let stderrGrace: Double = 5

  private let process = Process()
  private let input = Pipe()
  private let output = Pipe()
  private let timeout: Double
  private let end: DispatchTime
  private var reader: UnixSocket.LineReader
  private let errors: PipeDrain
  private let errorsEnded = DispatchGroup()
  private let kill: DispatchWorkItem

  /// Starts the program. The deadline of `timeout` seconds starts now. The caller must call `close`.
  init(program: String, arguments: [String], environment: [String: String], timeout: Double) throws {
    self.timeout = timeout
    end = .now() + timeout
    reader = UnixSocket.LineReader(
      fd: output.fileHandleForReading.fileDescriptor, maxLineBytes: MCPConnection.maxAnswerBytes)
    let stderr = Pipe()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    process.environment = environment
    process.standardInput = input
    process.standardOutput = output
    process.standardError = stderr
    let writer = input.fileHandleForWriting.fileDescriptor
    // A write to a program that exited fails with EPIPE instead of raising SIGPIPE.
    SIGPIPEGuard.set(onPipe: writer)
    // A write must be able to stop at the deadline, so it never blocks.
    _ = fcntl(writer, F_SETFL, fcntl(writer, F_GETFL) | O_NONBLOCK)
    let queue = DispatchQueue(label: "mcp.timeout")
    kill = DispatchWorkItem { [process] in
      guard process.isRunning else { return }
      process.terminate()
      queue.asyncAfter(deadline: .now() + Self.killGrace) {
        if process.isRunning { Foundation.kill(process.processIdentifier, SIGKILL) }
      }
    }
    do {
      try process.run()
    } catch {
      throw MCPError.launch("can't run \(program): \(error.localizedDescription)")
    }
    // The drain keeps a full stderr pipe from stalling the program. It starts after the launch, because a launch that
    // throws leaves the pipe's write end open and the read would never end.
    errors = PipeDrain(stderr, label: "mcp.stderr", errorsEnded)
    queue.asyncAfter(deadline: .now() + timeout, execute: kill)
  }

  /// The transport has no secret of its own.
  func redacting(_ value: JSON) -> JSON { value }

  func send(_ message: JSON, id: Int?) throws -> JSON {
    try write(Data((message.text + "\n").utf8))
    guard let id else { return .null }
    while true {
      // The loop skips notifications and any other message that isn't this request's reply.
      guard let reply = JSON.parse(try readLine()), reply["id"]?.int == id else { continue }
      if let error = reply["error"] { throw MCPError.rpc(method: message["method"]?.string ?? "", error: error) }
      return reply["result"] ?? [:]
    }
  }

  /// Closes stdin, which ends the server, and waits for it to exit. The deadline stays armed until then, so a server
  /// that ignores the closed stdin still ends.
  func close() {
    try? input.fileHandleForWriting.close()
    process.waitUntilExit()
    kill.cancel()
  }

  /// Ends the server and returns what it wrote to stderr.
  func terminate() -> String {
    try? input.fileHandleForWriting.close()
    if process.isRunning { process.terminate() }
    if errorsEnded.wait(timeout: .now() + Self.stderrGrace) == .timedOut { errors.stop() }
    return String(decoding: errors.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var exited: MCPError {
    #if os(Linux)
      // A program that the deadline ended can be gone there before the waiting thread wakes at the deadline.
      if DispatchTime.now() >= end { return .timedOut(timeout) }
    #endif
    return .exited
  }

  private func write(_ data: Data) throws {
    let fd = input.fileHandleForWriting.fileDescriptor
    var rest = data[...]
    while !rest.isEmpty {
      guard UnixSocket.waitReady(fd, POLLOUT, until: end) else { throw MCPError.timedOut(timeout) }
      let n = rest.withUnsafeBytes { Foundation.write(fd, $0.baseAddress, $0.count) }
      if n > 0 {
        rest = rest.dropFirst(n)
      } else if errno != EAGAIN && errno != EINTR {
        throw exited
      }
    }
  }

  private func readLine() throws -> Data {
    let line: Data?
    do {
      line = try reader.next(until: end)
    } catch is UnixSocket.LineTimedOut {
      throw MCPError.timedOut(timeout)
    } catch is UnixSocket.LineTooLong {
      // The server can be blocked on writing the rest of the line, and then it never sees that stdin closed.
      if process.isRunning { process.terminate() }
      throw MCPError.tooLarge(limit: MCPConnection.maxAnswerBytes)
    } catch {
      throw exited
    }
    guard let line else { throw exited }
    return line
  }
}
