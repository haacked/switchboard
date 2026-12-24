import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// The save of a setting must not turn a config.json that keeps every worktree into one that removes them. The service
/// never loads, so it starts no tmux server and no claude.
@Suite struct ConfigSaveTests {
  /// Saves a setting other than `doneWorktrees`, whose own request refuses a file that it can't read.
  private func saveLiveCap(_ service: Service) -> Response {
    service.handleOnLargeStack(Request(op: "live", args: ["cap": 9]))
  }

  private func write(_ text: String, _ home: Home) throws {
    try text.write(toFile: home.config, atomically: true, encoding: .utf8)
  }

  private func text(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }

  private func linkTarget(_ home: Home) -> String? {
    try? FileManager.default.destinationOfSymbolicLink(atPath: home.config)
  }

  /// Checks that the save fails with `problem` in its error, and that neither the cap nor the reading of
  /// `doneWorktrees` changes.
  private func expectRefused(_ service: Service, _ problem: String) {
    let cap = service.liveCap
    #expect(service.doneWorktreeSettings() == nil)

    let r = saveLiveCap(service)

    #expect(!r.ok)
    #expect(r.error?.contains(problem) == true, "\(r.error ?? "")")
    #expect(service.liveCap == cap)
    #expect(service.doneWorktreeSettings() == nil)
  }

  // MARK: What a save refuses

  @Test(arguments: [
    #"{"doneWorktrees":{"remove":true,"remove":false}}"#,
    #"{"doneWorktrees":{},"doneWorktrees":{"remove":false}}"#,
    #"{"liveCap":3,"liveCap":4,"doneWorktrees":{"remove":false}}"#,
  ])
  func aSaveLeavesAFileThatRepeatsAKey(_ config: String) throws {
    try withService { service, home in
      try write(config, home)

      expectRefused(service, "the same key twice")

      #expect(try text(home.config) == config)
    }
  }

  @Test func aSaveLeavesALinkWhoseTargetIsMissing() throws {
    try withService { service, home in
      let target = "\(home.path)/elsewhere.json"
      try FileManager.default.removeItem(atPath: home.config)
      try FileManager.default.createSymbolicLink(atPath: home.config, withDestinationPath: target)

      expectRefused(service, "links to \(target)")

      #expect(linkTarget(home) == target)
      #expect(!FileManager.default.fileExists(atPath: target))
    }
  }

  @Test func aSaveDoesNotReplaceAFileThatWentMissing() throws {
    try withService { service, home in
      try FileManager.default.removeItem(atPath: home.config)

      expectRefused(service, "is missing, and it was there earlier")

      #expect(!FileManager.default.fileExists(atPath: home.config))
    }
  }

  @Test func aSaveKeepsAnEditMadeWhileItRan() throws {
    let edited = #"{"doneWorktrees":{"remove":false}}"#
    try withService { service, home in
      #expect(throws: APIError.self) {
        try service.updateSettings { settings in
          settings["liveCap"] = 9
          try write(edited, home)
        }
      }

      let kept = try text(home.config)
      #expect(kept == edited)
    }
  }

  // MARK: What a save keeps

  /// An edit of the linked file must still reach sbd after a save.
  @Test func aSaveThroughALinkKeepsTheLink() throws {
    try withService { service, home in
      let target = "\(home.path)/elsewhere.json"
      try FileManager.default.moveItem(atPath: home.config, toPath: target)
      try FileManager.default.createSymbolicLink(atPath: home.config, withDestinationPath: target)

      #expect(saveLiveCap(service).ok)

      #expect(linkTarget(home) == target)
      let saved = try #require(JSON.parse(text(target)))
      #expect(saved["liveCap"] == 9)
    }
  }

  @Test func aSaveKeepsAMisspelledSection() throws {
    try withService(config: ["doneWorktree": ["remove": false]]) { service, home in
      #expect(saveLiveCap(service).ok)

      let saved = try #require(JSON.parse(text(home.config)))
      #expect(saved["doneWorktree"] == ["remove": false])
      #expect(service.doneWorktreeSettings()?.problem?.contains(#""doneWorktree""#) == true)
    }
  }

  // MARK: A missing file

  @Test func aFileThatSbdNeverSawGivesTheDefaults() throws {
    try withNewInstall { service, _ in
      #expect(service.doneWorktreeSettings() == DoneWorktreeSettings())
    }
  }

  @Test func aFileThatASaveCreatedCountsAsSeen() throws {
    try withNewInstall { service, home in
      #expect(saveLiveCap(service).ok)
      #expect(service.doneWorktreeSettings() == DoneWorktreeSettings())

      try FileManager.default.removeItem(atPath: home.config)

      #expect(service.doneWorktreeSettings() == nil)
    }
  }

  @Test func aFileThatOnlyTheReaderFoundCountsAsSeen() throws {
    try withNewInstall { service, home in
      try write("{}", home)
      #expect(service.doneWorktreeSettings() == DoneWorktreeSettings())

      try FileManager.default.removeItem(atPath: home.config)

      #expect(service.doneWorktreeSettings() == nil)
    }
  }

  /// The stand-in programs of `withService` keep the tick away from the user's own claude and tmux, so the test
  /// clears the mark that the start set.
  @Test func aFileThatOnlyATickFoundCountsAsSeen() throws {
    try withService { service, home in
      service.configSeen.withLock { $0 = false }
      service.tick()

      try FileManager.default.removeItem(atPath: home.config)

      #expect(service.doneWorktreeSettings() == nil)
    }
  }

  @Test func theSettingAppliesAgainOnceTheFileIsBack() throws {
    try withService { service, home in
      try FileManager.default.removeItem(atPath: home.config)
      #expect(service.doneWorktreeSettings() == nil)

      try write(#"{"doneWorktrees":{"remove":false}}"#, home)

      #expect(service.doneWorktreeSettings()?.decision(repository: "acme/widgets") == .off)
    }
  }
}

/// A `Service` in a home that has no config.json. A test can't delete the file instead, because sbd refuses each save
/// once a file that it saw is missing.
func withNewInstall(_ body: (Service, Home) throws -> Void) throws {
  let home = Home(path: try makeShortTempFolder())
  defer { try? FileManager.default.removeItem(atPath: home.path) }
  try body(try Service(home: home, sbPath: "/usr/bin/true"), home)
}
