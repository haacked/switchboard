import Foundation
import SwitchboardCore
import Testing

@Suite(.blocking(timeLimit: .seconds(120))) struct ServiceInstallTests {
  /// `sb service` refuses at once on a system without launchd.
  @Test func serviceInstallKeepsWaitingWhenPrintCannotRun() throws {
    let sbd = try Instance()
    let fakeHome = sbd.home.path
    let started = Date()
    let r = try sbd.run(
      ["service", "install"],
      env: [
        "SB_LAUNCH_AGENTS": "\(fakeHome)/Library/LaunchAgents", "SB_LAUNCHCTL": "\(fakeHome)/no-launchctl",
        "SB_SERVICE_STOP_WAIT": "1",
      ])
    let elapsed = Date().timeIntervalSince(started)
    #expect(r.status == 1, "\(r.stdout)")
    #expect(r.stderr.contains("can't run \(fakeHome)/no-launchctl"), "\(r.stderr)")
    #expect(elapsed >= 1 && elapsed < 20, "\(elapsed)")
  }
}
