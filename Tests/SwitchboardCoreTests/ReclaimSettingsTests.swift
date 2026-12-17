import Foundation
import Testing

@testable import SwitchboardCore

@Suite struct ReclaimSettingsTests {
  @Test func readsEveryField() {
    let settings = ReclaimSettings(parsing: [
      "restoreTimeoutSeconds": 60, "maxConcurrentRestores": 4, "keep": [".notes"],
      "repos": ["Acme/Widgets": ["restore": "pnpm install", "keep": ["local/"], "rebuildable": [".turbo"]]],
    ])

    #expect(settings.restoreTimeoutSeconds == 60)
    #expect(settings.maxConcurrentRestores == 4)
    #expect(settings.keep == [".notes"])
    #expect(settings.repo("acme/widgets") == .init(restore: "pnpm install", keep: ["local/"], rebuildable: [".turbo"]))
  }

  @Test(arguments: [JSON.number(0), .number(86_401), .string("fast"), .number(-5)])
  func keepsTheDefaultTimeoutForAValueOutOfRange(_ value: JSON) {
    #expect(ReclaimSettings(parsing: ["restoreTimeoutSeconds": value]).restoreTimeoutSeconds == 1800)
  }

  @Test(arguments: [JSON.number(0), .number(17), .number(1.5), .string("2")])
  func keepsTheDefaultRestoreCountForAValueOutOfRange(_ value: JSON) {
    #expect(ReclaimSettings(parsing: ["maxConcurrentRestores": value]).maxConcurrentRestores == 2)
  }

  /// A value that sbd can't read keeps its default and is listed, so the gate refuses to delete by a rule it skipped.
  @Test(
    arguments: [
      (["keep": [".notes", 3]], ["reclaim.keep"]),
      (["keep": ".notes"], ["reclaim.keep"]),
      (["keep": [".notes"], "repos": ["o/r": ["keep": "build"]]], ["reclaim.repos.o/r.keep"]),
      (
        ["repos": ["o/r": ["keep": ["build", 3], "rebuildable": 1]]],
        ["reclaim.repos.o/r.keep", "reclaim.repos.o/r.rebuildable"]
      ),
      (["repos": ["o/r": ["restore": " "]]], ["reclaim.repos.o/r.restore"]),
      (["repos": ["o/r": 3]], ["reclaim.repos.o/r"]),
      (["repos": []], ["reclaim.repos"]),
      (["restoreTimeoutSeconds": 0], ["reclaim.restoreTimeoutSeconds"]),
      ([], ["reclaim"]),
      (["keep": [".notes"], "repos": ["o/r": ["restore": "make", "keep": ["build"], "rebuildable": ["out"]]]], []),
      ([:], []),
      (.null, []),
    ] as [(JSON, [String])])
  func listsEachValueThatItCannotRead(_ section: JSON, _ unread: [String]) {
    let settings = ReclaimSettings(parsing: section)

    #expect(settings.unread == unread)
    if unread.contains("reclaim.keep") { #expect(settings.keep == ReclaimSettings().keep) }
  }

  /// A login shell runs a command of only whitespace and exits 0, so the restore would put nothing back.
  @Test(
    arguments: [
      (JSON.string(""), nil), (.string("   "), nil), (.string("\t\n "), nil), (.number(3), nil),
      (.string("pnpm install"), "pnpm install"), (.string(" make deps "), " make deps "),
    ] as [(JSON, String?)])
  func readsARestoreWithNoCommandAsNone(_ value: JSON, _ restore: String?) {
    #expect(ReclaimSettings(parsing: ["repos": ["o/r": ["restore": value]]]).repo("o/r")?.restore == restore)
  }

  @Test func theReclaimRecordKeepsTheRequestToStartClaude() throws {
    var reclaim = Reclaim(state: .restoring, at: 1, repository: "o/r", paths: [])
    reclaim.launch = .resume

    let stored = try JSONDecoder().decode(Reclaim.self, from: JSONEncoder().encode(reclaim))

    #expect(stored.launch == .resume)
  }

  @Test func skipsARepoWhoseValueIsNotAnObject() {
    #expect(ReclaimSettings(parsing: ["repos": ["o/r": "pnpm install"]]).repo("o/r") == nil)
  }

  @Test func findsNoSettingsForAnotherRepo() {
    #expect(ReclaimSettings(parsing: ["repos": ["o/r": ["restore": "x"]]]).repo("o/other") == nil)
  }
}
