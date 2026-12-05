import Foundation
import Testing

struct CIEnvironmentTests {
  /// GitHub's macOS runners refuse backtrace-on-crash for every process. With `SWIFT_BACKTRACE` set, each process
  /// prints the refusal on its stderr. Tests that read a tool's stderr then fail. CI takes its environment from the
  /// workflows and the `bin` scripts, so neither may set the variable.
  @Test func noCIFileSetsSwiftBacktrace() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
    let name = Data("SWIFT_BACKTRACE".utf8)
    let manager = FileManager.default
    var scanned = 0
    for folder in [".github", "bin"] {
      let base = root.appendingPathComponent(folder)
      for path in try manager.subpathsOfDirectory(atPath: base.path) {
        let url = base.appendingPathComponent(path)
        var isFolder: ObjCBool = false
        manager.fileExists(atPath: url.path, isDirectory: &isFolder)
        if isFolder.boolValue {
          // subpathsOfDirectory does not descend into a linked folder, so the scan would miss its files.
          if try manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeSymbolicLink {
            Issue.record("\(folder)/\(path) links to a folder that the scan does not read")
          }
          continue
        }
        let data = try Data(contentsOf: url)
        scanned += 1
        var start = data.startIndex
        while let match = data.range(of: name, in: start..<data.endIndex) {
          let line = data[..<match.lowerBound].filter { $0 == UInt8(ascii: "\n") }.count + 1
          Issue.record("\(folder)/\(path):\(line) mentions SWIFT_BACKTRACE")
          start = match.upperBound
        }
      }
    }
    #expect(scanned > 0)
  }
}
