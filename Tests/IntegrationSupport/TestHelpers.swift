import Foundation
import SwitchboardCore
import Testing

extension CustomTestStringConvertible where Self: RawRepresentable, Self.RawValue == String {
  var testDescription: String { rawValue }
}

/// One case of a parameterized test, described by the name of the test it stands for.
struct Named<Value: Sendable>: Sendable, CustomTestStringConvertible {
  let testDescription: String
  let value: Value

  init(_ name: String, _ value: Value) {
    testDescription = name
    self.value = value
  }
}

func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T { try JSONCoding.decode(type, from: text) }

/// Signs the program at `path` with an ad hoc signature. macOS kills a copy of a system program that keeps Apple's
/// signature, and a program that a test builds needs a signature for sbd to read its code. Linux checks no signature.
func signAdHoc(_ path: String) throws {
  #if !os(Linux)
    let signed = try runCommand("/usr/bin/codesign", ["--force", "-s", "-", path])
    guard signed.status == 0 else { throw TestError(description: "codesign failed: \(signed.stderr)") }
  #endif
}

/// A shell command that sends its stdin to the Unix socket and prints what comes back until the other end closes. Linux's
/// nc closes its own end after stdin ends only with -N.
func ncCommand(to socket: String) -> String {
  #if os(Linux)
    "/usr/bin/nc -N -U \(shellQuote(socket))"
  #else
    "/usr/bin/nc -U \(shellQuote(socket))"
  #endif
}

/// The arguments that make /usr/bin/script run `command` on a terminal that it opens, without a transcript.
func scriptArguments(_ command: [String]) -> [String] {
  #if os(Linux)
    ["-q", "-e", "-c", command.map(shellQuote).joined(separator: " "), "/dev/null"]
  #else
    ["-q", "/dev/null"] + command
  #endif
}

extension Trait where Self == ConditionTrait {
  /// sbd stops a detached process only when it can read who uses the process's terminals and sockets.
  static var stopsOrphans: Self { needsMacOS("proc_pidfdinfo, which names the other end of a process's sockets") }

  /// Skips a test on Linux. The text names what it needs from macOS.
  static func needsMacOS(_ what: Comment) -> Self {
    #if os(Linux)
      .disabled(what)
    #else
      .enabled(if: true)
    #endif
  }
}

/// The environment of a command that Claude runs inside the session.
func inside(_ id: String) -> [String: String] { ["SB_SESSION_ID": id, "CLAUDECODE": "1"] }

func addGroup(_ sbd: Instance, _ name: String, _ sessions: String...) throws -> GroupSummary {
  try decode(GroupSummary.self, sbd.sb(["group", "add", "--json", name] + sessions))
}

/// Writes the file. It makes the folder first.
func write(_ text: String, to path: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try text.write(toFile: path, atomically: true, encoding: .utf8)
}

/// Writes an executable bash script with `body` at `path`, and creates its folder.
func writeScript(_ path: String, _ body: String) throws {
  try write("#!/bin/bash\n\(body)\n", to: path)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
}
