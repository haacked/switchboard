import Foundation
import SwitchboardCore
import Testing

/// Only `hdiutil` makes a volume that a test can mount without root.
@Suite(.blocking(timeLimit: .seconds(180))) struct DoneWorktreeVolumeTests {
  /// A delete of the folder would delete the files of the volume.
  @Test func aVolumeMountedInARebuildableFolderKeepsTheWorktree() throws {
    let sbd = try Instance(idleStopSeconds: 100_000, config: ["doneWorktrees": ["remove": true]])
    let repo = try sbd.makeRepo("widgets", origin: "https://github.com/acme/widgets.git")
    try sbd.git(repo, "update-ref", "refs/remotes/origin/main", "main")
    try "node_modules\n".write(toFile: "\(repo)/.git/info/exclude", atomically: true, encoding: .utf8)
    let s = try JSONCoding.decode(
      SessionSummary.self, from: sbd.sb("new", repo, "--branch", "haacked/feature", "--json"))
    let volume = "\(s.cwd)/node_modules/volume"
    let image = "\(sbd.home.path)/volume.dmg"
    try FileManager.default.createDirectory(atPath: volume, withIntermediateDirectories: true)
    try hdiutil("create", "-size", "2m", "-fs", "HFS+", "-volname", "sb-test", image)
    try hdiutil("attach", "-nobrowse", "-mountpoint", volume, image)
    defer { try? hdiutil("detach", "-force", volume) }
    try "mine".write(toFile: "\(volume)/mine.txt", atomically: true, encoding: .utf8)

    try sbd.sb("done", s.id)

    let record = try sbd.waitFor("the record", timeout: 60, fetch: { try sbd.summaryJSON(s.id)["doneWorktree"] }) {
      $0["state"]?.string == "kept"
    }
    #expect(record["reason"]?.string?.contains("node_modules/volume") == true, Comment(rawValue: record.text))
    #expect(try String(contentsOfFile: "\(volume)/mine.txt", encoding: .utf8) == "mine")
  }

  private func hdiutil(_ args: String...) throws {
    let r = try runCommand("/usr/bin/hdiutil", args)
    guard r.status == 0 else { throw TestError(description: "hdiutil \(args[0]): \(r.stderr)") }
  }
}
