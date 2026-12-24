import Foundation
import SwitchboardCore
import Testing

/// A vendored Mermaid folder for one test, and the bundle's Resources folder that `copy_mermaid` copies it into.
private final class MermaidCopy {
  let root: URL
  let from: URL
  let to: URL

  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("bundle-mermaid-\(UUID().uuidString)")
    from = root.appendingPathComponent("mermaid")
    to = root.appendingPathComponent("Resources/Mermaid")
    try FileManager.default.createDirectory(at: from, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  var script: URL { from.appendingPathComponent("mermaid.min.js") }

  /// Runs `copy_mermaid` from bin/lib/mermaid.sh the way bin/bundle does.
  func copy() throws -> CommandResult {
    let helper = Instance.root.appendingPathComponent("bin/lib/mermaid.sh").path
    let body = """
      set -euo pipefail
      source \(shellQuote(helper))
      copy_mermaid \(shellQuote(from.path)) \(shellQuote(to.path))
      """
    return try runCommand("/bin/bash", ["-c", body], timeout: 30, cwd: root.path)
  }
}

@Suite(.blocking(timeLimit: .seconds(60))) struct BundleMermaidTests {
  @Test func aNonEmptyScriptCopiesWithTheSameBytes() throws {
    let copy = try MermaidCopy()
    let text = Data("window.mermaid = {};".utf8)
    try text.write(to: copy.script)

    let r = try copy.copy()

    #expect(r.status == 0, "\(r.stderr)")
    #expect(try Data(contentsOf: copy.to.appendingPathComponent("mermaid.min.js")) == text)
  }

  /// What stands at mermaid.min.js in a refused copy.
  enum Refused: String, CaseIterable, Sendable {
    case directory, empty, missing
  }

  @Test(arguments: Refused.allCases)
  func aScriptThatIsNotANonEmptyFileIsRefused(_ refused: Refused) throws {
    let copy = try MermaidCopy()
    switch refused {
    case .directory:
      try FileManager.default.createDirectory(at: copy.script, withIntermediateDirectories: true)
      try Data("window.mermaid = {};".utf8).write(to: copy.script.appendingPathComponent("inner.js"))
    case .empty: try Data().write(to: copy.script)
    case .missing: break
    }

    let r = try copy.copy()

    #expect(r.status != 0)
    #expect(r.stderr.contains("mermaid.min.js"), "\(r.stderr)")
  }
}
