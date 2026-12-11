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

  @Test func keepsTheDefaultKeepForAListWithANonString() {
    #expect(ReclaimSettings(parsing: ["keep": [".notes", 3]]).keep == ReclaimSettings().keep)
  }

  @Test func readsAnEmptyRestoreAsNone() {
    #expect(ReclaimSettings(parsing: ["repos": ["o/r": ["restore": ""]]]).repo("o/r")?.restore == nil)
  }

  @Test func skipsARepoWhoseValueIsNotAnObject() {
    #expect(ReclaimSettings(parsing: ["repos": ["o/r": "pnpm install"]]).repo("o/r") == nil)
  }

  @Test func findsNoSettingsForAnotherRepo() {
    #expect(ReclaimSettings(parsing: ["repos": ["o/r": ["restore": "x"]]]).repo("o/other") == nil)
  }
}
