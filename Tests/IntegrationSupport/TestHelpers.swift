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

func decode(_ text: String) throws -> SessionSummary { try JSONCoding.decode(SessionSummary.self, from: text) }

/// Signs the program at `path` with an ad hoc signature. macOS kills a copy of a system program that keeps Apple's
/// signature, and a program that a test builds needs a signature for sbd to read its code. Linux checks no signature.
func signAdHoc(_ path: String) throws {
  #if !os(Linux)
    let signed = try runCommand("/usr/bin/codesign", ["--force", "-s", "-", path])
    guard signed.status == 0 else { throw TestError(description: "codesign failed: \(signed.stderr)") }
  #endif
}

/// The environment of a command that Claude runs inside the session.
func inside(_ id: String) -> [String: String] { ["SB_SESSION_ID": id, "CLAUDECODE": "1"] }

func url(_ repo: String, _ number: Int) -> String { "https://github.com/\(repo)/pull/\(number)" }

func addGroup(_ sbd: Instance, _ name: String, _ sessions: String...) throws -> GroupSummary {
  try decode(GroupSummary.self, sbd.sb(["group", "add", "--json", name] + sessions))
}

func ls(_ sbd: Instance) throws -> [SessionSummary] { try decode([SessionSummary].self, sbd.sb("ls", "--json")) }

/// The strings of a JSON list.
func strings(_ value: JSON?) -> [String] { value?.array?.compactMap(\.string) ?? [] }

func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }

func suiteFile(_ type: String, _ tests: String...) -> String {
  "import Testing\n\nstruct \(type) {\n" + tests.map { "  @Test func \($0)() {}\n" }.joined() + "}\n"
}

/// The JSON that the command printed.
func parse(_ r: CommandResult, sourceLocation: SourceLocation = #_sourceLocation) throws -> JSON {
  try #require(
    JSON.parse(r.stdout), Comment(rawValue: "stdout: \(r.stdout)\nstderr: \(r.stderr)"), sourceLocation: sourceLocation)
}

/// Writes the file. It makes the folder first.
func write(_ text: String, to path: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try text.write(toFile: path, atomically: true, encoding: .utf8)
}

/// Writes an executable bash script with `body` at `path`, and creates its folder.
func writeScript(_ path: String, _ body: String) throws {
  try FileManager.default.createDirectory(
    atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
  try "#!/bin/bash\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
}
