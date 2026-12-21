import Foundation
import SwitchboardCore

/// A line-delimited JSON-RPC client over a child program's stdin and stdout.
/// Each `run` starts the program, makes its calls, and closes stdin.
final class StdioRPC {
  private let name: String
  private let input: FileHandle
  private var output: UnixSocket.LineReader
  private var nextId = 1

  private init(name: String, input: FileHandle, output: FileHandle, deadline: DispatchTime) {
    self.name = name
    self.input = input
    self.output = UnixSocket.LineReader(fd: output.fileDescriptor, deadline: deadline)
  }

  struct Failure: Error, CustomStringConvertible {
    let description: String
  }

  /// Runs `executable` with `args` and `env` and passes the client to `body`.
  /// The program gets SIGTERM after `timeout` seconds, which fails the call
  /// that waits, and SIGKILL `killGrace` seconds later. The run stops
  /// waiting for the program's output and exit `3 * killGrace` seconds after
  /// the timeout, because a child of the program can keep the pipes open. A
  /// `Failure` from `body` gains the program's stderr. `name` names the
  /// program in failures.
  static func run<T>(
    executable: String, args: [String], env: [String: String], timeout: Double, name: String,
    _ body: (StdioRPC) throws -> T
  ) throws -> T {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = args
    p.environment = env
    let stdin = Pipe()
    let stdout = Pipe()
    let stderr = Pipe()
    p.standardInput = stdin
    p.standardOutput = stdout
    p.standardError = stderr
    let exit = ExitWait()
    // Set before `run`, so a program that exits at once still signals.
    p.terminationHandler = { _ in exit.exited() }
    do {
      try p.run()
    } catch {
      throw Failure(description: "can't run \(executable): \(error.localizedDescription)")
    }
    let pid = p.processIdentifier
    let limit = DispatchTime.now() + timeout + 3 * killGrace
    // The drain starts after the launch, because a launch that throws leaves
    // the pipe's write end open and the read would never end.
    let errDone = DispatchGroup()
    let errData = Drain(stderr, label: "\(name).stderr", errDone)
    let kill = DispatchWorkItem { exit.stop(pid) }
    DispatchQueue(label: "\(name).timeout").asyncAfter(deadline: .now() + timeout, execute: kill)
    // A write to a program that exited fails with EPIPE instead of raising SIGPIPE, which ends a process that
    // doesn't ignore it, such as a test runner.
    _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    let client = StdioRPC(
      name: name, input: stdin.fileHandleForWriting, output: stdout.fileHandleForReading, deadline: limit)
    // The timeout stays armed while the program exits. A program that
    // ignores the closed stdin still ends.
    defer {
      try? stdin.fileHandleForWriting.close()
      if !exit.wait(until: limit) { exit.keep(p) }
      kill.cancel()
      errData.stop()
    }
    do {
      return try body(client)
    } catch let failure as Failure {
      try? stdin.fileHandleForWriting.close()
      if p.isRunning { p.terminate() }
      _ = errDone.wait(timeout: limit)
      let err = String(decoding: errData.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
      throw err.isEmpty ? failure : Failure(description: "\(failure.description): \(oneLine(err, max: 300))")
    }
  }

  /// Sends `method` and waits for its reply. A reply with an error throws its message.
  func request(_ method: String, _ params: JSON) throws -> JSON {
    let id = nextId
    nextId += 1
    try send(MCPClient.request(id: id, method: method, params: params))
    while true {
      let message = try readMessage()
      // The loop skips notifications and any other message that isn't this request's reply.
      guard message["id"]?.int == id else { continue }
      if let error = message["error"] {
        throw Failure(description: error["message"]?.string ?? "\(name) answered \(method) with an error")
      }
      return message["result"] ?? [:]
    }
  }

  /// Writes a whole message, such as a notification, which gets no reply.
  func send(_ message: JSON) throws {
    do {
      try input.write(contentsOf: Data((message.text + "\n").utf8))
    } catch {
      throw Failure(description: "\(name) exited")
    }
  }

  private func readMessage() throws -> JSON {
    while true {
      let line: Data?
      do {
        line = try output.next()
      } catch is UnixSocket.LineReader.TimedOut {
        throw Failure(description: "\(name) did not answer in time")
      }
      guard let line else { throw Failure(description: "\(name) exited") }
      if let message = JSON.parse(line) { return message }
    }
  }
}
