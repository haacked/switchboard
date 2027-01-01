import CryptoKit
import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

func spoolDigest(_ data: Data) -> String {
  SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func spoolEventId(_ n: Int) -> String {
  String(format: "%020lld-4242-%04x", 1_700_000_000_000_000_000 + n, n % 65_536)
}

/// One spool line as the shim writes it, with its newline.
func spoolLine(_ n: Int, session: String = "s1", padding: Int = 0) -> Data {
  let payload: JSON = [
    "hook_event_name": "Notification", "message": .string("event \(n) ✓" + String(repeating: "x", count: padding)),
  ]
  let fields: JSON = ["v": 1, "id": .string(spoolEventId(n)), "session": .string(session), "payload": payload]
  return Data((fields.text + "\n").utf8)
}

func joined(_ lines: [Data]) -> Data { lines.reduce(into: Data()) { $0.append($1) } }

/// The increasing line numbers as ranges, one for each run of numbers that follow each other. `Spool.cut` gives the
/// lines that stay in this form.
func runs(_ numbers: [Int]) -> [Range<Int>] {
  numbers.reduce(into: []) { ranges, number in
    if let last = ranges.last, last.upperBound == number {
      ranges[ranges.count - 1] = last.lowerBound..<(number + 1)
    } else {
      ranges.append(number..<(number + 1))
    }
  }
}

/// A folder that stands in for a host's home, with the shim that sbd writes in `.sb/bin/sb-shim` and a spool in
/// `.sb/spool.jsonl`. HOME, SB_HOME, and the shim's own folder all lead to the same `.sb`.
final class DropBench {
  let home: String
  let folder: String
  let shim: String
  let python: String

  init() throws {
    var template = Array("/tmp/sb-drop.XXXXXX".utf8CString)
    guard let dir = mkdtemp(&template) else { throw APIError("mkdtemp failed") }
    home = String(cString: dir)
    folder = "\(home)/.sb"
    shim = "\(folder)/bin/sb-shim"
    python = try #require(findExecutable("python3"), "python3 is not installed")
    try FileManager.default.createDirectory(atPath: "\(folder)/bin", withIntermediateDirectories: true)
    try Data(BoxShim.source.utf8).write(to: URL(fileURLWithPath: shim))
  }

  func close() { try? FileManager.default.removeItem(atPath: home) }

  var spoolPath: String { "\(folder)/spool.jsonl" }
  var lockPath: String { "\(folder)/spool.lock" }
  /// The bytes of the spool, or none when the file is missing.
  var spool: Data { FileManager.default.contents(atPath: spoolPath) ?? Data() }

  func write(_ data: Data) throws { try data.write(to: URL(fileURLWithPath: spoolPath)) }

  func append(_ data: Data) throws {
    let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: spoolPath))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
  }

  var environment: [String: String] { ["PATH": "/usr/bin:/bin", "HOME": home, "SB_HOME": folder] }

  /// Runs `sb-shim spool-drop` with the arguments as given and waits for it.
  @discardableResult
  func drop(arguments: [String], input: Data? = nil) throws -> CommandResult {
    try runCommand(python, [shim, "spool-drop"] + arguments, env: environment, input: input, timeout: 30)
  }

  /// The last two arguments and the stdin of a drop that sets no line aside and keeps none.
  static let noLines = (arguments: ["0", "0"], input: Data("[]".utf8))

  /// Runs `sb-shim spool-drop <count> <sha256 of the bytes> 0 0`, as sbd does for a prefix that it read and whose
  /// lines all leave.
  @discardableResult
  func drop(_ prefix: Data, count: Int? = nil) throws -> CommandResult {
    try drop(
      arguments: [String(count ?? prefix.count), spoolDigest(prefix)] + Self.noLines.arguments,
      input: Self.noLines.input)
  }

  /// Starts the shim with the standard input, a `Pipe` or a `FileHandle`, and returns at once.
  func launch(_ arguments: [String], stdin: Any, session: String = "s1") throws -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: python)
    p.arguments = [shim] + arguments
    p.environment = environment.merging(["SB_SESSION_ID": session]) { $1 }
    p.standardInput = stdin
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    return p
  }

  /// Starts the shim with the input on a pipe and returns at once.
  func start(_ arguments: [String], input: Data = Data(), session: String = "s1") throws -> Process {
    let stdin = Pipe()
    let p = try launch(arguments, stdin: stdin, session: session)
    stdin.fileHandleForWriting.write(input)
    try stdin.fileHandleForWriting.close()
    return p
  }

  /// Whether the process ended within the seconds.
  func ended(_ p: Process, within seconds: Double) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while p.isRunning && Date() < deadline { usleep(10_000) }
    return !p.isRunning
  }
}

func withDropBench(_ body: (DropBench) throws -> Void) throws {
  let b = try DropBench()
  defer { b.close() }
  try body(b)
}
